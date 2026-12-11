defmodule AshFeatureFlags.Rule do
  @moduledoc """
  An ordered targeting rule. The first rule whose conditions match serves its
  `variant`, or splits traffic with its `rollout` weights.

      %{
        "id" => "staff",
        "match" => "all",
        "conditions" => [%{"attribute" => "email", "operator" => "ends_with", "values" => ["@acme.com"]}],
        "variant" => "on"
      }

  A rule with no conditions always matches, which makes it a catch-all.
  """

  alias AshFeatureFlags.Condition

  @type t :: %__MODULE__{
          id: String.t() | nil,
          description: String.t() | nil,
          match: :all | :any,
          conditions: [Condition.t()],
          variant: String.t() | nil,
          rollout: %{optional(String.t()) => number()} | nil,
          bucket_by: String.t()
        }

  defstruct id: nil,
            description: nil,
            match: :all,
            conditions: [],
            variant: nil,
            rollout: nil,
            bucket_by: "targeting_key"

  @doc "Builds a rule from a map (atom or string keys) or keyword list."
  @spec new(t() | map() | keyword()) :: t()
  def new(%__MODULE__{} = rule), do: rule
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    get = fn field, default -> AshFeatureFlags.Flag.fetch_any(attrs, field, default) end

    %__MODULE__{
      id: get.(:id, nil) |> maybe_string(),
      description: get.(:description, nil),
      match: if(to_string(get.(:match, "all")) == "any", do: :any, else: :all),
      conditions: get.(:conditions, []) |> List.wrap() |> Enum.map(&Condition.new/1),
      variant: get.(:variant, nil) |> maybe_string(),
      rollout: AshFeatureFlags.Flag.normalize_weights(get.(:rollout, nil)),
      bucket_by: get.(:bucket_by, "targeting_key") |> maybe_string() || "targeting_key"
    }
  end

  @doc "Converts a rule into a JSON-friendly map with string keys (nil fields are left out)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = rule) do
    %{
      "id" => rule.id,
      "description" => rule.description,
      "match" => Atom.to_string(rule.match),
      "conditions" => Enum.map(rule.conditions, &Condition.to_map/1),
      "variant" => rule.variant,
      "rollout" => rule.rollout,
      "bucket_by" => rule.bucket_by
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc "Checks that the rule serves exactly one of `variant`/`rollout` and that its conditions are valid."
  @spec validate(t()) :: :ok | {:error, String.t()}
  def validate(%__MODULE__{} = rule) do
    cond do
      is_nil(rule.variant) and is_nil(rule.rollout) ->
        {:error, "must serve a variant or a rollout"}

      rule.variant && rule.rollout ->
        {:error, "cannot serve both a variant and a rollout"}

      true ->
        Enum.reduce_while(rule.conditions, :ok, fn condition, :ok ->
          case Condition.validate(condition) do
            :ok -> {:cont, :ok}
            {:error, message} -> {:halt, {:error, message}}
          end
        end)
    end
  end

  defp maybe_string(nil), do: nil
  defp maybe_string(value), do: to_string(value)
end

defmodule AshFeatureFlags.Condition do
  @moduledoc """
  One condition of a targeting rule: `attribute` `operator` `values`.

      AshFeatureFlags.Condition.new(%{"attribute" => "actor.plan", "operator" => "in", "values" => ["pro"]})

  Supported operators: #{Enum.map_join(~w(eq neq in not_in contains not_contains starts_with ends_with matches gt gte lt lte exists not_exists semver_eq semver_gt semver_gte semver_lt semver_lte before after), ", ", &"`#{&1}`")}.
  """

  @operators ~w(eq neq in not_in contains not_contains starts_with ends_with matches gt gte lt lte
                exists not_exists semver_eq semver_gt semver_gte semver_lt semver_lte before after)a

  @type t :: %__MODULE__{
          attribute: String.t(),
          operator: atom(),
          values: list(),
          negate: boolean()
        }
  defstruct attribute: nil, operator: :eq, values: [], negate: false

  @doc "Every supported operator."
  @spec operators() :: [atom()]
  def operators, do: @operators

  @doc """
  Builds a condition from a map (atom or string keys) or keyword list. `value`
  is accepted for a single value; an unknown operator becomes `:invalid` so
  `validate/1` can report it.
  """
  @spec new(t() | map() | keyword()) :: t()
  def new(%__MODULE__{} = condition), do: condition
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    get = fn field, default -> AshFeatureFlags.Flag.fetch_any(attrs, field, default) end
    values = get.(:values, nil) || List.wrap(get.(:value, []))

    %__MODULE__{
      attribute: get.(:attribute, nil) |> then(&(&1 && to_string(&1))),
      operator: to_operator(get.(:operator, :eq)),
      values: List.wrap(values),
      negate: get.(:negate, false) == true
    }
  end

  @doc "Converts a condition into a JSON-friendly map (`negate` only when true)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = c) do
    map = %{
      "attribute" => c.attribute,
      "operator" => Atom.to_string(c.operator),
      "values" => c.values
    }

    if c.negate, do: Map.put(map, "negate", true), else: map
  end

  @doc "Checks the attribute, the operator, the values and (for `matches`) the regexes."
  @spec validate(t()) :: :ok | {:error, String.t()}
  def validate(%__MODULE__{} = c) do
    cond do
      not is_binary(c.attribute) or c.attribute == "" ->
        {:error, "condition needs an attribute"}

      c.operator == :invalid ->
        {:error, "unknown operator, expected one of #{Enum.join(@operators, ", ")}"}

      c.operator not in [:exists, :not_exists] and c.values == [] ->
        {:error, "condition on #{c.attribute} needs at least one value"}

      c.operator == :matches and not Enum.all?(c.values, &valid_regex?/1) ->
        {:error, "condition on #{c.attribute} has an invalid regex"}

      true ->
        :ok
    end
  end

  defp valid_regex?(value) when is_binary(value), do: match?({:ok, _}, Regex.compile(value))
  defp valid_regex?(_), do: false

  defp to_operator(op) when op in @operators, do: op

  defp to_operator(op) when is_binary(op) do
    Enum.find(@operators, :invalid, &(Atom.to_string(&1) == op))
  end

  defp to_operator(_), do: :invalid
end
