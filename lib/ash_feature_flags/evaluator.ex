defmodule AshFeatureFlags.Bucketing do
  @moduledoc """
  Deterministic, portable percentage bucketing.

      bucket = first 32 bits of sha256("\#{salt}.\#{value}") (big endian, unsigned) rem 100_000

  Weights are percentages with up to three decimal places. Variants are walked
  in sorted name order, so the result never depends on map ordering. The bundled
  TypeScript client implements the same function and both test suites share the
  same vectors.
  """

  @buckets 100_000

  @spec bucket(String.t(), String.t() | nil) :: 0..99_999
  def bucket(salt, value) do
    <<n::unsigned-big-integer-size(32), _::binary>> =
      :crypto.hash(:sha256, "#{salt}.#{value || ""}")

    rem(n, @buckets)
  end

  @doc "Picks a variant from `weights` (variant => percent) for a bucket."
  @spec pick(%{optional(String.t()) => number()}, 0..99_999) :: String.t() | nil
  def pick(weights, bucket) do
    weights
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.reduce_while(0, fn {name, weight}, acc ->
      upper = acc + round(weight * 1000)
      if bucket < upper, do: {:halt, {:found, name}}, else: {:cont, upper}
    end)
    |> case do
      {:found, name} -> name
      # rounding can leave the last bucket uncovered; give it to the last variant
      _ -> weights |> Map.keys() |> Enum.sort() |> List.last()
    end
  end
end

defmodule AshFeatureFlags.Evaluator do
  @moduledoc """
  Evaluates a `%AshFeatureFlags.Flag{}` for an `%AshFeatureFlags.Context{}`.

  Pure and side-effect free, so it is safe to call from any process and is the
  piece shared by every store that provides flag definitions.
  """

  alias AshFeatureFlags.{Bucketing, Condition, Context, Evaluation, Flag, Rule}

  @spec evaluate(Flag.t(), Context.t()) :: Evaluation.t()
  def evaluate(%Flag{archived: true} = flag, _ctx) do
    Evaluation.error(flag.key, :flag_not_found, "flag #{flag.key} is archived")
  end

  def evaluate(%Flag{enabled: false} = flag, _ctx) do
    serve(flag, flag.off_variant, :disabled, nil)
  end

  def evaluate(%Flag{} = flag, %Context{} = ctx) do
    case Enum.find(flag.rules, &rule_matches?(&1, ctx)) do
      %Rule{variant: variant} = rule when is_binary(variant) ->
        serve(flag, variant, :targeting_match, rule.id)

      %Rule{rollout: weights} = rule when is_map(weights) ->
        variant = split(flag, weights, Context.get(ctx, rule.bucket_by))
        serve(flag, variant, :split, rule.id)

      nil ->
        cond do
          is_map(flag.rollout) and map_size(flag.rollout) > 0 ->
            serve(flag, split(flag, flag.rollout, ctx.targeting_key), :split, nil)

          flag.rules == [] ->
            serve(flag, flag.default_variant, :static, nil)

          true ->
            serve(flag, flag.default_variant, :default, nil)
        end
    end
  end

  @doc "Returns true when every (or any, for `match: :any`) condition of `rule` holds."
  @spec rule_matches?(Rule.t(), Context.t()) :: boolean()
  def rule_matches?(%Rule{conditions: []}, _ctx), do: true
  def rule_matches?(%Rule{match: :any, conditions: cs}, ctx), do: Enum.any?(cs, &condition_matches?(&1, ctx))
  def rule_matches?(%Rule{conditions: cs}, ctx), do: Enum.all?(cs, &condition_matches?(&1, ctx))

  @spec condition_matches?(Condition.t(), Context.t()) :: boolean()
  def condition_matches?(%Condition{} = c, ctx) do
    actual = Context.get(ctx, c.attribute)

    result =
      case {c.operator, actual} do
        {:exists, actual} -> not is_nil(actual)
        {:not_exists, actual} -> is_nil(actual)
        {_, nil} -> :missing
        {op, actual} -> compare(op, actual, c.values)
      end

    case result do
      # a missing attribute never matches, negated or not (same as LaunchDarkly)
      :missing -> false
      bool -> if c.negate, do: not bool, else: bool
    end
  end

  defp split(flag, weights, value) do
    Bucketing.pick(weights, Bucketing.bucket(flag.salt || flag.key, value))
  end

  defp serve(flag, variant, reason, rule_id) do
    case Map.fetch(flag.variants, variant || "") do
      {:ok, value} ->
        if Flag.value_matches_kind?(flag.kind, value) do
          %Evaluation{
            key: flag.key,
            value: value,
            variant: variant,
            reason: reason,
            rule_id: rule_id,
            version: flag.version
          }
        else
          %{Evaluation.error(flag.key, :type_mismatch, "variant #{variant} is not a #{flag.kind}") | version: flag.version}
        end

      :error ->
        %{Evaluation.error(flag.key, :general, "variant #{inspect(variant)} is not defined") | version: flag.version}
    end
  end

  # -- operators --------------------------------------------------------------

  defp compare(:eq, actual, values), do: Enum.any?(values, &equal?(actual, &1))
  defp compare(:in, actual, values), do: compare(:eq, actual, values)
  defp compare(:neq, actual, values), do: not compare(:eq, actual, values)
  defp compare(:not_in, actual, values), do: not compare(:eq, actual, values)

  defp compare(:contains, actual, values) when is_list(actual),
    do: Enum.any?(values, fn v -> Enum.any?(actual, &equal?(&1, v)) end)

  defp compare(:contains, actual, values),
    do: Enum.any?(values, &String.contains?(to_string(actual), to_string(&1)))

  defp compare(:not_contains, actual, values), do: not compare(:contains, actual, values)

  defp compare(:starts_with, actual, values),
    do: Enum.any?(values, &String.starts_with?(to_string(actual), to_string(&1)))

  defp compare(:ends_with, actual, values),
    do: Enum.any?(values, &String.ends_with?(to_string(actual), to_string(&1)))

  defp compare(:matches, actual, values) do
    Enum.any?(values, fn pattern ->
      case Regex.compile(to_string(pattern)) do
        {:ok, regex} -> Regex.match?(regex, to_string(actual))
        _ -> false
      end
    end)
  end

  defp compare(op, actual, values) when op in [:gt, :gte, :lt, :lte] do
    with {:ok, a} <- to_number(actual) do
      Enum.any?(values, fn v ->
        case to_number(v) do
          {:ok, b} -> numeric(op, a, b)
          :error -> false
        end
      end)
    else
      :error -> false
    end
  end

  defp compare(op, actual, values)
       when op in [:semver_eq, :semver_gt, :semver_gte, :semver_lt, :semver_lte] do
    with {:ok, a} <- to_version(actual) do
      Enum.any?(values, fn v ->
        case to_version(v) do
          {:ok, b} -> version(op, Version.compare(a, b))
          :error -> false
        end
      end)
    else
      :error -> false
    end
  end

  defp compare(op, actual, values) when op in [:before, :after] do
    with {:ok, a} <- to_datetime(actual) do
      Enum.any?(values, fn v ->
        case to_datetime(v) do
          {:ok, b} -> DateTime.compare(a, b) == if(op == :before, do: :lt, else: :gt)
          :error -> false
        end
      end)
    else
      :error -> false
    end
  end

  defp compare(_op, _actual, _values), do: false

  defp equal?(a, b) when is_number(a) and is_number(b), do: a == b
  defp equal?(a, b) when is_boolean(a) or is_boolean(b), do: to_string(a) == to_string(b)
  defp equal?(a, b) when is_binary(a) and is_number(b), do: to_number(a) == {:ok, b}
  defp equal?(a, b) when is_number(a) and is_binary(b), do: {:ok, a} == to_number(b)
  defp equal?(a, b) when is_atom(a) or is_atom(b), do: to_string(a) == to_string(b)
  defp equal?(a, b), do: a == b

  defp numeric(:gt, a, b), do: a > b
  defp numeric(:gte, a, b), do: a >= b
  defp numeric(:lt, a, b), do: a < b
  defp numeric(:lte, a, b), do: a <= b

  defp version(:semver_eq, r), do: r == :eq
  defp version(:semver_gt, r), do: r == :gt
  defp version(:semver_gte, r), do: r in [:gt, :eq]
  defp version(:semver_lt, r), do: r == :lt
  defp version(:semver_lte, r), do: r in [:lt, :eq]

  defp to_number(n) when is_number(n), do: {:ok, n}

  defp to_number(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, ""} -> {:ok, if(f == trunc(f) and not String.contains?(s, "."), do: trunc(f), else: f)}
      _ -> :error
    end
  end

  defp to_number(%Decimal{} = d), do: {:ok, Decimal.to_float(d)}
  defp to_number(_), do: :error

  defp to_version(%Version{} = v), do: {:ok, v}

  defp to_version(s) when is_binary(s) do
    s = String.trim_leading(s, "v")

    s =
      case String.split(s, ".") do
        [_major] -> s <> ".0.0"
        [_major, _minor] -> s <> ".0"
        _ -> s
      end

    Version.parse(s)
  end

  defp to_version(_), do: :error

  defp to_datetime(%DateTime{} = dt), do: {:ok, dt}
  defp to_datetime(%NaiveDateTime{} = dt), do: {:ok, DateTime.from_naive!(dt, "Etc/UTC")}
  defp to_datetime(%Date{} = d), do: {:ok, DateTime.new!(d, ~T[00:00:00], "Etc/UTC")}

  defp to_datetime(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(s) do
          {:ok, d} -> to_datetime(d)
          _ -> :error
        end
    end
  end

  defp to_datetime(n) when is_integer(n), do: DateTime.from_unix(n, :millisecond)
  defp to_datetime(_), do: :error
end
