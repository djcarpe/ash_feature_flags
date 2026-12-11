if Code.ensure_loaded?(Req) do
  defmodule AshFeatureFlags.Store.PostHog do
    @schema [
      api_key: [
        type: :string,
        required: true,
        doc: "The project API key (project token, `phc_...`)."
      ],
      tenant_group: [
        type: {:or, [:string, {:in, [nil]}]},
        default: nil,
        doc:
          "Group type the tenant belongs to (e.g. `\"company\"`), sent as `groups: %{group => tenant}` for group-based flags."
      ],
      anonymous_distinct_id: [
        type: :string,
        default: "ash-feature-flags-anonymous",
        doc: "`distinct_id` sent when the context has no targeting key."
      ],
      evaluation_contexts: [
        type: {:list, :string},
        default: [],
        doc:
          "Only evaluate flags tagged with these evaluation contexts (PostHog's `evaluation_contexts`)."
      ]
    ]

    @moduledoc """
    PostHog feature flags as a remote-evaluation store, through the flags
    evaluation endpoint `POST /flags?v=2` (the successor of `/decide`).

    Request body: `%{"api_key", "distinct_id", "groups", "person_properties",
    "group_properties"}`. The targeting key is the `distinct_id` (an
    anonymous id when there is none), the context attributes (plus
    `actor_attributes`) are the `person_properties` used instead of the stored
    ones, and with `tenant_group:` the tenant is sent as the group key of that
    group type.

    Response: `%{"flags" => %{key => %{"key", "enabled", "variant", "reason" =>
    %{"code", "condition_index", "description"}, "metadata" => %{"id", "version",
    "payload"}}}, "errorsWhileComputingFlags", "quotaLimited", "requestId"}`.

    Evaluations follow PostHog's own `getFeatureFlag` semantics: the value is
    the variant name for multivariate flags and the `enabled` boolean
    otherwise. The decoded payload is in `metadata["payload"]` and
    `metadata.version` is the evaluation version. Reasons: `condition_match` ->
    `:targeting_match` (with `rule_id` set to the condition index),
    `no_condition_match` and `no_group_type` -> `:default`,
    `out_of_rollout_bound` and `holdout_condition_value` -> `:split`,
    `flag_disabled` -> `:disabled`. When PostHog is quota limited the request
    fails (every flag evaluates as a provider error and `value/3` returns your
    default); when `errorsWhileComputingFlags` is true each evaluation carries
    `metadata["errors_while_computing_flags"] = true`.

        use AshFeatureFlags,
          otp_app: :my_app,
          store: {AshFeatureFlags.Store.PostHog,
                  api_key: System.fetch_env!("POSTHOG_PROJECT_TOKEN"),
                  base_url: "https://eu.i.posthog.com",
                  tenant_group: "company",
                  poll_interval: :timer.seconds(30)}

    Options:

    #{Spark.Options.docs(@schema)}

    Plus the common HTTP options of `AshFeatureFlags.Store.HTTP` (`base_url`
    defaults to `https://us.i.posthog.com`; EU Cloud is
    `https://eu.i.posthog.com`).

    Documentation:

    * https://posthog.com/docs/api/flags (the `/flags` endpoint, request and v=2 response)
    * https://posthog.com/docs/feature-flags/installation/api (evaluating flags over the API)
    """

    @behaviour AshFeatureFlags.Store

    alias AshFeatureFlags.Context
    alias AshFeatureFlags.Store.HTTP

    @impl true
    def init(opts) do
      opts = Keyword.put_new(opts, :base_url, "https://us.i.posthog.com")

      with {:ok, config} <- HTTP.validate(opts, @schema) do
        {:ok, Map.put(config, :provider, :posthog)}
      end
    end

    @impl true
    def capabilities(config), do: HTTP.remote_capabilities(config)

    @impl true
    def children(config, instance) do
      HTTP.poller_children(
        config,
        instance,
        :posthog,
        HTTP.evaluations_fetch(__MODULE__, config, config)
      )
    end

    @impl true
    def evaluate_all(config, %Context{} = ctx) do
      case fetch_evaluations(config, ctx, []) do
        {:ok, evaluations, _} ->
          {:ok, evaluations}

        {:not_modified, _} ->
          {:error,
           %HTTP.Error{
             reason: :http_error,
             status: 304,
             message: "unexpected 304",
             provider: :posthog
           }}

        error ->
          error
      end
    end

    @impl true
    def list_flags(config, ctx) do
      with {:ok, evaluations} <- evaluate_all(config, ctx) do
        {:ok, HTTP.flags_from_evaluations(evaluations, :posthog)}
      end
    end

    @doc false
    def fetch_evaluations(config, %Context{} = ctx, headers) do
      case HTTP.request(config,
             method: :post,
             url: "/flags",
             params: [v: 2],
             json: body(config, ctx),
             headers: headers
           ) do
        {:ok, %{"quotaLimited" => [_ | _] = limited}, _response} ->
          {:error,
           %HTTP.Error{
             reason: :quota_limited,
             message: "quota limited: #{Enum.join(limited, ", ")}",
             provider: :posthog
           }}

        {:ok, %{"flags" => flags} = body, response} when is_map(flags) ->
          errors? = body["errorsWhileComputingFlags"] == true

          HTTP.safely(:posthog, fn ->
            {:ok, Map.new(flags, &to_evaluation(&1, errors?)), response}
          end)

        {:ok, _other, _response} ->
          {:error,
           %HTTP.Error{
             reason: :invalid_response,
             message: "response has no flags map",
             provider: :posthog
           }}

        other ->
          other
      end
    end

    @doc """
    The request body for an evaluation context.

        iex> config = %{api_key: "phc_x", tenant_group: "company", anonymous_distinct_id: "anon", evaluation_contexts: [], actor_attributes: []}
        iex> ctx = AshFeatureFlags.Context.new(targeting_key: "u1", tenant: "acme", attributes: %{"plan" => "pro"})
        iex> AshFeatureFlags.Store.PostHog.body(config, ctx)
        %{"api_key" => "phc_x", "distinct_id" => "u1", "groups" => %{"company" => "acme"}, "person_properties" => %{"plan" => "pro"}}
    """
    @spec body(map(), Context.t()) :: map()
    def body(config, %Context{} = ctx) do
      body = %{
        "api_key" => config.api_key,
        "distinct_id" => ctx.targeting_key || config.anonymous_distinct_id,
        "person_properties" => HTTP.attributes(ctx, config)
      }

      body =
        if ctx.tenant && config.tenant_group,
          do: Map.put(body, "groups", %{config.tenant_group => to_string(ctx.tenant)}),
          else: body

      case config.evaluation_contexts do
        [] -> body
        tags -> Map.put(body, "evaluation_contexts", tags)
      end
    end

    defp to_evaluation({key, %{} = flag}, errors?) do
      enabled = flag["enabled"] == true
      variant = flag["variant"]
      reason = flag["reason"] || %{}
      meta = flag["metadata"] || %{}

      {reason_atom, rule_id} =
        case reason["code"] do
          "condition_match" ->
            {:targeting_match, reason["condition_index"] && to_string(reason["condition_index"])}

          code when code in ["no_condition_match", "no_group_type"] ->
            {:default, nil}

          code when code in ["out_of_rollout_bound", "holdout_condition_value"] ->
            {:split, nil}

          "flag_disabled" ->
            {:disabled, nil}

          _ ->
            {:unknown, nil}
        end

      metadata =
        %{
          "provider" => "posthog",
          "enabled" => enabled,
          "payload" => decode_payload(meta["payload"]),
          "id" => meta["id"],
          "reason" => reason["description"]
        }
        |> then(fn m ->
          if errors?, do: Map.put(m, "errors_while_computing_flags", true), else: m
        end)

      {key,
       HTTP.evaluation(key, if(is_binary(variant), do: variant, else: enabled),
         variant:
           if(is_binary(variant), do: variant, else: if(enabled, do: "true", else: "false")),
         reason: reason_atom,
         rule_id: rule_id,
         version: meta["version"],
         metadata: metadata
       )}
    end

    defp decode_payload(payload) when is_binary(payload) do
      case Jason.decode(payload) do
        {:ok, decoded} -> decoded
        _ -> payload
      end
    end

    defp decode_payload(payload), do: payload
  end
end
