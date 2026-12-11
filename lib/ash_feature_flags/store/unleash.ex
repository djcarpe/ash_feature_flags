if Code.ensure_loaded?(Req) do
  defmodule AshFeatureFlags.Store.Unleash do
    @schema [
      api_key: [
        type: :string,
        required: true,
        doc: "A frontend API token (sent as the `Authorization` header)."
      ],
      app_name: [
        type: :string,
        default: "ash_feature_flags",
        doc: "`appName` sent in the Unleash context."
      ],
      environment: [
        type: {:or, [:string, {:in, [nil]}]},
        default: nil,
        doc: "`environment` sent in the context (deprecated by Unleash, kept for older servers)."
      ],
      all: [
        type: :boolean,
        default: false,
        doc:
          "Use `/api/frontend/all` (Unleash Edge), which also returns disabled toggles, so they evaluate as `:disabled` instead of `:flag_not_found`."
      ],
      tenant_property: [
        type: {:or, [:string, {:in, [nil]}]},
        default: "tenantId",
        doc: "Context property that carries the tenant (`nil` to leave it out)."
      ],
      value: [
        type: {:in, [:enabled, :variant, :payload]},
        default: :enabled,
        doc:
          "What a flag's value is: `:enabled` (boolean), `:variant` (variant name) or `:payload` (decoded variant payload)."
      ],
      values: [
        type: {:map, :string, {:in, [:enabled, :variant, :payload]}},
        default: %{},
        doc: "Per-flag override of `value`, e.g. `%{\"checkout_theme\" => :payload}`."
      ]
    ]

    @moduledoc """
    Unleash as a remote-evaluation store, through the **Frontend API**
    (`POST /api/frontend`) served by Unleash itself or by Unleash Edge.

    The Frontend API evaluates every toggle for the posted context and returns
    the enabled ones as `toggles: [%{name, enabled, impressionData, variant:
    %{name, enabled, feature_enabled, payload: %{type, value}}}]`. With
    `all: true` the store calls Edge's `/api/frontend/all`, which also returns
    disabled toggles.

    Context mapping (`{"context": {...}}` body): `userId` is the targeting
    key, `sessionId`/`remoteAddress` come from the attributes of those names,
    `appName` and `environment` from the options, and every other attribute
    (plus `actor_attributes` and the tenant under `tenant_property`) becomes a
    string entry of `properties`.

    Evaluations: by default a toggle's value is its `enabled` boolean; set
    `value:` (or `values:` per flag) to `:variant` for the variant name or to
    `:payload` for the variant payload (`json` payloads are decoded, `number`
    payloads parsed). Enabled toggles have reason `:targeting_match`, disabled
    ones `:disabled`; the variant is the Unleash variant name when the variant
    is enabled. Toggles the API does not return are `:flag_not_found`, so
    `enabled?/2` is false and `value/3` returns the caller's default.

        use AshFeatureFlags,
          otp_app: :my_app,
          store: {AshFeatureFlags.Store.Unleash,
                  base_url: "https://unleash.example.com",
                  api_key: System.fetch_env!("UNLEASH_FRONTEND_TOKEN"),
                  values: %{"checkout_theme" => :payload},
                  poll_interval: :timer.seconds(15)}

    Options:

    #{Spark.Options.docs(@schema)}

    Plus the common HTTP options of `AshFeatureFlags.Store.HTTP` (`base_url` is
    required: your Unleash or Edge URL, without `/api`).

    Documentation:

    * https://docs.getunleash.io/api/get-frontend-api-features-with-post.md (`POST /api/frontend`, context and response)
    * https://docs.getunleash.io/api/frontend-get-all-features.md (Edge `/api/frontend/all`)
    * https://docs.getunleash.io/reference/api/unleash/frontend-api (Frontend API overview)
    """

    @behaviour AshFeatureFlags.Store

    alias AshFeatureFlags.Context
    alias AshFeatureFlags.Store.HTTP

    @impl true
    def init(opts) do
      schema = Keyword.update!(HTTP.schema(@schema), :base_url, &Keyword.put(&1, :required, true))

      case Spark.Options.validate(opts, schema) do
        {:ok, validated} ->
          config = Map.new(validated)

          {:ok,
           Map.merge(config, %{
             headers: [{"authorization", config.api_key} | config.headers],
             provider: :unleash
           })}

        error ->
          error
      end
    end

    @impl true
    def capabilities(config), do: HTTP.remote_capabilities(config)

    @impl true
    def children(config, instance) do
      HTTP.poller_children(
        config,
        instance,
        :unleash,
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
             provider: :unleash
           }}

        error ->
          error
      end
    end

    @impl true
    def list_flags(config, ctx) do
      with {:ok, evaluations} <- evaluate_all(config, ctx) do
        {:ok, HTTP.flags_from_evaluations(evaluations, :unleash)}
      end
    end

    @doc false
    def fetch_evaluations(config, %Context{} = ctx, headers) do
      path = if config.all, do: "/api/frontend/all", else: "/api/frontend"

      case HTTP.request(config,
             method: :post,
             url: path,
             json: %{"context" => unleash_context(config, ctx)},
             headers: headers
           ) do
        {:ok, %{"toggles" => toggles}, response} when is_list(toggles) ->
          HTTP.safely(:unleash, fn ->
            {:ok, Map.new(toggles, &to_evaluation(config, &1)), response}
          end)

        {:ok, _other, _response} ->
          {:error,
           %HTTP.Error{
             reason: :invalid_response,
             message: "response has no toggles list",
             provider: :unleash
           }}

        other ->
          other
      end
    end

    @doc """
    The Unleash context (JSON map) sent for an evaluation context.

        iex> config = %{app_name: "app", environment: nil, tenant_property: "tenantId", actor_attributes: []}
        iex> ctx = AshFeatureFlags.Context.new(targeting_key: "u1", tenant: "acme", attributes: %{"plan" => "pro"})
        iex> AshFeatureFlags.Store.Unleash.unleash_context(config, ctx)
        %{"appName" => "app", "userId" => "u1", "properties" => %{"plan" => "pro", "tenantId" => "acme"}}
    """
    @spec unleash_context(map(), Context.t()) :: map()
    def unleash_context(config, %Context{} = ctx) do
      attrs = HTTP.attributes(ctx, config)
      {session, attrs} = pop_any(attrs, ["sessionId", "session_id"])
      {address, attrs} = pop_any(attrs, ["remoteAddress", "remote_address"])

      properties =
        attrs
        |> Map.drop(["userId", "appName", "environment", "currentTime", "properties"])
        |> Map.new(fn {k, v} -> {k, property(v)} end)
        |> then(fn props ->
          if ctx.tenant && config.tenant_property,
            do: Map.put(props, config.tenant_property, to_string(ctx.tenant)),
            else: props
        end)

      %{"appName" => config.app_name}
      |> put_present("userId", ctx.targeting_key)
      |> put_present("sessionId", session && to_string(session))
      |> put_present("remoteAddress", address && to_string(address))
      |> put_present("environment", config.environment)
      |> put_present("currentTime", attrs["currentTime"])
      |> then(fn c -> if properties == %{}, do: c, else: Map.put(c, "properties", properties) end)
    end

    defp pop_any(map, keys) do
      Enum.reduce(keys, {nil, map}, fn key, {found, acc} ->
        {value, acc} = Map.pop(acc, key)
        {found || value, acc}
      end)
    end

    defp property(v) when is_binary(v), do: v
    defp property(v) when is_number(v) or is_boolean(v), do: to_string(v)
    defp property(nil), do: ""
    defp property(v), do: Jason.encode!(v)

    defp put_present(map, _key, nil), do: map
    defp put_present(map, key, value), do: Map.put(map, key, value)

    defp to_evaluation(config, %{"name" => name} = toggle) do
      enabled = toggle["enabled"] == true
      variant = toggle["variant"] || %{}
      variant_name = if variant["enabled"] == true, do: variant["name"], else: nil
      payload = decode_payload(variant["payload"])

      value =
        case Map.get(config.values, name, config.value) do
          :enabled -> enabled
          :variant -> variant_name
          :payload -> payload
        end

      evaluation =
        HTTP.evaluation(name, value,
          variant: variant_name,
          reason: if(enabled, do: :targeting_match, else: :disabled),
          metadata: %{
            "provider" => "unleash",
            "enabled" => enabled,
            "payload" => payload,
            "impression_data" => toggle["impressionData"] || toggle["impression_data"] || false
          }
        )

      {name, evaluation}
    end

    defp decode_payload(%{"type" => "json", "value" => value}) when is_binary(value) do
      case Jason.decode(value) do
        {:ok, decoded} -> decoded
        _ -> value
      end
    end

    defp decode_payload(%{"type" => "number", "value" => value}) when is_binary(value) do
      case Integer.parse(value) do
        {int, ""} ->
          int

        _ ->
          case Float.parse(value) do
            {float, ""} -> float
            _ -> value
          end
      end
    end

    defp decode_payload(%{"value" => value}), do: value
    defp decode_payload(_), do: nil
  end
end
