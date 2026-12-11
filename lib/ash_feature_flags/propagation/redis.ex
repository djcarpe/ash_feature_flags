if Code.ensure_loaded?(Redix) do
  defmodule AshFeatureFlags.Propagation.Redis do
    @own [
      channel: [
        type: :string,
        doc: "Pub/sub channel. Defaults to `\"ash_feature_flags:<Instance>\"`."
      ],
      format: [
        type: {:in, [:binary, :json]},
        default: :binary,
        doc: "Payload format of published events."
      ],
      refresh_on_reconnect: [
        type: :boolean,
        default: true,
        doc: "Clear the cache and dispatch a `:refreshed` event after the subscriber reconnects."
      ],
      instance: [type: :atom, doc: "The instance (set by the library)."]
    ]

    @moduledoc """
    Propagates flag changes through Redis (or Valkey) pub/sub, for nodes that
    are not one BEAM cluster: several clusters, nodes without distribution,
    or services in other languages that want to hear about flag changes.

        config :my_app, MyApp.Flags,
          store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
          cache: AshFeatureFlags.Cache.ETS,
          propagation: [
            AshFeatureFlags.Propagation.PG,
            {AshFeatureFlags.Propagation.Redis, url: "redis://redis.internal:6379"}
          ]

    Every node runs a `Redix.PubSub` connection subscribed to the channel
    `"ash_feature_flags:<Instance>"` and a `Redix` connection that publishes to
    it. Events received on the channel go to
    `AshFeatureFlags.Instance.receive_remote/2`, which drops this node's own
    events (Redis echoes them back), duplicates already seen through another
    transport (so PG plus Redis is safe) and stale versions, then invalidates
    the cache and notifies local subscribers. Received events are never
    published again.

    Pub/sub channels are global to a Redis server (not per database), so give
    instances that must not hear each other different `:channel`s.

    ## Payload formats

      * `format: :binary` (default) - the event encoded by
        `AshFeatureFlags.Propagation.encode/1` (Erlang external term format,
        decoded with `:safe`), carrying the full flag definition.
      * `format: :json` - a JSON object so services in any language can listen:

            {"id": "4vQ...", "type": "updated", "key": "new_checkout", "version": 7,
             "at": "2026-12-11T10:00:00.000000Z", "instance": "MyApp.Flags",
             "origin": "app@10.0.0.4", "tenant": null, "flag": {"key": "new_checkout", ...}}

        It is `AshFeatureFlags.Event.to_map/1` plus `instance`, `origin`,
        `tenant` (strings and numbers are kept, other tenant terms are sent
        through `inspect/1`) and `flag` (`AshFeatureFlags.Flag.to_map/1`, left
        out when its metadata is not JSON-encodable). Other services can also
        publish such JSON objects (at least `id` and `type`; use an `origin`
        that names the publisher) to make Elixir nodes drop their caches.

    Receivers accept both formats whatever `:format` says, so a deployment can
    switch formats node by node.

    ## Failures

    Publishing never raises into the code that changed the flag: when Redis
    is unreachable the event is dropped for this transport,
    `[:ash_feature_flags, :propagation, :error]` telemetry is emitted, and a
    warning is logged once per outage. While the subscriber is disconnected
    events can be missed, so after it re-subscribes the instance's cache is
    cleared and local subscribers get a `:refreshed` event (disable with
    `refresh_on_reconnect: false`).

    ## Options

    #{Spark.Options.docs(AshFeatureFlags.Cache.Redis.Options.connection_schema() ++ Keyword.delete(@own, :instance))}
    """

    @behaviour AshFeatureFlags.Propagation

    use GenServer
    require Logger

    alias AshFeatureFlags.Cache.Errors
    alias AshFeatureFlags.Cache.Redis.Options
    alias AshFeatureFlags.{Event, Flag, Instance, Propagation}

    @doc false
    def schema, do: Options.connection_schema() ++ @own

    @doc false
    @impl AshFeatureFlags.Propagation
    @spec child_spec(keyword()) :: Supervisor.child_spec()
    def child_spec(opts) do
      opts = Spark.Options.validate!(opts, schema())
      instance = Keyword.fetch!(opts, :instance)
      base = base_name(opts)
      start_opts = Options.redix_start_options(opts)
      :persistent_term.put({__MODULE__, base}, Errors.new(__MODULE__, instance, error_event()))

      children = [
        Supervisor.child_spec({Redix, Keyword.put(start_opts, :name, publisher(base))},
          id: :publisher
        ),
        %{
          id: :pubsub,
          start: {Redix.PubSub, :start_link, [Keyword.put(start_opts, :name, pubsub(base))]}
        },
        %{
          id: :listener,
          start:
            {GenServer, :start_link,
             [
               __MODULE__,
               %{
                 instance: instance,
                 base: base,
                 channel: channel(opts),
                 refresh_on_reconnect: opts[:refresh_on_reconnect]
               },
               [name: listener(base)]
             ]}
        }
      ]

      %{
        id: {__MODULE__, base},
        type: :supervisor,
        start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
      }
    end

    @impl AshFeatureFlags.Propagation
    @spec broadcast(keyword(), Event.t()) :: :ok
    def broadcast(opts, %Event{} = event) do
      base = base_name(opts)

      errors =
        :persistent_term.get({__MODULE__, base}, nil) ||
          Errors.new(__MODULE__, opts[:instance], error_event())

      payload = encode(event, Keyword.get(opts, :format, :binary))

      case Redix.command(publisher(base), ["PUBLISH", channel(opts), payload],
             timeout: Keyword.get(opts, :timeout, 5_000)
           ) do
        {:ok, _receivers} -> Errors.succeeded(errors)
        {:error, reason} -> Errors.failed(errors, :publish, reason)
      end
    catch
      :exit, reason ->
        errors = :persistent_term.get({__MODULE__, base_name(opts)}, nil)
        if errors, do: Errors.failed(errors, :publish, {:exit, reason})
        :ok
    end

    @doc "Returns the channel an instance's events are published on."
    @spec channel(keyword()) :: String.t()
    def channel(opts) do
      Keyword.get_lazy(opts, :channel, fn ->
        "ash_feature_flags:" <> inspect(Keyword.fetch!(opts, :instance))
      end)
    end

    defp error_event, do: [:ash_feature_flags, :propagation, :error]

    defp base_name(opts),
      do: opts[:name] || Module.concat(Keyword.fetch!(opts, :instance), RedisPropagation)

    defp publisher(base), do: :"#{base}.Publisher"
    defp pubsub(base), do: :"#{base}.PubSub"
    defp listener(base), do: :"#{base}.Listener"

    @doc """
    Waits until the instance's subscriber is subscribed to its channel (events
    published before that are not received). Takes the instance module, or the
    adapter options when they include `:name`. Useful in tests and at boot.

        :ok = AshFeatureFlags.Propagation.Redis.await_subscribed(MyApp.Flags)
    """
    @spec await_subscribed(module() | keyword(), timeout()) :: :ok
    def await_subscribed(instance_or_opts, timeout \\ 5_000)

    def await_subscribed(instance, timeout) when is_atom(instance),
      do: await_subscribed([instance: instance], timeout)

    def await_subscribed(opts, timeout) when is_list(opts) do
      GenServer.call(listener(base_name(opts)), :await_subscribed, timeout)
    end

    # -- payloads -----------------------------------------------------------------

    @doc """
    Encodes an event as published on the channel (`:binary` or `:json`).
    """
    @spec encode(Event.t(), :binary | :json) :: binary()
    def encode(%Event{} = event, :binary), do: Propagation.encode(event)

    def encode(%Event{} = event, :json) do
      map =
        event
        |> Event.to_map()
        |> Map.merge(%{
          "instance" => inspect(event.instance),
          "origin" => to_string(event.origin),
          "tenant" => json_tenant(event.tenant),
          "flag" => event.flag && Flag.to_map(event.flag)
        })

      case Jason.encode(map) do
        {:ok, json} -> json
        {:error, _} -> Jason.encode!(%{map | "flag" => nil})
      end
    end

    defp json_tenant(tenant) when is_binary(tenant) or is_number(tenant) or is_nil(tenant),
      do: tenant

    defp json_tenant(tenant), do: inspect(tenant)

    @doc """
    Decodes a payload received on the channel, in either format, into an event
    for `instance`.
    """
    @spec decode(binary(), module()) :: {:ok, Event.t()} | {:error, :invalid_event}
    def decode(<<131, _::binary>> = payload, instance) do
      with {:ok, event} <- Propagation.decode(payload, instance) do
        {:ok, %{event | flag: event.flag && fix_flag(event.flag)}}
      end
    end

    def decode(payload, instance) when is_binary(payload) do
      with {:ok, %{"id" => id, "type" => type} = map} when is_binary(id) <- Jason.decode(payload),
           {:ok, type} <- event_type(type) do
        {:ok,
         %Event{
           id: id,
           instance: instance,
           type: type,
           key: map["key"],
           version: map["version"],
           flag: (is_map(map["flag"]) && map["flag"] |> Flag.new() |> fix_flag()) || nil,
           tenant: map["tenant"],
           origin: map["origin"] || "unknown",
           at: parse_datetime(map["at"]) || DateTime.utc_now()
         }}
      else
        _ -> {:error, :invalid_event}
      end
    rescue
      _ -> {:error, :invalid_event}
    end

    defp event_type(type) when type in ~w(created updated deleted refreshed),
      do: {:ok, String.to_existing_atom(type)}

    defp event_type(_), do: :error

    # Flag.to_map/1 renders updated_at as ISO-8601; bring it back to a DateTime.
    defp fix_flag(%Flag{updated_at: at} = flag) when is_binary(at),
      do: %{flag | updated_at: parse_datetime(at)}

    defp fix_flag(flag), do: flag

    defp parse_datetime(value) when is_binary(value) do
      case DateTime.from_iso8601(value) do
        {:ok, dt, _} -> dt
        _ -> nil
      end
    end

    defp parse_datetime(_), do: nil

    # -- listener -----------------------------------------------------------------

    @impl GenServer
    def init(state) do
      {:ok, ref} = Redix.PubSub.subscribe(pubsub(state.base), state.channel, self())
      errors = :persistent_term.get({__MODULE__, state.base})

      {:ok,
       Map.merge(state, %{
         ref: ref,
         errors: errors,
         disconnected?: false,
         subscribed?: false,
         waiters: []
       })}
    end

    @impl GenServer
    def handle_call(:await_subscribed, _from, %{subscribed?: true} = state),
      do: {:reply, :ok, state}

    def handle_call(:await_subscribed, from, state),
      do: {:noreply, %{state | waiters: [from | state.waiters]}}

    @impl GenServer
    def handle_info(
          {:redix_pubsub, _pid, ref, :message, %{payload: payload}},
          %{ref: ref} = state
        ) do
      case decode(payload, state.instance) do
        {:ok, event} ->
          apply_remote(state, event)

        {:error, _} ->
          Logger.debug(
            "[ash_feature_flags] #{inspect(state.instance)} ignored an undecodable message on #{state.channel}"
          )
      end

      {:noreply, state}
    end

    def handle_info(
          {:redix_pubsub, _pid, ref, :disconnected, %{error: error}},
          %{ref: ref} = state
        ) do
      Errors.failed(state.errors, :subscribe, error)
      {:noreply, %{state | disconnected?: true, subscribed?: false}}
    end

    def handle_info({:redix_pubsub, _pid, ref, :subscribed, _}, %{ref: ref} = state) do
      Errors.succeeded(state.errors)

      if state.disconnected? and state.refresh_on_reconnect do
        apply_remote(
          state,
          Event.new(state.instance, :refreshed, origin: "#{node()}/redis-reconnect")
        )
      end

      for waiter <- state.waiters, do: GenServer.reply(waiter, :ok)
      {:noreply, %{state | disconnected?: false, subscribed?: true, waiters: []}}
    end

    def handle_info(_message, state), do: {:noreply, state}

    defp apply_remote(state, event) do
      Instance.receive_remote(state.instance, event)
    catch
      kind, reason ->
        Logger.warning(
          "[ash_feature_flags] #{inspect(state.instance)} failed to apply a remote event: " <>
            Exception.format_banner(kind, reason)
        )
    end
  end
end
