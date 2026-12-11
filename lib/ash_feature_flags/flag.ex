defmodule AshFeatureFlags.Flag do
  @moduledoc """
  The normalized, store-agnostic definition of a feature flag.

  Every store (the Ash resource store, the in-memory store and every remote
  provider) produces `%AshFeatureFlags.Flag{}` structs, and the evaluator only
  ever works with them. See `documentation/design.md` for the meaning of each
  field.

      iex> flag = AshFeatureFlags.Flag.new(key: "new_checkout", enabled: true)
      iex> {flag.default_variant, flag.off_variant, AshFeatureFlags.Flag.validate(flag)}
      {"on", "off", :ok}
  """

  alias AshFeatureFlags.Rule

  @kinds [:boolean, :string, :number, :json]
  @key_regex ~r/^[A-Za-z0-9_.:\-]+$/

  @type kind :: :boolean | :string | :number | :json
  @type t :: %__MODULE__{
          key: String.t(),
          description: String.t() | nil,
          enabled: boolean(),
          kind: kind(),
          variants: %{optional(String.t()) => term()},
          default_variant: String.t() | nil,
          off_variant: String.t() | nil,
          rollout: %{optional(String.t()) => number()} | nil,
          rules: [Rule.t()],
          salt: String.t() | nil,
          tags: [String.t()],
          archived: boolean(),
          version: non_neg_integer(),
          metadata: map(),
          source: atom(),
          updated_at: DateTime.t() | nil
        }

  defstruct key: nil,
            description: nil,
            enabled: false,
            kind: :boolean,
            variants: %{"on" => true, "off" => false},
            default_variant: "on",
            off_variant: "off",
            rollout: nil,
            rules: [],
            salt: nil,
            tags: [],
            archived: false,
            version: 1,
            metadata: %{},
            source: :memory,
            updated_at: nil

  @doc "The value kinds a flag may have."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The regex every flag key must match."
  @spec key_regex() :: Regex.t()
  def key_regex, do: @key_regex

  @doc "Default variants for a kind."
  @spec default_variants(kind()) :: map()
  def default_variants(:boolean), do: %{"on" => true, "off" => false}
  def default_variants(_), do: %{}

  @doc """
  Builds a flag from a map or keyword list, filling in defaults for the kind.

  Accepts atom or string keys, so it is used both for user-provided maps and
  for decoding JSON from providers or the cache.
  """
  @spec new(map() | keyword()) :: t()
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    get = fn field, default -> fetch_any(attrs, field, default) end
    kind = to_kind(get.(:kind, :boolean))
    variants = normalize_variants(get.(:variants, nil), kind)
    default_variant = get.(:default_variant, nil) || default_for(:default_variant, kind, variants)
    off_variant = get.(:off_variant, nil) || default_for(:off_variant, kind, variants)

    %__MODULE__{
      key: to_string(get.(:key, nil)),
      description: get.(:description, nil),
      enabled: get.(:enabled, false) == true,
      kind: kind,
      variants: variants,
      default_variant: stringify(default_variant),
      off_variant: stringify(off_variant),
      rollout: normalize_weights(get.(:rollout, nil)),
      rules: (get.(:rules, nil) || []) |> List.wrap() |> Enum.map(&Rule.new/1),
      salt: get.(:salt, nil),
      tags: (get.(:tags, nil) || []) |> List.wrap() |> Enum.map(&to_string/1),
      archived: get.(:archived, false) == true,
      version: get.(:version, 1) || 1,
      metadata: get.(:metadata, %{}) || %{},
      source: to_source(get.(:source, :memory)),
      updated_at: get.(:updated_at, nil) |> to_datetime()
    }
  end

  @doc """
  Builds a flag from a record of a resource that uses `AshFeatureFlags.Resource`
  (or any map with the same fields).
  """
  @spec from_record(map()) :: t()
  def from_record(record) do
    fields = [
      :key,
      :description,
      :enabled,
      :kind,
      :variants,
      :default_variant,
      :off_variant,
      :rollout,
      :rules,
      :salt,
      :tags,
      :archived,
      :version,
      :metadata,
      :updated_at
    ]

    attrs =
      Enum.reduce(fields, %{source: :ash}, fn field, acc ->
        case Map.get(record, field) do
          %Ash.NotLoaded{} -> acc
          %Ash.ForbiddenField{} -> acc
          nil -> acc
          value -> Map.put(acc, field, value)
        end
      end)

    new(attrs)
  end

  # `to_map/1` writes `updated_at` as ISO-8601, so `new/1` must read it back
  # (events decoded by propagation adapters and JSON caches go through here).
  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp to_datetime(string) when is_binary(string) do
    case DateTime.from_iso8601(string) do
      {:ok, dt, _offset} ->
        dt

      _ ->
        case NaiveDateTime.from_iso8601(string) do
          {:ok, ndt} -> DateTime.from_naive!(ndt, "Etc/UTC")
          _ -> nil
        end
    end
  end

  defp to_datetime(_), do: nil

  @doc "Converts a flag into a JSON-friendly map (string keys)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = flag) do
    %{
      "key" => flag.key,
      "description" => flag.description,
      "enabled" => flag.enabled,
      "kind" => Atom.to_string(flag.kind),
      "variants" => flag.variants,
      "default_variant" => flag.default_variant,
      "off_variant" => flag.off_variant,
      "rollout" => flag.rollout,
      "rules" => Enum.map(flag.rules, &Rule.to_map/1),
      "salt" => flag.salt,
      "tags" => flag.tags,
      "archived" => flag.archived,
      "version" => flag.version,
      "metadata" => flag.metadata,
      "source" => Atom.to_string(flag.source),
      "updated_at" => flag.updated_at && DateTime.to_iso8601(flag.updated_at)
    }
  end

  @doc """
  Validates a flag definition. Returns `:ok` or `{:error, [{field, message}]}`.

  Used by the resource extension on every write and by `Store.Memory.put/2`.
  """
  @spec validate(t()) :: :ok | {:error, [{atom(), String.t()}]}
  def validate(%__MODULE__{} = flag) do
    errors =
      []
      |> check(is_binary(flag.key) and flag.key != "" and Regex.match?(@key_regex, flag.key),
        key: "must contain only letters, digits, `_`, `.`, `:` and `-`"
      )
      |> check(flag.kind in @kinds, kind: "must be one of #{inspect(@kinds)}")
      |> check(is_map(flag.variants) and map_size(flag.variants) > 0,
        variants: "must define at least one variant"
      )
      |> check(variant?(flag, flag.default_variant),
        default_variant: "must be one of the flag's variants"
      )
      |> check(variant?(flag, flag.off_variant),
        off_variant: "must be one of the flag's variants"
      )
      |> check_values(flag)
      |> check_weights(:rollout, flag.rollout, flag)
      |> check_rules(flag)

    case Enum.reverse(errors) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  @doc "Returns true when `value` has the type demanded by `kind`."
  @spec value_matches_kind?(term(), term()) :: boolean()
  def value_matches_kind?(:boolean, value), do: is_boolean(value)
  def value_matches_kind?(:string, value), do: is_binary(value)
  def value_matches_kind?(:number, value), do: is_number(value)
  def value_matches_kind?(:json, _value), do: true
  def value_matches_kind?(_, _), do: false

  @doc "A stable hash of everything that affects evaluation. Used to detect provider changes."
  @spec fingerprint(t()) :: String.t()
  def fingerprint(%__MODULE__{} = flag) do
    flag
    |> to_map()
    |> Map.drop(["updated_at", "version", "source", "metadata"])
    |> canonical()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical(map) when is_map(map),
    do: map |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end) |> Enum.sort()

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(other), do: other

  defp variant?(flag, name),
    do: is_binary(name) and is_map(flag.variants) and Map.has_key?(flag.variants, name)

  defp check(errors, true, _error), do: errors
  defp check(errors, _false, [error]), do: [error | errors]

  defp check_values(errors, %{variants: variants, kind: kind}) when is_map(variants) do
    bad = for {name, value} <- variants, not value_matches_kind?(kind, value), do: name

    case bad do
      [] ->
        errors

      names ->
        [
          {:variants, "values of #{Enum.join(Enum.sort(names), ", ")} are not of kind #{kind}"}
          | errors
        ]
    end
  end

  defp check_values(errors, _), do: errors

  defp check_weights(errors, _field, nil, _flag), do: errors

  defp check_weights(errors, field, weights, flag) when is_map(weights) do
    cond do
      Enum.any?(weights, fn {name, w} -> not variant?(flag, name) or not is_number(w) or w < 0 end) ->
        [{field, "must map existing variants to non-negative numbers"} | errors]

      abs(Enum.sum(Map.values(weights)) - 100) > 0.0005 ->
        [{field, "weights must add up to 100"} | errors]

      true ->
        errors
    end
  end

  defp check_weights(errors, field, _, _),
    do: [{field, "must be a map of variant => weight"} | errors]

  defp check_rules(errors, flag) do
    flag.rules
    |> Enum.with_index()
    |> Enum.reduce(errors, fn {rule, index}, acc ->
      case Rule.validate(rule) do
        :ok -> acc
        {:error, message} -> [{:rules, "rule #{index + 1}: #{message}"} | acc]
      end
      |> then(fn acc ->
        cond do
          rule.variant && not variant?(flag, rule.variant) ->
            [{:rules, "rule #{index + 1}: serves unknown variant #{inspect(rule.variant)}"} | acc]

          rule.rollout ->
            case check_weights([], :rules, rule.rollout, flag) do
              [] -> acc
              [{_, message}] -> [{:rules, "rule #{index + 1}: rollout #{message}"} | acc]
            end

          true ->
            acc
        end
      end)
    end)
  end

  defp normalize_variants(nil, kind), do: default_variants(kind)

  defp normalize_variants(variants, _kind) when is_map(variants),
    do: Map.new(variants, fn {k, v} -> {to_string(k), v} end)

  defp normalize_variants(variants, _kind) when is_list(variants),
    do: Map.new(variants, fn {k, v} -> {to_string(k), v} end)

  # left as is so validate/1 reports it instead of new/1 crashing
  defp normalize_variants(other, _kind), do: other

  # Boolean flags use "on"/"off"; with custom names, the variant serving
  # true (default) or false (off) is used instead.
  defp default_for(_, _, variants) when not is_map(variants), do: nil

  defp default_for(:default_variant, :boolean, variants),
    do: boolean_default(variants, "on", true)

  defp default_for(:off_variant, :boolean, variants), do: boolean_default(variants, "off", false)
  defp default_for(_, _, variants), do: variants |> Map.keys() |> Enum.sort() |> List.first()

  defp boolean_default(variants, name, value) do
    cond do
      map_size(variants) == 0 or Map.has_key?(variants, name) ->
        name

      found = variants |> Enum.sort() |> Enum.find(fn {_, v} -> v == value end) ->
        elem(found, 0)

      true ->
        name
    end
  end

  @doc """
  Normalizes rollout weights: keys become strings, an empty map or list becomes
  `nil` (no rollout). Anything else is returned as is so `validate/1` can
  report it.
  """
  @spec normalize_weights(term()) :: %{optional(String.t()) => term()} | nil | term()
  def normalize_weights(nil), do: nil

  def normalize_weights(weights) when is_map(weights) or is_list(weights) do
    case Map.new(weights, fn {k, v} -> {to_string(k), v} end) do
      empty when map_size(empty) == 0 -> nil
      map -> map
    end
  end

  def normalize_weights(other), do: other

  defp to_kind(kind) when kind in @kinds, do: kind

  defp to_kind(kind) when is_binary(kind) do
    Enum.find(@kinds, :json, &(Atom.to_string(&1) == kind))
  end

  defp to_kind(_), do: :json

  defp to_source(source) when is_atom(source), do: source

  defp to_source(source) when is_binary(source) do
    String.to_existing_atom(source)
  rescue
    ArgumentError -> :unknown
  end

  defp stringify(nil), do: nil
  defp stringify(value), do: to_string(value)

  @doc false
  def fetch_any(map, field, default) when is_atom(field) do
    case Map.fetch(map, field) do
      {:ok, value} ->
        value

      :error ->
        case Map.fetch(map, Atom.to_string(field)) do
          {:ok, value} -> value
          :error -> default
        end
    end
  end
end
