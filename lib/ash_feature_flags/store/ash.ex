defmodule AshFeatureFlags.Store.Ash do
  @moduledoc """
  Reads and writes flags through a resource that uses
  `AshFeatureFlags.Resource`, on any data layer Ash supports (Postgres, SQLite,
  MySQL, ETS, Mnesia, ...).

      use AshFeatureFlags,
        otp_app: :my_app,
        store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag}

  Options:

    * `:resource` (required) - the flag resource.
    * `:read_action` - read action used to load flags (default: primary read).
    * `:authorize?` - authorize reads with the evaluation context's actor
      (default `false`: flag definitions are configuration, and evaluation
      results are what users see). Enabling this bypasses the instance's result
      cache, including negative entries and lists, so every read is authorized.
    * `:actor` - actor used for reads when `authorize?` is true and none is in
      the context.

  Writes (`put_flag/3`, `delete_flag/3`) go through the resource actions with
  the `:actor` given to them, so policies apply. Every write, from this store,
  from the LiveView dashboard, from GraphQL or JSON:API, or from your own code,
  goes through the resource's notifier and reaches every bound instance.

  Multitenancy: the context's `tenant` is passed to every read and write.

  Authorized reads advertise the `:actor_authorization` store capability.
  Composites containing this store also bypass result caching, including
  remote evaluations. Permission changes visible to the policy take effect on
  subsequent reads without a flag change event or a cache refresh. Authorization
  of an already-running read still follows Ash and the resource's data layer.
  """

  @behaviour AshFeatureFlags.Store

  require Ash.Query
  alias AshFeatureFlags.Flag

  @impl true
  def init(opts) do
    resource = Keyword.fetch!(opts, :resource)

    unless AshFeatureFlags.Resource.Info.flag_resource?(resource) do
      raise ArgumentError,
            "#{inspect(resource)} does not use the AshFeatureFlags.Resource extension"
    end

    instance = Keyword.fetch!(opts, :instance)
    AshFeatureFlags.Resource.bind(resource, instance)

    {:ok,
     %{
       resource: resource,
       instance: instance,
       read_action:
         Keyword.get(opts, :read_action) ||
           Ash.Resource.Info.primary_action!(resource, :read).name,
       authorize?: Keyword.get(opts, :authorize?, false),
       actor: Keyword.get(opts, :actor)
     }}
  end

  @impl true
  def capabilities(state) do
    capabilities = [:list, :write, :local_evaluation]

    if state.authorize?, do: [:actor_authorization | capabilities], else: capabilities
  end

  @impl true
  def children(state, instance) do
    [{AshFeatureFlags.Store.Ash.Binding, {state.resource, instance}}]
  end

  @impl true
  def fetch_flag(state, key, ctx) do
    state.resource
    |> Ash.Query.for_read(state.read_action, %{}, read_opts(state, ctx))
    |> Ash.Query.filter(key == ^key)
    |> Ash.read_one()
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, record} -> {:ok, Flag.from_record(record)}
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def list_flags(state, ctx) do
    state.resource
    |> Ash.Query.for_read(state.read_action, %{}, read_opts(state, ctx))
    |> Ash.Query.sort(key: :asc)
    |> Ash.read(page: false)
    |> case do
      {:ok, records} -> {:ok, Enum.map(records, &Flag.from_record/1)}
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def put_flag(state, attrs, opts) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    key = attrs["key"] |> to_string()
    tenant = opts[:tenant]

    action_opts = [
      actor: opts[:actor],
      tenant: tenant,
      authorize?: Keyword.get(opts, :authorize?, not is_nil(opts[:actor]))
    ]

    fields = Enum.map(AshFeatureFlags.Resource.writable_fields(), &Atom.to_string/1)
    input = Map.take(attrs, fields)

    existing =
      state.resource
      |> Ash.Query.for_read(state.read_action, %{}, action_opts)
      |> Ash.Query.filter(key == ^key)
      |> Ash.read_one()

    result =
      case existing do
        {:ok, nil} ->
          state.resource |> Ash.Changeset.for_create(:create, input, action_opts) |> Ash.create()

        {:ok, record} ->
          record
          |> Ash.Changeset.for_update(:update, Map.delete(input, "key"), action_opts)
          |> Ash.update()

        {:error, error} ->
          {:error, error}
      end

    case result do
      {:ok, record} -> {:ok, Flag.from_record(record)}
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def delete_flag(state, key, opts) do
    action_opts = [
      actor: opts[:actor],
      tenant: opts[:tenant],
      authorize?: Keyword.get(opts, :authorize?, not is_nil(opts[:actor]))
    ]

    state.resource
    |> Ash.Query.for_read(state.read_action, %{}, action_opts)
    |> Ash.Query.filter(key == ^key)
    |> Ash.read_one()
    |> case do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, record} ->
        record |> Ash.Changeset.for_destroy(:destroy, %{}, action_opts) |> Ash.destroy()

      {:error, error} ->
        {:error, error}
    end
  end

  defp read_opts(state, ctx) do
    tenant = ctx && ctx.tenant

    if state.authorize? do
      [actor: (ctx && ctx.actor) || state.actor, tenant: tenant, authorize?: true]
    else
      [tenant: tenant, authorize?: false]
    end
  end
end

defmodule AshFeatureFlags.Store.Ash.Binding do
  @moduledoc false
  # Keeps the resource bound to the instance while the instance runs and
  # unbinds it on shutdown, so the notifier stops publishing to it.
  use GenServer

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init({resource, instance}) do
    Process.flag(:trap_exit, true)
    AshFeatureFlags.Resource.bind(resource, instance)
    {:ok, {resource, instance}}
  end

  @impl true
  def terminate(_reason, {resource, instance}) do
    AshFeatureFlags.Resource.unbind(resource, instance)
  end
end
