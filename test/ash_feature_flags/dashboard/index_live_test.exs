defmodule AshFeatureFlags.Dashboard.IndexLiveTest do
  use AshFeatureFlags.Test.DashboardCase, async: false

  alias AshFeatureFlags.Test.DashboardFlags

  setup do
    create_flag(%{
      key: "new_checkout",
      description: "The new checkout flow",
      tags: ["checkout"],
      enabled: true
    })

    create_flag(%{key: "dark_mode", description: "Dark theme", tags: ["ui"]})

    create_flag(%{key: "legacy_banner", tags: ["ui"]})
    |> Ash.Changeset.for_update(:archive, %{})
    |> Ash.update!()

    :ok
  end

  test "lists active flags with their state, version and update time", %{conn: conn} do
    {:ok, view, html} = live(conn, "/flags")

    assert has_element?(view, "#flag-new_checkout")
    assert has_element?(view, "#flag-dark_mode")
    refute has_element?(view, "#flag-legacy_banner")
    assert html =~ "The new checkout flow"
    assert has_element?(view, "#toggle-new_checkout[aria-checked=true]")
    assert has_element?(view, "#toggle-dark_mode[aria-checked=false]")
    assert has_element?(view, "#flag-dark_mode td", "v1")

    assert view |> element("#flag-dark_mode") |> render() =~
             ~r/\d{4}-\d\d-\d\d \d\d:\d\d:\d\d UTC/

    assert has_element?(view, "#aff-count", "2 of 3 flags")
  end

  test "searches and filters by tag and archived state", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/flags")

    view |> form("#aff-filters", q: "CHECKOUT") |> render_change()
    assert_patch(view, "/flags?q=CHECKOUT")
    assert has_element?(view, "#flag-new_checkout")
    refute has_element?(view, "#flag-dark_mode")

    # description matches too
    view |> form("#aff-filters", q: "theme") |> render_change()
    assert has_element?(view, "#flag-dark_mode")
    refute has_element?(view, "#flag-new_checkout")

    view |> form("#aff-filters", q: "", tag: "ui") |> render_change()
    assert has_element?(view, "#flag-dark_mode")
    refute has_element?(view, "#flag-new_checkout")
    refute has_element?(view, "#flag-legacy_banner")

    view |> form("#aff-filters", tag: "ui", status: "archived") |> render_change()
    assert has_element?(view, "#flag-legacy_banner")
    refute has_element?(view, "#flag-dark_mode")

    view |> form("#aff-filters", tag: "", status: "all") |> render_change()
    assert has_element?(view, "#aff-count", "3 of 3 flags")

    view |> form("#aff-filters", q: "nothing-matches") |> render_change()
    assert has_element?(view, "#aff-empty")

    # filters live in the URL
    {:ok, view, _html} = live(conn, "/flags?tag=checkout")
    assert has_element?(view, "#flag-new_checkout")
    refute has_element?(view, "#flag-dark_mode")
  end

  test "toggles through the resource's actions and the instance cache sees it", %{conn: conn} do
    # warm the instance cache
    refute DashboardFlags.enabled?("dark_mode")
    assert DashboardFlags.enabled?("new_checkout")

    {:ok, view, _html} = live(conn, "/flags")

    html = view |> element("#toggle-dark_mode") |> render_click()
    assert html =~ "dark_mode enabled."
    assert has_element?(view, "#toggle-dark_mode[aria-checked=true]")
    assert DashboardFlags.enabled?("dark_mode")
    assert get_flag("dark_mode").version == 2

    view |> element("#toggle-new_checkout") |> render_click()
    refute DashboardFlags.enabled?("new_checkout")

    assert [%{action: "create"}, %{action: "enable"}] = audit_entries("dark_mode")
  end

  test "archived flags cannot be toggled", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/flags?status=archived")
    assert has_element?(view, "#toggle-legacy_banner[disabled]")
  end

  test "updates live when a flag changes outside the LiveView", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/flags")
    refute has_element?(view, "#flag-from_elsewhere")

    create_flag(%{key: "from_elsewhere", description: "Created by code"})
    assert render(view) =~ "Created by code"

    get_flag("dark_mode") |> Ash.Changeset.for_update(:enable, %{}) |> Ash.update!()
    assert has_element?(view, "#toggle-dark_mode[aria-checked=true]")

    # A change made on another node (same database) reaches this node as a
    # remote event through the instance's propagation adapters.
    {:ok, _record, _notifications} =
      get_flag("dark_mode")
      |> Ash.Changeset.for_update(:update, %{description: "Changed on another node"})
      |> Ash.update(return_notifications?: true)

    refute render(view) =~ "Changed on another node"

    remote =
      AshFeatureFlags.Event.new(DashboardFlags, :updated,
        key: "dark_mode",
        version: 3,
        origin: :other@node
      )

    assert :ok = AshFeatureFlags.Instance.receive_remote(DashboardFlags, remote)
    assert render(view) =~ "Changed on another node"
  end

  test "links to the new flag page and to each flag", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/flags")

    assert {:error, {:live_redirect, %{to: "/flags/new"}}} =
             view |> element("#aff-new") |> render_click()

    {:ok, view, _html} = live(conn, "/flags")

    assert {:error, {:live_redirect, %{to: "/flags/flags/dark_mode"}}} =
             view |> element("#flag-dark_mode a", "dark_mode") |> render_click()
  end
end
