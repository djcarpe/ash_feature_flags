defmodule AshFeatureFlags.DataLayers.CodegenTest do
  # The committed test migrations are what AshPostgres's and AshSqlite's
  # migration generators produce from the flag resources: regenerating them
  # must be a no-op (the `--check` mode of `mix ash.codegen`).
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AshFeatureFlags.Test.{InstallerCodegen, InstallerPg, InstallerSqlite}

  defp read_migrations(dir) do
    dir
    |> Path.join("*.exs")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map_join("\n", &File.read!/1)
  end

  test "regenerating the Postgres migrations produces no changes" do
    assert :ok = InstallerCodegen.postgres(check: true)
  end

  test "regenerating the SQLite migrations produces no changes" do
    assert :ok = InstallerCodegen.sqlite(check: true)
  end

  test "the check fails when the snapshots are missing" do
    tmp =
      Path.join(System.tmp_dir!(), "aff_installer_codegen_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp) end)

    capture_io(fn ->
      assert_raise Ash.Error.Framework.PendingCodegen, fn ->
        AshPostgres.MigrationGenerator.generate([InstallerPg.Domain],
          snapshot_path: Path.join(tmp, "snapshots"),
          migration_path: Path.join(tmp, "migrations"),
          tenant_migration_path: Path.join(tmp, "tenant_migrations"),
          name: "add_feature_flags",
          check: true,
          quiet: true
        )
      end
    end)

    refute File.exists?(Path.join(tmp, "migrations"))
  end

  test "the Postgres migrations create the flag and audit tables with the unique key index" do
    migrations = read_migrations(Path.join(InstallerPg.root(), "migrations"))

    assert migrations =~ "create table(:installer_flags"
    assert migrations =~ "create table(:installer_flag_audits"

    assert migrations =~
             ~s{create unique_index(:installer_flags, [:key], name: "installer_flags_unique_key_index")}

    # attribute multitenancy: the unique index is per tenant
    assert migrations =~ "unique_index(:installer_org_flags, [:org_id, :key]"
    assert migrations =~ "add(:rules, {:array, :map}, null: false, default: [])"
    assert migrations =~ "add(:version, :bigint, null: false, default: 1)"

    tenant_migrations = read_migrations(Path.join(InstallerPg.root(), "tenant_migrations"))

    assert tenant_migrations =~
             "create table(:installer_schema_flags, primary_key: false, prefix: prefix())"

    refute migrations =~ "installer_schema_flags"
  end

  test "the SQLite migrations create the flag and audit tables with the unique key index" do
    migrations = read_migrations(Path.join(InstallerSqlite.root(), "migrations"))

    assert migrations =~ "create table(:installer_flags"
    assert migrations =~ "create table(:installer_flag_audits"

    assert migrations =~
             ~s{unique_index(:installer_flags, [:key], name: "installer_flags_unique_key_index")}
  end
end
