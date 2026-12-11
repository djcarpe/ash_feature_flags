if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshFeatureFlags.Plug.HTTP do
    @moduledoc false
    # Plug helpers shared by the snapshot, OFREP and SSE plugs: CORS, JSON
    # responses, reading the client context from the query string or body.

    import Plug.Conn

    alias AshFeatureFlags.Plug.Support

    @allow_headers "authorization, content-type, if-none-match, last-event-id, x-api-key, cache-control"
    @expose_headers "etag, cache-control, retry-after"

    @doc false
    # Adds CORS headers when enabled and the origin is allowed. Returns the conn.
    def cors(conn, %{cors: false}), do: conn

    def cors(conn, %{cors: cors}) do
      case get_req_header(conn, "origin") do
        [origin | _] ->
          case allowed_origin(cors, origin) do
            nil ->
              conn

            {allow, credentials?} ->
              conn
              |> put_resp_header("access-control-allow-origin", allow)
              |> put_resp_header("access-control-expose-headers", @expose_headers)
              |> then(
                &if(credentials?,
                  do: put_resp_header(&1, "access-control-allow-credentials", "true"),
                  else: &1
                )
              )
              |> then(&if(allow == "*", do: &1, else: vary(&1, "origin")))
          end

        [] ->
          conn
      end
    end

    defp allowed_origin(true, _origin), do: {"*", false}
    defp allowed_origin("*", _origin), do: {"*", false}

    defp allowed_origin(origins, origin) when is_list(origins),
      do: if(origin in origins, do: {origin, true})

    defp allowed_origin(fun, origin) when is_function(fun, 1),
      do: if(fun.(origin) == true, do: {origin, true})

    defp allowed_origin({m, f, a}, origin),
      do: if(apply(m, f, [origin | a]) == true, do: {origin, true})

    defp allowed_origin(_, _), do: nil

    defp vary(conn, value) do
      case get_resp_header(conn, "vary") do
        [] -> put_resp_header(conn, "vary", value)
        [existing | _] -> put_resp_header(conn, "vary", existing <> ", " <> value)
      end
    end

    @doc false
    # Answers a CORS preflight request.
    def preflight(conn, opts, methods) do
      conn = cors(conn, opts)

      if opts.cors != false and get_resp_header(conn, "access-control-allow-origin") != [] do
        conn
        |> put_resp_header("access-control-allow-methods", methods)
        |> put_resp_header("access-control-allow-headers", @allow_headers)
        |> put_resp_header("access-control-max-age", "600")
        |> send_resp(204, "")
        |> halt()
      else
        conn |> send_resp(405, "") |> halt()
      end
    end

    @doc false
    def json(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode_to_iodata!(body))
      |> halt()
    end

    @doc false
    def method_not_allowed(conn, allow) do
      conn
      |> put_resp_header("allow", allow)
      |> json(405, %{"errorDetails" => "method #{conn.method} not allowed"})
    end

    @doc false
    # Runs the authorize option; on failure sends 401/403 and halts.
    def authorize(conn, opts) do
      case Support.authorize(conn, opts) do
        :ok -> {:ok, conn}
        {:error, :unauthorized} -> {:halt, json(conn, 401, %{"errorDetails" => "unauthorized"})}
        {:error, :forbidden} -> {:halt, json(conn, 403, %{"errorDetails" => "forbidden"})}
      end
    end

    @doc false
    # The JSON body as a map: `{:ok, map}` (an empty body is `%{}`) or
    # `{:error, :parse_error}`.
    def body(conn, opts) do
      case conn.body_params do
        %Plug.Conn.Unfetched{} -> read_json_body(conn, opts)
        %{"_json" => _} -> {:error, :parse_error, conn}
        %{} = params -> {:ok, params, conn}
      end
    end

    defp read_json_body(conn, opts) do
      case read_body(conn, length: opts.max_body_length) do
        {:ok, "", conn} ->
          {:ok, %{}, conn}

        {:ok, body, conn} ->
          case Jason.decode(body) do
            {:ok, %{} = map} -> {:ok, map, conn}
            _ -> {:error, :parse_error, conn}
          end

        {:more, _, conn} ->
          {:error, :parse_error, conn}

        {:error, _} ->
          {:error, :parse_error, conn}
      end
    end

    @doc false
    # The client context sent in the query string: `context` (a JSON object)
    # and/or `targetingKey`. Returns `{:ok, map}` or `{:error, :parse_error}`.
    def query_context(conn) do
      conn = fetch_query_params(conn)
      params = conn.query_params

      with {:ok, context} <- decode_context_param(params["context"]) do
        context =
          case params["targetingKey"] || params["targeting_key"] do
            key when is_binary(key) and key != "" -> Map.put(context, "targetingKey", key)
            _ -> context
          end

        {:ok, context, conn}
      end
    end

    defp decode_context_param(nil), do: {:ok, %{}}
    defp decode_context_param(""), do: {:ok, %{}}
    defp decode_context_param(%{} = map), do: {:ok, map}

    defp decode_context_param(json) when is_binary(json) do
      case Jason.decode(json) do
        {:ok, %{} = map} -> {:ok, map}
        _ -> {:error, :parse_error}
      end
    end

    defp decode_context_param(_), do: {:error, :parse_error}
  end
end
