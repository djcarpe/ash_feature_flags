defmodule AshFeatureFlags.Cache.PersistentTerm do
  @moduledoc """
  A node-local cache in `:persistent_term`: the fastest reads the BEAM offers
  (no copy, no lock, no process), at the price of very expensive writes.

      defmodule MyApp.Flags do
        use AshFeatureFlags, otp_app: :my_app
      end

      config :my_app, MyApp.Flags,
        store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
        cache: AshFeatureFlags.Cache.PersistentTerm,
        # entries only change when a flag changes, never because they expired
        ttl: :infinity

  ## The cost of writes

  Updating or erasing a persistent term triggers a **global garbage
  collection**: every process on the node is scanned for references to the old
  term (see the `:persistent_term` documentation). With many processes or big
  heaps this costs milliseconds of CPU on every scheduler. Each flag change
  (which deletes the cached flag, the flag list and the generation token) and
  each refill after a TTL expiry pays it.

  Use this adapter for flag sets that are read constantly and change rarely
  (a handful of changes a day), with `ttl: :infinity` so entries never expire
  on their own. For flags that change often, or with remote-evaluation stores
  (whose cache keys depend on the evaluation context, so they are written
  constantly), use `AshFeatureFlags.Cache.ETS`.

  Writing a value equal to the one already stored does not touch the term (no
  GC), and expired entries are ignored on read rather than erased, so reads
  never trigger a GC.

  Options: `:namespace` (defaults to the instance module) separates the
  entries of several instances; `clear/1` only removes entries of its own
  namespace.
  """

  @behaviour AshFeatureFlags.Cache

  @typedoc false
  @type state :: %{namespace: term()}

  @impl AshFeatureFlags.Cache
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    {:ok, %{namespace: Keyword.get(opts, :namespace, Keyword.get(opts, :instance, __MODULE__))}}
  end

  @impl AshFeatureFlags.Cache
  @spec get(state(), term()) :: {:ok, term()} | :miss
  def get(%{namespace: ns}, key) do
    case :persistent_term.get({__MODULE__, ns, key}, nil) do
      {:entry, value, :infinity} ->
        {:ok, value}

      {:entry, value, expires_at} ->
        if expires_at > System.monotonic_time(:millisecond), do: {:ok, value}, else: :miss

      nil ->
        :miss
    end
  end

  @impl AshFeatureFlags.Cache
  @spec put(state(), term(), term(), pos_integer() | :infinity) :: :ok
  def put(%{namespace: ns}, key, value, ttl) do
    # put/2 with a term equal to the stored one is a no-op (no global GC).
    :persistent_term.put({__MODULE__, ns, key}, {:entry, value, expires_at(ttl)})
  end

  @impl AshFeatureFlags.Cache
  @spec delete(state(), term()) :: :ok
  def delete(%{namespace: ns}, key) do
    _ = :persistent_term.erase({__MODULE__, ns, key})
    :ok
  end

  @impl AshFeatureFlags.Cache
  @spec clear(state()) :: :ok
  def clear(%{namespace: ns}) do
    for {{__MODULE__, ^ns, _} = term_key, _} <- :persistent_term.get() do
      :persistent_term.erase(term_key)
    end

    :ok
  end

  defp expires_at(:infinity), do: :infinity
  defp expires_at(ttl) when is_integer(ttl), do: System.monotonic_time(:millisecond) + ttl
end
