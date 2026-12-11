defmodule AshFeatureFlags.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry,
       keys: :duplicate, name: AshFeatureFlags.Registry, partitions: System.schedulers_online()}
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

      AshFeatureFlags.Subscribers.subscribe(MyApp.Flags, ["new_checkout"])
  """

  alias AshFeatureFlags.Event

  @doc """
  Subscribes the caller to `:all` events of `instance` or to the given keys.
  Subscribing again (or to overlapping keys) never delivers an event twice.
  """
  @spec subscribe(module(), :all | [String.t() | atom()] | String.t() | atom()) :: :ok
  def subscribe(instance, :all), do: register(instance, :all)

  def subscribe(instance, keys) when is_list(keys) do
    Enum.each(keys, &register(instance, {:key, to_string(&1)}))
    register(instance, :refreshed)
  end

  def subscribe(instance, key), do: subscribe(instance, [key])

  defp register(instance, what) do
    key = {instance, what}

    unless key in Registry.keys(AshFeatureFlags.Registry, self()) do
      {:ok, _} = Registry.register(AshFeatureFlags.Registry, key, nil)
    end

    :ok
  end

  @doc "Removes every subscription of the caller to `instance`."
  @spec unsubscribe(module()) :: :ok
  def unsubscribe(instance) do
    for key <- Registry.keys(AshFeatureFlags.Registry, self()),
        match?({^instance, _}, key) do
      Registry.unregister(AshFeatureFlags.Registry, key)
    end

    :ok
  end

  @doc """
  Sends `{:ash_feature_flags, instance, event}` once to every process
  subscribed to all events, to the event's key, or (for `:refreshed`) to any key.
  """
  @spec dispatch(module(), Event.t()) :: :ok
  def dispatch(instance, %Event{} = event) do
    message = {:ash_feature_flags, instance, event}

    specific =
      case event do
        %Event{type: :refreshed} -> [{instance, :refreshed}]
        %Event{key: key} when is_binary(key) -> [{instance, {:key, key}}]
        _ -> []
      end

    # a process subscribed to :all and to the key gets the event once
    [{instance, :all} | specific]
    |> Enum.flat_map(&Registry.lookup(AshFeatureFlags.Registry, &1))
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.each(&send(&1, message))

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
  @spec override(module(), String.t() | atom(), term()) :: :ok
  def override(instance, key, value) do
    :persistent_term.put({@key, :enabled}, true)
    overrides = Process.get({@key, instance}, %{})
    Process.put({@key, instance}, Map.put(overrides, to_string(key), value))
    :ok
  end

  @doc "Removes overrides for the current process (all of them, or one key)."
  @spec clear(module()) :: :ok
  def clear(instance) do
    Process.delete({@key, instance})
    :ok
  end

  @spec clear(module(), String.t() | atom()) :: :ok
  def clear(instance, key) do
    Process.put({@key, instance}, Map.delete(Process.get({@key, instance}, %{}), to_string(key)))
    :ok
  end

  @doc "Runs `fun` with the given overrides and restores the previous ones afterwards."
  @spec with_flags(module(), Enumerable.t(), (-> result)) :: result when result: term()
  def with_flags(instance, flags, fun) do
    previous = Process.get({@key, instance})
    Enum.each(flags, fn {k, v} -> override(instance, k, v) end)

    try do
      fun.()
    after
      if previous,
        do: Process.put({@key, instance}, previous),
        else: Process.delete({@key, instance})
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

      nil ->
        %{}
    end
  end

  defp overrides_of(_, _), do: %{}
end
