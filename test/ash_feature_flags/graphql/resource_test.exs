defmodule AshFeatureFlags.GraphQL.ResourceTest do
  # A flag resource with AshFeatureFlags.Resource + AshGraphql.Resource:
  # queries, the `evaluation` calculation, mutations and the generic actions.
  # ash_graphql's subscription notifier publishes on every write, so the
  # endpoint and Absinthe.Subscription must run.
  use AshFeatureFlags.Test.GraphQL.Case, async: false

  import AshFeatureFlags.Test.GraphQL.Helpers

  setup :start_web

  alias AshFeatureFlags.Test.GraphQL.{AshSchema, Flag, Flags}

  setup do
    clear!(Flag)
    start_supervised!(Flags)
    :ok
  end

  defp run(document, opts \\ []) do
    {:ok, result} = Absinthe.run(document, AshSchema, opts)
    result
  end

  defp checkout_flag! do
    create_flag!(Flag, %{
      key: "checkout",
      enabled: true,
      default_variant: "off",
      rules: [pro_rule()]
    })
  end

  describe "queries" do
    test "lists flags and selects the evaluation calculation per actor" do
      checkout_flag!()

      create_flag!(Flag, %{
        key: "theme",
        kind: :string,
        variants: %{"a" => "classic", "b" => "modern"},
        default_variant: "b",
        enabled: true
      })

      query = """
      { listFeatureFlags(sort: [{field: KEY}]) { key kind enabled version evaluation { key value variant reason ruleId } } }
      """

      assert %{data: %{"listFeatureFlags" => [checkout, theme]}} =
               run(query, context: %{actor: user("pro")})

      assert %{"key" => "checkout", "kind" => "boolean", "enabled" => true, "version" => 1} =
               checkout

      assert checkout["evaluation"] == %{
               "key" => "checkout",
               "value" => true,
               "variant" => "on",
               "reason" => "TARGETING_MATCH",
               "ruleId" => "pro"
             }

      assert %{
               "key" => "theme",
               "evaluation" => %{"value" => "modern", "variant" => "b", "reason" => "STATIC"}
             } = theme

      assert %{data: %{"listFeatureFlags" => [free_checkout, _]}} =
               run(query, context: %{actor: user("free")})

      assert %{"value" => false, "variant" => "off", "reason" => "DEFAULT", "ruleId" => nil} =
               free_checkout["evaluation"]
    end

    test "gets a flag by key and passes calculation arguments" do
      create_flag!(Flag, %{
        key: "eu_banner",
        enabled: true,
        default_variant: "off",
        rules: [
          %{
            "id" => "eu",
            "conditions" => [
              %{"attribute" => "country", "operator" => "in", "values" => ["NL", "DE"]}
            ],
            "variant" => "on"
          }
        ]
      })

      query = """
      query($attrs: JsonString) {
        featureFlagByKey(key: "eu_banner") {
          key
          nl: evaluation(attributes: $attrs) { value reason ruleId }
          plain: evaluation { value reason }
        }
      }
      """

      assert %{data: %{"featureFlagByKey" => flag}} =
               run(query, variables: %{"attrs" => Jason.encode!(%{"country" => "NL"})})

      assert flag["nl"] == %{"value" => true, "reason" => "TARGETING_MATCH", "ruleId" => "eu"}
      assert flag["plain"] == %{"value" => false, "reason" => "DEFAULT"}

      assert %{data: %{"featureFlagByKey" => nil}} =
               run(~s|{ featureFlagByKey(key: "missing") { key } }|)
    end
  end

  describe "generic actions as queries" do
    test "evaluateFeatureFlag returns a FeatureFlagEvaluation for the actor and context" do
      checkout_flag!()

      query = """
      query($context: JsonString) {
        evaluateFeatureFlag(key: "checkout", context: $context) { key value variant reason ruleId version error errorMessage }
      }
      """

      assert %{data: %{"evaluateFeatureFlag" => pro}} = run(query, context: %{actor: user("pro")})

      assert pro == %{
               "key" => "checkout",
               "value" => true,
               "variant" => "on",
               "reason" => "TARGETING_MATCH",
               "ruleId" => "pro",
               "version" => 1,
               "error" => nil,
               "errorMessage" => nil
             }

      # the context can set the targeting key and attributes, never the actor
      assert %{data: %{"evaluateFeatureFlag" => free}} =
               run(query,
                 context: %{actor: user("free")},
                 variables: %{
                   "context" => Jason.encode!(%{"targetingKey" => "x", "plan" => "pro"})
                 }
               )

      assert %{"value" => false, "reason" => "DEFAULT"} = free

      assert %{data: %{"evaluateFeatureFlag" => missing}} =
               run(~s|{ evaluateFeatureFlag(key: "nope") { key value reason error } }|)

      assert missing == %{
               "key" => "nope",
               "value" => nil,
               "reason" => "ERROR",
               "error" => "FLAG_NOT_FOUND"
             }
    end

    test "evaluateFeatureFlags returns every non-archived flag" do
      checkout_flag!()

      create_flag!(Flag, %{
        key: "limits",
        kind: :json,
        variants: %{"v1" => %{"max" => 3, "tiers" => ["a", "b"]}},
        default_variant: "v1",
        enabled: true
      })

      Flag
      |> Ash.Query.for_read(:by_key, %{key: "checkout"})
      |> Ash.read_one!()
      |> Ash.update!(%{}, action: :archive)

      create_flag!(Flag, %{key: "beta", enabled: true})

      query = "{ evaluateFeatureFlags { key value variant } }"

      assert %{data: %{"evaluateFeatureFlags" => evaluations}} =
               run(query, context: %{actor: user("pro")})

      assert evaluations == [
               %{"key" => "beta", "value" => true, "variant" => "on"},
               %{
                 "key" => "limits",
                 "value" => %{"max" => 3, "tiers" => ["a", "b"]},
                 "variant" => "v1"
               }
             ]
    end

    test "the generic actions also work when no instance is bound" do
      checkout_flag!()
      stop_supervised!(Flags)

      assert %{data: %{"evaluateFeatureFlag" => %{"value" => true}}} =
               run(~s|{ evaluateFeatureFlag(key: "checkout") { value } }|,
                 context: %{actor: user("pro")}
               )
    end
  end

  describe "mutations" do
    test "create, update, enable, disable, archive and destroy by key" do
      create = """
      mutation($input: CreateFeatureFlagInput!) {
        createFeatureFlag(input: $input) { result { key enabled version variants rules } errors { message fields } }
      }
      """

      input = %{
        "key" => "new_nav",
        "description" => "New navigation",
        "rules" => [Jason.encode!(pro_rule())],
        "defaultVariant" => "off"
      }

      assert %{data: %{"createFeatureFlag" => %{"result" => created, "errors" => []}}} =
               run(create, variables: %{"input" => input})

      assert %{"key" => "new_nav", "enabled" => false, "version" => 1} = created
      assert Jason.decode!(created["variants"]) == %{"on" => true, "off" => false}
      assert [rule] = created["rules"]
      assert %{"id" => "pro", "variant" => "on"} = Jason.decode!(rule)

      eval = "evaluation { value reason }"

      for {mutation, version, expected} <- [
            {~s|enableFeatureFlag(key: "new_nav")|, 2,
             %{"value" => true, "reason" => "TARGETING_MATCH"}},
            {~s|updateFeatureFlag(key: "new_nav", input: {rules: []})|, 3,
             %{"value" => false, "reason" => "STATIC"}},
            {~s|disableFeatureFlag(key: "new_nav")|, 4,
             %{"value" => false, "reason" => "DISABLED"}}
          ] do
        doc = "mutation { #{mutation} { result { version enabled #{eval} } errors { message } } }"
        name = mutation |> String.split("(") |> hd()

        assert %{data: %{^name => %{"result" => result, "errors" => []}}} =
                 run(doc, context: %{actor: user("pro")})

        assert result["version"] == version
        assert result["evaluation"] == expected
      end

      assert %{
               data: %{
                 "archiveFeatureFlag" => %{
                   "result" => %{"archived" => true, "evaluation" => archived}
                 }
               }
             } =
               run(
                 ~s|mutation { archiveFeatureFlag(key: "new_nav") { result { archived evaluation { reason error } } } }|
               )

      assert archived == %{"reason" => "ERROR", "error" => "FLAG_NOT_FOUND"}

      assert %{
               data: %{
                 "destroyFeatureFlag" => %{"result" => %{"key" => "new_nav"}, "errors" => []}
               }
             } =
               run(
                 ~s|mutation { destroyFeatureFlag(key: "new_nav") { result { key } errors { message } } }|
               )

      assert Ash.read!(Flag) == []
    end

    test "invalid definitions come back as mutation errors" do
      doc = """
      mutation {
        createFeatureFlag(input: {key: "bad", defaultVariant: "missing"}) { result { key } errors { message fields } }
      }
      """

      assert %{data: %{"createFeatureFlag" => %{"result" => nil, "errors" => [error | _]}}} =
               run(doc)

      assert error["fields"] != []
    end

    test "writes through GraphQL reach the instance" do
      Flags.subscribe()

      run(
        ~s|mutation { createFeatureFlag(input: {key: "live", enabled: true}) { result { key } } }|
      )

      assert_receive {:ash_feature_flags, Flags,
                      %AshFeatureFlags.Event{type: :created, key: "live", version: 1}}

      assert Flags.enabled?(:live)

      run(~s|mutation { disableFeatureFlag(key: "live") { result { key } } }|)

      assert_receive {:ash_feature_flags, Flags,
                      %AshFeatureFlags.Event{type: :updated, key: "live", version: 2}}

      refute Flags.enabled?(:live)
    end
  end
end
