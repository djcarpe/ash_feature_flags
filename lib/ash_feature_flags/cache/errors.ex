defmodule AshFeatureFlags.Cache.Errors do
  @moduledoc false
  # Shared failure reporting for cache and propagation adapters that talk to
  # something that can be down (Redis, Valkey, a remote Nebulex cache).
  #
  # Every failure emits a telemetry event. The warning is logged once per
  # outage: the first failure after a success logs, the following ones stay
  # quiet until an operation succeeds again (which logs a recovery notice).
  # The "currently failing" bit lives in an `:atomics` ref created at init and
  # kept in the adapter state, so checking it costs no process call.

  require Logger

  @type t :: %{
          ref: :atomics.atomics_ref(),
          adapter: module(),
          instance: module() | nil,
          event: [atom()]
        }

  @doc false
  @spec new(module(), module() | nil, [atom()]) :: t()
  def new(adapter, instance, event \\ [:ash_feature_flags, :cache, :error]) do
    %{ref: :atomics.new(1, signed: false), adapter: adapter, instance: instance, event: event}
  end

  @doc false
  @spec failed(t(), atom(), term()) :: :ok
  def failed(%{ref: ref} = errors, operation, reason) do
    :telemetry.execute(errors.event, %{count: 1}, %{
      instance: errors.instance,
      adapter: errors.adapter,
      operation: operation,
      reason: reason
    })

    if :atomics.compare_exchange(ref, 1, 0, 1) == :ok do
      Logger.warning(
        "[ash_feature_flags] #{inspect(errors.adapter)} for #{inspect(errors.instance)} is failing " <>
          "(#{operation}: #{format(reason)}); evaluation continues without it. " <>
          "Further failures are reported through telemetry #{inspect(errors.event)} until it recovers."
      )
    end

    :ok
  end

  @doc false
  @spec succeeded(t()) :: :ok
  def succeeded(%{ref: ref} = errors) do
    if :atomics.get(ref, 1) == 1 and :atomics.compare_exchange(ref, 1, 1, 0) == :ok do
      Logger.info(
        "[ash_feature_flags] #{inspect(errors.adapter)} for #{inspect(errors.instance)} recovered"
      )
    end

    :ok
  end

  defp format(%{__exception__: true} = e), do: Exception.message(e)
  defp format(other), do: inspect(other)
end
