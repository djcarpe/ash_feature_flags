defmodule AshFeatureFlags.Core.AuthorizationCacheConcurrencyTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Cache, Instance, Store}
  alias AshFeatureFlags.Test.{Authorization, Core}

  alias AshFeatureFlags.Test.Authorization.{
    Actor,
    BlockingAshStore,
    ConcurrentFlags,
    Flag,
    IndependentFlags,
    Permissions
  }

  setup do
    start_supervised!(Permissions)
    Authorization.reset!()
    Authorization.seed!("a", "private")
    Authorization.seed!("b", "private")
    allowed = struct(Actor, id: "allowed")
    denied = struct(Actor, id: "denied")
    :ok = Permissions.grant(allowed, ["private"])
    %{allowed: allowed, denied: denied}
  end

  for operation <- [:fetch, :list], {first, last} <- [denied: :allowed, allowed: :denied] do
    test "overlapping #{operation} reads stay isolated when #{last} completes last", ctx do
      operation = unquote(operation)
      last = unquote(last)

      start_supervised!(
        {ConcurrentFlags,
         store: {BlockingAshStore, resource: Flag, authorize?: true, observer: self()},
         cache: Cache.ETS}
      )

      tasks =
        Map.new([:allowed, :denied], fn role ->
          actor = Map.fetch!(ctx, role)
          task = Task.async(fn -> read(operation, ConcurrentFlags, actor, true) end)
          {role, task}
        end)

      # Both store reads have already applied their own Ash policy, and neither
      # has returned to Instance yet. Release them in a known order.
      barriers =
        Map.new([:allowed, :denied], fn role ->
          actor_id = Map.fetch!(ctx, role).id
          assert_receive {:authorized_store_read, pid, ref, ^operation, ^actor_id}, 5_000
          {role, {pid, ref}}
        end)

      first = unquote(first)

      for role <- [first, last] do
        {pid, ref} = Map.fetch!(barriers, role)
        send(pid, {:release_authorized_read, ref})
        assert_result(operation, role, Task.await(Map.fetch!(tasks, role)))
      end

      for role <- [:allowed, :denied, :allowed] do
        assert_result(operation, role, read(operation, ConcurrentFlags, Map.fetch!(ctx, role)))
      end

      rt = Instance.runtime!(ConcurrentFlags)
      assert Cache.ETS.get(rt.cache_state, {:flag, "a", "private"}) == :miss
      assert Cache.ETS.get(rt.cache_state, {:flags, "a"}) == :miss
    end
  end

  @stores [
    {"Memory", {Store.Memory, flags: [%{key: "private", enabled: true}]}},
    {"Ash without read authorization", {Store.Ash, resource: Flag, authorize?: false}},
    {"nested independent composites",
     {Store.Composite,
      stores: [
        {Store.Composite, stores: [{Store.Ash, resource: Flag, authorize?: false}]},
        {Store.Memory, flags: []}
      ]}}
  ]

  for {label, store} <- @stores do
    test "#{label} retains positive, negative and list cache hits across actors", ctx do
      Core.attach_telemetry([
        [:ash_feature_flags, :store, :fetch, :start],
        [:ash_feature_flags, :store, :list, :start]
      ])

      start_supervised!({IndependentFlags, store: unquote(Macro.escape(store)), cache: Cache.ETS})

      for actor <- [ctx.allowed, ctx.denied, nil, ctx.allowed] do
        assert {:ok, %{key: "private"}} =
                 IndependentFlags.get_flag("private", tenant: "a", actor: actor)
      end

      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 1

      for actor <- [ctx.denied, ctx.allowed, nil] do
        assert {:error, :not_found} =
                 IndependentFlags.get_flag("missing", tenant: "a", actor: actor)
      end

      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 1

      for actor <- [ctx.allowed, ctx.denied, nil] do
        assert {:ok, [%{key: "private"}]} =
                 IndependentFlags.list_flags(tenant: "a", actor: actor)
      end

      assert Core.drain_count([:ash_feature_flags, :store, :list, :start]) == 1

      # A different tenant must fetch its own positive, negative and list
      # entries; returning to the original tenant still hits its warm cache.
      for tenant <- ["b", "a", "b"] do
        assert {:ok, %{key: "private"}} = IndependentFlags.get_flag("private", tenant: tenant)
        assert {:error, :not_found} = IndependentFlags.get_flag("missing", tenant: tenant)
        assert {:ok, [%{key: "private"}]} = IndependentFlags.list_flags(tenant: tenant)
      end

      assert Core.drain_count([:ash_feature_flags, :store, :fetch, :start]) == 2
      assert Core.drain_count([:ash_feature_flags, :store, :list, :start]) == 1
    end
  end

  defp read(operation, instance, actor, barrier \\ false)

  defp read(:fetch, instance, actor, barrier),
    do: instance.get_flag("private", tenant: "a", actor: actor, attributes: %{barrier: barrier})

  defp read(:list, instance, actor, barrier),
    do: instance.list_flags(tenant: "a", actor: actor, attributes: %{barrier: barrier})

  defp assert_result(:fetch, :allowed, result),
    do: assert({:ok, %{key: "private"}} = result)

  defp assert_result(:fetch, :denied, result), do: assert(result == {:error, :not_found})
  defp assert_result(:list, :allowed, result), do: assert({:ok, [%{key: "private"}]} = result)
  defp assert_result(:list, :denied, result), do: assert(result == {:ok, []})
end
