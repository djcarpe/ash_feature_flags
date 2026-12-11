defmodule AshFeatureFlags.Test.InstallerDataLayerCase do
  @moduledoc """
  The core CRUD and evaluation tests, shared by every data layer the resource
  extension is tested on. A test module provides the fixtures:

      defmodule MyLayerTest do
        use ExUnit.Case, async: false

        use AshFeatureFlags.Test.InstallerDataLayerCase,
          flag: MyLayer.Flag,
          audit: MyLayer.FlagAudit,
          instance: MyLayer.Flags

        setup do
          # reset the tables, then start the instance
          start_supervised!(MyLayer.Flags)
          :ok
        end
      end
  """

  @doc false
  defmacro __using__(opts) do
    quote location: :keep, bind_quoted: [opts: opts] do
      require Ash.Query

      @flag Keyword.fetch!(opts, :flag)
      @audit Keyword.fetch!(opts, :audit)
      @instance Keyword.fetch!(opts, :instance)

      defp shared_create!(attrs) do
        @flag |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!()
      end

      defp shared_audit(key) do
        @audit
        |> Ash.read!(page: false)
        |> Enum.filter(&(&1.flag_key == key))
        |> Enum.sort_by(&{&1.version, &1.inserted_at})
        |> Enum.map(&{&1.action, &1.version})
      end

      test "create stores a flag with defaults and an audit entry" do
        flag = shared_create!(%{key: "shared-create", description: "d", tags: ["a"]})

        assert %{
                 version: 1,
                 enabled: false,
                 variants: %{"on" => true, "off" => false},
                 tags: ["a"]
               } = flag

        assert %{key: "shared-create", default_variant: "on", rules: []} =
                 Ash.get!(@flag, flag.id)

        assert shared_audit("shared-create") == [{"create", 1}]
      end

      test "updates bump the version and are audited, destroy removes the row" do
        flag = shared_create!(%{key: "shared-life"})
        flag = flag |> Ash.Changeset.for_update(:update, %{description: "x"}) |> Ash.update!()
        flag = flag |> Ash.Changeset.for_update(:enable, %{}) |> Ash.update!()
        flag = flag |> Ash.Changeset.for_update(:archive, %{}) |> Ash.update!()
        assert {flag.version, flag.enabled, flag.archived} == {4, true, true}
        assert %{version: 4} = Ash.get!(@flag, flag.id)

        :ok = flag |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy!()
        assert Ash.read!(@flag, page: false) == []

        assert shared_audit("shared-life") == [
                 {"create", 1},
                 {"update", 2},
                 {"enable", 3},
                 {"archive", 4},
                 {"destroy", 4}
               ]
      end

      test "the unique key identity rejects a second flag with the same key" do
        shared_create!(%{key: "shared-dup"})

        assert {:error, %Ash.Error.Invalid{errors: errors}} =
                 @flag |> Ash.Changeset.for_create(:create, %{key: "shared-dup"}) |> Ash.create()

        # a unique index violation (SQL layers) or the identity pre-check (ETS, Mnesia)
        assert Enum.any?(errors, fn error ->
                 Map.get(error, :field) == :key or :key in (Map.get(error, :fields) || [])
               end)

        assert length(Ash.read!(@flag, page: false)) == 1
      end

      test "maps, arrays and JSON values round-trip through the data layer" do
        rules = [
          %{
            "id" => "nl",
            "conditions" => [
              %{"attribute" => "country", "operator" => "in", "values" => ["NL", "BE"]}
            ],
            "variant" => "b"
          }
        ]

        flag =
          shared_create!(%{
            key: "shared-json",
            kind: :json,
            enabled: true,
            variants: %{"a" => %{"color" => "red", "size" => 2}, "b" => [1, 2, 3]},
            default_variant: "a",
            off_variant: "a",
            rules: rules,
            metadata: %{"owner" => "team-x"}
          })

        reloaded = Ash.get!(@flag, flag.id)
        assert reloaded.variants == %{"a" => %{"color" => "red", "size" => 2}, "b" => [1, 2, 3]}
        assert reloaded.metadata == %{"owner" => "team-x"}
        assert [%{"id" => "nl", "variant" => "b"}] = reloaded.rules
        assert reloaded.kind == :json
      end

      test "an instance evaluates flags stored in the data layer and follows changes" do
        flag =
          shared_create!(%{
            key: "shared-eval",
            kind: :string,
            enabled: true,
            variants: %{"blue" => "blue", "green" => "green"},
            default_variant: "blue",
            off_variant: "blue",
            rules: [
              %{
                "id" => "nl",
                "conditions" => [
                  %{"attribute" => "country", "operator" => "eq", "values" => ["NL"]}
                ],
                "variant" => "green"
              }
            ]
          })

        assert @instance.value("shared-eval", "none", attributes: %{"country" => "NL"}) == "green"
        assert @instance.value("shared-eval", "none", attributes: %{"country" => "DE"}) == "blue"
        assert @instance.value("missing", "none") == "none"
        assert %{"shared-eval" => %{value: "blue"}} = @instance.evaluate_all()

        :ok = @instance.subscribe(["shared-eval"])
        flag |> Ash.Changeset.for_update(:disable, %{}) |> Ash.update!()

        assert_receive {:ash_feature_flags, @instance,
                        %AshFeatureFlags.Event{type: :updated, key: "shared-eval", version: 2}}

        assert %{reason: :disabled, value: "blue"} =
                 @instance.evaluate("shared-eval", attributes: %{"country" => "NL"})
      end

      test "put_flag and delete_flag go through the resource actions" do
        assert {:ok, %AshFeatureFlags.Flag{version: 1}} =
                 @instance.put_flag(%{key: "shared-put", enabled: true})

        assert @instance.enabled?("shared-put")

        assert {:ok, %AshFeatureFlags.Flag{version: 2}} =
                 @instance.put_flag(%{key: "shared-put", enabled: false})

        refute @instance.enabled?("shared-put")
        assert :ok = @instance.delete_flag("shared-put")
        assert %{error: :flag_not_found} = @instance.evaluate("shared-put")
        assert shared_audit("shared-put") == [{"create", 1}, {"update", 2}, {"destroy", 2}]
      end

      test "the generic evaluate actions read from the data layer" do
        shared_create!(%{key: "shared-action", enabled: true})

        assert %{value: true} =
                 @flag
                 |> Ash.ActionInput.for_action(:evaluate, %{key: "shared-action"})
                 |> Ash.run_action!()

        assert [%{key: "shared-action", value: true}] =
                 @flag |> Ash.ActionInput.for_action(:evaluate_all, %{}) |> Ash.run_action!()
      end
    end
  end
end
