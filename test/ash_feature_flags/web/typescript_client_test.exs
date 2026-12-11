defmodule AshFeatureFlags.Web.TypeScriptClientTest do
  # Type-checks the TypeScript client and runs its Node test suite against a real
  # Bandit/Phoenix server (SSE, OFREP polling and the Phoenix channel transport).
  use ExUnit.Case, async: false

  alias AshFeatureFlags.Test.{WebFixtures, WebServer}

  @root Path.expand("../../..", __DIR__)
  @tsconfig Path.join(@root, "test/js/tsconfig.json")
  @static Path.join(@root, "priv/static")

  setup_all do
    node_bin = node_bin_dir()
    {:ok, node_bin: node_bin, env: [{"PATH", node_bin <> ":" <> System.get_env("PATH", "")}]}
  end

  test "tsc --strict --noEmit passes for the client and the React bindings", %{
    node_bin: bin,
    env: env
  } do
    {output, status} = cmd(Path.join(bin, "tsc"), ["-p", @tsconfig, "--strict", "--noEmit"], env)
    assert status == 0, output
  end

  @tag :tmp_dir
  test "the committed .js and .d.ts are the compiler output of the .ts sources", %{
    node_bin: bin,
    env: env,
    tmp_dir: tmp
  } do
    {output, status} = cmd(Path.join(bin, "tsc"), ["-p", @tsconfig, "--outDir", tmp], env)
    assert status == 0, output

    for file <-
          ~w(ash_feature_flags.js ash_feature_flags.d.ts ash_feature_flags_react.js ash_feature_flags_react.d.ts) do
      assert File.read!(Path.join(tmp, file)) == File.read!(Path.join(@static, file)),
             "priv/static/#{file} is stale; rebuild with `tsc -p test/js/tsconfig.json`"
    end
  end

  @tag timeout: 120_000
  test "node --test runs the client against a live server", %{node_bin: bin, env: env} do
    WebFixtures.start_flags()
    url = WebServer.start()

    vectors =
      for salt <- ["theme", "checkout", "ünïcode"],
          value <- ["user-1", "user-2", "", "42", "a.b"] do
        bucket = AshFeatureFlags.Bucketing.bucket(salt, value)

        variant =
          AshFeatureFlags.Bucketing.pick(
            %{"control" => 33.333, "treatment" => 33.333, "zz" => 33.334},
            bucket
          )

        [salt, value, bucket, variant]
      end

    env =
      env ++
        [
          {"FLAGS_URL", url},
          {"CLIENT_JS", Path.join(@static, "ash_feature_flags.js")},
          {"REACT_JS", Path.join(@static, "ash_feature_flags_react.js")},
          {"PHOENIX_JS", Application.app_dir(:phoenix, "priv/static/phoenix.mjs")},
          {"BUCKET_VECTORS", Jason.encode!(vectors)}
        ]

    {output, status} =
      cmd(
        Path.join(bin, "node"),
        ["--test", "--test-concurrency=1", Path.join(@root, "test/js/client.test.mjs")],
        env
      )

    if System.get_env("SHOW_NODE_OUTPUT"), do: IO.puts(output)
    assert status == 0, output
    assert output =~ ~r/# fail 0/
  end

  defp cmd(executable, args, env) do
    System.cmd(executable, args, env: env, stderr_to_stdout: true, cd: @root)
  end

  defp node_bin_dir do
    cond do
      dir = System.get_env("NODE_BIN") -> dir
      node = System.find_executable("node") -> Path.dirname(node)
      File.exists?("/opt/node22/bin/node") -> "/opt/node22/bin"
      true -> flunk("node is required for the TypeScript client tests (set NODE_BIN)")
    end
  end
end
