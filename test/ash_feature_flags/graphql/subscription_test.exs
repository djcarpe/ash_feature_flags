defmodule AshFeatureFlags.GraphQL.SubscriptionTest do
  # Real subscriptions over Absinthe.Phoenix channels: native ash_graphql
  # resource subscriptions, and the `featureFlagEvents`/`featureFlagChanged`
  # subscriptions of AshFeatureFlags.GraphQL fed by Propagation.Absinthe.
  use AshFeatureFlags.Test.GraphQL.Case, async: false

  import AshFeatureFlags.Test.GraphQL.Helpers

  alias AshFeatureFlags.{Event, Instance}

  alias AshFeatureFlags.Test.GraphQL.{
    AshEndpoint,
    AshSchema,
    Flag,
    Flags,
    MemoryFlags,
    PlainEndpoint,
    PlainSchema
  }

  setup :start_web

  setup do
    clear!(Flag)
    :ok
  end

  defp flag_record(key), do: Flag |> Ash.Query.for_read(:by_key, %{key: key}) |> Ash.read_one!()

  describe "native ash_graphql subscriptions" do
    setup do
      start_supervised!(Flags)
      :ok
    end

    test "each subscriber receives the evaluation for its own actor" do
      doc = """
      subscription {
        featureFlagRecordChanged {
          created { key version evaluation { value variant reason } }
          updated { key version enabled evaluation { value variant reason } }
          destroyed
        }
      }
      """

      pro = join_absinthe(AshEndpoint, AshSchema, %{actor: user("pro")})
      free = join_absinthe(AshEndpoint, AshSchema, %{actor: user("free")})
      pro_id = subscribe_doc(pro, doc)
      free_id = subscribe_doc(free, doc)
      assert pro_id != free_id

      record =
        create_flag!(Flag, %{
          key: "checkout",
          enabled: true,
          default_variant: "off",
          rules: [pro_rule()]
        })

      assert_push "subscription:data", %{result: %{data: pro_created}, subscriptionId: ^pro_id}
      assert_push "subscription:data", %{result: %{data: free_created}, subscriptionId: ^free_id}

      assert pro_created["featureFlagRecordChanged"]["created"] == %{
               "key" => "checkout",
               "version" => 1,
               "evaluation" => %{
                 "value" => true,
                 "variant" => "on",
                 "reason" => "TARGETING_MATCH"
               }
             }

      assert free_created["featureFlagRecordChanged"]["created"]["evaluation"] ==
               %{"value" => false, "variant" => "off", "reason" => "DEFAULT"}

      record = Ash.update!(record, %{}, action: :disable)

      assert_push "subscription:data", %{result: %{data: pro_updated}, subscriptionId: ^pro_id}
      assert_push "subscription:data", %{result: %{data: free_updated}, subscriptionId: ^free_id}

      for updated <- [pro_updated, free_updated] do
        assert updated["featureFlagRecordChanged"]["updated"] == %{
                 "key" => "checkout",
                 "version" => 2,
                 "enabled" => false,
                 "evaluation" => %{"value" => false, "variant" => "off", "reason" => "DISABLED"}
               }
      end

      Ash.destroy!(record)
      id = record.id

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagRecordChanged" => %{"destroyed" => ^id}}}
      }

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagRecordChanged" => %{"destroyed" => ^id}}}
      }
    end
  end

  describe "featureFlagEvents with ash_graphql (Ash store)" do
    setup do
      start_supervised!(Flags)
      :ok
    end

    test "pushes change events for every flag or for the subscribed keys" do
      socket = join_absinthe(AshEndpoint, AshSchema, %{actor: user("free")})

      doc =
        "subscription($keys: [String!]) { featureFlagEvents(keys: $keys) { key type version } }"

      all_id = subscribe_doc(socket, doc)
      keyed_id = subscribe_doc(socket, doc, %{"keys" => ["checkout"]})

      create_flag!(Flag, %{key: "other", enabled: true})
      assert_push "subscription:data", %{result: %{data: other}, subscriptionId: ^all_id}

      assert other == %{
               "featureFlagEvents" => %{"key" => "other", "type" => "CREATED", "version" => 1}
             }

      record = create_flag!(Flag, %{key: "checkout", enabled: true})
      Ash.update!(record, %{}, action: :disable)
      Ash.destroy!(flag_record("checkout"))

      for {type, version} <- [{"CREATED", 1}, {"UPDATED", 2}, {"DELETED", 3}],
          id <- [all_id, keyed_id] do
        assert_push "subscription:data", %{
          result: %{
            data: %{
              "featureFlagEvents" => %{
                "key" => "checkout",
                "type" => ^type,
                "version" => ^version
              }
            }
          },
          subscriptionId: ^id
        }
      end

      # the keyed subscription never saw "other"
      refute_received %Phoenix.Socket.Message{
        payload: %{
          subscriptionId: ^keyed_id,
          result: %{data: %{"featureFlagEvents" => %{"key" => "other"}}}
        }
      }
    end

    test "featureFlagChanged re-evaluates the changed flag for each subscriber" do
      doc = """
      subscription($context: Json) {
        featureFlagChanged(keys: ["checkout"], context: $context) {
          event { key type version }
          evaluations { key value variant reason }
        }
      }
      """

      pro = join_absinthe(AshEndpoint, AshSchema, %{actor: user("pro")})
      free = join_absinthe(AshEndpoint, AshSchema, %{actor: user("free")})
      pro_id = subscribe_doc(pro, doc)
      # ash_graphql's Json scalar takes JSON as a string
      free_id =
        subscribe_doc(free, doc, %{"context" => Jason.encode!(%{"targetingKey" => "t-1"})})

      record =
        create_flag!(Flag, %{
          key: "checkout",
          enabled: true,
          default_variant: "off",
          rules: [pro_rule()]
        })

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => pro_change}},
        subscriptionId: ^pro_id
      }

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => free_change}},
        subscriptionId: ^free_id
      }

      assert pro_change["event"] == %{"key" => "checkout", "type" => "CREATED", "version" => 1}

      assert pro_change["evaluations"] == [
               %{
                 "key" => "checkout",
                 "value" => true,
                 "variant" => "on",
                 "reason" => "TARGETING_MATCH"
               }
             ]

      assert free_change["evaluations"] == [
               %{"key" => "checkout", "value" => false, "variant" => "off", "reason" => "DEFAULT"}
             ]

      Ash.update!(record, %{rules: []})

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => pro_change}},
        subscriptionId: ^pro_id
      }

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => free_change}},
        subscriptionId: ^free_id
      }

      assert [%{"value" => false, "reason" => "STATIC"}] = pro_change["evaluations"]
      assert [%{"value" => false, "reason" => "STATIC"}] = free_change["evaluations"]

      Ash.destroy!(flag_record("checkout"))

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => deleted}},
        subscriptionId: ^pro_id
      }

      assert deleted["event"]["type"] == "DELETED"

      assert [%{"key" => "checkout", "value" => nil, "reason" => "ERROR"}] =
               deleted["evaluations"]
    end
  end

  describe "featureFlagEvents and featureFlagChanged with plain Absinthe (memory store)" do
    setup do
      start_supervised!(MemoryFlags)
      :ok
    end

    test "events and per-actor re-evaluation with a subscription context" do
      {:ok, _} =
        MemoryFlags.put_flag(%{
          key: "banner",
          enabled: true,
          default_variant: "off",
          rules: [pro_rule()]
        })

      pro = join_absinthe(PlainEndpoint, PlainSchema, %{current_user: user("pro")})
      free = join_absinthe(PlainEndpoint, PlainSchema, %{actor: user("free")})

      events_id = subscribe_doc(free, "subscription { featureFlagEvents { key type version } }")

      changed = """
      subscription($context: Json) {
        featureFlagChanged(context: $context) {
          event { key type }
          evaluations { key value reason }
        }
      }
      """

      pro_id = subscribe_doc(pro, changed, %{"context" => ~s({"country": "NL"})})
      free_id = subscribe_doc(free, changed, %{"context" => ~s({"country": "NL"})})

      {:ok, _} =
        MemoryFlags.put_flag(%{
          key: "banner",
          rules: [
            pro_rule(),
            %{
              "id" => "nl",
              "conditions" => [
                %{"attribute" => "country", "operator" => "eq", "values" => ["NL"]}
              ],
              "variant" => "on"
            }
          ]
        })

      assert_push "subscription:data", %{result: %{data: events}, subscriptionId: ^events_id}

      assert events == %{
               "featureFlagEvents" => %{"key" => "banner", "type" => "UPDATED", "version" => 2}
             }

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => pro_change}},
        subscriptionId: ^pro_id
      }

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => free_change}},
        subscriptionId: ^free_id
      }

      assert pro_change == %{
               "event" => %{"key" => "banner", "type" => "UPDATED"},
               "evaluations" => [
                 %{"key" => "banner", "value" => true, "reason" => "TARGETING_MATCH"}
               ]
             }

      # the free user matches through the `country` attribute of its subscription context
      assert free_change["evaluations"] == [
               %{"key" => "banner", "value" => true, "reason" => "TARGETING_MATCH"}
             ]

      :ok = MemoryFlags.delete_flag("banner")

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagEvents" => %{"type" => "DELETED", "version" => 3}}}
      }
    end

    test "a refresh re-evaluates every subscribed key" do
      {:ok, _} = MemoryFlags.put_flag(%{key: "a", enabled: true})
      {:ok, _} = MemoryFlags.put_flag(%{key: "b", enabled: false})

      socket = join_absinthe(PlainEndpoint, PlainSchema, %{actor: user("free")})

      id =
        subscribe_doc(socket, """
        subscription { featureFlagChanged(keys: ["b", "a", "missing"]) { event { type key } evaluations { key value error } } }
        """)

      MemoryFlags.refresh()

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagChanged" => change}},
        subscriptionId: ^id
      }

      assert change["event"] == %{"type" => "REFRESHED", "key" => nil}

      assert change["evaluations"] == [
               %{"key" => "b", "value" => false, "error" => nil},
               %{"key" => "a", "value" => true, "error" => nil},
               %{"key" => "missing", "value" => nil, "error" => "FLAG_NOT_FOUND"}
             ]
    end

    test "subscriptions are scoped to the subscriber's tenant" do
      socket = join_absinthe(PlainEndpoint, PlainSchema, %{tenant: "acme"})
      id = subscribe_doc(socket, "subscription { featureFlagEvents { key } }")

      Instance.publish(
        MemoryFlags,
        Event.new(MemoryFlags, :updated, key: "other_tenant", version: 1, tenant: "globex")
      )

      Instance.publish(
        MemoryFlags,
        Event.new(MemoryFlags, :updated, key: "same_tenant", version: 1, tenant: "acme")
      )

      # events go through one process in order, so the first push is the acme one
      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagEvents" => %{"key" => key}}},
        subscriptionId: ^id
      }

      assert key == "same_tenant"
    end

    test "events from other nodes are not published again in :origin mode" do
      socket = join_absinthe(PlainEndpoint, PlainSchema, %{})
      id = subscribe_doc(socket, "subscription { featureFlagEvents { key } }")

      remote = %{
        Event.new(MemoryFlags, :updated, key: "remote", version: 1)
        | origin: :other@node
      }

      assert :ok = Instance.receive_remote(MemoryFlags, remote)
      {:ok, _} = MemoryFlags.put_flag(%{key: "local", enabled: true})

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagEvents" => %{"key" => key}}},
        subscriptionId: ^id
      }

      assert key == "local"
    end
  end

  describe ":every_node mode" do
    setup do
      start_supervised!(
        {MemoryFlags,
         propagation: [
           {AshFeatureFlags.Propagation.Absinthe, pubsub: PlainEndpoint, mode: :every_node}
         ]}
      )

      :ok
    end

    test "events from other nodes run this node's subscriptions" do
      socket = join_absinthe(PlainEndpoint, PlainSchema, %{})
      id = subscribe_doc(socket, "subscription { featureFlagEvents { key type } }")

      remote = %{
        Event.new(MemoryFlags, :created, key: "remote", version: 1)
        | origin: :other@node
      }

      assert :ok = Instance.receive_remote(MemoryFlags, remote)

      assert_push "subscription:data", %{result: %{data: data}, subscriptionId: ^id}
      assert data == %{"featureFlagEvents" => %{"key" => "remote", "type" => "CREATED"}}

      {:ok, _} = MemoryFlags.put_flag(%{key: "local", enabled: true})

      assert_push "subscription:data", %{
        result: %{data: %{"featureFlagEvents" => %{"key" => "local"}}},
        subscriptionId: ^id
      }
    end
  end

  describe "subscription errors" do
    test "subscribing fails when the instance is not started" do
      socket = join_absinthe(PlainEndpoint, PlainSchema, %{})
      ref = push(socket, "doc", %{"query" => "subscription { featureFlagEvents { key } }"})
      assert_reply ref, :error, %{errors: [%{message: message}]}
      assert message =~ "is not started"
    end

    test "featureFlagChanged rejects a context that is not an object" do
      start_supervised!(MemoryFlags)
      socket = join_absinthe(PlainEndpoint, PlainSchema, %{})

      ref =
        push(socket, "doc", %{
          "query" => ~s|subscription { featureFlagChanged(context: "[1]") { event { key } } }|
        })

      assert_reply ref, :error, %{errors: [%{message: message}]}
      assert message =~ "JSON object"
    end
  end
end
