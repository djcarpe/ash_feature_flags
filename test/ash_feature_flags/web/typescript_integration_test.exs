defmodule AshFeatureFlags.Web.TypeScriptIntegrationTest do
  # ash_typescript 0.20 integration: codegen of the typed RPC functions and the
  # typed channel for a flag resource (checked with `tsc --strict`), the RPC
  # actions at runtime, and the typed channel's change events.
  use ExUnit.Case, async: false

  import Phoenix.ChannelTest

  alias AshFeatureFlags.Test.{WebServer, WebTsChannel, WebTsFlag, WebTsManifest}

  @endpoint AshFeatureFlags.Test.WebEndpoint
  @root Path.expand("../../..", __DIR__)
  @out Path.join(@root, "test/tmp/ash_typescript")

  setup do
    previous = Application.get_all_env(:ash_typescript)

    on_exit(fn ->
      for {key, _} <- Application.get_all_env(:ash_typescript),
          not Keyword.has_key?(previous, key),
          do: Application.delete_env(:ash_typescript, key)

      for {key, value} <- previous, do: Application.put_env(:ash_typescript, key, value)
    end)

    # writes broadcast through the endpoint's PubSub (Ash.Notifier.PubSub)
    WebServer.start(false)
    Application.put_env(:ash_typescript, :manifest, WebTsManifest)
    for flag <- Ash.read!(WebTsFlag, authorize?: false), do: Ash.destroy!(flag, authorize?: false)
    :ok
  end

  test "codegen produces typed RPC functions and a typed channel that pass tsc --strict" do
    File.rm_rf!(@out)
    File.mkdir_p!(@out)

    Application.put_env(:ash_typescript, :output_file, Path.join(@out, "ash_rpc.ts"))
    Application.put_env(:ash_typescript, :types_output_file, Path.join(@out, "ash_types.ts"))

    Application.put_env(
      :ash_typescript,
      :typed_channels_output_file,
      Path.join(@out, "ash_typed_channels.ts")
    )

    {:ok, files} = AshTypescript.Codegen.Orchestrator.generate(:ash_feature_flags)

    for {path, content} <- files, do: File.write!(path, content)

    rpc = File.read!(Path.join(@out, "ash_rpc.ts"))
    channels = File.read!(Path.join(@out, "ash_typed_channels.ts"))
    types = File.read!(Path.join(@out, "ash_types.ts"))

    assert rpc =~ "export async function evaluateFlag<"
    assert rpc =~ "export async function evaluateFlags<"
    assert rpc =~ "export async function listFlags<"
    assert channels =~ "export function createWebTsChannel("
    assert channels =~ "`flag_events:${suffix}`"
    assert types =~ "flag_updated: FlagUpdatedPayload;"

    # A consumer that relies on the generated types; a wrong type fails tsc.
    File.write!(Path.join(@out, "usage.ts"), usage_ts())

    File.write!(
      Path.join(@out, "tsconfig.json"),
      Jason.encode!(%{
        compilerOptions: %{
          strict: true,
          noEmit: true,
          target: "ES2020",
          module: "ESNext",
          moduleResolution: "Bundler",
          lib: ["ES2020", "DOM"],
          types: []
        },
        include: ["*.ts"]
      })
    )

    {output, status} =
      System.cmd(
        Path.join(node_bin(), "tsc"),
        ["-p", Path.join(@out, "tsconfig.json"), "--strict"],
        env: [{"PATH", node_bin() <> ":" <> System.get_env("PATH", "")}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  test "the RPC actions evaluate flags and list them" do
    Ash.create!(WebTsFlag, %{key: "rpc_flag", enabled: true}, authorize?: false)

    Ash.create!(
      WebTsFlag,
      %{
        key: "rpc_theme",
        kind: :json,
        enabled: true,
        variants: %{"a" => %{"max" => 3}, "b" => [1, 2]},
        default_variant: "a",
        rules: [
          %{
            id: "nl",
            conditions: [%{attribute: "country", operator: "eq", values: ["NL"]}],
            variant: "b"
          }
        ]
      },
      authorize?: false
    )

    run = fn params -> AshRpc.run_action(AshTypescript.RpcProfile, %AshRpc.Context{}, params) end

    assert %{
             "success" => true,
             "data" => %{
               "key" => "rpc_flag",
               "value" => true,
               "variant" => "on",
               "reason" => "STATIC"
             }
           } =
             run.(%{
               "action" => "evaluate_flag",
               "input" => %{"key" => "rpc_flag"},
               "fields" => ["key", "value", "variant", "reason"]
             })

    assert %{
             "success" => true,
             "data" => %{"value" => [1, 2], "ruleId" => "nl", "reason" => "TARGETING_MATCH"}
           } =
             run.(%{
               "action" => "evaluate_flag",
               "input" => %{"key" => "rpc_theme", "context" => %{"country" => "NL"}},
               "fields" => ["value", "ruleId", "reason"]
             })

    assert %{"success" => true, "data" => %{"value" => %{"max" => 3}}} =
             run.(%{
               "action" => "evaluate_flag",
               "input" => %{"key" => "rpc_theme"},
               "fields" => ["value"]
             })

    assert %{"success" => true, "data" => %{"key" => "missing", "error" => "FLAG_NOT_FOUND"}} =
             run.(%{
               "action" => "evaluate_flag",
               "input" => %{"key" => "missing"},
               "fields" => ["key", "error"]
             })

    assert %{"success" => true, "data" => all} =
             run.(%{"action" => "evaluate_flags", "input" => %{}, "fields" => ["key", "value"]})

    assert Enum.map(all, & &1["key"]) == ["rpc_flag", "rpc_theme"]

    assert %{"success" => true, "data" => records} =
             run.(%{
               "action" => "list_flags",
               "fields" => [
                 "key",
                 "enabled",
                 %{"evaluation" => %{"args" => %{}, "fields" => ["value"]}}
               ],
               "sort" => "key"
             })

    assert [
             %{"key" => "rpc_flag", "enabled" => true, "evaluation" => %{"value" => true}},
             %{"key" => "rpc_theme"}
           ] =
             records
  end

  test "the typed channel pushes change payloads for writes" do
    {:ok, _reply, _socket} =
      AshFeatureFlags.Test.WebSocket
      |> socket(nil, %{})
      |> subscribe_and_join(WebTsChannel, "flag_events:all")

    flag = Ash.create!(WebTsFlag, %{key: "pushed", enabled: false}, authorize?: false)

    assert_push "flag_created", %{
      "key" => "pushed",
      "version" => 1,
      "enabled" => false,
      "archived" => false
    }

    flag = flag |> Ash.Changeset.for_update(:enable, %{}) |> Ash.update!(authorize?: false)
    assert_push "flag_updated", %{"key" => "pushed", "version" => 2, "enabled" => true}

    Ash.destroy!(flag, authorize?: false)
    assert_push "flag_destroyed", %{"key" => "pushed"}
  end

  test "the typed channel's default join can be restricted" do
    socket = socket(AshFeatureFlags.Test.WebSocket, nil, %{})

    assert {:error, %{reason: "unauthorized"}} =
             AshFeatureFlags.TypeScript.Channel.join(
               fn _, _, _ -> false end,
               "flag_events:all",
               %{},
               socket
             )

    assert {:ok, ^socket} =
             AshFeatureFlags.TypeScript.Channel.join(
               {__MODULE__, :allow?, [:yes]},
               "flag_events:all",
               %{},
               socket
             )
  end

  def allow?(_topic, _params, _socket, :yes), do: true

  defp usage_ts do
    ~S"""
    import { evaluateFlag, evaluateFlags, listFlags } from "./ash_rpc";
    import { createWebTsChannel, onWebTsChannelMessages } from "./ash_typed_channels";

    type JSONValue = boolean | number | string | null | Array<unknown> | { [key: string]: unknown };

    export async function demo(socket: { channel(topic: string, params?: object): unknown }): Promise<string[]> {
      const one = await evaluateFlag({
        input: { key: "new_checkout", context: { country: "NL" } },
        fields: ["key", "value", "variant", "reason"],
      });
      const out: string[] = [];
      if (one.success) {
        const key: string = one.data.key;
        const value: JSONValue = one.data.value;
        const variant: string | null = one.data.variant;
        out.push(key, String(value), variant ?? "");
      }

      const all = await evaluateFlags({ input: {}, fields: ["key", "value"] });
      if (all.success) for (const e of all.data) out.push(e.key);

      const list = await listFlags({ fields: ["key", "enabled", "version"] });
      if (list.success) for (const f of list.data) out.push(`${f.key}:${f.enabled}:${f.version}`);

      const channel = createWebTsChannel(socket, "all");
      onWebTsChannelMessages(channel, {
        flag_updated: (payload) => {
          const k: string = payload.key;
          const enabled: boolean | null = payload.enabled;
          out.push(k, String(enabled));
        },
      });
      return out;
    }
    """
  end

  defp node_bin do
    cond do
      dir = System.get_env("NODE_BIN") -> dir
      tsc = System.find_executable("tsc") -> Path.dirname(tsc)
      true -> "/opt/node22/bin"
    end
  end
end
