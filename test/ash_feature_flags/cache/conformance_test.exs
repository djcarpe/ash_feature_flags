alias AshFeatureFlags.Cache
alias AshFeatureFlags.CacheProp.{Conformance, Servers}

defmodule AshFeatureFlags.Cache.ETSConformanceTest do
  use Conformance
  def cache_spec(_), do: {Cache.ETS, []}
end

defmodule AshFeatureFlags.Cache.NoneConformanceTest do
  use Conformance, stores?: false
  def cache_spec(_), do: Cache.None
end

defmodule AshFeatureFlags.Cache.PersistentTermConformanceTest do
  use Conformance
  def cache_spec(_), do: Cache.PersistentTerm
end

defmodule AshFeatureFlags.Cache.RedisConformanceTest do
  use Conformance, down?: true
  @moduletag :redis

  setup_all do
    Servers.flushdb(:redis)
    :ok
  end

  def cache_spec(_), do: {Cache.Redis, url: Servers.redis_url(), pool_size: 3}

  def down_spec(_),
    do: {Cache.Redis, host: "127.0.0.1", port: Conformance.closed_port(), database: 1}
end

defmodule AshFeatureFlags.Cache.ValkeyConformanceTest do
  use Conformance, down?: true
  @moduletag :valkey

  setup_all do
    Servers.flushdb(:valkey)
    :ok
  end

  def cache_spec(_), do: {Cache.Valkey, host: "localhost", port: 6380, database: 1}
  def down_spec(_), do: {Cache.Valkey, url: "valkey://127.0.0.1:#{Conformance.closed_port()}/1"}
end

defmodule AshFeatureFlags.Cache.CachexConformanceTest do
  use Conformance
  def cache_spec(_), do: {Cache.Cachex, []}
end

defmodule AshFeatureFlags.Cache.CachexSharedConformanceTest do
  use Conformance

  setup_all do
    start_supervised!(%{
      id: :shared_cachex,
      type: :supervisor,
      start: {Cachex, :start_link, [:cache_prop_shared, []]}
    })

    :ok
  end

  def cache_spec(_), do: {Cache.Cachex, cache: :cache_prop_shared}
end

defmodule AshFeatureFlags.Cache.NebulexConformanceTest do
  use Conformance

  setup_all do
    start_supervised!(AshFeatureFlags.CacheProp.NebulexCache)
    :ok
  end

  def cache_spec(_), do: {Cache.Nebulex, cache: AshFeatureFlags.CacheProp.NebulexCache}
end

defmodule AshFeatureFlags.Cache.TieredRedisConformanceTest do
  use Conformance
  @moduletag :redis

  def cache_spec(_),
    do: {Cache.Tiered, l1: Cache.ETS, l2: {Cache.Redis, url: Servers.redis_url()}}
end

defmodule AshFeatureFlags.Cache.TieredValkeyConformanceTest do
  use Conformance
  @moduletag :valkey

  def cache_spec(_),
    do: {Cache.Tiered, l1: Cache.PersistentTerm, l2: {Cache.Valkey, url: Servers.valkey_url()}}
end
