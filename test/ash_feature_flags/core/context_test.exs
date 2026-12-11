defmodule AshFeatureFlags.Core.ContextTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshFeatureFlags.Context
  alias AshFeatureFlags.Test.Core.CompositeActor
  alias AshFeatureFlags.Test.User

  defmodule PlainStruct do
    @moduledoc false
    defstruct [:id, :name]
  end

  defmodule NoIdStruct do
    @moduledoc false
    defstruct [:name]
  end

  defmodule Org do
    @moduledoc false
    defstruct [:slug]

    defimpl Ash.ToTenant do
      def to_tenant(%{slug: "map"}, _resource), do: %{nested: true}
      def to_tenant(%{slug: "raise"}, _resource), do: raise("no tenant")
      def to_tenant(%{slug: slug}, _resource), do: "org_" <> slug
    end
  end

  describe "new/1" do
    test "nil, an existing context, keywords and maps" do
      assert Context.new(nil) == %Context{}
      ctx = Context.new(targeting_key: "k")
      assert Context.new(ctx) == ctx
      assert Context.new(%{"targeting_key" => "k"}) == ctx
      assert Context.new(%{targetingKey: "k"}) == ctx
      assert Context.new(%{"targetingKey" => "k"}) == ctx
    end

    test "attributes get string keys and accept keyword lists" do
      assert Context.new(attributes: [country: "NL"]).attributes == %{"country" => "NL"}
      assert Context.new(attributes: %{country: "NL"}).attributes == %{"country" => "NL"}
      assert Context.new(attributes: nil).attributes == %{}
    end

    test "a targeting_key attribute becomes the targeting key" do
      ctx = Context.new(attributes: %{"targeting_key" => 42, "a" => 1})
      assert ctx.targeting_key == "42"
      assert ctx.attributes == %{"a" => 1}

      assert Context.new(targeting_key: "explicit", attributes: %{"targeting_key" => "attr"}).targeting_key ==
               "explicit"
    end

    test "targeting keys are strings" do
      assert Context.new(targeting_key: 123).targeting_key == "123"
      assert Context.new(targeting_key: :abc).targeting_key == "abc"
    end

    test "derives the targeting key from an Ash actor's primary key" do
      id = Ash.UUID.generate()
      user = struct(User, id: id, email: "a@b.c")
      assert Context.new(actor: user).targeting_key == id
      assert Context.new(actor: user, targeting_key: "x").targeting_key == "x"
      assert Context.new(actor: struct(User, id: nil)).targeting_key == nil
    end

    test "composite primary keys are joined with ':' in primary key order" do
      actor = struct(CompositeActor, org_id: "acme", user_id: 7)
      assert Ash.Resource.Info.primary_key(CompositeActor) == [:org_id, :user_id]
      assert Context.new(actor: actor).targeting_key == "acme:7"
      assert Context.new(actor: struct(CompositeActor, org_id: "acme")).targeting_key == nil
    end

    test "plain structs and maps use :id / \"id\"" do
      assert Context.new(actor: %PlainStruct{id: 5}).targeting_key == "5"
      assert Context.new(actor: %NoIdStruct{name: "x"}).targeting_key == nil
      assert Context.new(actor: %{id: 9}).targeting_key == "9"
      assert Context.new(actor: %{"id" => "s"}).targeting_key == "s"
      assert Context.new(actor: %{id: nil}).targeting_key == nil
      assert Context.new(actor: %{name: "no id"}).targeting_key == nil
      assert Context.new(actor: "a string actor").targeting_key == nil
      # an Ash resource without a primary key yields no key (not "")
      assert Ash.Resource.Info.primary_key(AshFeatureFlags.Test.Core.EmbeddedActor) == []

      assert Context.new(actor: struct(AshFeatureFlags.Test.Core.EmbeddedActor, name: "x")).targeting_key ==
               nil
    end

    test "keeps the tenant and actor" do
      ctx = Context.new(%{"tenant" => "acme", "actor" => %{id: 1}})
      assert ctx.tenant == "acme"
      assert ctx.actor == %{id: 1}
    end
  end

  describe "get/2" do
    setup do
      user = struct(User, id: "u-1", email: "jo@acme.com", plan: "pro")

      ctx =
        Context.new(
          actor: user,
          tenant: :acme,
          attributes: %{
            "country" => "NL",
            "org" => %{"id" => 3, "meta" => %{"tier" => "gold"}},
            "atom_keyed" => %{tier: "silver"},
            "dotted.key" => "literal"
          }
        )

      %{ctx: ctx}
    end

    test "targeting_key and tenant", %{ctx: ctx} do
      assert Context.get(ctx, "targeting_key") == "u-1"
      assert Context.get(ctx, "tenant") == "acme"
      assert Context.get(%Context{}, "tenant") == nil
      assert Context.get(%Context{tenant: 12}, "tenant") == "12"
      assert Context.get(%Context{tenant: "t"}, "tenant") == "t"
      assert Context.get(%Context{tenant: %Org{slug: "x"}}, "tenant") == "org_x"
      assert Context.get(%Context{tenant: {:weird, 1}}, "tenant") == "{:weird, 1}"
      assert Context.get(%Context{tenant: %Org{slug: "map"}}, "tenant") =~ "Org"
      assert Context.get(%Context{tenant: %Org{slug: "raise"}}, "tenant") =~ "Org"
    end

    test "actor paths", %{ctx: ctx} do
      assert Context.get(ctx, "actor.email") == "jo@acme.com"
      assert Context.get(ctx, "actor.plan") == "pro"
      assert Context.get(ctx, "actor.missing_field") == nil
      assert Context.get(ctx, "actor.never_an_existing_atom_xyz_123") == nil
      assert Context.get(ctx, "actor.email.deeper") == nil
      assert Context.get(%Context{}, "actor.email") == nil
      assert Context.get(Context.new(actor: %{"role" => "admin"}), "actor.role") == "admin"
    end

    test "attributes: exact keys first, then dotted paths", %{ctx: ctx} do
      assert Context.get(ctx, "country") == "NL"
      assert Context.get(ctx, "dotted.key") == "literal"
      assert Context.get(ctx, "org.id") == 3
      assert Context.get(ctx, "org.meta.tier") == "gold"
      assert Context.get(ctx, "atom_keyed.tier") == "silver"
      assert Context.get(ctx, "org.nope") == nil
      assert Context.get(ctx, "country.nope") == nil
      assert Context.get(ctx, "absent") == nil
    end
  end

  describe "hash/1" do
    test "is short, url-safe and stable" do
      ctx = Context.new(targeting_key: "a", tenant: "t", attributes: %{"x" => 1})
      hash = Context.hash(ctx)
      assert hash =~ ~r/^[A-Za-z0-9_-]{16}$/
      assert Context.hash(ctx) == hash

      assert Context.hash(Context.new(targeting_key: "a", tenant: "t", attributes: %{"x" => 1})) ==
               hash
    end

    test "differs when anything that affects evaluation differs" do
      base = Context.new(targeting_key: "a", tenant: "t", attributes: %{"x" => 1})
      hash = Context.hash(base)
      refute Context.hash(%{base | targeting_key: "b"}) == hash
      refute Context.hash(%{base | tenant: "u"}) == hash
      refute Context.hash(%{base | attributes: %{"x" => 2}}) == hash
      refute Context.hash(%{base | actor: %{id: 1}}) == hash
    end

    test "struct actors hash by module and key only" do
      a = Context.new(actor: struct(User, id: "1", email: "a"), targeting_key: "k")
      b = Context.new(actor: struct(User, id: "1", email: "b"), targeting_key: "k")
      c = Context.new(actor: struct(User, id: "2", email: "a"), targeting_key: "k")
      assert Context.hash(a) == Context.hash(b)
      refute Context.hash(a) == Context.hash(c)
    end

    property "does not depend on attribute insertion order (nested maps included)" do
      check all(
              pairs <-
                uniq_list_of(
                  tuple(
                    {string(:alphanumeric, min_length: 1),
                     one_of([integer(), string(:alphanumeric), boolean()])}
                  ),
                  uniq_fun: &elem(&1, 0),
                  min_length: 1,
                  max_length: 60
                )
            ) do
        forward = Map.new(pairs)
        backward = pairs |> Enum.reverse() |> Map.new()

        assert Context.hash(Context.new(attributes: forward)) ==
                 Context.hash(Context.new(attributes: backward))

        nested_f = Context.new(attributes: %{"n" => forward}, actor: %{"m" => forward})
        nested_b = Context.new(attributes: %{"n" => backward}, actor: %{"m" => backward})
        assert Context.hash(nested_f) == Context.hash(nested_b)
      end
    end
  end

  describe "to_map/1" do
    test "JSON-friendly attributes plus targeting_key and tenant" do
      ctx =
        Context.new(
          targeting_key: "k",
          tenant: :acme,
          attributes: %{
            "at" => ~U[2026-01-01 00:00:00Z],
            "naive" => ~N[2026-01-01 00:00:00],
            "day" => ~D[2026-01-01],
            "role" => :admin,
            "flag" => true,
            "none" => nil,
            "price" => Decimal.new("1.50"),
            "nested" => %{"when" => ~D[2026-02-02], list: [:a, ~D[2026-03-03]]},
            "tuple" => {1, 2},
            "user" => struct(User, id: "1")
          }
        )

      map = Context.to_map(ctx)
      assert map["targeting_key"] == "k"
      assert map["tenant"] == "acme"
      assert map["at"] == "2026-01-01T00:00:00Z"
      assert map["naive"] == "2026-01-01T00:00:00"
      assert map["day"] == "2026-01-01"
      assert map["role"] == "admin"
      assert map["flag"] == true
      assert map["none"] == nil
      assert map["price"] == "1.50"
      assert map["nested"] == %{"when" => "2026-02-02", "list" => ["a", "2026-03-03"]}
      assert map["tuple"] == "{1, 2}"
      assert is_binary(map["user"])
      assert {:ok, _} = Jason.encode(map)
      assert Context.to_map(%Context{}) == %{}
    end
  end

  describe "from_client/2" do
    test "nil uses the base only" do
      assert Context.from_client(nil, tenant: "t") == Context.new(tenant: "t")
      assert Context.from_client(nil) == %Context{}
    end

    test "targeting key (both spellings) and attributes" do
      ctx = Context.from_client(%{"targetingKey" => "u1", "country" => "NL"})
      assert ctx.targeting_key == "u1"
      assert ctx.attributes == %{"country" => "NL"}

      ctx = Context.from_client(%{"targeting_key" => "u2", "targetingKey" => "ignored", "a" => 1})
      assert ctx.targeting_key == "u2"
      assert ctx.attributes == %{"a" => 1}

      assert Context.from_client(%{country: "NL"}).attributes == %{"country" => "NL"}
    end

    test "merges client attributes over the base and keeps the base actor and tenant" do
      user = struct(User, id: "actor-1")

      ctx =
        Context.from_client(%{"country" => "BE", "plan" => "pro"},
          actor: user,
          tenant: "acme",
          attributes: %{country: "NL", app: "web"}
        )

      assert ctx.actor == user
      assert ctx.tenant == "acme"
      assert ctx.targeting_key == "actor-1"
      assert ctx.attributes == %{"country" => "BE", "plan" => "pro", "app" => "web"}
    end

    test "client-sent actor/tenant attributes cannot impersonate" do
      ctx =
        Context.from_client(%{"tenant" => "evil", "actor" => %{"role" => "admin"}},
          tenant: "acme"
        )

      assert Context.get(ctx, "tenant") == "acme"
      assert Context.get(ctx, "actor.role") == nil
    end
  end
end
