defmodule AshFeatureFlags.Store.OfrepTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Context, Evaluation}
  alias AshFeatureFlags.Store.{HTTP, Ofrep}
  alias AshFeatureFlags.Test.Providers

  doctest Ofrep

  @stub __MODULE__.Stub

  defmodule Flags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  @bulk %{
    "flags" => [
      %{
        "key" => "discount-banner",
        "value" => true,
        "reason" => "TARGETING_MATCH",
        "variant" => "enabled",
        "metadata" => %{"version" => 3}
      },
      %{"key" => "theme", "value" => "dark", "reason" => "SPLIT", "variant" => "dark"},
      %{
        "key" => "limits",
        "value" => %{"max" => 3},
        "reason" => "STATIC",
        "variant" => "default"
      },
      %{"key" => "old", "value" => false, "reason" => "DISABLED", "variant" => "off"},
      %{"key" => "stale", "value" => 1, "reason" => "STALE"},
      %{
        "key" => "missing",
        "errorCode" => "FLAG_NOT_FOUND",
        "errorDetails" => "flag missing was not found"
      },
      %{"key" => "typed", "errorCode" => "TYPE_MISMATCH", "errorDetails" => "wrong"},
      %{"key" => "ctx", "errorCode" => "TARGETING_KEY_MISSING", "errorDetails" => "no key"}
    ],
    "metadata" => %{"version" => "v12"}
  }

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  defp store(opts \\ []) do
    {:ok, state} =
      Ofrep.init(
        Keyword.merge(
          [base_url: "http://flagd.local:8016", req_options: [plug: {Req.Test, @stub}]],
          opts
        )
      )

    state
  end

  test "options: base_url is required, bulk: false needs flags" do
    assert {:error, _} = Ofrep.init([])
    assert {:error, %ArgumentError{}} = Ofrep.init(base_url: "http://x", bulk: false)
  end

  test "bulk evaluation maps values, reasons and error codes and sends the context" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, @bulk) end)

    ctx =
      Context.new(
        targeting_key: "user-1",
        tenant: "acme",
        attributes: %{"email" => "ada@example.com"}
      )

    assert {:ok, evals} = Ofrep.evaluate_all(store(api_key: "secret"), ctx)

    assert %Evaluation{value: true, variant: "enabled", reason: :targeting_match, version: 3} =
             evals["discount-banner"]

    assert %Evaluation{value: "dark", reason: :split} = evals["theme"]
    assert %Evaluation{value: %{"max" => 3}, reason: :static} = evals["limits"]
    assert %Evaluation{value: false, reason: :disabled} = evals["old"]
    assert %Evaluation{reason: :cached} = evals["stale"]
    assert %Evaluation{error: :flag_not_found, reason: :error} = evals["missing"]
    assert %Evaluation{error: :type_mismatch} = evals["typed"]

    assert %Evaluation{
             error: :general,
             error_message: "TARGETING_KEY_MISSING: no key",
             metadata: %{"error_code" => "TARGETING_KEY_MISSING"}
           } =
             evals["ctx"]

    assert_received {:provider_request, @stub, info}
    assert info.method == "POST"
    assert info.path == "/ofrep/v1/evaluate/flags"
    assert info.headers["x-api-key"] == "secret"

    assert info.body == %{
             "context" => %{
               "targetingKey" => "user-1",
               "tenant" => "acme",
               "email" => "ada@example.com"
             }
           }
  end

  test "bearer token auth" do
    Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, %{"flags" => []}) end)
    Ofrep.evaluate_all(store(token: "tok"), Context.new([]))

    assert_received {:provider_request, @stub,
                     %{headers: %{"authorization" => "Bearer tok"}, body: %{"context" => %{}}}}
  end

  test "a bulk 400 with an OFREP error code fails with its details" do
    Providers.stub(@stub, fn conn, _ ->
      Providers.json(conn, 400, %{"errorCode" => "INVALID_CONTEXT", "errorDetails" => "bad"})
    end)

    assert {:error, %HTTP.Error{status: 400, message: "INVALID_CONTEXT: bad"}} =
             Ofrep.evaluate_all(store(), Context.new([]))
  end

  describe "single flag evaluation" do
    test "200, 404 and 400 responses" do
      Providers.stub(@stub, fn conn, info ->
        case info.path do
          "/ofrep/v1/evaluate/flags/discount-banner" ->
            Providers.json(conn, 200, %{
              "key" => "discount-banner",
              "value" => true,
              "reason" => "TARGETING_MATCH",
              "variant" => "enabled"
            })

          "/ofrep/v1/evaluate/flags/nope" ->
            Providers.json(conn, 404, %{
              "key" => "nope",
              "errorCode" => "FLAG_NOT_FOUND",
              "errorDetails" => "not here"
            })

          "/ofrep/v1/evaluate/flags/bad%20key" ->
            Providers.json(conn, 400, %{
              "key" => "bad key",
              "errorCode" => "PARSE_ERROR",
              "errorDetails" => "bad rule"
            })
        end
      end)

      state = store()
      ctx = Context.new(targeting_key: "u1")

      assert {:ok, %Evaluation{value: true, reason: :targeting_match}} =
               Ofrep.evaluate(state, "discount-banner", ctx)

      assert_received {:provider_request, @stub,
                       %{body: %{"context" => %{"targetingKey" => "u1"}}}}

      assert {:ok, %Evaluation{error: :flag_not_found, error_message: "not here"}} =
               Ofrep.evaluate(state, "nope", ctx)

      assert {:ok, %Evaluation{error: :general, error_message: "PARSE_ERROR: bad rule"}} =
               Ofrep.evaluate(state, "bad key", ctx)
    end

    test "request failures are errors" do
      Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 401, %{}) end)

      assert {:error, %HTTP.Error{reason: :unauthorized}} =
               Ofrep.evaluate(store(), "x", Context.new([]))
    end

    test "bulk: false evaluates the configured flags one by one" do
      Providers.stub(@stub, fn conn, info ->
        case info.path do
          "/ofrep/v1/evaluate/flags/a" ->
            Providers.json(conn, 200, %{"key" => "a", "value" => "A", "reason" => "STATIC"})

          "/ofrep/v1/evaluate/flags/b" ->
            Providers.json(conn, 500, %{})
        end
      end)

      assert {:ok, evals} =
               Ofrep.evaluate_all(store(bulk: false, flags: ["a", "b"]), Context.new([]))

      assert %Evaluation{value: "A", reason: :static} = evals["a"]
      assert %Evaluation{error: :provider_error} = evals["b"]

      Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 503, %{}) end)

      assert {:error, %HTTP.Error{reason: :server_error}} =
               Ofrep.evaluate_all(store(bulk: false, flags: ["a", "b"]), Context.new([]))
    end
  end

  test "through an instance: the ETag cache turns 304 into the remembered evaluations" do
    Providers.stub(@stub, fn conn, info ->
      if info.headers["if-none-match"] == ~s("v1") do
        Plug.Conn.send_resp(conn, 304, "")
      else
        Providers.json(conn, 200, @bulk, [{"etag", ~s("v1")}])
      end
    end)

    start_supervised!(
      {Flags,
       store: {Ofrep, base_url: "http://flagd.local:8016", req_options: [plug: {Req.Test, @stub}]},
       cache: AshFeatureFlags.Cache.ETS}
    )

    assert Flags.value("theme", "light", targeting_key: "u1") == "dark"
    assert_received {:provider_request, @stub, first}
    refute Map.has_key?(first.headers, "if-none-match")

    # dropping the instance cache sends the next evaluation to the provider
    Flags.refresh()
    assert Flags.value("theme", "light", targeting_key: "u1") == "dark"
    assert_received {:provider_request, @stub, second}
    assert second.headers["if-none-match"] == ~s("v1")

    # another context has no ETag yet
    assert Flags.enabled?("discount-banner", targeting_key: "u2")
    assert_received {:provider_request, @stub, third}
    refute Map.has_key?(third.headers, "if-none-match")
  end
end
