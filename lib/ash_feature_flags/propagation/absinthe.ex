if Code.ensure_loaded?(Absinthe) do
  defmodule AshFeatureFlags.Propagation.Absinthe do
    @moduledoc """
    Pushes flag change events to the GraphQL subscriptions defined by
    `AshFeatureFlags.GraphQL` (`featureFlagEvents` and `featureFlagChanged`),
    for every store: Ash resources, hosted providers (through the poller) and
    memory stores.

        config :my_app, MyApp.Flags,
          store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
          propagation: [
            AshFeatureFlags.Propagation.PG,
            {AshFeatureFlags.Propagation.Absinthe, pubsub: MyAppWeb.Endpoint}
          ]

    `:pubsub` is the module given to `{Absinthe.Subscription, MyAppWeb.Endpoint}`
    (an endpoint using `Absinthe.Phoenix.Endpoint` or
    `AshGraphql.Subscription.Endpoint`, or any `Absinthe.Subscription.Pubsub`).

    ## Which node publishes (`:mode`)

    Absinthe already distributes: `Absinthe.Subscription.publish/3` broadcasts
    the event to the subscription proxies of every node over Phoenix.PubSub, and
    each node runs the documents of its own sockets. Publishing the same event
    from several nodes would push it to every client several times. So:

      * `:origin` (default) - the event is published once, through
        `Absinthe.Subscription.publish/3`, by the node where the change happened
        (the node that ran the Ash action, or whose poller saw the provider
        change). Events that arrive from other nodes through other propagation
        adapters are not published again. Use this when every node serving
        GraphQL sockets shares the endpoint's Phoenix.PubSub (the usual Phoenix
        cluster). Other nodes may receive the Absinthe event before their own
        instance has applied the change, so `featureFlagChanged` evaluates the
        definition carried by the event rather than the local cache.

      * `:every_node` - every node publishes every event it applies, local or
        remote, with `Absinthe.Subscription.Local.publish_mutation/3`, which
        runs only that node's subscriptions and sends nothing across nodes. Use
        this when the nodes do not share an Absinthe pubsub (separate clusters
        linked by `Propagation.Redis`, or a non-distributed PubSub adapter).
        Every node must receive every event, so configure another propagation
        adapter (PG, PhoenixPubSub or Redis) alongside.

    In both modes publishing happens in a process the adapter starts under the
    instance supervisor, not in the process that wrote the flag, so a write
    does not wait for subscription documents to run. Events are skipped (with
    a debug log) while `Absinthe.Subscription` for the pubsub is not running.

    ## Options

      * `:pubsub` (required) - the Absinthe pubsub module (usually the endpoint).
      * `:mode` - `:origin` (default) or `:every_node`, see above.
    """

    @behaviour AshFeatureFlags.Propagation

    use GenServer
    require Logger

    alias AshFeatureFlags.Event
    alias AshFeatureFlags.GraphQL.Resolvers

    @modes [:origin, :every_node]

    @impl AshFeatureFlags.Propagation
    @spec child_spec(keyword()) :: Supervisor.child_spec()
    def child_spec(opts) do
      instance = Keyword.fetch!(opts, :instance)
      _ = Keyword.fetch!(opts, :pubsub)
      mode = Keyword.get(opts, :mode, :origin)

      unless mode in @modes do
        raise ArgumentError,
              "#{inspect(__MODULE__)} :mode must be one of #{inspect(@modes)}, got: #{inspect(mode)}"
      end

      %{
        id: {__MODULE__, instance},
        start: {__MODULE__, :start_link, [Keyword.put(opts, :mode, mode)]}
      }
    end

    @doc false
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @doc """
    Does nothing: the process started by `child_spec/1` receives every event
    the instance applies (local ones from `AshFeatureFlags.Instance.publish/2`
    and remote ones from `receive_remote/2`) and publishes according to `:mode`.
    """
    @impl AshFeatureFlags.Propagation
    @spec broadcast(keyword(), Event.t()) :: :ok
    def broadcast(_opts, %Event{}), do: :ok

    @doc """
    Publishes one event to Absinthe now, in the calling process.

    With `mode: :origin` it goes to every node through
    `Absinthe.Subscription.publish/3`; with `mode: :every_node` only this
    node's subscriptions run. Returns `:skipped` when `Absinthe.Subscription`
    is not running for `pubsub`.
    """
    @spec publish(module(), Event.t(), :origin | :every_node) :: :ok | :skipped
    def publish(pubsub, %Event{} = event, mode \\ :origin) do
      if Process.whereis(Absinthe.Subscription.registry_name(pubsub)) do
        fields = Resolvers.subscribed_fields(event)

        case mode do
          :origin -> Absinthe.Subscription.publish(pubsub, event, fields)
          :every_node -> Absinthe.Subscription.Local.publish_mutation(pubsub, event, fields)
        end

        :ok
      else
        Logger.debug(
          "[ash_feature_flags] Absinthe.Subscription is not running for #{inspect(pubsub)}; event skipped"
        )

        :skipped
      end
    end

    @impl GenServer
    def init(opts) do
      instance = Keyword.fetch!(opts, :instance)
      :ok = AshFeatureFlags.Subscribers.subscribe(instance, :all)

      {:ok,
       %{
         instance: instance,
         pubsub: Keyword.fetch!(opts, :pubsub),
         mode: Keyword.fetch!(opts, :mode)
       }}
    end

    @impl GenServer
    def handle_info(
          {:ash_feature_flags, instance, %Event{} = event},
          %{instance: instance} = state
        ) do
      if state.mode == :every_node or to_string(event.origin) == to_string(node()) do
        try do
          publish(state.pubsub, %{event | instance: instance}, state.mode)
        catch
          kind, error ->
            Logger.warning(
              "[ash_feature_flags] #{inspect(instance)} Absinthe publish failed: " <>
                Exception.format(kind, error, __STACKTRACE__)
            )
        end
      end

      {:noreply, state}
    end

    def handle_info(_message, state), do: {:noreply, state}
  end
end
