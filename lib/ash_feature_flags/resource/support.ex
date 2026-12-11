defmodule AshFeatureFlags.Resource.Changes.Definition do
  @moduledoc false
  # Normalizes the flag definition (variants, default/off variant, weights,
  # rules) and validates it with the same rules the evaluator relies on, so a
  # flag that is saved can always be evaluated.
  use Ash.Resource.Change

  alias AshFeatureFlags.Flag

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &normalize/1)
  end

  defp normalize(changeset) do
    current =
      if changeset.action_type == :create,
        do: %{},
        else: Flag.from_record(changeset.data) |> Flag.to_map()

    changed =
      AshFeatureFlags.Resource.writable_fields()
      |> Enum.filter(&Ash.Changeset.changing_attribute?(changeset, &1))
      |> Map.new(&{Atom.to_string(&1), Ash.Changeset.get_attribute(changeset, &1)})

    flag = current |> Map.merge(changed) |> Flag.new()

    case Flag.validate(flag) do
      :ok ->
        changeset
        |> Ash.Changeset.force_change_attributes(%{
          kind: flag.kind,
          variants: flag.variants,
          default_variant: flag.default_variant,
          off_variant: flag.off_variant,
          rollout: flag.rollout,
          rules: Enum.map(flag.rules, &AshFeatureFlags.Rule.to_map/1),
          tags: flag.tags
        })

      {:error, errors} ->
        Enum.reduce(errors, changeset, fn {field, message}, cs ->
          Ash.Changeset.add_error(cs, field: field, message: message)
        end)
    end
  end
end

defmodule AshFeatureFlags.Resource.Changes.BumpVersion do
  @moduledoc false
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      Ash.Changeset.force_change_attribute(changeset, :version, (changeset.data.version || 0) + 1)
    end)
  end
end

defmodule AshFeatureFlags.Resource.Changes.Audit do
  @moduledoc false
  # Records an audit entry in the same transaction as the write when the
  # resource configures `audit_resource`.
  use Ash.Resource.Change

  alias AshFeatureFlags.Resource.Info

  @impl true
  def change(changeset, _opts, context) do
    case Info.feature_flags_audit_resource(changeset.resource) do
      {:ok, audit} when not is_nil(audit) ->
        before = if changeset.action_type == :create, do: nil, else: snapshot(changeset.data)

        Ash.Changeset.after_action(changeset, fn changeset, result ->
          after_snapshot = if changeset.action_type == :destroy, do: nil, else: snapshot(result)
          actor = context.actor
          id_field = Info.feature_flags_actor_id_field!(changeset.resource)

          entry = %{
            flag_key: result.key,
            action: Atom.to_string(changeset.action.name),
            version: Map.get(result, :version),
            before: before,
            after: after_snapshot,
            actor_id: actor_id(actor, id_field),
            actor_type: actor_type(actor)
          }

          audit
          |> Ash.Changeset.for_create(:record, entry, tenant: changeset.tenant, authorize?: false)
          |> Ash.create(return_notifications?: true)
          |> case do
            {:ok, _, notifications} -> {:ok, result, notifications}
            {:ok, _} -> {:ok, result}
            {:error, error} -> {:error, error}
          end
        end)

      _ ->
        changeset
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp snapshot(record) do
    record
    |> AshFeatureFlags.Flag.from_record()
    |> AshFeatureFlags.Flag.to_map()
    |> Map.drop(["source", "updated_at"])
  end

  defp actor_id(nil, _), do: nil

  defp actor_id(actor, field) when is_map(actor),
    do: actor |> Map.get(field) |> then(&(&1 && to_string(&1)))

  defp actor_id(_, _), do: nil

  defp actor_type(%{__struct__: mod}), do: inspect(mod)
  defp actor_type(nil), do: nil
  defp actor_type(_), do: "map"
end

defmodule AshFeatureFlags.Resource.Calculations.Evaluate do
  @moduledoc false
  # Evaluates the loaded record itself, for the actor of the read. Because it
  # needs no store or instance it also works inside GraphQL subscriptions, which
  # re-read the record per subscriber.
  use Ash.Resource.Calculation

  alias AshFeatureFlags.{Context, Evaluator, Flag, Types}

  @impl true
  def load(_query, _opts, _context), do: AshFeatureFlags.Resource.flag_fields() ++ [:archived]

  @impl true
  def calculate(records, _opts, context) do
    args = context.arguments || %{}

    ctx =
      Context.new(
        actor: context.actor,
        tenant: context.tenant,
        targeting_key: Map.get(args, :targeting_key),
        attributes: Map.get(args, :attributes) || %{}
      )

    Enum.map(records, fn record ->
      record
      |> Flag.from_record()
      |> Evaluator.evaluate(ctx)
      |> Types.EvaluationResult.from_evaluation()
    end)
  end
end

defmodule AshFeatureFlags.Resource.Calculations.ChangePayload do
  @moduledoc false
  use Ash.Resource.Calculation

  @impl true
  def load(_query, _opts, _context), do: [:key, :version, :enabled, :archived]

  @impl true
  def calculate(records, _opts, _context) do
    Enum.map(records, &AshFeatureFlags.Resource.Calculations.ChangePayload.payload/1)
  end

  @doc false
  def payload(record),
    do: %{
      key: record.key,
      version: record.version,
      enabled: record.enabled,
      archived: record.archived
    }
end

defmodule AshFeatureFlags.Resource.Actions.Evaluate do
  @moduledoc false
  use Ash.Resource.Actions.Implementation

  alias AshFeatureFlags.Resource.Actions.Support

  @impl true
  def run(input, _opts, context) do
    ctx = Support.context(input, context)

    evaluation =
      case Support.instance(input.resource) do
        nil -> Support.evaluate_direct(input, input.arguments.key, ctx, context)
        instance -> AshFeatureFlags.Instance.evaluate(instance, input.arguments.key, ctx)
      end

    {:ok, AshFeatureFlags.Types.EvaluationResult.from_evaluation(evaluation)}
  end
end

defmodule AshFeatureFlags.Resource.Actions.EvaluateAll do
  @moduledoc false
  use Ash.Resource.Actions.Implementation

  alias AshFeatureFlags.Resource.Actions.Support

  @impl true
  def run(input, _opts, context) do
    ctx = Support.context(input, context)

    evaluations =
      case Support.instance(input.resource) do
        nil -> Support.evaluate_all_direct(input, ctx, context)
        instance -> AshFeatureFlags.Instance.evaluate_all(instance, ctx)
      end

    case evaluations do
      {:error, error} ->
        {:error, error}

      evaluations ->
        {:ok,
         evaluations
         |> Map.values()
         |> Enum.sort_by(& &1.key)
         |> Enum.map(&AshFeatureFlags.Types.EvaluationResult.from_evaluation/1)}
    end
  end
end

defmodule AshFeatureFlags.Resource.Actions.Support do
  @moduledoc false
  alias AshFeatureFlags.{Context, Evaluation, Evaluator, Flag}
  require Ash.Query

  # When an instance reads from this resource, evaluate through it so caching,
  # test overrides and telemetry apply. Otherwise read the resource directly.
  def instance(resource) do
    case AshFeatureFlags.Resource.instances(resource) do
      [instance | _] -> if AshFeatureFlags.Instance.runtime(instance), do: instance
      [] -> nil
    end
  end

  def context(input, context) do
    Context.from_client(input.arguments[:context] || %{},
      actor: context.actor,
      tenant: context.tenant
    )
  end

  def evaluate_direct(input, key, ctx, context) do
    input.resource
    |> Ash.Query.for_read(:by_key, %{key: key}, opts(input, context))
    |> Ash.read_one()
    |> case do
      {:ok, nil} ->
        Evaluation.error(key, :flag_not_found, "flag #{key} not found")

      {:ok, record} ->
        record |> Flag.from_record() |> Evaluator.evaluate(ctx)

      {:error, error} ->
        Evaluation.error(key, :general, Exception.message(Ash.Error.to_error_class(error)))
    end
  end

  def evaluate_all_direct(input, ctx, context) do
    input.resource
    |> Ash.Query.for_read(read_action(input.resource), %{}, opts(input, context))
    |> Ash.Query.filter(archived == false)
    |> Ash.read()
    |> case do
      {:ok, records} ->
        Map.new(records, fn record ->
          flag = Flag.from_record(record)
          {flag.key, Evaluator.evaluate(flag, ctx)}
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  defp read_action(resource), do: Ash.Resource.Info.primary_action!(resource, :read).name

  defp opts(_input, context) do
    [actor: context.actor, tenant: context.tenant, authorize?: context.authorize?]
  end
end

defmodule AshFeatureFlags.Resource.Notifier do
  @moduledoc false
  # Publishes a change event to every instance bound to the resource after the
  # transaction commits. Instances apply it locally (cache invalidation,
  # subscribers) and forward it to their propagation adapters.
  use Ash.Notifier

  alias AshFeatureFlags.{Event, Flag, Instance}

  @impl true
  def notify(%Ash.Notifier.Notification{resource: resource, action: action, data: data}) do
    type =
      case {action.type, action.name} do
        {:create, _} -> :created
        {:destroy, _} -> :deleted
        {:update, _} -> :updated
        _ -> nil
      end

    if type && is_map(data) && Map.has_key?(data, :key) do
      flag = if type == :deleted, do: nil, else: Flag.from_record(data)
      version = if type == :deleted, do: (data.version || 0) + 1, else: data.version

      for instance <- AshFeatureFlags.Resource.instances(resource), Instance.runtime(instance) do
        tenant = Map.get(data, :__metadata__, %{}) |> Map.get(:tenant)

        Instance.publish(
          instance,
          Event.new(instance, type, key: data.key, version: version, flag: flag, tenant: tenant)
        )
      end
    end

    :ok
  end

  @impl true
  def requires_original_data?(_, _), do: false
end
