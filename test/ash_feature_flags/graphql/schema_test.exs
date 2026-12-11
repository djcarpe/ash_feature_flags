defmodule AshFeatureFlags.GraphQL.SchemaTest do
  # The `featureFlags`/`featureFlag` queries of AshFeatureFlags.GraphQL, in a
  # plain Absinthe schema, an ash_graphql schema and a schema that looks the
  # instance up at runtime; plus topics and the propagation adapter's edges.
  use ExUnit.Case, async: false

  import AshFeatureFlags.Test.GraphQL.Helpers

  alias AshFeatureFlags.{Event, GraphQL.Resolvers}

  alias AshFeatureFlags.Test.GraphQL.{
    AshSchema,
    ConfiguredSchema,
    Flag,
    Flags,
    MemoryFlags,
    PlainSchema
  }

  defp run(document, schema, opts) do
    {:ok, result} = Absinthe.run(document, schema, opts)
    result
  end

  describe "plain Absinthe schema (memory store)" do
    setup do
      start_supervised!(MemoryFlags)

      {:ok, _} =
        MemoryFlags.put_flag(%{
          key: "checkout",
          enabled: true,
          default_variant: "off",
          rules: [pro_rule()]
        })

      {:ok, _} =
        MemoryFlags.put_flag(%{
          key: "theme",
          kind: :string,
          variants: %{"a" => "classic"},
          default_variant: "a",
          enabled: true
        })

      :ok
    end

    test "featureFlags evaluates every flag for the actor" do
      query = "{ featureFlags { key value variant reason ruleId version error errorMessage } }"

      assert %{data: %{"featureFlags" => [checkout, theme]}} =
               run(query, PlainSchema, context: %{actor: user("pro")})

      assert checkout == %{
               "key" => "checkout",
               "value" => true,
               "variant" => "on",
               "reason" => "TARGETING_MATCH",
               "ruleId" => "pro",
               "version" => 1,
               "error" => nil,
               "errorMessage" => nil
             }

      assert %{"key" => "theme", "value" => "classic"} = theme

      # `current_user` works as the actor too
      assert %{data: %{"featureFlags" => [%{"value" => true} | _]}} =
               run(query, PlainSchema, context: %{current_user: user("pro")})

      assert %{data: %{"featureFlags" => [%{"value" => false} | _]}} =
               run(query, PlainSchema, context: %{})
    end

    test "featureFlags takes keys and a JSON context" do
      query = """
      query($context: Json, $keys: [String!]) { featureFlags(context: $context, keys: $keys) { key value error } }
      """

      variables = %{
        "keys" => ["theme", "nope", "theme"],
        "context" => ~s({"targetingKey": "abc", "plan": "x"})
      }

      assert %{data: %{"featureFlags" => evaluations}} =
               run(query, PlainSchema, variables: variables)

      assert evaluations == [
               %{"key" => "theme", "value" => "classic", "error" => nil},
               %{"key" => "nope", "value" => nil, "error" => "FLAG_NOT_FOUND"}
             ]

      assert %{errors: [%{message: message}]} =
               run(query, PlainSchema, variables: %{"context" => "[1, 2]"})

      assert message =~ "JSON object"

      assert %{errors: [%{message: message}]} =
               run(query, PlainSchema, variables: %{"context" => "not json"})

      assert message =~ "context"
    end

    test "featureFlag evaluates one flag" do
      query = ~s|{ featureFlag(key: "checkout") { key value reason } }|

      assert %{
               data: %{
                 "featureFlag" => %{
                   "key" => "checkout",
                   "value" => true,
                   "reason" => "TARGETING_MATCH"
                 }
               }
             } =
               run(query, PlainSchema, context: %{actor: user("pro")})

      assert %{data: %{"featureFlag" => %{"value" => nil, "reason" => "ERROR"}}} =
               run(~s|{ featureFlag(key: "gone") { value reason } }|, PlainSchema, [])
    end

    test "test overrides of the calling process apply" do
      AshFeatureFlags.Testing.override(MemoryFlags, :checkout, true)

      assert %{data: %{"featureFlag" => %{"value" => true, "variant" => "override"}}} =
               run(~s|{ featureFlag(key: "checkout") { value variant } }|, PlainSchema, [])
    after
      AshFeatureFlags.Testing.clear(MemoryFlags)
    end
  end

  describe "ash_graphql schema (Ash store)" do
    setup do
      clear!(Flag)
      start_supervised!(Flags)

      # ash_graphql's subscription notifier needs a running Absinthe.Subscription
      AshFeatureFlags.Test.GraphQL.Case.start_web()

      create_flag!(Flag, %{
        key: "checkout",
        enabled: true,
        default_variant: "off",
        rules: [pro_rule()]
      })

      :ok
    end

    test "featureFlags resolves into ash_graphql's FeatureFlagEvaluation type" do
      query = ~s|{ featureFlags { key value reason } featureFlag(key: "checkout") { value } }|

      assert %{data: data} = run(query, AshSchema, context: %{actor: user("pro")})

      assert data["featureFlags"] == [
               %{"key" => "checkout", "value" => true, "reason" => "TARGETING_MATCH"}
             ]

      assert data["featureFlag"] == %{"value" => true}

      assert %{data: %{"featureFlag" => %{"value" => false}}} =
               run(~s|{ featureFlag(key: "checkout") { value } }|, AshSchema,
                 context: %{actor: user("free")}
               )
    end
  end

  describe "AshFeatureFlags.GraphQL imported directly" do
    setup do
      start_supervised!(MemoryFlags)
      {:ok, _} = MemoryFlags.put_flag(%{key: "f", enabled: true})
      :ok
    end

    test "takes the instance from the Absinthe context" do
      assert %{data: %{"featureFlag" => %{"value" => true}}} =
               run(~s|{ featureFlag(key: "f") { value } }|, ConfiguredSchema,
                 context: %{ash_feature_flags_instance: MemoryFlags}
               )
    end

    test "takes the instance from the application config" do
      Application.put_env(:ash_feature_flags, AshFeatureFlags.GraphQL, instance: MemoryFlags)
      on_exit(fn -> Application.delete_env(:ash_feature_flags, AshFeatureFlags.GraphQL) end)

      assert %{data: %{"featureFlags" => [%{"key" => "f", "value" => true}]}} =
               run("{ featureFlags { key value } }", ConfiguredSchema, [])
    end

    test "reports a missing instance" do
      assert %{errors: [%{message: message}]} =
               run("{ featureFlags { key } }", ConfiguredSchema, [])

      assert message =~ "no feature flag instance configured"

      assert %{errors: [%{message: message}]} =
               run("{ featureFlags { key } }", ConfiguredSchema,
                 context: %{ash_feature_flags_instance: Flags}
               )

      assert message =~ "is not started"
    end
  end

  describe "topics" do
    test "every matching subscriber listens on exactly one topic of an event" do
      cases = [
        {Event.new(Flags, :updated, key: "a"), nil, nil, true},
        {Event.new(Flags, :updated, key: "a"), nil, ["a", "b"], true},
        {Event.new(Flags, :updated, key: "a"), nil, ["b"], false},
        {Event.new(Flags, :updated, key: "a", tenant: "t1"), "t1", nil, true},
        {Event.new(Flags, :updated, key: "a", tenant: "t1"), "t2", nil, false},
        {Event.new(Flags, :updated, key: "a", tenant: "t1"), nil, ["a"], false},
        {Event.new(Flags, :refreshed), nil, nil, true},
        {Event.new(Flags, :refreshed), "t1", ["a"], true},
        {Event.new(Flags, :refreshed, tenant: "t1"), "t1", ["a"], true},
        {Event.new(Flags, :refreshed, tenant: "t1"), "t1", nil, true},
        {Event.new(Flags, :refreshed, tenant: "t1"), "t2", nil, false},
        {Event.new(MemoryFlags, :updated, key: "a"), nil, nil, false}
      ]

      for {event, tenant, keys, expected} <- cases do
        subscriber = MapSet.new(Resolvers.subscriber_topics(Flags, tenant, keys))
        matches = event |> Resolvers.event_topics() |> Enum.count(&MapSet.member?(subscriber, &1))

        assert matches == if(expected, do: 1, else: 0),
               "#{inspect({event.type, event.key, event.tenant, tenant, keys})}"
      end
    end

    test "publishes to both subscription fields" do
      event = Event.new(Flags, :created, key: "a")
      topics = Resolvers.event_topics(event)

      assert Resolvers.subscribed_fields(event) == [
               feature_flag_events: topics,
               feature_flag_changed: topics
             ]
    end
  end

  describe "Propagation.Absinthe" do
    test "skips events while Absinthe.Subscription is not running" do
      assert :skipped =
               AshFeatureFlags.Propagation.Absinthe.publish(
                 NotAnEndpoint,
                 Event.new(Flags, :created, key: "a")
               )
    end

    test "validates its options" do
      assert_raise ArgumentError, ~r/:mode must be one of/, fn ->
        AshFeatureFlags.Propagation.Absinthe.child_spec(
          instance: Flags,
          pubsub: X,
          mode: :sometimes
        )
      end

      assert_raise KeyError, fn ->
        AshFeatureFlags.Propagation.Absinthe.child_spec(instance: Flags)
      end
    end
  end
end
