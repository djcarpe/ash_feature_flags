if Code.ensure_loaded?(Req) do
  defmodule AshFeatureFlags.Store.Flagsmith do
    @schema [
      environment_key: [
        type: :string,
        required: true,
        doc:
          "Environment key (client-side key, or server-side key `ser.*`), sent as `X-Environment-Key`."
      ],
      transient: [
        type: :boolean,
        default: false,
        doc:
          "Send `transient: true` so Flagsmith evaluates the identity without storing it or its traits."
      ],
      tenant_trait: [
        type: {:or, [:string, {:in, [nil]}]},
        default: "tenant",
        doc: "Trait that carries the tenant (`nil` to leave it out)."
      ],
      value: [
        type: {:in, [:enabled, :value]},
        default: :enabled,
        doc:
          "What a flag's value is: `:enabled` (boolean) or `:value` (the feature state value / remote config)."
      ],
      values: [
        type: {:map, :string, {:in, [:enabled, :value]}},
        default: %{},
        doc: "Per-flag override of `value`, e.g. `%{\"banner_text\" => :value}`."
      ]
    ]

    @moduledoc """
    Flagsmith as a remote-evaluation store, through the Flags API (the one the
    client SDKs use; works with Flagsmith's Edge API and self-hosted Flagsmith).

    * With a targeting key: `POST /api/v1/identities/` with
      `%{"identifier" => targeting_key, "traits" => [%{"trait_key", "trait_value"}], "transient" => bool}`.
      Flagsmith evaluates segments and identity overrides and answers
      `%{"identifier", "flags" => [...], "traits" => [...]}`.
    * Without one: `GET /api/v1/flags/`, the environment defaults.

    Each flag is `%{"feature" => %{"name", "type"}, "enabled", "feature_state_value"}`.

    Context mapping: every attribute (plus `actor_attributes`) becomes a trait;
    the tenant becomes the `tenant` trait (`tenant_trait`). Trait values that are
    not strings, numbers or booleans are JSON-encoded. Note that unless
    `transient: true`, Flagsmith stores identities and traits it receives.

    Evaluations: the value is the `enabled` boolean by default; `value: :value`
    (or `values:` per flag) serves the feature state value instead. Disabled
    flags have reason `:disabled`, identity evaluations `:targeting_match` and
    environment defaults `:static`. The feature type (`STANDARD`,
    `MULTIVARIATE`) and id are in the evaluation metadata.

        use AshFeatureFlags,
          otp_app: :my_app,
          store: {AshFeatureFlags.Store.Flagsmith,
                  environment_key: System.fetch_env!("FLAGSMITH_ENVIRONMENT_KEY"),
                  values: %{"banner_text" => :value},
                  poll_interval: :timer.seconds(30)}

    Options:

    #{Spark.Options.docs(@schema)}

    Plus the common HTTP options of `AshFeatureFlags.Store.HTTP` (`base_url`
    defaults to `https://edge.api.flagsmith.com/api/v1`).

    Documentation:

    * https://docs.flagsmith.com/integrating-with-flagsmith/flagsmith-api-overview/flags-api/ (Flags API endpoints)
    * https://docs.flagsmith.com/integrating-with-flagsmith/flagsmith-api-overview/flags-api/code-examples (identities request with traits)
    * https://docs.flagsmith.com/edge-api/get-identity-flags-and-traits (identity flags and traits)
    """

    @behaviour AshFeatureFlags.Store

    alias AshFeatureFlags.Context
    alias AshFeatureFlags.Store.HTTP

    @impl true
    def init(opts) do
      opts = Keyword.put_new(opts, :base_url, "https://edge.api.flagsmith.com/api/v1")

      with {:ok, config} <- HTTP.validate(opts, @schema) do
        {:ok,
         Map.merge(config, %{
           headers: [{"x-environment-key", config.environment_key} | config.headers],
           provider: :flagsmith
         })}
      end
    end

    @impl true
    def capabilities(config), do: HTTP.remote_capabilities(config)

    @impl true
    def children(config, instance) do
      HTTP.poller_children(
        config,
        instance,
        :flagsmith,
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
             provider: :flagsmith
           }}

        error ->
          error
      end
    end

    @impl true
    def list_flags(config, ctx) do
      with {:ok, evaluations} <- evaluate_all(config, ctx) do
        {:ok, HTTP.flags_from_evaluations(evaluations, :flagsmith)}
      end
    end

    @doc false
    def fetch_evaluations(config, %Context{targeting_key: nil}, headers) do
      case HTTP.request(config, method: :get, url: "/flags/", headers: headers) do
        {:ok, flags, response} when is_list(flags) ->
          HTTP.safely(:flagsmith, fn ->
            {:ok, to_evaluations(config, flags, :static), response}
          end)

        {:ok, _other, _response} ->
          {:error,
           %HTTP.Error{
             reason: :invalid_response,
             message: "expected a list of flags",
             provider: :flagsmith
           }}

        other ->
          other
      end
    end

    def fetch_evaluations(config, %Context{} = ctx, headers) do
      case HTTP.request(config,
             method: :post,
             url: "/identities/",
             json: identity_body(config, ctx),
             headers: headers
           ) do
        {:ok, %{"flags" => flags}, response} when is_list(flags) ->
          HTTP.safely(:flagsmith, fn ->
            {:ok, to_evaluations(config, flags, :targeting_match), response}
          end)

        {:ok, _other, _response} ->
          {:error,
           %HTTP.Error{
             reason: :invalid_response,
             message: "identity response has no flags list",
             provider: :flagsmith
           }}

        other ->
          other
      end
    end

    @doc """
    The body of the identities request for an evaluation context.

        iex> config = %{transient: false, tenant_trait: "tenant", actor_attributes: []}
        iex> ctx = AshFeatureFlags.Context.new(targeting_key: "u1", attributes: %{"plan" => "pro"})
        iex> AshFeatureFlags.Store.Flagsmith.identity_body(config, ctx)
        %{"identifier" => "u1", "traits" => [%{"trait_key" => "plan", "trait_value" => "pro"}]}
    """
    @spec identity_body(map(), Context.t()) :: map()
    def identity_body(config, %Context{} = ctx) do
      attrs = HTTP.attributes(ctx, config)

      attrs =
        if ctx.tenant && config.tenant_trait,
          do: Map.put(attrs, config.tenant_trait, to_string(ctx.tenant)),
          else: attrs

      traits =
        attrs
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {k, v} -> %{"trait_key" => k, "trait_value" => trait_value(v)} end)

      body = %{"identifier" => ctx.targeting_key, "traits" => traits}
      if config.transient, do: Map.put(body, "transient", true), else: body
    end

    defp trait_value(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
    defp trait_value(v), do: Jason.encode!(v)

    defp to_evaluations(config, flags, enabled_reason) do
      Map.new(flags, fn %{"feature" => %{"name" => name} = feature} = flag ->
        enabled = flag["enabled"] == true
        state_value = flag["feature_state_value"]

        value =
          case Map.get(config.values, name, config.value) do
            :enabled -> enabled
            :value -> state_value
          end

        {name,
         HTTP.evaluation(name, value,
           variant: if(enabled, do: "on", else: "off"),
           reason: if(enabled, do: enabled_reason, else: :disabled),
           metadata: %{
             "provider" => "flagsmith",
             "enabled" => enabled,
             "feature_state_value" => state_value,
             "feature_id" => feature["id"],
             "feature_type" => feature["type"]
           }
         )}
      end)
    end
  end
end
