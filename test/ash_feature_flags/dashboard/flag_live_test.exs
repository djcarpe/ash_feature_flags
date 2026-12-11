defmodule AshFeatureFlags.Dashboard.FlagLiveTest do
  use AshFeatureFlags.Test.DashboardCase, async: false

  alias AshFeatureFlags.Test.DashboardFlags

  describe "create" do
    test "shows the resource's validation errors and keeps the input", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/new")

      # a percentage rollout that does not add up to 100: the editor flags it
      # live and the resource's Definition change rejects it on save
      view
      |> form("#flag-form", flag: %{key: "checkout", rollout_enabled: "true"})
      |> render_change()

      html =
        view
        |> form("#flag-form", flag: %{rollout: %{"0" => "60", "1" => "30"}})
        |> render_change()

      assert html =~ "Sum: 90% (must be 100%)"

      html = view |> form("#flag-form") |> render_submit()

      assert html =~ "The flag could not be saved"
      assert html =~ "weights must add up to 100"
      assert has_element?(view, "#flag-key[value=checkout]")
      assert get_flag("checkout") == nil

      # an invalid key is reported by the resource too
      html =
        view
        |> form("#flag-form", flag: %{key: "not a key!", rollout: %{"0" => "60", "1" => "40"}})
        |> render_submit()

      assert html =~ "key: must contain only letters"
      assert get_flag("not a key!") == nil
    end

    test "creates a string flag with typed variants and redirects to it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/new")

      view |> form("#flag-form", flag: %{kind: "string"}) |> render_change()

      view
      |> form("#flag-form",
        flag: %{
          key: "theme",
          description: "Checkout theme",
          tags: "ui, checkout",
          enabled: "true",
          variants: %{
            "0" => %{name: "classic", value: "Classic"},
            "1" => %{name: "neo", value: "Neo"}
          }
        }
      )
      |> render_change()

      view
      |> form("#flag-form", flag: %{default_variant: "neo", off_variant: "classic"})
      |> render_change()

      assert {:error, {:live_redirect, %{to: "/flags/flags/theme"}}} =
               view |> form("#flag-form") |> render_submit()

      record = get_flag("theme")
      assert record.kind == :string
      assert record.variants == %{"classic" => "Classic", "neo" => "Neo"}
      assert record.default_variant == "neo"
      assert record.off_variant == "classic"
      assert record.tags == ["ui", "checkout"]
      assert record.enabled
      assert DashboardFlags.value("theme", nil) == "Neo"
    end

    test "number variants are typed; values that are not numbers are rejected by the resource", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/flags/new")
      view |> form("#flag-form", flag: %{kind: "number"}) |> render_change()

      html =
        view
        |> form("#flag-form",
          flag: %{
            key: "limit",
            variants: %{"0" => %{name: "on", value: "ten"}, "1" => %{name: "off", value: "0"}}
          }
        )
        |> render_submit()

      assert html =~ "not of kind number"

      assert {:error, {:live_redirect, _}} =
               view
               |> form("#flag-form", flag: %{variants: %{"0" => %{name: "on", value: "2.5"}}})
               |> render_submit()

      assert get_flag("limit").variants == %{"on" => 2.5, "off" => 0}
    end
  end

  describe "edit" do
    setup do
      create_flag(%{
        key: "theme",
        kind: :string,
        variants: %{"a" => "classic", "b" => "neo"},
        default_variant: "a",
        off_variant: "a",
        enabled: true
      })

      :ok
    end

    test "edits variants: add, rename (references follow) and remove", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/theme/edit")

      view |> element("#add-variant") |> render_click()
      assert has_element?(view, "#variant-row-2")

      # rename "a" to "classic": the default and off variants follow
      view
      |> form("#flag-form",
        flag: %{variants: %{"0" => %{name: "classic"}, "2" => %{name: "retro", value: "Retro"}}}
      )
      |> render_change()

      assert has_element?(view, "#flag-default-variant option[value=classic][selected]")

      view |> element("#remove-variant-1") |> render_click()
      refute has_element?(view, "#variant-row-2")

      assert {:error, {:live_redirect, %{to: "/flags/flags/theme"}}} =
               view |> form("#flag-form") |> render_submit()

      record = get_flag("theme")
      assert record.variants == %{"classic" => "classic", "retro" => "Retro"}
      assert record.default_variant == "classic"
      assert record.version == 2
    end

    test "edits the percentage rollout", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/theme/edit")

      html = view |> form("#flag-form", flag: %{rollout_enabled: "true"}) |> render_change()
      assert html =~ "Sum: 100% ✓"

      html =
        view
        |> form("#flag-form", flag: %{rollout: %{"0" => "25", "1" => "70"}})
        |> render_change()

      assert html =~ "Sum: 95% (must be 100%)"

      view |> form("#flag-form", flag: %{rollout: %{"1" => "75"}}) |> render_change()

      assert {:error, {:live_redirect, _}} = view |> form("#flag-form") |> render_submit()
      assert get_flag("theme").rollout == %{"a" => 25, "b" => 75}

      # and removes it again
      {:ok, view, _html} = live(conn, "/flags/flags/theme/edit")
      assert has_element?(view, "#flag-rollout-enabled[checked]")
      view |> form("#flag-form", flag: %{rollout_enabled: "false"}) |> render_change()
      assert {:error, {:live_redirect, _}} = view |> form("#flag-form") |> render_submit()
      assert get_flag("theme").rollout == nil
    end

    test "edits ordered rules: conditions, negate, rollout, reorder and delete", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/theme/edit")

      view |> element("#add-rule") |> render_click()

      view
      |> form("#flag-form",
        flag: %{
          rules: %{
            "0" => %{
              id: "staff",
              variant: "b",
              conditions: %{
                "0" => %{
                  attribute: "email",
                  operator: "ends_with",
                  values: "@acme.com, @acme.org"
                }
              }
            }
          }
        }
      )
      |> render_change()

      view |> element("#rule-0-add-condition") |> render_click()

      view
      |> form("#flag-form",
        flag: %{
          rules: %{
            "0" => %{
              conditions: %{
                "1" => %{attribute: "country", operator: "in", values: "US", negate: "true"}
              }
            }
          }
        }
      )
      |> render_change()

      # a second rule, without conditions, that splits by percentage
      view |> element("#add-rule") |> render_click()
      view |> element("#rule-1-condition-0-remove") |> render_click()
      assert render(view) =~ "No conditions: this rule matches everyone."

      view
      |> form("#flag-form", flag: %{rules: %{"1" => %{id: "half", serve: "rollout"}}})
      |> render_change()

      assert has_element?(view, "#rule-1-rollout-sum")

      view
      |> form("#flag-form", flag: %{rules: %{"1" => %{rollout: %{"0" => "50", "1" => "50"}}}})
      |> render_change()

      # move "half" first, then save
      view |> element("#rule-1-up") |> render_click()
      assert {:error, {:live_redirect, _}} = view |> form("#flag-form") |> render_submit()

      [half, staff] = get_flag("theme").rules
      assert half["id"] == "half"
      assert half["rollout"] == %{"a" => 50, "b" => 50}
      assert staff["id"] == "staff"
      assert staff["variant"] == "b"

      assert [
               %{
                 "attribute" => "email",
                 "operator" => "ends_with",
                 "values" => ["@acme.com", "@acme.org"]
               },
               %{
                 "attribute" => "country",
                 "operator" => "in",
                 "values" => ["US"],
                 "negate" => true
               }
             ] = staff["conditions"]

      assert DashboardFlags.evaluate("theme",
               attributes: %{"email" => "x@acme.org"},
               targeting_key: "u"
             ).rule_id in [
               "half",
               "staff"
             ]

      # delete the split rule and a condition
      {:ok, view, _html} = live(conn, "/flags/flags/theme/edit")
      view |> element("#rule-0-remove") |> render_click()
      view |> element("#rule-0-condition-1-remove") |> render_click()
      assert {:error, {:live_redirect, _}} = view |> form("#flag-form") |> render_submit()

      assert [%{"id" => "staff", "conditions" => [%{"attribute" => "email"}]}] =
               get_flag("theme").rules

      evaluation = DashboardFlags.evaluate("theme", attributes: %{"email" => "ann@acme.com"})

      assert {evaluation.value, evaluation.rule_id, evaluation.reason} ==
               {"neo", "staff", :targeting_match}
    end

    test "rule errors come from the resource", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/theme/edit")
      view |> element("#add-rule") |> render_click()

      html =
        view
        |> form("#flag-form",
          flag: %{rules: %{"0" => %{conditions: %{"0" => %{attribute: "plan", values: ""}}}}}
        )
        |> render_submit()

      assert html =~ "rule 1: condition on plan needs at least one value"
      assert get_flag("theme").rules == []
    end

    test "warns when the flag changes elsewhere while editing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/theme/edit")
      refute has_element?(view, "#aff-stale")

      get_flag("theme") |> Ash.Changeset.for_update(:disable, %{}) |> Ash.update!()

      assert render(view) =~ "changed elsewhere (now version 2)"
      view |> element("#aff-stale button") |> render_click()
      refute has_element?(view, "#aff-stale")
      refute has_element?(view, "#flag-enabled[checked]")
    end
  end

  describe "show" do
    setup do
      create_flag(%{
        key: "beta",
        enabled: true,
        rules: [
          %{
            id: "staff",
            conditions: [%{attribute: "email", operator: "ends_with", values: ["@acme.com"]}],
            variant: "on"
          }
        ],
        rollout: %{"on" => 0, "off" => 100}
      })

      :ok
    end

    test "previews evaluations for a context", %{conn: conn} do
      {:ok, view, html} = live(conn, "/flags/flags/beta")
      assert html =~ "[staff] if email ends_with &quot;@acme.com&quot; → serve on"

      view
      |> form("#aff-eval-form",
        eval: %{targeting_key: "u-1", attributes: ~s({"email": "ann@acme.com"})}
      )
      |> render_submit()

      assert element(view, "#aff-eval-value") |> render() =~ "true"
      assert element(view, "#aff-eval-variant") |> render() =~ "on"
      assert element(view, "#aff-eval-reason") |> render() =~ "TARGETING_MATCH"

      view
      |> form("#aff-eval-form", eval: %{attributes: ~s({"email": "bob@example.com"})})
      |> render_submit()

      assert element(view, "#aff-eval-reason") |> render() =~ "SPLIT"
      assert element(view, "#aff-eval-variant") |> render() =~ "off"

      html = view |> form("#aff-eval-form", eval: %{attributes: "[1, 2]"}) |> render_submit()
      assert html =~ "Attributes must be a JSON object"
    end

    test "toggles from the flag page and the instance cache follows", %{conn: conn} do
      assert DashboardFlags.enabled?("beta", attributes: %{"email" => "a@acme.com"})
      {:ok, view, _html} = live(conn, "/flags/flags/beta")

      html = view |> element("#aff-toggle") |> render_click()
      assert html =~ "beta disabled."
      refute DashboardFlags.enabled?("beta", attributes: %{"email" => "a@acme.com"})
    end

    test "archives, unarchives and deletes with confirmation", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/beta")

      html = view |> element("#aff-archive") |> render_click()
      assert html =~ "beta archived."
      assert get_flag("beta").archived
      assert DashboardFlags.evaluate("beta").error == :flag_not_found

      view |> element("#aff-unarchive") |> render_click()
      refute get_flag("beta").archived

      view |> element("#aff-delete") |> render_click()
      assert has_element?(view, "#aff-confirm-delete")
      view |> element("#aff-confirm-delete button", "Cancel") |> render_click()
      refute has_element?(view, "#aff-confirm-delete")
      assert get_flag("beta")

      view |> element("#aff-delete") |> render_click()

      assert {:error, {:live_redirect, %{to: "/flags"}}} =
               view |> element("#aff-confirm-delete-yes") |> render_click()

      assert get_flag("beta") == nil
      assert DashboardFlags.evaluate("beta").error == :flag_not_found
    end

    test "reloads when the flag changes or disappears elsewhere", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/beta")

      get_flag("beta")
      |> Ash.Changeset.for_update(:update, %{description: "Changed elsewhere"})
      |> Ash.update!()

      assert render(view) =~ "Changed elsewhere"

      get_flag("beta") |> Ash.destroy!()
      assert has_element?(view, "#aff-not-found")
    end

    test "unknown keys show a not-found page", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/flags/flags/nope")
      assert has_element?(view, "#aff-not-found", "Flag nope does not exist.")
    end
  end

  describe "audit log" do
    test "lists entries newest first, paged", %{conn: conn} do
      create_flag(%{key: "audited"})

      for _ <- 1..12 do
        record = get_flag("audited")
        action = if record.enabled, do: :disable, else: :enable
        record |> Ash.Changeset.for_update(action, %{}) |> Ash.update!()
      end

      # 1 create + 12 toggles; 20 per page
      {:ok, view, _html} = live(conn, "/flags/flags/audited/audit")
      assert view |> element("#aff-audit") |> render() |> count(~s(class="aff-audit-entry")) == 13

      # with more than a page of entries the pager links to older ones
      for _ <- 1..10 do
        record = get_flag("audited")

        record
        |> Ash.Changeset.for_update(:update, %{description: "v#{record.version}"})
        |> Ash.update!()
      end

      html = render(view)
      assert html =~ "description: null → &quot;v13&quot;"
      assert count(html, ~s(class="aff-audit-entry")) == 20
      assert has_element?(view, "#aff-audit-next")

      view |> element("#aff-audit-next") |> render_click()
      assert_patch(view, "/flags/flags/audited/audit?page=2")
      html = render(view)
      assert count(html, ~s(class="aff-audit-entry")) == 3
      assert html =~ "created"
      refute has_element?(view, "#aff-audit-next")
      assert has_element?(view, "#aff-audit-prev")
    end
  end

  defp count(html, needle), do: html |> String.split(needle) |> length() |> Kernel.-(1)
end
