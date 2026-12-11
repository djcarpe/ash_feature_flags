defmodule AshFeatureFlags.DataLayers.PostgresMultitenancyTest do
  # Flag resources with `:attribute` multitenancy (one table, rows scoped by a
  # column) and `:context` multitenancy (one Postgres schema per tenant, tables
  # created by the generated tenant migrations), evaluated through instances
  # whose cache keys include the tenant.
  use ExUnit.Case, async: false

  alias AshFeatureFlags.Event
  alias AshFeatureFlags.Test.InstallerPg
  alias AshFeatureFlags.Test.InstallerPg.{OrgFlag, OrgFlags, Repo, SchemaFlag, SchemaFlags}

  @moduletag :postgres

  unless InstallerPg.available?() do
    @moduletag skip: "Postgres is not reachable on localhost:5432"
  end

  @tenants ["tenant_acme", "tenant_globex"]

  setup_all do
    InstallerPg.reset_database!("aff_installer_tenants")
    start_supervised!(Repo)
    InstallerPg.migrate!()
    Enum.each(@tenants, &InstallerPg.create_tenant!/1)
    :ok
  end

  setup do
    InstallerPg.truncate!(@tenants)
    start_supervised!(OrgFlags)
    start_supervised!(SchemaFlags)
    :ok = OrgFlags.subscribe()
    :ok = SchemaFlags.subscribe()

    # count store reads to tell cache hits from misses
    test_pid = self()
    handler = "installer-store-fetch-#{inspect(test_pid)}"

    :telemetry.attach(
      handler,
      [:ash_feature_flags, :store, :fetch, :stop],
      fn _event, _measurements, metadata, _ ->
        send(test_pid, {:store_fetch, metadata.instance, metadata.key})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  defp create!(resource, tenant, attrs) do
    resource |> Ash.Changeset.for_create(:create, attrs, tenant: tenant) |> Ash.create!()
  end

  describe ":attribute multitenancy" do
    test "the same key can exist once per tenant" do
      create!(OrgFlag, "acme", %{key: "beta", enabled: true})
      create!(OrgFlag, "globex", %{key: "beta", enabled: false})

      assert {:error, %Ash.Error.Invalid{}} =
               OrgFlag
               |> Ash.Changeset.for_create(:create, %{key: "beta"}, tenant: "acme")
               |> Ash.create()

      assert [%{org_id: "acme"}] = Ash.read!(OrgFlag, tenant: "acme")
    end

    test "evaluation is tenant-scoped and cached per tenant" do
      create!(OrgFlag, "acme", %{key: "beta", enabled: true})
      globex = create!(OrgFlag, "globex", %{key: "beta", enabled: false})

      assert OrgFlags.enabled?("beta", tenant: "acme")
      refute OrgFlags.enabled?("beta", tenant: "globex")
      assert %{error: :flag_not_found} = OrgFlags.evaluate("beta", tenant: "initech")
      assert_received {:store_fetch, OrgFlags, "beta"}
      assert_received {:store_fetch, OrgFlags, "beta"}
      assert_received {:store_fetch, OrgFlags, "beta"}

      # cached: no store reads
      assert OrgFlags.enabled?("beta", tenant: "acme")
      refute OrgFlags.enabled?("beta", tenant: "globex")
      refute_received {:store_fetch, OrgFlags, _}

      # a change in one tenant invalidates that tenant's entry only
      globex |> Ash.Changeset.for_update(:enable, %{}, tenant: "globex") |> Ash.update!()

      assert_receive {:ash_feature_flags, OrgFlags,
                      %Event{type: :updated, key: "beta", tenant: "globex", version: 2}}

      assert OrgFlags.enabled?("beta", tenant: "globex")
      assert_received {:store_fetch, OrgFlags, "beta"}
      assert OrgFlags.enabled?("beta", tenant: "acme")
      refute_received {:store_fetch, OrgFlags, _}
    end

    test "evaluate_all and the generic actions only see the tenant's flags" do
      create!(OrgFlag, "acme", %{key: "a", enabled: true})
      create!(OrgFlag, "globex", %{key: "b", enabled: true})

      assert Map.keys(OrgFlags.evaluate_all(tenant: "acme")) == ["a"]
      assert Map.keys(OrgFlags.evaluate_all(tenant: "globex")) == ["b"]

      assert [%{key: "a"}] =
               OrgFlag
               |> Ash.ActionInput.for_action(:evaluate_all, %{}, tenant: "acme")
               |> Ash.run_action!()
    end

    test "Store.Ash writes go to the given tenant" do
      assert {:ok, %{key: "x"}} = OrgFlags.put_flag(%{key: "x", enabled: true}, tenant: "acme")
      assert [%{org_id: "acme", key: "x"}] = Ash.read!(OrgFlag, tenant: "acme")
      assert [] = Ash.read!(OrgFlag, tenant: "globex")
      assert OrgFlags.enabled?("x", tenant: "acme")
      assert %{error: :flag_not_found} = OrgFlags.evaluate("x", tenant: "globex")
    end
  end

  describe ":context (schema) multitenancy" do
    test "rows live in the tenant's schema" do
      create!(SchemaFlag, "tenant_acme", %{key: "beta", enabled: true})
      create!(SchemaFlag, "tenant_globex", %{key: "beta", enabled: false})

      assert %{rows: [[1]]} =
               Repo.query!(~s[SELECT count(*) FROM "tenant_acme".installer_schema_flags], [])

      assert %{rows: [[1]]} =
               Repo.query!(~s[SELECT count(*) FROM "tenant_globex".installer_schema_flags], [])

      assert {:error, %Ash.Error.Invalid{}} =
               SchemaFlag
               |> Ash.Changeset.for_create(:create, %{key: "beta"}, tenant: "tenant_acme")
               |> Ash.create()
    end

    test "evaluation is tenant-scoped and cached per tenant" do
      acme = create!(SchemaFlag, "tenant_acme", %{key: "beta", enabled: false})
      create!(SchemaFlag, "tenant_globex", %{key: "beta", enabled: true})

      refute SchemaFlags.enabled?("beta", tenant: "tenant_acme")
      assert SchemaFlags.enabled?("beta", tenant: "tenant_globex")
      assert_received {:store_fetch, SchemaFlags, "beta"}
      assert_received {:store_fetch, SchemaFlags, "beta"}

      acme |> Ash.Changeset.for_update(:enable, %{}, tenant: "tenant_acme") |> Ash.update!()

      assert_receive {:ash_feature_flags, SchemaFlags,
                      %Event{type: :updated, key: "beta", tenant: "tenant_acme", version: 2}}

      assert SchemaFlags.enabled?("beta", tenant: "tenant_acme")
      assert_received {:store_fetch, SchemaFlags, "beta"}
      assert SchemaFlags.enabled?("beta", tenant: "tenant_globex")
      refute_received {:store_fetch, SchemaFlags, _}
    end

    test "deleting a flag in one tenant publishes a tenant-scoped deleted event" do
      acme = create!(SchemaFlag, "tenant_acme", %{key: "gone", enabled: true})
      create!(SchemaFlag, "tenant_globex", %{key: "gone", enabled: true})
      assert SchemaFlags.enabled?("gone", tenant: "tenant_acme")

      :ok =
        acme |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: "tenant_acme") |> Ash.destroy!()

      assert_receive {:ash_feature_flags, SchemaFlags,
                      %Event{type: :deleted, key: "gone", tenant: "tenant_acme"}}

      assert %{error: :flag_not_found} = SchemaFlags.evaluate("gone", tenant: "tenant_acme")
      assert SchemaFlags.enabled?("gone", tenant: "tenant_globex")
    end
  end
end
