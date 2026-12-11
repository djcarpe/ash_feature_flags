defmodule AshFeatureFlags.Core.EvaluatorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshFeatureFlags.{Bucketing, Context, Evaluation, Evaluator, Flag, Rule}

  defp ctx(opts \\ []), do: Context.new(opts)

  defp theme(attrs \\ []) do
    Flag.new(
      Keyword.merge(
        [
          key: "theme",
          enabled: true,
          kind: :string,
          variants: %{"classic" => "classic", "neo" => "neo", "dark" => "dark"},
          default_variant: "classic",
          off_variant: "classic",
          version: 3
        ],
        attrs
      )
    )
  end

  test "archived flags are not found, even when enabled" do
    flag = theme(archived: true)

    assert %Evaluation{
             key: "theme",
             reason: :error,
             error: :flag_not_found,
             value: nil,
             error_message: msg
           } =
             Evaluator.evaluate(flag, ctx())

    assert msg =~ "archived"
    assert Evaluation.error?(Evaluator.evaluate(flag, ctx()))
  end

  test "disabled flags serve the off variant and ignore rules and rollouts" do
    flag =
      theme(
        enabled: false,
        off_variant: "dark",
        rules: [%{variant: "neo"}],
        rollout: %{"neo" => 100}
      )

    assert %Evaluation{
             value: "dark",
             variant: "dark",
             reason: :disabled,
             rule_id: nil,
             version: 3,
             error: nil
           } =
             Evaluator.evaluate(flag, ctx(targeting_key: "u"))
  end

  test "boolean flag: static when no rules, off when disabled" do
    assert %Evaluation{value: true, variant: "on", reason: :static} =
             Evaluator.evaluate(Flag.new(key: "b", enabled: true), ctx())

    assert %Evaluation{value: false, variant: "off", reason: :disabled} =
             Evaluator.evaluate(Flag.new(key: "b"), ctx())
  end

  test "the first matching rule wins" do
    flag =
      theme(
        rules: [
          %{
            id: "staff",
            conditions: [%{attribute: "email", operator: :ends_with, values: ["@acme.com"]}],
            variant: "neo"
          },
          %{
            id: "nl",
            conditions: [%{attribute: "country", operator: :eq, values: ["NL"]}],
            variant: "dark"
          },
          %{id: "all", variant: "classic"}
        ]
      )

    assert %Evaluation{variant: "neo", reason: :targeting_match, rule_id: "staff", version: 3} =
             Evaluator.evaluate(flag, ctx(attributes: %{email: "a@acme.com", country: "NL"}))

    assert %Evaluation{variant: "dark", rule_id: "nl"} =
             Evaluator.evaluate(flag, ctx(attributes: %{country: "NL"}))

    assert %Evaluation{variant: "classic", rule_id: "all", reason: :targeting_match} =
             Evaluator.evaluate(flag, ctx())
  end

  test "rules on actor fields and tenant" do
    flag =
      theme(
        rules: [
          %{
            id: "admins",
            conditions: [%{attribute: "actor.admin", operator: :eq, values: [true]}],
            variant: "dark"
          },
          %{
            id: "acme",
            conditions: [%{attribute: "tenant", operator: :eq, values: ["acme"]}],
            variant: "neo"
          }
        ]
      )

    assert %Evaluation{rule_id: "admins"} =
             Evaluator.evaluate(flag, ctx(actor: %{id: 1, admin: true}))

    assert %Evaluation{rule_id: "acme"} =
             Evaluator.evaluate(flag, ctx(actor: %{id: 1, admin: false}, tenant: :acme))

    assert %Evaluation{reason: :default, rule_id: nil, variant: "classic"} =
             Evaluator.evaluate(flag, ctx())
  end

  test "rule rollouts split by the rule's bucket_by attribute" do
    rule = %{id: "half", rollout: %{"neo" => 50, "dark" => 50}, bucket_by: "org"}
    flag = theme(rules: [rule])

    results =
      for org <- 1..200 do
        evaluation =
          Evaluator.evaluate(
            flag,
            ctx(targeting_key: "same-user", attributes: %{"org" => "org-#{org}"})
          )

        assert %Evaluation{reason: :split, rule_id: "half"} = evaluation
        # buckets on the org, not on the targeting key
        expected =
          Bucketing.pick(%{"neo" => 50, "dark" => 50}, Bucketing.bucket("theme", "org-#{org}"))

        assert evaluation.variant == expected
        evaluation.variant
      end

    assert Enum.uniq(results) |> Enum.sort() == ["dark", "neo"]
  end

  test "rule rollouts bucket on the targeting key by default, with the flag salt" do
    flag = theme(salt: "pepper", rules: [%{id: "r", rollout: %{"neo" => 50, "dark" => 50}}])
    expected = Bucketing.pick(%{"neo" => 50, "dark" => 50}, Bucketing.bucket("pepper", "u-7"))

    assert %Evaluation{variant: ^expected, reason: :split} =
             Evaluator.evaluate(flag, ctx(targeting_key: "u-7"))
  end

  test "fallthrough rollout when no rule matches" do
    flag =
      theme(
        rules: [
          %{id: "never", conditions: [%{attribute: "x", operator: :exists}], variant: "dark"}
        ],
        rollout: %{"neo" => 100}
      )

    assert %Evaluation{variant: "neo", reason: :split, rule_id: nil} =
             Evaluator.evaluate(flag, ctx(targeting_key: "a"))

    split = theme(rollout: %{"neo" => 30, "classic" => 70})

    for key <- ["a", "b", "c", "d"] do
      expected = Bucketing.pick(split.rollout, Bucketing.bucket("theme", key))

      assert %Evaluation{variant: ^expected, value: ^expected, reason: :split} =
               Evaluator.evaluate(split, ctx(targeting_key: key))
    end
  end

  test "static vs default reasons" do
    assert %Evaluation{reason: :static} = Evaluator.evaluate(theme(), ctx())

    with_rules =
      theme(rules: [%{conditions: [%{attribute: "a", operator: :exists}], variant: "neo"}])

    assert %Evaluation{reason: :default, variant: "classic"} =
             Evaluator.evaluate(with_rules, ctx())
  end

  test "a variant whose value does not match the kind is a type mismatch" do
    flag = %{theme() | variants: %{"classic" => 1, "neo" => "neo", "dark" => "dark"}}

    assert %Evaluation{
             reason: :error,
             error: :type_mismatch,
             version: 3,
             value: nil,
             error_message: message
           } =
             Evaluator.evaluate(flag, ctx())

    assert message =~ "classic"

    number =
      Flag.new(
        key: "n",
        kind: :number,
        enabled: true,
        variants: %{"a" => "1"},
        default_variant: "a"
      )

    assert %Evaluation{error: :type_mismatch} = Evaluator.evaluate(number, ctx())
  end

  test "an undefined variant is a general error" do
    flag = theme(default_variant: "ghost")

    assert %Evaluation{reason: :error, error: :general, version: 3} =
             Evaluator.evaluate(flag, ctx())

    rule_flag = theme(rules: [%{variant: "ghost"}])
    assert %Evaluation{error: :general} = Evaluator.evaluate(rule_flag, ctx())

    no_default = %{theme() | default_variant: nil}
    assert %Evaluation{error: :general} = Evaluator.evaluate(no_default, ctx())

    empty_split = theme(rules: [%Rule{rollout: %{}}])
    assert %Evaluation{error: :general} = Evaluator.evaluate(empty_split, ctx())
  end

  test "rules that serve nothing (unvalidated definitions) are skipped, not crashed on" do
    flag = %{theme() | rules: [%Rule{id: "empty"}, Rule.new(id: "next", variant: "neo")]}
    assert %Evaluation{variant: "neo", rule_id: "next"} = Evaluator.evaluate(flag, ctx())

    only_empty = %{theme() | rules: [%Rule{id: "empty"}]}

    assert %Evaluation{variant: "classic", reason: :default} =
             Evaluator.evaluate(only_empty, ctx())
  end

  test "json and number kinds" do
    json = Flag.new(key: "j", kind: :json, enabled: true, variants: %{"cfg" => %{"limit" => 5}})
    assert %Evaluation{value: %{"limit" => 5}, variant: "cfg"} = Evaluator.evaluate(json, ctx())

    number =
      Flag.new(
        key: "n",
        kind: :number,
        enabled: true,
        variants: %{"low" => 1, "high" => 9.5},
        default_variant: "high"
      )

    assert %Evaluation{value: 9.5} = Evaluator.evaluate(number, ctx())
  end

  test "Evaluation.to_map/1" do
    evaluation = Evaluator.evaluate(theme(rules: [%{id: "r", variant: "neo"}]), ctx())

    assert Evaluation.to_map(evaluation) == %{
             "key" => "theme",
             "value" => "neo",
             "variant" => "neo",
             "reason" => "TARGETING_MATCH",
             "rule_id" => "r",
             "version" => 3,
             "error" => nil,
             "error_message" => nil
           }

    assert %{"reason" => "ERROR", "error" => "FLAG_NOT_FOUND"} =
             Evaluation.to_map(Evaluation.error("x", :flag_not_found))

    refute Evaluation.error?(evaluation)
  end

  property "evaluation is deterministic and always serves a defined variant of a valid flag" do
    check all(
            split <- integer(0..100),
            key <- string(:printable),
            enabled <- boolean()
          ) do
      flag = theme(enabled: enabled, rollout: %{"neo" => split, "dark" => 100 - split})
      assert :ok = Flag.validate(flag)
      a = Evaluator.evaluate(flag, ctx(targeting_key: key))
      assert a == Evaluator.evaluate(flag, ctx(targeting_key: key))
      assert a.error == nil
      assert Map.fetch!(flag.variants, a.variant) == a.value
    end
  end
end
