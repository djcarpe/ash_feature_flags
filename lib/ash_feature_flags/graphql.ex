if Code.ensure_loaded?(Absinthe) do
  defmodule AshFeatureFlags.GraphQL do
    @moduledoc """
    Absinthe types, queries and subscriptions for feature flags, for every store
    (Ash resources, hosted providers, memory). Works in a plain Absinthe schema
    and in an ash_graphql schema.

    ## Setup

    Bind the fields to an instance by defining a small types module:

        defmodule MyAppWeb.Schema.FeatureFlagTypes do
          use AshFeatureFlags.GraphQL, instance: MyApp.Flags
        end

    and import it into the schema:

        defmodule MyAppWeb.Schema do
          use Absinthe.Schema

          import_types MyAppWeb.Schema.FeatureFlagTypes

          query do
            import_fields :feature_flag_queries
          end

          subscription do
            import_fields :feature_flag_subscriptions
          end
        end

    Alternatively import this module directly; it then evaluates through the
    instance in the Absinthe context's `:ash_feature_flags_instance`, or the one
    in `config :ash_feature_flags, AshFeatureFlags.GraphQL, instance: MyApp.Flags`:

        import_types AshFeatureFlags.GraphQL

    ## With ash_graphql

    ash_graphql already defines the `Json` scalar, and generates
    `FeatureFlagEvaluation` itself when your flag resource exposes the
    `evaluate`/`evaluate_all` actions or the `evaluation` calculation. Leave
    those out of the import; the two definitions have the same fields:

        use AshGraphql, domains: [MyApp.FeatureFlags]
        import_types MyAppWeb.Schema.FeatureFlagTypes, except: [:json, :feature_flag_evaluation]

    ## What it adds

    Types: `Json` (`:json`), `FeatureFlagEvaluation`, `FeatureFlagEvent`,
    `FeatureFlagEventType`, `FeatureFlagReevaluation`.

    `:feature_flag_queries`:

    * `featureFlags(context: Json, keys: [String!]): [FeatureFlagEvaluation!]!`
    * `featureFlag(key: String!, context: Json): FeatureFlagEvaluation!`

    `:feature_flag_subscriptions`:

    * `featureFlagEvents(keys: [String!]): FeatureFlagEvent!` - the change
      (key, type, version). The payload is the same for every subscriber.
    * `featureFlagChanged(keys: [String!], context: Json): FeatureFlagReevaluation!` -
      the change plus the affected flags evaluated for the subscriber's actor.

    The actor comes from the Absinthe context (`:actor`, as set by
    `AshGraphql.Plug` or your socket's `connect/3`, or `:current_user`), the
    tenant from `:tenant`. The `context` argument only adds attributes (and
    `targetingKey`); clients cannot pick the actor or tenant. Subscriptions are
    scoped per instance and tenant.

    Subscriptions need `AshFeatureFlags.Propagation.Absinthe` in the instance's
    propagation list, which publishes every change event to Absinthe.

    ## Example document

        subscription {
          featureFlagChanged(keys: ["new_checkout"], context: "{\\"country\\": \\"NL\\"}") {
            event { key type version }
            evaluations { key value variant reason }
          }
        }
    """

    use Absinthe.Schema.Notation
    require AshFeatureFlags.GraphQL.Notation

    AshFeatureFlags.GraphQL.Notation.define(nil)

    @doc """
    Defines the feature flag types in the calling module, bound to `:instance`.

        defmodule MyAppWeb.Schema.FeatureFlagTypes do
          use AshFeatureFlags.GraphQL, instance: MyApp.Flags
        end

    Options:

      * `:instance` - the instance module (`use AshFeatureFlags`) to evaluate
        through. When omitted the instance is looked up at runtime, as for
        `AshFeatureFlags.GraphQL` itself.
    """
    defmacro __using__(opts) do
      instance = Keyword.get(opts, :instance)

      quote do
        use Absinthe.Schema.Notation
        require AshFeatureFlags.GraphQL.Notation

        AshFeatureFlags.GraphQL.Notation.define(unquote(instance))
      end
    end
  end
end
