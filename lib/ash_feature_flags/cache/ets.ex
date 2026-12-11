defmodule AshFeatureFlags.Cache.None do
  @moduledoc "No caching: every read goes to the store. The default."
  @behaviour AshFeatureFlags.Cache

  @impl true
  def init(_opts), do: {:ok, nil}
  @impl true
  def get(_, _), do: :miss
  @impl true
  def put(_, _, _, _), do: :ok
  @impl true
  def delete(_, _), do: :ok
  @impl true
  def clear(_), do: :ok
end

defmodule AshFeatureFlags.Cache.ETS do
  @moduledoc """
  A node-local ETS cache with per-entry TTLs.

      cache: {AshFeatureFlags.Cache.ETS, sweep_interval: :timer.minutes(1)}

  Reads go straight to the table (`read_concurrency: true`), so a cache hit
  costs one ETS lookup. Expired entries are ignored on read and removed by a
  periodic sweep. The table is owned by a process under the instance
  supervisor.

  Options: `:name` (table name, defaults to one derived from the instance),
  `:sweep_interval` (ms, default 60_000).
  """

  @behaviour AshFeatureFlags.Cache

  @impl AshFeatureFlags.Cache
  def init(opts) do
    instance = Keyword.get(opts, :instance, __MODULE__)
    name = Keyword.get(opts, :name, Module.concat(instance, EtsCache))
    {:ok, %{table: name, sweep_interval: Keyword.get(opts, :sweep_interval, 60_000)}}
  end

  @impl AshFeatureFlags.Cache
  def children(state),
    do: [
      %{id: {__MODULE__, state.table}, start: {GenServer, :start_link, [__MODULE__.Owner, state]}}
    ]

  @impl AshFeatureFlags.Cache
  def get(%{table: table}, key) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(table, key) do
      [{_, value, :infinity}] -> {:ok, value}
      [{_, value, expires}] when expires > now -> {:ok, value}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @impl AshFeatureFlags.Cache
  def put(%{table: table}, key, value, ttl) do
    :ets.insert(table, {key, value, expires_at(ttl)})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl AshFeatureFlags.Cache
  def delete(%{table: table}, key) do
    :ets.delete(table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl AshFeatureFlags.Cache
  def clear(%{table: table}) do
    :ets.delete_all_objects(table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp expires_at(:infinity), do: :infinity
  defp expires_at(ttl), do: System.monotonic_time(:millisecond) + ttl
end

defmodule AshFeatureFlags.Cache.ETS.Owner do
  @moduledoc false
  use GenServer

  @impl true
  def init(state) do
    :ets.new(state.table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    # entries are {key, value, expires_at}; :infinity is an atom and atoms sort after integers
    :ets.select_delete(state.table, [
      {{:_, :_, :"$1"}, [{:is_integer, :"$1"}, {:"=<", :"$1", now}], [true]}
    ])

    schedule(state)
    {:noreply, state}
  end

  defp schedule(state), do: Process.send_after(self(), :sweep, state.sweep_interval)
end
