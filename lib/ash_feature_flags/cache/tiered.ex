defmodule AshFeatureFlags.Cache.Tiered do
  @moduledoc """
  A two-level cache: a fast node-local L1 in front of a shared L2.

      config :my_app, MyApp.Flags,
        store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
        cache: {AshFeatureFlags.Cache.Tiered,
                l1: {AshFeatureFlags.Cache.ETS, []},
                l2: {AshFeatureFlags.Cache.Redis, url: "redis://localhost:6379"},
                l1_ttl: :timer.seconds(30)},
        propagation: [AshFeatureFlags.Propagation.PG]

  * Reads try L1, then L2. An L2 hit is copied into L1 (read-through
    backfill), so the next read on this node is local.
  * Writes and deletes go to both levels; `clear/1` clears both.
  * L1 entries live at most `:l1_ttl` (default 30 seconds), whatever the
    instance TTL. L1 is node-local: when a flag changes, the node where it
    changed invalidates its own L1 and the shared L2, and the other nodes'
    L1s are invalidated by the propagation adapters. `:l1_ttl` bounds how long
    a node without propagation (or that missed an event) can serve an old
    value.

  Each level is any cache adapter (`{module, opts}` or a module); both get the
  instance's `:instance` option and start their own processes. A failure in
  one level never hides the other: if L2 is down, L1 keeps serving and
  misses fall through to the store.

  Options: `:l1` (default `AshFeatureFlags.Cache.ETS`), `:l2` (required),
  `:l1_ttl` (milliseconds or `:infinity`).
  """

  @behaviour AshFeatureFlags.Cache

  require Logger

  alias AshFeatureFlags.Cache

  @typedoc false
  @type state :: %{
          l1: {module(), Cache.state()},
          l2: {module(), Cache.state()},
          l1_ttl: pos_integer() | :infinity,
          instance: module() | nil
        }

  @impl Cache
  @spec init(keyword()) :: {:ok, state()} | {:error, term()}
  def init(opts) do
    instance = Keyword.get(opts, :instance)

    with {:ok, l2_spec} <- fetch_l2(opts),
         {:ok, l1} <- init_level(Keyword.get(opts, :l1, Cache.ETS), instance),
         {:ok, l2} <- init_level(l2_spec, instance) do
      {:ok,
       %{
         l1: l1,
         l2: l2,
         l1_ttl: Keyword.get(opts, :l1_ttl, :timer.seconds(30)),
         instance: instance
       }}
    end
  end

  defp fetch_l2(opts) do
    case Keyword.fetch(opts, :l2) do
      {:ok, spec} when spec not in [nil, false] -> {:ok, spec}
      _ -> {:error, "AshFeatureFlags.Cache.Tiered needs an `l2:` cache"}
    end
  end

  defp init_level(spec, instance) do
    {mod, opts} = Cache.normalize(spec)
    Code.ensure_loaded!(mod)

    case mod.init(Keyword.put_new(opts, :instance, instance)) do
      {:ok, state} -> {:ok, {mod, state}}
      {:error, _} = error -> error
    end
  end

  @impl Cache
  @spec children(state()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children(%{l1: {m1, s1}, l2: {m2, s2}}) do
    Cache.children(m1, s1) ++ Cache.children(m2, s2)
  end

  @impl Cache
  @spec get(state(), term()) :: {:ok, term()} | :miss
  def get(state, key) do
    case level(state, state.l1, :get, [key], :miss) do
      {:ok, _} = hit ->
        hit

      _ ->
        case level(state, state.l2, :get, [key], :miss) do
          {:ok, value} = hit ->
            level(state, state.l1, :put, [key, value, state.l1_ttl], :ok)
            hit

          _ ->
            :miss
        end
    end
  end

  @impl Cache
  @spec put(state(), term(), term(), pos_integer() | :infinity) :: :ok
  def put(state, key, value, ttl) do
    level(state, state.l2, :put, [key, value, ttl], :ok)
    level(state, state.l1, :put, [key, value, min_ttl(ttl, state.l1_ttl)], :ok)
    :ok
  end

  @impl Cache
  @spec delete(state(), term()) :: :ok
  def delete(state, key) do
    # L2 first: a concurrent reader on this node that misses L1 must not
    # backfill it from a stale L2 entry deleted a moment later.
    level(state, state.l2, :delete, [key], :ok)
    level(state, state.l1, :delete, [key], :ok)
    :ok
  end

  @impl Cache
  @spec clear(state()) :: :ok
  def clear(state) do
    level(state, state.l2, :clear, [], :ok)
    level(state, state.l1, :clear, [], :ok)
    :ok
  end

  defp min_ttl(:infinity, l1), do: l1
  defp min_ttl(ttl, :infinity), do: ttl
  defp min_ttl(ttl, l1), do: min(ttl, l1)

  defp level(state, {mod, level_state}, fun, args, fallback) do
    apply(mod, fun, [level_state | args])
  catch
    kind, reason ->
      Logger.warning(
        "[ash_feature_flags] #{inspect(state.instance)} tiered cache level #{inspect(mod)} #{fun} failed: " <>
          Exception.format_banner(kind, reason)
      )

      fallback
  end
end
