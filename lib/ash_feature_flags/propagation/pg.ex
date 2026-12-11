defmodule AshFeatureFlags.Propagation.PG do
  @moduledoc """
  Propagates flag changes to every node of a BEAM cluster with OTP's `:pg`.
  No Phoenix and no external service needed; it works with whatever connects
  your nodes (libcluster, DNS clustering, `Node.connect/1`).

      config :my_app, MyApp.Flags,
        store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
        cache: AshFeatureFlags.Cache.ETS,
        propagation: [AshFeatureFlags.Propagation.PG]

  Each node running the instance starts one member process that joins the
  group `{AshFeatureFlags, Instance}`. When a flag changes on a node,
  `broadcast/2` sends the event (as an Erlang term, so the flag definition
  travels intact) to the members on the *other* nodes. A member that receives
  an event hands it to `AshFeatureFlags.Instance.receive_remote/2`, which
  drops duplicates and stale versions, invalidates the node's cache and
  notifies local subscribers; it never re-broadcasts.

  Nodes that join later find the group through `:pg` automatically, and a node
  that leaves is removed from it.

  Options:

    * `:scope` - the `:pg` scope. By default each instance runs its own scope
      process named `<Instance>.PGScope`, which every node of the cluster
      starts with the same name. Pass a scope you start yourself (for example
      `:pg`, started by the kernel with `start_pg: true`) to share one.
  """

  @behaviour AshFeatureFlags.Propagation

  use GenServer
  require Logger

  alias AshFeatureFlags.{Event, Instance}

  @doc false
  @impl AshFeatureFlags.Propagation
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    instance = Keyword.fetch!(opts, :instance)
    {scope, own_scope?} = scope(opts)

    children =
      if(own_scope?, do: [%{id: :pg_scope, start: {:pg, :start_link, [scope]}}], else: []) ++
        [
          %{
            id: :member,
            start:
              {GenServer, :start_link,
               [__MODULE__, {instance, scope}, [name: member_name(instance)]]}
          }
        ]

    %{
      id: {__MODULE__, instance},
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  @impl AshFeatureFlags.Propagation
  @spec broadcast(keyword(), Event.t()) :: :ok
  def broadcast(opts, %Event{} = event) do
    instance = Keyword.fetch!(opts, :instance)
    {scope, _} = scope(opts)
    me = node()

    for pid <- :pg.get_members(scope, group(instance)), node(pid) != me do
      send(pid, {__MODULE__, event})
    end

    :ok
  end

  @doc "Returns the member pids of the instance's group on every connected node."
  @spec members(module(), keyword()) :: [pid()]
  def members(instance, opts \\ []) do
    {scope, _} = scope(Keyword.put(opts, :instance, instance))
    :pg.get_members(scope, group(instance))
  end

  defp scope(opts) do
    case Keyword.fetch(opts, :scope) do
      {:ok, scope} -> {scope, false}
      :error -> {Module.concat(Keyword.fetch!(opts, :instance), PGScope), true}
    end
  end

  defp group(instance), do: {AshFeatureFlags, instance}
  defp member_name(instance), do: Module.concat(instance, PGMember)

  # -- member process ------------------------------------------------------------

  @impl GenServer
  def init({instance, scope}) do
    :ok = :pg.join(scope, group(instance), self())
    {:ok, %{instance: instance, scope: scope}}
  end

  @impl GenServer
  def handle_info({__MODULE__, %Event{} = event}, state) do
    try do
      Instance.receive_remote(state.instance, event)
    catch
      kind, reason ->
        Logger.warning(
          "[ash_feature_flags] #{inspect(state.instance)} failed to apply a remote event: " <>
            Exception.format_banner(kind, reason)
        )
    end

    {:noreply, state}
  end

  def handle_info(message, state) do
    Logger.debug("[ash_feature_flags] #{inspect(__MODULE__)} ignored #{inspect(message)}")
    {:noreply, state}
  end
end
