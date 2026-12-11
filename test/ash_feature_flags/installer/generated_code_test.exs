defmodule AshFeatureFlags.Installer.GeneratedCodeTest do
  # Compiles what the installer generates and runs it: the resources, domain
  # and instance compile with every optional extension, the generated config
  # starts the instance, and AshPostgres's migration generator produces the
  # tables for the generated resources (what the queued `ash.codegen` does).
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 1]
  import Igniter.Test

  alias AshFeatureFlags.Test.InstallerProject

  # Returns the written project and the tasks the installer queued.
  defp generate(argv, opts) do
    {:ok, igniter, %{tasks: tasks}} =
      InstallerProject.new(opts)
      |> Igniter.compose_task("ash_feature_flags.install", argv)
      |> apply_igniter()

    {igniter, tasks}
  end

  defp source(igniter, path), do: Rewrite.Source.get(igniter.rewrite.sources[path], :content)

  defp compile!(igniter, paths) do
    paths
    |> Enum.map_join("\n", &source(igniter, &1))
    |> Code.compile_string()
  end

  test "the ETS setup compiles, its config starts the instance, and flags work end to end" do
    {igniter, tasks} =
      generate(
        ~w(--data-layer ets --audit --domain AffGen.Ets.FeatureFlags --resource AffGen.Ets.FeatureFlags.Flag --instance AffGen.Ets.Flags),
        repo?: false
      )

    compile!(igniter, [
      "lib/aff_gen/ets/feature_flags.ex",
      "lib/aff_gen/ets/feature_flags/flag_audit.ex",
      "lib/aff_gen/ets/feature_flags/flag.ex",
      "lib/aff_gen/ets/flags.ex"
    ])

    config =
      Config.Reader.eval!("config/config.exs", source(igniter, "config/config.exs"), env: :test)

    instance_config = config[:test][AffGen.Ets.Flags]

    assert tasks == []

    assert instance_config[:store] ==
             {AshFeatureFlags.Store.Ash, resource: AffGen.Ets.FeatureFlags.Flag}

    assert instance_config[:propagation] == [AshFeatureFlags.Propagation.PG]

    # Propagation adapters live in their own modules; run without them if this
    # build does not have them.
    instance_config =
      Keyword.update!(instance_config, :propagation, fn adapters ->
        Enum.filter(adapters, &Code.ensure_loaded?/1)
      end)

    Application.put_env(:test, AffGen.Ets.Flags, instance_config)
    on_exit(fn -> Application.delete_env(:test, AffGen.Ets.Flags) end)

    # module names in variables: they only exist once the generated code is compiled
    flags = AffGen.Ets.Flags
    resource = AffGen.Ets.FeatureFlags.Flag
    audit = AffGen.Ets.FeatureFlags.FlagAudit

    start_supervised!(flags)

    flag =
      resource
      |> Ash.Changeset.for_create(:create, %{key: "generated", enabled: true})
      |> Ash.create!()

    assert AshFeatureFlags.enabled?(flags, "generated")

    flag |> Ash.Changeset.for_update(:disable, %{}) |> Ash.update!()
    refute AshFeatureFlags.enabled?(flags, "generated")

    assert [%{action: "create"}, %{action: "disable"}] =
             audit |> Ash.read!() |> Enum.sort_by(& &1.version)
  end

  test "the Postgres setup with GraphQL, JSON:API and TypeScript compiles and needs migrations" do
    {igniter, tasks} =
      generate(
        ~w(--data-layer postgres --audit --graphql --json-api --typescript --domain AffGen.Pg.FeatureFlags --resource AffGen.Pg.FeatureFlags.Flag --instance AffGen.Pg.Flags --repo AshFeatureFlags.Test.InstallerPg.Repo),
        deps: [:ash_postgres]
      )

    assert {"ash.codegen", ["add_feature_flags"]} in tasks

    compile!(igniter, [
      "lib/aff_gen/pg/feature_flags.ex",
      "lib/aff_gen/pg/feature_flags/flag_audit.ex",
      "lib/aff_gen/pg/feature_flags/flag.ex",
      "lib/aff_gen/pg/flags.ex"
    ])

    assert AshGraphql.Resource in Spark.extensions(AffGen.Pg.FeatureFlags.Flag)
    assert AshJsonApi.Resource in Spark.extensions(AffGen.Pg.FeatureFlags.Flag)
    assert AshTypescript.Rpc in Spark.extensions(AffGen.Pg.FeatureFlags)

    assert AshFeatureFlags.Resource.Info.feature_flags_audit_resource!(
             AffGen.Pg.FeatureFlags.Flag
           ) == AffGen.Pg.FeatureFlags.FlagAudit

    tmp =
      Path.join(
        System.tmp_dir!(),
        "aff_installer_generated_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(tmp) end)

    {error, _output} =
      with_io(fn ->
        assert_raise Ash.Error.Framework.PendingCodegen, fn ->
          AshPostgres.MigrationGenerator.generate([AffGen.Pg.FeatureFlags],
            snapshot_path: Path.join(tmp, "snapshots"),
            migration_path: Path.join(tmp, "migrations"),
            name: "add_feature_flags",
            check: true,
            quiet: true
          )
        end
      end)

    migration = error.diff |> Enum.map_join("\n", &elem(&1, 1))
    assert migration =~ "create table(:feature_flags, primary_key: false)"
    assert migration =~ "create table(:feature_flag_audits, primary_key: false)"

    assert migration =~
             ~s{create unique_index(:feature_flags, [:key], name: "feature_flags_unique_key_index")}
  end
end
