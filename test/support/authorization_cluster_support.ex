defmodule AshFeatureFlags.Test.Authorization.BlockingAshStore do
  @moduledoc false
  # Perform the actual Ash read, then let the test choose when it completes.
  # This makes positive/negative cache-fill races reproducible without sleeps.
  @behaviour AshFeatureFlags.Store

  alias AshFeatureFlags.Store.Ash, as: AshStore

  @impl true
  def init(opts) do
    with {:ok, store} <- AshStore.init(opts) do
      {:ok, %{store: store, observer: Keyword.fetch!(opts, :observer)}}
    end
  end

  @impl true
  def capabilities(state), do: AshStore.capabilities(state.store)

  @impl true
  def children(state, instance), do: AshStore.children(state.store, instance)

  @impl true
  def fetch_flag(state, key, ctx) do
    result = AshStore.fetch_flag(state.store, key, ctx)
    await_release(state, :fetch, ctx)
    result
  end

  @impl true
  def list_flags(state, ctx) do
    result = AshStore.list_flags(state.store, ctx)
    await_release(state, :list, ctx)
    result
  end

  @impl true
  def put_flag(state, attrs, opts), do: AshStore.put_flag(state.store, attrs, opts)

  @impl true
  def delete_flag(state, key, opts), do: AshStore.delete_flag(state.store, key, opts)

  defp await_release(state, operation, ctx) do
    if ctx.attributes["barrier"] do
      ref = make_ref()
      send(state.observer, {:authorized_store_read, self(), ref, operation, ctx.actor.id})

      receive do
        {:release_authorized_read, ^ref} -> :ok
      after
        10_000 -> raise "test did not release authorized store read"
      end
    end
  end
end

for name <- ~w(ConcurrentFlags IndependentFlags DistributedFlags DistributedBlockingFlags) do
  defmodule Module.concat(AshFeatureFlags.Test.Authorization, name) do
    @moduledoc false
    use AshFeatureFlags
  end
end
