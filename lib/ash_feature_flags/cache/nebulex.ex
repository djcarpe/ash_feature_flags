if Code.ensure_loaded?(Nebulex.Cache) do
  defmodule AshFeatureFlags.Cache.Nebulex do
    @moduledoc """
    Caches through a [Nebulex 3](https://hexdocs.pm/nebulex) cache module you
    define, which gives access to every Nebulex adapter: local generational
    caches, partitioned and replicated caches across a cluster, multilevel
    caches, Redis, Memcached and so on.

        defmodule MyApp.Cache do
          use Nebulex.Cache, otp_app: :my_app, adapter: Nebulex.Adapters.Local
        end

        # application.ex: start your cache before the flags instance
        children = [MyApp.Cache, MyApp.Flags]

        config :my_app, MyApp.Flags,
          store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
          cache: {AshFeatureFlags.Cache.Nebulex, cache: MyApp.Cache}

    Entries are stored under `{AshFeatureFlags.Cache.Nebulex, namespace, key}`
    with Nebulex's per-entry `:ttl`, so the cache can hold your other data too.

    Options:

      * `:cache` (required) - the module that does `use Nebulex.Cache`.
      * `:dynamic_cache` - name of a dynamic cache of that module (see
        "Dynamic caches" in the Nebulex docs); calls go to that instance.
      * `:start` - keyword options to start the cache under the instance
        supervisor (`{cache, start_opts}`), for caches dedicated to flags.
        By default the cache is expected to be running already.
      * `:namespace` - key namespace, defaults to the instance module.
      * `:clear` - how `clear/1` works. `:namespace` (default) streams the
        cache's keys and deletes only this namespace's entries; it needs an
        adapter implementing `Nebulex.Adapter.Queryable`. `:all` calls
        `delete_all/2`, for caches dedicated to flags.

    Nebulex reports errors as `{:error, reason}` (for example when a remote
    node or server is unreachable); they never reach evaluation: reads become
    `:miss`, writes `:ok`, and `[:ash_feature_flags, :cache, :error]` telemetry
    is emitted with a single warning per outage.
    """

    @behaviour AshFeatureFlags.Cache

    alias AshFeatureFlags.Cache.Errors

    @typedoc false
    @type state :: %{
            cache: module(),
            prefix: list(),
            namespace: term(),
            clear: :namespace | :all,
            start: keyword() | nil,
            errors: Errors.t()
          }

    @impl AshFeatureFlags.Cache
    @spec init(keyword()) :: {:ok, state()} | {:error, term()}
    def init(opts) do
      instance = Keyword.get(opts, :instance)

      with {:ok, cache} <- fetch_cache(opts),
           {:ok, clear} <- fetch_clear(opts) do
        {:ok,
         %{
           cache: cache,
           prefix: if(dyn = opts[:dynamic_cache], do: [dyn], else: []),
           namespace: Keyword.get(opts, :namespace, instance),
           clear: clear,
           start: opts[:start],
           errors: Errors.new(__MODULE__, instance)
         }}
      end
    end

    defp fetch_cache(opts) do
      case Keyword.fetch(opts, :cache) do
        {:ok, cache} when is_atom(cache) and cache != nil ->
          if Code.ensure_loaded?(cache) and function_exported?(cache, :fetch, 2),
            do: {:ok, cache},
            else: {:error, "#{inspect(cache)} is not a Nebulex cache module"}

        _ ->
          {:error, "AshFeatureFlags.Cache.Nebulex needs a `cache: MyApp.Cache` option"}
      end
    end

    defp fetch_clear(opts) do
      case Keyword.get(opts, :clear, :namespace) do
        clear when clear in [:namespace, :all] -> {:ok, clear}
        other -> {:error, "invalid :clear option #{inspect(other)}, expected :namespace or :all"}
      end
    end

    @impl AshFeatureFlags.Cache
    @spec children(state()) :: [Supervisor.child_spec()]
    def children(%{start: start} = state) when is_list(start),
      do: [Supervisor.child_spec({state.cache, start}, id: {__MODULE__, state.cache})]

    def children(_state), do: []

    @impl AshFeatureFlags.Cache
    @spec get(state(), term()) :: {:ok, term()} | :miss
    def get(state, key) do
      case call(state, :get, :fetch, [wrap(state, key), []]) do
        {:ok, value} -> {:ok, value}
        _ -> :miss
      end
    end

    @impl AshFeatureFlags.Cache
    @spec put(state(), term(), term(), pos_integer() | :infinity) :: :ok
    def put(state, key, value, ttl) do
      _ = call(state, :put, :put, [wrap(state, key), value, [ttl: ttl]])
      :ok
    end

    @impl AshFeatureFlags.Cache
    @spec delete(state(), term()) :: :ok
    def delete(state, key) do
      _ = call(state, :delete, :delete, [wrap(state, key), []])
      :ok
    end

    @impl AshFeatureFlags.Cache
    @spec clear(state()) :: :ok
    def clear(%{clear: :all} = state) do
      _ = call(state, :clear, :delete_all, [[], []])
      :ok
    end

    def clear(%{namespace: ns} = state) do
      with {:ok, stream} <- call(state, :clear, :stream, [[select: :key], []]) do
        stream
        |> Stream.filter(&match?({__MODULE__, ^ns, _}, &1))
        |> Stream.chunk_every(500)
        |> Enum.each(fn keys -> call(state, :clear, :delete_all, [[in: keys], []]) end)
      end

      :ok
    end

    defp wrap(%{namespace: ns}, key), do: {__MODULE__, ns, key}

    defp call(state, operation, fun, args) do
      case apply(state.cache, fun, state.prefix ++ args) do
        {:error, %Nebulex.KeyError{}} ->
          Errors.succeeded(state.errors)
          :miss

        {:error, reason} ->
          Errors.failed(state.errors, operation, reason)
          :error

        result ->
          Errors.succeeded(state.errors)
          result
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
