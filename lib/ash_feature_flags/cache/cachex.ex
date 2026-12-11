if Code.ensure_loaded?(Cachex) do
  defmodule AshFeatureFlags.Cache.Cachex do
    @moduledoc """
    A node-local cache backed by [Cachex](https://hexdocs.pm/cachex).

    Let the library start a dedicated Cachex cache under the instance:

        config :my_app, MyApp.Flags,
          store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
          cache: {AshFeatureFlags.Cache.Cachex, cachex_opts: [hooks: [...]]}

    or use a cache your application already runs (entries are namespaced, so
    the cache can hold other data too):

        children = [{Cachex, [:my_cache, []]}, MyApp.Flags]

        cache: {AshFeatureFlags.Cache.Cachex, cache: :my_cache}

    Entries are stored under `{AshFeatureFlags.Cache.Cachex, namespace, key}`
    with Cachex's own per-entry expiration (`expire:`). `clear/1` empties a
    dedicated cache with `Cachex.clear/1`; on a shared cache it only deletes
    the keys of its own namespace.

    Errors from Cachex (for example the cache is not running) never reach
    evaluation: reads become `:miss`, writes `:ok`, and
    `[:ash_feature_flags, :cache, :error]` telemetry is emitted.

    Options:

      * `:cache` - name of an existing Cachex cache. When omitted, the library
        starts one named `<Instance>.Cachex`.
      * `:cachex_opts` - options for the cache the library starts.
      * `:namespace` - key namespace, defaults to the instance module.
    """

    @behaviour AshFeatureFlags.Cache

    alias AshFeatureFlags.Cache.Errors

    @typedoc false
    @type state :: %{
            cache: atom(),
            namespace: term(),
            dedicated?: boolean(),
            cachex_opts: keyword(),
            errors: Errors.t()
          }

    @impl AshFeatureFlags.Cache
    @spec init(keyword()) :: {:ok, state()}
    def init(opts) do
      instance = Keyword.get(opts, :instance)

      {cache, dedicated?} =
        case Keyword.fetch(opts, :cache) do
          {:ok, cache} -> {cache, false}
          :error -> {Module.concat(instance || __MODULE__, Cachex), true}
        end

      {:ok,
       %{
         cache: cache,
         namespace: Keyword.get(opts, :namespace, instance),
         dedicated?: dedicated?,
         cachex_opts: Keyword.get(opts, :cachex_opts, []),
         errors: Errors.new(__MODULE__, instance)
       }}
    end

    @impl AshFeatureFlags.Cache
    @spec children(state()) :: [Supervisor.child_spec()]
    def children(%{dedicated?: true} = state) do
      [
        %{
          id: {__MODULE__, state.cache},
          type: :supervisor,
          start: {Cachex, :start_link, [state.cache, state.cachex_opts]}
        }
      ]
    end

    def children(_state), do: []

    @impl AshFeatureFlags.Cache
    @spec get(state(), term()) :: {:ok, term()} | :miss
    def get(state, key) do
      case safely(state, :get, fn -> Cachex.get(state.cache, wrap(state, key)) end) do
        {:ok, {:v, value}} -> {:ok, value}
        _ -> :miss
      end
    end

    @impl AshFeatureFlags.Cache
    @spec put(state(), term(), term(), pos_integer() | :infinity) :: :ok
    def put(state, key, value, ttl) do
      opts = if ttl == :infinity, do: [], else: [expire: ttl]
      safely(state, :put, fn -> Cachex.put(state.cache, wrap(state, key), {:v, value}, opts) end)
      :ok
    end

    @impl AshFeatureFlags.Cache
    @spec delete(state(), term()) :: :ok
    def delete(state, key) do
      safely(state, :delete, fn -> Cachex.del(state.cache, wrap(state, key)) end)
      :ok
    end

    @impl AshFeatureFlags.Cache
    @spec clear(state()) :: :ok
    def clear(%{dedicated?: true} = state) do
      safely(state, :clear, fn -> Cachex.clear(state.cache) end)
      :ok
    end

    def clear(%{namespace: ns} = state) do
      with {:ok, keys} <- safely(state, :clear, fn -> Cachex.keys(state.cache) end) do
        for {__MODULE__, ^ns, _} = key <- keys, do: Cachex.del(state.cache, key)
      end

      :ok
    end

    defp wrap(%{namespace: ns}, key), do: {__MODULE__, ns, key}

    defp safely(state, operation, fun) do
      case fun.() do
        {:error, reason} ->
          Errors.failed(state.errors, operation, reason)
          :error

        other ->
          other
      end
    rescue
      e ->
        Errors.failed(state.errors, operation, e)
        :error
    catch
      :exit, reason ->
        Errors.failed(state.errors, operation, {:exit, reason})
        :error
    end
  end
end
