defmodule AshFeatureFlags.Core.InstanceTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshFeatureFlags.{Cache, Context, Evaluation, Event, Flag, Instance, Store}
  alias AshFeatureFlags.Test.Core

  alias AshFeatureFlags.Test.Core.{
    CachedInstance,
    ConfigInstance,
    FakeStore,
    FaultyInstance,
    MemoryInstance,
    RemoteInstance,
    SpyPropagation,
    UseOptsInstance
  }

  @moduletag :capture_log

  @flags [
    %{key: "beta", enabled: true},
    %{key: "off", enabled: false},
    %{
      key: "theme",
      enabled: true,
      kind: :string,
      variants: %{"a" => "classic", "b" => "neo"},
      default_variant: "a",
      off_variant: "a",
      rules: [
        %{
          id: "nl",
          conditions: [%{attribute: "country", operator: :eq, values: ["NL"]}],
          variant: "b"
        }
      ]
    },
    %{key: "gone", enabled: true, archived: true}
  ]

  defp start_memory(opts \\ []) do
    start_supervised!(
      {MemoryInstance, Keyword.merge([store: {Store.Memory, flags: @flags}], opts)}
    )
  end

  describe "lifecycle" do
    test "start stores the runtime in persistent_term and stop removes it" do
      assert Instance.runtime(MemoryInstance) == nil
      assert_raise ArgumentError, ~r/is not started/, fn -> Instance.runtime!(MemoryInstance) end

      start_memory()

      assert %Instance.Runtime{instance: MemoryInstance, store: Store.Memory} =
               Instance.runtime!(MemoryInstance)

      assert :persistent_term.get({AshFeatureFlags, MemoryInstance}, nil)

      :ok = stop_supervised(MemoryInstance)
      assert :persistent_term.get({AshFeatureFlags, MemoryInstance}, nil) == nil
      assert Instance.runtime(MemoryInstance) == nil
    end

    test "child_spec/1 and a store that fails to init" do
      assert %{
               id: MemoryInstance,
               type: :supervisor,
               start: {MemoryInstance, :start_link, [[a: 1]]}
             } =
               MemoryInstance.child_spec(a: 1)

      assert {:error, _} = start_supervised({MemoryInstance, store: Core.FailingInitStore})
      assert Instance.runtime(MemoryInstance) == nil
    end

    test "invalid options are rejected at start" do
      assert {:error, %Spark.Options.ValidationError{}} = MemoryInstance.start_link(ttl: -5)
      assert {:error, %Spark.Options.ValidationError{}} = MemoryInstance.start_link(bogus: true)
    end

    test "the keeper sweeps the dedupe table" do
      start_memory(dedupe_window: 1)
      rt = Instance.runtime!(MemoryInstance)
      :ets.insert(rt.dedupe_table, {"old", System.monotonic_time(:millisecond) - 10})
      :ets.insert(rt.dedupe_table, {"new", System.monotonic_time(:millisecond) + 60_000})

      keeper =
        MemoryInstance
        |> Supervisor.which_children()
        |> Enum.find_value(fn {id, pid, _, _} -> id == AshFeatureFlags.Instance.Keeper && pid end)

      send(keeper, :sweep)
      send(keeper, :unrelated)
      _ = :sys.get_state(keeper)
      assert :ets.lookup(rt.dedupe_table, "old") == []
      assert [{"new", _}] = :ets.lookup(rt.dedupe_table, "new")
    end
  end

  describe "configuration precedence" do
    setup do
      on_exit(fn -> Application.delete_env(:ash_feature_flags_core_test, UseOptsInstance) end)
    end

    test "use opts < app env < runtime opts" do
      Application.put_env(:ash_feature_flags_core_test, UseOptsInstance,
        negative_ttl: 2_000,
        ttl: 2_000
      )

      start_supervised!({UseOptsInstance, ttl: 3_000})
      rt = Instance.runtime!(UseOptsInstance)
      assert rt.ttl == 3_000
      assert rt.negative_ttl == 2_000
      assert rt.dedupe_window == 1_000
      assert rt.evaluation_ttl == :timer.seconds(30)
      assert rt.otp_app == :ash_feature_flags_core_test
      assert rt.cache == AshFeatureFlags.Cache.None
    end

    test "config/3 directly, including an otp_app given at runtime" do
      Application.put_env(:other_core_app, ConfigInstance, ttl: 7)

      assert {:ok, opts} =
               Instance.config(ConfigInstance, [store: Store.Memory, ttl: 1],
                 otp_app: :other_core_app
               )

      assert opts[:ttl] == 7
      assert opts[:otp_app] == :other_core_app
      assert opts[:propagation] == []
      assert opts[:default_context] == []

      assert {:ok, opts} = Instance.config(ConfigInstance, [store: Store.Memory], [])
      assert opts[:otp_app] == nil
      assert opts[:ttl] == :timer.minutes(5)
      assert {:error, _} = Instance.config(ConfigInstance, [], [])
    after
      Application.delete_env(:other_core_app, ConfigInstance)
    end
  end

  describe "evaluation" do
    setup do
      start_memory()
      :ok
    end

    test "evaluate, enabled?, value and variant" do
      assert %Evaluation{value: true, reason: :static} = MemoryInstance.evaluate(:beta)
      assert MemoryInstance.enabled?("beta")
      refute MemoryInstance.enabled?(:off)
      refute MemoryInstance.enabled?(:theme)
      refute MemoryInstance.enabled?(:missing)
      assert MemoryInstance.value(:theme, "x") == "classic"
      assert MemoryInstance.value(:theme, "x", attributes: %{country: "NL"}) == "neo"
      assert MemoryInstance.value(:missing, "fallback") == "fallback"
      assert MemoryInstance.variant(:theme, attributes: %{country: "NL"}) == "b"
      assert MemoryInstance.variant(:missing) == nil
      assert %Evaluation{error: :flag_not_found} = MemoryInstance.evaluate(:missing)
      assert %Evaluation{error: :flag_not_found} = MemoryInstance.evaluate(:gone)

      assert %Evaluation{variant: "b"} =
               MemoryInstance.evaluate(:theme, %Context{attributes: %{"country" => "NL"}})
    end

    test "evaluate_all skips archived flags" do
      all = MemoryInstance.evaluate_all(attributes: %{"country" => "NL"})
      assert all |> Map.keys() |> Enum.sort() == ["beta", "off", "theme"]
      assert all["theme"].value == "neo"
      assert all["off"].reason == :disabled
    end

    test "get_flag and list_flags (archived included, sorted)" do
      assert {:ok, %Flag{key: "beta", source: :memory}} = MemoryInstance.get_flag(:beta)
      assert {:error, :not_found} = MemoryInstance.get_flag("nope")
      assert {:ok, flags} = MemoryInstance.list_flags()
      assert Enum.map(flags, & &1.key) == ["beta", "gone", "off", "theme"]
    end

    test "module-level API with default arguments" do
      assert %Evaluation{value: true} = Instance.evaluate(MemoryInstance, :beta)
      assert Map.has_key?(Instance.evaluate_all(MemoryInstance), "beta")
      assert AshFeatureFlags.enabled?(MemoryInstance, :beta)
      assert AshFeatureFlags.value(MemoryInstance, :theme, nil) == "classic"
      assert {:ok, %Flag{}} = Instance.put_flag(MemoryInstance, key: "x", enabled: true)
      assert :ok = Instance.delete_flag(MemoryInstance, :x)
      assert Keyword.has_key?(Instance.schema(), :store)
    end

    test "a definition that makes the evaluator raise becomes a :general error" do
      rt = Instance.runtime!(MemoryInstance)

      :ets.insert(
        rt.store_state.table,
        {"broken", %Flag{key: "broken", enabled: true, variants: nil}}
      )

      assert %Evaluation{key: "broken", reason: :error, error: :general} =
               MemoryInstance.evaluate(:broken)
    end

    test "default_context is merged under every context" do
      stop_supervised!(MemoryInstance)

      start_memory(
        default_context: [
          attributes: %{"country" => "NL", "app" => "web"},
          tenant: "default-tenant",
          actor: %{id: "default-actor"}
        ]
      )

      rt = Instance.runtime!(MemoryInstance)
      ctx = Instance.context(rt, attributes: %{"app" => "ios"})
      assert ctx.attributes == %{"country" => "NL", "app" => "ios"}
      assert ctx.tenant == "default-tenant"
      assert ctx.actor == %{id: "default-actor"}
      assert ctx.targeting_key == "default-actor"

      ctx = Instance.context(rt, tenant: "t", targeting_key: "k", actor: %{id: "me"})
      assert {ctx.tenant, ctx.targeting_key, ctx.actor} == {"t", "k", %{id: "me"}}

      assert MemoryInstance.value(:theme, "x") == "neo"
      assert MemoryInstance.value(:theme, "x", attributes: %{country: "BE"}) == "classic"
    end

    test "telemetry span on evaluate" do
      Core.attach_telemetry([
        [:ash_feature_flags, :evaluate, :start],
        [:ash_feature_flags, :evaluate, :stop]
      ])

      MemoryInstance.evaluate(:beta)

      assert_receive {:telemetry, [:ash_feature_flags, :evaluate, :start], %{system_time: _},
                      %{instance: MemoryInstance, key: "beta"}}

      assert_receive {:telemetry, [:ash_feature_flags, :evaluate, :stop], %{duration: d},
                      %{instance: MemoryInstance, key: "beta", reason: :static, error: nil}}

      assert is_integer(d)

      MemoryInstance.evaluate(:missing)

      assert_receive {:telemetry, [:ash_feature_flags, :evaluate, :stop], _,
                      %{key: "missing", reason: :error, error: :flag_not_found}}
    end
  end

  describe "caching" do
    setup do
      Core.attach_telemetry([
        [:ash_feature_flags, :store, :fetch, :start],
        [:ash_feature_flags, :store, :list, :start],
        [:ash_feature_flags, :cache, :hit],
        [:ash_feature_flags, :cache, :miss]
      ])

      start_supervised!(
        {CachedInstance,
         store: {Store.Memory, flags: @flags}, cache: {Cache.ETS, sweep_interval: 60_000}}
      )

      :ok
    end

    test "a flag is fetched from the store once, then served from the cache" do
      for _ <- 1..5, do: assert(CachedInstance.enabled?(:beta))
      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 1
      assert Core.drain_count([:ash_feature_flags, :cache, :hit]) == 4
      assert Core.drain_count([:ash_feature_flags, :cache, :miss]) == 1
    end

    test "missing flags are cached negatively" do
      for _ <- 1..3,
          do: assert(%Evaluation{error: :flag_not_found} = CachedInstance.evaluate(:missing))

      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 1
      rt = Instance.runtime!(CachedInstance)
      assert {:ok, :not_found} = Cache.ETS.get(rt.cache_state, {:flag, nil, "missing"})
    end

    test "lists are cached too" do
      for _ <- 1..3, do: CachedInstance.evaluate_all()
      assert Core.drain_count([:ash_feature_flags, :store, :list, :start]) == 1
    end

    test "tenants have separate cache entries" do
      CachedInstance.evaluate(:beta, tenant: "a")
      CachedInstance.evaluate(:beta, tenant: "b")
      CachedInstance.evaluate(:beta, tenant: "a")
      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 2
    end

    test "writes publish and invalidate the cache (including the negative entry)" do
      assert %Evaluation{error: :flag_not_found} = CachedInstance.evaluate(:new_one)
      assert CachedInstance.enabled?(:beta)
      CachedInstance.evaluate_all()
      _ = Core.drain_count([:ash_feature_flags, :store, :fetch, :start])
      _ = Core.drain_count([:ash_feature_flags, :store, :list, :start])

      assert {:ok, %Flag{version: 1}} = CachedInstance.put_flag(%{key: "new_one", enabled: true})

      assert {:ok, %Flag{version: 2, enabled: false}} =
               CachedInstance.put_flag(key: "beta", enabled: false)

      assert CachedInstance.enabled?(:new_one)
      refute CachedInstance.enabled?(:beta)
      assert Map.has_key?(CachedInstance.evaluate_all(), "new_one")
      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 2
      assert Core.drain_count([:ash_feature_flags, :store, :list, :start]) == 1

      assert :ok = CachedInstance.delete_flag(:new_one)
      assert %Evaluation{error: :flag_not_found} = CachedInstance.evaluate(:new_one)
    end

    test "refresh clears the cache and notifies subscribers" do
      CachedInstance.evaluate(:beta)
      CachedInstance.subscribe([:beta])
      assert :ok = CachedInstance.refresh()
      assert_receive {:ash_feature_flags, CachedInstance, %Event{type: :refreshed, key: nil}}
      _ = Core.drain_count([:ash_feature_flags, :store, :fetch, :start])
      CachedInstance.evaluate(:beta)
      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 1
    end

    test "a store without fetch_flag/3 is read through list_flags/2" do
      stop_supervised!(CachedInstance)
      start_supervised!({CachedInstance, store: {Core.ListOnlyStore, flags: @flags}})
      assert CachedInstance.enabled?(:beta)
      assert %Evaluation{error: :flag_not_found} = CachedInstance.evaluate(:nope)
    end

    test "a raising cache falls back to the store" do
      stop_supervised!(CachedInstance)

      start_supervised!(
        {CachedInstance, store: {Store.Memory, flags: @flags}, cache: Core.RaisingCache}
      )

      log =
        capture_log(fn ->
          assert CachedInstance.enabled?(:beta)
          assert {:ok, [_ | _]} = CachedInstance.list_flags()
          assert {:ok, _} = CachedInstance.put_flag(key: "x", enabled: true)
        end)

      assert log =~ "cache_get"
      assert log =~ "cache_put"
      assert log =~ "cache_delete"
    end
  end

  describe "events" do
    setup do
      start_supervised!(
        {CachedInstance,
         store: {Store.Memory, flags: @flags},
         cache: Cache.ETS,
         propagation: [
           {SpyPropagation, pid: self(), tag: :one},
           {SpyPropagation, pid: self(), tag: :two}
         ]}
      )

      %{rt: Instance.runtime!(CachedInstance)}
    end

    test "publish invalidates, notifies local subscribers and broadcasts through every adapter",
         %{rt: rt} do
      Core.attach_telemetry([[:ash_feature_flags, :propagation, :broadcast]])
      CachedInstance.subscribe()
      CachedInstance.evaluate(:beta)
      assert {:ok, %Flag{}} = Cache.ETS.get(rt.cache_state, {:flag, nil, "beta"})

      event =
        Event.new(CachedInstance, :updated, key: "beta", version: 2) |> Map.put(:origin, nil)

      assert :ok = CachedInstance.publish(event)

      assert Cache.ETS.get(rt.cache_state, {:flag, nil, "beta"}) == :miss
      assert_receive {:ash_feature_flags, CachedInstance, %Event{key: "beta", origin: origin}}
      assert origin == node()
      assert_receive {:broadcast, :one, %Event{key: "beta"}}
      assert_receive {:broadcast, :two, %Event{key: "beta"}}

      assert_receive {:telemetry, [:ash_feature_flags, :propagation, :broadcast], %{count: 1},
                      %{instance: CachedInstance, adapter: SpyPropagation, type: :updated}}

      # our own event echoed back by a transport is dropped
      assert :ignored = Instance.receive_remote(CachedInstance, %{event | origin: :other@host})
    end

    test "failing adapters never break publish" do
      stop_supervised!(CachedInstance)

      start_supervised!(
        {CachedInstance,
         store: {Store.Memory, flags: @flags},
         propagation: [
           {SpyPropagation, pid: self(), tag: :err, mode: :error},
           {SpyPropagation, pid: self(), tag: :raise, mode: :raise},
           {SpyPropagation, pid: self(), tag: :ok}
         ]}
      )

      log =
        capture_log(fn ->
          assert :ok = CachedInstance.publish(Event.new(CachedInstance, :updated, key: "beta"))
        end)

      assert_receive {:broadcast, :err, _}
      assert_receive {:broadcast, :raise, _}
      assert_receive {:broadcast, :ok, _}
      assert log =~ ":unreachable"
      assert log =~ "broadcast exploded"
    end

    test "publish to an instance that is not running is a no-op" do
      assert :ok =
               Instance.publish(
                 AshFeatureFlags.Test.Core.SecondInstance,
                 Event.new(nil, :updated, key: "x")
               )

      assert :ignored =
               Instance.receive_remote(
                 AshFeatureFlags.Test.Core.SecondInstance,
                 Event.new(nil, :updated, key: "x")
               )
    end

    test "receive_remote applies remote events once and never re-broadcasts", %{rt: rt} do
      Core.attach_telemetry([[:ash_feature_flags, :propagation, :receive]])
      CachedInstance.subscribe(["beta"])
      CachedInstance.evaluate(:beta)

      remote = %{
        Event.new(CachedInstance, :updated, key: "beta", version: 5)
        | origin: :node2@host
      }

      assert :ok = Instance.receive_remote(CachedInstance, remote)
      assert_receive {:ash_feature_flags, CachedInstance, %Event{id: id, key: "beta"}}
      assert id == remote.id
      assert Cache.ETS.get(rt.cache_state, {:flag, nil, "beta"}) == :miss

      assert_receive {:telemetry, [:ash_feature_flags, :propagation, :receive], %{count: 1},
                      %{instance: CachedInstance, type: :updated, origin: :node2@host}}

      # the same event arriving over a second transport is dropped
      assert :ignored = Instance.receive_remote(CachedInstance, remote)
      refute_received {:ash_feature_flags, _, _}
      refute_received {:broadcast, _, _}
    end

    test "remote events from this node are ignored" do
      CachedInstance.subscribe()
      own = %{Event.new(CachedInstance, :updated, key: "beta") | origin: to_string(node())}
      assert :ignored = Instance.receive_remote(CachedInstance, own)
      refute_received {:ash_feature_flags, _, _}
    end

    test "events older than the cached definition are dropped", %{rt: rt} do
      stale_flag = Flag.new(key: "beta", enabled: true, version: 7)
      Cache.ETS.put(rt.cache_state, {:flag, nil, "beta"}, stale_flag, :infinity)

      old = %{Event.new(CachedInstance, :updated, key: "beta", version: 6) | origin: :n2@h}
      assert :ignored = Instance.receive_remote(CachedInstance, old)
      assert {:ok, ^stale_flag} = Cache.ETS.get(rt.cache_state, {:flag, nil, "beta"})

      same = %{Event.new(CachedInstance, :updated, key: "beta", version: 7) | origin: :n2@h}
      assert :ok = Instance.receive_remote(CachedInstance, same)
      assert Cache.ETS.get(rt.cache_state, {:flag, nil, "beta"}) == :miss

      no_version = %{Event.new(CachedInstance, :deleted, key: "beta") | origin: :n2@h}
      assert :ok = Instance.receive_remote(CachedInstance, no_version)

      # a negatively cached flag never makes an event stale
      Cache.ETS.put(rt.cache_state, {:flag, nil, "beta"}, :not_found, :infinity)
      created = %{Event.new(CachedInstance, :created, key: "beta", version: 1) | origin: :n2@h}
      assert :ok = Instance.receive_remote(CachedInstance, created)
    end

    test "remote refreshed events clear the whole cache", %{rt: rt} do
      CachedInstance.evaluate(:beta)
      CachedInstance.evaluate(:theme)
      remote = %{Event.new(CachedInstance, :refreshed) | origin: :n2@h}
      assert :ok = Instance.receive_remote(CachedInstance, remote)
      assert Cache.ETS.get(rt.cache_state, {:flag, nil, "beta"}) == :miss
      assert Cache.ETS.get(rt.cache_state, {:flag, nil, "theme"}) == :miss
    end

    test "tenant events only invalidate that tenant", %{rt: rt} do
      CachedInstance.evaluate(:beta, tenant: "a")
      CachedInstance.evaluate(:beta, tenant: "b")
      CachedInstance.publish(Event.new(CachedInstance, :updated, key: "beta", tenant: "a"))
      assert Cache.ETS.get(rt.cache_state, {:flag, "a", "beta"}) == :miss
      assert {:ok, _} = Cache.ETS.get(rt.cache_state, {:flag, "b", "beta"})
    end
  end

  describe "subscriptions" do
    setup do
      start_memory()
      :ok
    end

    test "all events" do
      assert :ok = MemoryInstance.subscribe()
      {:ok, _} = MemoryInstance.put_flag(key: "beta", enabled: false)

      assert_receive {:ash_feature_flags, MemoryInstance,
                      %Event{type: :updated, key: "beta", version: 2, flag: %Flag{}}}

      {:ok, _} = MemoryInstance.put_flag(key: "fresh", enabled: true)

      assert_receive {:ash_feature_flags, MemoryInstance,
                      %Event{type: :created, key: "fresh", version: 1}}

      :ok = MemoryInstance.delete_flag("fresh")

      assert_receive {:ash_feature_flags, MemoryInstance,
                      %Event{type: :deleted, key: "fresh", version: 2, flag: nil}}
    end

    test "specific keys (plus refreshed events)" do
      assert :ok = MemoryInstance.subscribe(["beta", :theme])
      {:ok, _} = MemoryInstance.put_flag(key: "off", enabled: true)
      {:ok, _} = MemoryInstance.put_flag(key: "theme", enabled: false)
      assert_receive {:ash_feature_flags, MemoryInstance, %Event{key: "theme"}}
      refute_received {:ash_feature_flags, MemoryInstance, %Event{key: "off"}}
      MemoryInstance.refresh()
      assert_receive {:ash_feature_flags, MemoryInstance, %Event{type: :refreshed}}
    end

    test "a single key, and events with no key go only to :all subscribers" do
      assert :ok = AshFeatureFlags.Subscribers.subscribe(MemoryInstance, "beta")
      MemoryInstance.publish(Event.new(MemoryInstance, :updated, key: nil))
      refute_received {:ash_feature_flags, _, _}
      MemoryInstance.publish(Event.new(MemoryInstance, :updated, key: "beta"))
      assert_receive {:ash_feature_flags, _, %Event{key: "beta"}}
    end

    test "overlapping subscriptions deliver each event once" do
      MemoryInstance.subscribe()
      MemoryInstance.subscribe()
      MemoryInstance.subscribe(["beta"])
      MemoryInstance.subscribe(["beta", "theme"])
      MemoryInstance.publish(Event.new(MemoryInstance, :updated, key: "beta"))
      MemoryInstance.refresh()
      assert_receive {:ash_feature_flags, _, %Event{key: "beta"}}
      assert_receive {:ash_feature_flags, _, %Event{type: :refreshed}}
      refute_received {:ash_feature_flags, _, _}
    end

    test "unsubscribe removes every subscription of the caller for that instance only" do
      MemoryInstance.subscribe()
      MemoryInstance.subscribe(["beta"])
      AshFeatureFlags.Subscribers.subscribe(CachedInstance, :all)
      assert :ok = MemoryInstance.unsubscribe()
      MemoryInstance.publish(Event.new(MemoryInstance, :updated, key: "beta"))
      refute_received {:ash_feature_flags, MemoryInstance, _}

      AshFeatureFlags.Subscribers.dispatch(
        CachedInstance,
        Event.new(CachedInstance, :updated, key: "x")
      )

      assert_receive {:ash_feature_flags, CachedInstance, _}
      AshFeatureFlags.Subscribers.unsubscribe(CachedInstance)
    end

    test "other processes' subscriptions are independent" do
      parent = self()

      spawn_link(fn ->
        MemoryInstance.subscribe(["theme"])
        send(parent, :subscribed)

        receive do
          {:ash_feature_flags, _, %Event{key: key}} -> send(parent, {:child_got, key})
        end
      end)

      assert_receive :subscribed
      MemoryInstance.publish(Event.new(MemoryInstance, :updated, key: "beta"))
      MemoryInstance.publish(Event.new(MemoryInstance, :updated, key: "theme"))
      assert_receive {:child_got, "theme"}
    end
  end

  describe "writes and read-only stores" do
    test "stores without :write return {:error, :read_only}" do
      start_supervised!({FaultyInstance, store: {FakeStore, flags: @flags}})
      assert {:error, :read_only} = FaultyInstance.put_flag(key: "x")
      assert {:error, :read_only} = FaultyInstance.delete_flag(:beta)
      assert FaultyInstance.enabled?(:beta)
    end
  end

  describe "failing stores never crash evaluation" do
    for mode <- [:error, :raise, :throw, :garbage] do
      test "store mode #{mode}" do
        start_supervised!(
          {FaultyInstance, store: {FakeStore, mode: unquote(mode), flags: @flags}}
        )

        log =
          capture_log(fn ->
            assert %Evaluation{
                     key: "beta",
                     reason: :error,
                     error: :provider_error,
                     error_message: message
                   } =
                     FaultyInstance.evaluate(:beta)

            assert is_binary(message)
            refute FaultyInstance.enabled?(:beta)
            assert FaultyInstance.value(:beta, :default) == :default
            assert FaultyInstance.evaluate_all() == %{}
            assert {:error, _} = FaultyInstance.list_flags()
            assert {:error, _} = FaultyInstance.get_flag(:beta)
          end)

        assert log =~ "evaluate_all"
      end
    end

    test "errors are not cached" do
      start_supervised!(
        {FaultyInstance, store: {FakeStore, mode: :error, notify: self()}, cache: Cache.ETS}
      )

      FaultyInstance.evaluate(:beta)
      FaultyInstance.evaluate(:beta)
      assert_received {:store_call, :fetch_flag, "beta"}
      assert_received {:store_call, :fetch_flag, "beta"}
    end

    test "a stopped memory store table does not crash evaluate" do
      start_supervised!({FaultyInstance, store: {Store.Memory, flags: @flags}})
      rt = Instance.runtime!(FaultyInstance)
      :ets.delete(rt.store_state.table)
      assert %Evaluation{error: :provider_error} = FaultyInstance.evaluate(:beta)
    end
  end

  describe "remote evaluation stores" do
    setup do
      start_supervised!(
        {RemoteInstance,
         store: {FakeStore, flags: @flags, notify: self(), capabilities: [:remote_evaluation]},
         cache: Cache.ETS}
      )

      :ok
    end

    test "evaluations come from the store and are cached per context" do
      assert %Evaluation{value: true, reason: :targeting_match, metadata: %{targeting_key: "u1"}} =
               RemoteInstance.evaluate(:beta, targeting_key: "u1")

      assert RemoteInstance.enabled?(:beta, targeting_key: "u1")
      assert RemoteInstance.evaluate_all(targeting_key: "u1") |> Map.has_key?("theme")
      assert_received {:store_call, :evaluate_all, nil}
      refute_received {:store_call, :evaluate_all, nil}

      RemoteInstance.evaluate(:beta, targeting_key: "u2")
      assert_received {:store_call, :evaluate_all, nil}

      assert %Evaluation{error: :flag_not_found} =
               RemoteInstance.evaluate(:missing, targeting_key: "u1")

      refute_received {:store_call, _, _}
    end

    test "a change event orphans every cached evaluation" do
      RemoteInstance.evaluate(:beta, targeting_key: "u1")
      assert_received {:store_call, :evaluate_all, nil}
      RemoteInstance.publish(Event.new(RemoteInstance, :updated, key: "beta"))
      RemoteInstance.evaluate(:beta, targeting_key: "u1")
      assert_received {:store_call, :evaluate_all, nil}
    end

    test "provider errors" do
      stop_supervised!(RemoteInstance)

      start_supervised!(
        {RemoteInstance,
         store: {FakeStore, mode: :raise, capabilities: [:remote_evaluation]}, cache: Cache.ETS}
      )

      capture_log(fn ->
        assert %Evaluation{error: :provider_error, error_message: "store exploded"} =
                 RemoteInstance.evaluate(:beta)

        assert RemoteInstance.evaluate_all() == %{}
      end)
    end
  end

  describe "Store.Memory" do
    setup do
      start_memory()
      :ok
    end

    test "put_flag merges into the existing definition, bumps the version and validates" do
      assert {:ok,
              %Flag{key: "theme", version: 2, enabled: false, kind: :string, default_variant: "a"} =
                flag} =
               MemoryInstance.put_flag(%{"key" => "theme", "enabled" => false})

      assert %DateTime{} = flag.updated_at
      assert [%AshFeatureFlags.Rule{id: "nl"}] = flag.rules

      MemoryInstance.subscribe()

      assert {:error, errors} = MemoryInstance.put_flag(key: "theme", default_variant: "zzz")
      assert {:default_variant, _} = List.keyfind(errors, :default_variant, 0)
      assert {:error, [key: _]} = MemoryInstance.put_flag(key: "bad key!")
      refute_received {:ash_feature_flags, _, _}
      assert {:ok, %Flag{version: 2}} = MemoryInstance.get_flag(:theme)
    end

    test "delete of a missing flag" do
      assert {:error, :not_found} = MemoryInstance.delete_flag("nope")
    end

    test "invalid initial flags stop the instance from starting" do
      stop_supervised!(MemoryInstance)

      assert {:error, _} =
               start_supervised(
                 {MemoryInstance, store: {Store.Memory, flags: [%{key: "bad key"}]}}
               )
    end

    test "capabilities" do
      assert Store.Memory.capabilities(nil) == [:list, :write, :local_evaluation]
    end
  end

  describe "behaviour helpers" do
    test "normalize" do
      assert Store.normalize(Store.Memory) == {Store.Memory, []}
      assert Store.normalize({Store.Memory, a: 1}) == {Store.Memory, [a: 1]}
      assert Cache.normalize(nil) == {Cache.None, []}
      assert Cache.normalize(false) == {Cache.None, []}
      assert Cache.normalize(Cache.ETS) == {Cache.ETS, []}
      assert Cache.normalize({Cache.ETS, name: :x}) == {Cache.ETS, [name: :x]}
      assert AshFeatureFlags.Propagation.normalize(SpyPropagation) == {SpyPropagation, []}

      assert AshFeatureFlags.Propagation.normalize({SpyPropagation, a: 1}) ==
               {SpyPropagation, [a: 1]}
    end

    test "Cache.encode_key is stable and url-safe" do
      key = Cache.encode_key({:flag, "tenant", "beta"})
      assert key == Cache.encode_key({:flag, "tenant", "beta"})
      assert key =~ ~r/^[A-Za-z0-9_-]{24}$/
      refute key == Cache.encode_key({:flag, nil, "beta"})
    end

    test "Propagation encode/decode round trip" do
      flag =
        Flag.new(key: "beta", enabled: true, version: 3, updated_at: ~U[2026-01-01 00:00:00Z])

      event = %{
        Event.new(CachedInstance, :updated, key: "beta", version: 3, flag: flag, tenant: "acme")
        | at: ~U[2026-01-01 00:00:00.123456Z]
      }

      assert {:ok, decoded} =
               AshFeatureFlags.Propagation.decode(
                 AshFeatureFlags.Propagation.encode(event),
                 RemoteInstance
               )

      assert decoded.instance == RemoteInstance
      assert decoded.id == event.id
      assert decoded.type == :updated
      assert decoded.flag == flag
      assert decoded.tenant == "acme"
      assert decoded.origin == to_string(node())
      assert decoded.at == event.at

      refreshed = Event.new(CachedInstance, :refreshed)

      assert {:ok, %Event{type: :refreshed, flag: nil, key: nil}} =
               AshFeatureFlags.Propagation.decode(
                 AshFeatureFlags.Propagation.encode(refreshed),
                 CachedInstance
               )
    end

    test "Propagation.decode rejects garbage" do
      assert {:error, :invalid_event} =
               AshFeatureFlags.Propagation.decode("not a term", CachedInstance)

      assert {:error, :invalid_event} =
               AshFeatureFlags.Propagation.decode(
                 :erlang.term_to_binary(%{"id" => "x", "type" => "hacked"}),
                 CachedInstance
               )

      assert {:error, :invalid_event} =
               AshFeatureFlags.Propagation.decode(:erlang.term_to_binary([1, 2]), CachedInstance)
    end

    test "Event.to_map" do
      event = Event.new(CachedInstance, :created, key: "k", version: 1)

      assert %{"id" => _, "type" => "created", "key" => "k", "version" => 1, "at" => at} =
               Event.to_map(event)

      assert {:ok, _, _} = DateTime.from_iso8601(at)
    end
  end
end
