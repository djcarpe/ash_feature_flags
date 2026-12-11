defmodule AshFeatureFlags.Test.WebTsFlag do
  @moduledoc false
  # A flag resource exposed through ash_typescript (typed RPC + typed channel).
  use Ash.Resource,
    domain: AshFeatureFlags.Test.WebTsDomain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource, AshTypescript.Resource],
    notifiers: [Ash.Notifier.PubSub]

  require AshFeatureFlags.TypeScript

  typescript do
    type_name "FeatureFlag"
  end

  actions do
    AshFeatureFlags.TypeScript.actions()
  end

  calculations do
    AshFeatureFlags.TypeScript.calculations()
  end

  pub_sub do
    module AshFeatureFlags.Test.WebEndpoint
    prefix "flag_events"
    AshFeatureFlags.TypeScript.publish_flag_changes()
  end
end

defmodule AshFeatureFlags.Test.WebTsDomain do
  @moduledoc false
  use Ash.Domain, extensions: [AshTypescript.Rpc]

  require AshFeatureFlags.TypeScript

  typescript_rpc do
    resource AshFeatureFlags.Test.WebTsFlag do
      AshFeatureFlags.TypeScript.flag_rpc_actions()
    end
  end

  resources do
    resource AshFeatureFlags.Test.WebTsFlag
  end
end

defmodule AshFeatureFlags.Test.WebTsChannel do
  @moduledoc false
  use AshFeatureFlags.TypeScript.Channel, resource: AshFeatureFlags.Test.WebTsFlag
end

defmodule AshFeatureFlags.Test.WebTsManifest do
  @moduledoc false
  use AshTypescript.Manifest,
    otp_app: :ash_feature_flags,
    domains: [AshFeatureFlags.Test.WebTsDomain],
    typed_channels: [AshFeatureFlags.Test.WebTsChannel]

end
