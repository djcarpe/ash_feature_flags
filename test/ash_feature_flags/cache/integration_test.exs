for name <- ~w(ETS PersistentTerm Redis Valkey Cachex Nebulex TieredRedis TieredValkey None) do
  defmodule Module.concat(AshFeatureFlags.CacheProp.IntegrationFlags, name) do
    @moduledoc false
    use AshFeatureFlags
  end
end

defmodule AshFeatureFlags.Cache.IntegrationTest do
  @moduledoc """
  An instance (Store.Memory) with each cache adapter: evaluation is served
  from the cache, and writes through the instance invalidate it.
  """
  use ExUnit.Case, async: false

  alias AshFeatureFlags.Cache
  alias AshFeatureFlags.CacheProp.{Conformance, IntegrationFlags, Servers}

  @caches [
    {IntegrationFlags.ETS, Cache.ETS, []},
    {IntegrationFlags.PersistentTerm, Cache.PersistentTerm, []},
    {IntegrationFlags.Redis, {Cache.Redis, url: Servers.redis_url()}, [:redis]},
    {IntegrationFlags.Valkey, {Cache.Valkey, url: Servers.valkey_url()}, [:valkey]},
    {IntegrationFlags.Cachex, Cache.Cachex, []},
    {IntegrationFlags.Nebulex,
     {Cache.Nebulex, cache: AshFeatureFlags.CacheProp.NebulexCache, start: []}, []},
    {IntegrationFlags.TieredRedis,
     {Cache.Tiered, l1: Cache.ETS, l2: {Cache.Redis, url: Servers.redis_url()}}, [:redis]},
    {IntegrationFlags.TieredValkey,
     {Cache.Tiered, l1: Cache.ETS, l2: {Cache.Valkey, url: Servers.valkey_url()}}, [:valkey]}
  ]

  setup context do
    instance = context[:instance]
    ref = make_ref()

    :telemetry.attach_many(
      ref,
      [[:ash_feature_flags, :store, :fetch, :start], [:ash_feature_flags, :cache, :hit]],
      &Conformance.forward_telemetry/4,
      {self(), ref}
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    if instance do
      start_supervised!(
        {instance,
         store: {AshFeatureFlags.Store.Memory, flags: [%{key: "beta", enabled: true}]},
         cache: context[:cache_spec]}
      )

      # shared caches outlive the instance between runs
      unless context[:backend_down] do
        AshFeatureFlags.Instance.runtime!(instance) |> then(& &1.cache.clear(&1.cache_state))
      end
    end

    %{ref: ref}
  end

  defp assert_store_fetch(ref, instance) do
    assert_received {:telemetry, ^ref, [:ash_feature_flags, :store, :fetch, :start], _,
                     %{instance: ^instance}}
  end

  defp refute_store_fetch(ref, instance) do
    refute_received {:telemetry, ^ref, [:ash_feature_flags, :store, :fetch, :start], _,
                     %{instance: ^instance}}
  end

  for {instance, spec, tags} <- @caches do
    @tag instance: instance, cache_spec: spec
    for tag <- tags, do: @tag([{tag, true}])

    test "#{inspect(spec)}: evaluation hits the cache and writes invalidate it", %{ref: ref} do
      instance = unquote(instance)

      assert instance.enabled?(:beta)
      assert_store_fetch(ref, instance)

      for _ <- 1..3, do: assert(instance.enabled?(:beta))
      refute_store_fetch(ref, instance)

      assert_received {:telemetry, ^ref, [:ash_feature_flags, :cache, :hit], _,
                       %{instance: ^instance}}

      {:ok, _} = instance.put_flag(%{key: "beta", enabled: false})
      refute instance.enabled?(:beta)
      assert_store_fetch(ref, instance)
      refute instance.enabled?(:beta)
      refute_store_fetch(ref, instance)

      # missing flags are cached too (negative caching)
      assert %{error: :flag_not_found} = instance.evaluate(:nope)
      assert_store_fetch(ref, instance)
      assert %{error: :flag_not_found} = instance.evaluate(:nope)
      refute_store_fetch(ref, instance)

      # creating it invalidates the negative entry
      {:ok, _} = instance.put_flag(%{key: "nope", enabled: true})
      assert instance.enabled?(:nope)
      assert_store_fetch(ref, instance)

      :ok = instance.delete_flag("beta")
      assert %{error: :flag_not_found} = instance.evaluate(:beta)
      assert_store_fetch(ref, instance)

      # refresh drops everything
      assert instance.enabled?(:nope)
      refute_store_fetch(ref, instance)
      instance.refresh()
      assert instance.enabled?(:nope)
      assert_store_fetch(ref, instance)
    end
  end

  @tag instance: IntegrationFlags.None, cache_spec: nil
  test "without a cache every evaluation reads the store", %{ref: ref} do
    assert IntegrationFlags.None.enabled?(:beta)
    assert_store_fetch(ref, IntegrationFlags.None)
    assert IntegrationFlags.None.enabled?(:beta)
    assert_store_fetch(ref, IntegrationFlags.None)
  end

  @tag :redis
  @tag backend_down: true
  @tag instance: IntegrationFlags.Redis,
       cache_spec: {Cache.Redis, host: "127.0.0.1", port: Conformance.closed_port()}
  test "with Redis down evaluation still works from the store", %{ref: ref} do
    ExUnit.CaptureLog.capture_log(fn ->
      assert IntegrationFlags.Redis.enabled?(:beta)
      assert IntegrationFlags.Redis.enabled?(:beta)
      {:ok, _} = IntegrationFlags.Redis.put_flag(%{key: "beta", enabled: false})
      refute IntegrationFlags.Redis.enabled?(:beta)
    end)

    assert_store_fetch(ref, IntegrationFlags.Redis)
  end
end
