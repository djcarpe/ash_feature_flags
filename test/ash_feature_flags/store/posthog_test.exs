defmodule AshFeatureFlags.Store.PostHogTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Context, Evaluation}
  alias AshFeatureFlags.Store.{HTTP, PostHog}
  alias AshFeatureFlags.Test.Providers

  doctest PostHog

  @stub __MODULE__.Stub

  # Documented /flags?v=2 response shape.
  @response %{
    "flags" => %{
      "my-awesome-flag" => %{
        "key" => "my-awesome-flag",
        "enabled" => true,
        "reason" => %{
          "code" => "condition_match",
          "condition_index" => 0,
          "description" => "Condition set 1 matched"
        },
        "metadata" => %{"id" => 1, "version" => 4, "payload" => ~s({"limit": 10})}
      },
      "checkout-test" => %{
        "key" => "checkout-test",
        "enabled" => true,
        "variant" => "control",
        "reason" => %{
          "code" => "condition_match",
          "condition_index" => 1,
          "description" => "Condition set 2 matched"
        },
        "metadata" => %{"id" => 2, "version" => 9, "payload" => nil}
      },
      "rollout" => %{
        "key" => "rollout",
        "enabled" => false,
        "reason" => %{
          "code" => "out_of_rollout_bound",
          "condition_index" => 0,
          "description" => "Out of rollout bound"
        },
        "metadata" => %{"id" => 3, "version" => 1}
      },
      "nobody" => %{
        "key" => "nobody",
        "enabled" => false,
        "reason" => %{
          "code" => "no_condition_match",
          "description" => "No matching condition set"
        },
        "metadata" => %{"id" => 4, "version" => 1}
      }
    },
    "errorsWhileComputingFlags" => false,
    "requestId" => "0d23f243-399a-4904-b1a8-ec2037834b72"
  }

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  defp store(opts \\ []) do
    {:ok, state} =
      PostHog.init(
        Keyword.merge([api_key: "phc_test", req_options: [plug: {Req.Test, @stub}]], opts)
      )

    state
  end

  test "posts distinct_id, groups and person properties to /flags?v=2" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)

    ctx =
      Context.new(
        targeting_key: "distinct-1",
        tenant: "acme",
        attributes: %{"email" => "ada@example.com"}
      )

    assert {:ok, evals} =
             PostHog.evaluate_all(
               store(tenant_group: "company", evaluation_contexts: ["web"]),
               ctx
             )

    assert %Evaluation{
             value: true,
             variant: "true",
             reason: :targeting_match,
             rule_id: "0",
             version: 4,
             metadata: %{"payload" => %{"limit" => 10}}
           } =
             evals["my-awesome-flag"]

    assert %Evaluation{value: "control", variant: "control", rule_id: "1"} =
             evals["checkout-test"]

    assert %Evaluation{value: false, reason: :split} = evals["rollout"]
    assert %Evaluation{value: false, reason: :default} = evals["nobody"]

    assert_received {:provider_request, @stub, info}
    assert info.method == "POST"
    assert info.path == "/flags"
    assert info.query == %{"v" => "2"}

    assert info.body == %{
             "api_key" => "phc_test",
             "distinct_id" => "distinct-1",
             "groups" => %{"company" => "acme"},
             "person_properties" => %{"email" => "ada@example.com"},
             "evaluation_contexts" => ["web"]
           }
  end

  test "anonymous contexts use the anonymous distinct id and no groups" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, %{"flags" => %{}}) end)
    assert {:ok, %{}} = PostHog.evaluate_all(store(), Context.new(tenant: "acme"))

    assert_received {:provider_request, @stub,
                     %{body: %{"distinct_id" => "ash-feature-flags-anonymous"} = body}}

    refute Map.has_key?(body, "groups")
  end

  test "quota limited responses fail the request" do
    Providers.stub(@stub, fn conn, _ ->
      Providers.json(conn, 200, %{"flags" => %{}, "quotaLimited" => ["feature_flags"]})
    end)

    assert {:error, %HTTP.Error{reason: :quota_limited}} =
             PostHog.evaluate_all(store(), Context.new([]))
  end

  test "errorsWhileComputingFlags is kept on each evaluation" do
    Providers.stub(@stub, fn conn, _ ->
      Providers.json(conn, 200, Map.put(@response, "errorsWhileComputingFlags", true))
    end)

    assert {:ok, evals} = PostHog.evaluate_all(store(), Context.new([]))
    assert evals["nobody"].metadata["errors_while_computing_flags"]
  end

  test "a 400 validation error is an error" do
    Providers.stub(@stub, fn conn, _ ->
      Providers.json(conn, 400, %{"type" => "validation_error", "attr" => "groups"})
    end)

    assert {:error, %HTTP.Error{reason: :http_error, status: 400, body: %{"attr" => "groups"}}} =
             PostHog.evaluate_all(store(), Context.new([]))
  end
end
