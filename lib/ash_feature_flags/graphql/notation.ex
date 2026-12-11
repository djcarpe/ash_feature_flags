if Code.ensure_loaded?(Absinthe) do
  defmodule AshFeatureFlags.GraphQL.Notation do
    @moduledoc false
    # Emits the Absinthe type definitions shared by `AshFeatureFlags.GraphQL`
    # (instance looked up at runtime) and `use AshFeatureFlags.GraphQL,
    # instance: ...` (instance bound at compile time). Every type is defined in
    # the calling module itself, not through a nested `import_types`, so the
    # schema can leave any of them out with `import_types ..., except: [...]`.

    defmacro define(instance) do
      quote location: :keep do
        @desc """
        Any JSON value. As input it takes a string holding JSON, like
        ash_graphql's `Json` scalar (which it can replace).
        """
        scalar :json, name: "Json" do
          serialize(&AshFeatureFlags.GraphQL.Resolvers.serialize_json/1)
          parse(&AshFeatureFlags.GraphQL.Resolvers.parse_json/1)
        end

        @desc "A feature flag evaluated for one caller."
        object :feature_flag_evaluation do
          @desc "The flag key."
          field(:key, non_null(:string))
          @desc "The value served (any JSON value, matching the flag's kind)."
          field(:value, :json)
          @desc "The name of the variant served."
          field(:variant, :string)

          @desc "Why this value was served: STATIC, DEFAULT, TARGETING_MATCH, SPLIT, DISABLED, CACHED or ERROR."
          field(:reason, non_null(:string))
          @desc "The targeting rule that matched, if any."
          field(:rule_id, :string)
          @desc "The flag version the value comes from."
          field(:version, :integer)

          @desc "FLAG_NOT_FOUND, TYPE_MISMATCH, PROVIDER_ERROR or GENERAL when the flag could not be evaluated."
          field(:error, :string)
          field(:error_message, :string)
        end

        @desc "What happened to a feature flag."
        enum :feature_flag_event_type do
          value(:created)
          value(:updated)
          value(:deleted)
          @desc "Anything may have changed (caches were cleared); re-read every flag."
          value(:refreshed)
        end

        @desc "A change to a feature flag. Re-evaluate the flag (or every flag for REFRESHED) after receiving it."
        object :feature_flag_event do
          field(:id, non_null(:string))
          field(:type, non_null(:feature_flag_event_type))
          @desc "The changed flag; null for REFRESHED."
          field(:key, :string)

          @desc "The flag's new version; events with a lower version than one you have seen are stale."
          field(:version, :integer)
          @desc "When the change happened (ISO-8601)."
          field(:at, :string)
        end

        @desc "A change to feature flags with the affected flags already evaluated for the subscriber."
        object :feature_flag_reevaluation do
          field(:event, non_null(:feature_flag_event))

          @desc "The changed flag (every subscribed flag for REFRESHED) evaluated for the subscriber."
          field(:evaluations, non_null(list_of(non_null(:feature_flag_evaluation))))
        end

        @desc "Feature flag queries. Use with `import_fields :feature_flag_queries` in your query block."
        object :feature_flag_queries do
          @desc "Every feature flag (or the given keys) evaluated for the caller."
          field :feature_flags, non_null(list_of(non_null(:feature_flag_evaluation))) do
            @desc "Evaluation attributes as a JSON-encoded object; `targetingKey` sets the bucketing key."
            arg(:context, :json)
            @desc "Only these keys (unknown keys come back with error FLAG_NOT_FOUND)."
            arg(:keys, list_of(non_null(:string)))

            resolve(fn args, resolution ->
              AshFeatureFlags.GraphQL.Resolvers.feature_flags(unquote(instance), args, resolution)
            end)
          end

          @desc "One feature flag evaluated for the caller."
          field :feature_flag, non_null(:feature_flag_evaluation) do
            arg(:key, non_null(:string))

            @desc "Evaluation attributes as a JSON-encoded object; `targetingKey` sets the bucketing key."
            arg(:context, :json)

            resolve(fn args, resolution ->
              AshFeatureFlags.GraphQL.Resolvers.feature_flag(unquote(instance), args, resolution)
            end)
          end
        end

        @desc "Feature flag subscriptions. Use with `import_fields :feature_flag_subscriptions` in your subscription block."
        object :feature_flag_subscriptions do
          @desc "Change events for every flag, or for the given keys."
          field :feature_flag_events, non_null(:feature_flag_event) do
            arg(:keys, list_of(non_null(:string)))

            config(fn args, info ->
              AshFeatureFlags.GraphQL.Resolvers.events_config(unquote(instance), args, info)
            end)

            resolve(fn root, args, resolution ->
              AshFeatureFlags.GraphQL.Resolvers.event(root, args, resolution)
            end)
          end

          @desc "Change events with the affected flags re-evaluated for the subscriber's actor and context."
          field :feature_flag_changed, non_null(:feature_flag_reevaluation) do
            arg(:keys, list_of(non_null(:string)))

            @desc "Evaluation attributes as a JSON-encoded object; `targetingKey` sets the bucketing key."
            arg(:context, :json)

            config(fn args, info ->
              AshFeatureFlags.GraphQL.Resolvers.changed_config(unquote(instance), args, info)
            end)

            resolve(fn root, args, resolution ->
              AshFeatureFlags.GraphQL.Resolvers.changed(unquote(instance), root, args, resolution)
            end)
          end
        end
      end
    end
  end
end
