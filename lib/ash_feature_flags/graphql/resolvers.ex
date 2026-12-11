if Code.ensure_loaded?(Absinthe) do
  defmodule AshFeatureFlags.GraphQL.Resolvers do
    @moduledoc """
    Resolvers, subscription configuration and topic naming behind
    `AshFeatureFlags.GraphQL`.

    You normally do not call these yourself: the fields defined by
    `AshFeatureFlags.GraphQL` (or by `use AshFeatureFlags.GraphQL`) call them.
    They are public so that you can build your own fields on the same
    behaviour, for example a query that evaluates through a second instance:

        field :beta_flags, non_null(list_of(non_null(:feature_flag_evaluation))) do
          arg :context, :json
          resolve fn args, resolution ->
            AshFeatureFlags.GraphQL.Resolvers.feature_flags(MyApp.BetaFlags, args, resolution)
          end
        end

    ## Where the actor, tenant and instance come from

    * actor: `context[:actor]` (what `AshGraphql.Plug` and
      `Ash.PlugHelpers.set_actor/2` put there), falling back to
      `context[:current_user]`
    * tenant: `context[:tenant]`
    * instance: the one given to `use AshFeatureFlags.GraphQL, instance: ...`;
      with the plain `AshFeatureFlags.GraphQL` module, `context[:ash_feature_flags_instance]`
      or `config :ash_feature_flags, AshFeatureFlags.GraphQL, instance: MyApp.Flags`
    """

    alias AshFeatureFlags.{Context, Evaluation, Evaluator, Event, Flag, Instance}
    alias AshFeatureFlags.Types.EvaluationResult

    @type resolution :: Absinthe.Resolution.t()

    # -- instance, actor and context ---------------------------------------------

    @doc """
    Returns the instance to evaluate through: the bound one, or the one named in
    the Absinthe context or the application config.
    """
    @spec instance(module() | nil, map()) :: {:ok, module()} | {:error, String.t()}
    def instance(bound, context \\ %{})

    def instance(nil, context) do
      configured =
        Map.get(context || %{}, :ash_feature_flags_instance) ||
          Keyword.get(
            Application.get_env(:ash_feature_flags, AshFeatureFlags.GraphQL, []),
            :instance
          )

      case configured do
        nil ->
          {:error,
           "no feature flag instance configured; use `use AshFeatureFlags.GraphQL, instance: MyApp.Flags` " <>
             "or `config :ash_feature_flags, AshFeatureFlags.GraphQL, instance: MyApp.Flags`"}

        instance ->
          instance(instance, context)
      end
    end

    def instance(instance, _context) when is_atom(instance) do
      if Instance.runtime(instance),
        do: {:ok, instance},
        else: {:error, "#{inspect(instance)} is not started"}
    end

    @doc "The actor of an Absinthe context (`:actor`, then `:current_user`)."
    @spec actor(map()) :: term()
    def actor(context) when is_map(context),
      do: Map.get(context, :actor) || Map.get(context, :current_user)

    def actor(_), do: nil

    @doc "The tenant of an Absinthe context (`:tenant`)."
    @spec tenant(map()) :: term()
    def tenant(context) when is_map(context), do: Map.get(context, :tenant)
    def tenant(_), do: nil

    @doc """
    Builds the evaluation context from the `context` argument (a JSON object of
    attributes, optionally with `targetingKey`) and the actor and tenant of the
    Absinthe context. The client can never choose the actor or the tenant.
    """
    @spec evaluation_context(term(), map()) :: {:ok, Context.t()} | {:error, String.t()}
    def evaluation_context(client, absinthe_context) when is_nil(client) or is_map(client) do
      {:ok,
       Context.from_client(client,
         actor: actor(absinthe_context),
         tenant: tenant(absinthe_context)
       )}
    end

    def evaluation_context(_client, _absinthe_context),
      do: {:error, "context must be a JSON object"}

    # -- queries -------------------------------------------------------------------

    @doc "Resolves `featureFlags(context:, keys:)`: every flag (or the given keys) evaluated for the caller."
    @spec feature_flags(module() | nil, map(), resolution()) ::
            {:ok, [map()]} | {:error, String.t()}
    def feature_flags(bound, args, %{context: absinthe_context}) do
      with {:ok, instance} <- instance(bound, absinthe_context),
           {:ok, ctx} <- evaluation_context(args[:context], absinthe_context) do
        all = Instance.evaluate_all(instance, ctx)

        evaluations =
          case args[:keys] do
            nil ->
              all |> Map.values() |> Enum.sort_by(& &1.key)

            keys ->
              keys
              |> Enum.uniq()
              |> Enum.map(
                &(Map.get(all, &1) ||
                    Evaluation.error(&1, :flag_not_found, "flag #{&1} not found"))
              )
          end

        {:ok, Enum.map(evaluations, &EvaluationResult.from_evaluation/1)}
      end
    end

    @doc "Resolves `featureFlag(key:, context:)`."
    @spec feature_flag(module() | nil, map(), resolution()) :: {:ok, map()} | {:error, String.t()}
    def feature_flag(bound, %{key: key} = args, %{context: absinthe_context}) do
      with {:ok, instance} <- instance(bound, absinthe_context),
           {:ok, ctx} <- evaluation_context(args[:context], absinthe_context) do
        {:ok, instance |> Instance.evaluate(key, ctx) |> EvaluationResult.from_evaluation()}
      end
    end

    # -- subscriptions -------------------------------------------------------------

    @doc """
    Subscription config for `featureFlagEvents`. Subscribers with the same
    topics share one execution (`context_id`), since the payload does not depend
    on who is listening.
    """
    @spec events_config(module() | nil, map(), map()) :: {:ok, keyword()} | {:error, String.t()}
    def events_config(bound, args, %{context: absinthe_context}) do
      with {:ok, instance} <- instance(bound, absinthe_context) do
        {:ok,
         topic: subscriber_topics(instance, tenant(absinthe_context), args[:keys]),
         context_id: "ash_feature_flags"}
      end
    end

    @doc """
    Subscription config for `featureFlagChanged`. Every subscriber gets its own
    execution, because each one is re-evaluated for its own actor and context.
    """
    @spec changed_config(module() | nil, map(), map()) :: {:ok, keyword()} | {:error, String.t()}
    def changed_config(bound, args, %{context: absinthe_context}) do
      with {:ok, instance} <- instance(bound, absinthe_context),
           {:ok, _} <- evaluation_context(args[:context], absinthe_context) do
        {:ok, topic: subscriber_topics(instance, tenant(absinthe_context), args[:keys])}
      end
    end

    @doc "Resolves a `featureFlagEvents` push from the published event."
    @spec event(term(), map(), resolution()) :: {:ok, map()} | {:error, String.t()}
    def event(root, _args, _resolution) do
      resolve_root(root, fn %Event{} = event -> {:ok, event_map(event)} end)
    end

    @doc "Resolves a `featureFlagChanged` push: the event plus the affected flags evaluated for the subscriber."
    @spec changed(module() | nil, term(), map(), resolution()) ::
            {:ok, map()} | {:error, String.t()}
    def changed(bound, root, args, %{context: absinthe_context}) do
      with {:ok, instance} <- instance(bound, absinthe_context),
           {:ok, ctx} <- evaluation_context(args[:context], absinthe_context) do
        resolve_root(root, fn %Event{} = event ->
          evaluations =
            event
            |> reevaluate(instance, ctx, args[:keys])
            |> Enum.map(&EvaluationResult.from_evaluation/1)

          {:ok, %{event: event_map(event), evaluations: evaluations}}
        end)
      end
    end

    # The root value is an `%Event{}` with a plain Absinthe pubsub. Endpoints that
    # use `AshGraphql.Subscription.Endpoint` pass a list of notifications and
    # expect the first result back plus the others in `:batch_resolved`, which
    # are then fed back as `{:pre_resolved, result}`.
    defp resolve_root({:pre_resolved, result}, _fun), do: {:ok, result}
    defp resolve_root(%Event{} = event, fun), do: fun.(event)

    defp resolve_root([_ | _] = events, fun) do
      results =
        Enum.flat_map(events, fn
          %Event{} = event ->
            case fun.(event) do
              {:ok, result} -> [result]
              _ -> []
            end

          _ ->
            []
        end)

      case results do
        [] ->
          {:error, "no feature flag event"}

        [first | rest] ->
          if rest != [], do: Process.put(:batch_resolved, rest)
          {:ok, first}
      end
    end

    defp resolve_root(_other, _fun), do: {:error, "no feature flag event"}

    @doc false
    def event_map(%Event{} = event) do
      %{
        id: event.id,
        type: event.type,
        key: event.key,
        version: event.version,
        at: event.at && DateTime.to_iso8601(event.at)
      }
    end

    # The event carries the new definition (stores with local evaluation), so
    # it is evaluated directly: the subscriber's node may not have applied the
    # change to its cache yet when Absinthe delivers the event.
    defp reevaluate(%Event{type: :refreshed}, instance, ctx, keys) do
      all = Instance.evaluate_all(instance, ctx)

      case keys do
        nil ->
          all |> Map.values() |> Enum.sort_by(& &1.key)

        keys ->
          keys
          |> Enum.uniq()
          |> Enum.map(&(Map.get(all, &1) || Instance.evaluate(instance, &1, ctx)))
      end
    end

    defp reevaluate(%Event{type: :deleted, key: key}, _instance, _ctx, _keys) do
      [Evaluation.error(key, :flag_not_found, "flag #{key} was deleted")]
    end

    defp reevaluate(%Event{key: key, flag: %Flag{} = flag}, instance, ctx, _keys) do
      rt = Instance.runtime!(instance)

      if :remote_evaluation in rt.capabilities or
           AshFeatureFlags.Testing.lookup(instance, key) != :none do
        [Instance.evaluate(instance, key, ctx)]
      else
        [Evaluator.evaluate(flag, Instance.context(rt, ctx))]
      end
    end

    defp reevaluate(%Event{key: key}, instance, ctx, _keys) when is_binary(key) do
      [Instance.evaluate(instance, key, ctx)]
    end

    defp reevaluate(_event, _instance, _ctx, _keys), do: []

    # -- topics ----------------------------------------------------------------------

    @doc """
    The topics a subscriber listens on: everything of its tenant, or the given
    keys of its tenant plus that tenant's refreshes; and in both cases global
    refreshes.
    """
    @spec subscriber_topics(module(), term(), [String.t()] | nil) :: [String.t()]
    def subscriber_topics(instance, tenant, nil) do
      [topic(instance, tenant, "*"), global_refresh_topic(instance)]
    end

    def subscriber_topics(instance, tenant, keys) when is_list(keys) do
      keys
      |> Enum.uniq()
      |> Enum.map(&topic(instance, tenant, "key:" <> to_string(&1)))
      |> Kernel.++([topic(instance, tenant, "refreshed"), global_refresh_topic(instance)])
    end

    @doc """
    The topics an event is published to. No subscriber listens on two of them,
    so every matching subscriber receives an event exactly once.
    """
    @spec event_topics(Event.t()) :: [String.t()]
    def event_topics(%Event{instance: instance, type: :refreshed, tenant: nil}),
      do: [global_refresh_topic(instance)]

    def event_topics(%Event{instance: instance, type: :refreshed, tenant: tenant}),
      do: [topic(instance, tenant, "*"), topic(instance, tenant, "refreshed")]

    def event_topics(%Event{instance: instance, key: key, tenant: tenant}) when is_binary(key),
      do: [topic(instance, tenant, "*"), topic(instance, tenant, "key:" <> key)]

    def event_topics(%Event{instance: instance, tenant: tenant}),
      do: [topic(instance, tenant, "*")]

    @doc "The subscription fields (and topics) `AshFeatureFlags.Propagation.Absinthe` publishes an event to."
    @spec subscribed_fields(Event.t()) :: keyword()
    def subscribed_fields(%Event{} = event) do
      topics = event_topics(event)
      [feature_flag_events: topics, feature_flag_changed: topics]
    end

    defp topic(instance, tenant, suffix),
      do: "#{inspect(instance)}|t:#{tenant_id(tenant)}|#{suffix}"

    defp global_refresh_topic(instance), do: "#{inspect(instance)}|refresh"

    defp tenant_id(nil), do: ""
    defp tenant_id(tenant) when is_binary(tenant), do: tenant
    defp tenant_id(tenant) when is_atom(tenant) or is_number(tenant), do: to_string(tenant)

    defp tenant_id(tenant) do
      if Code.ensure_loaded?(Ash.ToTenant) and Ash.ToTenant.impl_for(tenant) do
        tenant |> Ash.ToTenant.to_tenant(nil) |> tenant_id()
      else
        inspect(tenant)
      end
    rescue
      _ -> inspect(tenant)
    end

    # -- the Json scalar -------------------------------------------------------------

    @doc false
    def serialize_json(value), do: value

    @doc """
    Parses a `Json` input: a string holding JSON, exactly like ash_graphql's
    `Json` scalar, so the two are interchangeable. (Absinthe validates GraphQL
    object literals against input types, so a scalar cannot take them.)
    """
    @spec parse_json(Absinthe.Blueprint.Input.t()) :: {:ok, term()} | :error
    def parse_json(%Absinthe.Blueprint.Input.String{value: value}) do
      case Jason.decode(value) do
        {:ok, decoded} -> {:ok, decoded}
        _ -> :error
      end
    end

    def parse_json(%Absinthe.Blueprint.Input.Null{}), do: {:ok, nil}
    def parse_json(_), do: :error
  end
end
