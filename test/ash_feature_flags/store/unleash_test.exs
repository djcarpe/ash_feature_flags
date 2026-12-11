defmodule AshFeatureFlags.Store.UnleashTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Context, Evaluation}
  alias AshFeatureFlags.Store.{HTTP, Unleash}
  alias AshFeatureFlags.Test.Providers

  doctest Unleash

  @stub __MODULE__.Stub

  defmodule Flags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  # Documented Frontend API response shape.
  @response %{
    "toggles" => [
      %{
        "name" => "new-checkout",
        "enabled" => true,
        "impressionData" => false,
        "variant" => %{"name" => "disabled", "enabled" => false, "feature_enabled" => true}
      },
      %{
        "name" => "theme",
        "enabled" => true,
        "impressionData" => true,
        "variant" => %{
          "name" => "dark",
          "enabled" => true,
          "feature_enabled" => true,
          "payload" => %{"type" => "json", "value" => ~s({"color":"#000"})}
        }
      },
      %{
        "name" => "limit",
        "enabled" => true,
        "variant" => %{
          "name" => "big",
          "enabled" => true,
          "payload" => %{"type" => "number", "value" => "50"}
        }
      },
      %{
        "name" => "old",
        "enabled" => false,
        "variant" => %{"name" => "disabled", "enabled" => false}
      }
    ]
  }

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  defp store(opts \\ []) do
    {:ok, state} =
      Unleash.init(
        Keyword.merge(
          [
            base_url: "https://unleash.example.com",
            api_key: "*:development.abc",
            req_options: [plug: {Req.Test, @stub}]
          ],
          opts
        )
      )

    state
  end

  test "base_url and api_key are required" do
    assert {:error, _} = Unleash.init(api_key: "x")
    assert {:error, _} = Unleash.init(base_url: "https://u.example.com")
  end

  test "posts the context and maps toggles" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)

    ctx =
      Context.new(
        targeting_key: "user-1",
        tenant: "acme",
        actor: %{id: "user-1", email: "ada@example.com"},
        attributes: %{
          "sessionId" => "s-9",
          "remoteAddress" => "10.0.0.1",
          "beta" => true,
          "tier" => 3,
          "tags" => ["a"]
        }
      )

    state =
      store(
        values: %{"theme" => :payload, "limit" => :payload},
        app_name: "shop",
        environment: "prod",
        actor_attributes: [:email]
      )

    assert {:ok, evals} = Unleash.evaluate_all(state, ctx)

    assert %Evaluation{value: true, variant: nil, reason: :targeting_match, error: nil} =
             evals["new-checkout"]

    assert %Evaluation{
             value: %{"color" => "#000"},
             variant: "dark",
             metadata: %{"impression_data" => true}
           } = evals["theme"]

    assert %Evaluation{value: 50, variant: "big"} = evals["limit"]
    assert %Evaluation{value: false, reason: :disabled} = evals["old"]

    assert_received {:provider_request, @stub, info}
    assert info.method == "POST"
    assert info.path == "/api/frontend"
    assert info.headers["authorization"] == "*:development.abc"

    assert info.body == %{
             "context" => %{
               "appName" => "shop",
               "environment" => "prod",
               "userId" => "user-1",
               "sessionId" => "s-9",
               "remoteAddress" => "10.0.0.1",
               "properties" => %{
                 "beta" => "true",
                 "tier" => "3",
                 "tags" => ~s(["a"]),
                 "email" => "ada@example.com",
                 "tenantId" => "acme"
               }
             }
           }
  end

  test "value: :variant serves variant names and all: true uses Edge's /api/frontend/all" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)
    assert {:ok, evals} = Unleash.evaluate_all(store(value: :variant, all: true), Context.new([]))
    assert evals["theme"].value == "dark"
    assert evals["new-checkout"].value == nil

    assert_received {:provider_request, @stub,
                     %{
                       path: "/api/frontend/all",
                       body: %{"context" => %{"appName" => "ash_feature_flags"}}
                     }}
  end

  test "a response without toggles is an error" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, %{"something" => 1}) end)

    assert {:error, %HTTP.Error{reason: :invalid_response}} =
             Unleash.evaluate_all(store(), Context.new([]))
  end

  test "through an instance, toggles missing from the response are not found" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)

    start_supervised!(
      {Flags,
       store:
         {Unleash,
          base_url: "https://unleash.example.com",
          api_key: "k",
          req_options: [plug: {Req.Test, @stub}]}}
    )

    assert Flags.enabled?("new-checkout", targeting_key: "u")
    refute Flags.enabled?("old", targeting_key: "u")
    refute Flags.enabled?("never-created", targeting_key: "u")
    assert Flags.evaluate("never-created", targeting_key: "u").error == :flag_not_found
  end
end
