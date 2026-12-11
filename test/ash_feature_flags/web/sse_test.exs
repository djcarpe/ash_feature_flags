defmodule AshFeatureFlags.Web.SSETest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.Plug.SSE
  alias AshFeatureFlags.Test.{WebFixtures, WebFlags}
  alias AshFeatureFlags.Test.WebSSEClient, as: Client

  setup do
    WebFixtures.start_flags()
    :ok
  end

  defp context_query(map), do: "context=" <> URI.encode_www_form(Jason.encode!(map))

  test "sends retry and the snapshot, then only the evaluations that changed for this connection" do
    url = Client.start_server(AshFeatureFlags.Test.WebRouter)
    stream = Client.open(url <> "/flags/sse?" <> context_query(%{"country" => "DE"}))

    assert stream.headers["content-type"] =~ "text/event-stream"
    assert stream.headers["cache-control"] == "no-cache, no-transform"

    {retry, stream} = Client.next(stream)
    assert retry == %{"retry" => "200"}

    {snapshot, stream} = Client.next_event(stream)
    assert snapshot["event"] == "flags"
    assert %{"flags" => flags, "etag" => etag} = snapshot["data"]
    assert snapshot["id"] == String.trim(etag, "\"")
    refute Map.has_key?(snapshot["data"], "reset")
    assert flags["theme"]["value"] == "classic"
    assert flags["new_checkout"]["value"] == true

    # a change that affects this connection
    {:ok, _} = WebFlags.put_flag(%{key: "new_checkout", enabled: false})
    {changed, stream} = Client.next_event(stream)
    assert changed["event"] == "flag_changed"

    assert %{"flags" => %{"new_checkout" => nc}, "removed" => [], "etag" => new_etag} =
             changed["data"]

    assert map_size(changed["data"]["flags"]) == 1
    assert nc["value"] == false
    assert nc["reason"] == "DISABLED"
    assert changed["id"] == String.trim(new_etag, "\"")
    refute new_etag == etag

    # a change to the NL rule does not change anything for a DE client
    {:ok, _} =
      WebFlags.put_flag(%{
        key: "theme",
        rules: [
          %{
            id: "beta",
            conditions: [%{attribute: "country", operator: "eq", values: ["BE"]}],
            variant: "neo"
          }
        ]
      })

    # ... but bumps the version, which is part of the evaluation
    {versioned, stream} = Client.next_event(stream)
    assert versioned["data"]["flags"]["theme"]["version"] == 2
    assert versioned["data"]["flags"]["theme"]["value"] == "classic"

    # created and deleted flags
    {:ok, _} = WebFlags.put_flag(%{key: "brand_new", enabled: true})
    {created, stream} = Client.next_event(stream)
    assert created["data"]["flags"]["brand_new"]["value"] == true

    :ok = WebFlags.delete_flag("brand_new")
    {deleted, stream} = Client.next_event(stream)

    assert deleted["data"] == %{
             "flags" => %{},
             "removed" => ["brand_new"],
             "etag" => deleted["data"]["etag"]
           }

    # the stream's id matches the snapshot endpoint's ETag for the same context
    response =
      Req.get!(url <> "/flags/snapshot?" <> context_query(%{"country" => "DE"}), retry: false)

    assert Req.Response.get_header(response, "etag") == [deleted["data"]["etag"]]
    Client.close(stream)
  end

  test "changes that do not affect the connection's evaluations send nothing" do
    url = Client.start_server({SSE, instance: WebFlags, heartbeat: 60_000})
    stream = Client.open(url <> "/?keys=theme")
    {_retry, stream} = Client.next(stream)
    {snapshot, stream} = Client.next_event(stream)
    assert Map.keys(snapshot["data"]["flags"]) == ["theme"]

    {:ok, _} = WebFlags.put_flag(%{key: "new_checkout", enabled: false})
    stream = Client.refute_event(stream, 200)

    {:ok, _} = WebFlags.put_flag(%{key: "theme", enabled: false})
    {event, _stream} = Client.next_event(stream)
    assert event["data"]["flags"]["theme"]["reason"] == "DISABLED"
  end

  test "a change through the Ash resource reaches the stream as a diff" do
    start_supervised!(AshFeatureFlags.Test.Flags)
    key = "sse_ash_#{System.unique_integer([:positive])}"

    record =
      AshFeatureFlags.Test.Flag
      |> Ash.Changeset.for_create(:create, %{key: key, enabled: false})
      |> Ash.create!()

    url = Client.start_server({SSE, instance: AshFeatureFlags.Test.Flags, filter: [key]})
    stream = Client.open(url <> "/")
    {_retry, stream} = Client.next(stream)
    {snapshot, stream} = Client.next_event(stream)

    assert snapshot["data"]["flags"] == %{
             key => %{
               "key" => key,
               "value" => false,
               "variant" => "off",
               "reason" => "DISABLED",
               "version" => 1
             }
           }

    record |> Ash.Changeset.for_update(:enable, %{}) |> Ash.update!()

    {event, stream} = Client.next_event(stream)
    assert event["event"] == "flag_changed"

    assert event["data"]["flags"] == %{
             key => %{
               "key" => key,
               "value" => true,
               "variant" => "on",
               "reason" => "STATIC",
               "version" => 2
             }
           }

    Ash.get!(AshFeatureFlags.Test.Flag, record.id) |> Ash.destroy!()
    {event, _stream} = Client.next_event(stream)
    assert event["data"]["removed"] == [key]
  end

  test "Last-Event-ID gets a fresh snapshot marked as a reset" do
    url = Client.start_server(AshFeatureFlags.Test.WebRouter)
    stream = Client.open(url <> "/flags/sse", [{"last-event-id", "stale-id"}])
    {_retry, stream} = Client.next(stream)
    {snapshot, _} = Client.next_event(stream)
    assert snapshot["event"] == "flags"
    assert snapshot["data"]["reset"] == true
    assert map_size(snapshot["data"]["flags"]) == 5
  end

  test "the actor comes from the conn" do
    url = Client.start_server(AshFeatureFlags.Test.WebRouter)
    stream = Client.open(url <> "/flags/sse", [{"x-user-id", "7"}, {"x-admin", "true"}])
    {_retry, stream} = Client.next(stream)
    {snapshot, _} = Client.next_event(stream)
    assert snapshot["data"]["flags"]["admin_panel"]["value"] == true
  end

  test "heartbeats keep the connection alive" do
    url = Client.start_server({SSE, instance: WebFlags, heartbeat: 50})
    stream = Client.open(url <> "/")
    {_retry, stream} = Client.next(stream)
    {_snapshot, stream} = Client.next_event(stream)
    assert {%{comment: "ping"}, stream} = Client.next(stream)
    assert {%{comment: "ping"}, _} = Client.next(stream)
  end

  test "close_all/1 ends every stream of the instance and unsubscribes it" do
    url = Client.start_server({SSE, instance: WebFlags})
    stream = Client.open(url <> "/")
    {_retry, stream} = Client.next(stream)
    {_snapshot, stream} = Client.next_event(stream)

    [{pid, _}] = Registry.lookup(AshFeatureFlags.Registry, {SSE, WebFlags})

    assert Registry.lookup(AshFeatureFlags.Registry, {WebFlags, :all})
           |> Enum.any?(&(elem(&1, 0) == pid))

    :ok = SSE.close_all(WebFlags)
    assert {:end, _} = Client.next(stream)

    # the handler process keeps serving the connection, but no longer receives events
    assert Registry.lookup(AshFeatureFlags.Registry, {SSE, WebFlags}) == []

    refute Registry.lookup(AshFeatureFlags.Registry, {WebFlags, :all})
           |> Enum.any?(&(elem(&1, 0) == pid))
  end

  test "max_duration ends the stream" do
    url = Client.start_server({SSE, instance: WebFlags, max_duration: 100, heartbeat: 60_000})
    stream = Client.open(url <> "/")
    {_retry, stream} = Client.next(stream)
    {_snapshot, stream} = Client.next_event(stream)
    assert {:end, _} = Client.next(stream, 2_000)
  end

  test "a client that goes away is detected on the next write" do
    url = Client.start_server({SSE, instance: WebFlags, heartbeat: 30})
    stream = Client.open(url <> "/")
    {_retry, stream} = Client.next(stream)
    {_snapshot, stream} = Client.next_event(stream)
    [{pid, _}] = Registry.lookup(AshFeatureFlags.Registry, {SSE, WebFlags})
    ref = Process.monitor(pid)
    Client.close(stream)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
  end

  test "OFREP mode sends refetchEvaluation messages" do
    url = Client.start_server(AshFeatureFlags.Test.WebRouter)
    stream = Client.open(url <> "/flags/sse?format=ofrep")
    {retry, stream} = Client.next(stream)
    assert retry == %{"retry" => "200"}

    {:ok, _} = WebFlags.put_flag(%{key: "dark_mode", enabled: true})
    {message, _} = Client.next_event(stream)
    refute Map.has_key?(message, "event")

    assert %{"type" => "refetchEvaluation", "etag" => etag, "lastModified" => last} =
             message["data"]

    assert message["id"] == etag
    assert is_integer(last)
  end

  test "rejects a malformed context and other methods" do
    url = Client.start_server({SSE, instance: WebFlags})
    response = Req.get!(url <> "/?context=nope", retry: false)
    assert response.status == 400
    assert response.body["errorCode"] == "PARSE_ERROR"

    assert Req.post!(url <> "/", json: %{}, retry: false).status == 405
  end
end
