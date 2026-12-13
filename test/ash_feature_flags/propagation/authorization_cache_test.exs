defmodule AshFeatureFlags.Propagation.AuthorizationCacheTest do
  use ExUnit.Case, async: false

  @moduletag :distributed
  @moduletag timeout: 120_000

  alias AshFeatureFlags.{Cache, Event, Instance, Propagation, Store}
  alias AshFeatureFlags.CacheProp.Cluster
  alias AshFeatureFlags.Test.Authorization

  alias AshFeatureFlags.Test.Authorization.{
    Actor,
    BlockingAshStore,
    DistributedBlockingFlags,
    DistributedFlags,
    Flag,
    IndependentFlags,
    Permissions
  }

  setup_all do
    was_alive? = Node.alive?()
    Cluster.ensure_distributed!()
    {peer_a, a} = Cluster.start_peer("authorization_a")
    {peer_b, b} = Cluster.start_peer("authorization_b")
    true = :erpc.call(a, Node, :connect, [b])

    on_exit(fn ->
      Cluster.stop_peer(peer_a)
      Cluster.stop_peer(peer_b)
      unless was_alive?, do: Node.stop()
    end)

    for peer <- [a, b] do
      :ok = :erpc.call(peer, Cluster, :start_child, [Permissions.child_spec([])])
      :erpc.call(peer, Authorization, :seed!, ["a", "private"])
      :erpc.call(peer, Authorization, :seed!, ["b", "private"])
    end

    %{a: a, b: b}
  end

  setup %{a: a, b: b} do
    allowed = struct(Actor, id: "allowed")
    denied = struct(Actor, id: "denied")

    for peer <- [a, b] do
      :ok = :erpc.call(peer, Permissions, :clear, [])
      :ok = :erpc.call(peer, Permissions, :grant, [allowed, ["private"]])
    end

    %{allowed: allowed, denied: denied}
  end

  test "PG invalidates positive, negative and list entries only for the affected tenant", ctx do
    %{a: a, b: b} = ctx
    instance = IndependentFlags
    start_everywhere(ctx, instance, {Store.Memory, flags: [%{key: "private", enabled: true}]})
    Cluster.forward_events(b, instance, self())

    for tenant <- ["a", "b"] do
      assert {:ok, %{enabled: true}} =
               :erpc.call(b, instance, :get_flag, ["private", [tenant: tenant]])

      assert {:error, :not_found} =
               :erpc.call(b, instance, :get_flag, ["missing", [tenant: tenant]])

      assert {:ok, [%{key: "private"}]} =
               :erpc.call(b, instance, :list_flags, [[tenant: tenant]])
    end

    # The peer sends invalidations, not replacement definitions. The payload
    # deliberately differs from node B's node-local Memory store.
    event_flag = AshFeatureFlags.Flag.new(key: "private", enabled: false, version: 2)

    for {type, key, flag} <- [
          {:updated, "private", event_flag},
          {:created, "missing", nil}
        ] do
      event = Event.new(instance, type, key: key, tenant: "a", version: 2, flag: flag, origin: a)
      assert :ok = :erpc.call(a, Instance, :publish, [instance, event])
      id = event.id
      assert_receive {:peer_event, ^b, %Event{id: ^id}}, 5_000
    end

    assert Cluster.cache_get(b, instance, {:flag, "a", "private"}) == :miss
    assert Cluster.cache_get(b, instance, {:flag, "a", "missing"}) == :miss
    assert Cluster.cache_get(b, instance, {:flags, "a"}) == :miss
    assert {:ok, %{enabled: true}} = Cluster.cache_get(b, instance, {:flag, "b", "private"})
    assert Cluster.cache_get(b, instance, {:flag, "b", "missing"}) == {:ok, :not_found}
    assert {:ok, [%{key: "private"}]} = Cluster.cache_get(b, instance, {:flags, "b"})

    assert {:ok, %{enabled: true}} =
             :erpc.call(b, instance, :get_flag, ["private", [tenant: "a"]])

    assert :ok = :erpc.call(a, instance, :refresh, [])
    assert_receive {:peer_event, ^b, %Event{type: :refreshed}}, 5_000

    for tenant <- ["a", "b"],
        key <- [{:flag, tenant, "private"}, {:flag, tenant, "missing"}, {:flags, tenant}] do
      assert Cluster.cache_get(b, instance, key) == :miss
    end
  end

  test "authorized reads recheck permissions and legacy cache entries cannot suppress remote events",
       ctx do
    %{a: a, b: b, allowed: allowed, denied: denied} = ctx
    instance = DistributedFlags
    start_everywhere(ctx, instance, {Store.Ash, resource: Flag, authorize?: true})
    Cluster.forward_events(b, instance, self())

    assert {:ok, %{key: "private"}} = get_flag(b, instance, allowed)
    assert {:ok, [%{key: "private"}]} = list_flags(b, instance, allowed)
    assert {:error, :not_found} = get_flag(b, instance, denied)
    assert {:ok, []} = list_flags(b, instance, denied)

    # Permission changes do not publish flag events. The identical actor term
    # must be reauthorized, even after successful reads on this peer.
    :ok = :erpc.call(b, Permissions, :grant, [allowed, []])
    assert {:error, :not_found} = get_flag(b, instance, allowed)
    assert {:ok, []} = list_flags(b, instance, allowed)
    refute_received {:peer_event, ^b, _}
    :ok = :erpc.call(b, Permissions, :grant, [allowed, ["private"]])
    assert {:ok, %{key: "private"}} = get_flag(b, instance, allowed)

    # A pre-upgrade/shared-cache entry may have a higher flag version. It must
    # neither authorize a caller nor make receive_remote/2 discard the event.
    legacy = AshFeatureFlags.Flag.new(key: "private", enabled: true, version: 100)
    :ok = Cluster.cache_put(b, instance, {:flag, "a", "private"}, legacy)
    :ok = Cluster.cache_put(b, instance, {:flags, "a"}, [legacy])
    assert {:error, :not_found} = get_flag(b, instance, denied)
    assert {:ok, []} = list_flags(b, instance, denied)

    event =
      Event.new(instance, :updated,
        key: "private",
        tenant: "a",
        version: 2,
        flag: %{legacy | version: 2},
        origin: a
      )

    assert :ok = :erpc.call(a, Instance, :publish, [instance, event])
    id = event.id
    assert_receive {:peer_event, ^b, %Event{id: ^id}}, 5_000
    assert Cluster.cache_get(b, instance, {:flag, "a", "private"}) == :miss
    assert Cluster.cache_get(b, instance, {:flags, "a"}) == :miss
    assert {:error, :not_found} = get_flag(b, instance, denied)
    assert {:ok, %{key: "private"}} = get_flag(b, instance, allowed)
  end

  for operation <- [:fetch, :list] do
    test "an authorized #{operation} finishing after remote invalidation cannot refill shared results",
         ctx do
      %{a: a, b: b, allowed: allowed, denied: denied} = ctx
      instance = DistributedBlockingFlags
      operation = unquote(operation)

      start_everywhere(
        ctx,
        instance,
        {BlockingAshStore, resource: Flag, authorize?: true, observer: self()}
      )

      Cluster.forward_events(b, instance, self())

      read =
        Task.async(fn ->
          opts = [tenant: "a", actor: allowed, attributes: %{barrier: true}]

          read(b, instance, operation, opts)
        end)

      assert_receive {:authorized_store_read, pid, ref, ^operation, "allowed"}, 5_000

      # The read already authorized before the revocation, so its own result is
      # permitted to complete. It must not become a later request's cached result.
      :ok = :erpc.call(b, Permissions, :grant, [allowed, []])
      event = Event.new(instance, :updated, key: "private", tenant: "a", version: 2, origin: a)
      assert :ok = :erpc.call(a, Instance, :publish, [instance, event])
      id = event.id
      assert_receive {:peer_event, ^b, %Event{id: ^id}}, 5_000
      send(pid, {:release_authorized_read, ref})

      assert_completed(operation, Task.await(read))

      assert {:error, :not_found} = get_flag(b, instance, allowed)
      assert {:error, :not_found} = get_flag(b, instance, denied)
      assert {:ok, []} = list_flags(b, instance, denied)
      assert Cluster.cache_get(b, instance, {:flag, "a", "private"}) == :miss
      assert Cluster.cache_get(b, instance, {:flags, "a"}) == :miss
    end
  end

  defp start_everywhere(%{a: a, b: b}, instance, store) do
    for peer <- [a, b] do
      :ok =
        Cluster.start_instance(peer, instance,
          store: store,
          cache: Cache.ETS,
          propagation: [Propagation.PG]
        )
    end

    on_exit(fn -> for peer <- [a, b], do: Cluster.stop_child(peer, instance) end)
    scope = Module.concat(instance, PGScope)

    for peer <- [a, b] do
      :ok = :erpc.call(peer, Cluster, :await_members, [scope, {AshFeatureFlags, instance}, 2])
    end
  end

  defp get_flag(peer, instance, actor),
    do: :erpc.call(peer, instance, :get_flag, ["private", [tenant: "a", actor: actor]])

  defp list_flags(peer, instance, actor),
    do: :erpc.call(peer, instance, :list_flags, [[tenant: "a", actor: actor]])

  defp read(peer, instance, :fetch, opts),
    do: :erpc.call(peer, instance, :get_flag, ["private", opts])

  defp read(peer, instance, :list, opts),
    do: :erpc.call(peer, instance, :list_flags, [opts])

  defp assert_completed(:fetch, result), do: assert({:ok, %{key: "private"}} = result)
  defp assert_completed(:list, result), do: assert({:ok, [%{key: "private"}]} = result)
end
