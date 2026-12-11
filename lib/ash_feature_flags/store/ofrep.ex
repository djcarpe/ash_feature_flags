if Code.ensure_loaded?(Req) do
  defmodule AshFeatureFlags.Store.Ofrep do
    @schema [
      api_key: [type: :string, doc: "Sent as the `X-API-Key` header."],
      token: [type: :string, doc: "Sent as `Authorization: Bearer <token>`."],
      bulk: [
        type: :boolean,
        default: true,
        doc:
          "Use bulk evaluation. With `false`, every flag in `flags` is evaluated with the single-flag endpoint (for servers that only implement it)."
      ],
      flags: [
        type: {:list, :string},
        default: [],
        doc: "Flag keys to evaluate when `bulk: false`."
      ],
      max_concurrency: [
        type: :pos_integer,
        default: 8,
        doc: "Concurrent single-flag requests when `bulk: false`."
      ],
      tenant_attribute: [
        type: {:or, [:string, {:in, [nil]}]},
        default: "tenant",
        doc: "Context attribute that carries the tenant (`nil` to leave it out)."
      ],
      etag_cache: [
        type: :boolean,
        default: true,
        doc:
          "Remember the last bulk response and ETag per context and send `If-None-Match`, so unchanged flags cost a 304."
      ],
      etag_cache_size: [
        type: :pos_integer,
        default: 10_000,
        doc: "Contexts remembered by the ETag cache before it is reset."
      ]
    ]

    @moduledoc """
    A client for the **OpenFeature Remote Evaluation Protocol** (OFREP), so any
    OFREP server works as a store: flagd, GO Feature Flag's relay proxy, Flipt,
    DevCycle, ConfigCat, and `AshFeatureFlags.Plug.Ofrep` in another app.

    * Bulk evaluation: `POST /ofrep/v1/evaluate/flags` with
      `%{"context" => %{"targetingKey" => ..., ...}}`, answering
      `%{"flags" => [...], "metadata" => ...}` and an `ETag`. The store keeps
      the last response per context and sends `If-None-Match`; a `304 Not
      Modified` reuses it. The poller uses the same ETag mechanism.
    * Single-flag evaluation: `POST /ofrep/v1/evaluate/flags/{key}`, through
      `evaluate/3`, or for every flag of `flags:` when `bulk: false`.

    Each flag is `%{"key", "value", "reason", "variant", "metadata"}` or, on
    failure, `%{"key", "errorCode", "errorDetails"}`. Error codes map to
    evaluation errors: `FLAG_NOT_FOUND` -> `:flag_not_found`, `TYPE_MISMATCH`
    -> `:type_mismatch`, `PARSE_ERROR`, `TARGETING_KEY_MISSING`,
    `INVALID_CONTEXT` and `GENERAL` -> `:general` (the code is kept in
    `error_message` and `metadata["error_code"]`). Reasons map one to one
    (`STALE` -> `:cached`). HTTP 400 on a single flag is an error evaluation,
    404 is `:flag_not_found`; 401/403, 429, 5xx, timeouts and malformed JSON
    make the request fail, so every flag evaluates as a provider error.

    Context mapping: the targeting key is `targetingKey`, the attributes (plus
    `actor_attributes`) are sent as they are and the tenant is the `tenant`
    attribute (`tenant_attribute`).

        use AshFeatureFlags,
          otp_app: :my_app,
          store: {AshFeatureFlags.Store.Ofrep,
                  base_url: "http://flagd:8016",
                  poll_interval: :timer.seconds(10)}

        # one flag, bypassing the instance:
        {:ok, state} = AshFeatureFlags.Store.Ofrep.init(base_url: "http://flagd:8016")
        AshFeatureFlags.Store.Ofrep.evaluate(state, "new-checkout", AshFeatureFlags.Context.new(targeting_key: "u1"))

    Options:

    #{Spark.Options.docs(@schema)}

    Plus the common HTTP options of `AshFeatureFlags.Store.HTTP` (`base_url` is
    required: the server root, without `/ofrep`).

    Documentation:

    * https://openfeature.dev/docs/reference/other-technologies/ofrep/openapi (OFREP OpenAPI: endpoints, payloads, status codes, ETag)
    * https://github.com/open-feature/protocol (protocol repository)
    """

    @behaviour AshFeatureFlags.Store

    alias AshFeatureFlags.{Context, Evaluation}
    alias AshFeatureFlags.Store.HTTP

    @bulk_path "/ofrep/v1/evaluate/flags"

    @impl true
    def init(opts) do
      schema = Keyword.update!(HTTP.schema(@schema), :base_url, &Keyword.put(&1, :required, true))

      with {:ok, validated} <- Spark.Options.validate(opts, schema) do
        config = Map.new(validated)

        headers =
          config.headers
          |> then(&if(config[:api_key], do: [{"x-api-key", config.api_key} | &1], else: &1))
          |> then(
            &if(config[:token], do: [{"authorization", "Bearer " <> config.token} | &1], else: &1)
          )

        cond do
          not config.bulk and config.flags == [] ->
            {:error,
             ArgumentError.exception("OFREP with bulk: false needs the :flags to evaluate")}

          true ->
            table =
              :"#{inspect(config.instance)}.Ofrep.#{:erlang.phash2({config.base_url, config.flags})}"

            {:ok, Map.merge(config, %{headers: headers, provider: :ofrep, etag_table: table})}
        end
      end
    end

    @impl true
    def capabilities(config), do: HTTP.remote_capabilities(config)

    @impl true
    def children(config, instance) do
      etag_owner =
        if config.bulk and config.etag_cache do
          [
            %{
              id: {__MODULE__, config.etag_table},
              start:
                {Agent, :start_link,
                 [fn -> :ets.new(config.etag_table, [:named_table, :public, :set]) end]}
            }
          ]
        else
          []
        end

      etag_owner ++
        HTTP.poller_children(
          config,
          instance,
          :ofrep,
          HTTP.evaluations_fetch(__MODULE__, config, config)
        )
    end

    @impl true
    def evaluate_all(%{bulk: true} = config, %Context{} = ctx) do
      cached = etag_lookup(config, ctx)
      headers = HTTP.if_none_match(cached && elem(cached, 0))

      case fetch_evaluations(config, ctx, headers) do
        {:ok, evaluations, response} ->
          etag_store(config, ctx, HTTP.etag(response), evaluations)
          {:ok, evaluations}

        {:not_modified, _} when cached != nil ->
          {:ok, elem(cached, 1)}

        {:not_modified, _} ->
          {:error,
           %HTTP.Error{
             reason: :http_error,
             status: 304,
             message: "304 without a cached response",
             provider: :ofrep
           }}

        {:error, error} ->
          {:error, error}
      end
    end

    def evaluate_all(config, %Context{} = ctx) do
      case fetch_evaluations(config, ctx, []) do
        {:ok, evaluations, _} -> {:ok, evaluations}
        error -> error
      end
    end

    @impl true
    def list_flags(config, ctx) do
      with {:ok, evaluations} <- evaluate_all(config, ctx) do
        {:ok, HTTP.flags_from_evaluations(evaluations, :ofrep)}
      end
    end

    @doc """
    Evaluates one flag with `POST /ofrep/v1/evaluate/flags/{key}`.

    Returns `{:ok, %AshFeatureFlags.Evaluation{}}` (including error
    evaluations for unknown flags or OFREP error codes) or `{:error, error}`
    when the request itself failed.
    """
    @spec evaluate(map(), String.t(), Context.t()) ::
            {:ok, Evaluation.t()} | {:error, HTTP.Error.t()}
    def evaluate(config, key, %Context{} = ctx) do
      key = to_string(key)

      case HTTP.request(config,
             method: :post,
             url: @bulk_path <> "/" <> URI.encode(key, &URI.char_unreserved?/1),
             json: body(config, ctx)
           ) do
        {:ok, %{} = flag, _response} ->
          HTTP.safely(:ofrep, fn -> {:ok, to_evaluation(Map.put_new(flag, "key", key))} end)

        {:ok, _other, _response} ->
          {:error,
           %HTTP.Error{
             reason: :invalid_response,
             message: "expected a flag object",
             provider: :ofrep
           }}

        {:error, %HTTP.Error{status: 404} = error} ->
          {:ok,
           Evaluation.error(
             key,
             :flag_not_found,
             error_details(error.body) || "flag #{key} not found"
           )}

        {:error, %HTTP.Error{status: 400, body: %{"errorCode" => _} = body}} ->
          {:ok, to_evaluation(Map.put_new(body, "key", key))}

        {:not_modified, _} ->
          {:error,
           %HTTP.Error{
             reason: :http_error,
             status: 304,
             message: "unexpected 304",
             provider: :ofrep
           }}

        {:error, error} ->
          {:error, error}
      end
    end

    @doc false
    def fetch_evaluations(%{bulk: true} = config, %Context{} = ctx, headers) do
      case HTTP.request(config,
             method: :post,
             url: @bulk_path,
             json: body(config, ctx),
             headers: headers
           ) do
        {:ok, %{"flags" => flags}, response} when is_list(flags) ->
          HTTP.safely(:ofrep, fn ->
            {:ok, Map.new(flags, fn flag -> {flag["key"], to_evaluation(flag)} end), response}
          end)

        {:ok, _other, _response} ->
          {:error,
           %HTTP.Error{
             reason: :invalid_response,
             message: "response has no flags list",
             provider: :ofrep
           }}

        {:error, %HTTP.Error{status: 400, body: %{"errorCode" => code} = body} = error} ->
          {:error, %{error | message: "#{code}: #{body["errorDetails"]}"}}

        other ->
          other
      end
    end

    def fetch_evaluations(config, %Context{} = ctx, _headers) do
      results =
        config.flags
        |> Task.async_stream(&{&1, evaluate(config, &1, ctx)},
          max_concurrency: config.max_concurrency,
          timeout: config.timeout + config.connect_timeout + 1_000,
          on_timeout: :kill_task
        )
        |> Enum.zip(config.flags)
        |> Enum.map(fn
          {{:ok, result}, _key} ->
            result

          {{:exit, reason}, key} ->
            {key,
             {:error,
              %HTTP.Error{
                reason: :timeout,
                message: "evaluation task exited: #{inspect(reason)}",
                provider: :ofrep
              }}}
        end)

      case Enum.find(results, &match?({_, {:ok, _}}, &1)) do
        nil ->
          {_, {:error, error}} = hd(results)
          {:error, error}

        _ ->
          evaluations =
            Map.new(results, fn
              {key, {:ok, evaluation}} ->
                {key, evaluation}

              {key, {:error, error}} ->
                {key, Evaluation.error(key, :provider_error, Exception.message(error))}
            end)

          {:ok, evaluations, nil}
      end
    end

    @doc """
    The OFREP request body for an evaluation context.

        iex> config = %{tenant_attribute: "tenant", actor_attributes: []}
        iex> ctx = AshFeatureFlags.Context.new(targeting_key: "u1", tenant: "acme", attributes: %{"plan" => "pro"})
        iex> AshFeatureFlags.Store.Ofrep.body(config, ctx)
        %{"context" => %{"targetingKey" => "u1", "tenant" => "acme", "plan" => "pro"}}
    """
    @spec body(map(), Context.t()) :: map()
    def body(config, %Context{} = ctx) do
      context = HTTP.attributes(ctx, config)

      context =
        if ctx.tenant && config.tenant_attribute,
          do: Map.put(context, config.tenant_attribute, to_string(ctx.tenant)),
          else: context

      context =
        if ctx.targeting_key,
          do: Map.put(context, "targetingKey", ctx.targeting_key),
          else: context

      %{"context" => context}
    end

    defp to_evaluation(%{"key" => key, "errorCode" => code} = flag) do
      error =
        case code do
          "FLAG_NOT_FOUND" -> :flag_not_found
          "TYPE_MISMATCH" -> :type_mismatch
          _ -> :general
        end

      %{
        Evaluation.error(key, error, "#{code}: #{flag["errorDetails"]}")
        | metadata: %{"provider" => "ofrep", "error_code" => code}
      }
    end

    defp to_evaluation(%{"key" => key} = flag) do
      HTTP.evaluation(key, flag["value"],
        variant: flag["variant"],
        reason: reason(flag["reason"]),
        version: version(flag["metadata"]),
        metadata: Map.put(flag["metadata"] || %{}, "provider", "ofrep")
      )
    end

    defp version(%{"version" => v}) when is_integer(v), do: v
    defp version(_), do: nil

    defp error_details(%{"errorDetails" => details}) when is_binary(details), do: details
    defp error_details(_), do: nil

    @reasons %{
      "STATIC" => :static,
      "DEFAULT" => :default,
      "TARGETING_MATCH" => :targeting_match,
      "SPLIT" => :split,
      "CACHED" => :cached,
      "STALE" => :cached,
      "DISABLED" => :disabled,
      "ERROR" => :error,
      "UNKNOWN" => :unknown
    }

    defp reason(reason) when is_binary(reason),
      do: Map.get(@reasons, String.upcase(reason), :unknown)

    defp reason(_), do: :unknown

    # -- ETag cache ------------------------------------------------------------

    defp etag_lookup(%{etag_cache: true, etag_table: table}, ctx) do
      if :ets.whereis(table) != :undefined do
        case :ets.lookup(table, Context.hash(ctx)) do
          [{_, etag, evaluations}] -> {etag, evaluations}
          [] -> nil
        end
      end
    rescue
      ArgumentError -> nil
    end

    defp etag_lookup(_, _), do: nil

    defp etag_store(_config, _ctx, nil, _evaluations), do: :ok

    defp etag_store(%{etag_cache: true, etag_table: table} = config, ctx, etag, evaluations) do
      if :ets.whereis(table) != :undefined do
        if :ets.info(table, :size) >= config.etag_cache_size, do: :ets.delete_all_objects(table)
        :ets.insert(table, {Context.hash(ctx), etag, evaluations})
      end

      :ok
    rescue
      ArgumentError -> :ok
    end

    defp etag_store(_, _, _, _), do: :ok
  end
end
