defmodule AshFeatureFlags.CacheProp.Cluster do
  @moduledoc """
  Helpers for multi-node propagation tests with OTP's `:peer`.

      AshFeatureFlags.CacheProp.Cluster.ensure_distributed!()
      {peer, node} = AshFeatureFlags.CacheProp.Cluster.start_peer("a")
      :ok = AshFeatureFlags.CacheProp.Cluster.start_instance(node, MyInstance, store: ..., cache: ...)

  The functions that run on a peer live in this module (compiled into
  `test/support`), because closures defined in `.exs` test files do not exist
  on other nodes.
  """

  alias AshFeatureFlags.Instance

  @doc "Makes the test node distributed (starting epmd if needed)."
  @spec ensure_distributed!() :: node()
  def ensure_distributed! do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"cache_prop_test_#{System.unique_integer([:positive])}@127.0.0.1"

      case Node.start(name, name_domain: :longnames) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end
    end

    node()
  end

  @doc """
  Starts a peer node with the test node's code paths, starts `:ash_feature_flags`
  on it, and returns `{peer_pid, node}`. The peer is not linked; stop it with
  `stop_peer/1`.
  """
  @spec start_peer(String.t()) :: {pid(), node()}
  def start_peer(prefix) do
    name = :"cache_prop_#{prefix}_#{System.unique_integer([:positive])}"

    {:ok, peer, node} =
      :peer.start(%{
        name: name,
        host: ~c"127.0.0.1",
        longnames: true,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
    :ok = :erpc.call(node, __MODULE__, :boot, [Application.get_all_env(:logger)])
    {peer, node}
  end

  @doc "Stops a peer started with `start_peer/1`."
  def stop_peer(peer) do
    :peer.stop(peer)
  catch
    :exit, _ -> :ok
  end

  @doc false
  def boot(logger_env) do
    Application.load(:logger)
    for {k, v} <- logger_env, do: Application.put_env(:logger, k, v)
    {:ok, _} = Application.ensure_all_started(:ash_feature_flags)
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    Logger.configure(level: Keyword.get(logger_env, :level, :warning))
    :ok
  end

  @doc "Starts an instance (or any child spec) under the application supervisor of `node`."
  def start_instance(node, instance, opts) do
    :erpc.call(node, __MODULE__, :start_child, [instance.child_spec(opts)])
  end

  @doc "Starts `{Phoenix.PubSub, name: name}` on `node`."
  def start_pubsub(node, name) do
    :erpc.call(node, __MODULE__, :start_child, [
      Supervisor.child_spec({Phoenix.PubSub, name: name}, id: name)
    ])
  end

  @doc false
  def start_child(spec) do
    case Supervisor.start_child(AshFeatureFlags.Supervisor, spec) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  @doc "Stops a child started with `start_instance/3` or `start_pubsub/2`."
  def stop_child(node, id) do
    :erpc.call(node, Supervisor, :terminate_child, [AshFeatureFlags.Supervisor, id])
    :erpc.call(node, Supervisor, :delete_child, [AshFeatureFlags.Supervisor, id])
  catch
    _, _ -> :ok
  end

  @doc """
  Blocks (on the calling node) until `group` in `scope` has at least `count`
  members, using `:pg` monitors rather than polling.
  """
  def await_members(scope, group, count, timeout \\ 5_000) do
    {ref, members} = :pg.monitor(scope, group)

    try do
      await_members_loop(ref, length(members), count, timeout)
    after
      :pg.demonitor(scope, ref)
    end
  end

  defp await_members_loop(_ref, have, count, _timeout) when have >= count, do: :ok

  defp await_members_loop(ref, have, count, timeout) do
    receive do
      {^ref, :join, _group, pids} -> await_members_loop(ref, have + length(pids), count, timeout)
      {^ref, :leave, _group, pids} -> await_members_loop(ref, have - length(pids), count, timeout)
    after
      timeout -> {:error, {:timeout, have}}
    end
  end

  @doc """
  Spawns a process on `node` that subscribes to the instance and forwards
  every event to `to` as `{:peer_event, node, event}`. Returns once subscribed.
  """
  def forward_events(node, instance, to) do
    pid = Node.spawn(node, __MODULE__, :forwarder, [instance, to])

    receive do
      {:forwarder_ready, ^pid} -> pid
    after
      5_000 -> raise "forwarder on #{node} did not start"
    end
  end

  @doc false
  def forwarder(instance, to) do
    :ok = instance.subscribe()
    send(to, {:forwarder_ready, self()})
    forward_loop(instance, to)
  end

  defp forward_loop(instance, to) do
    receive do
      {:ash_feature_flags, ^instance, event} ->
        send(to, {:peer_event, node(), event})
        forward_loop(instance, to)

      :stop ->
        :ok
    end
  end

  @doc "Forwards a telemetry event emitted on `node` to `to` as `{:peer_telemetry, node, event, metadata}`."
  def attach_telemetry(node, event, to) do
    :ok =
      :erpc.call(node, :telemetry, :attach, [
        {__MODULE__, to, event},
        event,
        &__MODULE__.handle_telemetry/4,
        to
      ])
  end

  @doc false
  def handle_telemetry(event, _measurements, metadata, to) do
    send(to, {:peer_telemetry, node(), event, metadata})
  end

  @doc "Reads the instance's cache on `node`."
  def cache_get(node, instance, key),
    do: :erpc.call(node, __MODULE__, :local_cache_get, [instance, key])

  @doc "Writes the instance's cache on `node`."
  def cache_put(node, instance, key, value),
    do: :erpc.call(node, __MODULE__, :local_cache_put, [instance, key, value])

  @doc false
  def local_cache_get(instance, key) do
    rt = Instance.runtime!(instance)
    rt.cache.get(rt.cache_state, key)
  end

  @doc false
  def local_cache_put(instance, key, value) do
    rt = Instance.runtime!(instance)
    rt.cache.put(rt.cache_state, key, value, :infinity)
  end

  @doc "Runs several `put_flag/1` calls on `node`, in order, from one process."
  def put_flags(node, instance, attrs_list) do
    :erpc.call(node, Enum, :map, [attrs_list, &instance.put_flag/1])
  end
end

for name <- ~w(PGFlags PubSubFlags MultiFlags StaleFlags RedisFlags RedisJsonFlags) do
  defmodule Module.concat(AshFeatureFlags.CacheProp.Dist, name) do
    @moduledoc """
    A flags instance used by the multi-node propagation tests; it is
    configured when started (`start_instance/3`).

        AshFeatureFlags.CacheProp.Cluster.start_instance(node, __MODULE__, store: ..., cache: ...)
    """
    use AshFeatureFlags
  end
end
