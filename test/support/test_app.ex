defmodule AshFeatureFlags.Test.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource AshFeatureFlags.Test.Flag
    resource AshFeatureFlags.Test.FlagAudit
    resource AshFeatureFlags.Test.User
  end
end

defmodule AshFeatureFlags.Test.User do
  @moduledoc false
  use Ash.Resource, domain: AshFeatureFlags.Test.Domain, data_layer: Ash.DataLayer.Ets

  attributes do
    uuid_primary_key :id
    attribute :email, :string, public?: true
    attribute :plan, :string, public?: true
    attribute :admin, :boolean, default: false, public?: true
  end

  actions do
    defaults [:read, create: [:email, :plan, :admin]]
  end
end

defmodule AshFeatureFlags.Test.FlagAudit do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.AuditResource]
end

defmodule AshFeatureFlags.Test.Flag do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    audit_resource AshFeatureFlags.Test.FlagAudit
  end
end

defmodule AshFeatureFlags.Test.Flags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Ash, resource: AshFeatureFlags.Test.Flag},
    cache: AshFeatureFlags.Cache.ETS
end

defmodule AshFeatureFlags.Test.MemoryFlags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Memory, flags: []}
end
