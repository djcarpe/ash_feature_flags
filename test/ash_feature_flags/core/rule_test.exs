defmodule AshFeatureFlags.Core.RuleTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshFeatureFlags.{Condition, Context, Evaluator, Rule}

  defp holds?(operator, actual, values, opts \\ []) do
    condition =
      Condition.new(%{
        attribute: "a",
        operator: operator,
        values: values,
        negate: opts[:negate] || false
      })

    Evaluator.condition_matches?(condition, Context.new(attributes: %{"a" => actual}))
  end

  describe "Condition.new/1" do
    test "atom/string keys, keyword lists, single value and operator parsing" do
      assert %Condition{
               attribute: "email",
               operator: :ends_with,
               values: ["@a.com"],
               negate: false
             } =
               Condition.new(%{
                 "attribute" => "email",
                 "operator" => "ends_with",
                 "values" => ["@a.com"]
               })

      assert %Condition{attribute: "n", operator: :gt, values: [3], negate: true} =
               Condition.new(attribute: :n, operator: :gt, value: 3, negate: true)

      assert Condition.new(%{attribute: "a", values: "x"}).values == ["x"]
      assert Condition.new(%{attribute: "a"}).values == []
      assert Condition.new(%{attribute: "a"}).operator == :eq
      assert Condition.new(%{attribute: "a", operator: "bogus"}).operator == :invalid
      assert Condition.new(%{attribute: "a", operator: :bogus}).operator == :invalid
      assert Condition.new(%{attribute: "a", operator: 1}).operator == :invalid
      assert Condition.new(%{attribute: "a", negate: "true"}).negate == false
      assert Condition.new(%{}).attribute == nil

      condition = Condition.new(attribute: "a", values: [1])
      assert Condition.new(condition) == condition
    end

    test "every operator parses from its string form" do
      for op <- Condition.operators() do
        assert Condition.new(%{"attribute" => "a", "operator" => Atom.to_string(op)}).operator ==
                 op
      end

      assert length(Condition.operators()) == 22
    end
  end

  describe "Condition.validate/1" do
    test "every error path" do
      assert {:error, "condition needs an attribute"} =
               Condition.validate(Condition.new(%{values: [1]}))

      assert {:error, "condition needs an attribute"} =
               Condition.validate(Condition.new(%{attribute: "", values: [1]}))

      assert {:error, "unknown operator" <> _} =
               Condition.validate(Condition.new(%{attribute: "a", operator: "x", values: [1]}))

      assert {:error, "condition on a needs at least one value"} =
               Condition.validate(Condition.new(%{attribute: "a"}))

      assert {:error, "condition on a has an invalid regex"} =
               Condition.validate(
                 Condition.new(%{attribute: "a", operator: :matches, values: ["("]})
               )

      assert {:error, "condition on a has an invalid regex"} =
               Condition.validate(
                 Condition.new(%{attribute: "a", operator: :matches, values: [1]})
               )
    end

    test "valid conditions" do
      assert :ok = Condition.validate(Condition.new(%{attribute: "a", operator: :exists}))
      assert :ok = Condition.validate(Condition.new(%{attribute: "a", operator: :not_exists}))

      assert :ok =
               Condition.validate(
                 Condition.new(%{attribute: "a", operator: :matches, values: ["^a.*$"]})
               )

      assert :ok =
               Condition.validate(Condition.new(%{attribute: "a", operator: :in, values: [1, 2]}))
    end
  end

  describe "Condition.to_map/1" do
    test "only includes negate when true and round-trips" do
      plain = Condition.new(attribute: "a", operator: :in, values: [1, "b"])

      assert Condition.to_map(plain) == %{
               "attribute" => "a",
               "operator" => "in",
               "values" => [1, "b"]
             }

      negated = %{plain | negate: true}
      assert Condition.to_map(negated)["negate"] == true
      assert Condition.new(Condition.to_map(negated)) == negated
      assert Condition.new(Condition.to_map(plain)) == plain
    end
  end

  describe "Rule" do
    test "new/1 defaults and parsing" do
      assert %Rule{
               id: nil,
               match: :all,
               conditions: [],
               variant: nil,
               rollout: nil,
               bucket_by: "targeting_key"
             } = Rule.new(%{})

      rule =
        Rule.new(
          id: :beta,
          description: "d",
          match: :any,
          conditions: [%{attribute: "a", operator: :eq, values: [1]}],
          rollout: %{on: 50, off: 50},
          bucket_by: :tenant
        )

      assert %Rule{
               id: "beta",
               match: :any,
               rollout: %{"on" => 50, "off" => 50},
               bucket_by: "tenant"
             } = rule

      assert [%Condition{attribute: "a"}] = rule.conditions
      assert Rule.new(%{"match" => "whatever"}).match == :all
      assert Rule.new(%{"bucket_by" => nil}).bucket_by == "targeting_key"

      assert Rule.new(%{"conditions" => %{"attribute" => "x", "values" => [1]}}).conditions
             |> length() == 1

      assert Rule.new(rule) == rule
    end

    test "to_map/1 leaves nil fields out and round-trips" do
      rule = Rule.new(variant: "on", conditions: [%{attribute: "a", operator: :exists}])
      map = Rule.to_map(rule)
      refute Map.has_key?(map, "id")
      refute Map.has_key?(map, "rollout")
      assert map["match"] == "all"
      assert Rule.new(map) == rule

      split =
        Rule.new(id: "s", match: :any, rollout: %{"a" => 10, "b" => 90}, bucket_by: "actor.id")

      assert Rule.new(Rule.to_map(split)) == split
    end

    property "to_map/new round-trips arbitrary rules" do
      check all(
              id <- one_of([constant(nil), string(:alphanumeric, min_length: 1)]),
              description <- one_of([constant(nil), string(:printable)]),
              match <- member_of([:all, :any]),
              variant? <- boolean(),
              bucket_by <- member_of(["targeting_key", "tenant", "actor.id", "org.id"]),
              conditions <-
                list_of(
                  gen all(
                        attribute <- string(:alphanumeric, min_length: 1),
                        operator <- member_of(Condition.operators()),
                        values <-
                          list_of(one_of([integer(), string(:alphanumeric), boolean()]),
                            max_length: 3
                          ),
                        negate <- boolean()
                      ) do
                    %Condition{
                      attribute: attribute,
                      operator: operator,
                      values: values,
                      negate: negate
                    }
                  end,
                  max_length: 4
                )
            ) do
        rule = %Rule{
          id: id,
          description: description,
          match: match,
          conditions: conditions,
          variant: if(variant?, do: "on"),
          rollout: if(variant?, do: nil, else: %{"on" => 100}),
          bucket_by: bucket_by
        }

        assert rule |> Rule.to_map() |> Rule.new() == rule
        assert rule |> Rule.to_map() |> Jason.encode!() |> Jason.decode!() |> Rule.new() == rule
      end
    end

    test "validate/1" do
      assert {:error, "must serve a variant or a rollout"} = Rule.validate(Rule.new(%{}))

      assert {:error, "cannot serve both a variant and a rollout"} =
               Rule.validate(Rule.new(variant: "on", rollout: %{"on" => 100}))

      assert {:error, "condition on x needs at least one value"} =
               Rule.validate(
                 Rule.new(
                   variant: "on",
                   conditions: [%{attribute: "y", operator: :exists}, %{attribute: "x"}]
                 )
               )

      assert :ok = Rule.validate(Rule.new(variant: "on"))
      assert :ok = Rule.validate(Rule.new(rollout: %{"on" => 100}))
    end
  end

  describe "operators" do
    test "eq / neq / in / not_in with type coercion" do
      assert holds?(:eq, "pro", ["free", "pro"])
      refute holds?(:eq, "pro", ["free"])
      assert holds?(:eq, 3, ["3"])
      assert holds?(:eq, "3", [3])
      assert holds?(:eq, "3.0", [3])
      assert holds?(:eq, 3.0, [3])
      refute holds?(:eq, "three", [3])
      assert holds?(:eq, true, ["true"])
      assert holds?(:eq, "false", [false])
      assert holds?(:eq, :admin, ["admin"])
      assert holds?(:eq, "admin", [:admin])
      assert holds?(:eq, %{"a" => 1}, [%{"a" => 1}])
      refute holds?(:eq, true, [%{"a" => 1}])
      refute holds?(:eq, :admin, [[1]])
      assert holds?(:eq, "12345678901234567890", [12_345_678_901_234_567_890])
      refute holds?(:eq, "12345678901234567891", [12_345_678_901_234_567_890])

      assert holds?(:in, "b", ["a", "b"])
      refute holds?(:in, "c", ["a", "b"])
      assert holds?(:neq, "c", ["a", "b"])
      refute holds?(:neq, "a", ["a", "b"])
      assert holds?(:not_in, "c", ["a", "b"])
      refute holds?(:not_in, "b", ["a", "b"])
    end

    test "contains / not_contains on strings and lists" do
      assert holds?(:contains, "hello world", ["lo w"])
      refute holds?(:contains, "hello", ["xyz"])
      assert holds?(:contains, ["admin", "staff"], ["staff"])
      refute holds?(:contains, ["admin"], ["staff"])
      assert holds?(:contains, [1, 2], ["2"])
      assert holds?(:contains, 12_345, [234])
      refute holds?(:contains, %{"a" => 1}, ["a"])
      refute holds?(:contains, "abc", [%{"a" => 1}])
      assert holds?(:not_contains, "hello", ["xyz"])
      refute holds?(:not_contains, ["admin"], ["admin"])
    end

    test "starts_with / ends_with / matches" do
      assert holds?(:starts_with, "+31 6 1234", ["+31", "+32"])
      refute holds?(:starts_with, "+44", ["+31"])
      assert holds?(:ends_with, "jo@acme.com", ["@acme.com"])
      refute holds?(:ends_with, "jo@evil.com", ["@acme.com"])
      assert holds?(:ends_with, :user_admin, ["admin"])
      assert holds?(:matches, "user-42", ["^user-\\d+$"])
      refute holds?(:matches, "user-x", ["^user-\\d+$"])
      refute holds?(:matches, "anything", ["("])
      refute holds?(:starts_with, [1], ["1"])
      assert holds?(:starts_with, Decimal.new("1.50"), ["1.5"])
      refute holds?(:matches, {:tuple}, [".*"])
    end

    test "numeric comparisons" do
      assert holds?(:gt, 10, [5])
      refute holds?(:gt, 5, [5])
      assert holds?(:gte, 5, [5])
      assert holds?(:lt, "4.5", [5])
      assert holds?(:lte, 5, ["5"])
      refute holds?(:lte, 6, ["5"])
      assert holds?(:gt, Decimal.new("10.5"), [10])
      refute holds?(:gt, "ten", [5])
      refute holds?(:gt, 10, ["five"])
      assert holds?(:gt, 10, ["five", 9])
      refute holds?(:gt, [10], [5])
    end

    test "semver comparisons" do
      assert holds?(:semver_eq, "1.2.3", ["1.2.3"])
      assert holds?(:semver_eq, "v1.2", ["1.2.0"])
      assert holds?(:semver_eq, "2", ["2.0.0"])
      assert holds?(:semver_gt, "1.10.0", ["1.9.9"])
      refute holds?(:semver_gt, "1.2.3", ["1.2.3"])
      assert holds?(:semver_gte, "1.2.3", ["1.2.3"])
      assert holds?(:semver_lt, "1.2.3-beta.1", ["1.2.3"])
      assert holds?(:semver_lte, "1.2.3", ["1.2.3", "0.1.0"])
      refute holds?(:semver_lte, "2.0.0", ["1.9.9"])
      assert holds?(:semver_gte, Version.parse!("3.0.0"), ["2.9.0"])
      assert holds?(:semver_eq, 2, ["2.0.0"])
      assert holds?(:semver_gt, 1.5, ["1.4.9"])
      refute holds?(:semver_eq, "not.a.version", ["1.0.0"])
      refute holds?(:semver_eq, "1.0.0", ["nope"])
      refute holds?(:semver_eq, %{}, ["1.0.0"])
    end

    test "date comparisons with ISO strings, structs and unix milliseconds" do
      assert holds?(:before, "2026-01-01T00:00:00Z", ["2026-06-01T00:00:00Z"])
      refute holds?(:before, "2026-07-01T00:00:00Z", ["2026-06-01T00:00:00Z"])
      assert holds?(:after, "2026-07-01T00:00:00+02:00", ["2026-07-01T00:00:00Z"]) == false
      assert holds?(:after, "2026-07-01T03:00:00+02:00", ["2026-07-01T00:00:00Z"])
      assert holds?(:after, ~U[2026-07-01 00:00:00Z], ["2026-06-30"])
      assert holds?(:after, ~N[2026-07-01 00:00:00], ["2026-06-30T23:59:59"])
      assert holds?(:before, ~D[2026-01-01], [~D[2026-01-02]])
      assert holds?(:before, 1_000, ["1970-01-01T00:00:02Z"])
      assert holds?(:after, "2026-01-01", [0])
      refute holds?(:after, "garbage", ["2026-01-01"])
      refute holds?(:after, "2026-01-01", ["garbage"])
      # out-of-range unix times never match (and never raise)
      refute holds?(:after, 10 ** 30, ["2026-01-01"])
      refute holds?(:before, "2026-01-01", [10 ** 30])
      refute holds?(:before, %{}, ["2026-01-01"])
    end

    test "exists / not_exists" do
      ctx = Context.new(attributes: %{"present" => false})

      assert Evaluator.condition_matches?(
               Condition.new(attribute: "present", operator: :exists),
               ctx
             )

      refute Evaluator.condition_matches?(
               Condition.new(attribute: "absent", operator: :exists),
               ctx
             )

      assert Evaluator.condition_matches?(
               Condition.new(attribute: "absent", operator: :not_exists),
               ctx
             )

      refute Evaluator.condition_matches?(
               Condition.new(attribute: "present", operator: :not_exists),
               ctx
             )

      assert Evaluator.condition_matches?(
               Condition.new(attribute: "present", operator: :not_exists, negate: true),
               ctx
             )
    end

    test "negate inverts present attributes" do
      assert holds?(:eq, "a", ["b"], negate: true)
      refute holds?(:eq, "a", ["a"], negate: true)
      assert holds?(:in, "c", ["a"], negate: true)
    end

    test "a missing attribute never matches, negated or not" do
      ctx = Context.new(attributes: %{})

      for op <- Condition.operators() -- [:exists, :not_exists], negate <- [false, true] do
        condition =
          Condition.new(attribute: "missing", operator: op, values: ["x"], negate: negate)

        refute Evaluator.condition_matches?(condition, ctx),
               "#{op} negate=#{negate} matched a missing attribute"
      end
    end

    test "an invalid operator never matches" do
      refute holds?(:bogus, "a", ["a"])
      refute holds?("bogus", "a", ["a"])
    end

    property "condition evaluation never raises, whatever the attribute and values" do
      check all(
              op <- member_of([:invalid | Condition.operators()]),
              actual <- term(),
              values <- list_of(term(), max_length: 3),
              negate <- boolean()
            ) do
        condition = %Condition{attribute: "a", operator: op, values: values, negate: negate}

        assert is_boolean(
                 Evaluator.condition_matches?(
                   condition,
                   Context.new(attributes: %{"a" => actual})
                 )
               )
      end
    end
  end

  describe "rule_matches?/2" do
    setup do
      %{ctx: Context.new(targeting_key: "u1", attributes: %{"plan" => "pro", "country" => "NL"})}
    end

    test "no conditions always matches", %{ctx: ctx} do
      assert Evaluator.rule_matches?(Rule.new(variant: "on"), ctx)
      assert Evaluator.rule_matches?(Rule.new(variant: "on", match: :any), ctx)
    end

    test "match all and any", %{ctx: ctx} do
      conditions = [
        %{attribute: "plan", operator: :eq, values: ["pro"]},
        %{attribute: "country", operator: :eq, values: ["BE"]}
      ]

      refute Evaluator.rule_matches?(Rule.new(variant: "on", conditions: conditions), ctx)

      assert Evaluator.rule_matches?(
               Rule.new(variant: "on", match: :any, conditions: conditions),
               ctx
             )

      both = [
        %{attribute: "plan", operator: :eq, values: ["pro"]},
        %{attribute: "country", operator: :in, values: ["NL"]}
      ]

      assert Evaluator.rule_matches?(Rule.new(variant: "on", conditions: both), ctx)

      none = [
        %{attribute: "plan", operator: :eq, values: ["free"]},
        %{attribute: "country", operator: :eq, values: ["BE"]}
      ]

      refute Evaluator.rule_matches?(Rule.new(variant: "on", match: :any, conditions: none), ctx)
    end
  end
end
