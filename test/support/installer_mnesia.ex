defmodule AshFeatureFlags.Test.InstallerMnesia do
  @moduledoc """
  Mnesia fixtures for the data layer integration tests (`Ash.DataLayer.Mnesia`).

  Mnesia runs in memory (`ram_copies`) for the test node; `start!/0` starts it
  and creates the tables with `Ash.DataLayer.Mnesia.start/2`.
  """

  @doc "Starts Mnesia in memory and creates the fixture tables."
  @spec start!() :: :ok
  def start! do
    dir = Path.join(System.tmp_dir!(), "aff_installer_mnesia_#{node()}")
    File.rm_rf!(dir)
    Application.put_env(:mnesia, :dir, String.to_charlist(dir))
    :ok = Ash.DataLayer.Mnesia.start(__MODULE__.Domain)
    :ok = :mnesia.wait_for_tables([__MODULE__.Flag, __MODULE__.FlagAudit], 5_000)
    clear!()
  end

  @doc "Deletes every row of the fixture tables."
  @spec clear!() :: :ok
  def clear! do
    {:atomic, :ok} = :mnesia.clear_table(__MODULE__.Flag)
    {:atomic, :ok} = :mnesia.clear_table(__MODULE__.FlagAudit)
    :ok
  end
end

defmodule AshFeatureFlags.Test.InstallerMnesia.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource AshFeatureFlags.Test.InstallerMnesia.Flag
    resource AshFeatureFlags.Test.InstallerMnesia.FlagAudit
  end
end

defmodule AshFeatureFlags.Test.InstallerMnesia.FlagAudit do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.InstallerMnesia.Domain,
    data_layer: Ash.DataLayer.Mnesia,
    extensions: [AshFeatureFlags.AuditResource]
end

defmodule AshFeatureFlags.Test.InstallerMnesia.Flag do
  @moduledoc false
  use Ash.Resource,
    domain: AshFeatureFlags.Test.InstallerMnesia.Domain,
    data_layer: Ash.DataLayer.Mnesia,
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    audit_resource AshFeatureFlags.Test.InstallerMnesia.FlagAudit
  end
end

defmodule AshFeatureFlags.Test.InstallerMnesia.Flags do
  @moduledoc false
  use AshFeatureFlags,
    store: {AshFeatureFlags.Store.Ash, resource: AshFeatureFlags.Test.InstallerMnesia.Flag},
    cache: AshFeatureFlags.Cache.ETS
end
