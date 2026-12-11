defmodule AshFeatureFlags.Core.StoreAshTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Evaluation, Event, Flag, Instance}
  alias AshFeatureFlags.Test.Core.{MultiFlag, PolicyFlag, PolicyInstance, StoreAshInstance}
  alias AshFeatureFlags.Test.User

  @moduletag :capture_log

  setup do
    Ash.DataLayer.Ets.stop(PolicyFlag)
    Ash.DataLayer.Ets.stop(MultiFlag)
    for tenant <- ["a", "b"], do: Ash.DataLayer.Ets.stop(MultiFlag, tenant)

    %{
      admin: struct(User, id: Ash.UUID.generate(), admin: true),
      user: struct(User, id: Ash.UUID.generate(), admin: false)
    }
  end

  describe "policies" do
    setup do
      start_supervised!(
        {PolicyInstance,
         store: {AshFeatureFlags.Store.Ash, resource: PolicyFlag},
         cache: AshFeatureFlags.Cache.ETS}
      )

      :ok
    end

    test "writes with an actor are authorized", %{admin: admin, user: user} do
      assert {:error, %Ash.Error.Forbidden{}} =
               PolicyInstance.put_flag(%{key: "p", enabled: true}, actor: user)

      assert {:error, :not_found} = PolicyInstance.get_flag(:p)

      assert {:ok, %Flag{key: "p", version: 1}} =
               PolicyInstance.put_flag(%{key: "p", enabled: true}, actor: admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               PolicyInstance.put_flag(%{key: "p", enabled: false}, actor: user)

      assert {:ok, %Flag{version: 2, enabled: false}} =
               PolicyInstance.put_flag(%{key: "p", enabled: false}, actor: admin)

      assert {:error, %Ash.Error.Forbidden{}} = PolicyInstance.delete_flag(:p, actor: user)
      assert :ok = PolicyInstance.delete_flag(:p, actor: admin)
    end

    test "writes without an actor skip authorization unless asked", %{admin: admin} do
      assert {:ok, %Flag{}} = PolicyInstance.put_flag(%{key: "sys", enabled: true})

      assert {:error, %Ash.Error.Forbidden{}} =
               PolicyInstance.put_flag(%{key: "sys", enabled: false}, authorize?: true)

      assert {:error, %Ash.Error.Forbidden{}} = PolicyInstance.delete_flag(:sys, authorize?: true)
      assert :ok = PolicyInstance.delete_flag(:sys)

      assert {:ok, _} =
               PolicyInstance.put_flag(%{key: "admin_only"}, actor: admin, authorize?: false)
    end

    test "flag reads are not authorized by default (definitions are configuration)", %{
      admin: admin
    } do
      PolicyInstance.put_flag(%{key: "p", enabled: true}, actor: admin)
      assert PolicyInstance.enabled?(:p)
      assert {:ok, [_]} = PolicyInstance.list_flags()
    end

    test "authorize?: true reads with the context's actor or the configured one", %{
      admin: admin,
      user: user
    } do
      PolicyInstance.put_flag(%{key: "p", enabled: true}, actor: admin)
      stop_supervised!(PolicyInstance)

      start_supervised!(
        {PolicyInstance,
         store: {AshFeatureFlags.Store.Ash, resource: PolicyFlag, authorize?: true}}
      )

      assert %Evaluation{error: :provider_error} = PolicyInstance.evaluate(:p)
      assert %Evaluation{value: true} = PolicyInstance.evaluate(:p, actor: user)
      assert PolicyInstance.evaluate_all() == %{}

      stop_supervised!(PolicyInstance)

      start_supervised!(
        {PolicyInstance,
         store: {AshFeatureFlags.Store.Ash, resource: PolicyFlag, authorize?: true, actor: user}}
      )

      assert PolicyInstance.enabled?(:p)
      assert %{"p" => %Evaluation{value: true}} = PolicyInstance.evaluate_all()
    end

    test "the generic actions run with the caller's actor", %{admin: admin, user: user} do
      PolicyInstance.put_flag(%{key: "p", enabled: true}, actor: admin)
      stop_supervised!(PolicyInstance)

      run = fn opts ->
        PolicyFlag |> Ash.ActionInput.for_action(:evaluate, %{key: "p"}, opts) |> Ash.run_action()
      end

      assert {:ok, %{value: true}} = run.(actor: user)
      # no actor: the direct read is forbidden by the read policy and becomes an error result
      assert {:ok, %{error: "GENERAL", reason: "ERROR"}} = run.([])

      assert {:error, _} =
               PolicyFlag
               |> Ash.ActionInput.for_action(:evaluate_all, %{}, [])
               |> Ash.run_action()

      assert {:ok, [%{key: "p"}]} =
               PolicyFlag
               |> Ash.ActionInput.for_action(:evaluate_all, %{}, actor: user)
               |> Ash.run_action()
    end
  end

  describe "multitenancy" do
    setup do
      start_supervised!(
        {StoreAshInstance,
         store: {AshFeatureFlags.Store.Ash, resource: MultiFlag}, cache: AshFeatureFlags.Cache.ETS}
      )

      StoreAshInstance.subscribe()
      :ok
    end

    test "every read and write is scoped to the context's tenant" do
      assert {:ok, %Flag{key: "t"}} =
               StoreAshInstance.put_flag(%{key: "t", enabled: true, org: "a"}, tenant: "a")

      assert_receive {:ash_feature_flags, StoreAshInstance,
                      %Event{type: :created, key: "t", tenant: "a"}}

      assert {:ok, _} =
               StoreAshInstance.put_flag(%{key: "t", enabled: false, org: "b"}, tenant: "b")

      assert StoreAshInstance.enabled?(:t, tenant: "a")
      refute StoreAshInstance.enabled?(:t, tenant: "b")
      assert StoreAshInstance.evaluate_all(tenant: "a")["t"].value == true

      {:ok, _} = StoreAshInstance.put_flag(%{key: "t", enabled: false}, tenant: "a")
      assert_receive {:ash_feature_flags, StoreAshInstance, %Event{type: :updated, tenant: "a"}}
      refute StoreAshInstance.enabled?(:t, tenant: "a")

      assert :ok = StoreAshInstance.delete_flag(:t, tenant: "b")
      assert %Evaluation{error: :flag_not_found} = StoreAshInstance.evaluate(:t, tenant: "b")
      assert {:ok, [%Flag{key: "t"}]} = StoreAshInstance.list_flags(tenant: "a")
    end
  end

  test "the store unbinds when the instance stops" do
    start_supervised!(
      {StoreAshInstance, store: {AshFeatureFlags.Store.Ash, resource: PolicyFlag}}
    )

    assert StoreAshInstance in AshFeatureFlags.Resource.instances(PolicyFlag)
    rt = Instance.runtime!(StoreAshInstance)
    assert rt.store_state.authorize? == false
    stop_supervised!(StoreAshInstance)
    refute StoreAshInstance in AshFeatureFlags.Resource.instances(PolicyFlag)
  end
end
