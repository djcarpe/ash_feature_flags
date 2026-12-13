# AshFeatureFlags

Feature flags for the [Ash Framework](https://ash-hq.org).

- **Any storage.** Keep flags in your own database through an Ash resource on any
  data layer (Postgres, SQLite, MySQL, ETS, Mnesia), or read them from LaunchDarkly,
  Unleash, Flagsmith, PostHog, any OFREP server or any OpenFeature provider. Stores
  can be combined (`Store.Composite`).
- **Real targeting.** Variants of any JSON type, ordered rules with 20+ operators
  (including semver and dates), deterministic percentage rollouts that are stable
  per user, tenants, and an `evaluation` calculation that evaluates a flag for the
  actor of a read.
- **Changes reach everyone.** A change on one node invalidates caches and notifies
  subscribers on every node (`:pg`, Phoenix.PubSub or Redis/Valkey pub/sub), and
  reaches non-Elixir front-ends through GraphQL subscriptions, Server-Sent Events,
  OFREP, a Phoenix channel or ash_typescript typed channels. A dependency-free
  TypeScript client (with React hooks) keeps browsers up to date.
- **Optional caching** in ETS, `:persistent_term`, Redis, Valkey, Cachex, Nebulex
  or a two-level tiered cache.
- **Optional LiveView dashboard** to create, edit, target, roll out, archive and
  audit flags, mounted with one router macro.
- **Migrations generated for you**: `mix ash_feature_flags.install` sets everything
  up with Igniter and queues `mix ash.codegen`.

## Quick start

```elixir
# mix.exs
{:ash_feature_flags, "~> 0.1"}
```

```sh
mix ash_feature_flags.install --data-layer postgres --cache ets --propagation pg --audit --dashboard --sse
```

or by hand:

```elixir
defmodule MyApp.FeatureFlags.Flag do
  use Ash.Resource,
    domain: MyApp.FeatureFlags,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshFeatureFlags.Resource]

  postgres do
    table "feature_flags"
    repo MyApp.Repo
  end
end

defmodule MyApp.Flags do
  use AshFeatureFlags,
    otp_app: :my_app,
    store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
    cache: AshFeatureFlags.Cache.ETS,
    propagation: [AshFeatureFlags.Propagation.PG]
end

# application.ex: after the repo
children = [MyApp.Repo, MyApp.Flags, MyAppWeb.Endpoint]
```

```sh
mix ash.codegen add_feature_flags && mix ash.migrate
```

Use it:

```elixir
MyApp.Flags.enabled?(:new_checkout, actor: current_user)
MyApp.Flags.value(:checkout_theme, "classic", actor: current_user, attributes: %{"country" => "NL"})
MyApp.Flags.evaluate_all(actor: current_user)

MyApp.FeatureFlags.Flag
|> Ash.Changeset.for_create(:create, %{
  key: "new_checkout",
  enabled: true,
  rollout: %{"on" => 20, "off" => 80},
  rules: [%{conditions: [%{attribute: "actor.plan", operator: "eq", values: ["pro"]}], variant: "on"}]
})
|> Ash.create!(actor: admin)

MyApp.Flags.subscribe()
# => {:ash_feature_flags, MyApp.Flags, %AshFeatureFlags.Event{type: :updated, key: "new_checkout"}}
```

In tests, override flags per process (works with async tests and Tasks):

```elixir
AshFeatureFlags.Testing.with_flags(MyApp.Flags, %{"new_checkout" => true}, fn -> ... end)
```

### Read authorization and caching

`Store.Ash` treats definitions as configuration and defaults to `authorize?: false`.
To apply the resource's read policies for each evaluation's actor, configure
`store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag, authorize?: true}`.

Authorized stores bypass instance caching for definitions, missing flags, lists
and evaluations. Every call reaches Ash, so another actor's read cannot grant or
hide access and a permission change does not require a flag event or cache refresh.
Actor-specific cache keys would still retain stale permissions for the same actor.
An already-running read follows the resource's normal authorization and transaction
semantics.

A `Store.Composite` containing any authorized store also bypasses caching of its
combined results, including when it contains remote providers or nested composites.
Authorization-independent stores and composites retain their caches, TTLs and
event invalidation. Custom stores that authorize reads must advertise the
`:actor_authorization` capability; see `AshFeatureFlags.Store`.

## Front-ends

```elixir
# router.ex
forward "/feature-flags", AshFeatureFlags.Plug, instance: MyApp.Flags   # snapshot, OFREP and SSE

import AshFeatureFlags.Dashboard.Router
scope "/admin" do
  pipe_through [:browser, :require_admin]
  feature_flags_dashboard "/flags", instance: MyApp.Flags
end
```

```ts
// priv/static/ash_feature_flags.ts (copy or import it from deps/ash_feature_flags)
import { createFlagClient } from "./ash_feature_flags";
const flags = createFlagClient({ transport: "sse", url: "/feature-flags" });
flags.subscribe(() => render(flags.isEnabled("new_checkout")));
```

## Guides

- [Installation](documentation/installation.md)
- [Front-ends: SSE, OFREP, Phoenix channel, TypeScript client, ash_typescript](documentation/frontend.md)
- [GraphQL](documentation/graphql.md)
- [JSON:API](documentation/json_api.md)
- [LiveView dashboard](documentation/dashboard.md)
- [Design](documentation/design.md): architecture, bucketing algorithm, module map

## Development

The test suite needs Postgres (user/password `postgres`), Redis on 6379 and Valkey on
6380, Node 22 with `tsc` for the TypeScript tests, and `epmd` for the multi-node tests.

```sh
MIX_ENV=test mix test
```
