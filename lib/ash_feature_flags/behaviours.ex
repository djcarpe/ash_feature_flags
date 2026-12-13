defmodule AshFeatureFlags.Store do
  @moduledoc """
  Where flags come from.

  Stores with `:local_evaluation` return flag definitions (`fetch_flag/3`,
  `list_flags/2`) and the library evaluates them. Stores with
  `:remote_evaluation` (most hosted providers) evaluate on the provider and
  return results through `evaluate_all/2`.

  `init/1` receives the configured options plus `:instance` (the instance
  module). Its state is kept in `:persistent_term`, so it must be cheap to copy
  and must not change after start; processes the store needs are returned from
  `children/2`.

  Stores whose results depend on read authorization must advertise
  `:actor_authorization`. The instance then bypasses result cache reads and
  writes for definitions, missing flags, lists and remote evaluations, so each
  request reaches the store's authorization checks. Actor identity alone is
  not a safe cache key: permissions can change without changing the actor or
  publishing a flag event. Composite stores must propagate this capability
  from every child, including nested composites.

  Stores without this capability retain the normal cache behavior. Such
  stores must return authorization-independent definitions; remote evaluation
  results may depend on the context and use the separate context-keyed cache.
  """

  alias AshFeatureFlags.{Context, Evaluation, Flag}

  @type state :: term()
  @type capability ::
          :list | :write | :local_evaluation | :remote_evaluation | :watch | :actor_authorization

  @callback init(keyword()) :: {:ok, state()} | {:error, term()}
  @callback capabilities(state()) :: [capability()]
  @callback fetch_flag(state(), String.t(), Context.t()) ::
              {:ok, Flag.t()} | {:error, :not_found | term()}
  @callback list_flags(state(), Context.t()) :: {:ok, [Flag.t()]} | {:error, term()}
  @callback evaluate_all(state(), Context.t()) ::
              {:ok, %{String.t() => Evaluation.t()}} | {:error, term()}
  @callback put_flag(state(), map(), keyword()) :: {:ok, Flag.t()} | {:error, term()}
  @callback delete_flag(state(), String.t(), keyword()) :: :ok | {:error, term()}
  @callback children(state(), instance :: module()) :: [
              Supervisor.child_spec() | {module(), term()} | module()
            ]

  @optional_callbacks fetch_flag: 3, evaluate_all: 2, put_flag: 3, delete_flag: 3, children: 2

  @doc false
  def normalize({mod, opts}) when is_atom(mod) and is_list(opts), do: {mod, opts}
  def normalize(mod) when is_atom(mod), do: {mod, []}
end

defmodule AshFeatureFlags.Cache do
  @moduledoc """
  A key-value cache for flag definitions and remote evaluations.

  Keys are Erlang terms (tuples); adapters that talk to external stores encode
  them. Values are arbitrary terms. `ttl` is milliseconds or `:infinity`.
  """

  @type state :: term()
  @callback init(keyword()) :: {:ok, state()} | {:error, term()}
  @callback children(state()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  @callback get(state(), key :: term()) :: {:ok, term()} | :miss
  @callback put(state(), key :: term(), value :: term(), ttl :: pos_integer() | :infinity) :: :ok
  @callback delete(state(), key :: term()) :: :ok
  @callback clear(state()) :: :ok

  @optional_callbacks children: 1

  @doc false
  def normalize(nil), do: {AshFeatureFlags.Cache.None, []}
  def normalize(false), do: {AshFeatureFlags.Cache.None, []}
  def normalize({mod, opts}) when is_atom(mod) and is_list(opts), do: {mod, opts}
  def normalize(mod) when is_atom(mod), do: {mod, []}

  @doc false
  def children(mod, state) do
    if function_exported?(mod, :children, 1), do: mod.children(state), else: []
  end

  @doc """
  Encodes a cache key as a stable string, for adapters backed by external stores.
  """
  def encode_key(key) do
    key
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> binary_part(0, 18)
    |> Base.url_encode64(padding: false)
  end
end

defmodule AshFeatureFlags.Propagation do
  @moduledoc """
  Delivers flag change events to other nodes, clusters or clients.

  An adapter is started under the instance supervisor (`child_spec/1` receives
  the adapter options plus `:instance`). When the instance publishes an event
  it calls `broadcast/2` with the adapter's options; when the adapter receives
  an event from elsewhere it must call `AshFeatureFlags.Instance.receive_remote/2`.
  """

  @callback child_spec(keyword()) :: Supervisor.child_spec() | :ignore
  @callback broadcast(opts :: keyword(), AshFeatureFlags.Event.t()) :: :ok | {:error, term()}

  @doc false
  def normalize({mod, opts}) when is_atom(mod) and is_list(opts), do: {mod, opts}
  def normalize(mod) when is_atom(mod), do: {mod, []}

  @doc false
  # Events travel between nodes and clusters as binaries. Flags are plain data,
  # so the external term format is safe to decode with `:safe`.
  # Atoms that may not exist on the receiving side (node names, the instance
  # module in another release) travel as strings.
  def encode(%AshFeatureFlags.Event{} = event) do
    :erlang.term_to_binary(%{
      "id" => event.id,
      "instance" => inspect(event.instance),
      "type" => Atom.to_string(event.type),
      "key" => event.key,
      "version" => event.version,
      "flag" => event.flag && AshFeatureFlags.Flag.to_map(event.flag),
      "tenant" => event.tenant,
      "origin" => to_string(event.origin),
      "at" => event.at && DateTime.to_unix(event.at, :microsecond)
    })
  end

  @doc false
  def decode(binary, instance) do
    with %{"id" => id, "type" => type} = map <- :erlang.binary_to_term(binary, [:safe]),
         {:ok, type} <- event_type(type) do
      {:ok,
       %AshFeatureFlags.Event{
         id: id,
         instance: instance,
         type: type,
         key: map["key"],
         version: map["version"],
         flag: map["flag"] && AshFeatureFlags.Flag.new(map["flag"]),
         tenant: map["tenant"],
         origin: map["origin"],
         at: map["at"] && DateTime.from_unix!(map["at"], :microsecond)
       }}
    else
      _ -> {:error, :invalid_event}
    end
  rescue
    ArgumentError -> {:error, :invalid_event}
  end

  defp event_type(type) when type in ~w(created updated deleted refreshed),
    do: {:ok, String.to_existing_atom(type)}

  defp event_type(_), do: :error
end
