defmodule AshFeatureFlags.Store.LaunchDarklyTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Context, Evaluation}
  alias AshFeatureFlags.Store.{HTTP, LaunchDarkly}
  alias AshFeatureFlags.Test.Providers

  doctest LaunchDarkly

  @stub __MODULE__.Stub

  defmodule Flags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  # Shape documented for the client-side evalx endpoints with ?withReasons=true.
  @response %{
    "new-checkout" => %{
      "value" => true,
      "variation" => 0,
      "version" => 812,
      "flagVersion" => 7,
      "trackEvents" => false,
      "reason" => %{"kind" => "RULE_MATCH", "ruleIndex" => 0, "ruleId" => "rule-abc"}
    },
    "theme" => %{
      "value" => "dark",
      "variation" => 2,
      "version" => 812,
      "flagVersion" => 3,
      "reason" => %{"kind" => "FALLTHROUGH"}
    },
    "kill-switch" => %{
      "value" => false,
      "variation" => 1,
      "version" => 812,
      "flagVersion" => 1,
      "reason" => %{"kind" => "OFF"}
    },
    "limits" => %{
      "value" => %{"max" => 5},
      "variation" => 0,
      "flagVersion" => 2,
      "reason" => %{"kind" => "TARGET_MATCH"}
    },
    "broken" => %{
      "value" => nil,
      "variation" => nil,
      "version" => 812,
      "reason" => %{"kind" => "ERROR", "errorKind" => "MALFORMED_FLAG"}
    }
  }

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  defp store(opts \\ []) do
    {:ok, state} =
      LaunchDarkly.init(
        Keyword.merge([client_side_id: "env-123", req_options: [plug: {Req.Test, @stub}]], opts)
      )

    state
  end

  defp decode_context(path) do
    path
    |> String.split("/")
    |> List.last()
    |> Base.url_decode64!(padding: false)
    |> Jason.decode!()
  end

  test "init requires a client-side ID or a mobile key" do
    assert {:error, %ArgumentError{}} = LaunchDarkly.init([])
    assert {:error, _} = LaunchDarkly.init(client_side_id: "x", timeout: -1)
  end

  test "maps every flag of a GET evaluation to evaluations" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)

    assert {:ok, evals} = LaunchDarkly.evaluate_all(store(), Context.new(targeting_key: "user-1"))

    assert %Evaluation{
             value: true,
             variant: "0",
             reason: :targeting_match,
             rule_id: "rule-abc",
             version: 7,
             error: nil
           } =
             evals["new-checkout"]

    assert %Evaluation{value: "dark", variant: "2", reason: :default, version: 3} = evals["theme"]
    assert %Evaluation{value: false, reason: :disabled} = evals["kill-switch"]
    assert %Evaluation{value: %{"max" => 5}, reason: :targeting_match} = evals["limits"]

    assert %Evaluation{
             reason: :error,
             error: :provider_error,
             error_message: "LaunchDarkly error: MALFORMED_FLAG"
           } = evals["broken"]

    assert_received {:provider_request, @stub, info}
    assert info.method == "GET"
    assert info.path =~ ~r"^/sdk/evalx/env-123/contexts/"
    assert info.query == %{"withReasons" => "true"}
    assert decode_context(info.path) == %{"kind" => "user", "key" => "user-1"}
  end

  test "maps attributes, actor attributes and the tenant to a multi-context" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, %{}) end)
    actor = %{id: 42, email: "ada@example.com", role: :admin}

    ctx =
      Context.new(
        actor: actor,
        tenant: "acme",
        attributes: %{"country" => "NL", "signup" => ~D[2026-01-02]}
      )

    assert {:ok, %{}} = LaunchDarkly.evaluate_all(store(actor_attributes: [:email, :role]), ctx)

    assert_received {:provider_request, @stub, info}

    assert decode_context(info.path) == %{
             "kind" => "multi",
             "user" => %{
               "key" => "42",
               "country" => "NL",
               "signup" => "2026-01-02",
               "email" => "ada@example.com",
               "role" => "admin"
             },
             "organization" => %{"key" => "acme"}
           }
  end

  test "sends an anonymous context without a targeting key, and the tenant as an attribute when tenant_kind is nil" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, %{}) end)

    LaunchDarkly.evaluate_all(
      store(tenant_kind: nil, context_kind: "device"),
      Context.new(tenant: "acme")
    )

    assert_received {:provider_request, @stub, info}

    assert decode_context(info.path) == %{
             "kind" => "device",
             "key" => "ash-feature-flags-anonymous",
             "anonymous" => true,
             "tenant" => "acme"
           }
  end

  test "REPORT with a mobile key uses the mobile endpoint, a body and the Authorization header" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)

    {:ok, state} =
      LaunchDarkly.init(
        mobile_key: "mob-xyz",
        use_report: true,
        with_reasons: false,
        req_options: [plug: {Req.Test, @stub}]
      )

    assert {:ok, %{"theme" => %Evaluation{value: "dark"}}} =
             LaunchDarkly.evaluate_all(state, Context.new(targeting_key: "u"))

    assert_received {:provider_request, @stub, info}
    assert info.method == "REPORT"
    assert info.path == "/msdk/evalx/context"
    assert info.headers["authorization"] == "mob-xyz"
    assert info.query == %{}
    assert info.body == %{"kind" => "user", "key" => "u"}
  end

  test "REPORT with a client-side ID" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, %{}) end)
    LaunchDarkly.evaluate_all(store(use_report: true), Context.new(targeting_key: "u"))

    assert_received {:provider_request, @stub,
                     %{method: "REPORT", path: "/sdk/evalx/env-123/contexts"}}
  end

  test "a FLAG_NOT_FOUND error kind is a flag_not_found evaluation" do
    Providers.stub(@stub, fn conn, _ ->
      Providers.json(conn, 200, %{
        "gone" => %{
          "value" => nil,
          "reason" => %{"kind" => "ERROR", "errorKind" => "FLAG_NOT_FOUND"}
        }
      })
    end)

    assert {:ok, %{"gone" => %Evaluation{error: :flag_not_found}}} =
             LaunchDarkly.evaluate_all(store(), Context.new([]))
  end

  test "unexpected response shapes become errors" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, ["not", "a", "map"]) end)

    assert {:error, %HTTP.Error{reason: :invalid_response}} =
             LaunchDarkly.evaluate_all(store(), Context.new([]))
  end

  test "list_flags returns read-only snapshots of the evaluated flags" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)
    assert {:ok, flags} = LaunchDarkly.list_flags(store(), Context.new([]))
    keys = Enum.map(flags, & &1.key)
    assert keys == ["kill-switch", "limits", "new-checkout", "theme"]
    theme = Enum.find(flags, &(&1.key == "theme"))
    assert theme.kind == :string and theme.source == :launch_darkly
    assert AshFeatureFlags.Evaluator.evaluate(theme, Context.new([])).value == "dark"
  end

  test "through an instance: evaluate, enabled?, value and caching per context" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @response) end)

    start_supervised!(
      {Flags,
       store: {LaunchDarkly, client_side_id: "env-123", req_options: [plug: {Req.Test, @stub}]},
       cache: AshFeatureFlags.Cache.ETS}
    )

    assert Flags.enabled?("new-checkout", targeting_key: "u1")
    assert Flags.value("theme", "light", targeting_key: "u1") == "dark"
    assert Flags.value("missing", "fallback", targeting_key: "u1") == "fallback"

    assert %Evaluation{value: "dark", reason: :default} =
             Flags.evaluate("theme", targeting_key: "u1")

    assert Providers.count_requests(@stub) == 1

    Flags.evaluate("theme", targeting_key: "u2")
    assert Providers.count_requests(@stub) == 1
  end
end
