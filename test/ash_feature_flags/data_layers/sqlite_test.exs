defmodule AshFeatureFlags.DataLayers.SqliteTest do
  # The resource extension on AshSqlite, with the schema created by the
  # committed migrations that AshSqlite's migration generator produced.
  use ExUnit.Case, async: false

  alias AshFeatureFlags.Test.InstallerSqlite
  alias AshFeatureFlags.Test.InstallerSqlite.{Flag, FlagAudit, Flags, Repo}

  use AshFeatureFlags.Test.InstallerDataLayerCase, flag: Flag, audit: FlagAudit, instance: Flags

  setup_all do
    path = InstallerSqlite.reset_database!()
    start_supervised!(Repo)
    InstallerSqlite.migrate!()

    on_exit(fn ->
      for suffix <- ["", "-wal", "-shm"], do: File.rm(path <> suffix)
    end)

    :ok
  end

  setup do
    Repo.query!("DELETE FROM installer_flags", [])
    Repo.query!("DELETE FROM installer_flag_audits", [])
    start_supervised!(Flags)
    :ok
  end

  test "a failing write inside a transaction leaves no row and no audit entry" do
    assert {:error, _} =
             Ash.transaction([Flag, FlagAudit], fn ->
               Flag |> Ash.Changeset.for_create(:create, %{key: "sqlite-tx"}) |> Ash.create!()
               Ash.DataLayer.rollback(Flag, :boom)
             end)

    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM installer_flags", [])
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM installer_flag_audits", [])
  end
end
