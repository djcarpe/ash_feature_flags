if Code.ensure_loaded?(Redix) do
  defmodule AshFeatureFlags.Cache.Valkey do
    @moduledoc """
    A shared cache in [Valkey](https://valkey.io/), the open source fork of Redis.

        config :my_app, MyApp.Flags,
          store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
          cache: {AshFeatureFlags.Cache.Tiered,
                  l1: AshFeatureFlags.Cache.ETS,
                  l2: {AshFeatureFlags.Cache.Valkey, url: "valkey://valkey.internal:6379/0"}}

    Valkey speaks the same protocol (RESP) and supports the same commands as
    Redis, so this module is `AshFeatureFlags.Cache.Redis` with Valkey naming:

      * URLs may use `valkey://` (and `valkeys://` for TLS) as well as `redis://`;
        without a URL it connects to `localhost:6379`, Valkey's default port.
      * telemetry and log messages name `AshFeatureFlags.Cache.Valkey`;
      * connection processes are named `<Instance>.ValkeyCache.<n>`.

    Keys, value encoding, TTLs, the prefix-only `clear/1` and the failure
    behaviour (never raises; `:miss`/`:ok` plus
    `[:ash_feature_flags, :cache, :error]` telemetry and one log line per
    outage) are exactly those described in `AshFeatureFlags.Cache.Redis`,
    which also lists every option.
    """

    @behaviour AshFeatureFlags.Cache

    alias AshFeatureFlags.Cache.Redis

    @impl AshFeatureFlags.Cache
    @spec init(keyword()) :: {:ok, Redis.state()} | {:error, term()}
    def init(opts), do: Redis.init(__MODULE__, opts, [])

    @impl AshFeatureFlags.Cache
    @spec children(Redis.state()) :: [Supervisor.child_spec()]
    defdelegate children(state), to: Redis

    @impl AshFeatureFlags.Cache
    @spec get(Redis.state(), term()) :: {:ok, term()} | :miss
    defdelegate get(state, key), to: Redis

    @impl AshFeatureFlags.Cache
    @spec put(Redis.state(), term(), term(), pos_integer() | :infinity) :: :ok
    defdelegate put(state, key, value, ttl), to: Redis

    @impl AshFeatureFlags.Cache
    @spec delete(Redis.state(), term()) :: :ok
    defdelegate delete(state, key), to: Redis

    @impl AshFeatureFlags.Cache
    @spec clear(Redis.state()) :: :ok
    defdelegate clear(state), to: Redis
  end
end
