defmodule AshFeatureFlags.Core.TestingTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Evaluation, Flag, Store, Testing}
  alias AshFeatureFlags.Test.Core.TestingInstance

  setup do
    start_supervised!(
      {TestingInstance,
       store:
         {Store.Memory,
          flags: [
            %{key: "beta", enabled: false},
            %{
              key: "theme",
              kind: :string,
              enabled: true,
              variants: %{"a" => "classic"},
              default_variant: "a",
              off_variant: "a"
            }
          ]}}
    )

    on_exit(fn -> Testing.clear(TestingInstance) end)
    :ok
  end

  test "a value override wins over the store for this process only" do
    refute TestingInstance.enabled?(:beta)
    assert :ok = Testing.override(TestingInstance, :beta, true)
    assert TestingInstance.enabled?(:beta)

    assert %Evaluation{
             value: true,
             variant: "override",
             reason: :static,
             metadata: %{override: true}
           } =
             TestingInstance.evaluate("beta")

    parent = self()
    spawn(fn -> send(parent, {:other, TestingInstance.enabled?(:beta)}) end)
    assert_receive {:other, false}
  end

  test "overrides for flags the store does not have, in evaluate_all too" do
    Testing.override(TestingInstance, "ghost", "boo")
    assert TestingInstance.value(:ghost, nil) == "boo"
    all = TestingInstance.evaluate_all()
    assert all["ghost"].value == "boo"
    assert all["theme"].value == "classic"
  end

  test "overrides follow $callers into Tasks (also nested)" do
    Testing.override(TestingInstance, :beta, true)

    assert Task.async(fn -> TestingInstance.enabled?(:beta) end) |> Task.await()

    nested =
      Task.async(fn ->
        Testing.override(TestingInstance, :theme, "inner")

        inner =
          Task.async(fn ->
            {TestingInstance.enabled?(:beta), TestingInstance.value(:theme, nil)}
          end)
          |> Task.await()

        {inner, TestingInstance.value(:theme, nil)}
      end)
      |> Task.await()

    assert nested == {{true, "inner"}, "inner"}
    # the task's own override did not leak back into the test process
    assert TestingInstance.value(:theme, nil) == "classic"
  end

  test "the closest process wins" do
    Testing.override(TestingInstance, :theme, "outer")

    assert Task.async(fn ->
             Testing.override(TestingInstance, :theme, "task")
             TestingInstance.value(:theme, nil)
           end)
           |> Task.await() == "task"
  end

  test "a dead caller contributes nothing" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, _, _, _}
    Process.put(:"$callers", [pid])
    assert Testing.all(TestingInstance) == %{}
  after
    Process.delete(:"$callers")
  end

  test "with_flags scopes overrides and restores the previous ones" do
    Testing.override(TestingInstance, :theme, "before")

    result =
      Testing.with_flags(TestingInstance, [beta: true, theme: "during"], fn ->
        {TestingInstance.enabled?(:beta), TestingInstance.value(:theme, nil)}
      end)

    assert result == {true, "during"}
    refute TestingInstance.enabled?(:beta)
    assert TestingInstance.value(:theme, nil) == "before"

    Testing.clear(TestingInstance)

    assert Testing.with_flags(TestingInstance, %{beta: true}, fn ->
             TestingInstance.enabled?(:beta)
           end)

    refute TestingInstance.enabled?(:beta)
    assert Testing.all(TestingInstance) == %{}

    assert_raise RuntimeError, fn ->
      Testing.with_flags(TestingInstance, [beta: true], fn -> raise "boom" end)
    end

    refute TestingInstance.enabled?(:beta)
  end

  test "clear/1 and clear/2" do
    Testing.override(TestingInstance, :beta, true)
    Testing.override(TestingInstance, :theme, "x")
    assert :ok = Testing.clear(TestingInstance, "beta")
    refute TestingInstance.enabled?(:beta)
    assert TestingInstance.value(:theme, nil) == "x"
    assert :ok = Testing.clear(TestingInstance)
    assert TestingInstance.value(:theme, nil) == "classic"
  end

  test "a %Flag{} override is evaluated with the caller's context" do
    flag =
      Flag.new(
        key: "ignored",
        enabled: true,
        rules: [
          %{
            id: "nl",
            conditions: [%{attribute: "country", operator: :eq, values: ["NL"]}],
            variant: "off"
          }
        ]
      )

    Testing.override(TestingInstance, :beta, flag)

    assert %Evaluation{key: "beta", value: true, reason: :default} =
             TestingInstance.evaluate(:beta)

    assert %Evaluation{key: "beta", value: false, reason: :targeting_match, rule_id: "nl"} =
             TestingInstance.evaluate(:beta, attributes: %{country: "NL"})

    assert %Evaluation{value: false} =
             TestingInstance.evaluate_all(attributes: %{country: "NL"})["beta"]
  end

  test "overrides are per instance" do
    Testing.override(AshFeatureFlags.Test.Core.SecondInstance, :beta, true)
    refute TestingInstance.enabled?(:beta)
    assert Testing.all(AshFeatureFlags.Test.Core.SecondInstance) == %{"beta" => true}
  after
    Testing.clear(AshFeatureFlags.Test.Core.SecondInstance)
  end

  test "odd $callers entries are ignored" do
    holder =
      spawn_link(fn ->
        Process.put({AshFeatureFlags.Testing, TestingInstance}, :not_a_map)

        receive do
          :stop -> :ok
        end
      end)

    Process.put(:"$callers", [:a_registered_name, holder])
    Testing.override(TestingInstance, :beta, true)
    assert Testing.all(TestingInstance) == %{"beta" => true}
    send(holder, :stop)
  after
    Process.delete(:"$callers")
  end

  test "lookup/2" do
    assert Testing.lookup(TestingInstance, "beta") == :none
    Testing.override(TestingInstance, :beta, false)
    assert Testing.lookup(TestingInstance, "beta") == {:ok, false}
  end
end
