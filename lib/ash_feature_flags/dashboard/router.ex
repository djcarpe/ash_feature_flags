if Code.ensure_loaded?(Phoenix.LiveView) and Code.ensure_loaded?(AshPhoenix.Form) do
  defmodule AshFeatureFlags.Dashboard.Router do
    @schema [
      instance: [type: :atom, required: true, doc: "The instance module (`use AshFeatureFlags`)."],
      resource: [
        type: :atom,
        default: nil,
        doc:
          "The flag resource. Defaults to the resource of the instance's `AshFeatureFlags.Store.Ash` store."
      ],
      on_mount: [
        type: :any,
        default: [],
        doc:
          "`on_mount` hooks run before the dashboard's own (authentication, assigning the current user)."
      ],
      actor: [
        type: :any,
        default: nil,
        doc:
          "The actor for every Ash action: an assign name (`:current_user`), `&Mod.fun/1`, or " <>
            "`{Mod, :fun}` / `{Mod, :fun, args}`, called with the socket assigns."
      ],
      tenant: [
        type: :any,
        default: nil,
        doc: "The tenant for every action and evaluation, resolved like `:actor`."
      ],
      read_only?: [type: :boolean, default: false, doc: "Hide every write control."],
      live_socket_path: [
        type: :string,
        default: "/live",
        doc: "The path of the endpoint's LiveView socket."
      ],
      csp_nonce_assign_key: [
        type: :any,
        default: nil,
        doc: "Conn assign holding the CSP nonce: an atom, or `%{script: key, style: key}`."
      ],
      as: [
        type: :atom,
        default: :feature_flags_dashboard,
        doc: "Route helper and `live_session` name. Give each dashboard in a router its own."
      ],
      title: [type: :string, default: "Feature flags", doc: "The page title."]
    ]

    @moduledoc """
    Router macro that mounts the feature flag dashboard.

        defmodule MyAppWeb.Router do
          use MyAppWeb, :router
          import AshFeatureFlags.Dashboard.Router

          scope "/admin" do
            pipe_through [:browser, :require_admin]

            feature_flags_dashboard "/flags",
              instance: MyApp.Flags,
              actor: :current_user,
              on_mount: [{MyAppWeb.UserAuth, :ensure_admin}]
          end
        end

    Call it inside a scope that pipes through your browser pipeline (session,
    `fetch_live_flash`, `protect_from_forgery`), but outside any `live_session`:
    the macro defines its own `live_session` so the dashboard can bring its own
    root layout and `on_mount` hooks. It defines these routes under `path`:

      * `GET /js-:md5` - the dashboard's JavaScript (Phoenix + LiveView client)
      * `live /` - flag list
      * `live /new` - create a flag
      * `live /flags/:key` - flag overview and evaluation preview
      * `live /flags/:key/edit` - edit form
      * `live /flags/:key/audit` - audit log (when the resource has an audit resource)

    ## Options

    #{Spark.Options.docs(@schema)}


    Options are compiled into the router, so functions must be remote
    captures (`&MyApp.Auth.dashboard_actor/1`), not anonymous functions.
    """

    @doc """
    Mounts the dashboard at `path`. See the module documentation for options.
    """
    defmacro feature_flags_dashboard(path, opts \\ []) do
      opts =
        if Macro.quoted_literal?(opts) do
          Macro.prewalk(opts, &expand_alias(&1, __CALLER__))
        else
          opts
        end

      quote bind_quoted: [path: path, opts: opts] do
        prefix = Phoenix.Router.scoped_path(__MODULE__, path)

        {session_name, session_opts, route_opts, asset_as} =
          AshFeatureFlags.Dashboard.Router.__options__(prefix, opts)

        scope path, alias: false, as: false do
          import Phoenix.Router, only: [get: 4]
          import Phoenix.LiveView.Router, only: [live: 4, live_session: 3]

          get "/js-:md5", AshFeatureFlags.Dashboard.Assets, :js, as: asset_as

          live_session session_name, session_opts do
            live "/", AshFeatureFlags.Dashboard.IndexLive, :index, route_opts
            live "/new", AshFeatureFlags.Dashboard.FlagLive, :new, route_opts
            live "/flags/:key", AshFeatureFlags.Dashboard.FlagLive, :show, route_opts
            live "/flags/:key/edit", AshFeatureFlags.Dashboard.FlagLive, :edit, route_opts
            live "/flags/:key/audit", AshFeatureFlags.Dashboard.FlagLive, :audit, route_opts
          end
        end
      end
    end

    defp expand_alias({:__aliases__, _, _} = alias, env),
      do: Macro.expand(alias, %{env | function: {:feature_flags_dashboard, 2}})

    defp expand_alias(other, _env), do: other

    @doc false
    # Validates the options at router compile time and returns the
    # live_session name, live_session options, live route options and the
    # asset route's helper name.
    def __options__(prefix, opts) do
      opts =
        case Spark.Options.validate(opts, @schema) do
          {:ok, opts} ->
            opts

          {:error, error} ->
            raise ArgumentError, "feature_flags_dashboard: " <> Exception.message(error)
        end

      for key <- [:actor, :tenant] do
        check_resolver!(key, opts[key])
      end

      check_csp!(opts[:csp_nonce_assign_key])

      config = %{
        instance: opts[:instance],
        resource: opts[:resource],
        prefix: String.replace_suffix(prefix, "/", ""),
        read_only?: opts[:read_only?],
        actor: opts[:actor],
        tenant: opts[:tenant],
        live_socket_path: opts[:live_socket_path],
        csp_nonce_assign_key: opts[:csp_nonce_assign_key],
        title: opts[:title]
      }

      as = opts[:as]

      session_opts = [
        on_mount: List.wrap(opts[:on_mount]) ++ [{AshFeatureFlags.Dashboard.Hooks, config}],
        root_layout: {AshFeatureFlags.Dashboard.Layouts, :root}
      ]

      {as, session_opts, [as: as], :"#{as}_asset"}
    end

    defp check_resolver!(_key, nil), do: :ok
    defp check_resolver!(_key, name) when is_atom(name), do: :ok
    defp check_resolver!(_key, {mod, fun}) when is_atom(mod) and is_atom(fun), do: :ok

    defp check_resolver!(_key, {mod, fun, args})
         when is_atom(mod) and is_atom(fun) and is_list(args), do: :ok

    defp check_resolver!(key, fun) when is_function(fun, 1) do
      if Function.info(fun, :type) == {:type, :external} do
        :ok
      else
        raise ArgumentError,
              "feature_flags_dashboard: #{key}: anonymous functions cannot be compiled into the router; " <>
                "use a remote capture like &MyApp.Auth.dashboard_#{key}/1 or {MyApp.Auth, :dashboard_#{key}}"
      end
    end

    defp check_resolver!(key, other) do
      raise ArgumentError,
            "feature_flags_dashboard: #{key} must be an assign name, a 1-arity remote function capture, " <>
              "{module, function} or {module, function, args}, got: #{inspect(other)}"
    end

    defp check_csp!(nil), do: :ok
    defp check_csp!(key) when is_atom(key), do: :ok

    defp check_csp!(%{} = keys) do
      if Enum.all?(keys, fn {type, key} -> type in [:script, :style] and is_atom(key) end) do
        :ok
      else
        raise ArgumentError,
              "feature_flags_dashboard: csp_nonce_assign_key map takes :script and :style atom keys"
      end
    end

    defp check_csp!(other),
      do:
        raise(
          ArgumentError,
          "feature_flags_dashboard: invalid csp_nonce_assign_key #{inspect(other)}"
        )
  end
end
