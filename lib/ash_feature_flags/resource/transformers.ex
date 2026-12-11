defmodule AshFeatureFlags.Resource.Transformers.AddFlagFields do
  @moduledoc false
  use Spark.Dsl.Transformer

  alias Ash.Resource.Builder
  alias Ash.Resource.Change.Builtins
  alias AshFeatureFlags.Resource.{Actions, Calculations, Changes}
  alias Spark.Dsl.Transformer

  @before [
    Ash.Resource.Transformers.DefaultAccept,
    Ash.Resource.Transformers.SetPrimaryActions,
    Ash.Resource.Transformers.CachePrimaryKey,
    Ash.Resource.Transformers.SetPreCheckWith,
    Ash.Resource.Transformers.RequireUniqueFieldNames,
    Ash.Resource.Transformers.RequireUniqueActionNames,
    Ash.Resource.Transformers.SetDefineFor
  ]

  @impl true
  def before?(transformer) when transformer in @before, do: true
  def before?(_), do: false

  @impl true
  def transform(dsl) do
    dsl
    |> add_primary_key()
    |> add_attributes()
    |> add_identity()
    |> add_calculations()
    |> add_actions()
    |> add_notifier()
  end

  defp add_primary_key(dsl) do
    has_pkey? =
      dsl
      |> Transformer.get_entities([:attributes])
      |> Enum.any?(& &1.primary_key?)

    if has_pkey? do
      {:ok, dsl}
    else
      Builder.add_new_attribute(dsl, :id, :uuid,
        primary_key?: true,
        allow_nil?: false,
        writable?: false,
        public?: true,
        default: &Ash.UUID.generate/0
      )
    end
  end

  defp add_attributes({:ok, dsl}) do
    max = Transformer.get_option(dsl, [:feature_flags], :key_max_length, 255)

    dsl
    |> Builder.add_new_attribute(:key, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: max, length_count: :codepoints, trim?: true],
      description: "Unique key clients use to reference the flag."
    )
    |> Builder.add_new_attribute(:description, :string, public?: true)
    |> Builder.add_new_attribute(:enabled, :boolean,
      allow_nil?: false,
      default: false,
      public?: true
    )
    |> Builder.add_new_attribute(:kind, :atom,
      allow_nil?: false,
      default: :boolean,
      public?: true,
      constraints: [one_of: AshFeatureFlags.Flag.kinds()]
    )
    |> Builder.add_new_attribute(:variants, :map,
      allow_nil?: false,
      # A function default: the migration generators cannot express a non-empty
      # map as a column default and would warn on every `mix ash.codegen`.
      default: &AshFeatureFlags.Resource.default_variants/0,
      public?: true,
      description: "Variant name => value."
    )
    |> Builder.add_new_attribute(:default_variant, :string, public?: true)
    |> Builder.add_new_attribute(:off_variant, :string, public?: true)
    |> Builder.add_new_attribute(:rollout, :map,
      public?: true,
      description: "Fallthrough percentage split: variant name => weight (sums to 100)."
    )
    |> Builder.add_new_attribute(:rules, {:array, :map},
      allow_nil?: false,
      default: [],
      public?: true,
      description: "Ordered targeting rules."
    )
    |> Builder.add_new_attribute(:salt, :string, public?: true)
    |> Builder.add_new_attribute(:tags, {:array, :string},
      allow_nil?: false,
      default: [],
      public?: true
    )
    |> Builder.add_new_attribute(:archived, :boolean,
      allow_nil?: false,
      default: false,
      public?: true
    )
    |> Builder.add_new_attribute(:version, :integer,
      allow_nil?: false,
      default: 1,
      writable?: false,
      public?: true
    )
    |> Builder.add_new_attribute(:metadata, :map, allow_nil?: false, default: %{}, public?: true)
    |> Builder.add_new_create_timestamp(:inserted_at, public?: true)
    |> Builder.add_new_update_timestamp(:updated_at, public?: true)
  end

  defp add_attributes(error), do: error

  # ETS, Mnesia and the simple data layer cannot enforce uniqueness themselves,
  # so the identity is checked with a read before writing.
  @pre_check_layers [Ash.DataLayer.Ets, Ash.DataLayer.Mnesia, Ash.DataLayer.Simple]

  defp add_identity({:ok, dsl}) do
    opts =
      with layer when layer in @pre_check_layers <- Transformer.get_persisted(dsl, :data_layer),
           domain when not is_nil(domain) <- Transformer.get_persisted(dsl, :domain) do
        [pre_check_with: domain]
      else
        _ -> []
      end

    Builder.add_new_identity(dsl, :unique_key, [:key], opts)
  end

  defp add_identity(error), do: error

  defp add_calculations({:ok, dsl}) do
    dsl
    |> Builder.add_new_calculation(
      :evaluation,
      AshFeatureFlags.Types.EvaluationResult,
      Calculations.Evaluate,
      public?: true,
      description: "The flag evaluated for the actor of the read (and the optional arguments).",
      arguments: [
        Builder.build_calculation_argument(:targeting_key, :string, allow_nil?: true),
        Builder.build_calculation_argument(:attributes, :map, allow_nil?: true)
      ]
    )
    |> Builder.add_new_calculation(
      :change_payload,
      AshFeatureFlags.Types.ChangePayload,
      Calculations.ChangePayload,
      public?: true,
      description: "The small payload pushed to front-ends when the flag changes."
    )
  end

  defp add_calculations(error), do: error

  defp add_actions({:ok, dsl}) do
    if Transformer.get_option(dsl, [:feature_flags], :define_actions?, true) do
      writable = AshFeatureFlags.Resource.writable_fields()
      definition = Builder.build_action_change(Changes.Definition)
      bump = Builder.build_action_change(Changes.BumpVersion)
      audit = Builder.build_action_change(Changes.Audit)

      primary? = fn type ->
        not Enum.any?(Ash.Resource.Info.actions(dsl), &(&1.type == type and &1.primary?))
      end

      dsl
      |> Builder.add_new_action(:read, :read,
        primary?: primary?.(:read),
        # Optional pagination; keyset also lets bulk updates/destroys stream.
        pagination:
          Builder.build_pagination(
            keyset?: true,
            offset?: true,
            required?: false,
            countable: true
          )
      )
      |> Builder.add_new_action(:read, :by_key, get_by: [:key])
      |> Builder.add_new_action(:create, :create,
        primary?: primary?.(:create),
        accept: writable,
        changes: [definition, audit]
      )
      |> Builder.add_new_action(:update, :update,
        primary?: primary?.(:update),
        accept: writable -- [:key],
        require_atomic?: false,
        changes: [definition, bump, audit]
      )
      |> Builder.add_new_action(:update, :enable,
        accept: [],
        require_atomic?: false,
        changes: [
          Builder.build_action_change(Builtins.set_attribute(:enabled, true)),
          bump,
          audit
        ]
      )
      |> Builder.add_new_action(:update, :disable,
        accept: [],
        require_atomic?: false,
        changes: [
          Builder.build_action_change(Builtins.set_attribute(:enabled, false)),
          bump,
          audit
        ]
      )
      |> Builder.add_new_action(:update, :archive,
        accept: [],
        require_atomic?: false,
        changes: [
          Builder.build_action_change(Builtins.set_attribute(:archived, true)),
          bump,
          audit
        ]
      )
      |> Builder.add_new_action(:update, :unarchive,
        accept: [],
        require_atomic?: false,
        changes: [
          Builder.build_action_change(Builtins.set_attribute(:archived, false)),
          bump,
          audit
        ]
      )
      |> Builder.add_new_action(:destroy, :destroy,
        primary?: primary?.(:destroy),
        require_atomic?: false,
        changes: [audit]
      )
      |> Builder.add_new_action(:action, :evaluate,
        returns: AshFeatureFlags.Types.EvaluationResult,
        description: "Evaluates one flag for the actor and the given context.",
        arguments: [
          Builder.build_action_argument(:key, :string, allow_nil?: false),
          Builder.build_action_argument(:context, :map, allow_nil?: true)
        ],
        run: {Actions.Evaluate, []}
      )
      |> Builder.add_new_action(:action, :evaluate_all,
        returns: {:array, AshFeatureFlags.Types.EvaluationResult},
        description: "Evaluates every flag for the actor and the given context.",
        arguments: [Builder.build_action_argument(:context, :map, allow_nil?: true)],
        run: {Actions.EvaluateAll, []}
      )
    else
      {:ok, dsl}
    end
  end

  defp add_actions(error), do: error

  # Same technique ash_graphql uses for its subscription notifier: a simple
  # notifier persisted on the resource runs after commit for every write.
  defp add_notifier({:ok, dsl}) do
    current = Transformer.get_persisted(dsl, :simple_notifiers, [])

    if AshFeatureFlags.Resource.Notifier in current do
      {:ok, dsl}
    else
      {:ok,
       Transformer.persist(dsl, :simple_notifiers, [AshFeatureFlags.Resource.Notifier | current])}
    end
  end

  defp add_notifier(error), do: error
end

defmodule AshFeatureFlags.Resource.Verifiers.VerifyFlagFields do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Spark.Dsl.Verifier

  @required [
    :key,
    :enabled,
    :kind,
    :variants,
    :default_variant,
    :off_variant,
    :rules,
    :archived,
    :version
  ]

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)
    attributes = Ash.Resource.Info.attributes(dsl) |> Map.new(&{&1.name, &1})

    missing = Enum.reject(@required, &Map.has_key?(attributes, &1))

    cond do
      missing != [] ->
        {:error,
         Spark.Error.DslError.exception(
           module: module,
           path: [:attributes],
           message: "AshFeatureFlags.Resource requires the attributes #{inspect(missing)}"
         )}

      not Enum.any?(Ash.Resource.Info.identities(dsl), &(&1.keys == [:key])) ->
        {:error,
         Spark.Error.DslError.exception(
           module: module,
           path: [:identities],
           message: "AshFeatureFlags.Resource requires an identity on [:key]"
         )}

      true ->
        audit = Verifier.get_option(dsl, [:feature_flags], :audit_resource)

        if audit && Code.ensure_loaded?(audit) &&
             not AshFeatureFlags.AuditResource.audit_resource?(audit) do
          {:error,
           Spark.Error.DslError.exception(
             module: module,
             path: [:feature_flags, :audit_resource],
             message: "#{inspect(audit)} must use the AshFeatureFlags.AuditResource extension"
           )}
        else
          :ok
        end
    end
  end
end
