defmodule AshFeatureFlags.Core.AuthorizationCacheTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Cache, Context, Evaluation, Instance, Store}
  alias AshFeatureFlags.Test.{Authorization, Core}
  alias AshFeatureFlags.Test.Authorization.{Actor, Flag, Flags, ListOnlyStore, Permissions}

  @moduletag :capture_log

  setup do
    start_supervised!(Permissions)
    Authorization.reset!()
    Authorization.seed!("a", "private", true)
    Authorization.seed!("b", "private", false)
    allowed = struct(Actor, id: "allowed")
    denied = struct(Actor, id: "denied")
    :ok = Permissions.grant(allowed, ["private"])
    %{allowed: allowed, denied: denied}
  end

  defp start_flags(store_opts \\ [], instance_opts \\ []) do
    store = {Store.Ash, Keyword.merge([resource: Flag, authorize?: true], store_opts)}
    opts = Keyword.merge([store: store, cache: Cache.ETS, ttl: :infinity], instance_opts)
    start_supervised!({Flags, opts})
  end

  for {first, second} <- [allowed: :denied, denied: :allowed] do
    test "definition and negative results remain isolated when #{first} reads first", ctx do
      start_flags()
      first = unquote(first)
      second = unquote(second)

      for role <- [first, second, first, second] do
        actor = Map.fetch!(ctx, role)

        if role == :allowed do
          assert {:ok, %{key: "private", enabled: true}} =
                   Flags.get_flag("private", tenant: "a", actor: actor)

          assert %Evaluation{value: true, error: nil} =
                   Flags.evaluate("private", tenant: "a", actor: actor)
        else
          assert {:error, :not_found} = Flags.get_flag("private", tenant: "a", actor: actor)

          assert %Evaluation{error: :flag_not_found} =
                   Flags.evaluate("private", tenant: "a", actor: actor)
        end
      end

      assert {:error, :not_found} = Flags.get_flag("private", tenant: "a")
      assert_cache_miss({:flag, "a", "private"})
    end

    test "lists and bulk evaluations remain isolated when #{first} reads first", ctx do
      start_flags()
      first = unquote(first)
      second = unquote(second)

      for role <- [first, second, first, second] do
        opts = [tenant: "a", actor: Map.fetch!(ctx, role)]

        if role == :allowed do
          assert {:ok, [%{key: "private"}]} = Flags.list_flags(opts)
          assert %{"private" => %Evaluation{value: true}} = Flags.evaluate_all(opts)
        else
          assert {:ok, []} = Flags.list_flags(opts)
          assert Flags.evaluate_all(opts) == %{}
        end
      end

      assert {:ok, []} = Flags.list_flags(tenant: "a")
      assert_cache_miss({:flags, "a"})
    end
  end

  test "filtered lists contain only the current actor's accessible rows", ctx do
    Authorization.seed!("a", "other")
    :ok = Permissions.grant(ctx.denied, ["other"])
    start_flags()

    for {actor, key} <- [
          {ctx.allowed, "private"},
          {ctx.denied, "other"},
          {ctx.allowed, "private"}
        ] do
      assert {:ok, [%{key: ^key}]} = Flags.list_flags(tenant: "a", actor: actor)
      assert Map.keys(Flags.evaluate_all(tenant: "a", actor: actor)) == [key]
    end
  end

  test "external permission revocation and grants take effect for the identical actor", ctx do
    start_flags()
    Flags.subscribe()
    opts = [tenant: "a", actor: ctx.allowed]
    hash = Context.hash(Context.new(opts))

    for keys <- [["private"], [], ["private"], []] do
      :ok = Permissions.grant(ctx.allowed, keys)
      assert Context.hash(Context.new(opts)) == hash

      if keys == [] do
        assert {:error, :not_found} = Flags.get_flag("private", opts)
        assert {:ok, []} = Flags.list_flags(opts)
        assert Flags.evaluate_all(opts) == %{}
      else
        assert {:ok, %{key: "private"}} = Flags.get_flag("private", opts)
        assert {:ok, [%{key: "private"}]} = Flags.list_flags(opts)
        assert %{"private" => %Evaluation{value: true}} = Flags.evaluate_all(opts)
      end

      refute_received {:ash_feature_flags, Flags, _}
    end
  end

  test "a changed actor role with the same identity is reauthorized", ctx do
    start_flags()
    privileged = %{ctx.denied | admin: true}

    assert Context.hash(Context.new(actor: privileged)) ==
             Context.hash(Context.new(actor: ctx.denied))

    for actor <- [privileged, ctx.denied, privileged, ctx.denied] do
      opts = [tenant: "a", actor: actor]

      if actor.admin do
        assert {:ok, %{key: "private"}} = Flags.get_flag("private", opts)
        assert {:ok, [%{key: "private"}]} = Flags.list_flags(opts)
      else
        assert {:error, :not_found} = Flags.get_flag("private", opts)
        assert {:ok, []} = Flags.list_flags(opts)
      end
    end
  end

  for source <- [:store_actor, :default_context] do
    test "#{source} is honored without reusing its results for an explicit actor", ctx do
      case unquote(source) do
        :store_actor -> start_flags(actor: ctx.allowed)
        :default_context -> start_flags([], default_context: [actor: ctx.allowed, tenant: "a"])
      end

      assert {:ok, %{key: "private"}} = Flags.get_flag("private", tenant: "a")
      assert {:ok, [%{key: "private"}]} = Flags.list_flags(tenant: "a")
      assert {:error, :not_found} = Flags.get_flag("private", tenant: "a", actor: ctx.denied)
      assert {:ok, []} = Flags.list_flags(tenant: "a", actor: ctx.denied)
      assert {:ok, %{key: "private"}} = Flags.get_flag("private", tenant: "a")
      assert {:ok, [%{key: "private"}]} = Flags.list_flags(tenant: "a")
    end
  end

  test "authorization failures remain failures after another actor warms both paths", ctx do
    Ash.DataLayer.Ets.stop(Core.PolicyFlag)

    Core.PolicyFlag
    |> Ash.Changeset.for_create(:create, %{key: "private", enabled: true}, authorize?: false)
    |> Ash.create!()

    start_flags(resource: Core.PolicyFlag)
    assert {:ok, %{key: "private"}} = Flags.get_flag("private", actor: ctx.allowed)
    assert {:ok, [%{key: "private"}]} = Flags.list_flags(actor: ctx.allowed)
    assert {:error, %Ash.Error.Forbidden{}} = Flags.get_flag("private")
    assert {:error, %Ash.Error.Forbidden{}} = Flags.list_flags()
    assert %Evaluation{error: :provider_error} = Flags.evaluate("private")
    assert Flags.evaluate_all() == %{}
  end

  test "tenants with the same key keep their own values and missing results", ctx do
    Authorization.seed!("a", "only_a")
    :ok = Permissions.grant(ctx.allowed, ["private", "only_a"])
    start_flags()

    for {tenant, expected} <- [{"a", true}, {"b", false}, {"a", true}] do
      opts = [tenant: tenant, actor: ctx.allowed]
      assert {:ok, %{enabled: ^expected}} = Flags.get_flag("private", opts)
      assert Flags.evaluate("private", opts).value == expected
      assert {:ok, []} = Flags.list_flags(tenant: tenant, actor: ctx.denied)
      assert {:error, :not_found} = Flags.get_flag("private", tenant: tenant, actor: ctx.denied)
    end

    assert {:error, :not_found} = Flags.get_flag("only_a", tenant: "b", actor: ctx.allowed)
    assert {:ok, %{key: "only_a"}} = Flags.get_flag("only_a", tenant: "a", actor: ctx.allowed)

    assert {:ok, [%{key: "private", enabled: false}]} =
             Flags.list_flags(tenant: "b", actor: ctx.allowed)

    assert {:ok, [%{key: "only_a"}, %{key: "private"}]} =
             Flags.list_flags(tenant: "a", actor: ctx.allowed)
  end

  for entries <- [:positive, :negative] do
    test "existing #{entries} shared cache entries are ignored on authorized reads", ctx do
      start_flags()
      legacy = AshFeatureFlags.Flag.new(key: "private", enabled: false, version: 100)

      {definition, list} =
        if unquote(entries) == :positive, do: {legacy, [legacy]}, else: {:not_found, []}

      put_cache({:flag, "a", "private"}, definition)
      put_cache({:flags, "a"}, list)

      assert {:error, :not_found} = Flags.get_flag("private", tenant: "a", actor: ctx.denied)
      assert {:ok, []} = Flags.list_flags(tenant: "a", actor: ctx.denied)

      assert {:ok, %{enabled: true, version: 1, source: :ash}} =
               Flags.get_flag("private", tenant: "a", actor: ctx.allowed)

      assert {:ok, [%{enabled: true, version: 1, source: :ash}]} =
               Flags.list_flags(tenant: "a", actor: ctx.allowed)
    end
  end

  test "the list-only store fallback reauthorizes positive and negative lookups", ctx do
    start_flags([], store: {ListOnlyStore, resource: Flag, authorize?: true})

    for actor <- [ctx.allowed, ctx.denied, ctx.allowed] do
      result = Flags.get_flag("private", tenant: "a", actor: actor)

      if actor == ctx.allowed,
        do: assert({:ok, %{key: "private"}} = result),
        else: assert(result == {:error, :not_found})
    end
  end

  for {first, second} <- [allowed: :denied, denied: :allowed] do
    test "nested composites retain per-actor priority when #{first} reads first", ctx do
      start_flags([],
        store:
          {Store.Composite,
           stores: [
             {Store.Composite, stores: [{Store.Ash, resource: Flag, authorize?: true}]},
             {Store.Memory, flags: [%{key: "private", enabled: false}]}
           ]}
      )

      first = unquote(first)
      second = unquote(second)

      for role <- [first, second, first, second] do
        expected = role == :allowed
        opts = [tenant: "a", actor: Map.fetch!(ctx, role)]
        assert {:ok, %{enabled: ^expected}} = Flags.get_flag("private", opts)
        assert {:ok, [%{enabled: ^expected}]} = Flags.list_flags(opts)
        assert Flags.evaluate("private", opts).value == expected
      end
    end
  end

  test "mixed remote composites reauthorize unchanged contexts after grants change", ctx do
    start_remote_composite()
    opts = [tenant: "a", actor: ctx.allowed]

    for keys <- [["private"], [], ["private"]] do
      :ok = Permissions.grant(ctx.allowed, keys)
      values = Flags.evaluate_all(opts)
      assert values["remote"].value == true

      if keys == [] do
        refute Map.has_key?(values, "private")
        assert Flags.evaluate("private", opts).error == :flag_not_found
      else
        assert values["private"].value == true
        assert Flags.evaluate("private", opts).value == true
      end
    end

    assert_cache_miss({:generation, "a"})
  end

  test "mixed remote composites reauthorize role changes with identical context hashes", ctx do
    start_remote_composite()
    privileged = %{ctx.denied | admin: true}
    assert Flags.evaluate("private", tenant: "a", actor: privileged).value == true
    assert Flags.evaluate("private", tenant: "a", actor: ctx.denied).error == :flag_not_found
    refute Map.has_key?(Flags.evaluate_all(tenant: "a", actor: ctx.denied), "private")
  end

  test "mixed remote composites ignore existing evaluation results", ctx do
    start_remote_composite()
    context = Context.new(tenant: "a", actor: ctx.denied)
    put_cache({:generation, "a"}, 99)

    put_cache({:evaluations, "a", 99, Context.hash(context)}, %{
      "private" => %Evaluation{key: "private", value: true, reason: :static}
    })

    assert Flags.evaluate("private", context).error == :flag_not_found
    assert Map.keys(Flags.evaluate_all(context)) == ["remote"]
  end

  test "the authorization capability matches the store's read option semantics" do
    for option <- [false, nil, true, :enabled] do
      caps = Store.Ash.capabilities(%{authorize?: option})
      assert :actor_authorization in caps == !!option
    end
  end

  defp start_remote_composite do
    start_flags([],
      store:
        {Store.Composite,
         stores: [
           {Store.Composite, stores: [{Store.Ash, resource: Flag, authorize?: true}]},
           {Core.FakeStore,
            capabilities: [:list, :remote_evaluation], flags: [%{key: "remote", enabled: true}]}
         ]}
    )
  end

  defp put_cache(key, value) do
    rt = Instance.runtime!(Flags)
    :ok = rt.cache.put(rt.cache_state, key, value, :infinity)
  end

  defp assert_cache_miss(key) do
    rt = Instance.runtime!(Flags)
    assert rt.cache.get(rt.cache_state, key) == :miss
  end
end
