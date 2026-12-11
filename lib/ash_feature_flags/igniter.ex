if Code.ensure_loaded?(Igniter) do
  defmodule AshFeatureFlags.Igniter do
    @moduledoc """
    Codemods behind `mix ash_feature_flags.install` and
    `mix ash_feature_flags.gen.resource`.

    Every function takes and returns an `Igniter` and is idempotent: running it
    on a project that already has the module, config entry, child or route
    leaves that piece alone.

        igniter
        |> AshFeatureFlags.Igniter.add_resources(opts)
        |> AshFeatureFlags.Igniter.add_instance(opts)

    `opts` is the map returned by `options/2`. The names of the web-facing
    modules the generated code refers to (the dashboard router macro, the
    plug, the GraphQL types) are defined once at the top of this module.
    """

    alias Igniter.Project.Module, as: IgniterModule

    # Names used in generated router/schema code. Kept in one place so they are
    # easy to change if the web modules are renamed.
    @dashboard_router AshFeatureFlags.Dashboard.Router
    @dashboard_macro :feature_flags_dashboard
    @plug AshFeatureFlags.Plug
    @graphql_types AshFeatureFlags.GraphQL
    @graphql_subscription_fields :ash_feature_flags_subscriptions

    @data_layers ~w(postgres sqlite ets mnesia)
    @caches ~w(none ets persistent_term redis valkey cachex nebulex tiered)
    @propagations ~w(pg phoenix_pubsub redis)

    @typedoc "Normalized installer options, see `options/2`."
    @type opts :: %{
            app: atom(),
            domain: module(),
            resource: module(),
            audit_resource: module() | nil,
            instance: module(),
            repo: module() | nil,
            data_layer: String.t(),
            cache: String.t(),
            propagation: [String.t()],
            graphql?: boolean(),
            json_api?: boolean(),
            typescript?: boolean(),
            dashboard?: boolean(),
            sse?: boolean()
          }

    @doc "The data layers the generators support."
    @spec data_layers() :: [String.t()]
    def data_layers, do: @data_layers

    @doc "The cache adapters the installer can configure."
    @spec caches() :: [String.t()]
    def caches, do: @caches

    @doc "The propagation adapters the installer can configure."
    @spec propagations() :: [String.t()]
    def propagations, do: @propagations

    @doc """
    Normalizes the parsed command line options into `t:opts/0`, filling in
    defaults from the project (app name, `<App>.FeatureFlags`, `<App>.Repo`,
    the data layer from the project's dependencies).

    Returns `{igniter, opts}`; invalid values add an issue to the igniter.
    """
    @spec options(Igniter.t(), keyword()) :: {Igniter.t(), opts()}
    def options(igniter, options) do
      app = Igniter.Project.Application.app_name(igniter)

      domain =
        parse_module(options[:domain]) || IgniterModule.module_name(igniter, "FeatureFlags")

      resource = parse_module(options[:resource]) || Module.concat(domain, Flag)
      instance = parse_module(options[:instance]) || IgniterModule.module_name(igniter, "Flags")
      data_layer = options[:data_layer] || detect_data_layer(igniter)
      cache = options[:cache] || "ets"

      propagation =
        options[:propagation] |> List.wrap() |> Enum.flat_map(&String.split(&1, ",", trim: true))

      propagation = if propagation == [], do: ["pg"], else: Enum.uniq(propagation)

      repo =
        if data_layer in ["postgres", "sqlite"] do
          parse_module(options[:repo]) || IgniterModule.module_name(igniter, "Repo")
        end

      opts = %{
        app: app,
        domain: domain,
        resource: resource,
        audit_resource: if(options[:audit], do: Module.concat([inspect(resource) <> "Audit"])),
        instance: instance,
        repo: repo,
        data_layer: data_layer,
        cache: cache,
        propagation: propagation,
        graphql?: options[:graphql] || false,
        json_api?: options[:json_api] || false,
        typescript?: options[:typescript] || false,
        dashboard?: options[:dashboard] || false,
        sse?: options[:sse] || false
      }

      igniter =
        igniter
        |> validate_choice("--data-layer", [data_layer], @data_layers)
        |> validate_choice("--cache", [cache], @caches)
        |> validate_choice("--propagation", propagation, @propagations)

      {igniter, opts}
    end

    defp parse_module(nil), do: nil
    defp parse_module(module) when is_atom(module), do: module
    defp parse_module(module), do: IgniterModule.parse(module)

    defp validate_choice(igniter, flag, values, allowed) do
      case values -- allowed do
        [] ->
          igniter

        bad ->
          Igniter.add_issue(
            igniter,
            "#{flag}: unknown value(s) #{Enum.join(bad, ", ")}; expected one of #{Enum.join(allowed, ", ")}"
          )
      end
    end

    @doc "Picks the data layer from the project's dependencies: AshPostgres, then AshSqlite, else ETS."
    @spec detect_data_layer(Igniter.t()) :: String.t()
    def detect_data_layer(igniter) do
      cond do
        Igniter.Project.Deps.has_dep?(igniter, :ash_postgres) -> "postgres"
        Igniter.Project.Deps.has_dep?(igniter, :ash_sqlite) -> "sqlite"
        true -> "ets"
      end
    end

    # -- resources and domain ------------------------------------------------------

    @doc """
    Creates the flag resource (and the audit resource with `--audit`), adds them
    to the domain (creating the domain and registering it in `:ash_domains` if
    needed), and queues `mix ash.codegen add_feature_flags` for SQL data layers
    when a resource was created.
    """
    @spec add_resources(Igniter.t(), opts()) :: Igniter.t()
    def add_resources(igniter, opts) do
      {igniter, created_audit?} =
        if opts.audit_resource do
          create_module_once(igniter, opts.audit_resource, audit_resource_body(opts))
        else
          {igniter, false}
        end

      {igniter, created_flag?} =
        create_module_once(igniter, opts.resource, flag_resource_body(opts))

      igniter =
        igniter
        |> ensure_domain(opts)
        |> add_resource_reference(opts.domain, opts.resource)
        |> then(fn igniter ->
          if opts.audit_resource,
            do: add_resource_reference(igniter, opts.domain, opts.audit_resource),
            else: igniter
        end)
        |> check_repo(opts)

      igniter =
        if (created_flag? or created_audit?) and opts.data_layer in ["postgres", "sqlite"] do
          Ash.Igniter.codegen(igniter, "add_feature_flags")
        else
          igniter
        end

      data_layer_notice(igniter, opts, created_flag?)
    end

    defp create_module_once(igniter, module, body) do
      case IgniterModule.module_exists(igniter, module) do
        {true, igniter} -> {igniter, false}
        {false, igniter} -> {IgniterModule.create_module(igniter, module, body), true}
      end
    end

    defp ensure_domain(igniter, opts) do
      {igniter, _created?} =
        create_module_once(igniter, opts.domain, """
        @moduledoc "Feature flags: the flag resource#{if opts.audit_resource, do: " and its audit log", else: ""}."
        use Ash.Domain, otp_app: #{inspect(opts.app)}

        resources do
        end
        """)

      Igniter.Project.Config.configure(
        igniter,
        "config.exs",
        opts.app,
        [:ash_domains],
        [opts.domain],
        updater: &Igniter.Code.List.append_new_to_list(&1, opts.domain)
      )
    end

    # Adds `resource <resource>` to the domain's `resources` block (creating the
    # block if needed) unless it is already listed.
    defp add_resource_reference(igniter, domain, resource) do
      IgniterModule.find_and_update_module!(igniter, domain, fn zipper ->
        case Igniter.Code.Function.move_to_function_call_in_current_scope(zipper, :resources, 1) do
          :error ->
            {:ok,
             Igniter.Code.Common.add_code(
               zipper,
               "resources do\n  resource #{inspect(resource)}\nend"
             )}

          {:ok, resources} ->
            {:ok, block} = Igniter.Code.Common.move_to_do_block(resources)

            case Igniter.Code.Function.move_to_function_call_in_current_scope(
                   block,
                   :resource,
                   [1, 2],
                   &Igniter.Code.Function.argument_equals?(&1, 0, resource)
                 ) do
              {:ok, _} ->
                {:ok, zipper}

              :error ->
                {:ok, Igniter.Code.Common.add_code(block, "resource #{inspect(resource)}")}
            end
        end
      end)
    end

    defp check_repo(igniter, %{repo: nil}), do: igniter

    defp check_repo(igniter, %{repo: repo, data_layer: data_layer}) do
      case IgniterModule.module_exists(igniter, repo) do
        {true, igniter} ->
          igniter

        {false, igniter} ->
          Igniter.add_warning(igniter, """
          The repo #{inspect(repo)} does not exist. Install the data layer first
          (`mix igniter.install ash_#{data_layer}`) or pass `--repo`.
          """)
      end
    end

    defp data_layer_notice(igniter, %{data_layer: "mnesia"} = opts, true) do
      Igniter.add_notice(igniter, """
      ash_feature_flags: Mnesia tables must exist before #{inspect(opts.instance)} starts.
      Create them at boot, e.g. in your application's start/2 before the supervisor:

          Ash.DataLayer.Mnesia.start(#{inspect(opts.domain)})
      """)
    end

    defp data_layer_notice(igniter, %{data_layer: "ets"}, true) do
      Igniter.add_notice(igniter, """
      ash_feature_flags: the flag resource uses Ash.DataLayer.Ets, so flags live in memory on
      each node and are lost on restart. Use `--data-layer postgres|sqlite|mnesia` to persist them.
      """)
    end

    defp data_layer_notice(igniter, _opts, _created?), do: igniter

    @doc "The body of the generated flag resource module."
    @spec flag_resource_body(opts()) :: String.t()
    def flag_resource_body(opts) do
      extensions =
        [AshFeatureFlags.Resource]
        |> add_if(opts.graphql?, AshGraphql.Resource)
        |> add_if(opts.json_api?, AshJsonApi.Resource)
        |> add_if(opts.typescript?, AshTypescript.Resource)

      sections =
        [
          if(opts.audit_resource,
            do: """
            feature_flags do
              audit_resource #{inspect(opts.audit_resource)}
            end
            """
          ),
          data_layer_section(opts, "feature_flags"),
          if(opts.graphql?,
            do: """
            graphql do
              type :feature_flag

              queries do
                list :feature_flags, :read
                action :evaluate_feature_flag, :evaluate
                action :evaluate_feature_flags, :evaluate_all
              end
            end
            """
          ),
          if(opts.json_api?,
            do: """
            json_api do
              type "feature_flag"

              routes do
                base "/feature_flags"

                index :read
                route :post, "/evaluate", :evaluate_all
              end
            end
            """
          ),
          if(opts.typescript?,
            do: """
            typescript do
              type_name "FeatureFlag"
            end
            """
          )
        ]
        |> Enum.reject(&is_nil/1)

      """
      @moduledoc \"\"\"
      Feature flag definitions. Attributes, the `key` identity, the actions
      (`create`, `update`, `enable`, `disable`, `archive`, `destroy`, `evaluate`, ...)
      and the calculations come from the `AshFeatureFlags.Resource` extension;
      declare any of them here to override it.
      \"\"\"
      use Ash.Resource,
        otp_app: #{inspect(opts.app)},
        domain: #{inspect(opts.domain)},
        data_layer: #{data_layer_module(opts.data_layer)},
        extensions: #{inspect(extensions)}

      #{Enum.join(sections, "\n")}
      """
    end

    @doc "The body of the generated audit resource module."
    @spec audit_resource_body(opts()) :: String.t()
    def audit_resource_body(opts) do
      """
      @moduledoc "Change log of #{inspect(opts.resource)}: one entry per write, in the same transaction."
      use Ash.Resource,
        otp_app: #{inspect(opts.app)},
        domain: #{inspect(opts.domain)},
        data_layer: #{data_layer_module(opts.data_layer)},
        extensions: [AshFeatureFlags.AuditResource]

      #{data_layer_section(opts, "feature_flag_audits")}
      """
    end

    defp add_if(list, true, item), do: list ++ [item]
    defp add_if(list, _, _item), do: list

    defp data_layer_module("postgres"), do: "AshPostgres.DataLayer"
    defp data_layer_module("sqlite"), do: "AshSqlite.DataLayer"
    defp data_layer_module("mnesia"), do: "Ash.DataLayer.Mnesia"
    defp data_layer_module(_), do: "Ash.DataLayer.Ets"

    defp data_layer_section(%{data_layer: "postgres", repo: repo}, table) do
      """
      postgres do
        table #{inspect(table)}
        repo #{inspect(repo)}
      end
      """
    end

    defp data_layer_section(%{data_layer: "sqlite", repo: repo}, table) do
      """
      sqlite do
        table #{inspect(table)}
        repo #{inspect(repo)}
      end
      """
    end

    defp data_layer_section(_opts, _table), do: ""

    # -- instance, config, supervision tree --------------------------------------

    @doc """
    Creates the instance module, its configuration in `config/config.exs`
    (store, cache, propagation; existing keys are kept) and adds it to the
    application's children after the repo and the PubSub.
    """
    @spec add_instance(Igniter.t(), opts()) :: Igniter.t()
    def add_instance(igniter, opts) do
      {igniter, _created?} =
        create_module_once(igniter, opts.instance, """
        @moduledoc \"\"\"
        Feature flags of #{inspect(opts.app)}, read from `#{inspect(opts.resource)}`.

            #{inspect(opts.instance)}.enabled?(:new_checkout, actor: current_user)
            #{inspect(opts.instance)}.value(:checkout_theme, "classic", actor: current_user)

        Store, cache and propagation are configured under `config #{inspect(opts.app)}, #{inspect(opts.instance)}`.
        \"\"\"
        use AshFeatureFlags, otp_app: #{inspect(opts.app)}
        """)

      igniter
      |> configure_instance(opts)
      |> Igniter.Project.Application.add_new_child(opts.instance, after: &start_after?(&1, opts))
      |> Igniter.Project.Formatter.import_dep(:ash_feature_flags)
    end

    defp start_after?(module, opts) do
      module in [opts.repo, Phoenix.PubSub, pubsub_module(opts), Redix, Cachex] or
        List.last(Module.split(module)) == "Telemetry"
    rescue
      _ -> false
    end

    defp configure_instance(igniter, opts) do
      [
        store: "{AshFeatureFlags.Store.Ash, resource: #{inspect(opts.resource)}}",
        cache: cache_code(opts),
        propagation:
          "[" <> Enum.map_join(opts.propagation, ", ", &propagation_code(&1, opts)) <> "]"
      ]
      |> Enum.reduce(igniter, fn {key, code}, igniter ->
        Igniter.Project.Config.configure_new(
          igniter,
          "config.exs",
          opts.app,
          [opts.instance, key],
          {:code, Sourceror.parse_string!(code)}
        )
      end)
      |> cache_notice(opts)
    end

    @doc "The configuration code of the chosen cache adapter."
    @spec cache_code(opts()) :: String.t()
    def cache_code(%{cache: "none"}), do: "nil"
    def cache_code(%{cache: "ets"}), do: "{AshFeatureFlags.Cache.ETS, []}"
    def cache_code(%{cache: "persistent_term"}), do: "{AshFeatureFlags.Cache.PersistentTerm, []}"

    def cache_code(%{cache: "redis"}),
      do: ~s({AshFeatureFlags.Cache.Redis, url: "redis://localhost:6379"})

    def cache_code(%{cache: "valkey"}),
      do: ~s({AshFeatureFlags.Cache.Valkey, url: "redis://localhost:6379"})

    def cache_code(%{cache: "cachex"}), do: "{AshFeatureFlags.Cache.Cachex, []}"

    def cache_code(%{cache: "nebulex", app: app}),
      do:
        "{AshFeatureFlags.Cache.Nebulex, cache: #{inspect(Module.concat([Macro.camelize(to_string(app)), "Cache"]))}}"

    def cache_code(%{cache: "tiered"}),
      do:
        ~s({AshFeatureFlags.Cache.Tiered, l1: {AshFeatureFlags.Cache.ETS, []}, l2: {AshFeatureFlags.Cache.Redis, url: "redis://localhost:6379"}})

    defp cache_notice(igniter, %{cache: cache}) when cache in ["redis", "valkey", "tiered"] do
      Igniter.add_notice(igniter, """
      ash_feature_flags: the #{cache} cache points at redis://localhost:6379 in config/config.exs.
      Set the production URL in config/runtime.exs.
      """)
    end

    defp cache_notice(igniter, %{cache: "nebulex"} = opts) do
      Igniter.add_notice(
        igniter,
        "ash_feature_flags: #{cache_code(opts)} expects a Nebulex cache module; define it or change `cache:`."
      )
    end

    defp cache_notice(igniter, _opts), do: igniter

    @doc "The configuration code of one propagation adapter."
    @spec propagation_code(String.t(), opts()) :: String.t()
    def propagation_code("pg", _opts), do: "AshFeatureFlags.Propagation.PG"

    def propagation_code("phoenix_pubsub", opts),
      do: "{AshFeatureFlags.Propagation.PhoenixPubSub, pubsub: #{inspect(pubsub_module(opts))}}"

    def propagation_code("redis", _opts),
      do: ~s({AshFeatureFlags.Propagation.Redis, url: "redis://localhost:6379"})

    defp pubsub_module(opts), do: Module.concat([Macro.camelize(to_string(opts.app)), "PubSub"])

    # -- web: router, GraphQL schema, JSON:API router, TypeScript RPC ------------

    @doc "Adds the LiveView dashboard route (`--dashboard`)."
    @spec add_dashboard(Igniter.t(), opts()) :: Igniter.t()
    def add_dashboard(igniter, opts) do
      code = "#{@dashboard_macro} \"/feature-flags\", instance: #{inspect(opts.instance)}"

      with_router(igniter, "the feature flag dashboard", code, fn igniter, router ->
        if router_calls?(igniter, router, @dashboard_macro) do
          igniter
        else
          igniter
          |> import_in_router(router, @dashboard_router)
          |> Igniter.Libs.Phoenix.append_to_scope("/admin", code,
            router: router,
            with_pipelines: pipelines(igniter, router, :browser),
            placement: :after
          )
          |> Igniter.add_notice("""
          ash_feature_flags: the dashboard is mounted at /admin/feature-flags in #{inspect(router)}.
          Protect it: pipe it through your admin authentication and pass `on_mount:` to #{@dashboard_macro}.
          """)
        end
      end)
    end

    @doc "Forwards the JSON endpoints (Server-Sent Events, OFREP, snapshot) to `AshFeatureFlags.Plug` (`--sse`)."
    @spec add_sse(Igniter.t(), opts()) :: Igniter.t()
    def add_sse(igniter, opts) do
      code = "forward \"/feature-flags\", #{inspect(@plug)}, instance: #{inspect(opts.instance)}"

      with_router(igniter, "the feature flag SSE/OFREP endpoints", code, fn igniter, router ->
        if forwards_to?(igniter, router, @plug) do
          igniter
        else
          Igniter.Libs.Phoenix.append_to_scope(igniter, "/", code,
            router: router,
            with_pipelines: pipelines(igniter, router, :api),
            placement: :after
          )
        end
      end)
    end

    defp with_router(igniter, what, code, fun) do
      case Igniter.Libs.Phoenix.select_router(igniter, "Which router should serve #{what}?") do
        {igniter, nil} ->
          Igniter.add_warning(igniter, """
          No Phoenix router found, so #{what} was not added. Add this to your router:

              #{code}
          """)

        {igniter, router} ->
          fun.(igniter, router)
      end
    end

    defp pipelines(igniter, router, name) do
      case Igniter.Libs.Phoenix.has_pipeline(igniter, router, name) do
        {_igniter, true} -> [name]
        _ -> nil
      end
    end

    defp router_calls?(igniter, router, name) do
      case IgniterModule.find_module(igniter, router) do
        {:ok, {_igniter, _source, zipper}} ->
          match?({:ok, _}, Igniter.Code.Function.move_to_function_call(zipper, name, :any))

        _ ->
          false
      end
    end

    defp forwards_to?(igniter, router, plug) do
      case IgniterModule.find_module(igniter, router) do
        {:ok, {_igniter, _source, zipper}} ->
          match?(
            {:ok, _},
            Igniter.Code.Function.move_to_function_call(
              zipper,
              :forward,
              [2, 3],
              &Igniter.Code.Function.argument_equals?(&1, 1, plug)
            )
          )

        _ ->
          false
      end
    end

    defp import_in_router(igniter, router, module) do
      IgniterModule.find_and_update_module!(igniter, router, fn zipper ->
        imported? =
          match?(
            {:ok, _},
            Igniter.Code.Function.move_to_function_call(
              zipper,
              :import,
              [1, 2],
              &Igniter.Code.Function.argument_equals?(&1, 0, module)
            )
          )

        if imported? do
          {:ok, zipper}
        else
          case Igniter.Libs.Phoenix.move_to_router_use(igniter, zipper) do
            {:ok, zipper} ->
              {:ok,
               Igniter.Code.Common.add_code(zipper, "import #{inspect(module)}",
                 placement: :after
               )}

            :error ->
              {:warning,
               "Could not add `import #{inspect(module)}` to #{inspect(router)}; add it manually."}
          end
        end
      end)
    end

    @doc """
    Wires GraphQL (`--graphql`): the resource gets `AshGraphql.Resource` (see
    `flag_resource_body/1`), the domain `AshGraphql.Domain`, and every
    `use AshGraphql` schema lists the domain and imports `AshFeatureFlags.GraphQL`.
    """
    @spec add_graphql(Igniter.t(), opts()) :: Igniter.t()
    def add_graphql(igniter, opts) do
      igniter =
        Spark.Igniter.add_extension(
          igniter,
          opts.domain,
          Ash.Domain,
          :extensions,
          AshGraphql.Domain
        )

      case modules_using(igniter, AshGraphql) do
        {igniter, []} ->
          Igniter.add_warning(igniter, """
          No AshGraphql schema found. Run `mix igniter.install ash_graphql`, then add
          #{inspect(opts.domain)} to its `domains` and `import_types #{inspect(@graphql_types)}`.
          """)

        {igniter, schemas} ->
          Enum.reduce(schemas, igniter, fn schema, igniter ->
            igniter
            |> IgniterModule.find_and_update_module!(
              schema,
              &add_to_use_list(&1, AshGraphql, :domains, opts.domain)
            )
            |> IgniterModule.find_and_update_module!(schema, &add_import_types/1)
            |> IgniterModule.find_and_update_module!(schema, &add_subscription_fields/1)
          end)
      end
    end

    defp add_import_types(zipper) do
      case Igniter.Code.Function.move_to_function_call_in_current_scope(
             zipper,
             :import_types,
             [1, 2],
             &Igniter.Code.Function.argument_equals?(&1, 0, @graphql_types)
           ) do
        {:ok, _} ->
          {:ok, zipper}

        :error ->
          case Igniter.Code.Module.move_to_use(zipper, AshGraphql) do
            {:ok, use_zipper} ->
              {:ok,
               Igniter.Code.Common.add_code(use_zipper, "import_types #{inspect(@graphql_types)}",
                 placement: :after
               )}

            :error ->
              {:ok, zipper}
          end
      end
    end

    # The schema's `subscription do ... end` block imports the library's
    # subscription fields; schemas without one are left alone.
    defp add_subscription_fields(zipper) do
      with {:ok, subscription} <-
             Igniter.Code.Function.move_to_function_call_in_current_scope(
               zipper,
               :subscription,
               1
             ),
           {:ok, block} <- Igniter.Code.Common.move_to_do_block(subscription),
           :error <-
             Igniter.Code.Function.move_to_function_call_in_current_scope(
               block,
               :import_fields,
               [1, 2],
               &Igniter.Code.Function.argument_equals?(&1, 0, @graphql_subscription_fields)
             ) do
        {:ok,
         Igniter.Code.Common.add_code(
           block,
           "import_fields #{inspect(@graphql_subscription_fields)}"
         )}
      else
        _ -> {:ok, zipper}
      end
    end

    @doc """
    Wires JSON:API (`--json-api`): the resource gets `AshJsonApi.Resource` with
    `/feature_flags` routes (see `flag_resource_body/1`), the domain
    `AshJsonApi.Domain`, and every `use AshJsonApi.Router` lists the domain.
    """
    @spec add_json_api(Igniter.t(), opts()) :: Igniter.t()
    def add_json_api(igniter, opts) do
      igniter =
        Spark.Igniter.add_extension(
          igniter,
          opts.domain,
          Ash.Domain,
          :extensions,
          AshJsonApi.Domain
        )

      case modules_using(igniter, AshJsonApi.Router) do
        {igniter, []} ->
          Igniter.add_warning(igniter, """
          No AshJsonApi router found. Run `mix igniter.install ash_json_api`, then add
          #{inspect(opts.domain)} to its `domains`.
          """)

        {igniter, routers} ->
          Enum.reduce(routers, igniter, fn router, igniter ->
            IgniterModule.find_and_update_module!(
              igniter,
              router,
              &add_to_use_list(&1, AshJsonApi.Router, :domains, opts.domain)
            )
          end)
      end
    end

    @doc """
    Wires TypeScript RPC (`--typescript`): the domain gets `AshTypescript.Rpc` and a
    `typescript_rpc` entry exposing `list_feature_flags` and `evaluate_feature_flags`.
    """
    @spec add_typescript(Igniter.t(), opts()) :: Igniter.t()
    def add_typescript(igniter, opts) do
      rpc_resource = """
      resource #{inspect(opts.resource)} do
        rpc_action :list_feature_flags, :read
        rpc_action :evaluate_feature_flag, :evaluate
        rpc_action :evaluate_feature_flags, :evaluate_all
      end
      """

      igniter
      |> Spark.Igniter.add_extension(opts.domain, Ash.Domain, :extensions, AshTypescript.Rpc)
      |> IgniterModule.find_and_update_module!(opts.domain, fn zipper ->
        case Igniter.Code.Function.move_to_function_call_in_current_scope(
               zipper,
               :typescript_rpc,
               1
             ) do
          :error ->
            {:ok, Igniter.Code.Common.add_code(zipper, "typescript_rpc do\n#{rpc_resource}end")}

          {:ok, section} ->
            {:ok, block} = Igniter.Code.Common.move_to_do_block(section)

            case Igniter.Code.Function.move_to_function_call_in_current_scope(
                   block,
                   :resource,
                   [1, 2],
                   &Igniter.Code.Function.argument_equals?(&1, 0, opts.resource)
                 ) do
              {:ok, _} -> {:ok, zipper}
              :error -> {:ok, Igniter.Code.Common.add_code(block, rpc_resource)}
            end
        end
      end)
    end

    defp modules_using(igniter, module) do
      IgniterModule.find_all_matching_modules(igniter, fn _name, zipper ->
        match?({:ok, _}, Igniter.Code.Module.move_to_use(zipper, module))
      end)
    end

    # Appends `value` to the list under `key` in `use module, key: [...]`.
    defp add_to_use_list(zipper, module, key, value) do
      with {:ok, zipper} <- Igniter.Code.Module.move_to_use(zipper, module),
           {:ok, zipper} <- Igniter.Code.Function.move_to_nth_argument(zipper, 1),
           {:ok, zipper} <- Igniter.Code.Keyword.get_key(zipper, key),
           {:ok, zipper} <- Igniter.Code.List.append_new_to_list(zipper, value) do
        {:ok, zipper}
      else
        _ ->
          {:warning,
           "Could not add #{inspect(value)} to `#{key}` of `use #{inspect(module)}`; add it manually."}
      end
    end
  end
end
