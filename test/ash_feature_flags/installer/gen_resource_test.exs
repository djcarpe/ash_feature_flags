defmodule AshFeatureFlags.Installer.GenResourceTest do
  use ExUnit.Case, async: true

  import Igniter.Test

  alias AshFeatureFlags.Test.InstallerProject

  defp gen(project, argv),
    do: Igniter.compose_task(project, "ash_feature_flags.gen.resource", argv)

  test "generates a resource in the parent domain, creating the domain" do
    InstallerProject.new(deps: [:ash_postgres])
    |> gen(["Test.Billing.Flag", "--audit"])
    |> assert_creates("lib/test/billing/flag.ex", fn contents ->
      assert contents =~ "domain: Test.Billing,"
      assert contents =~ "audit_resource(Test.Billing.FlagAudit)"
      assert contents =~ ~s(table "feature_flags")
    end)
    |> assert_creates("lib/test/billing/flag_audit.ex")
    |> assert_creates("lib/test/billing.ex", &assert(&1 =~ "resource Test.Billing.Flag"))
    |> assert_creates("config/config.exs", &assert(&1 =~ "ash_domains: [Test.Billing]"))
    |> assert_has_task("ash.codegen", ["add_feature_flags"])
    |> refute_creates("lib/test/flags.ex")
  end

  test "--domain and --data-layer are honoured" do
    InstallerProject.new(repo?: false)
    |> gen(["Test.Toggles.Toggle", "--domain", "Test.Ops", "--data-layer", "mnesia"])
    |> assert_creates("lib/test/toggles/toggle.ex", fn contents ->
      assert contents =~ "domain: Test.Ops,"
      assert contents =~ "data_layer: Ash.DataLayer.Mnesia"
    end)
    |> assert_creates("lib/test/ops.ex")
  end

  test "is idempotent" do
    InstallerProject.new(deps: [:ash_postgres])
    |> gen(["Test.Billing.Flag", "--audit"])
    |> apply_igniter!()
    |> gen(["Test.Billing.Flag", "--audit"])
    |> assert_unchanged()
  end
end
