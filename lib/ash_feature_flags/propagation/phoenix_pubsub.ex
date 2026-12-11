if Code.ensure_loaded?(Phoenix.PubSub) do
  defmodule AshFeatureFlags.Propagation.PhoenixPubSub do
    @moduledoc """
    Propagates flag changes through your application's `Phoenix.PubSub`, so
    they follow whatever PubSub adapter you run (the default PG adapter across
    a cluster, `Phoenix.PubSub.Redis` across clusters, ...).

        # application.ex
        children = [{Phoenix.PubSub, name: MyApp.PubSub}, MyApp.Flags, MyAppWeb.Endpoint]

        config :my_app, MyApp.Flags,
          store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
          cache: AshFeatureFlags.Cache.ETS,
          propagation: [{AshFeatureFlags.Propagation.PhoenixPubSub, pubsub: MyApp.PubSub}]

    Each node runs a listener subscribed to the topic
    `"ash_feature_flags:<Instance>"`. `broadcast/2` publishes the event with
    `Phoenix.PubSub.broadcast_from/4` excluding the local listener, so the
    node that made the change does not hear its own event; listeners on the
    other nodes pass it to `AshFeatureFlags.Instance.receive_remote/2`, which
    deduplicates, drops stale versions, invalidates the cache and notifies
    local subscribers without re-broadcasting.

    Options:

      * `:pubsub` (required) - the name of your `Phoenix.PubSub` server. It
        must start before the instance.
      * `:topic` - defaults to `"ash_feature_flags:<Instance>"`.
    """

    @behaviour AshFeatureFlags.Propagation

    use GenServer
    require Logger

    alias AshFeatureFlags.{Event, Instance}

    @doc false
    @impl AshFeatureFlags.Propagation
    @spec child_spec(keyword()) :: Supervisor.child_spec()
    def child_spec(opts) do
      instance = Keyword.fetch!(opts, :instance)
      pubsub = Keyword.fetch!(opts, :pubsub)

      %{
        id: {__MODULE__, instance},
        start:
          {GenServer, :start_link,
           [__MODULE__, {instance, pubsub, topic(opts)}, [name: listener_name(instance)]]}
      }
    end

    @impl AshFeatureFlags.Propagation
    @spec broadcast(keyword(), Event.t()) :: :ok | {:error, term()}
    def broadcast(opts, %Event{} = event) do
      instance = Keyword.fetch!(opts, :instance)
      from = Process.whereis(listener_name(instance)) || self()

      Phoenix.PubSub.broadcast_from(
        Keyword.fetch!(opts, :pubsub),
        from,
        topic(opts),
        {__MODULE__, event}
      )
    end

    @doc "Returns the topic an instance's events are published on."
    @spec topic(keyword()) :: String.t()
    def topic(opts) do
      Keyword.get_lazy(opts, :topic, fn ->
        "ash_feature_flags:" <> inspect(Keyword.fetch!(opts, :instance))
      end)
    end

    defp listener_name(instance), do: Module.concat(instance, PhoenixPubSubListener)

    # -- listener --------------------------------------------------------------

    @impl GenServer
    def init({instance, pubsub, topic}) do
      :ok = Phoenix.PubSub.subscribe(pubsub, topic)
      {:ok, %{instance: instance}}
    end

    @impl GenServer
    def handle_info({__MODULE__, %Event{} = event}, state) do
      try do
        Instance.receive_remote(state.instance, event)
      catch
        kind, reason ->
          Logger.warning(
            "[ash_feature_flags] #{inspect(state.instance)} failed to apply a remote event: " <>
              Exception.format_banner(kind, reason)
          )
      end

      {:noreply, state}
    end

    def handle_info(_message, state), do: {:noreply, state}
  end
end
