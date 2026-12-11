defmodule AshFeatureFlags.Cache.RedisTest do
  use ExUnit.Case, async: false
  @moduletag :redis

  alias AshFeatureFlags.Cache.Redis
  alias AshFeatureFlags.CacheProp.{Conformance, Servers}

  defp start(opts),
    do: Conformance.start_cache({Redis, Keyword.merge([url: Servers.redis_url()], opts)})

  test "keys are '<prefix>:<encoded key>' and the default prefix names the instance" do
    {Redis, state} = start([])
    key = {:flag, "tenant", "k"}
    :ok = Redis.put(state, key, 1, :infinity)

    redis_key = Redis.redis_key(state, key)
    assert redis_key == state.prefix <> ":" <> AshFeatureFlags.Cache.encode_key(key)
    assert state.prefix =~ ~r/^ash_feature_flags:AshFeatureFlags\.CacheProp\.Instance\.T\d+$/
    assert {:ok, 1} = Servers.command(:redis, ["EXISTS", redis_key])
  end

  test "ttls are set with PX; :infinity keys have none" do
    {Redis, state} = start([])
    :ok = Redis.put(state, :a, 1, 60_000)
    :ok = Redis.put(state, :b, 1, :infinity)

    assert {:ok, pttl} = Servers.command(:redis, ["PTTL", Redis.redis_key(state, :a)])
    assert pttl > 50_000 and pttl <= 60_000
    assert {:ok, -1} = Servers.command(:redis, ["PTTL", Redis.redis_key(state, :b)])
  end

  test "clear only unlinks keys under its prefix, with glob characters escaped" do
    prefix = "cache_prop*[test]?#{System.unique_integer([:positive])}"
    {Redis, state} = start(prefix: prefix)
    for i <- 1..1_200, do: :ok = Redis.put(state, {:k, i}, i, 60_000)

    lookalike = String.replace(prefix, ["*", "[", "]", "?"], "_") <> ":x"
    {:ok, "OK"} = Servers.command(:redis, ["SET", lookalike, "keep"])
    {:ok, "OK"} = Servers.command(:redis, ["SET", prefix <> "-other:x", "keep"])

    :ok = Redis.clear(state)

    assert {:ok, []} =
             Servers.command(:redis, [
               "KEYS",
               String.replace(prefix, ["*", "[", "]", "?"], &("\\" <> &1)) <> ":*"
             ])

    assert {:ok, "keep"} = Servers.command(:redis, ["GET", lookalike])
    assert {:ok, "keep"} = Servers.command(:redis, ["GET", prefix <> "-other:x"])
    Servers.command(:redis, ["DEL", lookalike, prefix <> "-other:x"])
  end

  test "a value that would create an atom is a miss, not an atom-table leak" do
    {Redis, state} = start([])
    name = "cache_prop_atom_never_created_#{System.unique_integer([:positive])}"
    payload = <<131, 119, byte_size(name), name::binary>>
    {:ok, "OK"} = Servers.command(:redis, ["SET", Redis.redis_key(state, :evil), payload])

    assert Redis.get(state, :evil) == :miss
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end

  test "connects with discrete options (database from the options wins over the URL)" do
    {Redis, state} =
      Conformance.start_cache({Redis, url: "redis://localhost:6379/0", database: 1, pool_size: 1})

    :ok = Redis.put(state, :discrete, :ok, 60_000)
    assert {:ok, 1} = Servers.command(:redis, ["EXISTS", Redis.redis_key(state, :discrete)])

    {Redis, state} = Conformance.start_cache({Redis, host: "localhost", port: 6379, database: 1})
    :ok = Redis.put(state, :discrete, :ok, 60_000)
    assert {:ok, 1} = Servers.command(:redis, ["EXISTS", Redis.redis_key(state, :discrete)])
  end

  test "connection options are translated for Redix" do
    alias AshFeatureFlags.Cache.Redis.Options
    {:ok, opts} = Options.validate(url: "valkeys://user:pw@cache.example:7000/3")
    start = Options.redix_start_options(opts)
    assert start[:host] == "cache.example"
    assert start[:port] == 7000
    assert start[:ssl] == true
    assert start[:password] == "pw"
    assert start[:database] in [3, "3"]

    {:ok, opts} =
      Options.validate(host: "h", password: "secret", ssl: true, redix_opts: [backoff_max: 1_000])

    assert Options.redix_start_options(opts)
           |> Keyword.take([:host, :port, :password, :ssl, :backoff_max])
           |> Enum.sort() ==
             Enum.sort(host: "h", port: 6379, password: "secret", ssl: true, backoff_max: 1_000)

    assert {:error, _} = Redis.init(instance: X, pool_size: 0)
  end

  test "Errors logs once per outage and again after a recovery" do
    import ExUnit.CaptureLog
    errors = AshFeatureFlags.Cache.Errors.new(Redis, SomeInstance)

    log =
      capture_log([level: :warning], fn ->
        AshFeatureFlags.Cache.Errors.failed(errors, :get, :closed)
        AshFeatureFlags.Cache.Errors.failed(errors, :put, :closed)
        AshFeatureFlags.Cache.Errors.succeeded(errors)
        AshFeatureFlags.Cache.Errors.failed(errors, :get, :closed)
        AshFeatureFlags.Cache.Errors.failed(errors, :get, :closed)
      end)

    assert length(Regex.scan(~r/is failing/, log)) == 2
  end
end

defmodule AshFeatureFlags.Cache.TieredTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.Cache.{ETS, PersistentTerm, Tiered}
  alias AshFeatureFlags.CacheProp.Conformance

  defp start(opts) do
    {Tiered, state} = Conformance.start_cache({Tiered, opts})
    {l1_mod, l1} = state.l1
    {l2_mod, l2} = state.l2
    %{tiered: state, l1: {l1_mod, l1}, l2: {l2_mod, l2}}
  end

  defp lget({mod, state}, key), do: mod.get(state, key)
  defp lput({mod, state}, key, value, ttl), do: mod.put(state, key, value, ttl)

  test "an L2 hit backfills L1" do
    %{tiered: t, l1: l1, l2: l2} = start(l1: ETS, l2: PersistentTerm)
    :ok = lput(l2, :k, :from_l2, :infinity)
    assert lget(l1, :k) == :miss

    assert Tiered.get(t, :k) == {:ok, :from_l2}
    assert lget(l1, :k) == {:ok, :from_l2}
  end

  test "writes, deletes and clear reach both levels" do
    %{tiered: t, l1: l1, l2: l2} = start(l1: ETS, l2: PersistentTerm)
    :ok = Tiered.put(t, :a, 1, :infinity)
    :ok = Tiered.put(t, :b, 2, :infinity)
    assert lget(l1, :a) == {:ok, 1} and lget(l2, :a) == {:ok, 1}

    :ok = Tiered.delete(t, :a)
    assert lget(l1, :a) == :miss and lget(l2, :a) == :miss

    :ok = Tiered.clear(t)
    assert lget(l1, :b) == :miss and lget(l2, :b) == :miss
  end

  test "L1 entries live at most l1_ttl, then refill from L2" do
    %{tiered: t, l1: l1, l2: l2} = start(l1: ETS, l2: PersistentTerm, l1_ttl: 100)
    :ok = Tiered.put(t, :k, :v, :infinity)
    Process.sleep(200)

    assert lget(l1, :k) == :miss
    assert lget(l2, :k) == {:ok, :v}
    assert Tiered.get(t, :k) == {:ok, :v}
    assert lget(l1, :k) == {:ok, :v}
  end

  @tag :redis
  test "with L2 down, L1 keeps serving and nothing raises" do
    import ExUnit.CaptureLog

    capture_log(fn ->
      %{tiered: t, l1: l1} =
        start(
          l1: ETS,
          l2: {AshFeatureFlags.Cache.Redis, host: "127.0.0.1", port: Conformance.closed_port()}
        )

      assert Tiered.get(t, :k) == :miss
      assert Tiered.put(t, :k, :v, 60_000) == :ok
      assert lget(l1, :k) == {:ok, :v}
      assert Tiered.get(t, :k) == {:ok, :v}
      assert Tiered.delete(t, :k) == :ok
      assert Tiered.get(t, :k) == :miss
      assert Tiered.clear(t) == :ok
    end)
  end

  test "a level that raises is logged and skipped" do
    import ExUnit.CaptureLog
    %{tiered: t} = start(l1: ETS, l2: PersistentTerm)
    broken = %{t | l2: {__MODULE__.Raising, nil}}

    log =
      capture_log(fn ->
        assert Tiered.put(broken, :k, :v, :infinity) == :ok
        assert Tiered.get(broken, :k) == {:ok, :v}
        assert Tiered.get(broken, :other) == :miss
      end)

    assert log =~ "tiered cache level"
  end

  test "needs an l2" do
    assert {:error, _} = Tiered.init(instance: X, l1: ETS)
  end

  defmodule Raising do
    @moduledoc false
    def get(_, _), do: raise("boom")
    def put(_, _, _, _), do: raise("boom")
  end
end

defmodule AshFeatureFlags.Cache.NebulexTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.CacheProp.Conformance
  alias AshFeatureFlags.CacheProp.NebulexCache, as: TestCache

  test "start: starts the cache under the instance and clear: :all empties it" do
    {_, state} =
      Conformance.start_cache(
        {AshFeatureFlags.Cache.Nebulex, cache: TestCache, start: [], clear: :all}
      )

    :ok = AshFeatureFlags.Cache.Nebulex.put(state, :k, 1, :infinity)
    :ok = TestCache.put(:foreign, 2)

    :ok = AshFeatureFlags.Cache.Nebulex.clear(state)
    assert AshFeatureFlags.Cache.Nebulex.get(state, :k) == :miss
    assert TestCache.fetch(:foreign) |> elem(0) == :error
  end

  test "dynamic caches" do
    start_supervised!({TestCache, name: :cache_prop_dynamic})

    {_, state} =
      Conformance.start_cache(
        {AshFeatureFlags.Cache.Nebulex, cache: TestCache, dynamic_cache: :cache_prop_dynamic}
      )

    :ok = AshFeatureFlags.Cache.Nebulex.put(state, :k, 1, :infinity)

    assert AshFeatureFlags.Cache.Nebulex.get(state, :k) == {:ok, 1}

    assert {:ok, 1} =
             TestCache.fetch(
               :cache_prop_dynamic,
               {AshFeatureFlags.Cache.Nebulex, state.namespace, :k},
               []
             )
  end

  test "a cache that is not running is a miss with telemetry, not an exception" do
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ash_feature_flags, :cache, :error],
      &Conformance.forward_telemetry/4,
      {self(), ref}
    )

    on_exit(fn -> :telemetry.detach(ref) end)
    {:ok, state} = AshFeatureFlags.Cache.Nebulex.init(instance: NotRunning, cache: TestCache)

    ExUnit.CaptureLog.capture_log(fn ->
      assert AshFeatureFlags.Cache.Nebulex.get(state, :k) == :miss
      assert AshFeatureFlags.Cache.Nebulex.put(state, :k, 1, 100) == :ok
      assert AshFeatureFlags.Cache.Nebulex.clear(state) == :ok
    end)

    assert_receive {:telemetry, ^ref, _, _,
                    %{operation: :get, adapter: AshFeatureFlags.Cache.Nebulex}}
  end

  test "rejects modules that are not Nebulex caches" do
    assert {:error, _} = AshFeatureFlags.Cache.Nebulex.init(instance: X, cache: String)
    assert {:error, _} = AshFeatureFlags.Cache.Nebulex.init(instance: X)

    assert {:error, _} =
             AshFeatureFlags.Cache.Nebulex.init(instance: X, cache: TestCache, clear: :bogus)
  end
end

defmodule AshFeatureFlags.Cache.CachexTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.CacheProp.Conformance

  test "a cache that is not running is a miss with telemetry, not an exception" do
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ash_feature_flags, :cache, :error],
      &Conformance.forward_telemetry/4,
      {self(), ref}
    )

    on_exit(fn -> :telemetry.detach(ref) end)
    {:ok, state} = AshFeatureFlags.Cache.Cachex.init(instance: X, cache: :cache_prop_not_running)

    ExUnit.CaptureLog.capture_log(fn ->
      assert AshFeatureFlags.Cache.Cachex.get(state, :k) == :miss
      assert AshFeatureFlags.Cache.Cachex.put(state, :k, 1, 100) == :ok
      assert AshFeatureFlags.Cache.Cachex.delete(state, :k) == :ok
      assert AshFeatureFlags.Cache.Cachex.clear(state) == :ok
    end)

    assert_receive {:telemetry, ^ref, _, _,
                    %{operation: :get, adapter: AshFeatureFlags.Cache.Cachex}}
  end
end
