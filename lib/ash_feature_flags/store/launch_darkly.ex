if Code.ensure_loaded?(Req) do
  defmodule AshFeatureFlags.Store.LaunchDarkly do
    @schema [
      client_side_id: [
        type: :string,
        doc:
          "Client-side ID of the environment (uses the `/sdk/evalx/{id}/...` endpoints). Give this or `mobile_key`."
      ],
      mobile_key: [
        type: :string,
        doc:
          "Mobile key of the environment (uses `/msdk/evalx/...` with an `Authorization` header)."
      ],
      use_report: [
        type: :boolean,
        default: false,
        doc:
          "Send the context in a `REPORT` body instead of a base64url path segment (needed for large contexts)."
      ],
      with_reasons: [
        type: :boolean,
        default: true,
        doc: "Ask for evaluation reasons (`?withReasons=true`)."
      ],
      context_kind: [type: :string, default: "user", doc: "Context kind of the targeting key."],
      tenant_kind: [
        type: {:or, [:string, {:in, [nil]}]},
        default: "organization",
        doc:
          "When the context has a tenant, a multi-context is sent with the tenant under this kind. `nil` sends the tenant as a `tenant` attribute."
      ],
      anonymous_key: [
        type: :string,
        default: "ash-feature-flags-anonymous",
        doc: "Key of the anonymous context sent when there is no targeting key."
      ]
    ]

    @moduledoc """
    LaunchDarkly as a remote-evaluation store.

    LaunchDarkly's server-side SDK protocol streams full flag definitions and
    reimplements LaunchDarkly's targeting engine in every SDK, which is large and
    changes with the product. This store instead uses the documented
    **client-side evaluation endpoints** that LaunchDarkly's JavaScript, mobile
    and edge SDKs poll: LaunchDarkly evaluates every flag for the context and
    returns the results, so targeting, segments, experiments and prerequisites
    all behave exactly as in LaunchDarkly.

    * with a client-side ID: `GET /sdk/evalx/{client_side_id}/contexts/{base64url(context)}`
      or `REPORT /sdk/evalx/{client_side_id}/contexts`
    * with a mobile key: `GET /msdk/evalx/contexts/{base64url(context)}` or
      `REPORT /msdk/evalx/context`, with `Authorization: {mobile_key}`

    Each flag in the response has `value`, `variation`, `version`,
    `flagVersion` and, with `?withReasons=true`, a `reason` with `kind`
    `OFF`, `FALLTHROUGH`, `TARGET_MATCH`, `RULE_MATCH` (`ruleId`),
    `PREREQUISITE_FAILED` or `ERROR` (`errorKind`).

    Limits: client-side IDs only see flags marked "available to client-side
    SDKs" (mobile keys see flags available to mobile SDKs); evaluation events
    are not sent, so LaunchDarkly's insights and experiment metrics do not
    count these evaluations; LaunchDarkly asks clients to poll no more often
    than every 30 seconds. For server-side-only flags, run LaunchDarkly's SDK
    and bridge it with `AshFeatureFlags.Store.OpenFeature`.

    Context mapping: the targeting key becomes the `key` of a context of
    `context_kind` (default `"user"`) carrying the context attributes (plus
    `actor_attributes`); without a targeting key an anonymous context is sent.
    A tenant turns it into a multi-context with an `organization` (configurable
    `tenant_kind`) context keyed by the tenant.

    Reasons: `OFF` and `PREREQUISITE_FAILED` -> `:disabled`, `FALLTHROUGH` ->
    `:default`, `TARGET_MATCH`/`RULE_MATCH` -> `:targeting_match` (with
    `rule_id`), `ERROR` -> an error evaluation (`FLAG_NOT_FOUND` ->
    `:flag_not_found`, `WRONG_TYPE` -> `:type_mismatch`). The variant is the
    variation index as a string and `version` is the flag version.

        use AshFeatureFlags,
          otp_app: :my_app,
          store: {AshFeatureFlags.Store.LaunchDarkly,
                  client_side_id: System.fetch_env!("LD_CLIENT_SIDE_ID"),
                  actor_attributes: [:email, :plan],
                  poll_interval: :timer.seconds(30)}

    Options:

    #{Spark.Options.docs(@schema)}

    Plus the common HTTP options of `AshFeatureFlags.Store.HTTP` (`base_url`
    defaults to `https://clientsdk.launchdarkly.com`; use
    `https://clientsdk.eu.launchdarkly.com` for the EU instance or your Relay
    Proxy).

    Documentation:

    * https://launchdarkly.com/docs/sdk/concepts/contributors-guide (client-side and mobile evaluation endpoints, polling)
    * https://github.com/launchdarkly/ld-relay/blob/v8.5.0/docs/endpoints.md (evalx endpoint list)
    * https://launchdarkly.com/docs/sdk/concepts/evaluation-reasons (reason kinds and error kinds)
    """

    @behaviour AshFeatureFlags.Store

    alias AshFeatureFlags.{Context, Evaluation}
    alias AshFeatureFlags.Store.HTTP

    @impl true
    def init(opts) do
      opts = Keyword.put_new(opts, :base_url, "https://clientsdk.launchdarkly.com")

      with {:ok, config} <- HTTP.validate(opts, @schema) do
        cond do
          config[:client_side_id] in [nil, ""] and config[:mobile_key] in [nil, ""] ->
            {:error,
             ArgumentError.exception("LaunchDarkly needs a :client_side_id or a :mobile_key")}

          true ->
            headers =
              if config[:mobile_key] && is_nil(config[:client_side_id]),
                do: [{"authorization", config.mobile_key} | config.headers],
                else: config.headers

            {:ok, Map.merge(config, %{headers: headers, provider: :launch_darkly})}
        end
      end
    end

    @impl true
    def capabilities(config), do: HTTP.remote_capabilities(config)

    @impl true
    def children(config, instance) do
      HTTP.poller_children(
        config,
        instance,
        :launch_darkly,
        HTTP.evaluations_fetch(__MODULE__, config, config)
      )
    end

    @impl true
    def evaluate_all(config, %Context{} = ctx) do
      case fetch_evaluations(config, ctx, []) do
        {:ok, evaluations, _response} ->
          {:ok, evaluations}

        {:not_modified, _} ->
          {:error,
           %HTTP.Error{
             reason: :http_error,
             status: 304,
             message: "unexpected 304",
             provider: :launch_darkly
           }}

        {:error, error} ->
          {:error, error}
      end
    end

    @impl true
    def list_flags(config, ctx) do
      with {:ok, evaluations} <- evaluate_all(config, ctx) do
        {:ok, HTTP.flags_from_evaluations(evaluations, :launch_darkly)}
      end
    end

    @doc false
    def fetch_evaluations(config, %Context{} = ctx, headers) do
      ld_context = ld_context(config, ctx)
      params = if config.with_reasons, do: [withReasons: "true"], else: []

      request =
        if config.use_report do
          [method: "REPORT", url: report_path(config), json: ld_context]
        else
          encoded = ld_context |> Jason.encode!() |> Base.url_encode64(padding: false)
          [method: :get, url: get_path(config) <> encoded]
        end

      case HTTP.request(config, request ++ [params: params, headers: headers]) do
        {:ok, body, response} ->
          HTTP.safely(:launch_darkly, fn -> {:ok, parse(body), response} end)

        other ->
          other
      end
    end

    defp get_path(%{client_side_id: id}) when is_binary(id),
      do: "/sdk/evalx/#{URI.encode(id)}/contexts/"

    defp get_path(_), do: "/msdk/evalx/contexts/"

    defp report_path(%{client_side_id: id}) when is_binary(id),
      do: "/sdk/evalx/#{URI.encode(id)}/contexts"

    defp report_path(_), do: "/msdk/evalx/context"

    @doc """
    The LaunchDarkly context (JSON map) sent for an evaluation context.

        iex> config = %{context_kind: "user", tenant_kind: "organization", anonymous_key: "anon", actor_attributes: []}
        iex> AshFeatureFlags.Store.LaunchDarkly.ld_context(config, AshFeatureFlags.Context.new(targeting_key: "u1"))
        %{"kind" => "user", "key" => "u1"}
    """
    @spec ld_context(map(), Context.t()) :: map()
    def ld_context(config, %Context{} = ctx) do
      attrs = HTTP.attributes(ctx, config) |> Map.drop(["kind", "key", "_meta"])

      attrs =
        if ctx.tenant && is_nil(config.tenant_kind),
          do: Map.put(attrs, "tenant", to_string(ctx.tenant)),
          else: attrs

      primary =
        case ctx.targeting_key do
          nil -> Map.merge(attrs, %{"key" => config.anonymous_key, "anonymous" => true})
          key -> Map.put(attrs, "key", key)
        end

      if ctx.tenant && config.tenant_kind do
        %{
          "kind" => "multi",
          config.context_kind => primary,
          config.tenant_kind => %{"key" => to_string(ctx.tenant)}
        }
      else
        Map.put(primary, "kind", config.context_kind)
      end
    end

    defp parse(body) when is_map(body) do
      Map.new(body, fn {key, flag} -> {key, to_evaluation(key, flag)} end)
    end

    defp to_evaluation(key, %{} = flag) do
      reason = flag["reason"] || %{}

      case reason do
        %{"kind" => "ERROR"} ->
          error =
            case reason["errorKind"] do
              "FLAG_NOT_FOUND" -> :flag_not_found
              "WRONG_TYPE" -> :type_mismatch
              _ -> :provider_error
            end

          %{
            Evaluation.error(key, error, "LaunchDarkly error: #{reason["errorKind"]}")
            | metadata: metadata(flag)
          }

        _ ->
          HTTP.evaluation(key, flag["value"],
            variant: flag["variation"] && to_string(flag["variation"]),
            reason: reason(reason["kind"]),
            rule_id: reason["ruleId"],
            version: flag["flagVersion"] || flag["version"],
            metadata: metadata(flag)
          )
      end
    end

    defp metadata(flag) do
      flag
      |> Map.take(["version", "flagVersion", "trackEvents", "trackReason", "reason"])
      |> Map.put("provider", "launch_darkly")
    end

    defp reason("OFF"), do: :disabled
    defp reason("PREREQUISITE_FAILED"), do: :disabled
    defp reason("FALLTHROUGH"), do: :default
    defp reason("TARGET_MATCH"), do: :targeting_match
    defp reason("RULE_MATCH"), do: :targeting_match
    defp reason(_), do: :unknown
  end
end
