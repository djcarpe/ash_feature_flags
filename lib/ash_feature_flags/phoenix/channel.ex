if Code.ensure_loaded?(Phoenix.Channel) do
  defmodule AshFeatureFlags.Phoenix.Channel do
    @moduledoc """
    A Phoenix channel that streams flag evaluations to a socket: the join reply
    carries the evaluated snapshot for the socket's actor and the join params'
    context, and every change event pushes the evaluations that changed for
    that socket.

    Either `use` it in your own channel module (options are compiled in):

        defmodule MyAppWeb.FlagChannel do
          use AshFeatureFlags.Phoenix.Channel,
            instance: MyApp.Flags,
            actor: :current_user
        end

        # MyAppWeb.UserSocket
        channel "feature_flags", MyAppWeb.FlagChannel
        channel "feature_flags:*", MyAppWeb.FlagChannel

    or route to it directly and pass the options as socket assigns:

        channel "feature_flags:*", AshFeatureFlags.Phoenix.Channel,
          assigns: %{ash_feature_flags: [instance: MyApp.Flags, actor: :current_user]}

    The topic is `"feature_flags"` or `"feature_flags:<anything>"` (the suffix
    is free for the app, e.g. a tenant or a user id; it does not change the
    evaluation). Options are those of `AshFeatureFlags.Plug.Support`; the
    actor and tenant resolvers and the `:context`/`:authorize` functions
    receive the `Phoenix.Socket`. By default the actor is the
    `:current_user` assign and the tenant the `:tenant` assign.

    ## Protocol

      * join params: `%{"context" => %{"targetingKey" => "u1", "country" => "NL"}, "keys" => ["a", "b"]}`
        (both optional); reply `%{"flags" => %{key => evaluation}, "etag" => etag}`
      * push `"flags_changed"`: `%{"flags" => %{key => evaluation}, "removed" => [key], "etag" => etag}`,
        only when this socket's evaluations changed
      * `"set_context"` with `%{"context" => map}`: re-evaluates with the new
        context, replies with the new snapshot
      * `"snapshot"`: replies with a fresh snapshot

    Evaluations have the JSON shape of `AshFeatureFlags.Plug.Support.evaluation_json/1`,
    the same as the SSE and snapshot endpoints, so the bundled TypeScript
    client's `phoenix` transport shares its state handling with them.

    A module that `use`s this one can override `join/3`, `handle_in/3` and
    `handle_info/2`, and call `join_flags/4`, `handle_flags_in/4` and
    `handle_flags_info/3` from its own clauses.
    """

    use Phoenix.Channel

    alias AshFeatureFlags.{Event, Subscribers}
    alias AshFeatureFlags.Plug.Support

    @assign :ash_feature_flags_channel

    defmacro __using__(opts) do
      quote location: :keep do
        use Phoenix.Channel

        @doc false
        def __ash_feature_flags_opts__, do: unquote(opts)

        @impl Phoenix.Channel
        def join(topic, params, socket),
          do:
            AshFeatureFlags.Phoenix.Channel.join_flags(
              topic,
              params,
              socket,
              __ash_feature_flags_opts__()
            )

        @impl Phoenix.Channel
        def handle_in(event, payload, socket),
          do:
            AshFeatureFlags.Phoenix.Channel.handle_flags_in(
              event,
              payload,
              socket,
              __ash_feature_flags_opts__()
            )

        @impl Phoenix.Channel
        def handle_info(message, socket),
          do:
            AshFeatureFlags.Phoenix.Channel.handle_flags_info(
              message,
              socket,
              __ash_feature_flags_opts__()
            )

        defoverridable join: 3, handle_in: 3, handle_info: 2
      end
    end

    # -- routed directly -------------------------------------------------------------

    @impl Phoenix.Channel
    def join(topic, params, socket), do: join_flags(topic, params, socket, [])

    @impl Phoenix.Channel
    def handle_in(event, payload, socket), do: handle_flags_in(event, payload, socket, [])

    @impl Phoenix.Channel
    def handle_info(message, socket), do: handle_flags_info(message, socket, [])

    # -- implementation ------------------------------------------------------------------

    @doc """
    Joins `topic`: subscribes to the instance, replies with the snapshot.
    `opts` are merged over the `:ash_feature_flags` socket assign.
    """
    @spec join_flags(String.t(), map(), Phoenix.Socket.t(), keyword()) ::
            {:ok, map(), Phoenix.Socket.t()} | {:error, map()}
    def join_flags(topic, params, socket, opts) do
      opts = options(socket, opts)
      params = if is_map(params), do: params, else: %{}

      cond do
        not topic?(topic) ->
          {:error, %{reason: "unknown topic"}}

        Support.authorize(socket, opts) != :ok ->
          {:error, %{reason: "unauthorized"}}

        not (is_nil(params["context"]) or is_map(params["context"])) ->
          {:error, %{reason: "context must be an object"}}

        true ->
          keys = Support.parse_keys(params["keys"])
          ctx = Support.context(socket, opts, params["context"])
          :ok = Subscribers.subscribe(opts.instance, keys || :all)
          %{flags: flags, etag: etag} = Support.snapshot(opts, ctx, keys)
          state = %{opts: opts, ctx: ctx, keys: keys, current: flags, etag: etag}
          {:ok, %{"flags" => flags, "etag" => etag}, assign(socket, @assign, state)}
      end
    end

    defp topic?("feature_flags"), do: true
    defp topic?("feature_flags:" <> _), do: true
    defp topic?(_), do: false

    defp options(socket, opts) do
      assigned = socket.assigns[:ash_feature_flags] || []
      assigned |> Enum.to_list() |> Keyword.merge(opts) |> Support.init!()
    end

    @doc "Handles `set_context` and `snapshot` messages from the client."
    @spec handle_flags_in(String.t(), term(), Phoenix.Socket.t(), keyword()) ::
            {:reply, {:ok | :error, map()}, Phoenix.Socket.t()}
    def handle_flags_in("set_context", %{"context" => context}, socket, _opts)
        when is_map(context) or is_nil(context) do
      state = socket.assigns[@assign]
      ctx = Support.context(socket, state.opts, context)
      %{flags: flags, etag: etag} = Support.snapshot(state.opts, ctx, state.keys)
      state = %{state | ctx: ctx, current: flags, etag: etag}
      {:reply, {:ok, %{"flags" => flags, "etag" => etag}}, assign(socket, @assign, state)}
    end

    def handle_flags_in("snapshot", _payload, socket, _opts) do
      state = socket.assigns[@assign]
      %{flags: flags, etag: etag} = Support.snapshot(state.opts, state.ctx, state.keys)
      state = %{state | current: flags, etag: etag}
      {:reply, {:ok, %{"flags" => flags, "etag" => etag}}, assign(socket, @assign, state)}
    end

    def handle_flags_in(event, _payload, socket, _opts) do
      {:reply, {:error, %{"reason" => "unknown event #{inspect(event)}"}}, socket}
    end

    @doc "Handles change events of the instance: pushes `flags_changed` when this socket's evaluations changed."
    @spec handle_flags_info(term(), Phoenix.Socket.t(), keyword()) ::
            {:noreply, Phoenix.Socket.t()}
    def handle_flags_info({:ash_feature_flags, instance, %Event{} = event}, socket, _opts) do
      state = socket.assigns[@assign]

      if state && state.opts.instance == instance do
        events = [event | drain(instance, [])]

        case Support.changed_keys(events, state.ctx.tenant) do
          [] ->
            {:noreply, socket}

          keys ->
            new = Support.reevaluate(state.opts, state.ctx, state.current, keys, state.keys)

            case Support.diff(state.current, new) do
              {changed, []} when changed == %{} ->
                {:noreply, socket}

              {changed, removed} ->
                etag = Support.etag(new)

                push(socket, "flags_changed", %{
                  "flags" => changed,
                  "removed" => removed,
                  "etag" => etag
                })

                {:noreply, assign(socket, @assign, %{state | current: new, etag: etag})}
            end
        end
      else
        {:noreply, socket}
      end
    end

    def handle_flags_info(_message, socket, _opts), do: {:noreply, socket}

    defp drain(instance, acc) do
      receive do
        {:ash_feature_flags, ^instance, %Event{} = event} -> drain(instance, [event | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end
  end
end
