defmodule AshFeatureFlags.Dashboard.AccessTest do
  use AshFeatureFlags.Test.DashboardCase, async: false

  alias AshFeatureFlags.Test.{
    DashboardSecureAudit,
    DashboardSecureFlag,
    DashboardSecureFlags,
    DashboardUser
  }

  describe "read-only dashboards" do
    setup do
      create_flag(%{key: "beta", enabled: true})
      :ok
    end

    test "a dashboard configured read_only? shows flags without write controls", %{conn: conn} do
      {:ok, view, html} = live(conn, "/readonly")

      assert html =~ "This dashboard is configured read-only."
      assert has_element?(view, "#flag-beta")
      assert has_element?(view, "#toggle-beta[disabled]")
      refute has_element?(view, "#aff-new")

      # events are ignored even if sent by hand
      render_click(view, "toggle", %{"key" => "beta"})
      assert get_flag("beta").enabled

      {:ok, view, _html} = live(conn, "/readonly/flags/beta")
      refute has_element?(view, "#aff-tab-edit")
      refute has_element?(view, "#aff-delete")
      refute has_element?(view, "#aff-archive")
      # the evaluation preview still works
      view |> form("#aff-eval-form", eval: %{targeting_key: "x"}) |> render_submit()
      assert has_element?(view, "#aff-eval-reason", "STATIC")

      assert {:error, {:live_redirect, %{to: "/readonly", flash: %{"error" => _}}}} =
               live(conn, "/readonly/new")

      assert {:error, {:live_redirect, %{to: "/readonly/flags/beta", flash: %{"error" => _}}}} =
               live(conn, "/readonly/flags/beta/edit")
    end

    test "provider-backed instances are listed read-only", %{conn: conn} do
      {:ok, view, html} = live(conn, "/provider")

      assert html =~ "external provider"
      assert has_element?(view, "#flag-remote_banner")
      assert has_element?(view, "#flag-remote_theme")
      assert has_element?(view, "#toggle-remote_banner[disabled]")
      refute has_element?(view, "#aff-new")

      {:ok, view, html} = live(conn, "/provider/flags/remote_theme")
      assert html =~ "launch_darkly"
      refute has_element?(view, "#aff-tab-audit")
      refute has_element?(view, "#aff-tab-edit")
      view |> form("#aff-eval-form", eval: %{targeting_key: "x"}) |> render_submit()
      assert has_element?(view, "#aff-eval-value", "classic")
      assert has_element?(view, "#aff-eval-reason", "DISABLED")
    end

    test "stores that only evaluate remotely are shown from their evaluations", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/remote")
      assert has_element?(view, "#toggle-remote_limit[aria-checked=true][disabled]")
      assert has_element?(view, "#toggle-remote_off[aria-checked=false]")

      {:ok, view, _html} = live(conn, "/remote/flags/remote_limit")
      assert has_element?(view, "#aff-evaluated-only")
      assert has_element?(view, "#variant-tier", "10")

      view |> form("#aff-eval-form", eval: %{attributes: ~s({"plan": "pro"})}) |> render_submit()
      assert has_element?(view, "#aff-eval-value", "100")

      {:ok, view, _html} = live(conn, "/remote/flags/missing")
      assert has_element?(view, "#aff-not-found")
    end
  end

  describe "on_mount hooks and actor" do
    setup do
      admin =
        Ash.create!(
          Ash.Changeset.for_create(DashboardUser, :create, %{email: "admin@acme.com", admin: true})
        )

      user =
        Ash.create!(
          Ash.Changeset.for_create(DashboardUser, :create, %{email: "user@acme.com", admin: false})
        )

      create_flag(%{key: "secure_flag"}, DashboardSecureFlag)
      %{admin: admin, user: user}
    end

    test "the host's on_mount hook can deny access", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/secure")
      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/secure/flags/secure_flag")
    end

    test "actions run with the actor, so the resource's policies apply", %{conn: conn, user: user} do
      conn = Plug.Test.init_test_session(conn, %{"user_id" => user.id})
      {:ok, view, html} = live(conn, "/secure")
      assert html =~ "Secure flags"

      html = view |> element("#toggle-secure_flag") |> render_click()
      assert html =~ "forbidden"
      refute get_flag("secure_flag", DashboardSecureFlag).enabled

      {:ok, view, _html} = live(conn, "/secure/new")

      html =
        view
        |> form("#flag-form", flag: %{key: "not_allowed"})
        |> render_submit()

      assert html =~ "The flag could not be saved"
      assert html =~ "forbidden"
      assert get_flag("not_allowed", DashboardSecureFlag) == nil
    end

    test "an admin actor may write, and the audit log records who did it", %{
      conn: conn,
      admin: admin
    } do
      conn = Plug.Test.init_test_session(conn, %{"user_id" => admin.id})
      {:ok, view, _html} = live(conn, "/secure")

      view |> element("#toggle-secure_flag") |> render_click()
      assert get_flag("secure_flag", DashboardSecureFlag).enabled
      assert DashboardSecureFlags.enabled?("secure_flag")

      {:ok, view, _html} = live(conn, "/secure/new")

      assert {:error, {:live_redirect, %{to: "/secure/flags/by_admin"}}} =
               view |> form("#flag-form", flag: %{key: "by_admin"}) |> render_submit()

      assert [%{action: "enable", actor_id: id}] =
               audit_entries("secure_flag", DashboardSecureAudit) |> Enum.drop(1)

      assert id == admin.id

      assert [%{action: "create", actor_id: ^id}] =
               audit_entries("by_admin", DashboardSecureAudit)

      # the evaluation preview can evaluate as the dashboard actor
      {:ok, view, _html} = live(conn, "/secure/flags/secure_flag")
      view |> form("#aff-eval-form", eval: %{as_actor: "true"}) |> render_submit()
      assert has_element?(view, "#aff-eval-value", "true")
    end
  end
end
