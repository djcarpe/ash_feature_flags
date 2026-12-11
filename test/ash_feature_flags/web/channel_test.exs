defmodule AshFeatureFlags.Web.ChannelTest do
  use ExUnit.Case, async: false

  import Phoenix.ChannelTest

  alias AshFeatureFlags.Test.{WebFixtures, WebFlagChannel, WebFlags, WebServer, WebSocket}

  @endpoint AshFeatureFlags.Test.WebEndpoint

  setup do
    WebServer.start(false)
    WebFixtures.start_flags()
    :ok
  end

  defp join_flags(assigns, topic \\ "feature_flags", params \\ %{}) do
    WebSocket
    |> socket(nil, assigns)
    |> subscribe_and_join(WebFlagChannel, topic, params)
  end

  test "join replies with the snapshot for the socket's actor and the join context" do
    {:ok, reply, _socket} =
      join_flags(%{user: %{id: "1", admin: true}}, "feature_flags", %{
        "context" => %{"country" => "NL"}
      })

    assert %{"flags" => flags, "etag" => etag} = reply
    assert is_binary(etag)
    assert flags["admin_panel"]["value"] == true

    assert flags["theme"] |> Map.take(["value", "reason", "ruleId"]) ==
             %{"value" => "neo", "reason" => "TARGETING_MATCH", "ruleId" => "beta"}

    {:ok, reply, _socket} = join_flags(%{user: %{id: "2", admin: false}})
    assert reply["flags"]["admin_panel"]["value"] == false
    assert reply["flags"]["theme"]["value"] == "classic"
  end

  test "pushes flags_changed with only what changed for this socket" do
    {:ok, _reply, _socket} =
      join_flags(%{}, "feature_flags:anything", %{"context" => %{"country" => "DE"}})

    {:ok, _} = WebFlags.put_flag(%{key: "new_checkout", enabled: false})
    assert_push "flags_changed", %{"flags" => flags, "removed" => [], "etag" => _}
    assert Map.keys(flags) == ["new_checkout"]
    assert flags["new_checkout"]["value"] == false

    :ok = WebFlags.delete_flag("dark_mode")
    assert_push "flags_changed", %{"flags" => flags, "removed" => ["dark_mode"]}
    assert flags == %{}
  end

  test "each socket gets its own evaluation" do
    {:ok, _, admin} = join_flags(%{user: %{id: "1", admin: true}})
    {:ok, _, _user} = join_flags(%{user: %{id: "2", admin: false}})

    # admin_panel: switching the default to "on" changes only the non-admin's value
    {:ok, _} = WebFlags.put_flag(%{key: "admin_panel", default_variant: "on"})

    # both get the version bump; only the non-admin sees a new value
    assert_push "flags_changed", %{"flags" => %{"admin_panel" => first}}
    assert_push "flags_changed", %{"flags" => %{"admin_panel" => second}}
    assert Enum.sort([first["value"], second["value"]]) == [true, true]
    assert Enum.sort([first["reason"], second["reason"]]) == ["DEFAULT", "TARGETING_MATCH"]
    assert admin.assigns.ash_feature_flags_channel.current["admin_panel"]["value"] == true
  end

  test "set_context re-evaluates and later diffs use the new context" do
    {:ok, _, socket} = join_flags(%{}, "feature_flags", %{"context" => %{"country" => "DE"}})

    ref = push(socket, "set_context", %{"context" => %{"country" => "NL"}})
    assert_reply ref, :ok, %{"flags" => %{"theme" => %{"value" => "neo"}}}

    ref = push(socket, "snapshot", %{})
    assert_reply ref, :ok, %{"flags" => %{"theme" => %{"value" => "neo"}}}

    {:ok, _} = WebFlags.put_flag(%{key: "theme", enabled: false})

    assert_push "flags_changed", %{
      "flags" => %{"theme" => %{"value" => "classic", "reason" => "DISABLED"}}
    }

    ref = push(socket, "nope", %{})
    assert_reply ref, :error, %{"reason" => _}
  end

  test "keys restrict the snapshot and the pushes" do
    {:ok, reply, _} = join_flags(%{}, "feature_flags", %{"keys" => ["theme"]})
    assert Map.keys(reply["flags"]) == ["theme"]

    {:ok, _} = WebFlags.put_flag(%{key: "new_checkout", enabled: false})
    refute_push "flags_changed", _, 100
  end

  test "the channel module can be routed to directly with options in assigns" do
    socket =
      socket(WebSocket, nil, %{
        user: %{id: "1", admin: true},
        ash_feature_flags: [instance: WebFlags, actor: :user]
      })

    {:ok, reply, _} =
      subscribe_and_join(socket, AshFeatureFlags.Phoenix.Channel, "feature_flags:x", %{})

    assert reply["flags"]["admin_panel"]["value"] == true

    {:ok, _} = WebFlags.put_flag(%{key: "dark_mode", enabled: true})
    assert_push "flags_changed", %{"flags" => %{"dark_mode" => %{"value" => true}}}
  end

  test "join errors" do
    assert {:error, %{reason: "unknown topic"}} = join_flags(%{}, "other")

    assert {:error, %{reason: "context must be an object"}} =
             join_flags(%{}, "feature_flags", %{"context" => 1})

    socket =
      socket(WebSocket, nil, %{
        ash_feature_flags: [instance: WebFlags, authorize: fn _ -> false end]
      })

    assert {:error, %{reason: "unauthorized"}} =
             subscribe_and_join(socket, AshFeatureFlags.Phoenix.Channel, "feature_flags", %{})
  end
end
