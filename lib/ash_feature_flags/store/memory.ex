defmodule AshFeatureFlags.Store.Memory do
  @moduledoc """
  An in-memory, writable store. Useful for tests, prototypes and static
  defaults (for example as the last store of a `Store.Composite`).

      store: {AshFeatureFlags.Store.Memory, flags: [
        %{key: "new_checkout", enabled: true},
        %{key: "theme", kind: :string, variants: %{"a" => "classic", "b" => "neo"},
          default_variant: "a", off_variant: "a", enabled: true}
      ]}

  Writes publish change events, so subscribers and propagation work exactly as
  with the Ash store. Data lives in a public ETS table owned by the instance and
  is not shared between nodes (other nodes still get the change events).
  """

  @behaviour AshFeatureFlags.Store

  alias AshFeatureFlags.{Event, Flag, Instance}

  @impl true
  def init(opts) do
    instance = Keyword.fetch!(opts, :instance)

    {:ok,
     %{instance: instance, table: table_name(instance), flags: Keyword.get(opts, :flags, [])}}
  end

  @impl true
  def capabilities(_), do: [:list, :write, :local_evaluation]

  @impl true
  def children(state, _instance) do
    [%{id: {__MODULE__, state.table}, start: {__MODULE__, :start_owner, [state]}}]
  end

  @doc false
  def start_owner(state) do
    Agent.start_link(fn ->
      table = :ets.new(state.table, [:named_table, :public, :set, read_concurrency: true])

      for attrs <- state.flags do
        flag = Flag.new(attrs) |> Map.put(:source, :memory)
        :ok = Flag.validate(flag) |> raise_invalid(flag)
        :ets.insert(table, {flag.key, flag})
      end

      table
    end)
  end

  defp raise_invalid(:ok, _), do: :ok

  defp raise_invalid({:error, errors}, flag),
    do: raise(ArgumentError, "invalid flag #{inspect(flag.key)}: #{inspect(errors)}")

  @impl true
  def fetch_flag(state, key, _ctx) do
    case :ets.lookup(state.table, key) do
      [{_, flag}] -> {:ok, flag}
      [] -> {:error, :not_found}
    end
  end

  @impl true
  def list_flags(state, _ctx) do
    {:ok, state.table |> :ets.tab2list() |> Enum.map(&elem(&1, 1))}
  end

  @impl true
  def put_flag(state, attrs, _opts) do
    attrs = Map.new(attrs)
    key = to_string(AshFeatureFlags.Flag.fetch_any(attrs, :key, nil))

    {existing, type} =
      case fetch_flag(state, key, nil) do
        {:ok, flag} -> {Flag.to_map(flag), :updated}
        _ -> {%{}, :created}
      end

    merged = Map.merge(existing, Map.new(attrs, fn {k, v} -> {to_string(k), v} end))
    flag = Flag.new(merged)

    flag = %{
      flag
      | version: (existing["version"] || 0) + 1,
        source: :memory,
        updated_at: DateTime.utc_now()
    }

    case Flag.validate(flag) do
      :ok ->
        :ets.insert(state.table, {flag.key, flag})

        Instance.publish(
          state.instance,
          Event.new(state.instance, type, key: flag.key, version: flag.version, flag: flag)
        )

        {:ok, flag}

      {:error, errors} ->
        {:error, errors}
    end
  end

  @impl true
  def delete_flag(state, key, _opts) do
    case fetch_flag(state, key, nil) do
      {:ok, flag} ->
        :ets.delete(state.table, key)

        Instance.publish(
          state.instance,
          Event.new(state.instance, :deleted, key: key, version: flag.version + 1)
        )

        :ok

      error ->
        error
    end
  end

  defp table_name(instance), do: Module.concat(instance, MemoryStore)
end
