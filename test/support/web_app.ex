defmodule AshFeatureFlags.Test.WebFlags do
  @moduledoc false
  # In-memory instance used by the HTTP/WebSocket delivery tests.
  use AshFeatureFlags,
    otp_app: :ash_feature_flags,
    store: {AshFeatureFlags.Store.Memory, flags: []}
end

defmodule AshFeatureFlags.Test.WebFixtures do
  @moduledoc false
  # Flags shared by the web tests and the Node client tests.

  def flags do
    [
      %{key: "new_checkout", enabled: true},
      %{key: "dark_mode", enabled: false},
      %{
        key: "theme",
        kind: :string,
        enabled: true,
        variants: %{"classic" => "classic", "neo" => "neo"},
        default_variant: "classic",
        off_variant: "classic",
        rules: [
          %{
            id: "beta",
            conditions: [%{attribute: "country", operator: "eq", values: ["NL"]}],
            variant: "neo"
          }
        ]
      },
      %{
        key: "limits",
        kind: :json,
        enabled: true,
        variants: %{"default" => %{"max" => 10}},
        default_variant: "default",
        off_variant: "default"
      },
      %{
        key: "admin_panel",
        enabled: true,
        default_variant: "off",
        rules: [
          %{
            id: "admins",
            conditions: [%{attribute: "actor.admin", operator: "eq", values: [true]}],
            variant: "on"
          }
        ]
      }
    ]
  end

  @doc "Starts `AshFeatureFlags.Test.WebFlags` with the fixture flags (to be called from a test)."
  def start_flags(extra \\ []) do
    ExUnit.Callbacks.start_supervised!(
      {AshFeatureFlags.Test.WebFlags,
       [store: {AshFeatureFlags.Store.Memory, flags: flags() ++ extra}]}
    )
  end

  @doc "Actor resolver used by the endpoint: the `user` assign set by the test plug/socket."
  def actor(%{assigns: assigns}), do: Map.get(assigns, :user)
end

defmodule AshFeatureFlags.Test.WebRouter do
  @moduledoc false
  # Everything the Node client tests talk to over HTTP.
  use Plug.Router

  plug :fetch_user
  plug :match
  plug :dispatch

  forward "/flags",
    to: AshFeatureFlags.Plug,
    init_opts: [
      instance: AshFeatureFlags.Test.WebFlags,
      actor: {AshFeatureFlags.Test.WebFixtures, :actor, []},
      heartbeat: 1_000,
      retry: 200,
      cors: true
    ]

  # Test-only control endpoints for the Node client tests.
  post "/test/flags" do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    {:ok, _flag} = AshFeatureFlags.Test.WebFlags.put_flag(Jason.decode!(body))
    send_resp(conn, 204, "")
  end

  delete "/test/flags/:key" do
    AshFeatureFlags.Instance.delete_flag(AshFeatureFlags.Test.WebFlags, key)
    send_resp(conn, 204, "")
  end

  # Ends every open SSE stream, as a deploy would.
  post "/test/close-streams" do
    AshFeatureFlags.Plug.SSE.close_all(AshFeatureFlags.Test.WebFlags)
    send_resp(conn, 204, "")
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  # A stand-in for authentication: `x-user-id` / `x-admin` headers become the actor.
  def fetch_user(conn, _opts) do
    case Plug.Conn.get_req_header(conn, "x-user-id") do
      [id | _] ->
        admin = Plug.Conn.get_req_header(conn, "x-admin") == ["true"]
        Plug.Conn.assign(conn, :user, %{id: id, admin: admin})

      [] ->
        conn
    end
  end
end

defmodule AshFeatureFlags.Test.WebFlagChannel do
  @moduledoc false
  use AshFeatureFlags.Phoenix.Channel,
    instance: AshFeatureFlags.Test.WebFlags,
    actor: :user
end

defmodule AshFeatureFlags.Test.WebSocket do
  @moduledoc false
  use Phoenix.Socket

  channel "feature_flags", AshFeatureFlags.Test.WebFlagChannel
  channel "feature_flags:*", AshFeatureFlags.Test.WebFlagChannel

  channel "routed_flags:*", AshFeatureFlags.Phoenix.Channel,
    assigns: %{ash_feature_flags: [instance: AshFeatureFlags.Test.WebFlags, actor: :user]}

  @impl true
  def connect(params, socket, _connect_info) do
    case params do
      %{"user_id" => id} ->
        {:ok, assign(socket, :user, %{id: id, admin: params["admin"] == "true"})}

      _ ->
        {:ok, socket}
    end
  end

  @impl true
  def id(_socket), do: nil
end

defmodule AshFeatureFlags.Test.WebEndpoint do
  @moduledoc false
  # Configured at runtime by `AshFeatureFlags.Test.WebServer.start/0`.
  use Phoenix.Endpoint, otp_app: :ash_feature_flags

  socket "/socket", AshFeatureFlags.Test.WebSocket, websocket: true, longpoll: false

  plug AshFeatureFlags.Test.WebRouter
end

defmodule AshFeatureFlags.Test.WebServer do
  @moduledoc false
  # Starts the PubSub and the endpoint on a free port (Bandit) for a test.

  @pubsub AshFeatureFlags.Test.WebPubSub
  @endpoint AshFeatureFlags.Test.WebEndpoint

  def pubsub, do: @pubsub

  @doc "Starts PubSub and the endpoint (serving when `server?`). Returns the base URL."
  def start(server? \\ true) do
    Application.put_env(:ash_feature_flags, @endpoint,
      adapter: Bandit.PhoenixAdapter,
      http: [ip: {127, 0, 0, 1}, port: 0],
      server: server?,
      pubsub_server: @pubsub,
      secret_key_base: String.duplicate("s", 64),
      check_origin: false,
      render_errors: [formats: [json: __MODULE__.ErrorJSON]]
    )

    ExUnit.Callbacks.start_supervised!({Phoenix.PubSub, name: @pubsub})
    ExUnit.Callbacks.start_supervised!(@endpoint)

    if server? do
      {:ok, {_ip, port}} = @endpoint.server_info(:http)
      "http://127.0.0.1:#{port}"
    end
  end

  defmodule ErrorJSON do
    @moduledoc false
    def render(template, _assigns), do: %{errors: %{detail: template}}
  end
end
