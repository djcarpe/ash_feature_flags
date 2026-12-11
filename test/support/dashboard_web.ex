defmodule AshFeatureFlags.Test.DashboardAuth do
  @moduledoc false
  # A host-app style on_mount hook: loads the user from the session, halts
  # without one.
  import Phoenix.LiveView

  def on_mount(:require_user, _params, session, socket) do
    case session["user_id"] &&
           Ash.get(AshFeatureFlags.Test.DashboardUser, session["user_id"], authorize?: false) do
      {:ok, user} -> {:cont, Phoenix.Component.assign(socket, :current_user, user)}
      _ -> {:halt, redirect(socket, to: "/login")}
    end
  end

  def actor(assigns), do: assigns[:current_user]
end

defmodule AshFeatureFlags.Test.DashboardRouter do
  @moduledoc false
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import AshFeatureFlags.Dashboard.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :put_csp_nonce
  end

  scope "/" do
    pipe_through :browser

    feature_flags_dashboard "/flags",
      instance: AshFeatureFlags.Test.DashboardFlags,
      csp_nonce_assign_key: :csp_nonce

    feature_flags_dashboard "/readonly",
      instance: AshFeatureFlags.Test.DashboardFlags,
      read_only?: true,
      as: :readonly_flags

    feature_flags_dashboard "/provider",
      instance: AshFeatureFlags.Test.DashboardProviderFlags,
      as: :provider_flags

    feature_flags_dashboard "/remote",
      instance: AshFeatureFlags.Test.DashboardRemoteFlags,
      as: :remote_flags

    feature_flags_dashboard "/secure",
      instance: AshFeatureFlags.Test.DashboardSecureFlags,
      on_mount: [{AshFeatureFlags.Test.DashboardAuth, :require_user}],
      actor: &AshFeatureFlags.Test.DashboardAuth.actor/1,
      as: :secure_flags,
      title: "Secure flags"
  end

  def put_csp_nonce(conn, _opts), do: Plug.Conn.assign(conn, :csp_nonce, "test-nonce-123")
end

defmodule AshFeatureFlags.Test.DashboardEndpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :ash_feature_flags

  @session_options [
    store: :cookie,
    key: "_aff_dashboard",
    signing_salt: "aff-dash",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Session, @session_options
  plug AshFeatureFlags.Test.DashboardRouter
end

defmodule AshFeatureFlags.Test.DashboardErrorHTML do
  @moduledoc false
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end
