# ash_json_api 1.8.0 builds the request schema of POST/PATCH and generic-action
# routes with `AshJsonApi.OpenApi.required_write_attributes/4`, a module that
# is only compiled when the optional `open_api_spex` package is present (it is
# not in this test environment). Apps add `open_api_spex`; this test defines the
# one function it needs. Ash still validates required inputs itself.
unless Code.ensure_loaded?(AshJsonApi.OpenApi) do
  defmodule AshJsonApi.OpenApi do
    @moduledoc false
    def required_write_attributes(_resource, _arguments, _action, _route \\ nil), do: []
    def spec(_opts), do: %{}
  end
end

defmodule AshFeatureFlags.Test.JsonApi.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource AshFeatureFlags.Test.JsonApi.Flag
  end
end

defmodule AshFeatureFlags.Test.JsonApi.Flag do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.JsonApi.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource, AshJsonApi.Resource]

  json_api do
    type "feature_flag"

    routes do
      base("/feature_flags")

      index(:read)
      get(:read)
      get :by_key, route: "/by_key/:key"
      post(:create)
      patch(:update)
      patch(:enable, route: "/:id/enable")
      patch(:disable, route: "/:id/disable")
      patch(:archive, route: "/:id/archive")
      delete(:destroy)
      route(:post, "/evaluate", :evaluate)
      route(:get, "/evaluate/:key", :evaluate)
      route(:post, "/evaluate_all", :evaluate_all)
    end
  end
end

defmodule AshFeatureFlags.Test.JsonApi.Flags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Ash, resource: AshFeatureFlags.Test.JsonApi.Flag},
    cache: AshFeatureFlags.Cache.ETS
end

defmodule AshFeatureFlags.Test.JsonApi.Router do
  @moduledoc false
  use AshJsonApi.Router,
    domains: [AshFeatureFlags.Test.JsonApi.Domain],
    json_schema: "/json_schema"
end

defmodule AshFeatureFlags.JsonApiTest do
  # A flag resource with AshFeatureFlags.Resource + AshJsonApi.Resource, called
  # through an AshJsonApi router with Plug.Test.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test
  import AshFeatureFlags.Test.GraphQL.Helpers

  alias AshFeatureFlags.Test.JsonApi.{Flag, Flags, Router}

  @opts Router.init([])

  setup do
    clear!(Flag)
    start_supervised!(Flags)
    :ok
  end

  defp request(method, path, body \\ nil, actor \\ nil) do
    method
    |> conn(path, body && Jason.encode!(body))
    |> put_req_header("content-type", "application/vnd.api+json")
    |> put_req_header("accept", "application/vnd.api+json")
    |> Ash.PlugHelpers.set_actor(actor)
    |> Router.call(@opts)
    |> then(fn conn -> {conn.status, Jason.decode!(conn.resp_body)} end)
  end

  defp create_body(attributes),
    do: %{"data" => %{"type" => "feature_flag", "attributes" => attributes}}

  defp update_body(id, attributes),
    do: %{"data" => %{"type" => "feature_flag", "id" => id, "attributes" => attributes}}

  test "post, index, get, get by key, patch and delete" do
    attributes = %{
      "key" => "checkout",
      "description" => "New checkout",
      "enabled" => true,
      "default_variant" => "off",
      "rules" => [pro_rule()],
      "tags" => ["web"]
    }

    assert {201, %{"data" => created}} = request(:post, "/feature_flags", create_body(attributes))
    id = created["id"]

    assert %{
             "key" => "checkout",
             "enabled" => true,
             "kind" => "boolean",
             "variants" => %{"on" => true, "off" => false},
             "default_variant" => "off",
             "off_variant" => "off",
             "tags" => ["web"],
             "version" => 1,
             "archived" => false
           } = created["attributes"]

    assert [%{"id" => "pro", "variant" => "on"}] = created["attributes"]["rules"]

    assert {201, _} =
             request(
               :post,
               "/feature_flags",
               create_body(%{
                 "key" => "theme",
                 "kind" => "string",
                 "variants" => %{"a" => "classic"},
                 "default_variant" => "a"
               })
             )

    assert {200, %{"data" => list}} = request(:get, "/feature_flags?sort=key")
    assert Enum.map(list, & &1["attributes"]["key"]) == ["checkout", "theme"]

    assert {200, %{"data" => %{"id" => ^id}}} = request(:get, "/feature_flags/#{id}")
    assert {200, %{"data" => %{"id" => ^id}}} = request(:get, "/feature_flags/by_key/checkout")
    assert {404, %{"errors" => [_ | _]}} = request(:get, "/feature_flags/by_key/nope")

    assert {200, %{"data" => updated}} =
             request(:patch, "/feature_flags/#{id}", update_body(id, %{"rules" => []}))

    assert %{"rules" => [], "version" => 2} = updated["attributes"]

    assert {200, %{"data" => disabled}} =
             request(:patch, "/feature_flags/#{id}/disable", update_body(id, %{}))

    assert %{"enabled" => false, "version" => 3} = disabled["attributes"]

    assert {200, %{"data" => enabled}} =
             request(:patch, "/feature_flags/#{id}/enable", update_body(id, %{}))

    assert %{"enabled" => true, "version" => 4} = enabled["attributes"]

    assert {200, %{"data" => archived}} =
             request(:patch, "/feature_flags/#{id}/archive", update_body(id, %{}))

    assert %{"archived" => true, "version" => 5} = archived["attributes"]

    assert {200, _} = request(:delete, "/feature_flags/#{id}")
    assert {404, _} = request(:get, "/feature_flags/#{id}")
  end

  test "invalid definitions are rejected with field errors" do
    assert {400, %{"errors" => [error | _]}} =
             request(
               :post,
               "/feature_flags",
               create_body(%{"key" => "bad", "default_variant" => "missing"})
             )

    assert error["source"]["pointer"] =~ "/data/attributes/"
  end

  test "the evaluation calculation is evaluated for the request's actor" do
    create_flag!(Flag, %{
      key: "checkout",
      enabled: true,
      default_variant: "off",
      rules: [pro_rule()]
    })

    path = "/feature_flags/by_key/checkout?fields[feature_flag]=key,evaluation"

    assert {200, %{"data" => %{"attributes" => pro}}} = request(:get, path, nil, user("pro"))

    assert pro == %{
             "key" => "checkout",
             "evaluation" => %{
               "key" => "checkout",
               "value" => true,
               "variant" => "on",
               "reason" => "TARGETING_MATCH",
               "rule_id" => "pro",
               "version" => 1,
               "error" => nil,
               "error_message" => nil
             }
           }

    assert {200, %{"data" => %{"attributes" => %{"evaluation" => free}}}} =
             request(:get, path, nil, user("free"))

    assert %{"value" => false, "variant" => "off", "reason" => "DEFAULT"} = free
  end

  test "calculation arguments go in field_inputs" do
    eu_rule = %{
      "id" => "eu",
      "conditions" => [%{"attribute" => "country", "operator" => "eq", "values" => ["NL"]}],
      "variant" => "on"
    }

    create_flag!(Flag, %{
      key: "eu_banner",
      enabled: true,
      default_variant: "off",
      rules: [eu_rule]
    })

    path =
      "/feature_flags/by_key/eu_banner?fields[feature_flag]=evaluation" <>
        "&field_inputs[feature_flag][evaluation][attributes][country]=NL"

    assert {200, %{"data" => %{"attributes" => %{"evaluation" => evaluation}}}} =
             request(:get, path)

    assert %{"value" => true, "reason" => "TARGETING_MATCH", "rule_id" => "eu"} = evaluation
  end

  test "the generic evaluate actions are routes that return the typed results" do
    create_flag!(Flag, %{
      key: "checkout",
      enabled: true,
      default_variant: "off",
      rules: [pro_rule()]
    })

    create_flag!(Flag, %{
      key: "limits",
      kind: :json,
      variants: %{"v1" => %{"max" => 3}},
      default_variant: "v1",
      enabled: true
    })

    assert {201, pro} =
             request(
               :post,
               "/feature_flags/evaluate",
               %{"data" => %{"key" => "checkout"}},
               user("pro")
             )

    assert pro == %{
             "key" => "checkout",
             "value" => true,
             "variant" => "on",
             "reason" => "TARGETING_MATCH",
             "rule_id" => "pro",
             "version" => 1,
             "error" => nil,
             "error_message" => nil
           }

    assert {201, %{"value" => false, "reason" => "DEFAULT"}} =
             request(
               :post,
               "/feature_flags/evaluate",
               %{"data" => %{"key" => "checkout", "context" => %{"targetingKey" => "u-1"}}},
               user("free")
             )

    assert {201, %{"reason" => "ERROR", "error" => "FLAG_NOT_FOUND"}} =
             request(:post, "/feature_flags/evaluate", %{"data" => %{"key" => "nope"}})

    # GET with the key in the path and the context as query parameters
    eu_rule = %{
      "id" => "eu",
      "conditions" => [%{"attribute" => "country", "operator" => "eq", "values" => ["NL"]}],
      "variant" => "on"
    }

    create_flag!(Flag, %{
      key: "eu_banner",
      enabled: true,
      default_variant: "off",
      rules: [eu_rule]
    })

    assert {200, %{"value" => true, "rule_id" => "eu"}} =
             request(:get, "/feature_flags/evaluate/eu_banner?context[country]=NL")

    assert {200, %{"value" => false}} = request(:get, "/feature_flags/evaluate/eu_banner")

    assert {201, all} =
             request(
               :post,
               "/feature_flags/evaluate_all",
               %{"data" => %{"context" => %{"plan" => "x"}}},
               user("pro")
             )

    assert [
             %{"key" => "checkout", "value" => true},
             %{"key" => "eu_banner", "value" => false},
             %{"key" => "limits", "value" => %{"max" => 3}, "variant" => "v1"}
           ] = all
  end

  test "writes through JSON:API reach the instance" do
    Flags.subscribe()

    assert {201, %{"data" => %{"id" => id}}} =
             request(:post, "/feature_flags", create_body(%{"key" => "live", "enabled" => true}))

    assert_receive {:ash_feature_flags, Flags,
                    %AshFeatureFlags.Event{type: :created, key: "live"}}

    assert Flags.enabled?(:live)

    assert {200, _} = request(:patch, "/feature_flags/#{id}/disable", update_body(id, %{}))

    assert_receive {:ash_feature_flags, Flags,
                    %AshFeatureFlags.Event{type: :updated, key: "live", version: 2}}

    refute Flags.enabled?(:live)
  end

  test "the JSON schema describes the custom types" do
    assert {200, schema} = request(:get, "/json_schema")
    assert is_map(schema)
    assert Jason.encode!(schema) =~ "feature_flag"
  end
end
