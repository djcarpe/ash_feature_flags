if Code.ensure_loaded?(Redix) do
  defmodule AshFeatureFlags.Cache.Redis.Options do
    @moduledoc false
    # Connection options shared by the Redis/Valkey cache and Redis propagation.

    @connection [
      url: [
        type: :string,
        doc:
          "Connection URL, `redis://[user:password@]host[:port][/database]`. `rediss://`, " <>
            "`valkey://` and `valkeys://` work too. Discrete options below override parts of it."
      ],
      host: [type: :string, doc: "Host (default `\"localhost\"` when no `:url`)."],
      port: [type: :pos_integer, doc: "Port (default 6379 when no `:url`)."],
      username: [type: :string, doc: "ACL user name (Redis 6+)."],
      password: [
        type: :any,
        doc: "Password, or a `{module, function, args}` tuple Redix calls on each connection."
      ],
      database: [type: :non_neg_integer, doc: "Database number to `SELECT`."],
      ssl: [type: :boolean, doc: "Connect with TLS."],
      socket_opts: [
        type: :keyword_list,
        doc: "Extra `:gen_tcp`/`:ssl` options, e.g. TLS verification options."
      ],
      timeout: [type: :pos_integer, default: 5_000, doc: "Command timeout in milliseconds."],
      redix_opts: [
        type: :keyword_list,
        default: [],
        doc: "Any other `Redix.start_link/1` options (backoff, ...)."
      ],
      name: [
        type: :atom,
        doc: "Base name of the connection processes. Defaults to one derived from the instance."
      ]
    ]

    @cache [
      pool_size: [type: :pos_integer, default: 4, doc: "Number of Redix connections."],
      prefix: [type: :string, doc: "Key prefix. Defaults to `\"ash_feature_flags:<Instance>\"`."],
      instance: [type: :atom, doc: "The instance (set by the library)."]
    ]

    def schema, do: @connection ++ @cache
    def connection_schema, do: @connection

    def validate(opts, schema \\ schema()), do: Spark.Options.validate(opts, schema)

    @doc false
    def redix_start_options(opts) do
      explicit =
        Keyword.take(opts, [:host, :port, :username, :password, :database, :ssl, :socket_opts])

      base =
        case opts[:url] do
          nil -> [host: "localhost", port: 6379]
          url -> url |> normalize_url() |> Redix.URI.to_start_options()
        end

      base
      |> Keyword.merge(explicit)
      |> Keyword.merge(opts[:redix_opts] || [])
    end

    defp normalize_url("valkeys://" <> rest), do: "rediss://" <> rest
    defp normalize_url(url), do: url
  end

  defmodule AshFeatureFlags.Cache.Redis do
    @moduledoc """
    A cache shared by every node, stored in Redis (or any server that speaks
    RESP: Valkey, KeyDB, Dragonfly; see `AshFeatureFlags.Cache.Valkey`).

        config :my_app, MyApp.Flags,
          store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
          cache: {AshFeatureFlags.Cache.Redis, url: "redis://localhost:6379/0", pool_size: 4}

        # or with discrete options
        cache: {AshFeatureFlags.Cache.Redis,
                host: "redis.internal", port: 6379, password: System.fetch_env!("REDIS_PASSWORD"),
                database: 2, ssl: true, prefix: "myapp:flags"}

    Usually it sits behind a node-local cache in `AshFeatureFlags.Cache.Tiered`,
    so most reads never leave the node.

    ## How data is stored

      * Keys are `"<prefix>:<hash>"`, where the hash comes from
        `AshFeatureFlags.Cache.encode_key/1` (stable across nodes and releases).
        The prefix defaults to `"ash_feature_flags:<Instance>"`, so several
        instances (or applications) can share a database.
      * Values are `:erlang.term_to_binary/1` and are decoded with
        `:erlang.binary_to_term(binary, [:safe])`, so a value can never create
        atoms on the reading node; a value that cannot be decoded safely is a miss.
      * TTLs use `SET ... PX <ms>`; `:infinity` stores without expiry.
      * `clear/1` walks the keys with `SCAN ... MATCH <prefix>:*` and removes
        them with `UNLINK`, so it only ever touches this cache's keys (never
        `FLUSHDB`).

    ## Failures

    The cache never raises into evaluation. When Redis is unreachable or
    answers with an error, `get/2` returns `:miss` (so evaluation falls back to
    the store) and writes return `:ok`. Every failure emits
    `[:ash_feature_flags, :cache, :error]` telemetry (`%{count: 1}`, metadata
    `instance`, `adapter`, `operation`, `reason`); a warning is logged once per
    outage, not once per call. Connections reconnect in the background with
    Redix's backoff.

    ## Options

    #{Spark.Options.docs(Keyword.delete(AshFeatureFlags.Cache.Redis.Options.schema(), :instance))}
    """

    @behaviour AshFeatureFlags.Cache

    alias AshFeatureFlags.Cache.Errors
    alias AshFeatureFlags.Cache.Redis.Options

    @typedoc false
    @type state :: %{
            adapter: module(),
            instance: module() | nil,
            prefix: String.t(),
            conns: tuple(),
            name: atom(),
            start_opts: keyword(),
            timeout: pos_integer(),
            errors: Errors.t()
          }

    @impl AshFeatureFlags.Cache
    @spec init(keyword()) :: {:ok, state()} | {:error, term()}
    def init(opts), do: init(__MODULE__, opts, [])

    @doc false
    # Shared with `AshFeatureFlags.Cache.Valkey`: `adapter` names the module in
    # telemetry and logs, `defaults` are merged under the user's options.
    def init(adapter, opts, defaults) do
      instance = Keyword.get(opts, :instance)
      opts = Keyword.merge(defaults, opts)

      with {:ok, opts} <- Options.validate(opts) do
        name =
          opts[:name] ||
            Module.concat(instance || adapter, Macro.camelize("#{short(adapter)}_cache"))

        prefix = opts[:prefix] || "ash_feature_flags:#{inspect(instance || adapter)}"
        conns = for i <- 1..opts[:pool_size], do: :"#{name}.#{i}"

        {:ok,
         %{
           adapter: adapter,
           instance: instance,
           prefix: prefix,
           name: name,
           conns: List.to_tuple(conns),
           start_opts: Options.redix_start_options(opts),
           timeout: opts[:timeout],
           errors: Errors.new(adapter, instance)
         }}
      end
    end

    defp short(adapter), do: adapter |> Module.split() |> List.last()

    @impl AshFeatureFlags.Cache
    @spec children(state()) :: [Supervisor.child_spec()]
    def children(state) do
      conns =
        for conn <- Tuple.to_list(state.conns) do
          Supervisor.child_spec({Redix, Keyword.put(state.start_opts, :name, conn)}, id: conn)
        end

      [
        %{
          id: {__MODULE__, state.name},
          type: :supervisor,
          start: {Supervisor, :start_link, [conns, [strategy: :one_for_one]]}
        }
      ]
    end

    @impl AshFeatureFlags.Cache
    @spec get(state(), term()) :: {:ok, term()} | :miss
    def get(state, key) do
      case command(state, :get, ["GET", redis_key(state, key)]) do
        {:ok, binary} when is_binary(binary) -> decode(binary)
        _ -> :miss
      end
    end

    @impl AshFeatureFlags.Cache
    @spec put(state(), term(), term(), pos_integer() | :infinity) :: :ok
    def put(state, key, value, ttl) do
      cmd = ["SET", redis_key(state, key), :erlang.term_to_binary(value)]
      cmd = if ttl == :infinity, do: cmd, else: cmd ++ ["PX", Integer.to_string(ttl)]
      _ = command(state, :put, cmd)
      :ok
    end

    @impl AshFeatureFlags.Cache
    @spec delete(state(), term()) :: :ok
    def delete(state, key) do
      _ = command(state, :delete, ["UNLINK", redis_key(state, key)])
      :ok
    end

    @impl AshFeatureFlags.Cache
    @spec clear(state()) :: :ok
    def clear(state) do
      conn = pick(state)
      pattern = escape_glob(state.prefix) <> ":*"
      scan(state, conn, "0", pattern)
    end

    defp scan(state, conn, cursor, pattern) do
      case command(state, conn, :clear, ["SCAN", cursor, "MATCH", pattern, "COUNT", "500"]) do
        {:ok, [next, keys]} ->
          unless keys == [], do: command(state, conn, :clear, ["UNLINK" | keys])
          if next == "0", do: :ok, else: scan(state, conn, next, pattern)

        _ ->
          :ok
      end
    end

    @doc "Returns the Redis key used for a cache key (useful for debugging with `redis-cli`)."
    @spec redis_key(state(), term()) :: String.t()
    def redis_key(%{prefix: prefix}, key),
      do: prefix <> ":" <> AshFeatureFlags.Cache.encode_key(key)

    defp decode(binary) do
      {:ok, :erlang.binary_to_term(binary, [:safe])}
    rescue
      ArgumentError -> :miss
    end

    defp command(state, operation, cmd), do: command(state, pick(state), operation, cmd)

    defp command(state, conn, operation, cmd) do
      case Redix.command(conn, cmd, timeout: state.timeout) do
        {:ok, _} = ok ->
          Errors.succeeded(state.errors)
          ok

        {:error, reason} ->
          Errors.failed(state.errors, operation, reason)
          :error
      end
    catch
      :exit, reason ->
        Errors.failed(state.errors, operation, {:exit, reason})
        :error
    end

    defp pick(%{conns: conns}) do
      elem(conns, rem(:erlang.system_info(:scheduler_id), tuple_size(conns)))
    end

    defp escape_glob(prefix), do: String.replace(prefix, ~r/[\\*?\[\]]/, "\\\\\\0")
  end
end
