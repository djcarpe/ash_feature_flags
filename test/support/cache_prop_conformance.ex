defmodule AshFeatureFlags.CacheProp.Conformance do
  @moduledoc """
  Shared conformance tests for `AshFeatureFlags.Cache` adapters.

      defmodule MyAdapterConformanceTest do
        use AshFeatureFlags.CacheProp.Conformance, stores?: true, down?: true

        # how to configure the adapter (the instance option is added for you)
        def cache_spec(_context), do: {MyAdapter, url: "redis://localhost:6379/1"}

        # only with down?: true: the adapter pointed at a server that is not there
        def down_spec(_context), do: {MyAdapter, port: AshFeatureFlags.CacheProp.Conformance.closed_port()}
      end

  Options of `use`:

    * `:stores?` (default `true`) - false for adapters that store nothing
      (`AshFeatureFlags.Cache.None`): the suite then checks that every
      operation succeeds and every read misses.
    * `:down?` (default `false`) - run the "backend unreachable" tests with
      `down_spec/1`.

  Each test gets `context.cache` (`{module, state}`) for a freshly started,
  empty cache owned by a unique instance name, and `context.start_cache`, a
  function that starts another one (a second instance) from a spec.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  alias AshFeatureFlags.Cache

  defmacro __using__(opts) do
    stores? = Keyword.get(opts, :stores?, true)
    down? = Keyword.get(opts, :down?, false)

    quote location: :keep do
      use ExUnit.Case, async: false

      import AshFeatureFlags.CacheProp.Conformance, only: [cget: 2, cput: 4, cdel: 2, cclear: 1]

      alias AshFeatureFlags.CacheProp.Conformance

      setup context do
        start = fn spec -> Conformance.start_cache(spec) end
        %{cache: start.(__MODULE__.cache_spec(context)), start_cache: start}
      end

      test "every operation returns the documented shape", %{cache: cache} do
        assert cget(cache, {:flag, nil, "missing"}) == :miss
        assert cput(cache, {:flag, nil, "a"}, 1, 60_000) == :ok
        assert cput(cache, {:flag, nil, "b"}, 2, :infinity) == :ok
        assert cdel(cache, {:flag, nil, "a"}) == :ok
        assert cdel(cache, {:flag, nil, "never-there"}) == :ok
        assert cclear(cache) == :ok
      end

      if unquote(stores?) do
        test "put then get returns the value, put overwrites", %{cache: cache} do
          key = {:flag, nil, "new_checkout"}
          flag = AshFeatureFlags.Flag.new(key: "new_checkout", enabled: true, version: 3)

          :ok = cput(cache, key, flag, 60_000)
          assert cget(cache, key) == {:ok, flag}

          :ok = cput(cache, key, %{flag | version: 4}, 60_000)
          assert {:ok, %AshFeatureFlags.Flag{version: 4}} = cget(cache, key)
        end

        test "stores every kind of value the instance caches, nil and false included", %{
          cache: cache
        } do
          values = [
            :not_found,
            nil,
            false,
            0,
            "string",
            [AshFeatureFlags.Flag.new(key: "a"), AshFeatureFlags.Flag.new(key: "b")],
            %{
              "a" => %AshFeatureFlags.Evaluation{
                key: "a",
                value: true,
                variant: "on",
                reason: :static
              }
            },
            {:tuple, 1.5, <<1, 2, 3>>}
          ]

          for {value, i} <- Enum.with_index(values) do
            :ok = cput(cache, {:value, i}, value, 60_000)
          end

          for {value, i} <- Enum.with_index(values) do
            assert cget(cache, {:value, i}) == {:ok, value}
          end
        end

        test "delete removes only that key", %{cache: cache} do
          :ok = cput(cache, {:flag, nil, "a"}, 1, 60_000)
          :ok = cput(cache, {:flag, nil, "b"}, 2, 60_000)
          :ok = cdel(cache, {:flag, nil, "a"})

          assert cget(cache, {:flag, nil, "a"}) == :miss
          assert cget(cache, {:flag, nil, "b"}) == {:ok, 2}
        end

        test "clear removes every entry", %{cache: cache} do
          for i <- 1..50, do: :ok = cput(cache, {:flag, nil, "k#{i}"}, i, 60_000)
          :ok = cput(cache, {:generation, nil}, 123, :infinity)
          :ok = cclear(cache)

          for i <- 1..50, do: assert(cget(cache, {:flag, nil, "k#{i}"}) == :miss)
          assert cget(cache, {:generation, nil}) == :miss
        end

        test "clear only removes the entries of its own instance", %{
          cache: cache,
          start_cache: start
        } do
          other = start.(__MODULE__.cache_spec(%{}))
          :ok = cput(cache, {:flag, nil, "a"}, :mine, 60_000)
          :ok = cput(other, {:flag, nil, "a"}, :theirs, 60_000)

          :ok = cclear(cache)

          assert cget(cache, {:flag, nil, "a"}) == :miss
          assert cget(other, {:flag, nil, "a"}) == {:ok, :theirs}
        end

        test "entries expire after their ttl; :infinity entries do not", %{cache: cache} do
          :ok = cput(cache, {:flag, nil, "short"}, :short, 150)
          :ok = cput(cache, {:flag, nil, "forever"}, :forever, :infinity)
          :ok = cput(cache, {:flag, nil, "long"}, :long, 60_000)
          assert cget(cache, {:flag, nil, "short"}) == {:ok, :short}

          # the passage of time is what is under test here
          Process.sleep(300)

          assert cget(cache, {:flag, nil, "short"}) == :miss
          assert cget(cache, {:flag, nil, "forever"}) == {:ok, :forever}
          assert cget(cache, {:flag, nil, "long"}) == {:ok, :long}
        end

        test "a put replaces an entry's ttl", %{cache: cache} do
          :ok = cput(cache, {:flag, nil, "x"}, 1, 150)
          :ok = cput(cache, {:flag, nil, "x"}, 2, :infinity)
          Process.sleep(300)
          assert cget(cache, {:flag, nil, "x"}) == {:ok, 2}
        end

        test "large values round-trip", %{cache: cache} do
          blob = :crypto.strong_rand_bytes(2_000_000)

          flags =
            for i <- 1..3_000 do
              AshFeatureFlags.Flag.new(
                key: "flag_#{i}",
                enabled: rem(i, 2) == 0,
                kind: :string,
                variants: %{"a" => "alpha #{i}", "b" => "beta"},
                default_variant: "a",
                off_variant: "b",
                tags: ["t#{rem(i, 7)}"],
                metadata: %{"owner" => "team-#{rem(i, 13)}"}
              )
            end

          :ok = cput(cache, {:blob}, blob, 60_000)
          :ok = cput(cache, {:flags, nil}, flags, 60_000)

          assert cget(cache, {:blob}) == {:ok, blob}
          assert cget(cache, {:flags, nil}) == {:ok, flags}
        end

        test "tuple keys with tenants are distinct", %{cache: cache} do
          keys = [
            {:flag, nil, "x"},
            {:flag, "tenant-a", "x"},
            {:flag, "tenant-b", "x"},
            {:flag, 42, "x"},
            {:flag, %{org_id: 7}, "x"},
            {:flags, nil},
            {:flags, "tenant-a"},
            {:generation, "tenant-a"},
            {:evaluations, "tenant-a", 99, <<1, 2, 3, 4>>}
          ]

          for key <- keys, do: :ok = cput(cache, key, {:value_for, key}, 60_000)
          for key <- keys, do: assert(cget(cache, key) == {:ok, {:value_for, key}})

          :ok = cdel(cache, {:flag, "tenant-a", "x"})
          assert cget(cache, {:flag, "tenant-a", "x"}) == :miss

          for key <- keys -- [{:flag, "tenant-a", "x"}] do
            assert cget(cache, key) == {:ok, {:value_for, key}}
          end
        end

        test "concurrent readers and writers (smoke test)", %{cache: cache} do
          keys = for i <- 1..20, do: {:flag, "t#{rem(i, 3)}", "k#{i}"}

          1..32
          |> Task.async_stream(
            fn worker ->
              :rand.seed(:exsss, {worker, 1, 2})

              for _ <- 1..100 do
                key = Enum.random(keys)

                case :rand.uniform(3) do
                  1 ->
                    :ok = cput(cache, key, {key, worker}, 60_000)

                  2 ->
                    case cget(cache, key) do
                      :miss -> :ok
                      {:ok, {^key, w}} when is_integer(w) -> :ok
                    end

                  3 ->
                    :ok = cdel(cache, key)
                end
              end
            end,
            max_concurrency: 32,
            timeout: 30_000
          )
          |> Enum.each(fn result -> assert {:ok, _} = result end)

          for key <- keys, do: :ok = cput(cache, key, {key, :final}, 60_000)
          for key <- keys, do: assert(cget(cache, key) == {:ok, {key, :final}})
        end
      else
        test "never stores anything", %{cache: cache} do
          :ok = cput(cache, {:flag, nil, "a"}, 1, :infinity)
          assert cget(cache, {:flag, nil, "a"}) == :miss
        end
      end

      if unquote(down?) do
        describe "when the backend is unreachable" do
          setup context do
            ref = make_ref()
            test_pid = self()

            :telemetry.attach(
              {__MODULE__, ref},
              [:ash_feature_flags, :cache, :error],
              &Conformance.forward_telemetry/4,
              {test_pid, ref}
            )

            on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

            %{
              down: Conformance.start_cache(__MODULE__.down_spec(context), clear?: false),
              telemetry_ref: ref
            }
          end

          test "reads miss and writes succeed without raising", %{down: down, telemetry_ref: ref} do
            ExUnit.CaptureLog.capture_log(fn ->
              assert cget(down, {:flag, nil, "a"}) == :miss
              assert cput(down, {:flag, nil, "a"}, 1, 1_000) == :ok
              assert cput(down, {:flag, nil, "a"}, 1, :infinity) == :ok
              assert cdel(down, {:flag, nil, "a"}) == :ok
              assert cclear(down) == :ok
            end)

            for op <- [:get, :put, :delete, :clear] do
              assert_receive {:telemetry, ^ref, [:ash_feature_flags, :cache, :error], %{count: 1},
                              %{operation: ^op}}
            end
          end

          test "logs one warning per outage, not one per call", %{down: down} do
            log =
              ExUnit.CaptureLog.capture_log([level: :warning], fn ->
                for i <- 1..20 do
                  :miss = cget(down, {:flag, nil, "k#{i}"})
                  :ok = cput(down, {:flag, nil, "k#{i}"}, i, 1_000)
                end
              end)

            assert length(Regex.scan(~r/is failing/, log)) == 1
          end
        end
      end
    end
  end

  @doc """
  Starts a cache from a spec under the test supervisor and empties it (unless
  `clear?: false`, used for backends that are expected to be down).
  """
  @spec start_cache(term(), keyword()) :: {module(), Cache.state()}
  def start_cache(spec, opts \\ []) do
    {mod, cache_opts} = Cache.normalize(spec)

    instance =
      Module.concat(AshFeatureFlags.CacheProp.Instance, "T#{System.unique_integer([:positive])}")

    {:ok, state} = mod.init(Keyword.put_new(cache_opts, :instance, instance))

    for child <- Cache.children(mod, state) do
      start_supervised!(child, [])
    end

    if Keyword.get(opts, :clear?, true), do: :ok = mod.clear(state)
    {mod, state}
  end

  @doc "Returns a TCP port on localhost that nothing listens on."
  @spec closed_port() :: :inet.port_number()
  def closed_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  @doc false
  def forward_telemetry(event, measurements, metadata, {pid, ref}) do
    send(pid, {:telemetry, ref, event, measurements, metadata})
  end

  @doc "Calls `get/2` on a `{module, state}` cache."
  def cget({mod, state}, key), do: mod.get(state, key)
  @doc "Calls `put/4` on a `{module, state}` cache."
  def cput({mod, state}, key, value, ttl), do: mod.put(state, key, value, ttl)
  @doc "Calls `delete/2` on a `{module, state}` cache."
  def cdel({mod, state}, key), do: mod.delete(state, key)
  @doc "Calls `clear/1` on a `{module, state}` cache."
  def cclear({mod, state}), do: mod.clear(state)
end

defmodule AshFeatureFlags.CacheProp.Servers do
  @moduledoc """
  The Redis and Valkey servers the cache_prop tests use (database 1 on both).

      AshFeatureFlags.CacheProp.Servers.redis_url()   #=> "redis://localhost:6379/1"
      AshFeatureFlags.CacheProp.Servers.flushdb(:redis)
  """

  @doc "URL of the test Redis (database 1)."
  def redis_url, do: "redis://localhost:6379/1"
  @doc "URL of the test Valkey (database 1)."
  def valkey_url, do: "valkey://localhost:6380/1"

  @doc "Empties database 1 of the given server (never any other database)."
  def flushdb(server) do
    port = if server == :valkey, do: 6380, else: 6379
    {:ok, conn} = Redix.start_link(host: "localhost", port: port, database: 1, sync_connect: true)
    {:ok, "OK"} = Redix.command(conn, ["FLUSHDB"])
    Redix.stop(conn)
  end

  @doc "Runs one command against database 1 of the given server."
  def command(server, cmd) do
    port = if server == :valkey, do: 6380, else: 6379
    {:ok, conn} = Redix.start_link(host: "localhost", port: port, database: 1, sync_connect: true)

    try do
      Redix.command(conn, cmd)
    after
      Redix.stop(conn)
    end
  end
end
