# ash_feature_flags: design plan

Status: implemented as of 0.1.0. This document is the plan the library was built from, kept up to date with the decisions taken during the build.

Versions checked against source while designing (December 2026): Elixir 1.20.5, OTP 28, Ash 3.41.0, Spark 2.7.12, AshPostgres 2.16.0, AshSqlite 0.3.1, AshGraphql 1.13.1, AshJsonApi 1.8.0, AshTypescript 0.20.0 (with `ash_rpc` 0.2), AshPhoenix 2.3.26, Phoenix 1.8.18, Phoenix LiveView 1.2.16, Igniter 0.9.0, Redix 1.10, Cachex 4.1, Nebulex 3.1, Req 0.7, OpenFeature Elixir SDK 0.1.3.

## 1. Goals

1. Feature flags whose source of truth is either an Ash resource on **any Ash data layer** (Postgres, SQLite, ETS, Mnesia, or a custom one) or a **major hosted flag provider** (LaunchDarkly, Unleash, Flagsmith, PostHog, and every OFREP-speaking service such as flagd, GO Feature Flag, Flipt and DevCycle), or any Elixir OpenFeature provider.
2. One evaluation API for all of them, with deterministic percentage rollouts and targeting rules evaluated locally when the source gives us definitions.
3. Changes reach every node of a cluster and every connected front-end quickly: BEAM clusters (`:pg`), Phoenix.PubSub, Redis/Valkey pub/sub for multi-cluster or non-distributed deployments, and API-level push for non-Elixir clients through GraphQL subscriptions, JSON (Server-Sent Events and OFREP), and TypeScript (ash_typescript typed channels plus a bundled client).
4. An optional caching engine with pluggable key-value adapters: ETS, `:persistent_term`, Redis, Valkey, Cachex, Nebulex, and a two-level tiered cache.
5. An optional LiveView management page.
6. Migrations generated the Ash way (`mix ash.codegen`) from resources the host app owns, created by an Igniter installer.
7. Everything optional is optional at compile time: the library only compiles an adapter when its backend package is present.

Non-goals: being a hosted provider's management console (provider-backed flags are read-only in the dashboard), experiment analytics, or event tracking.

## 2. Architecture overview

```
              writes (Ash actions)                              provider APIs
                     |                                                |
   +-----------------v------------------+          +-----------------v-----------------+
   | Host resource using                |          | Provider store (LaunchDarkly,     |
   | AshFeatureFlags.Resource extension |          | Unleash, Flagsmith, PostHog,      |
   |  - injected attrs/actions/calcs    |          | OFREP, OpenFeature bridge)        |
   |  - Notifier (after commit)         |          |  - Poller diffs snapshots         |
   +-----------------+------------------+          +-----------------+-----------------+
                     | change event                                   | change event
                     v                                                v
           +---------------------------------------------------------------+
           | Instance (use AshFeatureFlags)                                |
           |  config  ->  Store  ->  Cache  ->  Evaluator                  |
           |  publish(event): invalidate cache, dispatch locally,          |
           |                  broadcast through Propagation adapters       |
           +-------+----------------------+------------------------+-------+
                   |                      |                        |
         local subscribers        Propagation adapters       front-end transports
         (Registry)               PG / PhoenixPubSub /       SSE plug, OFREP plug,
          - LiveView dashboard    Redis / Absinthe           Phoenix channel,
          - SSE / channel procs   (remote nodes apply        ash_graphql subscriptions,
          - user code             the event locally)         ash_typescript typed channel
```

### 2.1 Core data model (store-agnostic)

`AshFeatureFlags.Flag` is the normalized definition every store produces:

| field | type | notes |
|---|---|---|
| `key` | string | unique, `^[A-Za-z0-9_.:\-]+$` |
| `description` | string | |
| `enabled` | boolean | master switch; when false the `off_variant` is served |
| `kind` | `:boolean \| :string \| :number \| :json` | value type of every variant |
| `variants` | map of name => JSON value | boolean flags default to `%{"on" => true, "off" => false}` |
| `default_variant` | string | served when enabled and nothing else applies |
| `off_variant` | string | served when disabled |
| `rollout` | map of variant => weight (percent) or nil | fallthrough split |
| `rules` | list of `AshFeatureFlags.Rule` | ordered targeting rules, first match wins |
| `salt` | string | bucketing salt; defaults to the key so moving a flag between stores keeps buckets |
| `tags` | list of strings | |
| `archived` | boolean | archived flags evaluate as `:flag_not_found` |
| `version` | integer | incremented on every change; used to order events and drop stale ones |
| `metadata` | map | free-form; also carries provider-specific data |
| `source` | atom | `:ash`, `:launch_darkly`, ... (read-only flags come from providers) |

Rules (`AshFeatureFlags.Rule`):

```json
{"id": "beta", "description": "Acme staff", "match": "all",
 "conditions": [{"attribute": "email", "operator": "ends_with", "values": ["@acme.com"]},
                {"attribute": "actor.role", "operator": "in", "values": ["admin", "staff"]}],
 "variant": "on"}
{"id": "half", "conditions": [], "rollout": {"on": 50, "off": 50}, "bucket_by": "targeting_key"}
```

Operators: `eq`, `neq`, `in`, `not_in`, `contains`, `not_contains`, `starts_with`, `ends_with`, `matches` (regex), `gt`, `gte`, `lt`, `lte`, `exists`, `not_exists`, `semver_eq`, `semver_gt`, `semver_gte`, `semver_lt`, `semver_lte`, `before`, `after` (ISO-8601 datetimes). `match` is `all` (default) or `any`. Attribute paths resolve, in order, `targeting_key`, `tenant`, `actor.<path>` (map/struct access on the actor) and otherwise dotted paths into the context attributes.

Evaluation context `AshFeatureFlags.Context`: `targeting_key`, `actor`, `tenant`, `attributes`. When no targeting key is given it is derived from the actor's primary key (or `:id`).

Evaluation result `AshFeatureFlags.Evaluation`: `key`, `value`, `variant`, `reason` (OpenFeature reasons: `:static`, `:default`, `:targeting_match`, `:split`, `:disabled`, `:cached`, `:error`), `rule_id`, `version`, `error` (`:flag_not_found`, `:type_mismatch`, `:provider_error`, `:general`), `metadata`.

### 2.2 Bucketing

Deterministic and portable so the TypeScript client and other languages can reproduce it:

```
bucket = <<n::unsigned-32, _::binary>> = sha256("#{salt}.#{bucket_value}"); n rem 100_000
```

Weights are percentages with up to three decimals (`12.345`), compared against cumulative `weight * 1000`. Variants are walked in sorted name order so the result does not depend on map ordering. Property tests check determinism, range and distribution (chi-square tolerance over 20k keys).

### 2.3 Instances

```elixir
defmodule MyApp.Flags do
  use AshFeatureFlags, otp_app: :my_app
end

# config/runtime.exs
config :my_app, MyApp.Flags,
  store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
  cache: {AshFeatureFlags.Cache.Tiered,
          l1: {AshFeatureFlags.Cache.ETS, []},
          l2: {AshFeatureFlags.Cache.Redis, url: "redis://localhost:6379"}},
  propagation: [AshFeatureFlags.Propagation.PG,
                {AshFeatureFlags.Propagation.PhoenixPubSub, pubsub: MyApp.PubSub}]
```

`use AshFeatureFlags` defines a supervisor plus the public API:

- `enabled?(key, ctx \\ [])`, `value(key, default, ctx \\ [])`, `variant(key, ctx \\ [])`
- `evaluate(key, ctx \\ [])`, `evaluate_all(ctx \\ [])`
- `get_flag(key, opts)`, `list_flags(opts)`, `refresh()`, `publish(event)`
- `subscribe(keys \\ :all)`, `unsubscribe/1` (messages arrive as `{:ash_feature_flags, MyApp.Flags, %AshFeatureFlags.Event{}}`)

Options can be given to `use`, to app config, or to the child spec, merged in that order. They are validated with `Spark.Options` at start and stored in `:persistent_term` so the hot path does no process call. `ctx` accepts `actor:`, `tenant:`, `targeting_key:`, `attributes:` or an `%AshFeatureFlags.Context{}`.

Evaluation path: `Testing` overrides (process-scoped, see 2.10) -> cache -> store -> evaluator. For stores that evaluate remotely (provider evaluates per context) the cache key includes a hash of the context and has its own shorter TTL (`evaluation_ttl`).

Errors never raise on the hot path: a failing store returns an `:error` evaluation and `value/3` returns the caller's default. Telemetry spans: `[:ash_feature_flags, :evaluate]`, `[:ash_feature_flags, :cache, :hit | :miss]`, `[:ash_feature_flags, :store, :fetch]`, `[:ash_feature_flags, :propagation, :broadcast | :receive]`.

### 2.4 Stores (`AshFeatureFlags.Store` behaviour)

```elixir
@callback init(keyword) :: {:ok, state} | {:error, term}
@callback capabilities(state) :: [:list | :write | :local_evaluation | :remote_evaluation | :watch | :actor_authorization]
@callback fetch_flag(state, key, Context.t()) :: {:ok, Flag.t()} | {:error, :not_found | term}
@callback list_flags(state, Context.t()) :: {:ok, [Flag.t()]} | {:error, term}
@callback evaluate(state, key, Context.t()) :: {:ok, Evaluation.t()} | {:error, term}   # optional
@callback children(state, instance) :: [Supervisor.child_spec()]                       # optional
```

| store | source | evaluation | change detection |
|---|---|---|---|
| `Store.Ash` | host resource on any data layer, multitenancy via `tenant` | local | Ash notifier (push) |
| `Store.Memory` | static map, for tests and defaults | local | `put/2` publishes |
| `Store.Composite` | ordered list of stores (e.g. local overrides first, LaunchDarkly second) | first that has the flag | union |
| `Provider.LaunchDarkly` | client-side evaluation endpoint (`REPORT /sdk/evalx/{client_id}/context`) and optional REST API listing (`/api/v2/flags/{project}`) | remote | poller |
| `Provider.Unleash` | Frontend API / Unleash Edge (`/api/frontend`) | remote | poller |
| `Provider.Flagsmith` | environment flags (`/api/v1/flags/`) and identity evaluation (`/api/v1/identities/`) | remote | poller |
| `Provider.PostHog` | `/flags?v=2` | remote | poller |
| `Provider.Ofrep` | OpenFeature Remote Evaluation Protocol (`/ofrep/v1/evaluate/flags[/key]`), so flagd, GO Feature Flag, Flipt, DevCycle and others | remote | poller using bulk evaluation ETag |
| `Provider.OpenFeature` | any provider registered with the Elixir OpenFeature SDK | remote | provider `configuration_changed` events |

Providers use Req, take `req_options` (so tests and users can plug `Req.Test` or retries in) and are read-only. `AshFeatureFlags.Store.Poller` lists or bulk-evaluates on an interval, hashes the result per key and publishes `:updated`/`:created`/`:deleted` events for the difference, which feeds the same propagation path as Ash writes.

### 2.5 The Ash resource extension

```elixir
defmodule MyApp.FeatureFlags.Flag do
  use Ash.Resource,
    domain: MyApp.FeatureFlags,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    audit_resource MyApp.FeatureFlags.FlagAudit   # optional
  end

  postgres do
    table "feature_flags"
    repo MyApp.Repo
  end
end
```

A transformer (ordered before Ash's `DefaultAccept`, `SetPrimaryActions`, `CachePrimaryKey`, `SetPreCheckWith`, `RequireUniqueFieldNames`) adds everything below with `Ash.Resource.Builder.add_new_*`, so anything the user declares with the same name wins:

- attributes (all `public?: true`): `id` (uuid primary key, only if no primary key exists), `key`, `description`, `enabled`, `kind`, `variants`, `default_variant`, `off_variant`, `rollout`, `rules`, `salt`, `tags`, `archived`, `version`, `metadata`, `inserted_at`, `updated_at`.
- identity `:unique_key` on `[:key]`; `pre_check?` is set automatically for data layers that cannot enforce uniqueness (ETS, Mnesia, Simple).
- actions: `:read` (primary, keyset+offset pagination optional), `:by_key` (get_by key), `:create`, `:update`, `:enable`, `:disable`, `:archive`, `:destroy`, generic `:evaluate` (args `key`, `context`) and `:evaluate_all` (arg `context`). Writes validate the definition (variants contain default/off variants, rule operators, weights sum to 100, value types match `kind`) and bump `version`. `:create` fills boolean variants when omitted.
- calculation `:evaluation` (typed map: `value`, `variant`, `reason`, `rule_id`, `version`) evaluated for the actor of the read, with optional `attributes`/`targeting_key` arguments. This is what makes ash_graphql subscriptions per-user: the subscription re-reads the changed flag through the subscriber's actor, so selecting `evaluation` gives each client its own value.
- calculation `:change_payload` (typed map: `key`, `version`, `enabled`, `archived`) used as the payload of ash_typescript typed channels.
- the notifier `AshFeatureFlags.Resource.Notifier`, persisted into `:simple_notifiers` (the same technique ash_graphql uses), so it runs after commit for every create/update/destroy, including bulk actions run with `notify?: true`.

`AshFeatureFlags.AuditResource` is a second extension that turns a resource into a change log (`flag_key`, `action`, `actor_id`, `changes`, `version`, `inserted_at`). When `audit_resource` is set, the flag resource's writes record an entry in the same transaction (an `after_action` change), and the dashboard shows the history.

Instances bind to resources at start: `Store.Ash.init/1` registers `{resource, instance}` in `:persistent_term`; the notifier looks the instances up at runtime, so there is no compile-time dependency from the resource to the instance.

### 2.6 Propagation (`AshFeatureFlags.Propagation` behaviour)

`%AshFeatureFlags.Event{id, instance, type: :created | :updated | :deleted | :refreshed, key, version, flag, origin, at}`.

`Instance.publish/2` runs on the node where the change happened: invalidate the cache keys for that flag (and the list key), dispatch to local subscribers, then call `broadcast/2` on every adapter. Adapters deliver to their peers, which call `Instance.receive_remote/2`: drop it if it came from this node or its id is in the recent-ids window (dedupe across overlapping transports, e.g. PG plus Redis), drop it if the cached version is newer, otherwise invalidate and dispatch locally. Remote receipt never re-broadcasts, so there are no loops.

| adapter | transport | use |
|---|---|---|
| `Propagation.PG` | OTP `:pg` group per instance | plain BEAM clusters (libcluster, DNS cluster), no Phoenix needed |
| `Propagation.PhoenixPubSub` | `Phoenix.PubSub.broadcast_from` | apps with Phoenix; follows whatever PubSub adapter is configured (PG2, Redis) |
| `Propagation.Redis` | Redis/Valkey `PUBLISH`/`SUBSCRIBE` on `ash_feature_flags:<instance>` | several clusters or non-distributed nodes sharing one Redis/Valkey |
| `Propagation.Absinthe` | `Absinthe.Subscription.publish/3` | pushes every event (any store, providers included) to the `featureFlagEvents` GraphQL subscription |

### 2.7 Front-end reactivity

**GraphQL (ash_graphql + Absinthe).** Two complementary routes:

1. Native resource subscriptions for Ash-backed flags. The host resource adds `graphql do subscriptions do subscribe :feature_flag_changed do action_types [:create, :update, :destroy] end end end`; ash_graphql's own notifier publishes after commit and Absinthe fans out over Phoenix.PubSub, so every node's sockets get it. Clients select `evaluation { value variant reason }` and receive their own evaluated value.
2. `AshFeatureFlags.GraphQL.Schema` (Absinthe notation) adds a `featureFlagEvents(keys: [String])` subscription and `featureFlagEvaluations(context: Json)` query that work for every store, published by `Propagation.Absinthe`. Each event resolves `evaluation` per subscriber using the socket's actor.

Generic actions `:evaluate`/`:evaluate_all` are exposed with `queries do action ... end`; their return type is `AshFeatureFlags.Types.EvaluationResult`, a typed-map NewType with `graphql_type/1`, so GraphQL gets a real object type.

**JSON (ash_json_api and plain JSON).** ash_json_api has no push transport, so the library adds plugs that sit next to the JSON:API router:

- `AshFeatureFlags.Plug.SSE`: `text/event-stream` of `flag` events, each one evaluated for the connection's context (`context: fn conn -> [actor: conn.assigns.current_user] end`), with an initial `snapshot` event, heartbeats, `Last-Event-ID` resume (versions), and optional key filters.
- `AshFeatureFlags.Plug.Ofrep`: OFREP single and bulk evaluation with ETags, so the official OpenFeature web/JS SDK's OFREP provider (polling with ETag) works against an Ash app.
- `AshFeatureFlags.Plug.Snapshot`: `GET` evaluated snapshot with `ETag` derived from flag versions, for long-poll fallbacks.
- JSON:API CRUD routes on the resource are ordinary ash_json_api DSL; the installer writes them (`base_route "/feature_flags"`, `route :post, "/evaluate", :evaluate_all`).

**TypeScript (ash_typescript).**

- RPC: the installer adds `typescript_rpc do resource Flag do rpc_action :list_feature_flags, :read; rpc_action :evaluate_feature_flags, :evaluate_all ... end end` so the generated client has typed functions.
- Typed channel: the resource gets `pub_sub do module MyAppWeb.Endpoint; prefix "feature_flags"; publish_all :create/:update/:destroy, ["changed"], event: "flag_changed", public?: true, transform: :change_payload end`, and `AshFeatureFlags.Phoenix.TypedChannel` documentation shows the `typed_channel do topic "feature_flags:*" ... end` module, so `mix ash_typescript.codegen` emits `onFlagChannelMessage(channel, "flag_changed", cb)`.
- `AshFeatureFlags.Phoenix.Channel` (any store): join `"ash_feature_flags:<instance>"`, receive `snapshot` then `flag` events evaluated for the socket's actor.
- `priv/static/ash_feature_flags.ts`: a dependency-free TypeScript client (`FeatureFlagClient`) with SSE and Phoenix-channel transports, `isEnabled`, `value`, `subscribe(key, cb)`, reconnect with `Last-Event-ID`, and the same bucketing function for offline evaluation. It is type-checked with `tsc --strict` and tested with Node's test runner.

### 2.8 Caching (`AshFeatureFlags.Cache` behaviour)

```elixir
@callback init(keyword) :: {:ok, state}
@callback children(state) :: [child_spec]
@callback get(state, key) :: {:ok, term} | :miss
@callback put(state, key, value, ttl_ms | :infinity) :: :ok
@callback delete(state, key) :: :ok
@callback clear(state) :: :ok
```

| adapter | notes |
|---|---|
| `Cache.None` | default when no cache configured; still correct, every read hits the store |
| `Cache.ETS` | owned by a supervised process, `read_concurrency`, TTL checked on read plus a periodic sweep |
| `Cache.PersistentTerm` | fastest reads; writes trigger a global GC so it is meant for rarely changing flag sets |
| `Cache.Redis` | Redix pool; values `:erlang.term_to_binary` (decoded with `:safe`) or JSON (`codec: :json`), key prefix per instance, `PX` TTLs |
| `Cache.Valkey` | `Cache.Redis` with Valkey defaults (port, naming); Valkey speaks RESP so it shares the implementation |
| `Cache.Cachex` | uses an existing or library-started Cachex cache |
| `Cache.Nebulex` | uses a host Nebulex cache module, giving access to every Nebulex adapter (local, partitioned, replicated, Redis, Memcached ...) |
| `Cache.Tiered` | L1 (usually ETS) in front of L2 (usually Redis/Valkey); reads fill L1, deletes hit both |

Keys: `{:flag, tenant, key}`, `{:flags, tenant}`, `{:evaluations, tenant, generation, context_hash}`. Values cached are `%Flag{}` structs, flag lists, `:not_found` (negative caching with `negative_ttl`) and remote evaluations.

Stores advertising `:actor_authorization` bypass all instance result cache reads
and writes. `Store.Ash` advertises it when `authorize?` is enabled, and composites
propagate it from any child (including nested composites and combinations with
remote providers). Positive definitions, filtered misses, empty lists and remote
evaluation results must all be reauthorized per request. Actor identity or a
context hash cannot capture permission changes that happen outside flag writes.
Previously cached entries are ignored, including by the stale-event check;
remote events still invalidate entries and reach subscribers. Authorization of
an in-flight read follows the underlying store's transaction semantics.

Stores without this capability retain the keys, TTLs, negative caching and
invalidation behavior described above. Read authorization does not affect the
store's write authorization settings.

### 2.9 LiveView management page

```elixir
import AshFeatureFlags.Phoenix.Router

scope "/admin" do
  pipe_through [:browser, :require_admin]
  feature_flags_dashboard "/flags", instance: MyApp.Flags, actor_assign: :current_user,
    on_mount: [{MyAppWeb.UserAuth, :ensure_admin}]
end
```

The macro defines a `live_session` with three routes (`index`, `new`, `edit`) on `AshFeatureFlags.Live.Dashboard`. Features: searchable list with live updates (it subscribes to the instance), enable/disable toggles, create/edit form (variants, default and off variants, rollout weights, rules as validated JSON), archive/delete, an evaluation playground (enter a context, see value, variant and reason), and the audit history when an audit resource is configured. Writes go through Ash actions with the configured actor, so the host's policies apply. Provider-backed instances show a read-only list. Styling is self-contained CSS scoped under `.aff-` classes, so it needs no Tailwind config; it uses the host's root layout and LiveSocket.

### 2.10 Testing helpers

`AshFeatureFlags.Testing.override(MyApp.Flags, :key, value)` sets a process-scoped override (followed through `$callers`, so it works with async tests and Tasks); `with_flags/3` scopes overrides to a function.

### 2.11 Installer and migrations

`mix igniter.install ash_feature_flags` (or `mix ash_feature_flags.install`) with flags `--data-layer postgres|sqlite|ets|mnesia` (detected from deps), `--cache ets|redis|valkey|cachex|none`, `--propagation pg,phoenix_pubsub,redis`, `--audit`, `--graphql`, `--json-api`, `--typescript`, `--dashboard`, `--sse`:

1. creates the domain `MyApp.FeatureFlags`, the resource `MyApp.FeatureFlags.Flag` (and `FlagAudit`) with the chosen data layer section,
2. creates the instance module `MyApp.Flags` and its config,
3. adds `MyApp.Flags` to the application's children,
4. adds the domain to `config :my_app, ash_domains`,
5. with Phoenix present, adds the dashboard, SSE and OFREP routes,
6. queues `mix ash.codegen add_feature_flags`, which makes AshPostgres/AshSqlite generate the migrations (tables, the unique index on `key`, and the audit table).

The library's own test suite generates its Postgres migrations with `mix ash_postgres.generate_migrations` and runs them against a real database, which tests that codegen path end to end.

## 3. Module map

```
lib/ash_feature_flags.ex                    use-macro, public API docs
lib/ash_feature_flags/{application,flag,rule,condition,context,evaluation,event,evaluator,bucketing}.ex
lib/ash_feature_flags/instance.ex           supervisor, config, hot path, publish/receive
lib/ash_feature_flags/subscribers.ex        local Registry dispatch
lib/ash_feature_flags/telemetry.ex
lib/ash_feature_flags/testing.ex
lib/ash_feature_flags/store.ex + store/{ash,memory,composite,poller}.ex
lib/ash_feature_flags/provider/{http,launch_darkly,unleash,flagsmith,posthog,ofrep,open_feature}.ex
lib/ash_feature_flags/cache.ex + cache/{none,ets,persistent_term,redis,valkey,cachex,nebulex,tiered}.ex
lib/ash_feature_flags/propagation.ex + propagation/{pg,phoenix_pubsub,redis,absinthe}.ex
lib/ash_feature_flags/resource.ex + resource/{info,notifier,transformers/*,changes/*,validations/*,calculations/*}.ex
lib/ash_feature_flags/audit_resource.ex
lib/ash_feature_flags/types/{flag_kind,evaluation_result,change_payload}.ex
lib/ash_feature_flags/open_feature/provider.ex      our flags as an OpenFeature provider
lib/ash_feature_flags/graphql/schema.ex             Absinthe notation (optional)
lib/ash_feature_flags/plug/{sse,ofrep,snapshot}.ex
lib/ash_feature_flags/phoenix/{channel,router}.ex
lib/ash_feature_flags/live/{dashboard,components}.ex
lib/mix/tasks/ash_feature_flags.install.ex
priv/static/ash_feature_flags.ts
```

## 4. Test strategy

| area | how |
|---|---|
| evaluator, rules, bucketing | unit tests per operator, StreamData properties for determinism and distribution, golden vectors shared with the TypeScript tests |
| cache adapters | one shared conformance suite run against ETS, PersistentTerm, Redis (real server), Valkey (real server), Cachex, Nebulex, Tiered |
| stores | conformance suite against `Store.Ash` on ETS, Mnesia, Postgres (real, migrations generated by codegen) and SQLite; providers against `Req.Test` stubs that return each vendor's documented response shapes |
| resource extension | injected fields/actions/identities, user overrides win, validation errors, version bumps, audit entries, multitenancy |
| propagation | local; `:pg` and Phoenix.PubSub across real BEAM nodes started with `:peer`; Redis and Valkey pub/sub between two instances; dedupe and stale-version drop |
| GraphQL | Absinthe documents against a test schema: generic-action queries, native ash_graphql subscription fires with per-actor `evaluation`, and `featureFlagEvents` driven by `Propagation.Absinthe` |
| JSON | JSON:API routes through the AshJsonApi router; SSE streamed over a real Bandit server read with Req; OFREP single/bulk/ETag |
| TypeScript | `mix ash_typescript.codegen` output includes the RPC functions and the typed channel; `tsc --strict` on the bundled client; Node tests for the client and bucketing vectors |
| channel | Phoenix.ChannelTest: join, snapshot, per-actor pushes |
| LiveView | Phoenix.LiveViewTest: list, toggle, create, edit, validation errors, live update from another process, playground, audit |
| installer | Igniter.Test projects for each data layer and option set, asserting created modules, config, children, routes and the queued `ash.codegen` |
| OpenFeature | our provider through the SDK client; the bridge store with the SDK's in-memory provider |

Integration suites that need servers are tagged (`:postgres`, `:redis`, `:valkey`, `:cluster`) and excluded automatically when the server is unreachable, with a printed reason.

## 5. Risks and decisions

- **Notifier vs. signals.** Ash 3.41 adds signals, which run inside the emitting transaction. Flag propagation is an at-most-once side effect that must happen after commit, so notifiers are the right tool.
- **Bulk actions** default to `notify?: false`; the dashboard and `Store.Ash` pass `notify?: true`, and the docs say so for host code.
- **Atomic updates.** Injected updates use non-atomic validations, so they set `require_atomic?: false`; flag writes are rare and correctness of validation matters more.
- **ash_graphql subscriptions only follow create/update/destroy**, which is why `enable`/`disable`/`archive` are update actions rather than generic actions.
- **Provider SDKs** (LaunchDarkly's Erlang SDK, etc.) are heavy and some need streaming connections; the adapters use documented HTTP evaluation APIs instead, and the OpenFeature bridge covers SDK-based providers.
- **Remote-evaluation caching** trades freshness for latency; `evaluation_ttl` defaults to 30 seconds and the poller invalidates on change.

## 6. Implementation notes (as built)

Where the code differs from the plan above, the code and the guides are right:

- Hosted providers live under `AshFeatureFlags.Store.*` (`Store.LaunchDarkly`,
  `Store.Unleash`, `Store.Flagsmith`, `Store.PostHog`, `Store.OFREP`,
  `Store.OpenFeature`), with `Store.Poller` publishing changes it detects and
  `Store.Composite` combining stores. LaunchDarkly uses the client-side evaluation
  endpoints (client-side ID or mobile key), so only flags made available to
  client-side SDKs are visible and no evaluation events are sent.
- For remote-evaluation stores any change event clears the whole cache, because a
  change can affect every tenant's cached evaluations.
- The injected `read` action has optional keyset/offset pagination, so bulk
  updates and destroys can stream. In ash_graphql, list queries on it need
  `paginate_with: nil` to return a plain list. Bulk actions skip notifiers unless
  called with `notify?: true`.
- The GraphQL query is `featureFlags`; the per-subscriber re-evaluation type is
  `FeatureFlagReevaluation`. `Json` arguments are JSON-encoded strings.
  `Propagation.Absinthe` publishes only on the node where the change happened
  (Absinthe distributes it), or on every node with `mode: :every_node`.
- ash_typescript 0.20 cannot expose map-backed custom types through RPC, so
  `AshFeatureFlags.TypeScript.actions/0` and `calculations/0` define RPC-friendly
  versions of `evaluate`, `evaluate_all` and the `evaluation` calculation.
- The dashboard router is `AshFeatureFlags.Dashboard.Router` (`actor:` option),
  ships its own layout and JavaScript, and edits rules with a structured editor.
- Bucketing hashes the string form of non-string values (`"#{salt}.#{value}"`);
  pinned vectors live in `test/ash_feature_flags/core/bucketing_test.exs`.
