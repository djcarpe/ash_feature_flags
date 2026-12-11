defmodule AshFeatureFlags.Dashboard.Editor do
  @moduledoc """
  The flag editor's draft: the state behind the dashboard's create/edit form.

  The draft keeps what the user typed (variant values as text, weights as
  text, condition values as comma-separated text) so the form can be
  re-rendered exactly, and converts it to the params of the resource's
  `create`/`update` actions with `to_params/2`. Values are typed by the flag's
  kind; anything that cannot be typed is passed through as typed so the
  resource's own validation reports it.

      draft = AshFeatureFlags.Dashboard.Editor.new()
      draft = AshFeatureFlags.Dashboard.Editor.apply_params(draft, %{"key" => "beta", "kind" => "boolean"})
      {params, []} = AshFeatureFlags.Dashboard.Editor.to_params(draft, :create)
      params["variants"]
      #=> %{"on" => true, "off" => false}
  """

  alias AshFeatureFlags.{Condition, Flag, Rule}

  @type variant :: %{name: String.t(), text: String.t()}
  @type condition :: %{
          attribute: String.t(),
          operator: String.t(),
          text: String.t(),
          values: list() | nil,
          negate: boolean()
        }
  @type rule :: %{
          id: String.t(),
          description: String.t(),
          match: String.t(),
          serve: String.t(),
          variant: String.t(),
          rollout: [String.t()],
          bucket_by: String.t(),
          conditions: [condition()]
        }

  @type t :: %__MODULE__{
          key: String.t(),
          description: String.t(),
          kind: String.t(),
          enabled: boolean(),
          tags: String.t(),
          salt: String.t(),
          variants: [variant()],
          default_variant: String.t(),
          off_variant: String.t(),
          rollout?: boolean(),
          rollout: [String.t()],
          rules: [rule()]
        }

  defstruct key: "",
            description: "",
            kind: "boolean",
            enabled: false,
            tags: "",
            salt: "",
            variants: [%{name: "on", text: "true"}, %{name: "off", text: "false"}],
            default_variant: "on",
            off_variant: "off",
            rollout?: false,
            rollout: ["50", "50"],
            rules: []

  @doc "The operators offered for conditions."
  @spec operators() :: [String.t()]
  def operators, do: Enum.map(Condition.operators(), &Atom.to_string/1)

  @doc "The kinds offered for flags."
  @spec kinds() :: [String.t()]
  def kinds, do: Enum.map(Flag.kinds(), &Atom.to_string/1)

  @doc "A draft for a new boolean flag."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "A draft holding an existing flag."
  @spec from_flag(Flag.t()) :: t()
  def from_flag(%Flag{} = flag) do
    names = flag.variants |> Map.keys() |> Enum.sort_by(&{&1 != flag.default_variant, &1})
    kind = Atom.to_string(flag.kind)

    %__MODULE__{
      key: flag.key,
      description: flag.description || "",
      kind: kind,
      enabled: flag.enabled,
      tags: Enum.join(flag.tags, ", "),
      salt: flag.salt || "",
      variants:
        Enum.map(names, &%{name: &1, text: value_text(flag.kind, Map.get(flag.variants, &1))}),
      default_variant: flag.default_variant || "",
      off_variant: flag.off_variant || "",
      rollout?: not is_nil(flag.rollout),
      rollout: weights_text(names, flag.rollout),
      rules: Enum.map(flag.rules, &rule_draft(&1, names))
    }
  end

  defp rule_draft(%Rule{} = rule, names) do
    %{
      id: rule.id || "",
      description: rule.description || "",
      match: Atom.to_string(rule.match),
      serve: if(rule.rollout, do: "rollout", else: "variant"),
      variant: rule.variant || "",
      rollout: weights_text(names, rule.rollout),
      bucket_by: rule.bucket_by || "targeting_key",
      conditions:
        Enum.map(rule.conditions, fn %Condition{} = c ->
          %{
            attribute: c.attribute || "",
            operator: Atom.to_string(c.operator),
            text: values_text(c.values),
            values: c.values,
            negate: c.negate
          }
        end)
    }
  end

  defp weights_text(names, nil), do: even_split(length(names))
  defp weights_text(names, weights), do: Enum.map(names, &number_text(Map.get(weights, &1, 0)))

  defp even_split(0), do: []

  defp even_split(n) do
    base = div(100, n)
    [number_text(100 - base * (n - 1)) | List.duplicate(number_text(base), n - 1)]
  end

  @doc "How a variant value of `kind` is shown in the form."
  @spec value_text(Flag.kind() | String.t(), term()) :: String.t()
  def value_text(kind, nil) when kind in [:json, "json"], do: ""
  def value_text(kind, value) when kind in [:json, "json"], do: Jason.encode!(value)
  def value_text(_kind, value) when is_binary(value), do: value
  def value_text(_kind, value) when is_boolean(value) or is_number(value), do: to_string(value)
  def value_text(_kind, nil), do: ""
  def value_text(_kind, value), do: Jason.encode!(value)

  defp values_text(values), do: Enum.map_join(values, ", ", &value_text(:string, &1))

  defp number_text(n) when is_float(n) do
    if n == Float.round(n) and abs(n) < 1.0e15,
      do: Integer.to_string(trunc(n)),
      else: Float.to_string(n)
  end

  defp number_text(n), do: to_string(n)

  # -- form params ------------------------------------------------------------

  @doc """
  Applies the params of a `phx-change` (the `flag` part of the form) to the
  draft. Renaming a variant renames it wherever the draft references it.
  """
  @spec apply_params(t(), map()) :: t()
  def apply_params(%__MODULE__{} = draft, params) when is_map(params) do
    old_names = Enum.map(draft.variants, & &1.name)

    variants =
      case Map.fetch(params, "variants") do
        {:ok, variants} ->
          variants |> indexed() |> Enum.map(&%{name: str(&1["name"]), text: str(&1["value"])})

        :error ->
          draft.variants
      end

    new_names = Enum.map(variants, & &1.name)
    rename = renames(old_names, new_names)
    kind = Map.get(params, "kind", draft.kind)

    variants =
      if kind == "boolean" and kind != draft.kind and Enum.all?(variants, &(&1.name == "")) do
        new().variants
      else
        variants
      end

    count = length(variants)

    %{
      draft
      | key: Map.get(params, "key", draft.key) |> str(),
        description: Map.get(params, "description", draft.description) |> str(),
        kind: kind,
        enabled: bool(Map.get(params, "enabled", draft.enabled)),
        tags: Map.get(params, "tags", draft.tags) |> str(),
        salt: Map.get(params, "salt", draft.salt) |> str(),
        variants: variants,
        default_variant:
          Map.get(params, "default_variant", draft.default_variant) |> str() |> rename(rename),
        off_variant: Map.get(params, "off_variant", draft.off_variant) |> str() |> rename(rename),
        rollout?: bool(Map.get(params, "rollout_enabled", draft.rollout?)),
        rollout: weights_param(Map.get(params, "rollout"), draft.rollout, count),
        rules: rules_param(Map.get(params, "rules"), draft.rules, rename, count)
    }
  end

  defp rules_param(nil, rules, rename, count) do
    Enum.map(rules, fn rule ->
      %{rule | variant: rename(rule.variant, rename), rollout: pad(rule.rollout, count)}
    end)
  end

  defp rules_param(params, rules, rename, count) do
    params
    |> indexed()
    |> Enum.with_index()
    |> Enum.map(fn {p, index} ->
      old = Enum.at(rules, index) || blank_rule(count)

      %{
        id: Map.get(p, "id", old.id) |> str(),
        description: Map.get(p, "description", old.description) |> str(),
        match: Map.get(p, "match", old.match) |> str(),
        serve: Map.get(p, "serve", old.serve) |> str(),
        variant: Map.get(p, "variant", old.variant) |> str() |> rename(rename),
        rollout: weights_param(Map.get(p, "rollout"), old.rollout, count),
        bucket_by: Map.get(p, "bucket_by", old.bucket_by) |> str(),
        conditions: conditions_param(Map.get(p, "conditions"), old.conditions)
      }
    end)
  end

  defp conditions_param(nil, conditions), do: conditions

  defp conditions_param(params, conditions) do
    params
    |> indexed()
    |> Enum.with_index()
    |> Enum.map(fn {p, index} ->
      old = Enum.at(conditions, index) || blank_condition()
      text = Map.get(p, "values", old.text) |> str()

      %{
        attribute: Map.get(p, "attribute", old.attribute) |> str(),
        operator: Map.get(p, "operator", old.operator) |> str(),
        text: text,
        # keep the original typed values while their text is unchanged
        values: if(text == old.text, do: old.values, else: nil),
        negate: bool(Map.get(p, "negate", old.negate))
      }
    end)
  end

  defp weights_param(nil, old, count), do: pad(old, count)

  defp weights_param(params, _old, count),
    do: params |> indexed() |> Enum.map(&str/1) |> pad(count)

  defp pad(list, count) do
    list = Enum.take(list, count)
    list ++ List.duplicate("0", count - length(list))
  end

  defp renames(old, new) when length(old) == length(new) do
    old
    |> Enum.zip(new)
    |> Enum.reject(fn {o, n} -> o == n or o == "" end)
    |> Map.new()
  end

  defp renames(_old, _new), do: %{}

  defp rename(name, renames), do: Map.get(renames, name, name)

  # Phoenix sends lists as maps with integer-string keys: %{"0" => ..., "1" => ...}.
  defp indexed(list) when is_list(list), do: list

  defp indexed(map) when is_map(map) do
    map
    |> Enum.flat_map(fn {k, v} ->
      case Integer.parse(to_string(k)) do
        {i, ""} -> [{i, v}]
        _ -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp indexed(_), do: []

  defp str(nil), do: ""
  defp str(value) when is_binary(value), do: value
  defp str(value), do: to_string(value)

  defp bool(value), do: value in [true, "true", "on"]

  # -- structural edits -------------------------------------------------------

  @doc "Adds an empty variant (and a 0 weight in every rollout)."
  @spec add_variant(t()) :: t()
  def add_variant(%__MODULE__{} = draft) do
    %{
      draft
      | variants: draft.variants ++ [%{name: "", text: ""}],
        rollout: draft.rollout ++ ["0"],
        rules: Enum.map(draft.rules, &%{&1 | rollout: &1.rollout ++ ["0"]})
    }
  end

  @doc "Removes the variant at `index` (and its weights)."
  @spec remove_variant(t(), non_neg_integer()) :: t()
  def remove_variant(%__MODULE__{} = draft, index) do
    %{
      draft
      | variants: List.delete_at(draft.variants, index),
        rollout: List.delete_at(draft.rollout, index),
        rules: Enum.map(draft.rules, &%{&1 | rollout: List.delete_at(&1.rollout, index)})
    }
  end

  @doc "Appends a rule with one empty condition, serving the default variant."
  @spec add_rule(t()) :: t()
  def add_rule(%__MODULE__{} = draft) do
    rule = %{blank_rule(length(draft.variants)) | variant: draft.default_variant}
    %{draft | rules: draft.rules ++ [rule]}
  end

  @doc "Removes the rule at `index`."
  @spec remove_rule(t(), non_neg_integer()) :: t()
  def remove_rule(%__MODULE__{} = draft, index),
    do: %{draft | rules: List.delete_at(draft.rules, index)}

  @doc "Moves the rule at `index` one place `:up` or `:down`."
  @spec move_rule(t(), non_neg_integer(), :up | :down) :: t()
  def move_rule(%__MODULE__{rules: rules} = draft, index, direction) do
    target = if direction == :up, do: index - 1, else: index + 1

    if index in 0..(length(rules) - 1)//1 and target in 0..(length(rules) - 1)//1 do
      rule = Enum.at(rules, index)
      %{draft | rules: rules |> List.delete_at(index) |> List.insert_at(target, rule)}
    else
      draft
    end
  end

  @doc "Adds an empty condition to the rule at `index`."
  @spec add_condition(t(), non_neg_integer()) :: t()
  def add_condition(%__MODULE__{} = draft, index) do
    update_rule(draft, index, &%{&1 | conditions: &1.conditions ++ [blank_condition()]})
  end

  @doc "Removes condition `condition` of rule `index`."
  @spec remove_condition(t(), non_neg_integer(), non_neg_integer()) :: t()
  def remove_condition(%__MODULE__{} = draft, index, condition) do
    update_rule(draft, index, &%{&1 | conditions: List.delete_at(&1.conditions, condition)})
  end

  defp update_rule(draft, index, fun) do
    case Enum.at(draft.rules, index) do
      nil -> draft
      rule -> %{draft | rules: List.replace_at(draft.rules, index, fun.(rule))}
    end
  end

  defp blank_rule(count) do
    %{
      id: "",
      description: "",
      match: "all",
      serve: "variant",
      variant: "",
      rollout: even_split(count),
      bucket_by: "targeting_key",
      conditions: [blank_condition()]
    }
  end

  defp blank_condition, do: %{attribute: "", operator: "eq", text: "", values: nil, negate: false}

  # -- conversion ---------------------------------------------------------------

  @doc """
  Sum of a list of weight texts. Returns `{:ok, sum}` or `:error` when one is
  not a number.
  """
  @spec weights_sum([String.t()]) :: {:ok, number()} | :error
  def weights_sum(texts) do
    Enum.reduce_while(texts, {:ok, 0}, fn text, {:ok, acc} ->
      case parse_number(text) do
        {:ok, n} -> {:cont, {:ok, acc + n}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, sum} when is_float(sum) -> {:ok, Float.round(sum, 3)}
      other -> other
    end
  end

  @doc """
  Converts the draft to the params of the resource's `create` (`mode =
  :create`, includes `key`) or `update` action. Returns the params and a list
  of `{field, message}` problems that the form must fix before it can be
  submitted (blank or duplicate variant names, invalid JSON, non-numeric
  weights).
  """
  @spec to_params(t(), :create | :update) :: {map(), [{atom(), String.t()}]}
  def to_params(%__MODULE__{} = draft, mode) do
    kind = draft.kind
    names = Enum.map(draft.variants, &String.trim(&1.name))

    {variants, errors} =
      draft.variants
      |> Enum.with_index(1)
      |> Enum.reduce({%{}, []}, fn {variant, i}, {acc, errors} ->
        name = String.trim(variant.name)

        case parse_value(kind, variant.text) do
          _ when name == "" -> {acc, [{:variants, "variant #{i} needs a name"} | errors]}
          {:ok, value} -> {Map.put(acc, name, value), errors}
          {:error, message} -> {acc, [{:variants, "#{name}: #{message}"} | errors]}
        end
      end)

    dupes =
      names
      |> Enum.frequencies()
      |> Enum.filter(fn {n, c} -> c > 1 and n != "" end)
      |> Enum.map(&elem(&1, 0))

    errors =
      if dupes == [],
        do: errors,
        else: [{:variants, "duplicate variant names: #{Enum.join(dupes, ", ")}"} | errors]

    {rollout, errors} =
      if draft.rollout?, do: weights(names, draft.rollout, :rollout, errors), else: {nil, errors}

    {rules, errors} =
      draft.rules
      |> Enum.with_index(1)
      |> Enum.reduce({[], errors}, fn {rule, i}, {acc, errors} ->
        {map, errors} = rule_params(rule, i, names, errors)
        {[map | acc], errors}
      end)

    params = %{
      "description" => blank_to_nil(draft.description),
      "kind" => kind,
      "enabled" => draft.enabled,
      "tags" =>
        draft.tags |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")),
      "salt" => blank_to_nil(draft.salt),
      "variants" => variants,
      "default_variant" => blank_to_nil(draft.default_variant),
      "off_variant" => blank_to_nil(draft.off_variant),
      "rollout" => rollout,
      "rules" => Enum.reverse(rules)
    }

    params = if mode == :create, do: Map.put(params, "key", String.trim(draft.key)), else: params
    {params, Enum.reverse(errors)}
  end

  defp rule_params(rule, i, names, errors) do
    conditions =
      Enum.map(rule.conditions, fn c ->
        %{
          "attribute" => String.trim(c.attribute),
          "operator" => c.operator,
          "values" => condition_values(c),
          "negate" => c.negate
        }
      end)

    base =
      %{
        "id" => blank_to_nil(rule.id),
        "description" => blank_to_nil(rule.description),
        "match" => rule.match,
        "bucket_by" => blank_to_nil(rule.bucket_by) || "targeting_key",
        "conditions" => conditions
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    if rule.serve == "rollout" do
      {weights, errors} = weights(names, rule.rollout, {:rules, i}, errors)
      {Map.put(base, "rollout", weights), errors}
    else
      {Map.put(base, "variant", blank_to_nil(rule.variant)), errors}
    end
  end

  defp condition_values(%{values: values}) when is_list(values), do: values

  defp condition_values(%{operator: op}) when op in ["exists", "not_exists"], do: []

  defp condition_values(%{operator: "matches", text: text}),
    do: if(String.trim(text) == "", do: [], else: [text])

  defp condition_values(%{text: text}) do
    text |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp weights(names, texts, where, errors) do
    {map, errors} =
      names
      |> Enum.zip(texts)
      |> Enum.reduce({%{}, errors}, fn {name, text}, {acc, errors} ->
        case parse_number(text) do
          {:ok, n} -> {Map.put(acc, name, n), errors}
          :error -> {acc, [weight_error(where, name) | errors]}
        end
      end)

    {map, errors}
  end

  defp weight_error(:rollout, name), do: {:rollout, "weight of #{name} is not a number"}

  defp weight_error({:rules, i}, name),
    do: {:rules, "rule #{i}: weight of #{name} is not a number"}

  @doc """
  Types a variant value typed in the form. Boolean and number values that do
  not parse are returned as typed, so the resource reports the type mismatch;
  JSON that does not parse is an error.
  """
  @spec parse_value(String.t(), String.t()) :: {:ok, term()} | {:error, String.t()}
  def parse_value("boolean", text) do
    case String.trim(text) do
      "true" -> {:ok, true}
      "false" -> {:ok, false}
      other -> {:ok, other}
    end
  end

  def parse_value("number", text) do
    case parse_number(text) do
      {:ok, n} -> {:ok, n}
      :error -> {:ok, text}
    end
  end

  def parse_value("json", text) do
    case String.trim(text) do
      "" ->
        {:ok, nil}

      trimmed ->
        case Jason.decode(trimmed) do
          {:ok, value} -> {:ok, value}
          {:error, _} -> {:error, "is not valid JSON"}
        end
    end
  end

  def parse_value(_string, text), do: {:ok, text}

  @doc "Parses an integer or decimal number typed in the form."
  @spec parse_number(String.t()) :: {:ok, number()} | :error
  def parse_number(text) when is_binary(text) do
    text = String.trim(text)

    case Integer.parse(text) do
      {n, ""} ->
        {:ok, n}

      _ ->
        case Float.parse(text) do
          {f, ""} -> {:ok, f}
          _ -> :error
        end
    end
  end

  def parse_number(n) when is_number(n), do: {:ok, n}
  def parse_number(_), do: :error

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end
end
