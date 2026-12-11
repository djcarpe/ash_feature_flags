defmodule AshFeatureFlags.Test.GraphQL.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshGraphql.Domain]

  graphql do
    authorize? false
  end

  resources do
    resource AshFeatureFlags.Test.GraphQL.Flag
  end
end

defmodule AshFeatureFlags.Test.GraphQL.Flag do
  @moduledoc false
  # A flag resource exposed through ash_graphql: CRUD, the generic evaluate
  # actions as queries and native subscriptions. Its own instance
  # (`AshFeatureFlags.Test.GraphQL.Flags`) publishes to Absinthe too.
  use Ash.Resource,
    domain: AshFeatureFlags.Test.GraphQL.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshFeatureFlags.Resource, AshGraphql.Resource]

  graphql do
    type :feature_flag

    queries do
      list :list_feature_flags, :read, paginate_with: nil
      get :feature_flag_by_key, :read, identity: :unique_key
      action :evaluate_feature_flag, :evaluate
      action :evaluate_feature_flags, :evaluate_all
    end

    mutations do
      create :create_feature_flag, :create
      update :update_feature_flag, :update, identity: :unique_key
      update :enable_feature_flag, :enable, identity: :unique_key
      update :disable_feature_flag, :disable, identity: :unique_key
      update :archive_feature_flag, :archive, identity: :unique_key
      destroy :destroy_feature_flag, :destroy, identity: :unique_key
    end

    subscriptions do
      pubsub(AshFeatureFlags.Test.GraphQL.AshEndpoint)

      subscribe :feature_flag_record_changed do
        action_types([:create, :update, :destroy])
      end
    end
  end
end

defmodule AshFeatureFlags.Test.GraphQL.Flags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Ash, resource: AshFeatureFlags.Test.GraphQL.Flag},
    cache: AshFeatureFlags.Cache.ETS,
    propagation: [
      {AshFeatureFlags.Propagation.Absinthe, pubsub: AshFeatureFlags.Test.GraphQL.AshEndpoint}
    ]
end

defmodule AshFeatureFlags.Test.GraphQL.MemoryFlags do
  @moduledoc false
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Memory, flags: []},
    propagation: [
      {AshFeatureFlags.Propagation.Absinthe, pubsub: AshFeatureFlags.Test.GraphQL.PlainEndpoint}
    ]
end

defmodule AshFeatureFlags.Test.GraphQL.FlagTypes do
  @moduledoc false
  use AshFeatureFlags.GraphQL, instance: AshFeatureFlags.Test.GraphQL.Flags
end

defmodule AshFeatureFlags.Test.GraphQL.MemoryFlagTypes do
  @moduledoc false
  use AshFeatureFlags.GraphQL, instance: AshFeatureFlags.Test.GraphQL.MemoryFlags
end

defmodule AshFeatureFlags.Test.GraphQL.AshSchema do
  @moduledoc false
  # ash_graphql schema: ash_graphql defines `Json` and generates
  # `FeatureFlagEvaluation` from the resource, so both are left out of the import.
  use Absinthe.Schema
  use AshGraphql, domains: [AshFeatureFlags.Test.GraphQL.Domain]

  import_types(AshFeatureFlags.Test.GraphQL.FlagTypes, except: [:json, :feature_flag_evaluation])

  query do
    import_fields(:feature_flag_queries)
  end

  mutation do
  end

  subscription do
    import_fields(:feature_flag_subscriptions)
  end
end

defmodule AshFeatureFlags.Test.GraphQL.PlainSchema do
  @moduledoc false
  # Plain Absinthe, no ash_graphql: every type comes from the notation module.
  use Absinthe.Schema

  import_types(AshFeatureFlags.Test.GraphQL.MemoryFlagTypes)

  query do
    import_fields(:feature_flag_queries)
  end

  subscription do
    import_fields(:feature_flag_subscriptions)
  end
end

defmodule AshFeatureFlags.Test.GraphQL.ConfiguredSchema do
  @moduledoc false
  # Imports `AshFeatureFlags.GraphQL` directly; the instance comes from the
  # Absinthe context or the application config at runtime.
  use Absinthe.Schema

  import_types(AshFeatureFlags.GraphQL)

  query do
    import_fields(:feature_flag_queries)
  end
end

defmodule AshFeatureFlags.Test.GraphQL.Socket do
  @moduledoc false
  use Phoenix.Socket
  use Absinthe.Phoenix.Socket

  @impl true
  def connect(_params, socket, _connect_info), do: {:ok, socket}

  @impl true
  def id(_socket), do: nil
end

defmodule AshFeatureFlags.Test.GraphQL.AshEndpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :ash_feature_flags
  use AshGraphql.Subscription.Endpoint

  socket "/socket", AshFeatureFlags.Test.GraphQL.Socket
end

defmodule AshFeatureFlags.Test.GraphQL.PlainEndpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :ash_feature_flags
  use Absinthe.Phoenix.Endpoint

  socket "/socket", AshFeatureFlags.Test.GraphQL.Socket
end

defmodule AshFeatureFlags.Test.GraphQL.Case do
  @moduledoc false
  # Starts the PubSub, both endpoints and their Absinthe.Subscription
  # supervisors once per test module.
  use ExUnit.CaseTemplate

  @pubsub AshFeatureFlags.Test.GraphQL.PubSub
  @endpoints [
    AshFeatureFlags.Test.GraphQL.AshEndpoint,
    AshFeatureFlags.Test.GraphQL.PlainEndpoint
  ]

  using do
    quote do
      import Phoenix.ChannelTest
      import AshFeatureFlags.Test.GraphQL.Case
    end
  end

  @doc false
  def start_web(_context \\ %{}) do
    for endpoint <- @endpoints do
      Application.put_env(:ash_feature_flags, endpoint, pubsub_server: @pubsub, server: false)
    end

    ExUnit.Callbacks.start_supervised!({Phoenix.PubSub, name: @pubsub})

    for endpoint <- @endpoints do
      ExUnit.Callbacks.start_supervised!(endpoint)

      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Absinthe.Subscription, endpoint},
          id: {Absinthe.Subscription, endpoint}
        )
      )
    end

    :ok
  end

  @doc "Joins the Absinthe control channel on `endpoint` with `schema` and the given Absinthe context."
  def join_absinthe(endpoint, schema, context) do
    socket =
      Phoenix.ChannelTest.__socket__(
        AshFeatureFlags.Test.GraphQL.Socket,
        nil,
        %{absinthe: %{schema: schema, opts: [context: context]}},
        endpoint,
        []
      )

    {:ok, _, socket} =
      Phoenix.ChannelTest.subscribe_and_join(
        socket,
        Absinthe.Phoenix.Channel,
        "__absinthe__:control"
      )

    socket
  end

  @doc "Pushes a subscription document and returns its subscription id."
  def subscribe_doc(socket, query, variables \\ %{}) do
    ref = Phoenix.ChannelTest.push(socket, "doc", %{"query" => query, "variables" => variables})

    receive do
      %Phoenix.Socket.Reply{ref: ^ref, status: :ok, payload: %{subscriptionId: id}} -> id
      %Phoenix.Socket.Reply{ref: ^ref} = reply -> raise "subscription failed: #{inspect(reply)}"
    after
      2_000 -> raise "no reply to subscription"
    end
  end
end
