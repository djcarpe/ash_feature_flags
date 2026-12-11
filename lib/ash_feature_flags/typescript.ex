defmodule AshFeatureFlags.TypeScript.JSONValue do
  @moduledoc """
  Any JSON value, for evaluations sent through ash_typescript RPC.

  Same values as `AshFeatureFlags.Types.JSONValue`, but not map-like:
  ash_typescript 0.20 (through ash_rpc 0.2) treats every type with
  `storage_type :map` as a map with fields and refuses one without declared
  fields, even with a `typescript_type/0` or a `scalar` declaration. This type
  is only meant for action returns and calculation values, not for
  attributes.

      Ash.Type.cast_input(AshFeatureFlags.TypeScript.JSONValue, %{"max" => 10}, [])
      #=> {:ok, %{"max" => 10}}
  """
  use Ash.Type

  @impl true
  def storage_type(_), do: :jsonb

  @impl true
  def cast_input(value, constraints),
    do: AshFeatureFlags.Types.JSONValue.cast_input(value, constraints)

  @impl true
  def cast_stored(value, _), do: {:ok, value}

  @impl true
  def dump_to_native(value, _), do: {:ok, value}

  @impl true
  def equal?(a, b), do: a == b

  @doc false
  def graphql_type(_), do: :json
  @doc false
  def graphql_input_type(_), do: :json

  @doc "The TypeScript type ash_typescript uses for the value."
  @spec typescript_type() :: String.t()
  def typescript_type,
    do: "boolean | number | string | null | Array<unknown> | { [key: string]: unknown }"
end

defmodule AshFeatureFlags.TypeScript.Evaluation do
  @moduledoc """
  `AshFeatureFlags.Types.EvaluationResult` with a value type ash_typescript
  can generate (`AshFeatureFlags.TypeScript.JSONValue`). Returned by the
  `evaluate` / `evaluate_all` actions and the `evaluation` calculation that
  `AshFeatureFlags.TypeScript.actions/0` and `calculations/0` define.

      Ash.Type.cast_input(AshFeatureFlags.TypeScript.Evaluation, %{key: "k", value: true, reason: "STATIC"}, [])
  """
  use Ash.Type.NewType,
    subtype_of: :map,
    constraints: [
      fields: [
        key: [type: :string, allow_nil?: false],
        value: [type: AshFeatureFlags.TypeScript.JSONValue, allow_nil?: true],
        variant: [type: :string, allow_nil?: true],
        reason: [type: :string, allow_nil?: false],
        rule_id: [type: :string, allow_nil?: true],
        version: [type: :integer, allow_nil?: true],
        error: [type: :string, allow_nil?: true],
        error_message: [type: :string, allow_nil?: true]
      ]
    ]

  @doc false
  def graphql_type(_), do: :feature_flag_evaluation
end

if Code.ensure_loaded?(AshTypescript) do
  defmodule AshFeatureFlags.TypeScript do
    @moduledoc """
    [ash_typescript](https://hexdocs.pm/ash_typescript) (0.20) integration for a
    flag resource (one that uses `AshFeatureFlags.Resource`): typed RPC functions
    for `evaluate`, `evaluate_all` and `read`, and a typed Phoenix channel for
    flag change events.

    The helpers are macros that expand to plain ash_typescript / Ash DSL, so the
    result is exactly what you would write by hand and codegen sees nothing
    special.

    ## Why the resource needs `actions/0` and `calculations/0`

    The stock `evaluate` / `evaluate_all` actions and `evaluation` calculation
    return `AshFeatureFlags.Types.EvaluationResult`, whose `value` field is
    `AshFeatureFlags.Types.JSONValue`. That type is stored as `:map` (it wraps
    scalars so they fit map columns), and ash_typescript 0.20 / ash_rpc 0.2
    treat every `storage_type :map` type as a map whose fields must be
    declared; a `typescript_type/0` callback or a manifest `scalar` entry is
    refused for it ("returns an undeclared custom type ... at returns →
    value"). Since a `read` RPC types every public field of the records, that
    includes the `evaluation` calculation. `actions/0` and `calculations/0`
    define the same actions and calculation (same implementation) with
    `AshFeatureFlags.TypeScript.Evaluation`, whose value type is not map-like.

    ## 1. The resource

        defmodule MyApp.FeatureFlags.Flag do
          use Ash.Resource,
            domain: MyApp.FeatureFlags,
            data_layer: AshPostgres.DataLayer,
            extensions: [AshFeatureFlags.Resource, AshTypescript.Resource],
            notifiers: [Ash.Notifier.PubSub]

          require AshFeatureFlags.TypeScript

          typescript do
            type_name "FeatureFlag"
          end

          # evaluate / evaluate_all / evaluation with a value type ash_typescript can generate
          actions do
            AshFeatureFlags.TypeScript.actions()
          end

          calculations do
            AshFeatureFlags.TypeScript.calculations()
          end

          pub_sub do
            module MyAppWeb.Endpoint
            prefix "flag_events"
            # flag_created / flag_updated / flag_destroyed on "flag_events:all"
            AshFeatureFlags.TypeScript.publish_flag_changes()
          end
        end

    ## 2. The domain (typed RPC)

        defmodule MyApp.FeatureFlags do
          use Ash.Domain, extensions: [AshTypescript.Rpc]
          require AshFeatureFlags.TypeScript

          typescript_rpc do
            resource MyApp.FeatureFlags.Flag do
              # evaluateFlag, evaluateFlags, listFlags
              AshFeatureFlags.TypeScript.flag_rpc_actions()
            end
          end

          resources do
            resource MyApp.FeatureFlags.Flag
          end
        end

    ## 3. The typed channel

        defmodule MyAppWeb.FlagEventsChannel do
          use AshFeatureFlags.TypeScript.Channel, resource: MyApp.FeatureFlags.Flag
        end

        # in the socket
        channel "flag_events:*", MyAppWeb.FlagEventsChannel

    ## 4. The manifest

        defmodule MyAppWeb.AshTypescriptManifest do
          use AshTypescript.Manifest,
            otp_app: :my_app,
            domains: [MyApp.FeatureFlags],
            typed_channels: [MyAppWeb.FlagEventsChannel]
        end

    Then `mix ash_typescript.codegen` generates `evaluateFlag`, `evaluateFlags`
    and `listFlags` RPC functions and `createFlagEventsChannel` /
    `onFlagEventsChannelMessages` for the change events. Each event's payload is
    `AshFeatureFlags.Types.ChangePayload` (`key`, `version`, `enabled`,
    `archived`): re-evaluate (or let the `AshFeatureFlags.Plug.SSE` /
    `AshFeatureFlags.Phoenix.Channel` transports do it) after one arrives.
    """

    @doc """
    Defines the flag resource's `evaluate` and `evaluate_all` actions with
    `AshFeatureFlags.TypeScript.Evaluation` as the return type; use it inside
    the resource's `actions` section.

    They run the same implementation as the actions `AshFeatureFlags.Resource`
    adds (which it then skips, as it only adds missing actions). The stock
    actions return `AshFeatureFlags.Types.EvaluationResult`, whose `value` is
    map-like for ash_typescript 0.20 and so can't be an RPC return type.
    """
    defmacro actions do
      quote do
        action :evaluate, AshFeatureFlags.TypeScript.Evaluation do
          description "Evaluates one flag for the actor and the given context."
          argument :key, :string, allow_nil?: false
          argument :context, :map, allow_nil?: true
          run AshFeatureFlags.Resource.Actions.Evaluate
        end

        action :evaluate_all, {:array, AshFeatureFlags.TypeScript.Evaluation} do
          description "Evaluates every flag for the actor and the given context."
          argument :context, :map, allow_nil?: true
          run AshFeatureFlags.Resource.Actions.EvaluateAll
        end
      end
    end

    @doc """
    Defines the flag resource's `evaluation` calculation with
    `AshFeatureFlags.TypeScript.Evaluation` as its type; use it inside the
    resource's `calculations` section. Needed for typed RPC on `read`:
    ash_typescript types every public field of the records a read returns.
    """
    defmacro calculations do
      quote do
        calculate :evaluation,
                  AshFeatureFlags.TypeScript.Evaluation,
                  AshFeatureFlags.Resource.Calculations.Evaluate do
          description "The flag evaluated for the actor of the read (and the optional arguments)."
          public? true
          argument :targeting_key, :string, allow_nil?: true
          argument :attributes, :map, allow_nil?: true
        end
      end
    end

    @doc """
    Adds the RPC actions of a flag resource; use it inside a
    `typescript_rpc do resource ... do ... end end` block of the domain.

    ## Options

      * `:evaluate` - the RPC name of the `:evaluate` action (default `:evaluate_flag`)
      * `:evaluate_all` - the RPC name of `:evaluate_all` (default `:evaluate_flags`)
      * `:read` - the RPC name of `:read` (default `:list_flags`)

    Pass `false` for an action to leave it out.
    """
    defmacro flag_rpc_actions(opts \\ []) do
      actions = [evaluate: :evaluate_flag, evaluate_all: :evaluate_flags, read: :list_flags]

      for {action, default} <- actions, name = Keyword.get(opts, action, default), name do
        quote do
          rpc_action(unquote(name), unquote(action))
        end
      end
    end

    @doc """
    Adds Ash PubSub publications for flag writes, with the `change_payload`
    calculation as the (typed) payload; use it inside the resource's `pub_sub`
    section (which sets `module` and `prefix`).

    ## Options

      * `:topic` - the topic suffix (default `"all"`, so with `prefix
        "flag_events"` the topic is `"flag_events:all"`)
      * `:events` - event names by action type (defaults
        `[create: "flag_created", update: "flag_updated", destroy: "flag_destroyed"]`)
    """
    defmacro publish_flag_changes(opts \\ []) do
      topic = Keyword.get(opts, :topic, "all")

      events =
        Keyword.merge(
          [create: "flag_created", update: "flag_updated", destroy: "flag_destroyed"],
          Keyword.get(opts, :events, [])
        )

      for {type, event} <- events do
        quote do
          publish_all unquote(type), [unquote(topic)],
            event: unquote(event),
            public?: true,
            transform: :change_payload
        end
      end
    end

    @doc false
    def default_events, do: ["flag_created", "flag_updated", "flag_destroyed"]
  end

  if Code.ensure_loaded?(Phoenix.Channel) do
    defmodule AshFeatureFlags.TypeScript.Channel do
      @moduledoc """
      A Phoenix channel with an ash_typescript `typed_channel` for the change
      events of a flag resource (see `AshFeatureFlags.TypeScript`).

          defmodule MyAppWeb.FlagEventsChannel do
            use AshFeatureFlags.TypeScript.Channel,
              resource: MyApp.FeatureFlags.Flag,
              topic: "flag_events:*"
          end

      ## Options

        * `:resource` (required) - the flag resource
        * `:topic` - the channel topic pattern (default `"flag_events:*"`); it
          must match the resource's `pub_sub` prefix
        * `:events` - the event names (default `["flag_created", "flag_updated",
          "flag_destroyed"]`, as published by
          `AshFeatureFlags.TypeScript.publish_flag_changes/1`)
        * `:authorize` - `fn topic, params, socket -> boolean end` (or `{m, f, a}`
          called with those three prepended); the default allows every join

      `join/3` is overridable. The channel subscribes the socket to its topic
      on join, so Ash PubSub broadcasts reach the client.
      """

      @doc false
      defmacro __using__(opts) do
        resource = Keyword.fetch!(opts, :resource)
        topic = Keyword.get(opts, :topic, "flag_events:*")
        events = Keyword.get(opts, :events, AshFeatureFlags.TypeScript.default_events())
        authorize = Keyword.get(opts, :authorize)

        publishes =
          for event <- events do
            quote do: publish(unquote(String.to_atom(event)))
          end

        quote do
          use Phoenix.Channel
          use AshTypescript.TypedChannel

          typed_channel do
            topic(unquote(topic))

            resource unquote(resource) do
              (unquote_splicing(publishes))
            end
          end

          @impl Phoenix.Channel
          def join(topic, params, socket) do
            AshFeatureFlags.TypeScript.Channel.join(unquote(authorize), topic, params, socket)
          end

          defoverridable join: 3
        end
      end

      @doc """
      The default `join/3`: `{:ok, socket}` when `authorize` (`nil`, a
      3-arity function or `{m, f, a}`) allows the join, else
      `{:error, %{reason: "unauthorized"}}`.
      """
      @spec join(term(), String.t(), map(), Phoenix.Socket.t()) ::
              {:ok, Phoenix.Socket.t()} | {:error, map()}
      def join(authorize, topic, params, socket) do
        if authorized?(authorize, topic, params, socket),
          do: {:ok, socket},
          else: {:error, %{reason: "unauthorized"}}
      end

      defp authorized?(nil, _topic, _params, _socket), do: true

      defp authorized?(fun, topic, params, socket) when is_function(fun, 3),
        do: fun.(topic, params, socket) == true

      defp authorized?({m, f, a}, topic, params, socket),
        do: apply(m, f, [topic, params, socket | a]) == true
    end
  end
end
