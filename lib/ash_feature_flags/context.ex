defmodule AshFeatureFlags.Context do
  @moduledoc """
  The evaluation context: who is asking, in which tenant, with which attributes.

  `new/1` accepts a keyword list, a map or an existing context:

      AshFeatureFlags.Context.new(actor: user, tenant: "acme", attributes: %{"country" => "NL"})

  When no `targeting_key` is given it is derived from the actor's primary key
  (Ash resources) or its `:id`, so percentage rollouts are stable per user.
  """

  @type t :: %__MODULE__{
          targeting_key: String.t() | nil,
          actor: term(),
          tenant: term(),
          attributes: map()
        }

  defstruct targeting_key: nil, actor: nil, tenant: nil, attributes: %{}

  @spec new(t() | keyword() | map() | nil) :: t()
  def new(nil), do: %__MODULE__{}
  def new(%__MODULE__{} = ctx), do: ctx
  def new(opts) when is_list(opts), do: opts |> Map.new() |> new()

  def new(opts) when is_map(opts) do
    get = fn field -> AshFeatureFlags.Flag.fetch_any(opts, field, nil) end
    actor = get.(:actor)
    attributes = (get.(:attributes) || %{}) |> stringify_keys()

    targeting_key =
      get.(:targeting_key) || get.(:targetingKey) || Map.get(attributes, "targeting_key") ||
        derive_key(actor)

    %__MODULE__{
      targeting_key: targeting_key && to_string(targeting_key),
      actor: actor,
      tenant: get.(:tenant),
      attributes: Map.delete(attributes, "targeting_key")
    }
  end

  @doc """
  Resolves an attribute path for rule conditions.

  `targeting_key`, `tenant`, `actor.<path>` and dotted paths into `attributes`.
  """
  @spec get(t(), String.t()) :: term()
  def get(%__MODULE__{targeting_key: key}, "targeting_key"), do: key
  def get(%__MODULE__{tenant: tenant}, "tenant"), do: tenant && to_string(tenant)
  def get(%__MODULE__{actor: actor}, "actor." <> path), do: dig(actor, String.split(path, "."))

  def get(%__MODULE__{attributes: attrs}, path) do
    case Map.fetch(attrs, path) do
      {:ok, value} -> value
      :error -> dig(attrs, String.split(path, "."))
    end
  end

  @doc "A short stable hash of the parts of the context that affect evaluation."
  @spec hash(t()) :: String.t()
  def hash(%__MODULE__{} = ctx) do
    actor_part =
      case ctx.actor do
        nil -> nil
        %{__struct__: mod} = actor -> {mod, derive_key(actor)}
        other -> other
      end

    {ctx.targeting_key, ctx.tenant, actor_part, ctx.attributes |> Enum.sort()}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> binary_part(0, 12)
    |> Base.url_encode64(padding: false)
  end

  @doc "A JSON-friendly view of the context, used by remote providers."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = ctx) do
    ctx.attributes
    |> Map.new(fn {k, v} -> {k, jsonable(v)} end)
    |> maybe_put("targeting_key", ctx.targeting_key)
    |> maybe_put("tenant", ctx.tenant && to_string(ctx.tenant))
  end

  @doc "Builds a context from a JSON-style map sent by a client (OFREP, SSE query, GraphQL)."
  @spec from_client(map() | nil, keyword()) :: t()
  def from_client(map, base \\ [])

  def from_client(nil, base), do: new(base)

  def from_client(map, base) when is_map(map) do
    map = stringify_keys(map)
    {key, attrs} = Map.pop(map, "targeting_key", Map.get(map, "targetingKey"))
    attrs = Map.delete(attrs, "targetingKey")
    base = Map.new(base)
    merged = Map.merge(stringify_keys(Map.get(base, :attributes) || %{}), attrs)

    base
    |> Map.put(:attributes, merged)
    |> then(fn b -> if key, do: Map.put(b, :targeting_key, key), else: b end)
    |> new()
  end

  defp derive_key(nil), do: nil

  defp derive_key(%{__struct__: mod} = actor) do
    pkey =
      if Code.ensure_loaded?(mod) and function_exported?(mod, :spark_dsl_config, 0) do
        Ash.Resource.Info.primary_key(mod)
      else
        [:id]
      end

    case Enum.map(pkey, &Map.get(actor, &1)) do
      [nil] -> nil
      [value] -> to_string(value)
      values -> if Enum.any?(values, &is_nil/1), do: nil, else: Enum.map_join(values, ":", &to_string/1)
    end
  end

  defp derive_key(%{id: id}) when not is_nil(id), do: to_string(id)
  defp derive_key(%{"id" => id}) when not is_nil(id), do: to_string(id)
  defp derive_key(_), do: nil

  defp dig(nil, _), do: nil
  defp dig(value, []), do: value

  defp dig(%{} = map, [segment | rest]) do
    value =
      case Map.fetch(map, segment) do
        {:ok, v} ->
          v

        :error ->
          try do
            Map.get(map, String.to_existing_atom(segment))
          rescue
            ArgumentError -> nil
          end
      end

    dig(value, rest)
  end

  defp dig(_, _), do: nil

  defp stringify_keys(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
  defp stringify_keys(list) when is_list(list), do: list |> Map.new() |> stringify_keys()

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp jsonable(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp jsonable(%Date{} = d), do: Date.to_iso8601(d)
  defp jsonable(atom) when is_atom(atom) and atom not in [nil, true, false], do: Atom.to_string(atom)
  defp jsonable(%{__struct__: _} = s), do: inspect(s)
  defp jsonable(other), do: other
end

defmodule AshFeatureFlags.Evaluation do
  @moduledoc """
  The result of evaluating one flag for one context.

  `reason` follows the OpenFeature vocabulary: `:static` (no targeting, no split),
  `:default` (enabled but nothing matched; fallthrough variant), `:targeting_match`,
  `:split` (percentage rollout), `:disabled` (served the off variant), `:cached`
  and `:error`.
  """

  @type reason :: :static | :default | :targeting_match | :split | :disabled | :cached | :error | :unknown
  @type error :: :flag_not_found | :type_mismatch | :provider_error | :general | nil

  @type t :: %__MODULE__{
          key: String.t(),
          value: term(),
          variant: String.t() | nil,
          reason: reason(),
          rule_id: String.t() | nil,
          version: non_neg_integer() | nil,
          error: error(),
          error_message: String.t() | nil,
          metadata: map()
        }

  defstruct key: nil,
            value: nil,
            variant: nil,
            reason: :unknown,
            rule_id: nil,
            version: nil,
            error: nil,
            error_message: nil,
            metadata: %{}

  def error(key, error, message \\ nil) do
    %__MODULE__{key: key, reason: :error, error: error, error_message: message}
  end

  def error?(%__MODULE__{error: nil}), do: false
  def error?(%__MODULE__{}), do: true

  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = e) do
    %{
      "key" => e.key,
      "value" => e.value,
      "variant" => e.variant,
      "reason" => e.reason |> Atom.to_string() |> String.upcase(),
      "rule_id" => e.rule_id,
      "version" => e.version,
      "error" => e.error && e.error |> Atom.to_string() |> String.upcase(),
      "error_message" => e.error_message
    }
  end
end

defmodule AshFeatureFlags.Event do
  @moduledoc """
  A change to a flag, as dispatched to local subscribers and propagated across
  nodes. Subscribers receive `{:ash_feature_flags, instance, %AshFeatureFlags.Event{}}`.
  """

  @type type :: :created | :updated | :deleted | :refreshed
  @type t :: %__MODULE__{
          id: String.t(),
          instance: module(),
          type: type(),
          key: String.t() | nil,
          version: non_neg_integer() | nil,
          flag: AshFeatureFlags.Flag.t() | nil,
          tenant: term(),
          origin: node(),
          at: DateTime.t()
        }

  defstruct [:id, :instance, :type, :key, :version, :flag, :tenant, :origin, :at]

  def new(instance, type, attrs \\ []) do
    struct!(
      %__MODULE__{
        id: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
        instance: instance,
        type: type,
        origin: node(),
        at: DateTime.utc_now()
      },
      attrs
    )
  end

  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = e) do
    %{
      "id" => e.id,
      "type" => Atom.to_string(e.type),
      "key" => e.key,
      "version" => e.version,
      "at" => DateTime.to_iso8601(e.at)
    }
  end
end
