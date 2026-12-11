defmodule AshFeatureFlags.Installer.InstallTest do
  use ExUnit.Case, async: true

  import Igniter.Test

  alias AshFeatureFlags.Test.InstallerProject

  defp install(project, argv \\ []) do
    Igniter.compose_task(project, "ash_feature_flags.install", argv)
  end

  describe "defaults on a Postgres project" do
    setup do
      [igniter: InstallerProject.new(deps: [:ash_postgres]) |> install()]
    end

    test "creates the domain and registers it", %{igniter: igniter} do
      igniter
      |> assert_creates("lib/test/feature_flags.ex", """
      defmodule Test.FeatureFlags do
        @moduledoc "Feature flags: the flag resource."
        use Ash.Domain, otp_app: :test

        resources do
          resource Test.FeatureFlags.Flag
        end
      end
      """)
      |> assert_creates("config/config.exs", fn contents ->
        assert contents =~ "config :test, ash_domains: [Test.FeatureFlags]"
      end)
    end

    test "creates the flag resource on AshPostgres", %{igniter: igniter} do
      assert_creates(igniter, "lib/test/feature_flags/flag.ex", ~S'''
      defmodule Test.FeatureFlags.Flag do
        @moduledoc """
        Feature flag definitions. Attributes, the `key` identity, the actions
        (`create`, `update`, `enable`, `disable`, `archive`, `destroy`, `evaluate`, ...)
        and the calculations come from the `AshFeatureFlags.Resource` extension;
        declare any of them here to override it.
        """
        use Ash.Resource,
          otp_app: :test,
          domain: Test.FeatureFlags,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshFeatureFlags.Resource]

        postgres do
          table "feature_flags"
          repo Test.Repo
        end
      end
      ''')

      refute_creates(igniter, "lib/test/feature_flags/flag_audit.ex")
    end

    test "creates the instance module", %{igniter: igniter} do
      assert_creates(igniter, "lib/test/flags.ex", ~S'''
      defmodule Test.Flags do
        @moduledoc """
        Feature flags of :test, read from `Test.FeatureFlags.Flag`.

            Test.Flags.enabled?(:new_checkout, actor: current_user)
            Test.Flags.value(:checkout_theme, "classic", actor: current_user)

        Store, cache and propagation are configured under `config :test, Test.Flags`.
        """
        use AshFeatureFlags, otp_app: :test
      end
      ''')
    end

    test "configures the instance with the Ash store, the ETS cache and :pg propagation", %{
      igniter: igniter
    } do
      assert_creates(igniter, "config/config.exs", """
      import Config

      config :test, Test.Flags,
        store: {AshFeatureFlags.Store.Ash, resource: Test.FeatureFlags.Flag},
        cache: {AshFeatureFlags.Cache.ETS, []},
        propagation: [AshFeatureFlags.Propagation.PG]

      config :test, ash_domains: [Test.FeatureFlags]
      """)
    end

    test "starts the instance after the repo", %{igniter: igniter} do
      assert_has_patch(igniter, "lib/test/application.ex", """
      |      TestWeb.Telemetry,
      - |      Test.Repo
      + |      Test.Repo,
      + |      Test.Flags
      """)
    end

    test "imports the formatter rules", %{igniter: igniter} do
      assert_has_patch(igniter, ".formatter.exs", """
      + |    :ash_feature_flags,
      """)
    end

    test "queues the codegen that generates the migrations", %{igniter: igniter} do
      assert_has_task(igniter, "ash.codegen", ["add_feature_flags"])
    end

    test "adds no web wiring", %{igniter: igniter} do
      refute Enum.any?(
               Map.keys(igniter.rewrite.sources),
               &String.starts_with?(&1, "lib/test_web")
             )
    end
  end

  test "--audit creates the audit resource and links it" do
    InstallerProject.new(deps: [:ash_postgres])
    |> install(["--audit"])
    |> assert_creates("lib/test/feature_flags/flag_audit.ex", """
    defmodule Test.FeatureFlags.FlagAudit do
      @moduledoc "Change log of Test.FeatureFlags.Flag: one entry per write, in the same transaction."
      use Ash.Resource,
        otp_app: :test,
        domain: Test.FeatureFlags,
        data_layer: AshPostgres.DataLayer,
        extensions: [AshFeatureFlags.AuditResource]

      postgres do
        table "feature_flag_audits"
        repo Test.Repo
      end
    end
    """)
    |> assert_creates("lib/test/feature_flags/flag.ex", fn contents ->
      assert contents =~
               "feature_flags do\n    audit_resource(Test.FeatureFlags.FlagAudit)\n  end"
    end)
    |> assert_creates("lib/test/feature_flags.ex", fn contents ->
      assert contents =~
               "resource Test.FeatureFlags.Flag\n    resource Test.FeatureFlags.FlagAudit"
    end)
    |> assert_has_task("ash.codegen", ["add_feature_flags"])
  end

  describe "data layers" do
    test "AshSqlite is detected from the dependencies" do
      InstallerProject.new(deps: [:ash_sqlite])
      |> install(["--audit"])
      |> assert_creates("lib/test/feature_flags/flag.ex", fn contents ->
        assert contents =~ "data_layer: AshSqlite.DataLayer"
        assert contents =~ ~s(sqlite do\n    table "feature_flags"\n    repo Test.Repo\n  end)
      end)
      |> assert_creates("lib/test/feature_flags/flag_audit.ex", fn contents ->
        assert contents =~ "data_layer: AshSqlite.DataLayer"
      end)
      |> assert_has_task("ash.codegen", ["add_feature_flags"])
    end

    test "without a SQL data layer the resource uses ETS and no codegen is queued" do
      igniter = InstallerProject.new(repo?: false) |> install()

      assert_creates(igniter, "lib/test/feature_flags/flag.ex", fn contents ->
        assert contents =~ "data_layer: Ash.DataLayer.Ets"
        refute contents =~ "postgres do"
      end)

      assert_has_notice(igniter, &(&1 =~ "uses Ash.DataLayer.Ets"))
      assert igniter.tasks == []
    end

    test "--data-layer mnesia explains how to create the tables" do
      InstallerProject.new(repo?: false)
      |> install(["--data-layer", "mnesia", "--audit"])
      |> assert_creates(
        "lib/test/feature_flags/flag.ex",
        &assert(&1 =~ "data_layer: Ash.DataLayer.Mnesia")
      )
      |> assert_has_notice(&(&1 =~ "Ash.DataLayer.Mnesia.start(Test.FeatureFlags)"))
    end

    test "--repo names the repo, and a missing repo is reported" do
      igniter =
        InstallerProject.new(deps: [:ash_postgres], repo?: false)
        |> install(["--repo", "Test.Data.Repo"])

      assert_creates(
        igniter,
        "lib/test/feature_flags/flag.ex",
        &assert(&1 =~ "repo Test.Data.Repo")
      )

      assert_has_warning(igniter, &(&1 =~ "The repo Test.Data.Repo does not exist"))
    end

    test "an unknown data layer is an error" do
      igniter = InstallerProject.new() |> install(["--data-layer", "dynamo"])
      assert_has_issue(igniter, &(&1 =~ "--data-layer: unknown value(s) dynamo"))
      refute_creates(igniter, "lib/test/flags.ex")
    end
  end

  describe "naming options" do
    test "--domain, --resource and --instance name the modules" do
      InstallerProject.new(deps: [:ash_postgres])
      |> install([
        "--domain",
        "Test.Toggles",
        "--resource",
        "Test.Toggles.Toggle",
        "--instance",
        "Test.Toggles.Runtime",
        "--audit"
      ])
      |> assert_creates("lib/test/toggles.ex")
      |> assert_creates(
        "lib/test/toggles/toggle.ex",
        &assert(&1 =~ "audit_resource(Test.Toggles.ToggleAudit)")
      )
      |> assert_creates("lib/test/toggles/toggle_audit.ex")
      |> assert_creates(
        "lib/test/toggles/runtime.ex",
        &assert(&1 =~ "use AshFeatureFlags, otp_app: :test")
      )
      |> assert_creates("config/config.exs", fn contents ->
        assert contents =~ "config :test, Test.Toggles.Runtime,"
        assert contents =~ "store: {AshFeatureFlags.Store.Ash, resource: Test.Toggles.Toggle}"
      end)
    end

    test "an existing domain gets the resources added" do
      InstallerProject.new(
        deps: [:ash_postgres],
        files: %{
          "lib/test/accounts.ex" => """
          defmodule Test.Accounts do
            use Ash.Domain, otp_app: :test

            resources do
              resource Test.Accounts.User
            end
          end
          """
        }
      )
      |> install(["--domain", "Test.Accounts", "--audit"])
      |> assert_has_patch("lib/test/accounts.ex", """
      |  resources do
      |    resource Test.Accounts.User
      + |    resource Test.Accounts.Flag
      + |    resource Test.Accounts.FlagAudit
      |  end
      """)
      |> assert_creates("lib/test/accounts/flag.ex")
    end
  end

  describe "cache and propagation" do
    for {cache, code} <- [
          {"none", "cache: nil"},
          {"ets", "cache: {AshFeatureFlags.Cache.ETS, []}"},
          {"persistent_term", "cache: {AshFeatureFlags.Cache.PersistentTerm, []}"},
          {"redis", ~s(cache: {AshFeatureFlags.Cache.Redis, url: "redis://localhost:6379"})},
          {"valkey", ~s(cache: {AshFeatureFlags.Cache.Valkey, url: "redis://localhost:6379"})},
          {"cachex", "cache: {AshFeatureFlags.Cache.Cachex, []}"},
          {"nebulex", "cache: {AshFeatureFlags.Cache.Nebulex, cache: Test.Cache}"},
          {"tiered", "{AshFeatureFlags.Cache.Tiered,\n     l1: {AshFeatureFlags.Cache.ETS, []},"}
        ] do
      test "--cache #{cache}" do
        InstallerProject.new()
        |> install(["--cache", unquote(cache)])
        |> assert_creates("config/config.exs", &assert(&1 =~ unquote(code)))
      end
    end

    test "--propagation takes a comma separated list" do
      InstallerProject.new(phoenix?: true)
      |> install(["--propagation", "pg,phoenix_pubsub,redis"])
      |> assert_creates("config/config.exs", fn contents ->
        assert contents =~ """
                 propagation: [
                   AshFeatureFlags.Propagation.PG,
                   {AshFeatureFlags.Propagation.PhoenixPubSub, pubsub: Test.PubSub},
                   {AshFeatureFlags.Propagation.Redis, url: "redis://localhost:6379"}
                 ]
               """
      end)
    end

    test "the instance starts after the PubSub and before the endpoint" do
      InstallerProject.new(phoenix?: true)
      |> install(["--propagation", "phoenix_pubsub"])
      |> assert_has_patch("lib/test/application.ex", """
      |      {Phoenix.PubSub, name: Test.PubSub},
      + |      Test.Flags,
      |      TestWeb.Endpoint
      """)
    end

    test "unknown values are errors" do
      InstallerProject.new()
      |> install(["--cache", "memcached", "--propagation", "pg,kafka"])
      |> assert_has_issue(&(&1 =~ "--cache: unknown value(s) memcached"))
      |> assert_has_issue(&(&1 =~ "--propagation: unknown value(s) kafka"))
    end

    test "an existing instance configuration is kept" do
      InstallerProject.new(
        files: %{
          "config/config.exs" => """
          import Config

          config :test, Test.Flags, cache: {AshFeatureFlags.Cache.PersistentTerm, []}
          """
        }
      )
      |> install(["--cache", "redis"])
      |> assert_has_patch("config/config.exs", """
      + |config :test, Test.Flags,
      + |  cache: {AshFeatureFlags.Cache.PersistentTerm, []},
      + |  store: {AshFeatureFlags.Store.Ash, resource: Test.FeatureFlags.Flag},
      """)
    end
  end

  describe "web wiring" do
    test "--dashboard imports the router macro and mounts the dashboard" do
      InstallerProject.new(phoenix?: true)
      |> install(["--dashboard"])
      |> assert_has_patch("lib/test_web/router.ex", """
      |  use TestWeb, :router
      |
      + |  import AshFeatureFlags.Dashboard.Router
      + |
      """)
      |> assert_has_patch("lib/test_web/router.ex", """
      + |  scope "/admin" do
      + |    pipe_through [:browser]
      + |    feature_flags_dashboard("/feature-flags", instance: Test.Flags)
      + |  end
      """)
      |> assert_has_notice(&(&1 =~ "Protect it"))
    end

    test "--sse forwards the JSON endpoints through the api pipeline" do
      InstallerProject.new(phoenix?: true)
      |> install(["--sse"])
      |> assert_has_patch("lib/test_web/router.ex", """
      + |  scope "/" do
      + |    pipe_through [:api]
      + |    forward "/feature-flags", AshFeatureFlags.Plug, instance: Test.Flags
      + |  end
      """)
    end

    test "without a router the dashboard code is printed as a warning" do
      igniter = InstallerProject.new() |> install(["--dashboard", "--sse"])

      assert_has_warning(
        igniter,
        &(&1 =~ ~s(feature_flags_dashboard "/feature-flags", instance: Test.Flags))
      )

      assert_has_warning(
        igniter,
        &(&1 =~ ~s(forward "/feature-flags", AshFeatureFlags.Plug, instance: Test.Flags))
      )
    end

    test "--graphql extends the resource and domain and registers them in the schema" do
      InstallerProject.new(phoenix?: true, graphql_schema?: true)
      |> install(["--graphql"])
      |> assert_creates("lib/test/feature_flags/flag.ex", fn contents ->
        assert contents =~ "extensions: [AshFeatureFlags.Resource, AshGraphql.Resource]"
        assert contents =~ "type :feature_flag"
        assert contents =~ "action :evaluate_feature_flags, :evaluate_all"
      end)
      |> assert_creates(
        "lib/test/feature_flags.ex",
        &assert(&1 =~ "extensions: [AshGraphql.Domain]")
      )
      |> assert_has_patch("lib/test_web/graphql_schema.ex", """
      - |    domains: [Test.Accounts]
      + |    domains: [Test.Accounts, Test.FeatureFlags]
      |
      + |  import_types AshFeatureFlags.GraphQL
      """)
      |> assert_has_patch("lib/test_web/graphql_schema.ex", """
      |  subscription do
      + |    import_fields :ash_feature_flags_subscriptions
      |  end
      """)
    end

    test "--graphql without a schema warns" do
      InstallerProject.new()
      |> install(["--graphql"])
      |> assert_has_warning(&(&1 =~ "No AshGraphql schema found"))
    end

    test "--json-api adds routes to the resource and the domain to the router" do
      InstallerProject.new(phoenix?: true, json_api_router?: true)
      |> install(["--json-api"])
      |> assert_creates("lib/test/feature_flags/flag.ex", fn contents ->
        assert contents =~ ~s(base "/feature_flags")
        assert contents =~ ~s(route :post, "/evaluate", :evaluate_all)
      end)
      |> assert_has_patch("lib/test_web/ash_json_api_router.ex", """
      - |    domains: [Test.Accounts],
      + |    domains: [Test.Accounts, Test.FeatureFlags],
      """)
    end

    test "--typescript adds RPC actions to the domain" do
      InstallerProject.new()
      |> install(["--typescript"])
      |> assert_creates(
        "lib/test/feature_flags/flag.ex",
        &assert(&1 =~ ~s(type_name "FeatureFlag"))
      )
      |> assert_creates("lib/test/feature_flags.ex", fn contents ->
        assert contents =~ "extensions: [AshTypescript.Rpc]"
        assert contents =~ "typescript_rpc do\n    resource Test.FeatureFlags.Flag do"
        assert contents =~ "rpc_action(:evaluate_feature_flags, :evaluate_all)"
      end)
    end

    test "--typescript adds to an existing typescript_rpc section" do
      InstallerProject.new(
        files: %{
          "lib/test/feature_flags.ex" => """
          defmodule Test.FeatureFlags do
            use Ash.Domain, otp_app: :test, extensions: [AshTypescript.Rpc]

            resources do
            end

            typescript_rpc do
              resource Test.FeatureFlags.Other do
                rpc_action :list_others, :read
              end
            end
          end
          """
        }
      )
      |> install(["--typescript"])
      |> assert_has_patch("lib/test/feature_flags.ex", """
      + |    resource Test.FeatureFlags.Flag do
      """)
      |> assert_has_patch("lib/test/feature_flags.ex", """
      + |    resource Test.FeatureFlags.Flag
      """)
    end
  end

  describe "idempotency" do
    @all ~w(--audit --dashboard --sse --graphql --json-api --typescript --propagation pg,phoenix_pubsub)

    test "running the installer twice changes nothing the second time" do
      InstallerProject.new(
        deps: [:ash_postgres],
        phoenix?: true,
        graphql_schema?: true,
        json_api_router?: true
      )
      |> install(@all)
      |> apply_igniter!()
      |> install(@all)
      |> assert_unchanged()
    end

    test "running it twice on an ETS project changes nothing the second time" do
      igniter =
        InstallerProject.new(repo?: false)
        |> install()
        |> apply_igniter!()
        |> install()

      assert_unchanged(igniter)
      assert igniter.tasks == []
    end
  end
end
