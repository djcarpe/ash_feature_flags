defmodule AshFeatureFlags.Test.Core do
  @moduledoc """
  Fixtures for the core test suite (`test/ash_feature_flags/core`): instance
  modules, fake stores, caches and propagation adapters, and resources that
  exercise the extension's options and overrides.

      start_supervised!({AshFeatureFlags.Test.Core.MemoryInstance, store: {AshFeatureFlags.Store.Memory, flags: []}})
  """

  @doc "Attaches a telemetry handler that sends `{:telemetry, event, measurements, metadata}` to the caller."
  @spec attach_telemetry([[atom()]]) :: String.t()
  def attach_telemetry(events) do
    id = "core-test-#{System.unique_integer([:positive])}"
    pid = self()

    :telemetry.attach_many(
      id,
      events,
      fn event, measurements, metadata, _ ->
        send(pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
    id
  end

  @doc "Counts the `{:telemetry, event, _, _}` messages already in the mailbox, removing them."
  @spec drain_count([atom()]) :: non_neg_integer()
  def drain_count(event), do: drain_count(event, 0)

  defp drain_count(event, acc) do
    receive do
      {:telemetry, ^event, _, _} -> drain_count(event, acc + 1)
    after
      0 -> acc
    end
  end
end

# -- instances (each test file uses its own, so state never leaks) -----------

for name <-
      ~w(MemoryInstance CachedInstance ConfigInstance RemoteInstance FaultyInstance AshInstance
               PolicyInstance SecondInstance TestingInstance StoreAshInstance) do
  defmodule Module.concat(AshFeatureFlags.Test.Core, name) do
    @moduledoc false
    use AshFeatureFlags, otp_app: :ash_feature_flags, store: AshFeatureFlags.Store.Memory
  end
end

defmodule AshFeatureFlags.Test.Core.UseOptsInstance do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags_core_test,
    store: AshFeatureFlags.Store.Memory,
    ttl: 1_000,
    negative_ttl: 1_000,
    dedupe_window: 1_000
end

# -- fake stores ----------------------------------------------------------------

defmodule AshFeatureFlags.Test.Core.FakeStore do
  @moduledoc false
  # A configurable store. `mode`:
  #   :ok       - serves `flags`
  #   :error    - every call returns {:error, :boom}
  #   :raise    - every call raises
  #   :throw    - every call throws
  #   :garbage  - every call returns an unexpected value
  # `capabilities` overrides the reported capabilities (e.g. read-only).
  # `notify` is a pid that receives {:store_call, fun, key}.
  @behaviour AshFeatureFlags.Store

  alias AshFeatureFlags.{Evaluation, Flag}

  @impl true
  def init(opts) do
    {:ok,
     %{
       mode: Keyword.get(opts, :mode, :ok),
       flags: opts |> Keyword.get(:flags, []) |> Enum.map(&Flag.new/1),
       capabilities: Keyword.get(opts, :capabilities, [:list, :local_evaluation]),
       notify: Keyword.get(opts, :notify)
     }}
  end

  @impl true
  def capabilities(state), do: state.capabilities

  @impl true
  def fetch_flag(state, key, _ctx) do
    call(state, :fetch_flag, key, fn ->
      case Enum.find(state.flags, &(&1.key == key)) do
        nil -> {:error, :not_found}
        flag -> {:ok, flag}
      end
    end)
  end

  @impl true
  def list_flags(state, _ctx), do: call(state, :list_flags, nil, fn -> {:ok, state.flags} end)

  @impl true
  def evaluate_all(state, ctx) do
    call(state, :evaluate_all, nil, fn ->
      {:ok,
       Map.new(state.flags, fn flag ->
         {flag.key,
          %Evaluation{
            key: flag.key,
            value: Map.get(flag.variants, flag.default_variant),
            variant: flag.default_variant,
            reason: :targeting_match,
            metadata: %{targeting_key: ctx.targeting_key}
          }}
       end)}
    end)
  end

  defp call(state, fun, key, ok) do
    if state.notify, do: send(state.notify, {:store_call, fun, key})

    case state.mode do
      :ok -> ok.()
      :error -> {:error, :boom}
      :raise -> raise "store exploded"
      :throw -> throw(:store_threw)
      :garbage -> :what
    end
  end
end

defmodule AshFeatureFlags.Test.Core.ListOnlyStore do
  @moduledoc false
  # No fetch_flag/3: the instance must find flags through list_flags/2.
  @behaviour AshFeatureFlags.Store

  @impl true
  def init(opts),
    do: {:ok, opts |> Keyword.get(:flags, []) |> Enum.map(&AshFeatureFlags.Flag.new/1)}

  @impl true
  def capabilities(_), do: [:list, :local_evaluation]
  @impl true
  def list_flags(flags, _ctx), do: {:ok, flags}
end

defmodule AshFeatureFlags.Test.Core.FailingInitStore do
  @moduledoc false
  @behaviour AshFeatureFlags.Store
  @impl true
  def init(_opts), do: {:error, :no_backend}
  @impl true
  def capabilities(_), do: []
  @impl true
  def list_flags(_, _), do: {:ok, []}
end

defmodule AshFeatureFlags.Test.Core.RaisingCache do
  @moduledoc false
  # Every operation raises: the instance must fall back to the store.
  @behaviour AshFeatureFlags.Cache
  @impl true
  def init(_), do: {:ok, nil}
  @impl true
  def get(_, _), do: raise("cache get exploded")
  @impl true
  def put(_, _, _, _), do: raise("cache put exploded")
  @impl true
  def delete(_, _), do: raise("cache delete exploded")
  @impl true
  def clear(_), do: :ok
end

# -- propagation ----------------------------------------------------------------

defmodule AshFeatureFlags.Test.Core.SpyPropagation do
  @moduledoc false
  # Sends {:broadcast, opts[:tag], event} to opts[:pid]; `mode: :error | :raise` fails.
  @behaviour AshFeatureFlags.Propagation

  @impl true
  def child_spec(_opts), do: :ignore

  @impl true
  def broadcast(opts, event) do
    send(opts[:pid], {:broadcast, opts[:tag], event})

    case opts[:mode] do
      :error -> {:error, :unreachable}
      :raise -> raise "broadcast exploded"
      _ -> :ok
    end
  end
end

# -- resources --------------------------------------------------------------------

defmodule AshFeatureFlags.Test.Core.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    allow_unregistered? true
  end
end

defmodule AshFeatureFlags.Test.Core.PolicyFlag do
  @moduledoc false
  # Only actors may read; only admins may write; anyone may evaluate.
  use Ash.Resource,
    domain: AshFeatureFlags.Test.Core.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshFeatureFlags.Resource]

  policies do
    policy action_type(:read) do
      authorize_if actor_present()
    end

    policy action([:evaluate, :evaluate_all]) do
      authorize_if always()
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:admin, true)
    end
  end
end

defmodule AshFeatureFlags.Test.Core.CustomFlag do
  @moduledoc false
  # User-defined attributes and actions with the extension's names must win.
  use Ash.Resource,
    domain: AshFeatureFlags.Test.Core.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    key_max_length(10)
  end

  attributes do
    uuid_primary_key :uid
    attribute :description, :string, public?: true, default: "custom default"
  end

  actions do
    read :read do
      primary? true
      pagination offset?: true, required?: false, default_limit: 2
    end

    create :create do
      primary? true
      accept [:key, :description, :enabled]
    end
  end
end

defmodule AshFeatureFlags.Test.Core.NoActionsFlag do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.Core.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    define_actions?(false)
  end

  actions do
    defaults [:read]
  end
end

defmodule AshFeatureFlags.Test.Core.MultiFlag do
  @moduledoc false
  # Multitenant (attribute strategy) flag resource.
  use Ash.Resource,
    domain: AshFeatureFlags.Test.Core.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource]

  multitenancy do
    strategy :attribute
    attribute :org
  end

  attributes do
    attribute :org, :string, allow_nil?: false, public?: true
  end
end

defmodule AshFeatureFlags.Test.Core.CompositeActor do
  @moduledoc false
  use Ash.Resource, domain: AshFeatureFlags.Test.Core.Domain, data_layer: Ash.DataLayer.Ets

  attributes do
    attribute :org_id, :string, primary_key?: true, allow_nil?: false, public?: true
    attribute :user_id, :integer, primary_key?: true, allow_nil?: false, public?: true
    attribute :role, :string, public?: true
  end

  actions do
    defaults [:read, create: [:org_id, :user_id, :role]]
  end
end

defmodule AshFeatureFlags.Test.Core.EmbeddedActor do
  @moduledoc false
  # An Ash resource with no primary key at all.
  use Ash.Resource, data_layer: :embedded

  attributes do
    attribute :name, :string, public?: true
  end
end
