defmodule AshFeatureFlags.CacheProp.NebulexAdapter do
  @moduledoc """
  A minimal ETS-backed Nebulex 3 adapter for tests (Nebulex 3 ships its local
  adapter as a separate package that is not a dependency of this project).

      defmodule MyTestCache do
        use Nebulex.Cache, otp_app: :ash_feature_flags, adapter: AshFeatureFlags.CacheProp.NebulexAdapter
      end

  It implements `Nebulex.Adapter.KV` and `Nebulex.Adapter.Queryable` (only the
  `nil` query, i.e. "every entry", and `in: keys`), with per-entry TTLs.
  """

  @behaviour Nebulex.Adapter
  @behaviour Nebulex.Adapter.KV
  @behaviour Nebulex.Adapter.Queryable

  use Nebulex.Adapter.CompositeKV

  import Nebulex.Utils, only: [wrap_error: 2]

  @impl Nebulex.Adapter
  defmacro __before_compile__(_env), do: :ok

  @impl Nebulex.Adapter
  def init(opts) do
    name = opts[:name] || opts[:cache]
    table = Module.concat(name, Table)

    child =
      Supervisor.child_spec(
        {Agent, fn -> :ets.new(table, [:named_table, :public, :set, read_concurrency: true]) end},
        id: {__MODULE__, table}
      )

    {:ok, child, %{table: table, cache: opts[:cache], name: name}}
  end

  @impl Nebulex.Adapter.KV
  def fetch(%{table: table} = meta, key, _opts) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(table, key) do
      [{^key, value, exp}] when exp == :infinity or exp > now -> {:ok, value}
      _ -> wrap_error(Nebulex.KeyError, key: key, cache: meta.name, reason: :not_found)
    end
  end

  @impl Nebulex.Adapter.KV
  def put(%{table: table}, key, value, on_write, ttl, _keep_ttl?, _opts) do
    entry = {key, value, exp(ttl)}

    case on_write do
      :put_new -> {:ok, :ets.insert_new(table, entry)}
      :replace -> {:ok, :ets.update_element(table, key, [{2, value}, {3, exp(ttl)}])}
      :put -> {:ok, :ets.insert(table, entry)}
    end
  end

  @impl Nebulex.Adapter.KV
  def put_all(%{table: table}, entries, _on_write, ttl, _opts) do
    {:ok, :ets.insert(table, Enum.map(entries, fn {k, v} -> {k, v, exp(ttl)} end))}
  end

  @impl Nebulex.Adapter.KV
  def delete(%{table: table}, key, _opts) do
    :ets.delete(table, key)
    :ok
  end

  @impl Nebulex.Adapter.KV
  def take(meta, key, opts) do
    with {:ok, value} <- fetch(meta, key, opts) do
      :ets.delete(meta.table, key)
      {:ok, value}
    end
  end

  @impl Nebulex.Adapter.KV
  def update_counter(meta, key, amount, default, ttl, opts) do
    current =
      case fetch(meta, key, opts) do
        {:ok, v} -> v
        _ -> default
      end

    :ets.insert(meta.table, {key, current + amount, exp(ttl)})
    {:ok, current + amount}
  end

  @impl Nebulex.Adapter.KV
  def has_key?(meta, key, opts), do: {:ok, match?({:ok, _}, fetch(meta, key, opts))}

  @impl Nebulex.Adapter.KV
  def ttl(meta, key, opts) do
    with {:ok, _} <- fetch(meta, key, opts) do
      case :ets.lookup(meta.table, key) do
        [{_, _, :infinity}] -> {:ok, :infinity}
        [{_, _, exp}] -> {:ok, exp - System.monotonic_time(:millisecond)}
      end
    end
  end

  @impl Nebulex.Adapter.KV
  def expire(meta, key, ttl, _opts),
    do: {:ok, :ets.update_element(meta.table, key, {3, exp(ttl)})}

  @impl Nebulex.Adapter.KV
  def touch(meta, key, _opts), do: {:ok, :ets.member(meta.table, key)}

  @impl Nebulex.Adapter.Queryable
  def execute(%{table: table} = meta, %{op: op, query: query, select: select}, _opts) do
    entries = entries(meta, query)

    case op do
      :get_all -> {:ok, Enum.map(entries, &select(&1, select))}
      :count_all -> {:ok, length(entries)}
      :delete_all -> {:ok, Enum.count(entries, fn {k, _} -> :ets.delete(table, k) end)}
    end
  end

  @impl Nebulex.Adapter.Queryable
  def stream(meta, %{query: query, select: select}, _opts) do
    {:ok, meta |> entries(query) |> Stream.map(&select(&1, select))}
  end

  defp entries(%{table: table}, {:q, nil}) do
    now = System.monotonic_time(:millisecond)
    for {k, v, exp} <- :ets.tab2list(table), exp == :infinity or exp > now, do: {k, v}
  end

  defp entries(meta, {:in, keys}) do
    for key <- keys, {:ok, v} <- [fetch(meta, key, [])], do: {key, v}
  end

  defp select({k, _}, :key), do: k
  defp select({_, v}, :value), do: v
  defp select({k, v}, {:key, :value}), do: {k, v}
  defp select({k, v}, :entry), do: {k, v}

  defp exp(:infinity), do: :infinity
  defp exp(ttl), do: System.monotonic_time(:millisecond) + ttl
end

defmodule AshFeatureFlags.CacheProp.NebulexCache do
  @moduledoc """
  A Nebulex 3 cache module used by the `AshFeatureFlags.Cache.Nebulex` tests.

      start_supervised!(AshFeatureFlags.CacheProp.NebulexCache)
  """
  use Nebulex.Cache,
    otp_app: :ash_feature_flags,
    adapter: AshFeatureFlags.CacheProp.NebulexAdapter
end
