defmodule AshFeatureFlags.Store.FlagsmithTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Context, Evaluation}
  alias AshFeatureFlags.Store.{Flagsmith, HTTP}
  alias AshFeatureFlags.Test.Providers

  doctest Flagsmith

  @stub __MODULE__.Stub

  @flags [
    %{
      "id" => 1,
      "feature" => %{"id" => 10, "name" => "new_checkout", "type" => "STANDARD"},
      "feature_state_value" => nil,
      "enabled" => true
    },
    %{
      "id" => 2,
      "feature" => %{"id" => 11, "name" => "banner_text", "type" => "STANDARD"},
      "feature_state_value" => "Hello",
      "enabled" => true
    },
    %{
      "id" => 3,
      "feature" => %{"id" => 12, "name" => "checkout_variant", "type" => "MULTIVARIATE"},
      "feature_state_value" => "b",
      "enabled" => false
    }
  ]

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  defp store(opts \\ []) do
    {:ok, state} =
      Flagsmith.init(
        Keyword.merge([environment_key: "env-key", req_options: [plug: {Req.Test, @stub}]], opts)
      )

    state
  end

  test "environment_key is required" do
    assert {:error, _} = Flagsmith.init([])
  end

  test "without a targeting key, reads environment flags" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @flags) end)
    assert {:ok, evals} = Flagsmith.evaluate_all(store(), Context.new([]))

    assert %Evaluation{
             value: true,
             variant: "on",
             reason: :static,
             metadata: %{"feature_type" => "STANDARD"}
           } = evals["new_checkout"]

    assert %Evaluation{value: false, reason: :disabled, metadata: %{"feature_state_value" => "b"}} =
             evals["checkout_variant"]

    assert_received {:provider_request, @stub, info}
    assert info.method == "GET"
    assert info.path == "/api/v1/flags/"
    assert info.headers["x-environment-key"] == "env-key"
  end

  test "with a targeting key, posts the identity with traits" do
    Providers.stub(@stub, fn conn, _ ->
      Providers.json(conn, 200, %{
        "identifier" => "user-1",
        "flags" => @flags,
        "traits" => [%{"trait_key" => "plan", "trait_value" => "pro"}]
      })
    end)

    ctx =
      Context.new(
        targeting_key: "user-1",
        tenant: "acme",
        attributes: %{"plan" => "pro", "age" => 31, "meta" => %{"a" => 1}}
      )

    state = store(values: %{"banner_text" => :value}, transient: true)
    assert {:ok, evals} = Flagsmith.evaluate_all(state, ctx)

    assert %Evaluation{value: "Hello", reason: :targeting_match} = evals["banner_text"]
    assert %Evaluation{value: true, reason: :targeting_match} = evals["new_checkout"]

    assert_received {:provider_request, @stub, info}
    assert info.method == "POST"
    assert info.path == "/api/v1/identities/"

    assert info.body == %{
             "identifier" => "user-1",
             "transient" => true,
             "traits" => [
               %{"trait_key" => "age", "trait_value" => 31},
               %{"trait_key" => "meta", "trait_value" => ~s({"a":1})},
               %{"trait_key" => "plan", "trait_value" => "pro"},
               %{"trait_key" => "tenant", "trait_value" => "acme"}
             ]
           }
  end

  test "value: :value serves remote config values for every flag" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @flags) end)
    assert {:ok, evals} = Flagsmith.evaluate_all(store(value: :value), Context.new([]))
    assert evals["banner_text"].value == "Hello"
    assert evals["new_checkout"].value == nil
  end

  test "malformed identity responses are errors" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, %{"identifier" => "x"}) end)

    assert {:error, %HTTP.Error{reason: :invalid_response}} =
             Flagsmith.evaluate_all(store(), Context.new(targeting_key: "x"))

    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, [%{"no_feature" => true}]) end)

    assert {:error, %HTTP.Error{reason: :invalid_response}} =
             Flagsmith.evaluate_all(store(), Context.new([]))
  end
end
