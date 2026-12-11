defmodule AshFeatureFlags.Test.InstallerCodegen do
  @moduledoc """
  Runs the AshPostgres and AshSqlite migration generators over the test
  fixtures, the same code path `mix ash.codegen` takes in a host application.

  Generate (after changing the fixtures or the resource extension):

      MIX_ENV=test mix run --no-start -e "AshFeatureFlags.Test.InstallerCodegen.generate()"

  Check that the committed migrations and snapshots are up to date (raises
  `Ash.Error.Framework.PendingCodegen` otherwise):

      MIX_ENV=test mix run --no-start -e "AshFeatureFlags.Test.InstallerCodegen.generate(check: true)"
  """

  alias AshFeatureFlags.Test.{InstallerPg, InstallerSqlite}

  @doc """
  Generates (or with `check: true`, checks) the Postgres and SQLite migrations.
  Options: `:check`, `:only` (`:postgres` or `:sqlite`), `:name`.
  """
  @spec generate(keyword()) :: :ok
  def generate(opts \\ []) do
    only = opts[:only]
    if only in [nil, :postgres], do: postgres(opts)
    if only in [nil, :sqlite], do: sqlite(opts)
    :ok
  end

  @doc "Runs AshPostgres's migration generator over the Postgres fixtures."
  @spec postgres(keyword()) :: :ok
  def postgres(opts \\ []) do
    root = InstallerPg.root()

    AshPostgres.MigrationGenerator.generate([InstallerPg.Domain],
      snapshot_path: Path.join(root, "resource_snapshots"),
      migration_path: Path.join(root, "migrations"),
      tenant_migration_path: Path.join(root, "tenant_migrations"),
      name: opts[:name] || "add_feature_flags",
      check: Keyword.get(opts, :check, false),
      quiet: true,
      format: true
    )
  end

  @doc "Runs AshSqlite's migration generator over the SQLite fixtures."
  @spec sqlite(keyword()) :: :ok
  def sqlite(opts \\ []) do
    root = InstallerSqlite.root()

    AshSqlite.MigrationGenerator.generate([InstallerSqlite.Domain],
      snapshot_path: Path.join(root, "resource_snapshots"),
      migration_path: Path.join(root, "migrations"),
      name: opts[:name] || "add_feature_flags",
      check: Keyword.get(opts, :check, false),
      quiet: true,
      format: true
    )
  end
end
