if Code.ensure_loaded?(Req) do
  defmodule AshFeatureFlags.Store.HTTP do
    @common [
      instance: [type: :atom, default: nil, doc: false],
      base_url: [type: :string, doc: "Base URL of the provider API."],
      timeout: [type: :pos_integer, default: 5_000, doc: "Receive timeout in milliseconds."],
      connect_timeout: [
        type: :pos_integer,
        default: 5_000,
        doc: "Connect timeout in milliseconds."
      ],
      headers: [type: :any, default: [], doc: "Extra request headers, a list of `{name, value}`."],
      req_options: [
        type: :keyword_list,
        default: [],
        doc:
          "Merged into the `Req` request last (e.g. `plug: {Req.Test, MyStub}` or `retry: :transient`)."
      ],
      poll_interval: [
        type: {:or, [:pos_integer, {:in, [nil]}]},
        default: nil,
        doc: "When set, poll the provider every N milliseconds and publish change events."
      ],
      poll_context: [
        type: :any,
        default: [],
        doc: "Evaluation context the poller evaluates with."
      ],
      actor_attributes: [
        type: {:list, :atom},
        default: [],
        doc:
          "Fields of the context's actor copied into the provider attributes (e.g. `[:email, :role]`)."
      ]
    ]

    @moduledoc """
    Shared plumbing for the HTTP provider stores (`Store.LaunchDarkly`,
    `Store.Unleash`, `Store.Flagsmith`, `Store.PostHog`, `Store.Ofrep`).

    It builds `Req` requests from the common options, decodes JSON without
    raising, turns every failure (timeouts, connection errors, non-2xx
    statuses, malformed JSON) into an `AshFeatureFlags.Store.HTTP.Error`, maps
    an `AshFeatureFlags.Context` to JSON-friendly attributes and wires the
    optional `AshFeatureFlags.Store.Poller`.

    Every provider store accepts these common options:

    #{Spark.Options.docs(Keyword.delete(@common, :instance))}

    Example (building a custom store on top of it):

        {:ok, config} = AshFeatureFlags.Store.HTTP.validate([base_url: "https://flags.example.com"], [])

        case AshFeatureFlags.Store.HTTP.request(config, method: :get, url: "/flags") do
          {:ok, json, _response} -> json
          {:not_modified, _response} -> :unchanged
          {:error, %AshFeatureFlags.Store.HTTP.Error{} = error} -> Exception.message(error)
        end
    """

    alias AshFeatureFlags.{Context, Evaluation, Flag}

    defmodule Error do
      @moduledoc """
      A failed provider request. `reason` is one of `:timeout`, `:transport`,
      `:unauthorized` (401/403), `:not_found` (404), `:rate_limited` (429),
      `:server_error` (5xx), `:http_error` (other statuses), `:invalid_json`,
      `:invalid_response`, `:quota_limited` or `:exception`.

          %AshFeatureFlags.Store.HTTP.Error{reason: :timeout, message: "request timed out"}
      """
      defexception [:reason, :status, :body, :message, :provider]

      @type t :: %__MODULE__{
              reason: atom(),
              status: non_neg_integer() | nil,
              body: term(),
              message: String.t() | nil,
              provider: atom() | nil
            }

      @impl true
      def message(%__MODULE__{} = e) do
        prefix = if e.provider, do: "#{e.provider}: ", else: ""
        status = if e.status, do: " (HTTP #{e.status})", else: ""
        "#{prefix}#{e.message || e.reason}#{status}"
      end
    end

    @typedoc "Validated store options, as a map."
    @type config :: %{optional(atom()) => term()}

    @doc "Merges the common options with a store's own schema."
    @spec schema(keyword()) :: keyword()
    def schema(specific), do: Keyword.merge(@common, specific)

    @doc "Validates `opts` against the common schema merged with `specific`."
    @spec validate(keyword(), keyword()) :: {:ok, config()} | {:error, Exception.t()}
    def validate(opts, specific) do
      case Spark.Options.validate(opts, schema(specific)) do
        {:ok, validated} -> {:ok, Map.new(validated)}
        {:error, error} -> {:error, error}
      end
    end

    @doc """
    Runs a request built from the store config. Never raises.

    Returns `{:ok, decoded_json, response}` for 2xx responses,
    `{:not_modified, response}` for 304, and `{:error, %Error{}}` otherwise.
    """
    @spec request(config(), keyword()) ::
            {:ok, term(), Req.Response.t()}
            | {:not_modified, Req.Response.t()}
            | {:error, Error.t()}
    def request(config, opts) do
      provider = Map.get(config, :provider)

      req =
        Req.new(
          base_url: config.base_url,
          receive_timeout: config.timeout,
          connect_options: [timeout: config.connect_timeout],
          retry: false,
          decode_body: false,
          headers: Map.get(config, :headers, [])
        )
        |> Req.merge(Map.get(config, :req_options, []))

      case Req.request(req, opts) do
        {:ok, %Req.Response{status: 304} = response} ->
          {:not_modified, response}

        {:ok, %Req.Response{status: status, body: body} = response} when status in 200..299 ->
          case decode(body) do
            {:ok, json} ->
              {:ok, json, response}

            {:error, message} ->
              {:error,
               %Error{reason: :invalid_json, status: status, message: message, provider: provider}}
          end

        {:ok, %Req.Response{status: status, body: body}} ->
          decoded =
            case decode(body) do
              {:ok, json} -> json
              _ -> body
            end

          {:error,
           %Error{
             reason: status_reason(status),
             status: status,
             body: decoded,
             message: status_message(status),
             provider: provider
           }}

        {:error, %Req.TransportError{reason: :timeout}} ->
          {:error, %Error{reason: :timeout, message: "request timed out", provider: provider}}

        {:error, %{__exception__: true} = exception} ->
          {:error,
           %Error{reason: :transport, message: Exception.message(exception), provider: provider}}

        {:error, other} ->
          {:error, %Error{reason: :transport, message: inspect(other), provider: provider}}
      end
    rescue
      exception ->
        {:error,
         %Error{
           reason: :exception,
           message: Exception.message(exception),
           provider: Map.get(config, :provider)
         }}
    catch
      :exit, reason ->
        {:error,
         %Error{
           reason: :exception,
           message: "exit: #{inspect(reason)}",
           provider: Map.get(config, :provider)
         }}
    end

    defp decode(""), do: {:ok, nil}
    defp decode(nil), do: {:ok, nil}

    defp decode(body) when is_binary(body) do
      case Jason.decode(body) do
        {:ok, json} -> {:ok, json}
        {:error, error} -> {:error, "malformed JSON: " <> Exception.message(error)}
      end
    end

    defp decode(body), do: {:ok, body}

    defp status_reason(status) when status in [401, 403], do: :unauthorized
    defp status_reason(404), do: :not_found
    defp status_reason(429), do: :rate_limited
    defp status_reason(status) when status >= 500, do: :server_error
    defp status_reason(_), do: :http_error

    defp status_message(status) when status in [401, 403], do: "unauthorized, check the API key"
    defp status_message(404), do: "not found"
    defp status_message(429), do: "rate limited"
    defp status_message(status) when status >= 500, do: "provider server error"
    defp status_message(_), do: "unexpected response"

    @doc """
    Runs `fun`, turning any exception raised while interpreting a provider
    response (valid JSON with an unexpected shape) into an error tuple.
    """
    @spec safely(atom(), (-> result)) :: result | {:error, Error.t()} when result: term()
    def safely(provider, fun) do
      fun.()
    rescue
      exception ->
        {:error,
         %Error{
           reason: :invalid_response,
           message: "unexpected response: " <> Exception.message(exception),
           provider: provider
         }}
    end

    @doc "Returns the response's `ETag` header, or nil."
    @spec etag(Req.Response.t() | nil) :: String.t() | nil
    def etag(nil), do: nil

    def etag(%Req.Response{} = response) do
      case Req.Response.get_header(response, "etag") do
        [etag | _] -> etag
        [] -> nil
      end
    end

    @doc "`If-None-Match` header list for an ETag (empty when nil)."
    @spec if_none_match(String.t() | nil) :: [{String.t(), String.t()}]
    def if_none_match(nil), do: []
    def if_none_match(etag), do: [{"if-none-match", etag}]

    @doc """
    The context's attributes as a JSON-friendly map, plus the configured
    `actor_attributes` read from the actor. Excludes the targeting key and the
    tenant, which every provider maps to its own identity fields.
    """
    @spec attributes(Context.t(), config()) :: %{String.t() => term()}
    def attributes(%Context{} = ctx, config) do
      from_actor =
        case ctx.actor do
          actor when is_map(actor) ->
            for field <- Map.get(config, :actor_attributes, []),
                value = Map.get(actor, field, Map.get(actor, Atom.to_string(field))),
                not is_nil(value),
                into: %{},
                do: {Atom.to_string(field), jsonable(value)}

          _ ->
            %{}
        end

      ctx.attributes
      |> Map.new(fn {k, v} -> {to_string(k), jsonable(v)} end)
      |> Map.merge(from_actor)
    end

    @doc "Converts a term into something `Jason` can encode."
    @spec jsonable(term()) :: term()
    def jsonable(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
    def jsonable(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
    def jsonable(%Date{} = d), do: Date.to_iso8601(d)
    def jsonable(%Decimal{} = d), do: Decimal.to_string(d)
    def jsonable(%{__struct__: _} = s), do: inspect(s)

    def jsonable(atom) when is_atom(atom) and atom not in [nil, true, false],
      do: Atom.to_string(atom)

    def jsonable(map) when is_map(map),
      do: Map.new(map, fn {k, v} -> {to_string(k), jsonable(v)} end)

    def jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
    def jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()
    def jsonable(other), do: other

    @doc "Builds a successful evaluation."
    @spec evaluation(String.t(), term(), keyword()) :: Evaluation.t()
    def evaluation(key, value, fields \\ []) do
      struct!(%Evaluation{key: key, value: value, reason: :unknown}, fields)
    end

    @doc """
    Read-only flag snapshots built from remote evaluations, for `list_flags/2`
    (the dashboard and `Instance.list_flags/2`). Each flag serves the value
    the provider returned for the context; `metadata` keeps the reason and the
    provider's own metadata.
    """
    @spec flags_from_evaluations(%{String.t() => Evaluation.t()}, atom()) :: [Flag.t()]
    def flags_from_evaluations(evaluations, source) do
      evaluations
      |> Enum.reject(fn {_key, evaluation} -> Evaluation.error?(evaluation) end)
      |> Enum.map(fn {key, %Evaluation{} = e} -> flag_from_evaluation(key, e, source) end)
      |> Enum.sort_by(& &1.key)
    end

    defp flag_from_evaluation(key, %Evaluation{} = e, source) do
      metadata = %{
        "evaluated" => true,
        "reason" => Atom.to_string(e.reason),
        "provider" => e.metadata
      }

      base = [key: key, source: source, metadata: metadata, version: e.version || 1]

      case e.value do
        bool when is_boolean(bool) ->
          Flag.new(
            base ++ [kind: :boolean, enabled: bool, variants: %{"on" => true, "off" => false}]
          )

        value ->
          variant = e.variant || "value"

          kind =
            cond do
              is_binary(value) -> :string
              is_number(value) -> :number
              true -> :json
            end

          Flag.new(
            base ++
              [
                kind: kind,
                enabled: e.reason != :disabled,
                variants: %{variant => value},
                default_variant: variant,
                off_variant: variant
              ]
          )
      end
    end

    @doc """
    Children for a store: the poller when `poll_interval` is set.

    `fetch` is the poller's fetch function (see `AshFeatureFlags.Store.Poller`).
    """
    @spec poller_children(config(), module(), atom(), AshFeatureFlags.Store.Poller.fetch()) :: [
            Supervisor.child_spec()
          ]
    def poller_children(config, instance, source, fetch) do
      case config.poll_interval do
        nil ->
          []

        interval ->
          [
            {AshFeatureFlags.Store.Poller,
             instance: instance,
             interval: interval,
             source: source,
             tenant: Context.new(config.poll_context).tenant,
             fetch: fetch}
          ]
      end
    end

    @doc """
    A poller fetch function for a store module that exports
    `fetch_evaluations(state, ctx, headers)` (all the HTTP stores). It sends the
    last `ETag` as `If-None-Match`, so unchanged providers answer 304.
    """
    @spec evaluations_fetch(module(), term(), config()) :: AshFeatureFlags.Store.Poller.fetch()
    def evaluations_fetch(store, state, config) do
      ctx = Context.new(config.poll_context)

      fn meta ->
        case store.fetch_evaluations(state, ctx, if_none_match(meta[:etag])) do
          {:ok, evaluations, response} ->
            {:ok, AshFeatureFlags.Store.Poller.fingerprints(evaluations),
             Map.put(meta, :etag, etag(response))}

          {:not_modified, _response} ->
            {:not_modified, meta}

          {:error, error} ->
            {:error, error, meta}
        end
      end
    end

    @doc "Capabilities shared by the remote provider stores."
    @spec remote_capabilities(config()) :: [AshFeatureFlags.Store.capability()]
    def remote_capabilities(config) do
      [:remote_evaluation, :list] ++ if(config.poll_interval, do: [:watch], else: [])
    end
  end
end
