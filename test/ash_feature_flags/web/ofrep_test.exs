defmodule AshFeatureFlags.Web.OFREPTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias AshFeatureFlags.Flag
  alias AshFeatureFlags.Plug.OFREP
  alias AshFeatureFlags.Test.{WebFixtures, WebFlags}

  @single "/ofrep/v1/evaluate/flags/"
  @bulk "/ofrep/v1/evaluate/flags"

  setup do
    WebFixtures.start_flags()
    :ok
  end

  defp post_json(path, body, opts \\ [], headers \\ []) do
    conn =
      conn(:post, path, if(is_binary(body), do: body, else: Jason.encode!(body)))
      |> put_req_header("content-type", "application/json")

    conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    OFREP.call(conn, OFREP.init(Keyword.merge([instance: WebFlags, actor: :user], opts)))
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)

  describe "single flag evaluation" do
    test "200 with key, value, reason, variant and metadata" do
      conn = post_json(@single <> "new_checkout", %{context: %{targetingKey: "u1"}})
      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["private, no-cache"]

      assert body(conn) == %{
               "key" => "new_checkout",
               "value" => true,
               "reason" => "STATIC",
               "variant" => "on",
               "metadata" => %{"version" => 1}
             }
    end

    test "targeting with the request context" do
      conn = post_json(@single <> "theme", %{context: %{targetingKey: "u1", country: "NL"}})

      assert body(conn) == %{
               "key" => "theme",
               "value" => "neo",
               "reason" => "TARGETING_MATCH",
               "variant" => "neo",
               "metadata" => %{"version" => 1, "ruleId" => "beta"}
             }

      conn = post_json(@single <> "theme", %{context: %{targetingKey: "u1", country: "DE"}})

      assert %{"value" => "classic", "reason" => "STATIC", "metadata" => %{"reason" => "DEFAULT"}} =
               body(conn)
    end

    test "object values and disabled flags" do
      assert %{"value" => %{"max" => 10}} = body(post_json(@single <> "limits", %{context: %{}}))

      assert %{"value" => false, "reason" => "DISABLED", "variant" => "off"} =
               body(post_json(@single <> "dark_mode", %{context: %{}}))
    end

    test "404 FLAG_NOT_FOUND for unknown and hidden flags" do
      conn = post_json(@single <> "nope", %{context: %{}})
      assert conn.status == 404
      assert %{"key" => "nope", "errorCode" => "FLAG_NOT_FOUND", "errorDetails" => _} = body(conn)

      conn = post_json(@single <> "theme", %{context: %{}}, filter: ["new_checkout"])
      assert conn.status == 404
    end

    test "400 PARSE_ERROR for a body that is not JSON" do
      conn = post_json(@single <> "theme", "{not json")
      assert conn.status == 400
      assert %{"key" => "theme", "errorCode" => "PARSE_ERROR"} = body(conn)
    end

    test "400 INVALID_CONTEXT when the context is not an object" do
      conn = post_json(@single <> "theme", %{context: [1, 2]})
      assert conn.status == 400
      assert %{"key" => "theme", "errorCode" => "INVALID_CONTEXT"} = body(conn)
    end

    test "400 TARGETING_KEY_MISSING when required" do
      conn = post_json(@single <> "theme", %{context: %{}}, require_targeting_key: true)
      assert conn.status == 400
      assert %{"errorCode" => "TARGETING_KEY_MISSING"} = body(conn)

      conn =
        post_json(@single <> "theme", %{context: %{targetingKey: "x"}},
          require_targeting_key: true
        )

      assert conn.status == 200
    end

    test "400 TYPE_MISMATCH when a variant's value does not match the flag's kind" do
      bad = %Flag{
        key: "broken",
        kind: :boolean,
        enabled: true,
        variants: %{"on" => "yes", "off" => false}
      }

      AshFeatureFlags.Testing.override(WebFlags, "broken", bad)

      conn = post_json(@single <> "broken", %{context: %{}})
      assert conn.status == 400

      assert %{"key" => "broken", "errorCode" => "TYPE_MISMATCH", "errorDetails" => details} =
               body(conn)

      assert details =~ "not a boolean"
    end

    test "401 and 403 from the authorize option" do
      assert post_json(@single <> "theme", %{context: %{}},
               authorize: fn _ -> {:error, :unauthorized} end
             ).status == 401

      assert post_json(@single <> "theme", %{context: %{}},
               authorize: fn _ -> {:error, :forbidden} end
             ).status == 403
    end

    test "only POST is allowed; other paths pass through" do
      conn = conn(:get, @single <> "theme") |> OFREP.call(OFREP.init(instance: WebFlags))
      assert conn.status == 405

      conn = conn(:post, "/other") |> OFREP.call(OFREP.init(instance: WebFlags))
      refute conn.halted
      assert conn.status == nil
    end
  end

  describe "bulk evaluation" do
    test "200 with every flag, an ETag and Cache-Control" do
      conn = post_json(@bulk, %{context: %{targetingKey: "u1", country: "NL"}})
      assert conn.status == 200
      assert [etag] = get_resp_header(conn, "etag")
      assert get_resp_header(conn, "cache-control") == ["private, no-cache"]

      %{"flags" => flags, "metadata" => %{}} = body(conn)
      assert Enum.map(flags, & &1["key"]) == ~w(admin_panel dark_mode limits new_checkout theme)

      assert Enum.find(flags, &(&1["key"] == "theme")) |> Map.take(["value", "reason", "variant"]) ==
               %{"value" => "neo", "reason" => "TARGETING_MATCH", "variant" => "neo"}

      conn =
        post_json(@bulk, %{context: %{targetingKey: "u1", country: "NL"}}, [], [
          {"if-none-match", etag}
        ])

      assert conn.status == 304
      assert conn.resp_body == ""

      # another context gives another representation
      conn =
        post_json(@bulk, %{context: %{targetingKey: "u1", country: "DE"}}, [], [
          {"if-none-match", etag}
        ])

      assert conn.status == 200
    end

    test "the ETag changes when a flag changes" do
      etag = post_json(@bulk, %{context: %{}}) |> get_resp_header("etag") |> hd()
      {:ok, _} = WebFlags.put_flag(%{key: "new_checkout", enabled: false})
      conn = post_json(@bulk, %{context: %{}}, [], [{"if-none-match", etag}])
      assert conn.status == 200
      assert Enum.find(body(conn)["flags"], &(&1["key"] == "new_checkout"))["value"] == false
    end

    test "failed evaluations are failure items" do
      bad = %Flag{
        key: "broken",
        kind: :boolean,
        enabled: true,
        variants: %{"on" => "yes", "off" => false}
      }

      AshFeatureFlags.Testing.override(WebFlags, "broken", bad)

      flags = body(post_json(@bulk, %{context: %{}}))["flags"]

      assert %{"key" => "broken", "errorCode" => "TYPE_MISMATCH", "errorDetails" => _} =
               item = Enum.find(flags, &(&1["key"] == "broken"))

      refute Map.has_key?(item, "value")
    end

    test "400 for a malformed body or context" do
      conn = post_json(@bulk, "nope")
      assert conn.status == 400

      assert body(conn) == %{
               "errorCode" => "PARSE_ERROR",
               "errorDetails" => "the request body is not a JSON object"
             }

      conn = post_json(@bulk, %{context: "x"})
      assert conn.status == 400
      assert %{"errorCode" => "INVALID_CONTEXT"} = body(conn)
    end

    test "announces an OFREP event stream when configured" do
      conn = post_json(@bulk, %{context: %{}}, event_stream: "sse")

      assert body(conn)["eventStreams"] == [
               %{
                 "type" => "sse",
                 "endpoint" => %{"requestUri" => "/sse?format=ofrep"},
                 "inactivityDelaySec" => 120
               }
             ]
    end

    test "a body already parsed by Plug.Parsers is used" do
      conn =
        conn(:post, @bulk, Jason.encode!(%{context: %{country: "NL"}}))
        |> put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
        |> OFREP.call(OFREP.init(instance: WebFlags))

      assert Enum.find(body(conn)["flags"], &(&1["key"] == "theme"))["value"] == "neo"
    end

    test "CORS exposes the ETag header" do
      conn = post_json(@bulk, %{context: %{}}, [cors: true], [{"origin", "https://x.example"}])
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert hd(get_resp_header(conn, "access-control-expose-headers")) =~ "etag"
    end
  end

  describe "AshFeatureFlags.Plug" do
    defp mounted(method, path, body \\ nil, opts \\ []) do
      conn = conn(method, path, body && Jason.encode!(body))
      conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn
      conn = %{conn | script_name: ["flags"]}

      AshFeatureFlags.Plug.call(
        conn,
        AshFeatureFlags.Plug.init(Keyword.merge([instance: WebFlags], opts))
      )
    end

    test "routes snapshot and OFREP, 404 otherwise" do
      assert mounted(:get, "/").status == 200
      assert mounted(:get, "/snapshot").status == 200
      assert mounted(:post, @single <> "theme", %{context: %{}}).status == 200

      bulk = mounted(:post, @bulk, %{context: %{}})

      assert body(bulk)["eventStreams"] == [
               %{
                 "type" => "sse",
                 "endpoint" => %{"requestUri" => "/flags/sse?format=ofrep"},
                 "inactivityDelaySec" => 120
               }
             ]

      assert mounted(:get, "/unknown").status == 404
      assert mounted(:get, "/", nil, snapshot: false).status == 404

      refute Map.has_key?(
               body(mounted(:post, @bulk, %{context: %{}}, sse: false)),
               "eventStreams"
             )
    end
  end
end
