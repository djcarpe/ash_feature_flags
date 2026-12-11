defmodule AshFeatureFlags.OpenFeature.ProviderTest do
  use ExUnit.Case, async: false

  alias AshFeatureFlags.{Context, Evaluation, Event}
  alias AshFeatureFlags.OpenFeature.Provider
  alias OpenFeature.Client

  doctest Provider
  doctest AshFeatureFlags.Store.OpenFeature

  defmodule SourceFlags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  defmodule BridgeFlags do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  defmodule NotStarted do
    use AshFeatureFlags, otp_app: :ash_feature_flags
  end

  @flags [
    %{key: "new_checkout", enabled: true},
    %{
      key: "theme",
      kind: :string,
      enabled: true,
      variants: %{"classic" => "classic", "neo" => "neo"},
      default_variant: "classic",
      off_variant: "classic",
      rules: [
        %{
          id: "pro",
          conditions: [%{attribute: "plan", operator: "eq", values: ["pro"]}],
          variant: "neo"
        }
      ]
    },
    %{
      key: "limit",
      kind: :number,
      enabled: true,
      variants: %{"low" => 5, "high" => 50},
      default_variant: "low",
      off_variant: "low"
    },
    %{
      key: "settings",
      kind: :json,
      enabled: true,
      variants: %{"a" => %{"color" => "red"}},
      default_variant: "a",
      off_variant: "a",
      rules: [
        %{
          id: "admins",
          conditions: [%{attribute: "actor.role", operator: "eq", values: ["admin"]}],
          variant: "a"
        }
      ]
    }
  ]

  setup context do
    domain = "aff-#{context.test}"

    on_exit(fn ->
      OpenFeature.EventEmitter.clear_handlers(domain)
      OpenFeature.clear_providers()
    end)

    {:ok, domain: domain}
  end

  defp start_source do
    start_supervised!(
      {SourceFlags,
       store: {AshFeatureFlags.Store.Memory, flags: @flags}, cache: AshFeatureFlags.Cache.ETS}
    )
  end

  describe "AshFeatureFlags.OpenFeature.Provider" do
    setup %{domain: domain} do
      start_source()

      assert {:ok, %Provider{state: :ready, domain: ^domain}} =
               OpenFeature.set_provider(domain, Provider.new(SourceFlags))

      {:ok, client: OpenFeature.get_client(domain)}
    end

    test "resolves every value type with reasons and variants", %{client: client} do
      assert Client.get_boolean_value(client, "new_checkout", false) == true

      assert %OpenFeature.EvaluationDetails{
               value: "neo",
               variant: "neo",
               reason: :targeting_match,
               flag_metadata: %{"rule_id" => "pro", "version" => 1}
             } =
               Client.get_string_details(client, "theme", "x",
                 context: %{"targetingKey" => "u1", "plan" => "pro"}
               )

      assert %{value: "classic", reason: :default} =
               Client.get_string_details(client, "theme", "x", context: %{"targetingKey" => "u1"})

      assert Client.get_number_value(client, "limit", 0) == 5
      assert Client.get_map_value(client, "settings", %{}) == %{"color" => "red"}
    end

    test "the actor and tenant travel in the context", %{client: client} do
      details =
        Client.get_map_details(client, "settings", %{},
          context: %{"actor" => %{id: 1, role: "admin"}, "tenant" => "acme"}
        )

      assert details.reason == :targeting_match
    end

    test "unknown flags and type mismatches serve the default with an error code", %{
      client: client
    } do
      assert %{value: "fallback", error_code: :flag_not_found, reason: :error} =
               Client.get_string_details(client, "nope", "fallback")

      assert %{value: "fallback", error_code: :type_mismatch, reason: :error} =
               Client.get_string_details(client, "new_checkout", "fallback")

      assert Client.get_number_value(client, "theme", 7) == 7
    end

    test "flag changes emit configuration_changed", %{client: client} do
      test = self()

      Client.add_event_handler(client, :configuration_changed, fn details ->
        send(test, {:changed, details})
      end)

      SourceFlags.put_flag(%{key: "theme", enabled: false})

      assert_receive {:changed,
                      %{
                        flags_changed: ["theme"],
                        message: "updated",
                        provider:
                          "AshFeatureFlags(AshFeatureFlags.OpenFeature.ProviderTest.SourceFlags)"
                      }}

      assert Client.get_string_details(client, "theme", "x", context: %{"plan" => "pro"}).reason ==
               :disabled

      SourceFlags.refresh()
      assert_receive {:changed, %{flags_changed: [], message: "refreshed"}}
    end

    test "replacing the provider shuts the listener down", %{domain: domain} do
      listener? = fn ->
        SourceFlags
        |> Supervisor.which_children()
        |> Enum.any?(&match?({{Provider.Listener, ^domain}, _, _, _}, &1))
      end

      assert listener?.()
      {:ok, _} = OpenFeature.set_provider(domain, %OpenFeature.Provider.InMemory{flags: %{}})
      refute listener?.()
    end
  end

  test "a provider for an instance that is not started fails to initialize", %{domain: domain} do
    assert {:error, _} = OpenFeature.set_provider(domain, Provider.new(NotStarted))
  end

  test "to_context/1 maps the OpenFeature context" do
    ctx =
      Provider.to_context(%{"targeting_key" => "k", actor: %{id: 9}, tenant: "t", plan: "pro"})

    assert %Context{
             targeting_key: "k",
             tenant: "t",
             actor: %{id: 9},
             attributes: %{"plan" => "pro"}
           } = ctx

    assert %Context{targeting_key: "9"} = Provider.to_context(%{"actor" => %{id: 9}})
  end

  describe "AshFeatureFlags.Store.OpenFeature" do
    test "evaluates through a registered SDK provider", %{domain: domain} do
      test = self()

      in_memory = %OpenFeature.Provider.InMemory{
        flags: %{
          "a" => %{
            disabled: false,
            default_variant: "on",
            variants: %{"on" => true, "off" => false}
          },
          "color" => %{
            disabled: false,
            variants: %{"red" => "red", "blue" => "blue"},
            context_evaluator: fn ctx ->
              send(test, {:of_context, ctx})
              if ctx["plan"] == "pro", do: "blue", else: "red"
            end
          },
          "off" => %{disabled: true, default_variant: "on", variants: %{"on" => true}}
        }
      }

      {:ok, _} = OpenFeature.set_provider(domain, in_memory)

      start_supervised!(
        {BridgeFlags,
         store:
           {AshFeatureFlags.Store.OpenFeature,
            domain: domain,
            flags: %{
              "a" => :boolean,
              "color" => {:string, "none"},
              "off" => :boolean,
              "missing" => :boolean,
              "a_as_string" => :string
            }},
         cache: AshFeatureFlags.Cache.ETS}
      )

      assert BridgeFlags.enabled?("a")

      assert %Evaluation{value: "blue", variant: "blue", reason: :targeting_match} =
               BridgeFlags.evaluate("color",
                 targeting_key: "u1",
                 tenant: "acme",
                 attributes: %{"plan" => "pro"}
               )

      assert_received {:of_context,
                       %{"targetingKey" => "u1", "tenant" => "acme", "plan" => "pro"}}

      assert %Evaluation{value: false, reason: :disabled} = BridgeFlags.evaluate("off")
      assert %Evaluation{error: :flag_not_found} = BridgeFlags.evaluate("missing")
      assert %Evaluation{error: :flag_not_found} = BridgeFlags.evaluate("not_listed")
    end

    test "configuration_changed events become instance events", %{domain: domain} do
      {:ok, _} = OpenFeature.set_provider(domain, %OpenFeature.Provider.InMemory{flags: %{}})

      start_supervised!(
        {BridgeFlags, store: {AshFeatureFlags.Store.OpenFeature, domain: domain, flags: ["a"]}}
      )

      BridgeFlags.subscribe()

      # handlers are added asynchronously; wait until the watcher's handler is registered
      wait_for_handler(domain)

      OpenFeature.EventEmitter.emit(domain, :configuration_changed, %{
        provider: "InMemory",
        flagsChanged: ["a", "b"]
      })

      assert_receive {:ash_feature_flags, BridgeFlags, %Event{type: :updated, key: "a"}}
      assert_receive {:ash_feature_flags, BridgeFlags, %Event{type: :updated, key: "b"}}

      OpenFeature.EventEmitter.emit(domain, :configuration_changed, %{provider: "InMemory"})
      assert_receive {:ash_feature_flags, BridgeFlags, %Event{type: :refreshed}}
    end

    test "rejects invalid flag specs" do
      assert {:error, %ArgumentError{}} = AshFeatureFlags.Store.OpenFeature.init(flags: [])

      assert {:error, %ArgumentError{}} =
               AshFeatureFlags.Store.OpenFeature.init(flags: %{"a" => :date})

      assert {:error, %ArgumentError{}} =
               AshFeatureFlags.Store.OpenFeature.init(flags: %{"a" => {:string, 1}})

      assert {:ok, %{flags: [{"a", :number, 3}]}} =
               AshFeatureFlags.Store.OpenFeature.init(flags: [a: {:number, 3}])
    end
  end

  test "round trip: an instance read through OpenFeature by another instance, with change events",
       %{domain: domain} do
    start_source()
    {:ok, _} = OpenFeature.set_provider(domain, Provider.new(SourceFlags))

    start_supervised!(
      {BridgeFlags,
       store:
         {AshFeatureFlags.Store.OpenFeature,
          domain: domain,
          flags: %{
            "new_checkout" => :boolean,
            "theme" => {:string, "x"},
            "limit" => :number,
            "settings" => :map
          }},
       cache: AshFeatureFlags.Cache.ETS}
    )

    wait_for_handler(domain)

    assert BridgeFlags.value("theme", "x", targeting_key: "u", attributes: %{"plan" => "pro"}) ==
             "neo"

    assert BridgeFlags.value("limit", 0) == 5

    assert BridgeFlags.value("settings", %{}, actor: %{id: 1, role: "admin"}) == %{
             "color" => "red"
           }

    # the actor travels through OpenFeature to the source instance's rules
    assert BridgeFlags.evaluate("settings", actor: %{id: 1, role: "admin"}).reason ==
             :targeting_match

    BridgeFlags.subscribe(["limit"])
    SourceFlags.put_flag(%{key: "limit", default_variant: "high"})
    assert_receive {:ash_feature_flags, BridgeFlags, %Event{type: :updated, key: "limit"}}
    assert BridgeFlags.value("limit", 0) == 50
  end

  defp wait_for_handler(domain, attempts \\ 50) do
    case OpenFeature.EventEmitter.list_handlers(domain, :configuration_changed) do
      [] when attempts > 0 -> wait_for_handler(domain, attempts - 1)
      [] -> flunk("no configuration_changed handler registered")
      _ -> :ok
    end
  end
end
