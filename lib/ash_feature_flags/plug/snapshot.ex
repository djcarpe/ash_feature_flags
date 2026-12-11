if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshFeatureFlags.Plug.Snapshot do
    @moduledoc """
    Serves every flag evaluated for the request's context as JSON, with a
    strong `ETag` and `304 Not Modified` for conditional requests. Useful as
    the initial state of a page, for long-poll fallbacks and for clients that
    cannot keep a stream open.

        # Phoenix router
        forward "/feature-flags/snapshot", AshFeatureFlags.Plug.Snapshot,
          instance: MyApp.Flags,
          actor: :current_user

    `GET` reads the client context from the query string (`context` as a JSON
    object and/or `targetingKey`), `POST` from a JSON body
    `{"context": {"targetingKey": "user-1", "country": "NL"}}`. `keys=a,b`
    restricts the response to some flags.

    Response:

        HTTP/1.1 200 OK
        etag: "Yp0kzZ0h0Hn8m2r8nN4vXy3x"
        cache-control: private, no-cache

        {"etag": "\\"Yp0kzZ0h0Hn8m2r8nN4vXy3x\\"",
         "flags": {"new_checkout": {"key": "new_checkout", "value": true, "variant": "on",
                                    "reason": "STATIC", "version": 3}}}

    A request with `If-None-Match` equal to the current ETag gets `304` with
    no body. Accepts every option of `AshFeatureFlags.Plug.Support`
    (`:instance`, `:actor`, `:tenant`, `:context`, `:filter`, `:authorize`,
    `:cors`, `:cache_control`, ...).
    """

    @behaviour Plug

    import Plug.Conn

    alias AshFeatureFlags.Plug.{HTTP, Support}

    @impl Plug
    @spec init(keyword()) :: map()
    def init(opts), do: Support.init!(opts)

    @impl Plug
    @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
    def call(%Plug.Conn{method: "OPTIONS"} = conn, opts),
      do: HTTP.preflight(conn, opts, "GET, HEAD, POST, OPTIONS")

    def call(%Plug.Conn{method: method} = conn, opts) when method in ["GET", "HEAD", "POST"] do
      conn = HTTP.cors(conn, opts)

      with {:ok, conn} <- HTTP.authorize(conn, opts),
           {:ok, client, conn} <- client_context(conn, opts) do
        conn = fetch_query_params(conn)
        ctx = Support.context(conn, opts, client)
        keys = Support.parse_keys(conn.query_params["keys"])
        respond(conn, opts, Support.snapshot(opts, ctx, keys))
      else
        {:halt, conn} ->
          conn

        {:error, :parse_error, conn} ->
          HTTP.json(conn, 400, %{
            "errorCode" => "PARSE_ERROR",
            "errorDetails" => "the context is not a JSON object"
          })

        {:error, :parse_error} ->
          HTTP.json(conn, 400, %{
            "errorCode" => "PARSE_ERROR",
            "errorDetails" => "the context is not a JSON object"
          })
      end
    end

    def call(conn, _opts), do: HTTP.method_not_allowed(conn, "GET, HEAD, POST, OPTIONS")

    defp client_context(%Plug.Conn{method: "POST"} = conn, opts) do
      case HTTP.body(conn, opts) do
        {:ok, %{"context" => %{} = context}, conn} -> {:ok, context, conn}
        {:ok, %{"context" => nil}, conn} -> {:ok, %{}, conn}
        {:ok, %{"context" => _}, conn} -> {:error, :parse_error, conn}
        {:ok, %{}, conn} -> {:ok, %{}, conn}
        error -> error
      end
    end

    defp client_context(conn, _opts), do: HTTP.query_context(conn)

    @doc false
    def respond(conn, opts, %{flags: flags, etag: etag}) do
      conn =
        conn
        |> put_resp_header("etag", etag)
        |> put_resp_header("cache-control", opts.cache_control)

      # POST is a query here (as in OFREP), so it gets 304 like GET.
      if Support.etag_matches?(conn |> get_req_header("if-none-match") |> Enum.join(","), etag) do
        conn |> send_resp(304, "") |> halt()
      else
        HTTP.json(conn, 200, %{"flags" => flags, "etag" => etag})
      end
    end
  end
end
