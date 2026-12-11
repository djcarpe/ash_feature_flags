defmodule AshFeatureFlags.Store.PollerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshFeatureFlags.{Evaluation, Event}
  alias AshFeatureFlags.Store.{Ofrep, Poller}
  alias AshFeatureFlags.Test.Providers

  @stub __MODULE__.Stub

  defmodule Flags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  defmodule CustomFlags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  defp bulk(flags) do
    %{
      "flags" =>
        Enum.map(flags, fn {key, value} ->
          %{"key" => key, "value" => value, "reason" => "STATIC", "variant" => to_string(value)}
        end)
    }
  end

  defp respond(flags, etag \\ nil) do
    fn conn, info ->
      cond do
        etag && info.headers["if-none-match"] == etag -> Plug.Conn.send_resp(conn, 304, "")
        etag -> Providers.json(conn, 200, bulk(flags), [{"etag", etag}])
        true -> Providers.json(conn, 200, bulk(flags))
      end
    end
  end

  defp start_flags(interval, extra \\ []) do
    store =
      {Ofrep,
       [
         base_url: "http://flagd.local",
         poll_interval: interval,
         req_options: [plug: {Req.Test, @stub}]
       ] ++ extra}

    start_supervised!({Flags, store: store, cache: AshFeatureFlags.Cache.ETS})
    # the first poll records the baseline
    assert Poller.poll_now(Flags) == 1
    Providers.count_requests(@stub)
  end

  test "diff/2 computes created, updated and deleted keys" do
    assert Poller.diff(%{"a" => 1, "b" => 2, "c" => 3}, %{"a" => 1, "b" => 20, "d" => 4}) ==
             [{:updated, "b"}, {:deleted, "c"}, {:created, "d"}]

    assert Poller.diff(%{}, %{}) == []
  end

  test "fingerprints only change when the value, variant, error or version change" do
    a = %{
      "x" => %Evaluation{
        key: "x",
        value: true,
        variant: "on",
        reason: :static,
        metadata: %{"request" => 1}
      }
    }

    b = %{
      "x" => %Evaluation{
        key: "x",
        value: true,
        variant: "on",
        reason: :cached,
        metadata: %{"request" => 2}
      }
    }

    c = %{"x" => %Evaluation{key: "x", value: false, variant: "off", reason: :static}}
    assert Poller.fingerprints(a) == Poller.fingerprints(b)
    refute Poller.fingerprints(a) == Poller.fingerprints(c)
  end

  test "a provider change is detected on the interval and published as events" do
    agent =
      Providers.mutable_stub(@stub, respond(%{"theme" => "dark", "beta" => true, "old" => 1}))

    start_flags(20)
    Flags.subscribe()

    Providers.set_response(agent, respond(%{"theme" => "light", "beta" => true, "new" => "x"}))

    assert_receive {:ash_feature_flags, Flags,
                    %Event{type: :created, key: "new", origin: origin}},
                   2_000

    assert origin == node()
    assert_receive {:ash_feature_flags, Flags, %Event{type: :deleted, key: "old"}}, 2_000
    assert_receive {:ash_feature_flags, Flags, %Event{type: :updated, key: "theme"}}, 2_000
    refute_receive {:ash_feature_flags, Flags, %Event{key: "beta"}}, 100
  end

  test "the change invalidates cached remote evaluations of every tenant" do
    agent = Providers.mutable_stub(@stub, respond(%{"theme" => "dark"}))
    start_flags(60_000)

    assert Flags.value("theme", "none", targeting_key: "u1") == "dark"
    assert Flags.value("theme", "none", targeting_key: "u1", tenant: "acme") == "dark"
    assert Flags.value("theme", "none", targeting_key: "u1", tenant: "acme") == "dark"
    assert Providers.count_requests(@stub) == 2

    Providers.set_response(agent, respond(%{"theme" => "light"}))
    # still cached
    assert Flags.value("theme", "none", targeting_key: "u1", tenant: "acme") == "dark"

    Flags.subscribe(["theme"])
    Poller.poll_now(Flags)
    assert_receive {:ash_feature_flags, Flags, %Event{type: :updated, key: "theme", tenant: nil}}

    assert Flags.value("theme", "none", targeting_key: "u1", tenant: "acme") == "light"
    assert Flags.value("theme", "none", targeting_key: "u1") == "light"
  end

  test "sends the last ETag and treats 304 as unchanged" do
    agent = Providers.mutable_stub(@stub, respond(%{"a" => 1}, ~s("e1")))
    start_flags(60_000)
    Flags.subscribe()

    Poller.poll_now(Flags)
    assert_received {:provider_request, @stub, %{headers: %{"if-none-match" => ~s("e1")}}}
    refute_received {:ash_feature_flags, Flags, _}

    Providers.set_response(agent, respond(%{"a" => 2}, ~s("e2")))
    Poller.poll_now(Flags)
    assert_received {:ash_feature_flags, Flags, %Event{type: :updated, key: "a"}}

    Poller.poll_now(Flags)
    assert_received {:provider_request, @stub, %{headers: %{"if-none-match" => ~s("e2")}}}
    refute_received {:ash_feature_flags, Flags, _}
  end

  test "failures are logged once, keep the snapshot and do not crash the poller" do
    agent = Providers.mutable_stub(@stub, respond(%{"a" => 1}))
    start_flags(60_000)
    Flags.subscribe()
    [{pid, :ofrep}] = Registry.lookup(AshFeatureFlags.Registry, {Flags, Poller})

    Providers.set_response(agent, fn conn, _ -> Providers.json(conn, 500, %{}) end)

    log =
      capture_log(fn ->
        Poller.poll_now(Flags)
        Poller.poll_now(Flags)
      end)

    assert length(String.split(log, "poll failed")) == 2
    assert Process.alive?(pid)
    refute_received {:ash_feature_flags, Flags, _}

    Providers.set_response(agent, respond(%{"a" => 2}))
    capture_log(fn -> Poller.poll_now(Flags) end)
    assert_received {:ash_feature_flags, Flags, %Event{type: :updated, key: "a"}}
  end

  test "emits telemetry for every poll" do
    Providers.mutable_stub(@stub, respond(%{"a" => 1}))
    start_flags(60_000)
    ref = :telemetry_test.attach_event_handlers(self(), [[:ash_feature_flags, :poller, :poll]])

    Poller.poll_now(Flags)

    assert_received {[:ash_feature_flags, :poller, :poll], ^ref, %{changes: 0},
                     %{instance: Flags, source: :ofrep, result: :ok}}
  end

  test "a hand-written poller with a custom fetch function" do
    start_supervised!(
      {CustomFlags, store: {AshFeatureFlags.Store.Memory, flags: [%{key: "a", enabled: true}]}}
    )

    {:ok, source} = Agent.start_link(fn -> %{"a" => 1} end)

    start_supervised!(
      {Poller,
       instance: CustomFlags,
       interval: 10,
       source: :custom,
       fetch: fn meta ->
         {:ok, Agent.get(source, & &1), Map.update(meta, :polls, 1, &(&1 + 1))}
       end}
    )

    Poller.poll_now(CustomFlags)
    CustomFlags.subscribe(["a"])
    Agent.update(source, &Map.put(&1, "a", 2))
    assert_receive {:ash_feature_flags, CustomFlags, %Event{type: :updated, key: "a"}}, 2_000
  end
end
