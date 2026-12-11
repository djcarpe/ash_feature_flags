defmodule AshFeatureFlags.DataLayers.MnesiaTest do
  # The resource extension on Ash.DataLayer.Mnesia. Mnesia cannot enforce
  # unique keys itself, so the extension sets `pre_check_with` on the identity.
  use ExUnit.Case, async: false

  alias AshFeatureFlags.Test.InstallerMnesia
  alias AshFeatureFlags.Test.InstallerMnesia.{Flag, FlagAudit, Flags}

  use AshFeatureFlags.Test.InstallerDataLayerCase, flag: Flag, audit: FlagAudit, instance: Flags

  setup_all do
    InstallerMnesia.start!()
    :ok
  end

  setup do
    InstallerMnesia.clear!()
    start_supervised!(Flags)
    :ok
  end

  test "the unique key identity is pre-checked with a read" do
    identity = Ash.Resource.Info.identity(Flag, :unique_key)
    assert identity.pre_check_with == InstallerMnesia.Domain
  end

  test "a rolled-back Mnesia transaction publishes nothing and writes nothing" do
    :ok = Flags.subscribe()

    assert {:error, _} =
             Ash.transaction([Flag, FlagAudit], fn ->
               Flag |> Ash.Changeset.for_create(:create, %{key: "mnesia-tx"}) |> Ash.create!()
               Ash.DataLayer.rollback(Flag, :boom)
             end)

    refute_received {:ash_feature_flags, Flags, _}
    assert Ash.read!(Flag, page: false) == []
    assert Ash.read!(FlagAudit, page: false) == []
  end
end
