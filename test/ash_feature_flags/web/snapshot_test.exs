defmodule AshFeatureFlags.Web.SnapshotTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias AshFeatureFlags.Plug.{Snapshot, Support}
  alias AshFeatureFlags.Test.{WebFixtures, WebFlags}

  setup do
    WebFixtures.start_flags()
    :ok
  end

  defp call(conn, opts \\ []) do
    Snapshot.call(conn, Snapshot.init(Keyword.merge([instance: WebFlags, actor: :user], opts)))
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)

  test "GET returns every evaluation with a strong ETag" do
    conn = conn(:get, "/") |> call()

    assert conn.status == 200
    assert [etag] = get_resp_header(conn, "etag")
    assert etag =~ ~r/^"[A-Za-z0-9_-]+"$/
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
    assert ["application/json" <> _] = get_resp_header(conn, "content-type")

    %{"flags" => flags, "etag" => ^etag} = body(conn)
    assert Map.keys(flags) |> Enum.sort() == ~w(admin_panel dark_mode limits new_checkout theme)

    assert flags["new_checkout"] == %{
             "key" => "new_checkout",
             "value" => true,
             "variant" => "on",
             "reason" => "STATIC",
             "version" => 1
           }

    assert flags["dark_mode"]["reason"] == "DISABLED"
    assert flags["dark_mode"]["value"] == false
    assert flags["limits"]["value"] == %{"max" => 10}
    assert flags["theme"]["value"] == "classic"
    assert flags["theme"]["reason"] == "DEFAULT"
  end

  test "If-None-Match with the current ETag answers 304 without a body" do
    etag = conn(:get, "/") |> call() |> get_resp_header("etag") |> hd()

    conn = conn(:get, "/") |> put_req_header("if-none-match", etag) |> call()
    assert conn.status == 304
    assert conn.resp_body == ""
    assert get_resp_header(conn, "etag") == [etag]

    # weak and list forms match too (RFC 9110 weak comparison)
    conn = conn(:get, "/") |> put_req_header("if-none-match", ~s("other", W/#{etag})) |> call()
    assert conn.status == 304

    conn = conn(:get, "/") |> put_req_header("if-none-match", ~s("stale")) |> call()
    assert conn.status == 200
  end

  test "the ETag changes when an evaluation changes" do
    etag = conn(:get, "/") |> call() |> get_resp_header("etag") |> hd()
    {:ok, _} = WebFlags.put_flag(%{key: "dark_mode", enabled: true})

    conn = conn(:get, "/") |> put_req_header("if-none-match", etag) |> call()
    assert conn.status == 200
    assert [new_etag] = get_resp_header(conn, "etag")
    refute new_etag == etag
    assert body(conn)["flags"]["dark_mode"]["value"] == true
  end

  test "client context from the query string and from a POST body" do
    context = Jason.encode!(%{"country" => "NL", "targetingKey" => "u1"})
    conn = conn(:get, "/?context=#{URI.encode_www_form(context)}") |> call()

    assert body(conn)["flags"]["theme"] |> Map.take(["value", "reason", "ruleId"]) ==
             %{"value" => "neo", "reason" => "TARGETING_MATCH", "ruleId" => "beta"}

    conn =
      conn(:post, "/", Jason.encode!(%{"context" => %{"country" => "NL"}}))
      |> put_req_header("content-type", "application/json")
      |> call()

    assert body(conn)["flags"]["theme"]["value"] == "neo"
  end

  test "client context is ignored with client_context: false" do
    conn =
      conn(:get, "/?context=#{URI.encode_www_form(~s({"country":"NL"}))}")
      |> call(client_context: false)

    assert body(conn)["flags"]["theme"]["value"] == "classic"
  end

  test "the actor comes from the configured resolver" do
    conn = conn(:get, "/") |> assign(:user, %{id: "1", admin: true}) |> call()
    assert body(conn)["flags"]["admin_panel"]["value"] == true

    conn = conn(:get, "/") |> assign(:user, %{id: "1", admin: false}) |> call()
    assert body(conn)["flags"]["admin_panel"]["value"] == false

    conn =
      conn(:get, "/")
      |> assign(:me, %{id: "2", admin: true})
      |> call(actor: fn conn -> conn.assigns.me end)

    assert body(conn)["flags"]["admin_panel"]["value"] == true
  end

  test "the context option adjusts the context" do
    add_country = fn conn, ctx ->
      [
        attributes: %{"country" => conn |> get_req_header("x-country") |> List.first()},
        targeting_key: ctx.targeting_key
      ]
    end

    conn = conn(:get, "/") |> put_req_header("x-country", "NL") |> call(context: add_country)
    assert body(conn)["flags"]["theme"]["value"] == "neo"
  end

  test "keys and filter restrict the flags" do
    conn = conn(:get, "/?keys=theme,limits") |> call()
    assert body(conn)["flags"] |> Map.keys() |> Enum.sort() == ["limits", "theme"]

    conn = conn(:get, "/") |> call(filter: ["new_checkout"])
    assert body(conn)["flags"] |> Map.keys() == ["new_checkout"]

    conn = conn(:get, "/") |> call(filter: &String.starts_with?(&1, "dark"))
    assert body(conn)["flags"] |> Map.keys() == ["dark_mode"]
  end

  test "errors: malformed context, method, authorization" do
    conn = conn(:get, "/?context=notjson") |> call()
    assert conn.status == 400
    assert body(conn)["errorCode"] == "PARSE_ERROR"

    conn = conn(:post, "/", "{") |> put_req_header("content-type", "application/json") |> call()
    assert conn.status == 400

    conn = conn(:delete, "/") |> call()
    assert conn.status == 405
    assert get_resp_header(conn, "allow") == ["GET, HEAD, POST, OPTIONS"]

    conn = conn(:get, "/") |> call(authorize: fn _ -> {:error, :unauthorized} end)
    assert conn.status == 401

    conn = conn(:get, "/") |> call(authorize: fn _ -> false end)
    assert conn.status == 403
  end

  test "CORS headers and preflight" do
    conn = conn(:get, "/") |> put_req_header("origin", "https://a.example") |> call(cors: true)
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    assert [expose] = get_resp_header(conn, "access-control-expose-headers")
    assert expose =~ "etag"

    conn =
      conn(:options, "/")
      |> put_req_header("origin", "https://a.example")
      |> call(cors: ["https://a.example"])

    assert conn.status == 204
    assert get_resp_header(conn, "access-control-allow-origin") == ["https://a.example"]
    assert get_resp_header(conn, "access-control-allow-credentials") == ["true"]
    assert [methods] = get_resp_header(conn, "access-control-allow-methods")
    assert methods =~ "GET"

    conn =
      conn(:get, "/")
      |> put_req_header("origin", "https://evil.example")
      |> call(cors: ["https://a.example"])

    assert get_resp_header(conn, "access-control-allow-origin") == []

    conn = conn(:get, "/") |> put_req_header("origin", "https://a.example") |> call()
    assert get_resp_header(conn, "access-control-allow-origin") == []
  end

  test "test overrides of the calling process apply" do
    AshFeatureFlags.Testing.override(WebFlags, :new_checkout, false)
    conn = conn(:get, "/") |> call()
    assert body(conn)["flags"]["new_checkout"]["value"] == false
  end

  describe "Support" do
    test "client targeting keys fall back to the actor's key unless configured otherwise" do
      opts = Support.init!(instance: WebFlags, actor: :user)
      conn = conn(:get, "/") |> assign(:user, %{id: "actor-1"})

      assert Support.context(conn, opts, %{"targetingKey" => "client"}).targeting_key == "actor-1"

      assert Support.context(conn(:get, "/"), opts, %{"targetingKey" => "client"}).targeting_key ==
               "client"

      opts = Support.init!(instance: WebFlags, actor: :user, client_targeting_key: :override)
      assert Support.context(conn, opts, %{"targetingKey" => "client"}).targeting_key == "client"

      opts = Support.init!(instance: WebFlags, actor: :user, client_targeting_key: :ignore)

      assert Support.context(conn(:get, "/"), opts, %{"targetingKey" => "client"}).targeting_key ==
               nil
    end

    test "the default actor and tenant come from Ash.PlugHelpers or assigns" do
      opts = Support.init!(instance: WebFlags)

      conn =
        conn(:get, "/")
        |> Ash.PlugHelpers.set_actor(%{id: "a"})
        |> Ash.PlugHelpers.set_tenant("acme")

      ctx = Support.context(conn, opts)
      assert ctx.actor == %{id: "a"}
      assert ctx.tenant == "acme"

      assert Support.context(assign(conn(:get, "/"), :current_user, %{id: "b"}), opts).actor == %{
               id: "b"
             }
    end

    test "diff and etags" do
      old = %{"a" => %{"value" => 1}, "b" => %{"value" => 2}}
      new = %{"a" => %{"value" => 1}, "b" => %{"value" => 3}, "c" => %{"value" => 4}}
      assert Support.diff(old, new) == {%{"b" => %{"value" => 3}, "c" => %{"value" => 4}}, []}
      assert Support.diff(new, old) == {%{"b" => %{"value" => 2}}, ["c"]}

      assert Support.etag(%{"a" => 1, "b" => 2}) == Support.etag(%{"b" => 2, "a" => 1})
      refute Support.etag(%{"a" => 1}) == Support.etag(%{"a" => 2})
      assert Support.etag_matches?("*", ~s("x"))
      refute Support.etag_matches?(nil, ~s("x"))
    end
  end
end
