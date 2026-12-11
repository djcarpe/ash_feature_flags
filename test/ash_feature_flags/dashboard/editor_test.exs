defmodule AshFeatureFlags.Dashboard.EditorTest do
  use ExUnit.Case, async: true

  alias AshFeatureFlags.Dashboard.Editor
  alias AshFeatureFlags.Flag

  test "a new draft is a valid boolean flag once it has a key" do
    {params, []} =
      Editor.new() |> Editor.apply_params(%{"key" => " beta "}) |> Editor.to_params(:create)

    assert params["key"] == "beta"
    assert params["variants"] == %{"on" => true, "off" => false}
    assert params["rollout"] == nil
    assert :ok = params |> Flag.new() |> Flag.validate()
  end

  test "round-trips a flag through the draft" do
    flag =
      Flag.new(%{
        key: "theme",
        description: "Theme",
        kind: :json,
        enabled: true,
        tags: ["ui", "web"],
        variants: %{"a" => %{"color" => "blue"}, "b" => [1, 2], "c" => "plain"},
        default_variant: "a",
        off_variant: "c",
        rollout: %{"a" => 33.5, "b" => 33.5, "c" => 33},
        rules: [
          %{
            id: "pro",
            match: "any",
            conditions: [
              %{attribute: "plan", operator: "in", values: ["pro", "team"]},
              %{attribute: "age", operator: "gte", values: [18], negate: true}
            ],
            variant: "b"
          },
          %{conditions: [], rollout: %{"a" => 50, "b" => 50, "c" => 0}, bucket_by: "actor.org_id"}
        ]
      })

    draft = Editor.from_flag(flag)
    assert Enum.map(draft.variants, & &1.name) == ["a", "b", "c"]
    assert Enum.find(draft.variants, &(&1.name == "c")).text == ~s("plain")
    assert draft.rollout == ["33.5", "33.5", "33"]
    assert draft.tags == "ui, web"

    {params, []} = Editor.to_params(draft, :update)
    refute Map.has_key?(params, "key")

    rebuilt = params |> Map.put("key", "theme") |> Flag.new()
    assert rebuilt.variants == flag.variants
    assert rebuilt.rollout == flag.rollout
    assert rebuilt.rules == flag.rules
    assert rebuilt.tags == flag.tags
    assert rebuilt.default_variant == "a"
  end

  test "condition values keep their type until their text changes" do
    flag =
      Flag.new(%{
        key: "f",
        rules: [
          %{conditions: [%{attribute: "age", operator: "gte", values: [18]}], variant: "on"}
        ]
      })

    draft = Editor.from_flag(flag)
    unchanged = %{"rules" => %{"0" => %{"conditions" => %{"0" => %{"values" => "18"}}}}}
    {params, []} = draft |> Editor.apply_params(unchanged) |> Editor.to_params(:update)
    assert [%{"conditions" => [%{"values" => [18]}]}] = params["rules"]

    changed = %{"rules" => %{"0" => %{"conditions" => %{"0" => %{"values" => "21, 30"}}}}}
    {params, []} = draft |> Editor.apply_params(changed) |> Editor.to_params(:update)
    assert [%{"conditions" => [%{"values" => ["21", "30"]}]}] = params["rules"]
  end

  test "renaming a variant renames its references" do
    draft =
      Flag.new(%{key: "f", rules: [%{conditions: [], variant: "on"}]})
      |> Editor.from_flag()
      |> Editor.apply_params(%{
        "variants" => %{
          "0" => %{"name" => "yes", "value" => "true"},
          "1" => %{"name" => "off", "value" => "false"}
        },
        "default_variant" => "on",
        "off_variant" => "off"
      })

    assert draft.default_variant == "yes"
    assert [%{variant: "yes"}] = draft.rules
  end

  test "structural edits keep weights aligned with variants" do
    draft = Editor.new() |> Editor.add_rule() |> Editor.add_variant()
    assert draft.rollout == ["50", "50", "0"]
    assert [%{rollout: ["50", "50", "0"], variant: "on"}] = draft.rules

    draft = Editor.remove_variant(draft, 0)
    assert draft.rollout == ["50", "0"]
    assert [%{rollout: ["50", "0"]}] = draft.rules

    draft = draft |> Editor.add_rule() |> Editor.add_condition(1) |> Editor.remove_condition(1, 0)
    assert [%{conditions: [_]}, %{conditions: [_]}] = draft.rules

    draft = %{
      draft
      | rules: Enum.with_index(draft.rules, fn rule, i -> %{rule | id: "r#{i}"} end)
    }

    assert Editor.move_rule(draft, 1, :up).rules |> Enum.map(& &1.id) == ["r1", "r0"]
    assert Editor.move_rule(draft, 0, :up) == draft
    assert Editor.move_rule(draft, 1, :down) == draft
    assert Editor.remove_rule(draft, 0).rules |> Enum.map(& &1.id) == ["r1"]
  end

  test "reports what the form must fix before saving" do
    draft =
      Editor.new()
      |> Editor.apply_params(%{
        "kind" => "json",
        "variants" => %{
          "0" => %{"name" => "a", "value" => "{oops"},
          "1" => %{"name" => "", "value" => "1"},
          "2" => %{"name" => "c", "value" => "1"},
          "3" => %{"name" => "c", "value" => "2"}
        },
        "rollout_enabled" => "true",
        "rollout" => %{"0" => "x"}
      })

    {_params, errors} = Editor.to_params(draft, :create)

    assert {:variants, "a: is not valid JSON"} in errors
    assert {:variants, "variant 2 needs a name"} in errors
    assert {:variants, "duplicate variant names: c"} in errors
    assert {:rollout, "weight of a is not a number"} in errors
  end

  test "types values by kind and sums weights" do
    assert Editor.parse_value("boolean", "true") == {:ok, true}
    assert Editor.parse_value("boolean", "maybe") == {:ok, "maybe"}
    assert Editor.parse_value("number", " 12 ") == {:ok, 12}
    assert Editor.parse_value("number", "1.5") == {:ok, 1.5}
    assert Editor.parse_value("number", "ten") == {:ok, "ten"}
    assert Editor.parse_value("string", " x ") == {:ok, " x "}
    assert Editor.parse_value("json", ~s({"a": 1})) == {:ok, %{"a" => 1}}
    assert Editor.parse_value("json", "") == {:ok, nil}

    assert Editor.weights_sum(["33.3", "33.3", "33.4"]) == {:ok, 100.0}
    assert Editor.weights_sum(["50", "x"]) == :error
  end
end
