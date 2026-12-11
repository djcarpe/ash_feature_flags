defmodule AshFeatureFlags.Plug.Support do
  @schema [
    instance: [type: :atom, required: true, doc: "The instance module (`use AshFeatureFlags`)."],
    actor: [type: :any, default: :default, doc: "How to find the actor, see `t:resolver/0`."],
    tenant: [type: :any, default: :default, doc: "How to find the tenant, see `t:resolver/0`."],
    context: [
      type: :any,
      default: nil,
      doc:
        "Adjusts the evaluation context: a 2-arity function (or `{m, f, a}`, called with `[conn_or_socket, context | a]`) " <>
          "that receives the conn (or socket) and the `%AshFeatureFlags.Context{}` built so far and returns a new context " <>
          "or a keyword list merged into it."
    ],
    client_context: [
      type: :boolean,
      default: true,
      doc: "Accept evaluation context attributes sent by the client (query, body or join params)."
    ],
    client_targeting_key: [
      type: {:in, [:fallback, :override, :ignore]},
      default: :fallback,
      doc:
        "How a targeting key sent by the client is used: `:fallback` only when none can be derived from the actor, " <>
          "`:override` always, `:ignore` never."
    ],
    filter: [
      type: :any,
      default: nil,
      doc:
        "Which flags are exposed: `nil` (all), a list of keys, or a 1-arity function (or `{m, f, a}`) receiving the key. " <>
          "Hidden flags are reported as not found."
    ],
    authorize: [
      type: :any,
      default: nil,
      doc:
        "Called with the conn (or socket) before anything is evaluated. Return `:ok`/`true` to continue, " <>
          "`false`/`{:error, :forbidden}` for 403, `{:error, :unauthorized}` for 401."
    ],
    cors: [
      type: :any,
      default: false,
      doc:
        "Cross-origin access: `false` (no CORS headers), `true` (any origin, without credentials), " <>
          "a list of allowed origins, or a 1-arity function receiving the origin."
    ],
    heartbeat: [
      type: :pos_integer,
      default: 15_000,
      doc: "SSE: milliseconds between heartbeat comments."
    ],
    retry: [
      type: :pos_integer,
      default: 3_000,
      doc: "SSE: the `retry:` reconnection delay sent to the client."
    ],
    max_duration: [
      type: {:or, [:pos_integer, {:in, [:infinity]}]},
      default: :infinity,
      doc:
        "SSE: close the stream after this many milliseconds (clients reconnect and get a fresh snapshot)."
    ],
    require_targeting_key: [
      type: :boolean,
      default: false,
      doc: "OFREP: answer `400 TARGETING_KEY_MISSING` when the context has no targeting key."
    ],
    event_stream: [
      type: :any,
      default: nil,
      doc:
        "OFREP: a path (relative to the OFREP plug's mount point) of an `AshFeatureFlags.Plug.SSE` endpoint announced in " <>
          "bulk responses as an `eventStreams` entry, so OFREP providers re-fetch on change instead of polling."
    ],
    cache_control: [
      type: :string,
      default: "private, no-cache",
      doc: "The `Cache-Control` header of snapshot and OFREP responses."
    ],
    max_body_length: [
      type: :pos_integer,
      default: 64_000,
      doc: "Largest accepted request body, in bytes."
    ]
  ]

  @moduledoc """
  Shared building blocks of the HTTP and WebSocket delivery layer
  (`AshFeatureFlags.Plug.Snapshot`, `AshFeatureFlags.Plug.OFREP`,
  `AshFeatureFlags.Plug.SSE`, `AshFeatureFlags.Plug` and
  `AshFeatureFlags.Phoenix.Channel`): option validation, building the
  evaluation context of a request or socket, the JSON shape of evaluations,
  snapshots, diffs and ETags.

  Most applications never call it directly, but it is public so custom
  transports can produce exactly the same payloads:

      opts = AshFeatureFlags.Plug.Support.init!(instance: MyApp.Flags)
      ctx = AshFeatureFlags.Plug.Support.context(conn, opts, %{"targetingKey" => "user-1"})
      snapshot = AshFeatureFlags.Plug.Support.snapshot(opts, ctx)
      snapshot.etag    #=> "\\"Zk3...\\""
      snapshot.flags   #=> %{"new_checkout" => %{"key" => "new_checkout", "value" => true, ...}}

  ## Options

  #{Spark.Options.docs(@schema)}

  The guide `documentation/frontend.md`
  describes them with examples.
  """

  alias AshFeatureFlags.{Context, Evaluation, Instance}

  @typedoc """
  How to obtain a value (the actor or the tenant) from a `Plug.Conn` or a
  `Phoenix.Socket`:

    * `:default`: the actor stored by `Ash.PlugHelpers.set_actor/2` (or the
      tenant stored by `Ash.PlugHelpers.set_tenant/2`), else the
      `:current_user` assign (actor) or the `:tenant` assign (tenant)
    * an atom: the assign with that name
    * a 1-arity function receiving the conn or socket
    * `{module, function, args}`: called as `apply(module, function, [conn | args])`
    * `nil`: never set
  """
  @type resolver :: :default | atom() | (term() -> term()) | {module(), atom(), list()} | nil

  @doc "The option schema shared by every plug and the channel."
  def schema, do: @schema

  @doc "Validates options (raises on invalid ones). Returns a map."
  @spec init!(keyword() | map()) :: map()
  def init!(opts) do
    opts
    |> Enum.to_list()
    |> Spark.Options.validate!(@schema)
    |> Map.new()
  end

  # -- context -------------------------------------------------------------------

  @doc """
  Builds the evaluation context for a conn or socket and the context sent by
  the client (an OFREP-style map: `targetingKey` plus attributes).
  """
  @spec context(term(), map(), map() | nil) :: Context.t()
  def context(source, opts, client \\ nil) do
    actor = resolve(opts.actor, source, :actor)
    tenant = resolve(opts.tenant, source, :tenant)
    client = if opts.client_context and is_map(client), do: stringify(client), else: %{}
    {client_key, attributes} = pop_targeting_key(client)

    base = Context.new(actor: actor, tenant: tenant, attributes: attributes)

    targeting_key =
      case {opts.client_targeting_key, base.targeting_key, client_key} do
        {_, derived, nil} -> derived
        {:ignore, derived, _} -> derived
        {:override, _, key} -> to_string(key)
        {:fallback, nil, key} -> to_string(key)
        {:fallback, derived, _} -> derived
      end

    customize(%{base | targeting_key: targeting_key}, source, opts.context)
  end

  defp pop_targeting_key(map) do
    {camel, map} = Map.pop(map, "targetingKey")
    {snake, map} = Map.pop(map, "targeting_key")

    key =
      case camel || snake do
        key when is_binary(key) and key != "" -> key
        key when is_integer(key) -> Integer.to_string(key)
        _ -> nil
      end

    {key, map}
  end

  defp customize(ctx, _source, nil), do: ctx

  defp customize(ctx, source, fun) do
    result =
      case fun do
        fun when is_function(fun, 2) -> fun.(source, ctx)
        {m, f, a} -> apply(m, f, [source, ctx | a])
      end

    case result do
      %Context{} = new -> new
      kw when is_list(kw) -> merge_context(ctx, kw)
      map when is_map(map) -> merge_context(ctx, Map.to_list(map))
    end
  end

  defp merge_context(ctx, kw) do
    Enum.reduce(kw, ctx, fn
      {:attributes, attrs}, acc ->
        %{acc | attributes: Map.merge(acc.attributes, stringify(attrs))}

      {:targeting_key, key}, acc ->
        %{acc | targeting_key: key && to_string(key)}

      {:actor, actor}, acc ->
        %{acc | actor: actor}

      {:tenant, tenant}, acc ->
        %{acc | tenant: tenant}

      _, acc ->
        acc
    end)
  end

  @doc "Resolves an actor or tenant `t:resolver/0` against a conn or socket."
  @spec resolve(resolver(), term(), :actor | :tenant) :: term()
  def resolve(nil, _source, _what), do: nil

  def resolve(:default, source, :actor),
    do: ash_private(source, :actor) || assign(source, :current_user)

  def resolve(:default, source, :tenant),
    do: ash_private(source, :tenant) || assign(source, :tenant)

  def resolve(fun, source, _what) when is_function(fun, 1), do: fun.(source)
  def resolve({m, f, a}, source, _what), do: apply(m, f, [source | a])
  def resolve(name, source, _what) when is_atom(name), do: assign(source, name)

  defp ash_private(%{private: %{ash: %{} = ash}}, key), do: Map.get(ash, key)
  defp ash_private(_, _), do: nil

  defp assign(%{assigns: assigns}, key) when is_map(assigns), do: Map.get(assigns, key)
  defp assign(_, _), do: nil

  @doc "Runs the `:authorize` option. Returns `:ok` or `{:error, :unauthorized | :forbidden}`."
  @spec authorize(term(), map()) :: :ok | {:error, :unauthorized | :forbidden}
  def authorize(_source, %{authorize: nil}), do: :ok

  def authorize(source, %{authorize: fun}) do
    result =
      case fun do
        fun when is_function(fun, 1) -> fun.(source)
        {m, f, a} -> apply(m, f, [source | a])
      end

    case result do
      ok when ok in [:ok, true] -> :ok
      {:ok, _} -> :ok
      {:error, :unauthorized} -> {:error, :unauthorized}
      _ -> {:error, :forbidden}
    end
  end

  @doc "Returns true when the flag `key` may be exposed (the `:filter` option)."
  @spec visible?(map(), String.t()) :: boolean()
  def visible?(%{filter: nil}, _key), do: true
  def visible?(%{filter: keys}, key) when is_list(keys), do: key in Enum.map(keys, &to_string/1)
  def visible?(%{filter: fun}, key) when is_function(fun, 1), do: fun.(key) == true
  def visible?(%{filter: {m, f, a}}, key), do: apply(m, f, [key | a]) == true

  # -- evaluation ----------------------------------------------------------------

  @doc """
  Evaluates every visible flag for the context. Returns `%{key => %Evaluation{}}`.
  Optionally restricted to `keys`.
  """
  @spec evaluate_all(map(), Context.t(), [String.t()] | nil) :: %{String.t() => Evaluation.t()}
  def evaluate_all(opts, %Context{} = ctx, keys \\ nil) do
    opts.instance
    |> Instance.evaluate_all(ctx)
    |> Enum.filter(fn {key, _} -> visible?(opts, key) and (keys == nil or key in keys) end)
    |> Map.new()
  end

  @doc "Evaluates one flag, reporting hidden flags as not found."
  @spec evaluate(map(), String.t(), Context.t()) :: Evaluation.t()
  def evaluate(opts, key, %Context{} = ctx) do
    if visible?(opts, key) do
      Instance.evaluate(opts.instance, key, ctx)
    else
      Evaluation.error(key, :flag_not_found, "flag #{key} not found")
    end
  end

  @doc """
  The JSON form of an evaluation used by the snapshot, SSE and channel
  transports (and the bundled TypeScript client):

      %{"key" => "theme", "value" => "dark", "variant" => "b", "reason" => "TARGETING_MATCH",
        "version" => 3, "ruleId" => "beta"}

  Failed evaluations carry `"errorCode"` (OpenFeature codes such as
  `"TYPE_MISMATCH"`) and `"errorDetails"` and have a `nil` value.
  """
  @spec evaluation_json(Evaluation.t()) :: map()
  def evaluation_json(%Evaluation{} = e) do
    base = %{
      "key" => e.key,
      "value" => e.value,
      "variant" => e.variant,
      "reason" => reason(e.reason),
      "version" => e.version
    }

    base
    |> put_present("ruleId", e.rule_id)
    |> put_present("errorCode", e.error && error_code(e.error))
    |> put_present("errorDetails", e.error && (e.error_message || error_code(e.error)))
  end

  @doc "The OpenFeature reason string of an evaluation reason."
  @spec reason(atom()) :: String.t()
  def reason(reason) when is_atom(reason), do: reason |> Atom.to_string() |> String.upcase()

  @doc "The OpenFeature error code string of an evaluation error."
  @spec error_code(atom()) :: String.t()
  def error_code(error) when is_atom(error), do: error |> Atom.to_string() |> String.upcase()

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc """
  Evaluates and encodes every visible flag: `%{flags: %{key => json}, etag: etag}`.
  """
  @spec snapshot(map(), Context.t(), [String.t()] | nil) :: %{flags: map(), etag: String.t()}
  def snapshot(opts, ctx, keys \\ nil) do
    flags =
      opts |> evaluate_all(ctx, keys) |> Map.new(fn {key, e} -> {key, evaluation_json(e)} end)

    %{flags: flags, etag: etag(flags)}
  end

  @doc """
  A strong ETag (quoted) for any JSON-like term, independent of map ordering.
  """
  @spec etag(term()) :: String.t()
  def etag(term) do
    hash =
      term
      |> canonical()
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> binary_part(0, 18)
      |> Base.url_encode64(padding: false)

    ~s("#{hash}")
  end

  defp canonical(map) when is_map(map) and not is_struct(map),
    do: map |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end) |> Enum.sort()

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(other), do: other

  @doc "The ETag without its quotes (used as SSE event ids)."
  @spec unquote_etag(String.t()) :: String.t()
  def unquote_etag("W/" <> etag), do: unquote_etag(etag)
  def unquote_etag(etag), do: String.trim(etag, "\"")

  @doc """
  Returns true when an `If-None-Match` header value matches `etag` (weak
  comparison, as RFC 9110 requires for `If-None-Match`, and `*`).
  """
  @spec etag_matches?(String.t() | nil, String.t()) :: boolean()
  def etag_matches?(nil, _etag), do: false

  def etag_matches?(header, etag) do
    target = unquote_etag(etag)

    header
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.any?(fn
      "*" -> true
      candidate -> unquote_etag(candidate) == target
    end)
  end

  @doc """
  The difference between two encoded snapshots (`%{key => json}`):
  `{changed, removed}` where `changed` maps keys to their new JSON and
  `removed` lists keys that disappeared.
  """
  @spec diff(map(), map()) :: {map(), [String.t()]}
  def diff(old, new) do
    changed = for {key, json} <- new, Map.get(old, key) != json, into: %{}, do: {key, json}
    removed = for key <- Map.keys(old), not Map.has_key?(new, key), do: key
    {changed, Enum.sort(removed)}
  end

  @doc """
  Re-evaluates the flags touched by change events for `ctx` and merges them
  into `current` (`%{key => json}`). `keys` is `:all` (a `:refreshed` event or
  too many keys) or a list of changed keys. Returns the new encoded state.
  """
  @spec reevaluate(map(), Context.t(), map(), :all | [String.t()], [String.t()] | nil) :: map()
  def reevaluate(opts, ctx, _current, :all, only) do
    opts |> evaluate_all(ctx, only) |> Map.new(fn {key, e} -> {key, evaluation_json(e)} end)
  end

  def reevaluate(opts, ctx, current, keys, only) do
    keys
    |> Enum.filter(&(visible?(opts, &1) and (only == nil or &1 in only)))
    |> Enum.reduce(current, fn key, acc ->
      case Instance.evaluate(opts.instance, key, ctx) do
        %Evaluation{error: :flag_not_found} -> Map.delete(acc, key)
        evaluation -> Map.put(acc, key, evaluation_json(evaluation))
      end
    end)
  end

  @doc """
  Collects the keys of a batch of change events (`:all` when any of them is a
  `:refreshed` event or has no key). Events for another tenant than `tenant`
  are skipped.
  """
  @spec changed_keys([AshFeatureFlags.Event.t()], term()) :: :all | [String.t()]
  def changed_keys(events, tenant) do
    events
    |> Enum.filter(fn event ->
      is_nil(event.tenant) or is_nil(tenant) or to_string(event.tenant) == to_string(tenant)
    end)
    |> Enum.reduce_while([], fn
      %{type: :refreshed}, _ -> {:halt, :all}
      %{key: nil}, _ -> {:halt, :all}
      %{key: key}, acc -> {:cont, [key | acc]}
    end)
    |> case do
      :all -> :all
      keys -> keys |> Enum.uniq() |> Enum.reverse()
    end
  end

  @doc "Parses a comma-separated `keys` parameter (or list) into a list of keys, or nil."
  @spec parse_keys(term()) :: [String.t()] | nil
  def parse_keys(nil), do: nil
  def parse_keys(""), do: nil

  def parse_keys(keys) when is_list(keys),
    do: keys |> Enum.map(&to_string/1) |> Enum.reject(&(&1 == ""))

  def parse_keys(keys) when is_binary(keys),
    do: keys |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  def parse_keys(_), do: nil

  @doc false
  def stringify(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
  def stringify(list) when is_list(list), do: list |> Map.new() |> stringify()
  def stringify(_), do: %{}
end
