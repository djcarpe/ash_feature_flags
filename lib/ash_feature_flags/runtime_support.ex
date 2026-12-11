defmodule AshFeatureFlags.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :duplicate, name: AshFeatureFlags.Registry, partitions: System.schedulers_online()}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AshFeatureFlags.Supervisor)
  end
end

defmodule AshFeatureFlags.Subscribers do
  @moduledoc """
  Local (this node) subscriptions to flag change events.

  Subscribed processes receive `{:ash_feature_flags, instance, %AshFeatureFlags.Event{}}`.
  Subscribing to `:all` receives every event; subscribing to a list of keys
  receives events for those keys plus `:refreshed` events (which mean "anything
  may have changed").
  """

  alias AshFeatureFlags.Event

  @spec subscribe(module(), :all | [String.t() | atom()]) :: :ok
  def subscribe(instance, :all) do
    {:ok, _} = Registry.register(AshFeatureFlags.Registry, {instance, :all}, nil)
    :ok
  end

  def subscribe(instance, keys) when is_list(keys) do
    for key <- keys do
      {:ok, _} = Registry.register(AshFeatureFlags.Registry, {instance, {:key, to_string(key)}}, nil)
    end

    {:ok, _} = Registry.register(AshFeatureFlags.Registry, {instance, :refreshed}, nil)
    :ok
  end

  def subscribe(instance, key), do: subscribe(instance, [key])

  @spec unsubscribe(module()) :: :ok
  def unsubscribe(instance) do
    for key <- Registry.keys(AshFeatureFlags.Registry, self()),
        match?({^instance, _}, key) do
      Registry.unregister(AshFeatureFlags.Registry, key)
    end

    :ok
  end

  @spec dispatch(module(), Event.t()) :: :ok
  def dispatch(instance, %Event{} = event) do
    message = {:ash_feature_flags, instance, event}
    send_all = fn entries -> for {pid, _} <- entries, do: send(pid, message) end

    Registry.dispatch(AshFeatureFlags.Registry, {instance, :all}, send_all)

    case event do
      %Event{type: :refreshed} -> Registry.dispatch(AshFeatureFlags.Registry, {instance, :refreshed}, send_all)
      %Event{key: key} when is_binary(key) -> Registry.dispatch(AshFeatureFlags.Registry, {instance, {:key, key}}, send_all)
      _ -> :ok
    end

    :ok
  end
end

defmodule AshFeatureFlags.Testing do
  @moduledoc """
  Process-scoped flag overrides for tests.

      setup do
        AshFeatureFlags.Testing.override(MyApp.Flags, :new_checkout, true)
        :ok
      end

  Overrides are stored in the calling process and are visible to processes
  that list it in `$callers` (Tasks, LiveView tests, `Ash` async work), so
  async tests do not leak into each other. A value overrides the evaluated
  value; a `%AshFeatureFlags.Flag{}` is evaluated with the context.
  """

  @key __MODULE__

  @doc "Overrides `key` of `instance` for the current process and its callees."
  def override(instance, key, value) do
    :persistent_term.put({@key, :enabled}, true)
    overrides = Process.get({@key, instance}, %{})
    Process.put({@key, instance}, Map.put(overrides, to_string(key), value))
    :ok
  end

  @doc "Removes overrides for the current process (all of them, or one key)."
  def clear(instance) do
    Process.delete({@key, instance})
    :ok
  end

  def clear(instance, key) do
    Process.put({@key, instance}, Map.delete(Process.get({@key, instance}, %{}), to_string(key)))
    :ok
  end

  @doc "Runs `fun` with the given overrides and restores the previous ones afterwards."
  def with_flags(instance, flags, fun) do
    previous = Process.get({@key, instance})
    Enum.each(flags, fn {k, v} -> override(instance, k, v) end)

    try do
      fun.()
    after
      if previous, do: Process.put({@key, instance}, previous), else: Process.delete({@key, instance})
    end
  end

  @doc false
  def lookup(instance, key) do
    if :persistent_term.get({@key, :enabled}, false) do
      case Map.fetch(all(instance), key) do
        {:ok, value} -> {:ok, value}
        :error -> :none
      end
    else
      :none
    end
  end

  @doc false
  def all(instance) do
    if :persistent_term.get({@key, :enabled}, false) do
      [self() | Process.get(:"$callers", [])]
      |> Enum.reverse()
      |> Enum.reduce(%{}, fn pid, acc -> Map.merge(acc, overrides_of(pid, instance)) end)
    else
      %{}
    end
  end

  defp overrides_of(pid, instance) when pid == self(), do: Process.get({@key, instance}, %{})

  defp overrides_of(pid, instance) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} ->
        case List.keyfind(dict, {@key, instance}, 0) do
          {_, overrides} when is_map(overrides) -> overrides
          _ -> %{}
        end

      nil -> %{}
    end
  end

  defp overrides_of(_, _), do: %{}
end
