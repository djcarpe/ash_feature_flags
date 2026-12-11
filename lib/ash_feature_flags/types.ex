defmodule AshFeatureFlags.Types.JSONValue do
  @moduledoc """
  Any JSON value (boolean, number, string, list, object or null).

  Used for evaluated flag values, which can be of any flag kind. Maps to the
  `Json` scalar in GraphQL and to a JSON union in TypeScript.
  """
  use Ash.Type

  @impl true
  def storage_type(_), do: :map

  @impl true
  def cast_input(value, _) do
    if json?(value), do: {:ok, value}, else: :error
  end

  @impl true
  def cast_stored(nil, _), do: {:ok, nil}
  def cast_stored(%{"v" => value}, _), do: {:ok, value}
  def cast_stored(value, _), do: {:ok, value}

  @impl true
  def dump_to_native(nil, _), do: {:ok, nil}
  def dump_to_native(value, _), do: {:ok, %{"v" => value}}

  @impl true
  def dump_to_embedded(value, _), do: {:ok, value}

  @impl true
  def equal?(a, b), do: a == b

  def graphql_type(_), do: :json
  def graphql_input_type(_), do: :json

  def typescript_type,
    do: "boolean | number | string | null | Array<unknown> | Record<string, unknown>"

  defp json?(v) when is_boolean(v) or is_number(v) or is_binary(v) or is_nil(v), do: true
  defp json?(v) when is_list(v), do: Enum.all?(v, &json?/1)
  defp json?(%{__struct__: _}), do: false

  defp json?(v) when is_map(v),
    do: Enum.all?(v, fn {k, val} -> (is_binary(k) or is_atom(k)) and json?(val) end)

  defp json?(_), do: false
end

defmodule AshFeatureFlags.Types.EvaluationResult do
  @moduledoc """
  The typed map returned by the `:evaluate`/`:evaluate_all` actions and the
  `:evaluation` calculation. In GraphQL it is the `FeatureFlagEvaluation`
  object type.
  """
  use Ash.Type.NewType,
    subtype_of: :map,
    constraints: [
      fields: [
        key: [type: :string, allow_nil?: false],
        value: [type: AshFeatureFlags.Types.JSONValue, allow_nil?: true],
        variant: [type: :string, allow_nil?: true],
        reason: [type: :string, allow_nil?: false],
        rule_id: [type: :string, allow_nil?: true],
        version: [type: :integer, allow_nil?: true],
        error: [type: :string, allow_nil?: true],
        error_message: [type: :string, allow_nil?: true]
      ]
    ]

  def graphql_type(_), do: :feature_flag_evaluation

  @doc "Converts an `%AshFeatureFlags.Evaluation{}` into this type's map."
  def from_evaluation(%AshFeatureFlags.Evaluation{} = e) do
    %{
      key: e.key,
      value: e.value,
      variant: e.variant,
      reason: e.reason |> Atom.to_string() |> String.upcase(),
      rule_id: e.rule_id,
      version: e.version,
      error: e.error && e.error |> Atom.to_string() |> String.upcase(),
      error_message: e.error_message
    }
  end
end

defmodule AshFeatureFlags.Types.ChangePayload do
  @moduledoc """
  The payload pushed to front-ends when a flag changes (ash_typescript typed
  channels and the `change_payload` calculation). Deliberately small: clients
  re-evaluate with their own context after receiving it.
  """
  use Ash.Type.NewType,
    subtype_of: :map,
    constraints: [
      fields: [
        key: [type: :string, allow_nil?: false],
        version: [type: :integer, allow_nil?: true],
        enabled: [type: :boolean, allow_nil?: true],
        archived: [type: :boolean, allow_nil?: true]
      ]
    ]

  def graphql_type(_), do: :feature_flag_change
end
