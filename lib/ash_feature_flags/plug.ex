if Code.ensure_loaded?(Plug.Conn) do
  defmodule AshFeatureFlags.Plug do
    @moduledoc """
    Mounts the snapshot, SSE and OFREP endpoints under one path.

        # Phoenix router
        scope "/" do
          pipe_through :api
          forward "/feature-flags", AshFeatureFlags.Plug,
            instance: MyApp.Flags,
            actor: {MyAppWeb.Auth, :current_user, []},
            context: &MyAppWeb.Flags.context/2,
            cors: ["https://app.example.com"]
        end

    Routes (relative to the mount point):

    | method | path | plug |
    |---|---|---|
    | `GET`, `POST` | `/` and `/snapshot` | `AshFeatureFlags.Plug.Snapshot` |
    | `GET` | `/sse` | `AshFeatureFlags.Plug.SSE` |
    | `POST` | `/ofrep/v1/evaluate/flags` and `/ofrep/v1/evaluate/flags/{key}` | `AshFeatureFlags.Plug.OFREP` |

    Anything else gets `404`. `OPTIONS` preflight requests are answered when
    `:cors` is enabled. Bulk OFREP responses announce the SSE endpoint as an
    OFREP event stream (unless `sse: false`), so OpenFeature providers that
    support event streams stop polling.

    Options are those of `AshFeatureFlags.Plug.Support` plus `snapshot: false`,
    `sse: false` and `ofrep: false` to leave an endpoint out. Because Phoenix
    evaluates `forward` options at compile time, pass functions as captures
    (`&MyApp.Auth.actor/1`) or `{module, function, args}` tuples rather than
    anonymous functions.

    With the bundled TypeScript client:

        import { createFlagClient } from "./ash_feature_flags";
        const flags = createFlagClient({ transport: "sse", url: "/feature-flags", context: { country: "NL" } });
    """

    @behaviour Plug

    alias AshFeatureFlags.Plug.{HTTP, OFREP, Snapshot, SSE, Support}

    @impl Plug
    @spec init(keyword()) :: map()
    def init(opts) do
      {enabled, opts} = Keyword.split(opts, [:snapshot, :sse, :ofrep])
      enabled = Map.merge(%{snapshot: true, sse: true, ofrep: true}, Map.new(enabled))
      opts = Support.init!(opts)

      opts =
        if enabled.sse and opts.event_stream == nil, do: %{opts | event_stream: "sse"}, else: opts

      Map.put(opts, :endpoints, enabled)
    end

    @impl Plug
    @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
    def call(%Plug.Conn{path_info: path} = conn, %{endpoints: endpoints} = opts) do
      case path do
        p when p in [[], ["snapshot"]] and endpoints.snapshot ->
          Snapshot.call(conn, opts)

        ["sse"] when endpoints.sse ->
          SSE.call(conn, opts)

        ["ofrep", "v1", "evaluate", "flags" | rest] when endpoints.ofrep and length(rest) <= 1 ->
          OFREP.call(conn, opts)

        _ ->
          conn |> HTTP.cors(opts) |> HTTP.json(404, %{"errorDetails" => "not found"})
      end
    end
  end
end
