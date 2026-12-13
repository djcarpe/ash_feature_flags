defmodule AshFeatureFlags.Test.Authorization.Actor do
  @moduledoc false
  defstruct [:id, admin: false]
end

defmodule AshFeatureFlags.Test.Authorization.Permissions do
  @moduledoc false
  # Kept outside both the actor and the flag resource: changing a grant must
  # take effect without changing an actor/cache key or publishing a flag event.
  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(__MODULE__, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  def grant(%{id: id}, keys), do: grant(id, keys)

  def grant(id, keys) do
    true = :ets.insert(__MODULE__, {id, keys})
    :ok
  end

  def keys(%{id: id}) do
    case :ets.lookup(__MODULE__, id) do
      [{^id, keys}] -> keys
      [] -> []
    end
  end

  def keys(_), do: []

  def clear do
    true = :ets.delete_all_objects(__MODULE__)
    :ok
  end
end

defmodule AshFeatureFlags.Test.Authorization.VisibleKeys do
  @moduledoc false
  use Ash.Policy.FilterCheck

  alias AshFeatureFlags.Test.Authorization.Permissions

  @impl true
  def describe(_opts), do: "the actor has a current grant for the flag key"

  @impl true
  def filter(actor, _context, _opts) do
    # Keep a row-dependent filter even when there are no grants. Ash can
    # otherwise turn a literal `key in []` into a static forbidden error. No
    # fixture creates the reserved key, so a denied read is a filtered miss.
    keys = ["__ungranted_fixture_key__" | Permissions.keys(actor)]
    expr(key in ^keys)
  end
end

defmodule AshFeatureFlags.Test.Authorization.Flag do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.Core.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshFeatureFlags.Resource]

  multitenancy do
    strategy(:attribute)
    attribute(:org)
  end

  attributes do
    attribute(:org, :string, allow_nil?: false, public?: true)
  end

  policies do
    bypass actor_attribute_equals(:admin, true) do
      authorize_if(always())
    end

    policy action_type(:read) do
      authorize_if(AshFeatureFlags.Test.Authorization.VisibleKeys)
    end
  end
end

defmodule AshFeatureFlags.Test.Authorization.Flags do
  @moduledoc false
  use AshFeatureFlags
end

defmodule AshFeatureFlags.Test.Authorization.ListOnlyStore do
  @moduledoc false
  @behaviour AshFeatureFlags.Store

  alias AshFeatureFlags.Store.Ash, as: AshStore

  @impl true
  defdelegate init(opts), to: AshStore

  @impl true
  defdelegate capabilities(state), to: AshStore

  @impl true
  defdelegate children(state, instance), to: AshStore

  @impl true
  defdelegate list_flags(state, ctx), to: AshStore
end

defmodule AshFeatureFlags.Test.Authorization do
  @moduledoc false

  alias AshFeatureFlags.Test.Authorization.{Flag, Permissions}

  def seed!(tenant, key, enabled \\ true) do
    Flag
    |> Ash.Changeset.for_create(:create, %{key: key, enabled: enabled},
      tenant: tenant,
      authorize?: false
    )
    |> Ash.create!()
  end

  def reset!(tenants \\ ["a", "b"]) do
    Ash.DataLayer.Ets.stop(Flag)
    for tenant <- tenants, do: Ash.DataLayer.Ets.stop(Flag, tenant)
    Permissions.clear()
    :ok
  end
end
