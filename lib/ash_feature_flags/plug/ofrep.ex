if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshFeatureFlags.Plug.OFREP do
    @moduledoc """
    An [OpenFeature Remote Evaluation Protocol](https://github.com/open-feature/protocol)
    (OFREP, v0.4) server, so any OpenFeature SDK with an OFREP provider (web,
    mobile, server) evaluates flags of an Ash app.

        # Phoenix router: serves /ofrep/v1/evaluate/flags and /ofrep/v1/evaluate/flags/:key
        forward "/", AshFeatureFlags.Plug.OFREP, instance: MyApp.Flags, actor: :current_user

        // browser
        import { OpenFeature } from "@openfeature/web-sdk";
        import { OFREPWebProvider } from "@openfeature/ofrep-web-provider";
        OpenFeature.setProvider(new OFREPWebProvider({ baseUrl: "https://app.example.com", pollInterval: 30000 }));

    The plug answers the OFREP paths below its mount point (`path_info` must
    be `["ofrep", "v1", "evaluate", "flags" | _]`) and passes everything else
    through untouched, so it can be forwarded from `/`.

    ## Endpoints

      * `POST /ofrep/v1/evaluate/flags/{key}` with `{"context": {"targetingKey": "u1", ...}}`
        * `200` `{"key", "value", "reason", "variant", "metadata"}`
        * `404` `{"key", "errorCode": "FLAG_NOT_FOUND", "errorDetails"}`
        * `400` `{"key", "errorCode", "errorDetails"}` with `PARSE_ERROR`
          (body is not JSON), `INVALID_CONTEXT` (`context` is not an object),
          `TARGETING_KEY_MISSING` (with `require_targeting_key: true`),
          `TYPE_MISMATCH` (a variant's value does not match the flag's kind; an
          OpenFeature error code OFREP providers pass through) or `GENERAL`
        * `401`/`403` from the `:authorize` option, `500` `{"errorDetails"}`
          when the store fails
      * `POST /ofrep/v1/evaluate/flags` (bulk)
        * `200` `{"flags": [...], "metadata": {...}}` with an `ETag`; each item
          is a success (`key`, `value`, `reason`, `variant`, `metadata`) or a
          failure (`key`, `errorCode`, `errorDetails`)
        * `304` with no body when `If-None-Match` matches the current ETag
        * `400` `{"errorCode", "errorDetails"}`
        * with the `:event_stream` option, an `eventStreams` entry pointing at
          an `AshFeatureFlags.Plug.SSE` endpoint in OFREP mode: providers that
          support OFREP event streams re-fetch on `refetchEvaluation` messages
          instead of polling

    Responses carry `Cache-Control` (`:cache_control`, default
    `private, no-cache`), and with `:cors` the `ETag` header is exposed so
    browser providers can send `If-None-Match`.

    Reasons are mapped to the OFREP enum: `STATIC`, `TARGETING_MATCH`,
    `SPLIT`, `DISABLED`; the fallthrough of a flag with rules (`:default`) is
    reported as `STATIC` with `metadata.reason = "DEFAULT"`, anything else as
    `UNKNOWN`. Flag metadata carries `version` and, when a rule matched,
    `ruleId`.

    Accepts every option of `AshFeatureFlags.Plug.Support`.
    """

    @behaviour Plug

    import Plug.Conn

    alias AshFeatureFlags.{Evaluation, Instance}
    alias AshFeatureFlags.Plug.{HTTP, Support}

    @impl Plug
    @spec init(keyword()) :: map()
    def init(opts), do: Support.init!(opts)

    @impl Plug
    @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
    def call(%Plug.Conn{path_info: ["ofrep", "v1", "evaluate", "flags"]} = conn, opts),
      do: route(conn, opts, :bulk)

    def call(%Plug.Conn{path_info: ["ofrep", "v1", "evaluate", "flags", key]} = conn, opts),
      do: route(conn, opts, {:single, key})

    def call(conn, _opts), do: conn

    defp route(%Plug.Conn{method: "OPTIONS"} = conn, opts, _),
      do: HTTP.preflight(conn, opts, "POST, OPTIONS")

    defp route(%Plug.Conn{method: "POST"} = conn, opts, what) do
      conn = conn |> HTTP.cors(opts) |> put_resp_header("cache-control", opts.cache_control)

      case HTTP.authorize(conn, opts) do
        {:ok, conn} -> evaluate(conn, opts, what)
        {:halt, conn} -> conn
      end
    end

    defp route(conn, _opts, _), do: HTTP.method_not_allowed(conn, "POST, OPTIONS")

    defp evaluate(conn, opts, what) do
      key =
        case what do
          {:single, key} -> key
          :bulk -> nil
        end

      with {:ok, body, conn} <- HTTP.body(conn, opts),
           {:ok, client} <- request_context(body),
           ctx = Support.context(conn, opts, client),
           :ok <- check_targeting_key(ctx, opts) do
        case what do
          {:single, key} -> single(conn, opts, key, ctx)
          :bulk -> bulk(conn, opts, ctx)
        end
      else
        {:error, :parse_error, conn} ->
          failure(conn, key, "PARSE_ERROR", "the request body is not a JSON object")

        {:error, code, details} ->
          failure(conn, key, code, details)
      end
    end

    defp request_context(%{"context" => %{} = context}), do: {:ok, context}
    defp request_context(%{"context" => nil}), do: {:ok, %{}}

    defp request_context(%{"context" => _}),
      do: {:error, "INVALID_CONTEXT", "context must be a JSON object"}

    defp request_context(%{}), do: {:ok, %{}}

    defp check_targeting_key(%{targeting_key: nil}, %{require_targeting_key: true}),
      do: {:error, "TARGETING_KEY_MISSING", "the context has no targetingKey"}

    defp check_targeting_key(_, _), do: :ok

    defp failure(conn, nil, code, details),
      do: HTTP.json(conn, 400, %{"errorCode" => code, "errorDetails" => details})

    defp failure(conn, key, code, details),
      do: HTTP.json(conn, 400, %{"key" => key, "errorCode" => code, "errorDetails" => details})

    # -- single ------------------------------------------------------------------

    defp single(conn, opts, key, ctx) do
      case Support.evaluate(opts, key, ctx) do
        %Evaluation{error: nil} = e ->
          HTTP.json(conn, 200, success(e))

        %Evaluation{error: :flag_not_found} = e ->
          HTTP.json(conn, 404, %{
            "key" => key,
            "errorCode" => "FLAG_NOT_FOUND",
            "errorDetails" => details(e)
          })

        %Evaluation{error: :provider_error} = e ->
          HTTP.json(conn, 500, %{"errorDetails" => details(e)})

        %Evaluation{} = e ->
          HTTP.json(conn, 400, failure_item(e))
      end
    end

    # -- bulk ----------------------------------------------------------------------

    defp bulk(conn, opts, ctx) do
      evaluations = Support.evaluate_all(opts, ctx)

      if evaluations == %{} and store_failing?(opts, ctx) do
        HTTP.json(conn, 500, %{"errorDetails" => "the flag store is unavailable"})
      else
        flags =
          evaluations
          |> Map.values()
          |> Enum.sort_by(& &1.key)
          |> Enum.map(fn
            %Evaluation{error: nil} = e -> success(e)
            e -> failure_item(e)
          end)

        body =
          %{"flags" => flags, "metadata" => %{}}
          |> put_event_stream(conn, opts)

        etag = Support.etag(body)
        conn = put_resp_header(conn, "etag", etag)

        if Support.etag_matches?(conn |> get_req_header("if-none-match") |> Enum.join(","), etag) do
          conn |> send_resp(304, "") |> halt()
        else
          HTTP.json(conn, 200, body)
        end
      end
    end

    # An empty result is either "no flags" or a failing store (evaluate_all
    # logs and returns %{} on store errors). Tell them apart with a listing.
    defp store_failing?(opts, ctx) do
      rt = Instance.runtime!(opts.instance)

      if :list in rt.capabilities do
        match?({:error, _}, Instance.list_flags(opts.instance, ctx))
      else
        false
      end
    end

    defp put_event_stream(body, _conn, %{event_stream: nil}), do: body

    defp put_event_stream(body, conn, %{event_stream: path}) do
      path = if is_binary(path), do: path, else: "sse"
      base = conn.script_name |> Enum.map(&("/" <> &1)) |> Enum.join()
      uri = Path.join(["/", base, path]) <> "?format=ofrep"

      Map.put(body, "eventStreams", [
        %{"type" => "sse", "endpoint" => %{"requestUri" => uri}, "inactivityDelaySec" => 120}
      ])
    end

    # -- encoding ------------------------------------------------------------------

    @doc """
    The OFREP success body of an evaluation:
    `%{"key", "value", "reason", "variant", "metadata"}`.
    """
    @spec success(Evaluation.t()) :: map()
    def success(%Evaluation{} = e) do
      %{
        "key" => e.key,
        "value" => e.value,
        "reason" => reason(e.reason),
        "variant" => e.variant,
        "metadata" => metadata(e)
      }
    end

    @doc "The OFREP failure body of an evaluation: `%{\"key\", \"errorCode\", \"errorDetails\"}`."
    @spec failure_item(Evaluation.t()) :: map()
    def failure_item(%Evaluation{} = e) do
      %{"key" => e.key, "errorCode" => error_code(e.error), "errorDetails" => details(e)}
    end

    @doc "Maps an evaluation reason to the OFREP reason enum."
    @spec reason(atom()) :: String.t()
    def reason(:static), do: "STATIC"
    def reason(:default), do: "STATIC"
    def reason(:targeting_match), do: "TARGETING_MATCH"
    def reason(:split), do: "SPLIT"
    def reason(:disabled), do: "DISABLED"
    def reason(_), do: "UNKNOWN"

    defp error_code(:flag_not_found), do: "FLAG_NOT_FOUND"
    defp error_code(:type_mismatch), do: "TYPE_MISMATCH"
    defp error_code(:provider_error), do: "GENERAL"
    defp error_code(_), do: "GENERAL"

    defp details(%Evaluation{error_message: nil, error: error}),
      do: Support.error_code(error || :general)

    defp details(%Evaluation{error_message: message}), do: message

    defp metadata(%Evaluation{} = e) do
      %{}
      |> put_if("version", e.version)
      |> put_if("ruleId", e.rule_id)
      |> put_if("reason", if(e.reason == :default, do: "DEFAULT"))
    end

    defp put_if(map, _key, nil), do: map
    defp put_if(map, key, value), do: Map.put(map, key, value)
  end
end
