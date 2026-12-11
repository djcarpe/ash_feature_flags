defmodule AshFeatureFlags.Dashboard.RouterTest do
  use AshFeatureFlags.Test.DashboardCase, async: false

  alias AshFeatureFlags.Dashboard
  alias AshFeatureFlags.Dashboard.{Assets, Router}

  test "the page ships its own layout: inline CSS and the JS bundle, with CSP nonces", %{
    conn: conn
  } do
    html = conn |> get("/flags") |> html_response(200)

    assert html =~ ~s(<style nonce="test-nonce-123">)
    assert html =~ ".aff-body"
    assert html =~ ~s(<script nonce="test-nonce-123" src="/flags/js-#{Assets.js_hash()}")
    assert html =~ ~s(<meta name="aff-live-socket-path" content="/live">)
    assert html =~ ~s(<meta name="csrf-token")
  end

  test "dashboards without csp_nonce_assign_key render no nonce", %{conn: conn} do
    html = conn |> get("/readonly") |> html_response(200)
    assert html =~ "<style>"
    assert html =~ ~s(<script src="/readonly/js-)
  end

  test "serves the JavaScript bundle (Phoenix, LiveView and the socket setup)", %{conn: conn} do
    conn = get(conn, "/flags/js-#{Assets.js_hash()}")

    assert response(conn, 200) == Assets.js()
    assert ["text/javascript" <> _] = get_resp_header(conn, "content-type")
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    assert conn.resp_body =~ "var Phoenix="
    assert conn.resp_body =~ "var LiveView="
    assert conn.resp_body =~ "new LiveView.LiveSocket(socketPath, Phoenix.Socket"
  end

  test "routes are defined under the given path with the given helper names" do
    routes = Phoenix.Router.routes(AshFeatureFlags.Test.DashboardRouter)
    paths = Enum.map(routes, & &1.path)

    for path <- [
          "/flags",
          "/flags/new",
          "/flags/flags/:key",
          "/flags/flags/:key/edit",
          "/flags/flags/:key/audit"
        ] do
      assert path in paths
    end

    assert Enum.any?(
             routes,
             &(&1.path == "/secure/js-:md5" and &1.helper == "secure_flags_asset")
           )
  end

  test "options are validated at compile time" do
    assert_raise ArgumentError, ~r/required :instance option not found/, fn ->
      Router.__options__("/flags", [])
    end

    assert_raise ArgumentError, ~r/anonymous functions cannot be compiled into the router/, fn ->
      Router.__options__("/flags", instance: MyApp.Flags, actor: fn assigns -> assigns.user end)
    end

    assert_raise ArgumentError, ~r/actor must be an assign name/, fn ->
      Router.__options__("/flags", instance: MyApp.Flags, actor: "current_user")
    end

    assert_raise ArgumentError, ~r/csp_nonce_assign_key/, fn ->
      Router.__options__("/flags", instance: MyApp.Flags, csp_nonce_assign_key: %{img: :nonce})
    end

    {name, session_opts, route_opts, asset_as} =
      Router.__options__("/admin/flags/",
        instance: MyApp.Flags,
        actor: {MyApp.Auth, :actor},
        on_mount: MyApp.Hook
      )

    assert name == :feature_flags_dashboard
    assert route_opts == [as: :feature_flags_dashboard]
    assert asset_as == :feature_flags_dashboard_asset
    assert [MyApp.Hook, {AshFeatureFlags.Dashboard.Hooks, config}] = session_opts[:on_mount]
    assert config.prefix == "/admin/flags"
    assert session_opts[:root_layout] == {AshFeatureFlags.Dashboard.Layouts, :root}
  end

  describe "AshFeatureFlags.Dashboard" do
    test "resolves the actor and tenant from assigns" do
      assigns = %{current_user: :ann, org: "acme"}

      assert Dashboard.resolve(nil, assigns) == nil
      assert Dashboard.resolve(:current_user, assigns) == :ann
      assert Dashboard.resolve(&Map.keys/1, %{a: 1}) == [:a]
      assert Dashboard.resolve({Map, :get, [:org]}, assigns) == "acme"
      assert Dashboard.resolve({Map, :to_list}, %{a: 1}) == [a: 1]
    end

    test "builds paths, escaping keys" do
      aff = %Dashboard{prefix: "/admin/flags"}

      assert Dashboard.path(aff, :index) == "/admin/flags"
      assert Dashboard.path(aff, :index, %{"q" => "a b", "tag" => ""}) == "/admin/flags?q=a+b"
      assert Dashboard.path(aff, :new) == "/admin/flags/new"
      assert Dashboard.path(aff, {:show, "app:beta.ui"}) == "/admin/flags/flags/app%3Abeta.ui"
      assert Dashboard.path(aff, {:audit, "x"}, page: 2) == "/admin/flags/flags/x/audit?page=2"
      assert Dashboard.path(%Dashboard{prefix: ""}, :index) == "/"
    end

    test "reads CSP nonces from a single key or per type" do
      conn_assigns = %{script_nonce: "s", style_nonce: "c", nonce: "n"}

      assert Dashboard.csp_nonce(%Dashboard{csp_nonce_assign_key: :nonce}, conn_assigns, :style) ==
               "n"

      aff = %Dashboard{csp_nonce_assign_key: %{script: :script_nonce, style: :style_nonce}}
      assert Dashboard.csp_nonce(aff, conn_assigns, :script) == "s"
      assert Dashboard.csp_nonce(aff, conn_assigns, :style) == "c"
      assert Dashboard.csp_nonce(%Dashboard{}, conn_assigns, :style) == nil
    end

    test "defaults the resource to the instance's Store.Ash resource" do
      aff = Dashboard.build(%{instance: AshFeatureFlags.Test.DashboardFlags}, %{})
      assert aff.resource == AshFeatureFlags.Test.DashboardFlag
      assert aff.audit_resource == AshFeatureFlags.Test.DashboardFlagAudit
      refute aff.read_only?

      aff = Dashboard.build(%{instance: AshFeatureFlags.Test.DashboardProviderFlags}, %{})
      assert aff.resource == nil
      assert aff.read_only?
    end
  end
end
