for name <- ~w(PG PubSub Redis RedisJson RedisDown RedisReconnect) do
  defmodule Module.concat(AshFeatureFlags.CacheProp.PropagationFlags, name) do
    @moduledoc false
    use AshFeatureFlags
  end
end

defmodule AshFeatureFlags.Propagation.AdapterTestHelpers do
  @moduledoc false
  import ExUnit.Callbacks

  def start_instance(instance, propagation) do
    start_supervised!(
      {instance,
       store:
         {AshFeatureFlags.Store.Memory,
          flags: [%{key: "beta", enabled: true}, %{key: "gamma", enabled: true}]},
       cache: AshFeatureFlags.Cache.ETS,
       propagation: propagation}
    )

    :ok = instance.subscribe()
    instance
  end

  def foreign_event(instance, attrs \\ []) do
    AshFeatureFlags.Event.new(
      instance,
      :updated,
      Keyword.merge([key: "beta", version: 9, origin: :"elsewhere@10.0.0.9"], attrs)
    )
  end

  def warm(instance, key) do
    true = instance.enabled?(key)
    rt = AshFeatureFlags.Instance.runtime!(instance)
    {:ok, _} = rt.cache.get(rt.cache_state, {:flag, nil, key})
  end

  def cached(instance, key) do
    rt = AshFeatureFlags.Instance.runtime!(instance)
    rt.cache.get(rt.cache_state, {:flag, nil, key})
  end
end

defmodule AshFeatureFlags.Propagation.PGTest do
  use ExUnit.Case, async: false

  import AshFeatureFlags.Propagation.AdapterTestHelpers

  alias AshFeatureFlags.CacheProp.PropagationFlags.PG, as: Flags
  alias AshFeatureFlags.Event
  alias AshFeatureFlags.Propagation.PG

  setup do
    start_instance(Flags, [AshFeatureFlags.Propagation.PG])
    :ok
  end

  test "the instance joins its group with one member per node" do
    assert [member] = PG.members(Flags)
    assert node(member) == node()
    assert Process.whereis(Module.concat(Flags, PGMember)) == member
  end

  test "a local write is delivered once, and never sent to this node's own member" do
    member = Process.whereis(Module.concat(Flags, PGMember))
    :erlang.trace(member, true, [:receive])
    on_exit(fn -> if Process.alive?(member), do: :erlang.trace(member, false, [:receive]) end)

    {:ok, _} = Flags.put_flag(%{key: "beta", enabled: false})
    assert_received {:ash_feature_flags, Flags, %Event{key: "beta", version: 2}}

    # a message to the member after the write: if the write had been sent to
    # the member, its trace would arrive before this one
    send(member, :marker)
    assert_receive {:trace, ^member, :receive, :marker}
    refute_received {:trace, ^member, :receive, {PG, _}}
    refute_received {:ash_feature_flags, Flags, _}
  end

  test "events from other nodes invalidate the cache and reach subscribers once" do
    member = Process.whereis(Module.concat(Flags, PGMember))
    warm(Flags, "beta")
    event = foreign_event(Flags)

    send(member, {PG, event})
    send(member, {PG, event})
    send(member, {PG, foreign_event(Flags, key: "gamma", origin: node())})
    send(member, {PG, foreign_event(Flags, key: "gamma")})

    assert_receive {:ash_feature_flags, Flags, %Event{key: "beta", id: id}} when id == event.id

    assert_receive {:ash_feature_flags, Flags,
                    %Event{key: "gamma", origin: :"elsewhere@10.0.0.9"}}

    refute_received {:ash_feature_flags, Flags, _}
    assert cached(Flags, "beta") == :miss
  end
end

defmodule AshFeatureFlags.Propagation.PhoenixPubSubTest do
  use ExUnit.Case, async: false

  import AshFeatureFlags.Propagation.AdapterTestHelpers

  alias AshFeatureFlags.CacheProp.PropagationFlags.PubSub, as: Flags
  alias AshFeatureFlags.Event
  alias AshFeatureFlags.Propagation.PhoenixPubSub

  @pubsub AshFeatureFlags.CacheProp.LocalPubSub

  setup do
    start_supervised!({Phoenix.PubSub, name: @pubsub})
    start_instance(Flags, [{PhoenixPubSub, pubsub: @pubsub}])
    :ok
  end

  test "a local write is broadcast on the instance topic and applied locally once" do
    topic = PhoenixPubSub.topic(instance: Flags)
    assert topic == "ash_feature_flags:AshFeatureFlags.CacheProp.PropagationFlags.PubSub"
    :ok = Phoenix.PubSub.subscribe(@pubsub, topic)

    {:ok, _} = Flags.put_flag(%{key: "beta", enabled: false})

    assert_receive {PhoenixPubSub, %Event{key: "beta", version: 2}}
    assert_received {:ash_feature_flags, Flags, %Event{key: "beta", version: 2}}

    # the listener was excluded from the broadcast: a later foreign event is
    # the next thing subscribers see
    :ok =
      Phoenix.PubSub.broadcast(
        @pubsub,
        topic,
        {PhoenixPubSub, foreign_event(Flags, key: "gamma")}
      )

    assert_receive {:ash_feature_flags, Flags, %Event{key: "gamma"}}
    refute_received {:ash_feature_flags, Flags, %Event{key: "beta"}}
  end

  test "events from elsewhere invalidate the cache; duplicates are dropped" do
    warm(Flags, "beta")
    topic = PhoenixPubSub.topic(instance: Flags)
    event = foreign_event(Flags)

    :ok = Phoenix.PubSub.broadcast(@pubsub, topic, {PhoenixPubSub, event})
    :ok = Phoenix.PubSub.broadcast(@pubsub, topic, {PhoenixPubSub, event})

    :ok =
      Phoenix.PubSub.broadcast(
        @pubsub,
        topic,
        {PhoenixPubSub, foreign_event(Flags, key: "gamma")}
      )

    assert_receive {:ash_feature_flags, Flags, %Event{key: "beta"}}
    assert_receive {:ash_feature_flags, Flags, %Event{key: "gamma"}}
    refute_received {:ash_feature_flags, Flags, _}
    assert cached(Flags, "beta") == :miss
  end
end

defmodule AshFeatureFlags.Propagation.RedisTest do
  use ExUnit.Case, async: false
  @moduletag :redis

  import AshFeatureFlags.Propagation.AdapterTestHelpers

  alias AshFeatureFlags.CacheProp.Conformance
  alias AshFeatureFlags.CacheProp.PropagationFlags
  alias AshFeatureFlags.{Event, Flag}
  alias AshFeatureFlags.Propagation.Redis

  @url "redis://localhost:6379/1"

  defp channel, do: "cache_prop:prop:#{System.unique_integer([:positive])}"

  defp listen(channel) do
    {:ok, pubsub} = Redix.PubSub.start_link(host: "localhost", port: 6379)
    {:ok, ref} = Redix.PubSub.subscribe(pubsub, channel, self())
    assert_receive {:redix_pubsub, ^pubsub, ^ref, :subscribed, _}
    on_exit(fn -> Process.exit(pubsub, :normal) end)
    {pubsub, ref}
  end

  defp publish(channel, payload) do
    {:ok, conn} = Redix.start_link(host: "localhost", port: 6379)
    {:ok, _} = Redix.command(conn, ["PUBLISH", channel, payload])
    Redix.stop(conn)
  end

  describe "binary format" do
    setup do
      channel = channel()
      start_instance(PropagationFlags.Redis, [{Redis, url: @url, channel: channel}])
      :ok = Redis.await_subscribed(PropagationFlags.Redis)
      %{channel: channel}
    end

    test "publishes local writes; its own echo is not applied again", %{channel: channel} do
      {pubsub, ref} = listen(channel)
      {:ok, _} = PropagationFlags.Redis.put_flag(%{key: "beta", enabled: false})

      assert_receive {:redix_pubsub, ^pubsub, ^ref, :message, %{payload: payload}}

      assert {:ok,
              %Event{
                key: "beta",
                version: 2,
                flag: %Flag{enabled: false, updated_at: %DateTime{}}
              }} =
               Redis.decode(payload, PropagationFlags.Redis)

      assert_received {:ash_feature_flags, PropagationFlags.Redis, %Event{key: "beta"}}

      # Redis delivers in publish order: once this marker is applied, the
      # echo of our own write has been processed (and dropped)
      publish(channel, Redis.encode(foreign_event(PropagationFlags.Redis, key: "gamma"), :binary))
      assert_receive {:ash_feature_flags, PropagationFlags.Redis, %Event{key: "gamma"}}
      refute_received {:ash_feature_flags, PropagationFlags.Redis, %Event{key: "beta"}}
    end

    test "applies events from other publishers once, in either format; ignores garbage", %{
      channel: channel
    } do
      warm(PropagationFlags.Redis, "beta")
      event = foreign_event(PropagationFlags.Redis)

      publish(channel, Redis.encode(event, :binary))
      publish(channel, Redis.encode(event, :json))
      publish(channel, "not an event")

      publish(
        channel,
        ~s({"id": "from-node-js", "type": "updated", "key": "gamma", "version": 3, "origin": "billing-service"})
      )

      assert_receive {:ash_feature_flags, PropagationFlags.Redis, %Event{key: "beta", id: id}}
                     when id == event.id

      assert_receive {:ash_feature_flags, PropagationFlags.Redis,
                      %Event{key: "gamma", id: "from-node-js", origin: "billing-service"}}

      refute_received {:ash_feature_flags, PropagationFlags.Redis, _}
      assert cached(PropagationFlags.Redis, "beta") == :miss
    end
  end

  describe "json format" do
    setup do
      channel = channel()

      start_instance(PropagationFlags.RedisJson, [
        {Redis, url: @url, channel: channel, format: :json}
      ])

      :ok = Redis.await_subscribed(PropagationFlags.RedisJson)
      %{channel: channel}
    end

    test "publishes Event.to_map/1 JSON that other languages can read", %{channel: channel} do
      {pubsub, ref} = listen(channel)
      {:ok, _} = PropagationFlags.RedisJson.put_flag(%{key: "beta", enabled: false})

      assert_receive {:redix_pubsub, ^pubsub, ^ref, :message, %{payload: payload}}
      json = Jason.decode!(payload)

      assert %{
               "id" => id,
               "type" => "updated",
               "key" => "beta",
               "version" => 2,
               "at" => at,
               "instance" => "AshFeatureFlags.CacheProp.PropagationFlags.RedisJson",
               "origin" => origin,
               "tenant" => nil,
               "flag" => %{"key" => "beta", "enabled" => false, "version" => 2}
             } = json

      assert is_binary(id) and origin == to_string(node())
      assert {:ok, _, _} = DateTime.from_iso8601(at)
    end
  end

  test "encode/decode round-trips both formats" do
    flag =
      Flag.new(key: "k", enabled: true, version: 4)
      |> Map.put(:updated_at, ~U[2026-12-11 10:00:00.000000Z])

    event = Event.new(X, :updated, key: "k", version: 4, flag: flag, tenant: "acme")

    for format <- [:binary, :json] do
      assert {:ok, decoded} = Redis.decode(Redis.encode(event, format), Y)
      assert decoded.instance == Y

      assert decoded.id == event.id and decoded.type == :updated and decoded.key == "k" and
               decoded.version == 4

      assert decoded.tenant == "acme"
      assert to_string(decoded.origin) == to_string(node())
      assert DateTime.compare(decoded.at, event.at) == :eq
      assert decoded.flag.updated_at == flag.updated_at
      assert %{decoded.flag | updated_at: nil, source: flag.source} == %{flag | updated_at: nil}
    end

    # metadata that JSON cannot carry drops the flag, not the event
    event = %{event | flag: %{flag | metadata: %{"pid" => self()}}}
    assert {:ok, %Event{flag: nil, key: "k"}} = Redis.decode(Redis.encode(event, :json), Y)
    assert {:error, :invalid_event} = Redis.decode(~s({"id": "x", "type": "exploded"}), Y)
  end

  test "with Redis down, writes still succeed locally, with telemetry and one warning" do
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ash_feature_flags, :propagation, :error],
      &Conformance.forward_telemetry/4,
      {self(), ref}
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        start_instance(PropagationFlags.RedisDown, [
          {Redis, host: "127.0.0.1", port: Conformance.closed_port()}
        ])

        for enabled <- [false, true, false] do
          assert {:ok, _} = PropagationFlags.RedisDown.put_flag(%{key: "beta", enabled: enabled})
          assert_received {:ash_feature_flags, PropagationFlags.RedisDown, %Event{key: "beta"}}
        end
      end)

    assert_received {:telemetry, ^ref, [:ash_feature_flags, :propagation, :error], _,
                     %{operation: :publish}}

    assert length(Regex.scan(~r/is failing/, log)) == 1
  end

  test "after the subscriber reconnects, the cache is cleared and subscribers get :refreshed" do
    channel = channel()
    start_instance(PropagationFlags.RedisReconnect, [{Redis, url: @url, channel: channel}])
    :ok = Redis.await_subscribed(PropagationFlags.RedisReconnect)
    warm(PropagationFlags.RedisReconnect, "beta")

    listener = :"#{Module.concat(PropagationFlags.RedisReconnect, RedisPropagation)}.Listener"
    %{ref: sub_ref} = :sys.get_state(listener)

    ExUnit.CaptureLog.capture_log(fn ->
      send(
        listener,
        {:redix_pubsub, self(), sub_ref, :disconnected,
         %{error: %Redix.ConnectionError{reason: :closed}}}
      )

      send(listener, {:redix_pubsub, self(), sub_ref, :subscribed, %{channel: channel}})

      assert_receive {:ash_feature_flags, PropagationFlags.RedisReconnect,
                      %Event{type: :refreshed}}
    end)

    assert cached(PropagationFlags.RedisReconnect, "beta") == :miss
  end
end
