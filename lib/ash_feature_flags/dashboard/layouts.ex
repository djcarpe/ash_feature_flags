if Code.ensure_loaded?(Phoenix.LiveView) and Code.ensure_loaded?(AshPhoenix.Form) do
  defmodule AshFeatureFlags.Dashboard.Layouts do
    @moduledoc """
    The dashboard's own root layout, used through the `live_session` the router
    macro defines:

        live_session :feature_flags_dashboard,
          root_layout: {AshFeatureFlags.Dashboard.Layouts, :root} do
          ...
        end

    The stylesheet is inlined and the script is served by
    `AshFeatureFlags.Dashboard.Assets`; both carry the CSP nonce found in the
    conn assign named by `csp_nonce_assign_key`, so the page works under a
    strict Content-Security-Policy without anything from the host's layout.
    """

    use Phoenix.Component

    css_path = Path.expand("../../../priv/static/dashboard/dashboard.css", __DIR__)
    @external_resource css_path
    @css File.read!(css_path)

    @doc "The dashboard stylesheet (scoped under `.aff-` classes)."
    @spec css() :: String.t()
    def css, do: @css

    @doc "Root layout: html shell, inline CSS, the JS bundle and the LiveView container."
    @spec root(map()) :: Phoenix.LiveView.Rendered.t()
    def root(assigns) do
      conn_assigns = if assigns[:conn], do: assigns.conn.assigns, else: %{}
      aff = assigns[:aff]

      assigns =
        assigns
        |> assign(:css, @css)
        |> assign(:style_nonce, AshFeatureFlags.Dashboard.csp_nonce(aff, conn_assigns, :style))
        |> assign(:script_nonce, AshFeatureFlags.Dashboard.csp_nonce(aff, conn_assigns, :script))
        |> assign(:js_path, js_path(aff))
        |> assign(:socket_path, (aff && aff.live_socket_path) || "/live")
        |> assign(:title, (aff && aff.title) || "Feature flags")

      ~H"""
      <!DOCTYPE html>
      <html lang="en">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1" />
          <meta name="csrf-token" content={Phoenix.Controller.get_csrf_token()} />
          <meta name="aff-live-socket-path" content={@socket_path} />
          <title>{assigns[:page_title] || @title}</title>
          <style nonce={@style_nonce}><%= Phoenix.HTML.raw(@css) %></style>
          <script nonce={@script_nonce} src={@js_path} defer></script>
        </head>
        <body class="aff-body">
          {@inner_content}
        </body>
      </html>
      """
    end

    defp js_path(%AshFeatureFlags.Dashboard{prefix: prefix}),
      do: prefix <> "/js-" <> AshFeatureFlags.Dashboard.Assets.js_hash()

    defp js_path(_), do: nil
  end
end
