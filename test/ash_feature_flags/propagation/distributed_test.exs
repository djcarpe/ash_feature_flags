defmodule AshFeatureFlags.Propagation.DistributedTest do
  @moduledoc """
  Propagation between real BEAM nodes started with `:peer`. Each peer runs the
  same instance with its own Store.Memory and ETS cache, so a change made on
  node A reaches node B only through the propagation adapters.
  """
  use ExUnit.Case, async: false

  @moduletag :distributed
  @moduletag timeout: 120_000

  alias AshFeatureFlags.{Event, Flag}
  alias AshFeatureFlags.CacheProp.{Cluster, Dist}
  alias AshFeatureFlags.Propagation

  @pubsub AshFeatureFlags.CacheProp.Dist.PubSub

  setup_all do
    # Turn distribution back off afterwards: other tests (Mnesia) hang when the
    # node name changes under them.
    was_alive? = Node.alive?()
    Cluster.ensure_distributed!()
    {peer_a, a} = Cluster.start_peer("a")
    {peer_b, b} = Cluster.start_peer("b")
    true = :erpc.call(a, Node, :connect, [b])

    for node <- [a, b], do: :ok = Cluster.start_pubsub(node, @pubsub)

    :ok =
      :erpc.call(a, Cluster, :await_members, [
        Phoenix.PubSub,
        Module.concat(@pubsub, "Adapter"),
        2
      ])

    on_exit(fn ->
      Cluster.stop_peer(peer_a)
      Cluster.stop_peer(peer_b)
      unless was_alive?, do: Node.stop()
    end)

    %{a: a, b: b}
  end

  @flags [%{key: "beta", enabled: true}, %{key: "gamma", enabled: true}]

  defp start_everywhere(%{a: a, b: b}, instance, propagation) do
    for node <- [a, b] do
      :ok =
        Cluster.start_instance(node, instance,
          store: {AshFeatureFlags.Store.Memory, flags: @flags},
          cache: AshFeatureFlags.Cache.ETS,
          propagation: propagation
        )
    end

    on_exit(fn -> for node <- [a, b], do: Cluster.stop_child(node, instance) end)

    if Enum.any?(propagation, &match?(Propagation.PG, Propagation.normalize(&1) |> elem(0))) do
      scope = Module.concat(instance, PGScope)
      :ok = :erpc.call(a, Cluster, :await_members, [scope, {AshFeatureFlags, instance}, 2])
      :ok = :erpc.call(b, Cluster, :await_members, [scope, {AshFeatureFlags, instance}, 2])
    end

    if Enum.any?(propagation, &match?({Propagation.Redis, _}, &1)) do
      for node <- [a, b],
          do: :ok = :erpc.call(node, Propagation.Redis, :await_subscribed, [instance])
    end

    :ok
  end

  # Warms node B's cache with the flag and checks it is there.
  defp warm(node, instance, key) do
    assert :erpc.call(node, instance, :enabled?, [key])
    assert {:ok, %Flag{key: ^key}} = Cluster.cache_get(node, instance, {:flag, nil, key})
  end

  defp assert_write_reaches_b(%{a: a, b: b} = ctx, instance) do
    warm(b, instance, "beta")
    Cluster.forward_events(a, instance, self())
    Cluster.forward_events(b, instance, self())

    [{:ok, %Flag{version: 2}}] = Cluster.put_flags(a, instance, [%{key: "beta", enabled: false}])

    assert_receive {:peer_event, ^b,
                    %Event{type: :updated, key: "beta", version: 2, origin: origin} = event},
                   5_000

    assert to_string(origin) == to_string(a)
    assert %Flag{enabled: false, version: 2} = event.flag
    assert_receive {:peer_event, ^a, %Event{type: :updated, key: "beta", version: 2}}

    # B's cached definition was dropped before its subscribers were told
    assert Cluster.cache_get(b, instance, {:flag, nil, "beta"}) == :miss
    assert Cluster.cache_get(b, instance, {:flags, nil}) == :miss

    # B re-reads its own store on the next evaluation (Store.Memory is per node)
    assert :erpc.call(b, instance, :enabled?, ["beta"])
    ctx
  end

  test "PG: a write on node A invalidates node B's cache and reaches B's subscribers", ctx do
    :ok = start_everywhere(ctx, Dist.PGFlags, [Propagation.PG])
    assert_write_reaches_b(ctx, Dist.PGFlags)

    refute_receive {:peer_event, _, _}, 300
  end

  test "Phoenix.PubSub: a write on node A invalidates node B's cache and reaches B's subscribers",
       ctx do
    :ok = start_everywhere(ctx, Dist.PubSubFlags, [{Propagation.PhoenixPubSub, pubsub: @pubsub}])
    assert_write_reaches_b(ctx, Dist.PubSubFlags)

    refute_receive {:peer_event, _, _}, 300
  end

  @tag :redis
  test "PG + Phoenix.PubSub + Redis together deliver each change exactly once per node",
       %{a: a, b: b} = ctx do
    instance = Dist.MultiFlags

    :ok =
      start_everywhere(ctx, instance, [
        Propagation.PG,
        {Propagation.PhoenixPubSub, pubsub: @pubsub},
        {Propagation.Redis,
         url: "redis://localhost:6379/1", channel: "cache_prop:multi:#{System.unique_integer()}"}
      ])

    Cluster.attach_telemetry(b, [:ash_feature_flags, :propagation, :receive], self())
    Cluster.attach_telemetry(a, [:ash_feature_flags, :propagation, :receive], self())
    assert_write_reaches_b(ctx, instance)

    [{:ok, _}, {:ok, _}] =
      Cluster.put_flags(a, instance, [
        %{key: "gamma", enabled: false},
        %{key: "gamma", enabled: true}
      ])

    for version <- [2, 3] do
      assert_receive {:peer_event, ^b, %Event{key: "gamma", version: ^version}}, 5_000
      assert_receive {:peer_event, ^a, %Event{key: "gamma", version: ^version}}, 5_000
    end

    # three transports, three changes: B applied each change once, A none of its own
    for _ <- 1..3, do: assert_receive({:peer_telemetry, ^b, _, %{instance: ^instance}}, 5_000)
    refute_receive {:peer_event, _, _}, 500
    refute_received {:peer_telemetry, _, _, _}
  end

  test "node B ignores events older than its cached definition", %{a: a, b: b} = ctx do
    instance = Dist.StaleFlags
    :ok = start_everywhere(ctx, instance, [Propagation.PG])

    newer = Flag.new(key: "beta", enabled: true, version: 10)
    :ok = Cluster.cache_put(b, instance, {:flag, nil, "beta"}, newer)
    Cluster.forward_events(b, instance, self())

    # one process on A publishes both, so B receives them in this order
    [{:ok, %Flag{version: 2}}, {:ok, %Flag{version: 2}}] =
      Cluster.put_flags(a, instance, [
        %{key: "beta", enabled: false},
        %{key: "gamma", enabled: false}
      ])

    assert_receive {:peer_event, ^b, %Event{key: "gamma", version: 2}}, 5_000
    refute_received {:peer_event, ^b, %Event{key: "beta"}}
    assert Cluster.cache_get(b, instance, {:flag, nil, "beta"}) == {:ok, newer}
  end

  @tag :redis
  test "Redis pub/sub carries changes between nodes (binary payloads)", ctx do
    channel = "cache_prop:redis:#{System.unique_integer()}"

    :ok =
      start_everywhere(ctx, Dist.RedisFlags, [
        {Propagation.Redis, url: "redis://localhost:6379/1", channel: channel}
      ])

    assert_write_reaches_b(ctx, Dist.RedisFlags)
    refute_receive {:peer_event, _, _}, 300
  end

  @tag :valkey
  test "Valkey pub/sub carries changes between nodes (JSON payloads)", ctx do
    channel = "cache_prop:valkey:#{System.unique_integer()}"

    :ok =
      start_everywhere(ctx, Dist.RedisJsonFlags, [
        {Propagation.Redis, url: "valkey://localhost:6380/1", channel: channel, format: :json}
      ])

    assert_write_reaches_b(ctx, Dist.RedisJsonFlags)
    refute_receive {:peer_event, _, _}, 300
  end
end
