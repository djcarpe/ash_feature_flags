if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshFeatureFlags.Plug.SSE do
    @moduledoc """
    A [Server-Sent Events](https://html.spec.whatwg.org/multipage/server-sent-events.html)
    stream of flag evaluations for the connection's context.

        # Phoenix router (any Plug server works; tested under Bandit)
        forward "/feature-flags/sse", AshFeatureFlags.Plug.SSE,
          instance: MyApp.Flags,
          actor: :current_user

    On connect the stream sends the reconnection delay and the full snapshot:

        retry: 3000

        event: flags
        id: Yp0kzZ0h0Hn8m2r8nN4vXy3x
        data: {"etag":"\\"Yp0k...\\"","flags":{"new_checkout":{"key":"new_checkout","value":true,...}}}

    Then, whenever the instance publishes a change event (local writes, other
    nodes through propagation, provider pollers), the connection re-evaluates
    the affected flags for its own context and sends only what changed for it:

        event: flag_changed
        id: 9fPq1sKcJ1vKkVQ0Rk3L2u1a
        data: {"etag":"\\"9fPq...\\"","flags":{"new_checkout":{...}},"removed":["old_flag"]}

    A change that does not alter this connection's evaluations sends nothing.
    Event ids are the ETag of the connection's full state, the same ETag
    `AshFeatureFlags.Plug.Snapshot` returns for the same context. A reconnect
    with `Last-Event-ID` gets a fresh `flags` snapshot (with `"reset": true`),
    so clients never miss a change while disconnected. Comment lines
    (`: ping`) are sent every `:heartbeat` milliseconds to keep proxies from
    closing idle connections, and they detect clients that went away.

    ## Request

      * `context`: the client context as a JSON object (query string, since
        `EventSource` can only `GET`), and/or `targetingKey`
      * `keys=a,b`: only stream these flags
      * `format=ofrep`: an OFREP event stream (ADR-0008) instead: no snapshot,
        and a `refetchEvaluation` message on every change
        (`data: {"type":"refetchEvaluation","etag":"...","lastModified":1765432100}`)
        so OFREP providers re-fetch their bulk evaluation

    ## Shutdown

    The stream ends when the client disconnects (detected on the next write),
    after `:max_duration`, when the instance stops, or when
    `close_all/1` is called (for example while draining a node before a
    deploy: clients reconnect to another node and get a fresh snapshot). The
    process stops receiving change events before the plug returns, so the
    connection can be reused by the HTTP server.

    Accepts every option of `AshFeatureFlags.Plug.Support`; `:heartbeat`,
    `:retry` and `:max_duration` are specific to this plug.
    """

    @behaviour Plug

    import Plug.Conn
    require Logger

    alias AshFeatureFlags.{Event, Subscribers}
    alias AshFeatureFlags.Plug.{HTTP, Support}

    @impl Plug
    @spec init(keyword()) :: map()
    def init(opts), do: Support.init!(opts)

    @impl Plug
    @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
    def call(%Plug.Conn{method: "OPTIONS"} = conn, opts),
      do: HTTP.preflight(conn, opts, "GET, OPTIONS")

    def call(%Plug.Conn{method: "GET"} = conn, opts) do
      conn = HTTP.cors(conn, opts)

      with {:ok, conn} <- HTTP.authorize(conn, opts),
           {:ok, client, conn} <- HTTP.query_context(conn) do
        stream(conn, opts, client)
      else
        {:halt, conn} ->
          conn

        {:error, :parse_error} ->
          HTTP.json(conn, 400, %{
            "errorCode" => "PARSE_ERROR",
            "errorDetails" => "context must be a JSON object"
          })
      end
    end

    def call(conn, _opts), do: HTTP.method_not_allowed(conn, "GET, OPTIONS")

    @doc """
    Ends every SSE stream of `instance` on this node. Clients reconnect (after
    the `retry:` delay) and receive a fresh snapshot.
    """
    @spec close_all(module()) :: :ok
    def close_all(instance) do
      Registry.dispatch(AshFeatureFlags.Registry, {__MODULE__, instance}, fn entries ->
        for {pid, _} <- entries, do: send(pid, {__MODULE__, :close})
      end)
    end

    # -- streaming ---------------------------------------------------------------

    defp stream(conn, opts, client) do
      ctx = Support.context(conn, opts, client)
      keys = Support.parse_keys(conn.query_params["keys"])
      format = if conn.query_params["format"] == "ofrep", do: :ofrep, else: :flags
      resumed? = get_req_header(conn, "last-event-id") != []
      instance = opts.instance

      :ok = Subscribers.subscribe(instance, keys || :all)
      {:ok, _} = Registry.register(AshFeatureFlags.Registry, {__MODULE__, instance}, nil)

      try do
        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache, no-transform")
          |> put_resp_header("x-accel-buffering", "no")
          |> send_chunked(200)

        state = %{
          opts: opts,
          ctx: ctx,
          keys: keys,
          format: format,
          current: %{},
          etag: nil
        }

        {first, state} = initial(state, resumed?)
        state = schedule(state)

        case chunk(conn, ["retry: ", Integer.to_string(opts.retry), "\n\n" | first]) do
          {:ok, conn} -> loop(conn, state)
          {:error, _} -> conn
        end
      rescue
        error ->
          Logger.warning(
            "[ash_feature_flags] SSE stream of #{inspect(instance)} failed: #{Exception.message(error)}"
          )

          conn
      after
        Subscribers.unsubscribe(instance)
        Registry.unregister(AshFeatureFlags.Registry, {__MODULE__, instance})
        flush(instance)
      end
    end

    defp initial(%{format: :ofrep} = state, _resumed?), do: {[], state}

    defp initial(state, resumed?) do
      %{flags: flags, etag: etag} = Support.snapshot(state.opts, state.ctx, state.keys)
      data = %{"flags" => flags, "etag" => etag}
      data = if resumed?, do: Map.put(data, "reset", true), else: data
      {event("flags", etag, data), %{state | current: flags, etag: etag}}
    end

    defp schedule(state) do
      now = System.monotonic_time(:millisecond)

      deadline =
        case state.opts.max_duration do
          :infinity -> :infinity
          ms -> now + ms
        end

      Map.merge(state, %{next_heartbeat: now + state.opts.heartbeat, deadline: deadline})
    end

    defp loop(conn, state) do
      instance = state.opts.instance
      now = System.monotonic_time(:millisecond)
      wake = min_deadline(state.next_heartbeat, state.deadline)

      receive do
        {:ash_feature_flags, ^instance, %Event{} = event} ->
          events = [event | drain(instance, [])]

          case changes(state, events) do
            {nil, state} -> loop(conn, state)
            {data, state} -> send_and_loop(conn, state, data)
          end

        {__MODULE__, :close} ->
          conn
      after
        max(wake - now, 0) ->
          now = System.monotonic_time(:millisecond)

          cond do
            state.deadline != :infinity and now >= state.deadline ->
              conn

            true ->
              state = %{state | next_heartbeat: now + state.opts.heartbeat}
              send_and_loop(conn, state, ": ping\n\n")
          end
      end
    end

    defp min_deadline(a, :infinity), do: a
    defp min_deadline(a, b), do: min(a, b)

    defp send_and_loop(conn, state, data) do
      case chunk(conn, data) do
        {:ok, conn} -> loop(conn, state)
        {:error, _closed} -> conn
      end
    end

    defp drain(instance, acc) do
      receive do
        {:ash_feature_flags, ^instance, %Event{} = event} -> drain(instance, [event | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    defp flush(instance) do
      receive do
        {:ash_feature_flags, ^instance, _} -> flush(instance)
        {__MODULE__, :close} -> flush(instance)
      after
        0 -> :ok
      end
    end

    defp changes(%{format: :ofrep} = state, events) do
      last = List.last(events)
      etag = last.id

      data = %{
        "type" => "refetchEvaluation",
        "etag" => etag,
        "lastModified" => DateTime.to_unix(last.at || DateTime.utc_now())
      }

      {["id: ", etag, "\ndata: ", Jason.encode_to_iodata!(data), "\n\n"], state}
    end

    defp changes(state, events) do
      case Support.changed_keys(events, state.ctx.tenant) do
        [] ->
          {nil, state}

        keys ->
          new = Support.reevaluate(state.opts, state.ctx, state.current, keys, state.keys)

          case Support.diff(state.current, new) do
            {changed, []} when changed == %{} ->
              {nil, state}

            {changed, removed} ->
              etag = Support.etag(new)
              data = %{"flags" => changed, "removed" => removed, "etag" => etag}
              {event("flag_changed", etag, data), %{state | current: new, etag: etag}}
          end
      end
    end

    defp event(name, etag, data) do
      [
        "event: ",
        name,
        "\nid: ",
        Support.unquote_etag(etag),
        "\ndata: ",
        Jason.encode_to_iodata!(data),
        "\n\n"
      ]
    end
  end
end
