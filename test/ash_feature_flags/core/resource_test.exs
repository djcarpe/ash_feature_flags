defmodule AshFeatureFlags.Core.ResourceTest do
  use ExUnit.Case, async: false

  require Ash.Query
  import Spark.Test, only: [dsl_errors: 1]

  alias AshFeatureFlags.{Event, Flag, Instance}
  alias AshFeatureFlags.Test.Core.{AshInstance, CustomFlag, NoActionsFlag, SecondInstance}
  alias AshFeatureFlags.Test.{FlagAudit, User}
  alias AshFeatureFlags.Test.Flag, as: FlagResource

  @moduletag :capture_log

  setup do
    clear()
    on_exit(&clear/0)
    :ok
  end

  defp clear do
    for resource <- [FlagResource, FlagAudit, CustomFlag, NoActionsFlag] do
      Ash.DataLayer.Ets.stop(resource)
    end
  end

  defp create!(attrs, opts \\ []) do
    FlagResource |> Ash.Changeset.for_create(:create, Map.new(attrs), opts) |> Ash.create!()
  end

  defp field_errors(%Ash.Error.Invalid{errors: errors}),
    do: Enum.map(errors, &{&1.field, &1.message})

  describe "injected definition" do
    test "attributes, identity, actions and calculations" do
      attributes = Ash.Resource.Info.attributes(FlagResource) |> Enum.map(& &1.name)

      for name <-
            ~w(id key description enabled kind variants default_variant off_variant rollout rules salt tags archived version metadata inserted_at updated_at)a do
        assert name in attributes, "missing attribute #{name}"
      end

      assert Ash.Resource.Info.public_attribute(FlagResource, :key)
      assert [:id] == Ash.Resource.Info.primary_key(FlagResource)

      assert %{keys: [:key], pre_check_with: AshFeatureFlags.Test.Domain} =
               Ash.Resource.Info.identity(FlagResource, :unique_key)

      actions = Ash.Resource.Info.actions(FlagResource) |> Map.new(&{&1.name, &1.type})

      assert actions == %{
               read: :read,
               by_key: :read,
               create: :create,
               update: :update,
               enable: :update,
               disable: :update,
               archive: :update,
               unarchive: :update,
               destroy: :destroy,
               evaluate: :action,
               evaluate_all: :action
             }

      for type <- [:read, :create, :update, :destroy] do
        assert Ash.Resource.Info.primary_action!(FlagResource, type).name == type
      end

      assert Ash.Resource.Info.calculation(FlagResource, :evaluation)
      assert Ash.Resource.Info.calculation(FlagResource, :change_payload)
      assert AshFeatureFlags.Resource.Notifier in Ash.Resource.Info.notifiers(FlagResource)
      assert AshFeatureFlags.Resource.Info.flag_resource?(FlagResource)
      refute AshFeatureFlags.Resource.Info.flag_resource?(User)
      refute AshFeatureFlags.Resource.Info.flag_resource?(String)

      assert AshFeatureFlags.Resource.Info.feature_flags_audit_resource!(FlagResource) ==
               FlagAudit

      assert AshFeatureFlags.AuditResource.audit_resource?(FlagAudit)
      refute AshFeatureFlags.AuditResource.audit_resource?(FlagResource)
    end

    test "writable and flag fields" do
      assert :key in AshFeatureFlags.Resource.writable_fields()
      refute :version in AshFeatureFlags.Resource.writable_fields()
      assert :version in AshFeatureFlags.Resource.flag_fields()
    end

    test "user-defined attributes and actions are kept (add_new_*)" do
      assert Ash.Resource.Info.primary_key(CustomFlag) == [:uid]
      refute Ash.Resource.Info.attribute(CustomFlag, :id)
      assert Ash.Resource.Info.attribute(CustomFlag, :description).default == "custom default"

      key = Ash.Resource.Info.attribute(CustomFlag, :key)
      assert key.constraints[:max_length] == 10

      create = Ash.Resource.Info.action(CustomFlag, :create)
      assert create.accept == [:key, :description, :enabled]
      assert create.changes == []

      read = Ash.Resource.Info.action(CustomFlag, :read)
      assert read.pagination.default_limit == 2

      # the extension still fills in what the user did not define
      assert Ash.Resource.Info.action(CustomFlag, :enable)
      assert Ash.Resource.Info.action(CustomFlag, :evaluate)

      record =
        CustomFlag
        |> Ash.Changeset.for_create(:create, %{key: "short", enabled: true})
        |> Ash.create!()

      assert record.description == "custom default"
      assert record.version == 1

      assert {:error, %Ash.Error.Invalid{}} =
               CustomFlag
               |> Ash.Changeset.for_create(:create, %{key: "far-too-long-key"})
               |> Ash.create()
    end

    test "define_actions? false adds no actions but keeps attributes and calculations" do
      names = NoActionsFlag |> Ash.Resource.Info.actions() |> Enum.map(& &1.name)
      assert names == [:read]
      assert Ash.Resource.Info.attribute(NoActionsFlag, :rules)
      assert Ash.Resource.Info.calculation(NoActionsFlag, :evaluation)
      refute AshFeatureFlags.Resource.Info.feature_flags_define_actions?(NoActionsFlag)
      assert AshFeatureFlags.Resource.Info.feature_flags_define_actions?(FlagResource)
    end
  end

  describe "write actions" do
    test "create fills boolean defaults and normalizes the definition" do
      record =
        create!(%{
          key: "beta",
          rules: [%{variant: "on", conditions: [%{attribute: "a", operator: :exists}]}]
        })

      assert record.kind == :boolean
      assert record.variants == %{"on" => true, "off" => false}
      assert {record.default_variant, record.off_variant} == {"on", "off"}
      assert record.version == 1
      assert record.enabled == false
      assert record.archived == false

      assert [%{"variant" => "on", "match" => "all", "conditions" => [%{"operator" => "exists"}]}] =
               record.rules
    end

    test "create of a string flag picks its default variants" do
      record =
        create!(%{key: "theme", kind: :string, variants: %{"b" => "neo", "a" => "classic"}})

      assert {record.default_variant, record.off_variant} == {"a", "a"}
      assert FlagResource |> Ash.get!(record.id) |> Map.get(:kind) == :string
    end

    test "every write action bumps the version" do
      record = create!(%{key: "v"})
      assert record.version == 1
      record = record |> Ash.Changeset.for_update(:update, %{description: "d"}) |> Ash.update!()
      assert record.version == 2
      record = record |> Ash.Changeset.for_update(:enable, %{}) |> Ash.update!()
      assert {record.enabled, record.version} == {true, 3}
      record = record |> Ash.Changeset.for_update(:disable, %{}) |> Ash.update!()
      assert {record.enabled, record.version} == {false, 4}
      record = record |> Ash.Changeset.for_update(:archive, %{}) |> Ash.update!()
      assert {record.archived, record.version} == {true, 5}
      record = record |> Ash.Changeset.for_update(:unarchive, %{}) |> Ash.update!()
      assert {record.archived, record.version} == {false, 6}
      assert :ok = record |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy!()
      assert [] = Ash.read!(FlagResource)
    end

    test "update cannot change the key; version is not writable" do
      record = create!(%{key: "fixed"})

      assert {:error, %Ash.Error.Invalid{}} =
               record |> Ash.Changeset.for_update(:update, %{key: "other"}) |> Ash.update()

      assert {:error, %Ash.Error.Invalid{}} =
               FlagResource
               |> Ash.Changeset.for_create(:create, %{key: "x", version: 9})
               |> Ash.create()
    end

    test "update validates the merged definition" do
      record = create!(%{key: "theme", kind: :string, variants: %{"a" => "x", "b" => "y"}})

      record =
        record
        |> Ash.Changeset.for_update(:update, %{rollout: %{"a" => 50, "b" => 50}, enabled: true})
        |> Ash.update!()

      assert record.rollout == %{"a" => 50, "b" => 50}

      assert {:error, error} =
               record
               |> Ash.Changeset.for_update(:update, %{default_variant: "zzz"})
               |> Ash.update()

      assert {:default_variant, "must be one of the flag's variants"} in field_errors(error)
      assert Ash.get!(FlagResource, record.id).version == record.version
    end

    test "validation errors surface as Ash errors on the right fields" do
      cases = [
        {%{key: "bad key"}, :key},
        {%{key: "k", kind: :string}, :variants},
        {%{key: "k", default_variant: "nope"}, :default_variant},
        {%{key: "k", off_variant: "nope"}, :off_variant},
        {%{key: "k", variants: %{"on" => 1, "off" => false}}, :variants},
        {%{key: "k", rollout: %{"on" => 10}}, :rollout},
        {%{key: "k", rules: [%{conditions: []}]}, :rules},
        {%{
           key: "k",
           rules: [
             %{variant: "on", conditions: [%{attribute: "a", operator: "nope", values: [1]}]}
           ]
         }, :rules}
      ]

      for {attrs, field} <- cases do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 FlagResource |> Ash.Changeset.for_create(:create, attrs) |> Ash.create()

        assert field in Enum.map(field_errors(error), &elem(&1, 0)),
               "#{inspect(attrs)} should fail on #{field}"
      end

      assert {:error, %Ash.Error.Invalid{}} =
               FlagResource
               |> Ash.Changeset.for_create(:create, %{kind: :weird, key: "k"})
               |> Ash.create()

      assert Ash.read!(FlagResource) == []
    end

    test "keys are unique" do
      create!(%{key: "dup"})

      assert {:error, %Ash.Error.Invalid{}} =
               FlagResource |> Ash.Changeset.for_create(:create, %{key: "dup"}) |> Ash.create()
    end

    test "by_key" do
      create!(%{key: "found"})

      assert %{key: "found"} =
               FlagResource |> Ash.Query.for_read(:by_key, %{key: "found"}) |> Ash.read_one!()

      assert nil == FlagResource |> Ash.Query.for_read(:by_key, %{key: "nope"}) |> Ash.read_one!()
    end
  end

  describe "audit" do
    test "every write records an entry with the actor and before/after snapshots" do
      actor = struct(User, id: Ash.UUID.generate(), email: "admin@acme.com")
      record = create!(%{key: "audited"}, actor: actor)
      record = record |> Ash.Changeset.for_update(:enable, %{}, actor: actor) |> Ash.update!()

      record =
        record
        |> Ash.Changeset.for_update(:update, %{description: "x"}, actor: %{id: 42})
        |> Ash.update!()

      :ok = record |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy!()

      entries =
        FlagAudit |> Ash.Query.sort(version: :asc, inserted_at: :asc) |> Ash.read!(page: false)

      assert Enum.map(entries, & &1.action) == ["create", "enable", "update", "destroy"]
      assert Enum.all?(entries, &(&1.flag_key == "audited"))

      [created, enabled, updated, destroyed] = entries
      assert created.actor_id == actor.id
      assert created.actor_type == inspect(User)
      assert created.before == nil
      assert created.after["enabled"] == false
      assert created.version == 1

      assert enabled.before["enabled"] == false
      assert enabled.after["enabled"] == true
      assert enabled.version == 2

      assert {updated.actor_id, updated.actor_type} == {"42", "map"}
      assert destroyed.after == nil
      assert destroyed.actor_id == nil
      assert destroyed.actor_type == nil
      assert destroyed.before["description"] == "x"
    end

    test "non-map actors are recorded without an id" do
      create!(%{key: "sys"}, actor: "system")
      assert [%{actor_id: nil, actor_type: "map"}] = Ash.read!(FlagAudit, page: false)
    end

    test "failed writes record nothing" do
      record = create!(%{key: "a"})

      {:error, _} =
        record |> Ash.Changeset.for_update(:update, %{default_variant: "nope"}) |> Ash.update()

      assert [%{action: "create"}] = Ash.read!(FlagAudit, page: false)
    end

    test "resources without an audit resource record nothing" do
      CustomFlag |> Ash.Changeset.for_create(:create, %{key: "k"}) |> Ash.create!()
      assert Ash.read!(FlagAudit, page: false) == []
    end
  end

  describe "calculations" do
    setup do
      create!(%{
        key: "theme",
        kind: :string,
        enabled: true,
        variants: %{"a" => "classic", "b" => "neo", "c" => "admin"},
        default_variant: "a",
        rules: [
          %{
            id: "admins",
            conditions: [%{attribute: "actor.admin", operator: :eq, values: [true]}],
            variant: "c"
          },
          %{
            id: "nl",
            conditions: [%{attribute: "country", operator: :eq, values: ["NL"]}],
            variant: "b"
          },
          %{
            id: "vip",
            conditions: [%{attribute: "targeting_key", operator: :eq, values: ["vip"]}],
            variant: "b"
          }
        ]
      })

      :ok
    end

    test "evaluation for the actor of the read, with arguments" do
      admin = struct(User, id: Ash.UUID.generate(), admin: true)

      assert %{
               evaluation: %{
                 value: "classic",
                 variant: "a",
                 reason: "DEFAULT",
                 rule_id: nil,
                 version: 1,
                 key: "theme"
               }
             } =
               FlagResource |> Ash.Query.load(:evaluation) |> Ash.read_one!()

      assert %{evaluation: %{value: "admin", reason: "TARGETING_MATCH", rule_id: "admins"}} =
               FlagResource |> Ash.Query.load(:evaluation) |> Ash.read_one!(actor: admin)

      assert %{evaluation: %{value: "neo", rule_id: "nl"}} =
               FlagResource
               |> Ash.Query.load(evaluation: %{attributes: %{"country" => "NL"}})
               |> Ash.read_one!()

      assert %{evaluation: %{value: "neo", rule_id: "vip"}} =
               FlagResource
               |> Ash.Query.load(evaluation: %{targeting_key: "vip"})
               |> Ash.read_one!()
    end

    test "evaluation of archived and disabled flags" do
      record = Ash.read_one!(FlagResource)
      record |> Ash.Changeset.for_update(:disable, %{}) |> Ash.update!()

      assert %{evaluation: %{reason: "DISABLED", value: "classic"}} =
               FlagResource |> Ash.Query.load(:evaluation) |> Ash.read_one!()

      Ash.read_one!(FlagResource) |> Ash.Changeset.for_update(:archive, %{}) |> Ash.update!()

      assert %{evaluation: %{reason: "ERROR", error: "FLAG_NOT_FOUND", value: nil}} =
               FlagResource |> Ash.Query.load(:evaluation) |> Ash.read_one!()
    end

    test "change_payload" do
      assert %{change_payload: %{key: "theme", version: 1, enabled: true, archived: false}} =
               FlagResource |> Ash.Query.load(:change_payload) |> Ash.read_one!()
    end
  end

  describe "generic actions" do
    setup do
      create!(%{
        key: "beta",
        enabled: true,
        rules: [
          %{
            id: "nl",
            conditions: [%{attribute: "country", operator: :eq, values: ["NL"]}],
            variant: "off"
          }
        ]
      })

      create!(%{key: "old", enabled: true})

      Ash.read_one!(FlagResource |> Ash.Query.filter(key == "old"))
      |> Ash.Changeset.for_update(:archive, %{})
      |> Ash.update!()

      :ok
    end

    defp run(action, args, opts \\ []) do
      FlagResource |> Ash.ActionInput.for_action(action, args, opts) |> Ash.run_action()
    end

    test "without a bound instance they read the resource directly" do
      assert AshFeatureFlags.Resource.Actions.Support.instance(FlagResource) == nil

      assert {:ok, %{key: "beta", value: true, reason: "DEFAULT"}} =
               run(:evaluate, %{key: "beta"})

      assert {:ok, %{value: false, rule_id: "nl"}} =
               run(:evaluate, %{key: "beta", context: %{"country" => "NL"}})

      assert {:ok, %{error: "FLAG_NOT_FOUND"}} = run(:evaluate, %{key: "nope"})
      assert {:ok, %{error: "FLAG_NOT_FOUND"}} = run(:evaluate, %{key: "old"})

      assert {:ok, [%{key: "beta", value: false}]} =
               run(:evaluate_all, %{context: %{"country" => "NL"}})

      assert {:ok, [%{key: "beta", value: true}]} = run(:evaluate_all, %{})
    end

    test "with a bound instance they evaluate through it (overrides, cache)" do
      start_supervised!(
        {AshInstance,
         store: {AshFeatureFlags.Store.Ash, resource: FlagResource},
         cache: AshFeatureFlags.Cache.ETS}
      )

      assert AshFeatureFlags.Resource.Actions.Support.instance(FlagResource) == AshInstance
      assert AshInstance in AshFeatureFlags.Resource.instances(FlagResource)

      AshFeatureFlags.Testing.override(AshInstance, :beta, "overridden")
      assert {:ok, %{value: "overridden", variant: "override"}} = run(:evaluate, %{key: "beta"})
      AshFeatureFlags.Testing.clear(AshInstance)

      assert {:ok, %{value: false, rule_id: "nl"}} =
               run(:evaluate, %{key: "beta", context: %{"country" => "NL"}})

      assert {:ok, [%{key: "beta", value: true}]} = run(:evaluate_all, %{})

      stop_supervised!(AshInstance)
      refute AshInstance in AshFeatureFlags.Resource.instances(FlagResource)
    end

    test "a stale binding (instance not running) falls back to direct reads" do
      AshFeatureFlags.Resource.bind(FlagResource, SecondInstance)
      on_exit(fn -> AshFeatureFlags.Resource.unbind(FlagResource, SecondInstance) end)
      assert AshFeatureFlags.Resource.Actions.Support.instance(FlagResource) == nil
      assert {:ok, %{value: true}} = run(:evaluate, %{key: "beta"})
    end

    test "the actor reaches the context" do
      create!(%{
        key: "admins",
        enabled: true,
        default_variant: "off",
        rules: [
          %{
            conditions: [%{attribute: "actor.admin", operator: :eq, values: [true]}],
            variant: "on"
          }
        ]
      })

      admin = struct(User, id: Ash.UUID.generate(), admin: true)
      assert {:ok, %{value: true}} = run(:evaluate, %{key: "admins"}, actor: admin)
      assert {:ok, %{value: false}} = run(:evaluate, %{key: "admins"})
    end
  end

  describe "notifier" do
    setup do
      start_supervised!(
        {AshInstance,
         store: {AshFeatureFlags.Store.Ash, resource: FlagResource},
         cache: AshFeatureFlags.Cache.ETS}
      )

      AshInstance.subscribe()
      :ok
    end

    test "publishes created/updated/deleted events after success, invalidating the cache" do
      record = create!(%{key: "n", enabled: false})

      assert_receive {:ash_feature_flags, AshInstance,
                      %Event{type: :created, key: "n", version: 1, flag: %Flag{key: "n"}}}

      refute AshInstance.enabled?(:n)

      record = record |> Ash.Changeset.for_update(:enable, %{}) |> Ash.update!()

      assert_receive {:ash_feature_flags, AshInstance,
                      %Event{type: :updated, key: "n", version: 2}}

      assert AshInstance.enabled?(:n)

      record = record |> Ash.Changeset.for_update(:archive, %{}) |> Ash.update!()

      assert_receive {:ash_feature_flags, AshInstance,
                      %Event{type: :updated, version: 3, flag: %Flag{archived: true}}}

      assert %{error: :flag_not_found} = AshInstance.evaluate(:n)

      :ok = Ash.destroy!(record)

      assert_receive {:ash_feature_flags, AshInstance,
                      %Event{type: :deleted, key: "n", version: 4, flag: nil}}
    end

    test "failed writes publish nothing" do
      {:error, _} =
        FlagResource |> Ash.Changeset.for_create(:create, %{key: "bad key"}) |> Ash.create()

      record = create!(%{key: "ok"})
      assert_receive {:ash_feature_flags, AshInstance, %Event{type: :created}}

      {:error, _} =
        record |> Ash.Changeset.for_update(:update, %{default_variant: "x"}) |> Ash.update()

      refute_receive {:ash_feature_flags, AshInstance, _}, 50
    end

    test "publishes to every bound instance, and only to running ones" do
      start_supervised!(
        {SecondInstance, store: {AshFeatureFlags.Store.Ash, resource: FlagResource}}
      )

      SecondInstance.subscribe()
      create!(%{key: "both"})
      assert_receive {:ash_feature_flags, AshInstance, %Event{key: "both"}}
      assert_receive {:ash_feature_flags, SecondInstance, %Event{key: "both"}}

      stop_supervised!(SecondInstance)
      create!(%{key: "one"})
      assert_receive {:ash_feature_flags, AshInstance, %Event{key: "one"}}
      refute_received {:ash_feature_flags, SecondInstance, _}
    end

    test "notifications for other action types are ignored" do
      notification = %Ash.Notifier.Notification{
        resource: FlagResource,
        action: %Ash.Resource.Actions.Read{name: :read, type: :read},
        data: %{key: "x", version: 1}
      }

      assert :ok = AshFeatureFlags.Resource.Notifier.notify(notification)
      refute AshFeatureFlags.Resource.Notifier.requires_original_data?(FlagResource, :update)
      refute_received {:ash_feature_flags, _, _}
    end

    test "nothing is published for resources no instance reads" do
      CustomFlag |> Ash.Changeset.for_create(:create, %{key: "c"}) |> Ash.create!()
      refute_received {:ash_feature_flags, _, _}
    end

    test "Instance.put_flag/delete_flag go through the resource actions" do
      assert {:ok, %Flag{key: "via", version: 1, enabled: true}} =
               AshInstance.put_flag(%{key: "via", enabled: true})

      assert_receive {:ash_feature_flags, AshInstance, %Event{type: :created, key: "via"}}

      assert {:ok, %Flag{version: 2, description: "d"}} =
               AshInstance.put_flag(key: "via", description: "d")

      assert_receive {:ash_feature_flags, AshInstance, %Event{type: :updated, key: "via"}}

      assert {:error, %Ash.Error.Invalid{}} =
               AshInstance.put_flag(key: "via", default_variant: "zzz")

      assert :ok = AshInstance.delete_flag(:via)
      assert_receive {:ash_feature_flags, AshInstance, %Event{type: :deleted}}
      assert {:error, :not_found} = AshInstance.delete_flag(:via)
    end
  end

  describe "verifiers" do
    test "an identity on [:key] is required" do
      errors =
        dsl_errors do
          Code.compile_string("""
          defmodule Elixir.AshFeatureFlags.Test.Core.NoKeyIdentity do
            use Ash.Resource,
              domain: AshFeatureFlags.Test.Core.Domain,
              data_layer: Ash.DataLayer.Ets,
              extensions: [AshFeatureFlags.Resource]

            identities do
              identity :unique_key, [:id], pre_check_with: AshFeatureFlags.Test.Core.Domain
            end
          end
          """)
        end

      assert [{AshFeatureFlags.Test.Core.NoKeyIdentity, [%Spark.Error.DslError{} = error]}] =
               errors

      assert error.message =~ "requires an identity on [:key]"
      assert error.path == [:identities]
    end

    test "audit_resource must use AshFeatureFlags.AuditResource" do
      errors =
        dsl_errors do
          Code.compile_string("""
          defmodule Elixir.AshFeatureFlags.Test.Core.BadAudit do
            use Ash.Resource,
              domain: AshFeatureFlags.Test.Core.Domain,
              data_layer: Ash.DataLayer.Ets,
              extensions: [AshFeatureFlags.Resource]

            feature_flags do
              audit_resource AshFeatureFlags.Test.User
            end
          end
          """)
        end

      assert [{AshFeatureFlags.Test.Core.BadAudit, [%Spark.Error.DslError{} = error]}] = errors
      assert error.message =~ "must use the AshFeatureFlags.AuditResource extension"
      assert error.path == [:feature_flags, :audit_resource]
    end

    test "required attributes must exist" do
      errors =
        dsl_errors do
          Code.compile_string("""
          defmodule Elixir.AshFeatureFlags.Test.Core.NotAFlag do
            use Ash.Resource, domain: AshFeatureFlags.Test.Core.Domain, data_layer: Ash.DataLayer.Ets

            attributes do
              uuid_primary_key :id
            end
          end

          defmodule Elixir.AshFeatureFlags.Test.Core.VerifyDirect do
            def run do
              AshFeatureFlags.Resource.Verifiers.VerifyFlagFields.verify(
                AshFeatureFlags.Test.Core.NotAFlag.spark_dsl_config()
              )
            end
          end
          """)
        end

      assert errors == []

      assert {:error, %Spark.Error.DslError{message: message, path: [:attributes]}} =
               apply(AshFeatureFlags.Test.Core.VerifyDirect, :run, [])

      assert message =~ "requires the attributes"
    end

    test "a valid resource compiles cleanly" do
      errors =
        dsl_errors do
          Code.compile_string("""
          defmodule Elixir.AshFeatureFlags.Test.Core.CleanFlag do
            use Ash.Resource,
              domain: AshFeatureFlags.Test.Core.Domain,
              data_layer: Ash.DataLayer.Ets,
              extensions: [AshFeatureFlags.Resource]

            feature_flags do
              audit_resource AshFeatureFlags.Test.FlagAudit
              actor_id_field :email
            end
          end
          """)
        end

      assert errors == []

      assert AshFeatureFlags.Resource.Info.feature_flags_actor_id_field!(
               AshFeatureFlags.Test.Core.CleanFlag
             ) == :email
    end
  end

  describe "Store.Ash" do
    test "init rejects resources without the extension" do
      assert_raise ArgumentError, ~r/does not use the AshFeatureFlags.Resource extension/, fn ->
        AshFeatureFlags.Store.Ash.init(resource: User, instance: AshInstance)
      end
    end

    test "reads, archived flags, tenants and a custom read action" do
      create!(%{key: "a", enabled: true})

      start_supervised!(
        {AshInstance,
         store: {AshFeatureFlags.Store.Ash, resource: FlagResource, read_action: :read}}
      )

      rt = Instance.runtime!(AshInstance)
      assert rt.store_state.read_action == :read
      assert rt.capabilities == [:list, :write, :local_evaluation]
      assert {:ok, %Flag{key: "a", source: :ash}} = AshInstance.get_flag(:a)
      assert {:ok, [%Flag{key: "a"}]} = AshInstance.list_flags()
      assert {:error, :not_found} = AshInstance.get_flag(:b)
      assert {:error, :not_found} = AshFeatureFlags.Store.Ash.fetch_flag(rt.store_state, "b", nil)
    end
  end
end
