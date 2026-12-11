defmodule AshFeatureFlags.Core.TypesTest do
  use ExUnit.Case, async: true

  alias AshFeatureFlags.Types.{ChangePayload, EvaluationResult, JSONValue}

  test "JSONValue accepts JSON values only" do
    for value <- [nil, true, 1, 1.5, "s", [1, "a", nil], %{"a" => [1, %{"b" => false}]}, %{a: 1}] do
      assert {:ok, ^value} = Ash.Type.cast_input(JSONValue, value, [])
    end

    for value <- [
          {:tuple},
          self(),
          %{"a" => {:t}},
          [:atom_in_list],
          ~D[2026-01-01],
          %{1 => "int key"}
        ] do
      assert {:error, _} = Ash.Type.cast_input(JSONValue, value, []),
             "#{inspect(value)} should not cast"
    end
  end

  test "JSONValue storage wraps the value so scalars survive map columns" do
    assert Ash.Type.storage_type(JSONValue, []) == :map
    assert {:ok, %{"v" => 5}} = Ash.Type.dump_to_native(JSONValue, 5, [])
    assert {:ok, nil} = Ash.Type.dump_to_native(JSONValue, nil, [])
    assert {:ok, 5} = Ash.Type.cast_stored(JSONValue, %{"v" => 5}, [])
    assert {:ok, nil} = Ash.Type.cast_stored(JSONValue, nil, [])
    assert {:ok, "raw"} = Ash.Type.cast_stored(JSONValue, "raw", [])
    assert {:ok, [1]} = Ash.Type.dump_to_embedded(JSONValue, [1], [])
    assert Ash.Type.equal?(JSONValue, %{"a" => 1}, %{"a" => 1})
    assert JSONValue.graphql_type([]) == :json
    assert JSONValue.graphql_input_type([]) == :json
    assert JSONValue.typescript_type() =~ "boolean | number | string | null"
  end

  test "EvaluationResult.from_evaluation and casting" do
    evaluation = %AshFeatureFlags.Evaluation{
      key: "k",
      value: "v",
      variant: "a",
      reason: :split,
      version: 2
    }

    assert %{
             key: "k",
             value: "v",
             variant: "a",
             reason: "SPLIT",
             rule_id: nil,
             version: 2,
             error: nil,
             error_message: nil
           } =
             result = EvaluationResult.from_evaluation(evaluation)

    assert {:ok, _} = Ash.Type.cast_input(EvaluationResult, result, [])

    error = AshFeatureFlags.Evaluation.error("k", :provider_error, "down")

    assert %{reason: "ERROR", error: "PROVIDER_ERROR", error_message: "down"} =
             EvaluationResult.from_evaluation(error)

    assert EvaluationResult.graphql_type([]) == :feature_flag_evaluation
  end

  test "ChangePayload" do
    payload = %{key: "k", version: 1, enabled: true, archived: false}
    assert {:ok, _} = Ash.Type.cast_input(ChangePayload, payload, [])
    assert ChangePayload.graphql_type([]) == :feature_flag_change
  end
end
