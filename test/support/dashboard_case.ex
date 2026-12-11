defmodule AshFeatureFlags.Test.DashboardCase do
  @moduledoc false
  # Starts the test endpoint and the dashboard instances, and clears the ETS
  # tables of the dashboard resources before each test.
  use ExUnit.CaseTemplate

  alias AshFeatureFlags.Test

  using do
    quote do
      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import AshFeatureFlags.Test.DashboardCase

      @endpoint AshFeatureFlags.Test.DashboardEndpoint
    end
  end

  @resources [
    Test.DashboardFlag,
    Test.DashboardFlagAudit,
    Test.DashboardSecureFlag,
    Test.DashboardSecureAudit,
    Test.DashboardUser
  ]

  setup do
    Application.put_env(:ash_feature_flags, Test.DashboardEndpoint,
      url: [host: "localhost"],
      secret_key_base: String.duplicate("dashboard-secret-key-base-", 4),
      live_view: [signing_salt: "aff-dashboard-lv"],
      render_errors: [formats: [html: Test.DashboardErrorHTML], layout: false],
      pubsub_server: Test.DashboardPubSub,
      server: false
    )

    Enum.each(@resources, &Ash.DataLayer.Ets.stop/1)

    start_supervised!({Phoenix.PubSub, name: Test.DashboardPubSub})
    start_supervised!(Test.DashboardFlags)
    start_supervised!(Test.DashboardSecureFlags)
    start_supervised!(Test.DashboardProviderFlags)
    start_supervised!(Test.DashboardRemoteFlags)
    start_supervised!(Test.DashboardEndpoint)

    on_exit(fn -> Enum.each(@resources, &Ash.DataLayer.Ets.stop/1) end)

    %{conn: Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(%{})}
  end

  @doc "Creates a flag in the main dashboard resource."
  def create_flag(attrs, resource \\ Test.DashboardFlag) do
    resource
    |> Ash.Changeset.for_create(:create, Map.new(attrs), authorize?: false)
    |> Ash.create!()
  end

  @doc "Reads a flag record by key."
  def get_flag(key, resource \\ Test.DashboardFlag) do
    require Ash.Query

    resource
    |> Ash.Query.filter(key == ^key)
    |> Ash.read_one!(authorize?: false)
  end

  @doc "Audit entries of a flag, oldest first."
  def audit_entries(key, audit \\ Test.DashboardFlagAudit) do
    require Ash.Query

    audit
    |> Ash.Query.filter(flag_key == ^key)
    |> Ash.Query.sort(inserted_at: :asc, version: :asc)
    |> Ash.read!(authorize?: false)
  end
end
