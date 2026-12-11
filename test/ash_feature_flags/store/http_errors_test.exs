defmodule AshFeatureFlags.Store.HTTPErrorsTest do
  # Every provider store turns transport failures, bad statuses and malformed
  # JSON into errors (never raises), and the instance turns those into error
  # evaluations so `value/3` returns the caller's default.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshFeatureFlags.{Context, Evaluation}
  alias AshFeatureFlags.Store.HTTP
  alias AshFeatureFlags.Test.Providers

  @stub __MODULE__.Stub

  defmodule Flags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  @plug [req_options: [plug: {Req.Test, __MODULE__.Stub}]]

  @providers [
    {AshFeatureFlags.Store.LaunchDarkly, [client_side_id: "env"], %{}},
    {AshFeatureFlags.Store.Unleash, [base_url: "https://u.example.com", api_key: "k"],
     %{"toggles" => []}},
    {AshFeatureFlags.Store.Flagsmith, [environment_key: "k"],
     %{"identifier" => "u", "flags" => []}},
    {AshFeatureFlags.Store.PostHog, [api_key: "phc"], %{"flags" => %{}}},
    {AshFeatureFlags.Store.Ofrep, [base_url: "https://ofrep.example.com"], %{"flags" => []}}
  ]

  @failures [
    {"timeout", :timeout, :timeout},
    {"connection closed", :transport, :closed},
    {"401", :unauthorized, 401},
    {"403", :unauthorized, 403},
    {"429", :rate_limited, 429},
    {"500", :server_error, 500},
    {"502", :server_error, 502},
    {"malformed JSON", :invalid_json, :malformed}
  ]

  def respond(conn, :timeout), do: Req.Test.transport_error(conn, :timeout)
  def respond(conn, :closed), do: Req.Test.transport_error(conn, :closed)
  def respond(conn, 401), do: Providers.json(conn, 401, %{"message" => "bad key"})
  def respond(conn, 500), do: Providers.raw(conn, 500, "oops", "text/plain")
  def respond(conn, 502), do: Providers.raw(conn, 502, "")
  def respond(conn, :malformed), do: Providers.raw(conn, 200, ~s({"flags": [))
  def respond(conn, status), do: Providers.json(conn, status, %{})

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  for {store, opts, _} <- @providers, {name, reason, respond} <- @failures do
    @store store
    @opts opts
    @reason reason
    @respond respond

    test "#{inspect(store)}: #{name} is a #{reason} error" do
      respond = @respond
      Providers.stub(@stub, fn conn, _ -> respond(conn, respond) end)
      {:ok, state} = @store.init(@opts ++ @plug)

      assert {:error, %HTTP.Error{reason: @reason} = error} =
               @store.evaluate_all(state, Context.new(targeting_key: "u"))

      assert is_binary(Exception.message(error))
      assert {:error, %HTTP.Error{reason: @reason}} = @store.list_flags(state, Context.new([]))
    end
  end

  for {store, opts, empty} <- @providers do
    @store store
    @opts opts
    @empty empty

    test "#{inspect(store)}: through an instance a failing provider gives error evaluations and defaults" do
      Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 503, %{}) end)

      start_supervised!(
        {Flags, store: {@store, @opts ++ @plug}, cache: AshFeatureFlags.Cache.ETS}
      )

      log =
        capture_log(fn ->
          assert %Evaluation{reason: :error, error: :provider_error, error_message: message} =
                   Flags.evaluate("any", targeting_key: "u")

          assert message =~ "HTTP 503"
          assert Flags.value("any", "default", targeting_key: "u") == "default"
          refute Flags.enabled?("any")
          assert Flags.evaluate_all(targeting_key: "u") == %{}
        end)

      assert log =~ "evaluate_all"

      # failures are not cached: once the provider recovers, evaluations work
      empty = @empty
      Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 200, empty) end)
      assert Flags.evaluate("any", targeting_key: "u").error == :flag_not_found
    end
  end

  test "HTTP.request never raises on a bad request option" do
    {:ok, config} = HTTP.validate([base_url: "https://x.example.com"] ++ @plug, [])

    assert {:error, %HTTP.Error{reason: :exception}} =
             HTTP.request(config, method: :get, url: "/", json: {:not, :encodable})
  end
end
