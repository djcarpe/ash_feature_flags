defmodule AshFeatureFlags.Test.DashboardDomain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource AshFeatureFlags.Test.DashboardFlag
    resource AshFeatureFlags.Test.DashboardFlagAudit
    resource AshFeatureFlags.Test.DashboardSecureFlag
    resource AshFeatureFlags.Test.DashboardSecureAudit
    resource AshFeatureFlags.Test.DashboardUser
  end
end

defmodule AshFeatureFlags.Test.DashboardUser do
  @moduledoc false
  use Ash.Resource, domain: AshFeatureFlags.Test.DashboardDomain, data_layer: Ash.DataLayer.Ets

  attributes do
    uuid_primary_key :id
    attribute :email, :string, public?: true
    attribute :admin, :boolean, default: false, public?: true
  end

  actions do
    defaults [:read, create: [:email, :admin]]
  end
end

defmodule AshFeatureFlags.Test.DashboardFlagAudit do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.DashboardDomain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.AuditResource]
end

defmodule AshFeatureFlags.Test.DashboardFlag do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.DashboardDomain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    audit_resource AshFeatureFlags.Test.DashboardFlagAudit
  end
end

defmodule AshFeatureFlags.Test.DashboardSecureAudit do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.DashboardDomain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.AuditResource]
end

defmodule AshFeatureFlags.Test.DashboardSecureFlag do
  @moduledoc false
  # Everyone may read; only admins may write.
  use Ash.Resource,
    domain: AshFeatureFlags.Test.DashboardDomain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    audit_resource AshFeatureFlags.Test.DashboardSecureAudit
  end

  policies do
    policy action_type([:read, :action]) do
      authorize_if always()
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:admin, true)
    end
  end
end

defmodule AshFeatureFlags.Test.DashboardFlags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Ash, resource: AshFeatureFlags.Test.DashboardFlag},
    cache: AshFeatureFlags.Cache.ETS
end

defmodule AshFeatureFlags.Test.DashboardSecureFlags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Ash, resource: AshFeatureFlags.Test.DashboardSecureFlag}
end

defmodule AshFeatureFlags.Test.DashboardProviderStore do
  @moduledoc false
  # Stands in for a read-only external provider that lists definitions.
  @behaviour AshFeatureFlags.Store

  alias AshFeatureFlags.Flag

  @impl true
  def init(opts), do: {:ok, %{flags: Keyword.get(opts, :flags, [])}}

  @impl true
  def capabilities(_), do: [:list, :local_evaluation]

  @impl true
  def list_flags(state, _ctx) do
    {:ok, Enum.map(state.flags, &(&1 |> Flag.new() |> Map.put(:source, :launch_darkly)))}
  end
end

defmodule AshFeatureFlags.Test.DashboardProviderFlags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store:
      {AshFeatureFlags.Test.DashboardProviderStore,
       flags: [
         %{
           key: "remote_banner",
           enabled: true,
           description: "From the provider",
           tags: ["remote"]
         },
         %{
           key: "remote_theme",
           kind: :string,
           variants: %{"a" => "classic", "b" => "neo"},
           default_variant: "b",
           off_variant: "a"
         }
       ]}
end

defmodule AshFeatureFlags.Test.DashboardRemoteStore do
  @moduledoc false
  # Stands in for a provider that only evaluates remotely (no definitions).
  @behaviour AshFeatureFlags.Store

  alias AshFeatureFlags.Evaluation

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def capabilities(_), do: [:remote_evaluation]

  @impl true
  def list_flags(_state, _ctx), do: {:error, :not_supported}

  @impl true
  def evaluate_all(_state, ctx) do
    plan = ctx.attributes["plan"]

    {:ok,
     %{
       "remote_limit" => %Evaluation{
         key: "remote_limit",
         value: if(plan == "pro", do: 100, else: 10),
         variant: "tier",
         reason: :targeting_match
       },
       "remote_off" => %Evaluation{
         key: "remote_off",
         value: false,
         variant: "off",
         reason: :disabled
       }
     }}
  end
end

defmodule AshFeatureFlags.Test.DashboardRemoteFlags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: AshFeatureFlags.Test.DashboardRemoteStore
end
