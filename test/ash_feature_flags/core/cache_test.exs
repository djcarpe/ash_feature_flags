defmodule AshFeatureFlags.Core.CacheTest do
  use ExUnit.Case, async: true

  alias AshFeatureFlags.Cache

  describe "Cache.ETS" do
    setup do
      name = :"core_cache_test_#{System.unique_integer([:positive])}"
      {:ok, state} = Cache.ETS.init(name: name, sweep_interval: 60_000, instance: __MODULE__)
      [child] = Cache.ETS.children(state)
      owner = start_supervised!(child)
      %{state: state, owner: owner}
    end

    test "init derives the table name from the instance" do
      assert {:ok, %{table: MyInstance.EtsCache, sweep_interval: 60_000}} =
               Cache.ETS.init(instance: MyInstance)

      assert {:ok, %{table: AshFeatureFlags.Cache.ETS.EtsCache}} = Cache.ETS.init([])
    end

    test "get/put/delete/clear", %{state: state} do
      assert Cache.ETS.get(state, :k) == :miss
      assert :ok = Cache.ETS.put(state, :k, %{v: 1}, :infinity)
      assert Cache.ETS.get(state, :k) == {:ok, %{v: 1}}
      assert :ok = Cache.ETS.put(state, {:flag, nil, "a"}, :not_found, 60_000)
      assert Cache.ETS.get(state, {:flag, nil, "a"}) == {:ok, :not_found}
      assert :ok = Cache.ETS.put(state, :nil_value, nil, :infinity)
      assert Cache.ETS.get(state, :nil_value) == {:ok, nil}
      assert :ok = Cache.ETS.delete(state, :k)
      assert Cache.ETS.get(state, :k) == :miss
      assert :ok = Cache.ETS.delete(state, :never_there)
      assert :ok = Cache.ETS.clear(state)
      assert Cache.ETS.get(state, {:flag, nil, "a"}) == :miss
    end

    test "expired entries are misses and the sweep removes them", %{state: state, owner: owner} do
      # an entry written with an expiry in the past (as if its ttl had elapsed)
      :ets.insert(state.table, {:old, 1, System.monotonic_time(:millisecond) - 1})
      :ok = Cache.ETS.put(state, :fresh, 2, 60_000)
      :ok = Cache.ETS.put(state, :forever, 3, :infinity)
      assert Cache.ETS.get(state, :old) == :miss
      assert :ets.info(state.table, :size) == 3

      send(owner, :sweep)
      _ = :sys.get_state(owner)
      assert :ets.lookup(state.table, :old) == []
      assert Cache.ETS.get(state, :fresh) == {:ok, 2}
      assert Cache.ETS.get(state, :forever) == {:ok, 3}
    end

    test "a ttl in milliseconds expires", %{state: state} do
      :ok = Cache.ETS.put(state, :short, 1, 1)
      [{:short, 1, expires}] = :ets.lookup(state.table, :short)
      assert_in_delta expires, System.monotonic_time(:millisecond), 5
    end

    test "a missing table never raises" do
      state = %{table: :core_cache_test_no_such_table, sweep_interval: 1}
      assert Cache.ETS.get(state, :k) == :miss
      assert Cache.ETS.put(state, :k, 1, 10) == :ok
      assert Cache.ETS.delete(state, :k) == :ok
      assert Cache.ETS.clear(state) == :ok
    end
  end

  describe "Cache.None" do
    test "never stores anything" do
      assert {:ok, state} = Cache.None.init([])
      assert :ok = Cache.None.put(state, :k, 1, :infinity)
      assert Cache.None.get(state, :k) == :miss
      assert :ok = Cache.None.delete(state, :k)
      assert :ok = Cache.None.clear(state)
      assert Cache.children(Cache.None, state) == []
    end
  end
end
