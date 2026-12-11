defmodule AshFeatureFlags.Store.CompositeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshFeatureFlags.{Context, Evaluation, Event}
  alias AshFeatureFlags.Store.{Composite, Memory, Ofrep}
  alias AshFeatureFlags.Test.{Providers, ProvidersStaticStore}

  @stub __MODULE__.Stub

  defmodule LocalFlags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  defmodule RemoteFlags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  @theme_override %{
    key: "theme",
    kind: :string,
    enabled: true,
    variants: %{"o" => "override"},
    default_variant: "o",
    off_variant: "o"
  }

  setup do
    Req.Test.set_req_test_to_shared()
    :ok
  end

  defp ofrep(opts \\ []),
    do: {Ofrep, [base_url: "http://flagd.local", req_options: [plug: {Req.Test, @stub}]] ++ opts}

  defp ofrep_flags(conn) do
    Providers.json(conn, 200, %{
      "flags" => [
        %{"key" => "theme", "value" => "dark", "reason" => "STATIC", "variant" => "dark"},
        %{"key" => "beta", "value" => true, "reason" => "TARGETING_MATCH", "variant" => "on"},
        %{"key" => "shadow", "errorCode" => "FLAG_NOT_FOUND", "errorDetails" => "not here"}
      ]
    })
  end

  test "init validates the stores" do
    assert {:error, %ArgumentError{}} = Composite.init(instance: LocalFlags, stores: [])
    assert {:error, _} = Composite.init(instance: LocalFlags, stores: [{Ofrep, []}])
  end

  describe "definition stores only" do
    setup do
      start_supervised!(
        {LocalFlags,
         store:
           {Composite,
            stores: [
              {ProvidersStaticStore, flags: [%{key: "a", enabled: true}]},
              {Memory, flags: [%{key: "a", enabled: false}, %{key: "b", enabled: true}]}
            ]},
         cache: AshFeatureFlags.Cache.ETS}
      )

      :ok
    end

    test "capabilities are merged and evaluation stays local" do
      caps = AshFeatureFlags.Instance.runtime!(LocalFlags).capabilities
      assert Enum.sort(caps) == [:list, :local_evaluation, :write]
    end

    test "the first store that has a flag wins; list_flags is the union" do
      assert LocalFlags.enabled?("a")
      assert LocalFlags.enabled?("b")
      assert LocalFlags.evaluate("zzz").error == :flag_not_found

      assert {:ok, [%{key: "a", enabled: true, source: :memory}, %{key: "b"}]} =
               LocalFlags.list_flags()
    end

    test "writes go to the first writable store and publish events" do
      LocalFlags.subscribe()
      assert {:ok, %{key: "c"}} = LocalFlags.put_flag(%{key: "c", enabled: true})
      assert_receive {:ash_feature_flags, LocalFlags, %Event{type: :created, key: "c"}}
      assert LocalFlags.enabled?("c")

      # the static store still shadows "a"
      LocalFlags.put_flag(%{key: "a", enabled: false})
      assert LocalFlags.enabled?("a")

      assert :ok = LocalFlags.delete_flag("b")
      refute LocalFlags.enabled?("b")
    end

    test "children of every store are started with distinct ids" do
      ids = LocalFlags |> Supervisor.which_children() |> Enum.map(&elem(&1, 0))
      assert Enum.any?(ids, &match?({Composite, 0, _}, &1))
      assert Enum.any?(ids, &match?({Composite, 1, _}, &1))
    end
  end

  test "a failing store is skipped; only all stores failing is an error" do
    {:ok, state} =
      Composite.init(
        instance: LocalFlags,
        stores: [
          {ProvidersStaticStore, fail: true},
          {ProvidersStaticStore, flags: [%{key: "x", enabled: true}]}
        ]
      )

    log =
      capture_log(fn ->
        assert {:ok, [%{key: "x"}]} = Composite.list_flags(state, Context.new([]))
        assert {:ok, %{key: "x"}} = Composite.fetch_flag(state, "x", Context.new([]))

        # not found anywhere, but one store failed: the failure wins so it is not negatively cached
        assert {:error, :boom} = Composite.fetch_flag(state, "y", Context.new([]))
      end)

    assert log =~ "boom"

    {:ok, failing} =
      Composite.init(instance: LocalFlags, stores: [{ProvidersStaticStore, fail: true}])

    capture_log(fn ->
      assert {:error, :boom} = Composite.list_flags(failing, Context.new([]))
      assert {:error, :boom} = Composite.fetch_flag(failing, "x", Context.new([]))
      assert {:error, :read_only} = Composite.put_flag(failing, %{key: "x"}, [])
    end)
  end

  describe "with a remote store" do
    setup do
      Providers.stub(@stub, fn conn, _ -> ofrep_flags(conn) end)

      start_supervised!(
        {RemoteFlags,
         store:
           {Composite,
            stores: [
              ofrep(),
              {Memory,
               flags: [
                 @theme_override,
                 %{key: "shadow", enabled: true},
                 %{key: "local_only", enabled: true}
               ]}
            ]},
         cache: AshFeatureFlags.Cache.ETS}
      )

      :ok
    end

    test "the composite evaluates remotely and merges in order" do
      caps = AshFeatureFlags.Instance.runtime!(RemoteFlags).capabilities
      assert :remote_evaluation in caps
      refute :local_evaluation in caps

      assert RemoteFlags.value("theme", "none", targeting_key: "u") == "dark"
      assert RemoteFlags.enabled?("beta", targeting_key: "u")
      # a not-found result of an earlier store never shadows a later one
      assert RemoteFlags.enabled?("shadow", targeting_key: "u")
      assert RemoteFlags.enabled?("local_only", targeting_key: "u")

      assert %Evaluation{error: :flag_not_found} =
               RemoteFlags.evaluate("nowhere", targeting_key: "u")

      assert Map.keys(RemoteFlags.evaluate_all(targeting_key: "u")) |> Enum.sort() ==
               ~w(beta local_only shadow theme)
    end

    test "a write to the local store invalidates cached composite evaluations" do
      refute RemoteFlags.enabled?("new", targeting_key: "u", tenant: "t1")
      RemoteFlags.put_flag(%{key: "new", enabled: true})
      assert RemoteFlags.enabled?("new", targeting_key: "u", tenant: "t1")
    end

    test "when the remote store fails, local flags still evaluate" do
      Providers.stub(@stub, fn conn, _ -> Providers.json(conn, 500, %{}) end)

      capture_log(fn ->
        assert RemoteFlags.value("theme", "none", targeting_key: "other") == "override"
        assert RemoteFlags.evaluate("beta", targeting_key: "other").error == :flag_not_found
      end)
    end
  end

  test "remote first, local defaults behind it" do
    Providers.stub(@stub, fn conn, _ -> ofrep_flags(conn) end)

    {:ok, state} =
      Composite.init(
        instance: RemoteFlags,
        stores: [{Memory, flags: []}, ofrep(poll_interval: 1_000)]
      )

    assert :watch in Composite.capabilities(state)
    children = Composite.children(state, RemoteFlags)

    assert Enum.any?(
             children,
             &match?(%{id: {Composite, 1, {AshFeatureFlags.Store.Poller, :ofrep, _}}}, &1)
           )
  end
end
