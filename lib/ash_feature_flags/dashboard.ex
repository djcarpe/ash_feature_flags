defmodule AshFeatureFlags.Dashboard do
  @moduledoc """
  The optional LiveView management page for feature flags.

  Mount it in your router with `AshFeatureFlags.Dashboard.Router.feature_flags_dashboard/2`:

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

  The page lists, searches, toggles, creates, edits, archives and deletes
  flags, previews evaluations for a context and shows the audit log. Writes go
  through the flag resource's Ash actions with the configured actor, so the
  resource's policies apply. See the dashboard guide (`documentation/dashboard.md`).

  This module is the per-connection dashboard state that the LiveViews keep in
  the `@aff` assign: the instance, the resource, whether writes are allowed,
  the actor and tenant used for every action, and the path prefix.
  """

  @type t :: %__MODULE__{
          instance: module(),
          resource: module() | nil,
          audit_resource: module() | nil,
          prefix: String.t(),
          read_only?: boolean(),
          read_only_reason: String.t() | nil,
          actor: term(),
          tenant: term(),
          title: String.t(),
          live_socket_path: String.t(),
          csp_nonce_assign_key:
            nil | atom() | %{optional(:script) => atom(), optional(:style) => atom()}
        }

  defstruct instance: nil,
            resource: nil,
            audit_resource: nil,
            prefix: "",
            read_only?: false,
            read_only_reason: nil,
            actor: nil,
            tenant: nil,
            title: "Feature flags",
            live_socket_path: "/live",
            csp_nonce_assign_key: nil

  @doc """
  Builds the dashboard state from the router configuration (as produced by
  `AshFeatureFlags.Dashboard.Router.__options__/3`) and the assigns of the
  LiveView socket (after the host's `on_mount` hooks ran).

  The instance must be started. The resource defaults to the one of the
  instance's `AshFeatureFlags.Store.Ash` store.
  """
  @spec build(map(), map()) :: t()
  def build(config, assigns) do
    instance = Map.fetch!(config, :instance)
    runtime = AshFeatureFlags.Instance.runtime!(instance)
    resource = config[:resource] || store_resource(runtime)

    {read_only?, reason} =
      cond do
        config[:read_only?] ->
          {true, "This dashboard is configured read-only."}

        :write not in runtime.capabilities ->
          {true, "Flags come from an external provider and are read-only here."}

        is_nil(resource) ->
          {true, "The store is not backed by an Ash resource, so flags are read-only here."}

        true ->
          {false, nil}
      end

    audit =
      with true <- not is_nil(resource),
           {:ok, audit} when not is_nil(audit) <-
             AshFeatureFlags.Resource.Info.feature_flags_audit_resource(resource) do
        audit
      else
        _ -> nil
      end

    %__MODULE__{
      instance: instance,
      resource: resource,
      audit_resource: audit,
      prefix: config[:prefix] || "",
      read_only?: read_only?,
      read_only_reason: reason,
      actor: resolve(config[:actor], assigns),
      tenant: resolve(config[:tenant], assigns),
      title: config[:title] || "Feature flags",
      live_socket_path: config[:live_socket_path] || "/live",
      csp_nonce_assign_key: config[:csp_nonce_assign_key]
    }
  end

  defp store_resource(%{store: AshFeatureFlags.Store.Ash, store_state: %{resource: resource}}),
    do: resource

  defp store_resource(_), do: nil

  @doc """
  Resolves an `actor:`/`tenant:` option against the socket assigns.

  Accepts `nil`, an assign name (atom), a 1-arity remote function capture
  (`&MyApp.Auth.actor/1`, called with the assigns), `{module, function}` or
  `{module, function, extra_args}` (called with the assigns first).
  """
  @spec resolve(term(), map()) :: term()
  def resolve(nil, _assigns), do: nil
  def resolve(name, assigns) when is_atom(name), do: Map.get(assigns, name)
  def resolve(fun, assigns) when is_function(fun, 1), do: fun.(assigns)

  def resolve({mod, fun}, assigns) when is_atom(mod) and is_atom(fun),
    do: apply(mod, fun, [assigns])

  def resolve({mod, fun, args}, assigns) when is_atom(mod) and is_atom(fun) and is_list(args),
    do: apply(mod, fun, [assigns | args])

  @doc """
  Builds a path inside the dashboard.

      path(aff, :index)                 #=> "/admin/flags"
      path(aff, :new)                   #=> "/admin/flags/new"
      path(aff, {:show, "beta.ui"})     #=> "/admin/flags/flags/beta.ui"
      path(aff, {:edit, key})           #=> "/admin/flags/flags/<key>/edit"
      path(aff, {:audit, key})          #=> "/admin/flags/flags/<key>/audit"
      path(aff, :index, %{"q" => "x"})  #=> "/admin/flags?q=x"
  """
  @spec path(t(), atom() | {atom(), String.t()}, map() | keyword()) :: String.t()
  def path(aff, route, query \\ %{})

  def path(%__MODULE__{prefix: prefix}, route, query) do
    base =
      case route do
        :index -> if prefix == "", do: "/", else: prefix
        :new -> prefix <> "/new"
        {:show, key} -> prefix <> "/flags/" <> encode(key)
        {:edit, key} -> prefix <> "/flags/" <> encode(key) <> "/edit"
        {:audit, key} -> prefix <> "/flags/" <> encode(key) <> "/audit"
      end

    query = query |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    case query do
      [] -> base
      query -> base <> "?" <> URI.encode_query(query)
    end
  end

  defp encode(key), do: URI.encode(to_string(key), &URI.char_unreserved?/1)

  @doc "Returns the CSP nonce for `type` (`:script` or `:style`) from the connection assigns, or nil."
  @spec csp_nonce(t() | nil, map(), :script | :style) :: String.t() | nil
  def csp_nonce(%__MODULE__{csp_nonce_assign_key: key}, conn_assigns, type) do
    case key do
      nil -> nil
      key when is_atom(key) -> Map.get(conn_assigns, key)
      %{} = keys -> keys |> Map.get(type) |> then(&(&1 && Map.get(conn_assigns, &1)))
    end
  end

  def csp_nonce(_, _, _), do: nil
end
