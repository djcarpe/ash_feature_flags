defmodule AshFeatureFlags.Store.Poller do
  @moduledoc """
  Brings provider-side changes into the app for stores that cannot push.

  Every `interval` milliseconds the poller calls its `fetch` function, which
  returns a snapshot of the provider (`%{flag_key => fingerprint}`), compares
  it with the previous snapshot and publishes one event per difference through
  `AshFeatureFlags.Instance.publish/2`:

    * a key that appeared -> `:created`
    * a key whose fingerprint changed -> `:updated`
    * a key that disappeared -> `:deleted`

  Publishing invalidates the instance cache (remote evaluations cached per
  context are dropped for every tenant), notifies local subscribers and
  broadcasts through the propagation adapters, exactly like an Ash write.
  The first successful fetch only records the baseline. A fetch that answers
  `:not_modified` (HTTP 304 to an `If-None-Match` request) keeps the snapshot.
  Failures are logged once per failure streak and never crash the poller.

  Provider stores start a poller from `children/2` when given `poll_interval:`:

      store: {AshFeatureFlags.Store.Ofrep,
              base_url: "https://flags.example.com",
              poll_interval: :timer.seconds(30)}

  Every node runs its own poller, so a change is detected on each node within
  one interval; the propagation adapters spread the first detection sooner.
  Subscribers may therefore see one event per node for a provider change;
  events only mean "this key may have changed", so handling them twice is
  harmless.

  You can also start one yourself, for any snapshot source:

      {AshFeatureFlags.Store.Poller,
       instance: MyApp.Flags,
       interval: 10_000,
       fetch: fn meta ->
         {:ok, flags} = MyApp.FlagSource.load()
         {:ok, Map.new(flags, &{&1.key, &1.updated_at}), meta}
       end}

  `poll_now/1` triggers an immediate poll of every poller of an instance.

  Telemetry: `[:ash_feature_flags, :poller, :poll]` with measurements
  `%{changes: n}` and metadata `%{instance: instance, source: source, result: :ok | :not_modified | :error}`.
  """

  use GenServer
  require Logger

  alias AshFeatureFlags.{Evaluation, Event, Instance}

  @typedoc "Opaque state the fetch function threads between polls (e.g. the last ETag)."
  @type meta :: map()

  @typedoc """
  Fetches a snapshot. Returns `{:ok, %{key => fingerprint}, meta}`,
  `{:not_modified, meta}` or `{:error, reason, meta}`.
  """
  @type fetch ::
          (meta() ->
             {:ok, %{String.t() => term()}, meta()}
             | {:not_modified, meta()}
             | {:error, term(), meta()})

  @schema [
    instance: [type: :atom, required: true, doc: "The instance to publish to."],
    interval: [type: :pos_integer, required: true, doc: "Milliseconds between polls."],
    fetch: [type: {:fun, 1}, required: true, doc: "The snapshot function, see `t:fetch/0`."],
    source: [type: :atom, default: :poller, doc: "Label used in logs and telemetry."],
    tenant: [type: :any, default: nil, doc: "Tenant put on published events."],
    initial_delay: [
      type: :non_neg_integer,
      default: 0,
      doc: "Delay before the first (baseline) poll."
    ]
  ]

  @doc false
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.get(opts, :source, :poller), System.unique_integer([:positive])},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent
    }
  end

  @doc """
  Starts a poller. Options:

  #{Spark.Options.docs(@schema)}
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = Spark.Options.validate!(opts, @schema)
    GenServer.start_link(__MODULE__, Map.new(opts))
  end

  @doc """
  Polls every poller of `instance` now and waits for them to finish.
  Returns the number of pollers that ran.
  """
  @spec poll_now(module(), timeout()) :: non_neg_integer()
  def poll_now(instance, timeout \\ 15_000) do
    pids =
      for {pid, _} <- Registry.lookup(AshFeatureFlags.Registry, {instance, __MODULE__}), do: pid

    Enum.each(pids, &GenServer.call(&1, :poll, timeout))
    length(pids)
  end

  @doc """
  Fingerprints remote evaluations: each key maps to a hash of the parts that
  a provider-side change affects (value, variant, error and the provider's flag
  version when it reports one).
  """
  @spec fingerprints(%{String.t() => Evaluation.t()}) :: %{String.t() => binary()}
  def fingerprints(evaluations) do
    Map.new(evaluations, fn {key, %Evaluation{} = e} ->
      {key, fingerprint({e.value, e.variant, e.error, e.version})}
    end)
  end

  @doc "A stable hash of any term."
  @spec fingerprint(term()) :: binary()
  def fingerprint(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic])) |> binary_part(0, 16)
  end

  @doc """
  Computes the events that turn snapshot `old` into `new`, as
  `[{type, key}]` sorted by key.
  """
  @spec diff(%{String.t() => term()}, %{String.t() => term()}) :: [
          {:created | :updated | :deleted, String.t()}
        ]
  def diff(old, new) do
    created_or_updated =
      for {key, fp} <- new, Map.get(old, key) != fp do
        {if(Map.has_key?(old, key), do: :updated, else: :created), key}
      end

    deleted = for {key, _} <- old, not Map.has_key?(new, key), do: {:deleted, key}
    Enum.sort_by(created_or_updated ++ deleted, &elem(&1, 1))
  end

  # -- server ------------------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok, _} =
      Registry.register(AshFeatureFlags.Registry, {opts.instance, __MODULE__}, opts.source)

    state = Map.merge(opts, %{snapshot: nil, meta: %{}, failing?: false, timer: nil, tick: nil})
    {:ok, schedule(state, opts.initial_delay)}
  end

  # Each scheduled tick carries a fresh reference; a tick that was already in
  # the mailbox when a manual poll rescheduled is stale and ignored.
  @impl true
  def handle_info({:tick, ref}, %{tick: ref} = state) do
    {:noreply, state |> poll() |> schedule()}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:poll, _from, state) do
    {:reply, :ok, state |> poll() |> schedule()}
  end

  defp schedule(state, delay \\ nil) do
    if state.timer, do: Process.cancel_timer(state.timer)
    ref = make_ref()
    %{state | tick: ref, timer: Process.send_after(self(), {:tick, ref}, delay || state.interval)}
  end

  defp poll(state) do
    {result, state, changes} =
      try do
        case state.fetch.(state.meta) do
          {:ok, snapshot, meta} when is_map(snapshot) ->
            changes = if state.snapshot, do: diff(state.snapshot, snapshot), else: []
            publish(state, changes)

            if state.failing?,
              do:
                Logger.info(
                  "[ash_feature_flags] #{inspect(state.instance)} #{state.source} poll recovered"
                )

            {:ok, %{state | snapshot: snapshot, meta: meta || %{}, failing?: false},
             length(changes)}

          {:not_modified, meta} ->
            {:not_modified, %{state | meta: meta || %{}, failing?: false}, 0}

          {:error, reason, meta} ->
            {:error, failed(state, reason) |> Map.put(:meta, meta || state.meta), 0}

          other ->
            {:error, failed(state, {:unexpected_fetch_result, other}), 0}
        end
      catch
        kind, reason -> {:error, failed(state, {kind, reason}), 0}
      end

    :telemetry.execute([:ash_feature_flags, :poller, :poll], %{changes: changes}, %{
      instance: state.instance,
      source: state.source,
      result: result
    })

    state
  end

  defp failed(%{failing?: true} = state, _reason), do: state

  defp failed(state, reason) do
    message =
      case reason do
        %{__exception__: true} = e -> Exception.message(e)
        other -> inspect(other)
      end

    Logger.warning(
      "[ash_feature_flags] #{inspect(state.instance)} #{state.source} poll failed: #{message}"
    )

    %{state | failing?: true}
  end

  defp publish(_state, []), do: :ok

  defp publish(state, changes) do
    for {type, key} <- changes do
      Instance.publish(
        state.instance,
        Event.new(state.instance, type, key: key, tenant: state.tenant)
      )
    end

    :ok
  end
end
