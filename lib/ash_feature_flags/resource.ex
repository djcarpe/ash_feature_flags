defmodule AshFeatureFlags.Resource do
  @feature_flags %Spark.Dsl.Section{
    name: :feature_flags,
    describe: """
    Turns the resource into a feature flag store. Every attribute, identity,
    action and calculation the extension needs is added unless the resource
    already defines one with the same name, so you can override any of them.
    """,
    examples: [
      """
      feature_flags do
        audit_resource MyApp.FeatureFlags.FlagAudit
      end
      """
    ],
    schema: [
      define_actions?: [
        type: :boolean,
        default: true,
        doc:
          "Add the `read`, `by_key`, `create`, `update`, `enable`, `disable`, `archive`, `unarchive`, `destroy`, `evaluate` and `evaluate_all` actions."
      ],
      key_max_length: [type: :pos_integer, default: 255, doc: "Maximum length of a flag key."],
      audit_resource: [
        type: :atom,
        doc:
          "A resource using `AshFeatureFlags.AuditResource`; every write of a flag records an entry in the same transaction."
      ],
      actor_id_field: [
        type: :atom,
        default: :id,
        doc: "The field of the actor stored in audit entries."
      ]
    ]
  }

  @moduledoc """
  Spark/Ash extension that turns a resource on **any data layer** into a
  feature flag store.

      defmodule MyApp.FeatureFlags.Flag do
        use Ash.Resource,
          domain: MyApp.FeatureFlags,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshFeatureFlags.Resource]

        postgres do
          table "feature_flags"
          repo MyApp.Repo
        end
      end

  Then `mix ash.codegen add_feature_flags` generates the migration.

  Added (unless already defined):

  * attributes: `id` (only if the resource has no primary key), `key`, `description`,
    `enabled`, `kind`, `variants`, `default_variant`, `off_variant`, `rollout`, `rules`,
    `salt`, `tags`, `archived`, `version`, `metadata`, `inserted_at`, `updated_at`
  * identity `:unique_key` on `key`
  * actions (with `define_actions? true`): `read`, `by_key`, `create`, `update`,
    `enable`, `disable`, `archive`, `unarchive`, `destroy`, and the generic
    `evaluate` and `evaluate_all`
  * calculations: `evaluation` (the flag evaluated for the reading actor) and
    `change_payload` (the small payload pushed to front-ends)
  * a notifier that publishes change events to every bound instance after commit

  ## DSL

  #{Spark.Dsl.Extension.doc_index([@feature_flags])}
  #{Spark.Dsl.Extension.doc([@feature_flags])}
  """

  use Spark.Dsl.Extension,
    sections: [@feature_flags],
    transformers: [AshFeatureFlags.Resource.Transformers.AddFlagFields],
    verifiers: [AshFeatureFlags.Resource.Verifiers.VerifyFlagFields]

  @doc false
  def bind(resource, instance) do
    key = {__MODULE__, :instances, resource}
    current = :persistent_term.get(key, [])
    unless instance in current, do: :persistent_term.put(key, [instance | current])
    :ok
  end

  @doc false
  def unbind(resource, instance) do
    key = {__MODULE__, :instances, resource}
    :persistent_term.put(key, List.delete(:persistent_term.get(key, []), instance))
    :ok
  end

  @doc "The started instances whose `Store.Ash` reads from `resource`."
  def instances(resource), do: :persistent_term.get({__MODULE__, :instances, resource}, [])

  @doc "The writable fields of a flag (what `create` accepts; `update` accepts all but `key`)."
  def writable_fields,
    do: [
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
      :metadata
    ]

  @doc "The variants a flag gets when none are given: `%{\"on\" => true, \"off\" => false}`."
  @spec default_variants() :: map()
  def default_variants, do: %{"on" => true, "off" => false}

  @doc "Every field that makes up a flag definition."
  def flag_fields,
    do: writable_fields() ++ [:archived, :version, :updated_at]
end

defmodule AshFeatureFlags.Resource.Info do
  @moduledoc "Introspection for `AshFeatureFlags.Resource`."
  use Spark.InfoGenerator, extension: AshFeatureFlags.Resource, sections: [:feature_flags]

  @doc "Returns true if the resource uses the extension."
  def flag_resource?(resource) do
    Spark.Dsl.is?(resource, Ash.Resource) and
      AshFeatureFlags.Resource in Spark.extensions(resource)
  end
end
