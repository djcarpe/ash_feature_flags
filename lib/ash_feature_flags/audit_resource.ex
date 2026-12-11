defmodule AshFeatureFlags.AuditResource do
  @moduledoc """
  Extension for the optional audit log of flag changes.

      defmodule MyApp.FeatureFlags.FlagAudit do
        use Ash.Resource,
          domain: MyApp.FeatureFlags,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshFeatureFlags.AuditResource]

        postgres do
          table "feature_flag_audits"
          repo MyApp.Repo
        end
      end

  and `audit_resource MyApp.FeatureFlags.FlagAudit` in the flag resource's
  `feature_flags` section. Each create, update, enable, disable, archive,
  unarchive and destroy of a flag then writes an entry in the same transaction
  with the flag before and after the change and the actor.

  Adds (unless already defined) the attributes `id`, `flag_key`, `action`,
  `version`, `before`, `after`, `actor_id`, `actor_type` and `inserted_at`, and
  the actions `read` and `record`. Entries are append-only: no update or
  destroy action is added.
  """

  use Spark.Dsl.Extension, transformers: [AshFeatureFlags.AuditResource.Transformer]

  @doc "Returns true if the resource uses this extension."
  def audit_resource?(resource) do
    Spark.Dsl.is?(resource, Ash.Resource) and __MODULE__ in Spark.extensions(resource)
  end
end

defmodule AshFeatureFlags.AuditResource.Transformer do
  @moduledoc false
  use Spark.Dsl.Transformer

  alias Ash.Resource.Builder
  alias Spark.Dsl.Transformer

  @impl true
  def before?(transformer) do
    transformer in [
      Ash.Resource.Transformers.DefaultAccept,
      Ash.Resource.Transformers.SetPrimaryActions,
      Ash.Resource.Transformers.CachePrimaryKey,
      Ash.Resource.Transformers.RequireUniqueFieldNames,
      Ash.Resource.Transformers.RequireUniqueActionNames
    ]
  end

  @fields [:flag_key, :action, :version, :before, :after, :actor_id, :actor_type]

  @impl true
  def transform(dsl) do
    has_pkey? = dsl |> Transformer.get_entities([:attributes]) |> Enum.any?(& &1.primary_key?)

    dsl
    |> then(fn dsl ->
      if has_pkey?,
        do: {:ok, dsl},
        else:
          Builder.add_new_attribute(dsl, :id, :uuid,
            primary_key?: true,
            allow_nil?: false,
            writable?: false,
            public?: true,
            default: &Ash.UUID.generate/0
          )
    end)
    |> Builder.add_new_attribute(:flag_key, :string, allow_nil?: false, public?: true)
    |> Builder.add_new_attribute(:action, :string, allow_nil?: false, public?: true)
    |> Builder.add_new_attribute(:version, :integer, public?: true)
    |> Builder.add_new_attribute(:before, :map, public?: true)
    |> Builder.add_new_attribute(:after, :map, public?: true)
    |> Builder.add_new_attribute(:actor_id, :string, public?: true)
    |> Builder.add_new_attribute(:actor_type, :string, public?: true)
    |> Builder.add_new_create_timestamp(:inserted_at, public?: true)
    |> Builder.add_new_action(:read, :read,
      primary?:
        not Enum.any?(Ash.Resource.Info.actions(dsl), &(&1.type == :read and &1.primary?)),
      pagination:
        Builder.build_pagination(
          keyset?: true,
          offset?: true,
          required?: false,
          countable: true,
          default_limit: 50
        )
    )
    |> Builder.add_new_action(:create, :record, accept: @fields)
  end
end
