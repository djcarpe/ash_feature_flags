# Feature flags over GraphQL

Front-ends that talk GraphQL can read flags, manage them and react to changes
without polling. There are two complementary routes, and most apps use both:

| | Native ash_graphql | `AshFeatureFlags.GraphQL` |
|---|---|---|
| Works with | flags stored in an Ash resource | every store (Ash, LaunchDarkly, Unleash, OFREP, memory, ...) |
| Queries | list/get the flag records, `evaluation` field, `evaluate`/`evaluate_all` actions | `featureFlags`, `featureFlag` |
| Mutations | create/update/enable/disable/archive/destroy | none (flags are managed where they live) |
| Subscriptions | `subscribe` in the resource DSL, published by ash_graphql's notifier | `featureFlagEvents`, `featureFlagChanged`, published by `AshFeatureFlags.Propagation.Absinthe` |
| Per-user values | select `evaluation { ... }` | `featureFlagChanged` evaluates for the subscriber |

Both evaluate for the actor of the GraphQL request or socket, so a rule such as
`actor.plan eq "pro"` gives every user their own value.

## 1. The flag resource in ash_graphql

Add `AshGraphql.Resource` next to `AshFeatureFlags.Resource`. Everything the
flag extension injects (attributes, actions, the `evaluation` calculation) is
available to the `graphql` DSL:

```elixir
defmodule MyApp.FeatureFlags.Flag do
  use Ash.Resource,
    domain: MyApp.FeatureFlags,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshFeatureFlags.Resource, AshGraphql.Resource]

  postgres do
    table "feature_flags"
    repo MyApp.Repo
  end

  graphql do
    type :feature_flag

    queries do
      list :list_feature_flags, :read, paginate_with: nil
      get :feature_flag_by_key, :read, identity: :unique_key
      action :evaluate_feature_flag, :evaluate
      action :evaluate_feature_flags, :evaluate_all
    end

    mutations do
      create :create_feature_flag, :create
      update :update_feature_flag, :update, identity: :unique_key
      update :enable_feature_flag, :enable, identity: :unique_key
      update :disable_feature_flag, :disable, identity: :unique_key
      update :archive_feature_flag, :archive, identity: :unique_key
      destroy :destroy_feature_flag, :destroy, identity: :unique_key
    end

    subscriptions do
      pubsub MyAppWeb.Endpoint

      subscribe :feature_flag_record_changed do
        action_types [:create, :update, :destroy]
      end
    end
  end
end
```

`identity: :unique_key` makes the mutations take the flag `key` instead of the
record id, which is what clients know.

Pick names that do not collide with `AshFeatureFlags.GraphQL` if you also
import it (section 3): it defines the `featureFlags` and `featureFlag` queries
and the `featureFlagChanged` subscription, hence `listFeatureFlags` and
`featureFlagRecordChanged` above.

The domain needs `AshGraphql.Domain` and the schema `use AshGraphql`:

```elixir
defmodule MyApp.FeatureFlags do
  use Ash.Domain, extensions: [AshGraphql.Domain]

  resources do
    resource MyApp.FeatureFlags.Flag
  end
end
```

### Types

`AshFeatureFlags.Types.EvaluationResult` (the return type of `evaluate`,
`evaluate_all` and `evaluation`) becomes the object type
`FeatureFlagEvaluation`:

```graphql
type FeatureFlagEvaluation {
  key: String!
  value: Json          # any JSON value: true, "modern", 42, {"max": 3}
  variant: String
  reason: String!      # STATIC, DEFAULT, TARGETING_MATCH, SPLIT, DISABLED, CACHED, ERROR
  ruleId: String
  version: Int
  error: String        # FLAG_NOT_FOUND, TYPE_MISMATCH, PROVIDER_ERROR, GENERAL
  errorMessage: String
}
```

Map attributes (`variants`, `rollout`, `rules`, `metadata`) and map arguments
(`context` of the evaluate actions, `attributes` of `evaluation`) use
ash_graphql's JSON type, which is `JsonString` unless you set
`config :ash_graphql, :json_type, :json`. Either way the value is sent as a
JSON-encoded string.

### Queries

```graphql
# every flag, each evaluated for the current user
{
  listFeatureFlags(sort: [{field: KEY}]) {
    key enabled version
    evaluation { value variant reason }
  }
}

# calculation arguments: attributes and targeting key
query($attrs: JsonString) {
  featureFlagByKey(key: "eu_banner") {
    evaluation(attributes: $attrs) { value reason ruleId }
  }
}
# variables: {"attrs": "{\"country\": \"NL\"}"}

# the generic actions
query {
  evaluateFeatureFlag(key: "checkout", context: "{\"targetingKey\": \"device-42\"}") { value variant reason }
  evaluateFeatureFlags { key value }
}
```

The `context` argument adds attributes and an optional `targetingKey`; the
actor and tenant always come from the request (set by `AshGraphql.Plug`, see
below), so a client cannot impersonate another user. When an instance reads
from the resource, `evaluate`/`evaluate_all` go through it (cache, test
overrides, telemetry); otherwise they read the resource directly.

### Mutations

```graphql
mutation {
  createFeatureFlag(input: {
    key: "new_nav"
    defaultVariant: "off"
    rules: ["{\"id\":\"pro\",\"conditions\":[{\"attribute\":\"actor.plan\",\"operator\":\"eq\",\"values\":[\"pro\"]}],\"variant\":\"on\"}"]
  }) {
    result { key version evaluation { value } }
    errors { message fields }
  }
}

mutation { enableFeatureFlag(key: "new_nav") { result { version enabled } errors { message } } }
mutation { archiveFeatureFlag(key: "new_nav") { result { archived } } }
mutation { destroyFeatureFlag(key: "new_nav") { result { key } } }
```

Invalid definitions (a default variant that does not exist, weights that do
not sum to 100, an unknown operator) come back in `errors` with the offending
`fields`. Every successful write bumps `version`, invalidates caches and
propagates to every node through the resource's notifier, exactly as writes
from Elixir do. Protect the mutations with Ash policies on the resource.

### The actor

Put the current user in the Absinthe context the Ash way:

```elixir
pipeline :graphql do
  plug :fetch_session
  plug MyAppWeb.LoadUser            # calls Ash.PlugHelpers.set_actor(conn, user)
  plug AshGraphql.Plug              # copies actor and tenant into the Absinthe context
end

scope "/" do
  pipe_through :graphql
  forward "/gql", Absinthe.Plug, schema: MyAppWeb.Schema
end
```

## 2. Native subscriptions (Ash-backed flags)

ash_graphql's notifier publishes after every create/update/destroy, and
Absinthe fans the event out over Phoenix.PubSub, so the sockets on every node
receive it. Each subscriber's document is resolved with its own actor, so
selecting `evaluation` gives every client its own value.

Setup (see ash_graphql's subscription guide for details):

```elixir
# endpoint
defmodule MyAppWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :my_app
  use AshGraphql.Subscription.Endpoint

  socket "/socket", MyAppWeb.GraphqlSocket, websocket: true
end

# socket: authenticate and put the actor in the Absinthe context
defmodule MyAppWeb.GraphqlSocket do
  use Phoenix.Socket
  use Absinthe.Phoenix.Socket, schema: Module.concat(["MyAppWeb.Schema"])

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    with {:ok, user} <- MyApp.Accounts.user_from_token(token) do
      {:ok, Absinthe.Phoenix.Socket.put_options(socket, context: %{actor: user})}
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(_socket), do: nil
end

# application.ex, after the endpoint
children = [
  # ...
  MyAppWeb.Endpoint,
  {Absinthe.Subscription, MyAppWeb.Endpoint},
  AshGraphql.Subscription.Batcher        # optional: resolve out of band, in batches
]
```

The schema needs a `subscription` block (it may be empty):

```elixir
defmodule MyAppWeb.Schema do
  use Absinthe.Schema
  use AshGraphql, domains: [MyApp.FeatureFlags]

  query do
  end

  mutation do
  end

  subscription do
  end
end
```

A client subscribes and gets its own evaluation on every change:

```graphql
subscription {
  featureFlagRecordChanged {
    created { key version evaluation { value variant reason } }
    updated { key version evaluation { value variant reason } }
    destroyed   # the record id
  }
}
```

ash_graphql deduplicates subscriptions by actor and tenant, so users with the
same actor share one resolution. Subscriptions only follow create, update and
destroy actions; that is why `enable`, `disable` and `archive` are update
actions.

## 3. `AshFeatureFlags.GraphQL` (any store)

For flags that come from a provider, or when you want a small read-only API
instead of exposing the resource, import the notation module.

Bind it to your instance:

```elixir
defmodule MyAppWeb.Schema.FeatureFlagTypes do
  use AshFeatureFlags.GraphQL, instance: MyApp.Flags
end
```

Plain Absinthe schema:

```elixir
defmodule MyAppWeb.Schema do
  use Absinthe.Schema

  import_types MyAppWeb.Schema.FeatureFlagTypes

  query do
    import_fields :feature_flag_queries
  end

  subscription do
    import_fields :feature_flag_subscriptions
  end
end
```

ash_graphql schema: ash_graphql already defines the `Json` scalar, and it
generates `FeatureFlagEvaluation` itself when the flag resource exposes the
evaluate actions or the `evaluation` field. Leave out whatever it defines (the
definitions have the same fields, so the queries resolve into either):

```elixir
use AshGraphql, domains: [MyApp.FeatureFlags]

import_types MyAppWeb.Schema.FeatureFlagTypes, except: [:json, :feature_flag_evaluation]
```

If the schema has no `FeatureFlagEvaluation` from ash_graphql, exclude only
`:json`.

You can also `import_types AshFeatureFlags.GraphQL` directly; it then
evaluates through the instance in the Absinthe context
(`context[:ash_feature_flags_instance]`) or in
`config :ash_feature_flags, AshFeatureFlags.GraphQL, instance: MyApp.Flags`.

### What it adds

```graphql
type Query {
  featureFlags(context: Json, keys: [String!]): [FeatureFlagEvaluation!]!
  featureFlag(key: String!, context: Json): FeatureFlagEvaluation!
}

type Subscription {
  featureFlagEvents(keys: [String!]): FeatureFlagEvent!
  featureFlagChanged(keys: [String!], context: Json): FeatureFlagReevaluation!
}

type FeatureFlagEvent { id: String!, type: FeatureFlagEventType!, key: String, version: Int, at: String }
enum FeatureFlagEventType { CREATED UPDATED DELETED REFRESHED }
type FeatureFlagReevaluation { event: FeatureFlagEvent!, evaluations: [FeatureFlagEvaluation!]! }
```

* The actor comes from `context[:actor]` (what `AshGraphql.Plug` and the socket
  above set) or `context[:current_user]`; the tenant from `context[:tenant]`.
* `context` is a JSON-encoded object, as with ash_graphql's `Json` scalar:
  `"{\"country\": \"NL\", \"targetingKey\": \"device-42\"}"`. Absinthe does
  not let a scalar take a GraphQL object literal.
* `keys` returns those flags in that order; unknown keys come back with
  `error: "FLAG_NOT_FOUND"`.

### Publishing changes: `Propagation.Absinthe`

Add the adapter to the instance so every change event (Ash writes, provider
polls, `put_flag`, `refresh`) reaches the subscriptions:

```elixir
config :my_app, MyApp.Flags,
  store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
  propagation: [
    AshFeatureFlags.Propagation.PG,
    {AshFeatureFlags.Propagation.Absinthe, pubsub: MyAppWeb.Endpoint}
  ]
```

The endpoint can use `Absinthe.Phoenix.Endpoint` or
`AshGraphql.Subscription.Endpoint`; `{Absinthe.Subscription, MyAppWeb.Endpoint}`
must be running (events are skipped with a debug log until it is). Publishing
runs in a process of the adapter, not in the process that wrote the flag.

**Which node publishes.** Absinthe already distributes: one
`Absinthe.Subscription.publish/3` reaches the subscription proxies of every
node over Phoenix.PubSub, and each node runs the documents of its own sockets.
Publishing the same event from every node would deliver it several times, so
the adapter has two modes:

| `mode:` | publishes | use when |
|---|---|---|
| `:origin` (default) | once, from the node where the change happened, with `Absinthe.Subscription.publish/3`; events received from other nodes are not published again | all GraphQL nodes share the endpoint's Phoenix.PubSub (a normal Phoenix cluster) |
| `:every_node` | every event this node applies, local or remote, with `Absinthe.Subscription.Local.publish_mutation/3` (this node's sockets only) | nodes do not share a pubsub: separate clusters linked by `Propagation.Redis`, or a non-distributed PubSub. Configure another propagation adapter so every node receives every event |

In `:origin` mode another node may run a subscription before its own instance
has applied the change; `featureFlagChanged` therefore evaluates the flag
definition carried by the event, not the local cache.

**Scoping.** Topics include the instance and the subscriber's tenant: a
subscriber of tenant `acme` never hears about another tenant's flags.
`featureFlagEvents` reveals flag keys and versions, nothing else; authenticate
the socket in `connect/3` if even that is private.

### Subscribing from a client

```graphql
# lightweight: refetch what changed
subscription {
  featureFlagEvents(keys: ["checkout", "theme"]) { key type version }
}

# ready to use: the new values for this user
subscription($context: Json) {
  featureFlagChanged(keys: ["checkout"], context: $context) {
    event { key type version }
    evaluations { key value variant reason }
  }
}
```

Client rules of thumb:

* Load the initial state with `featureFlags` (or `evaluateFeatureFlags`), then
  subscribe.
* Ignore an event whose `version` is lower than one you already applied for
  that key.
* `REFRESHED` means anything may have changed: refetch every flag (with
  `featureFlagChanged` the subscribed keys, or all flags, are already
  re-evaluated in `evaluations`).
* `DELETED` comes with an evaluation whose `error` is `FLAG_NOT_FOUND`; fall
  back to your default.

## 4. Testing

Queries and mutations run with `Absinthe.run/3`:

```elixir
test "pro users get the new checkout" do
  {:ok, %{data: data}} =
    Absinthe.run(~s|{ featureFlag(key: "checkout") { value } }|, MyAppWeb.Schema,
      context: %{actor: pro_user}
    )

  assert data["featureFlag"]["value"] == true
end
```

`AshFeatureFlags.Testing.override/3` works here too: the query runs in the
test process.

Subscriptions are tested over the real channel with `Phoenix.ChannelTest`:

```elixir
use MyAppWeb.ChannelCase
import Phoenix.ChannelTest

test "subscribers get their own evaluation" do
  {:ok, socket} =
    MyAppWeb.GraphqlSocket
    |> socket(nil, absinthe: %{schema: MyAppWeb.Schema, opts: [context: %{actor: pro_user}]})
    |> Absinthe.Phoenix.SubscriptionTest.join_absinthe()

  ref =
    Absinthe.Phoenix.SubscriptionTest.push_doc(socket, """
    subscription { featureFlagChanged(keys: ["checkout"]) { evaluations { value } } }
    """)

  assert_reply ref, :ok, %{subscriptionId: id}

  MyApp.FeatureFlags.Flag
  |> Ash.Changeset.for_create(:create, %{key: "checkout", enabled: true})
  |> Ash.create!()

  assert_push "subscription:data", %{result: %{data: data}, subscriptionId: ^id}
  assert data["featureFlagChanged"]["evaluations"] == [%{"value" => true}]
end
```

The library's own tests (`test/ash_feature_flags/graphql/`) cover both routes
against a plain Absinthe endpoint and an `AshGraphql.Subscription.Endpoint`.
