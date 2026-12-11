# Installation

ash_feature_flags keeps flag definitions in an Ash resource that your
application owns, so they live in your database, go through your policies and
get their migrations from `mix ash.codegen` like every other resource. An
*instance* module (`use AshFeatureFlags`) reads them, caches them and
propagates changes.

There are two ways to set it up: the Igniter installer, which writes
everything below for you, or by hand.

## With Igniter

```bash
mix igniter.install ash_feature_flags
```

or, when the dependency is already in `mix.exs`:

```bash
mix ash_feature_flags.install --audit --dashboard
```

Then generate and run the migrations (the installer queues the first step for
Postgres and SQLite):

```bash
mix ash.codegen add_feature_flags
mix ash.migrate
```

### Options

| option | default | what it does |
|---|---|---|
| `--domain` | `MyApp.FeatureFlags` | domain to create, or an existing domain to add the resources to |
| `--resource` | `<domain>.Flag` | the flag resource |
| `--instance` | `MyApp.Flags` | the instance module |
| `--repo` | `MyApp.Repo` | the Ecto repo, for Postgres and SQLite |
| `--data-layer` | `postgres` with AshPostgres in your deps, `sqlite` with AshSqlite, else `ets` | `postgres`, `sqlite`, `ets` or `mnesia` |
| `--cache` | `ets` | `none`, `ets`, `persistent_term`, `redis`, `valkey`, `cachex`, `nebulex`, `tiered` |
| `--propagation` | `pg` | comma separated: `pg`, `phoenix_pubsub`, `redis` |
| `--audit` | off | also create `<resource>Audit`, a change log written in the same transaction |
| `--graphql` | off | AshGraphql queries on the resource; adds the domain to your `use AshGraphql` schema |
| `--json-api` | off | AshJsonApi routes under `/feature_flags`; adds the domain to your `AshJsonApi.Router` |
| `--typescript` | off | AshTypescript RPC actions `listFeatureFlags`, `evaluateFeatureFlag(s)` |
| `--dashboard` | off | mounts the LiveView dashboard at `/admin/feature-flags` |
| `--sse` | off | forwards `/feature-flags` (Server-Sent Events, OFREP, snapshot) to `AshFeatureFlags.Plug` |

The installer is idempotent: running it again leaves existing modules, config
keys, children and routes alone, so you can rerun it with another option (for
example `--dashboard`) later. Web wiring is only added when you ask for it;
without a Phoenix router, GraphQL schema or JSON:API router the code to add is
printed instead.

`mix ash_feature_flags.gen.resource MyApp.Billing.Flag --audit` generates only
a flag resource (and its audit resource) in a domain, for a second, separate
set of flags.

## By hand

### 1. Dependency

```elixir
# mix.exs
{:ash_feature_flags, "~> 0.1"}
```

Add `:ash_feature_flags` to `import_deps` in `.formatter.exs` so the DSL is
formatted without parentheses.

### 2. The flag resource

```elixir
defmodule MyApp.FeatureFlags.Flag do
  use Ash.Resource,
    otp_app: :my_app,
    domain: MyApp.FeatureFlags,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshFeatureFlags.Resource]

  feature_flags do
    # optional, see step 3
    audit_resource MyApp.FeatureFlags.FlagAudit
  end

  postgres do
    table "feature_flags"
    repo MyApp.Repo
  end
end
```

The extension adds the attributes, the `unique_key` identity on `key`, the
actions (`read`, `by_key`, `create`, `update`, `enable`, `disable`, `archive`,
`unarchive`, `destroy`, `evaluate`, `evaluate_all`), the `evaluation` and
`change_payload` calculations and the notifier. Anything you declare with the
same name wins, so you can add policies, change an action or add attributes.

Other data layers only change the data layer section:

```elixir
# SQLite
data_layer: AshSqlite.DataLayer

sqlite do
  table "feature_flags"
  repo MyApp.Repo
end

# ETS (in memory, per node; good for tests and prototypes)
data_layer: Ash.DataLayer.Ets

# Mnesia (create the tables at boot, before the instance starts:
# Ash.DataLayer.Mnesia.start(MyApp.FeatureFlags))
data_layer: Ash.DataLayer.Mnesia
```

On ETS and Mnesia, which cannot enforce uniqueness, the extension checks the
`unique_key` identity with a read before writing.

### 3. The audit resource (optional)

```elixir
defmodule MyApp.FeatureFlags.FlagAudit do
  use Ash.Resource,
    otp_app: :my_app,
    domain: MyApp.FeatureFlags,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshFeatureFlags.AuditResource]

  postgres do
    table "feature_flag_audits"
    repo MyApp.Repo
  end
end
```

Every write of a flag inserts an entry (action, version, the flag before and
after, the actor) in the same transaction: if the audit insert fails, the flag
write is rolled back too.

### 4. The domain

```elixir
defmodule MyApp.FeatureFlags do
  use Ash.Domain, otp_app: :my_app

  resources do
    resource MyApp.FeatureFlags.Flag
    resource MyApp.FeatureFlags.FlagAudit
  end
end
```

```elixir
# config/config.exs
config :my_app, ash_domains: [..., MyApp.FeatureFlags]
```

### 5. Migrations

```bash
mix ash.codegen add_feature_flags
mix ash.migrate
```

AshPostgres and AshSqlite generate the `feature_flags` table with a unique
index on `key` (on `[tenant_attribute, key]` with attribute multitenancy) and
the `feature_flag_audits` table. `mix ash.codegen --check` fails in CI when the
resources changed and the migrations were not regenerated.

### 6. The instance

```elixir
defmodule MyApp.Flags do
  use AshFeatureFlags, otp_app: :my_app
end
```

```elixir
# config/config.exs
config :my_app, MyApp.Flags,
  store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
  cache: {AshFeatureFlags.Cache.ETS, []},
  propagation: [AshFeatureFlags.Propagation.PG]
```

Start it after the repo (and after the PubSub if you propagate through it):

```elixir
children = [
  MyApp.Repo,
  {Phoenix.PubSub, name: MyApp.PubSub},
  MyApp.Flags,
  MyAppWeb.Endpoint
]
```

and evaluate anywhere:

```elixir
MyApp.Flags.enabled?(:new_checkout, actor: current_user)
MyApp.Flags.value(:checkout_theme, "classic", actor: current_user)
```

### 7. Web front-ends (optional)

These are what the installer's `--dashboard`, `--sse`, `--graphql`,
`--json-api` and `--typescript` options write.

```elixir
# router.ex
import AshFeatureFlags.Dashboard.Router

scope "/admin" do
  pipe_through [:browser, :require_admin]
  feature_flags_dashboard "/feature-flags", instance: MyApp.Flags
end

scope "/" do
  pipe_through [:api]
  forward "/feature-flags", AshFeatureFlags.Plug, instance: MyApp.Flags
end
```

```elixir
# the flag resource, with AshGraphql.Resource in its extensions
graphql do
  type :feature_flag

  queries do
    list :feature_flags, :read
    action :evaluate_feature_flag, :evaluate
    action :evaluate_feature_flags, :evaluate_all
  end
end

# the flag resource, with AshJsonApi.Resource in its extensions
json_api do
  type "feature_flag"

  routes do
    base "/feature_flags"
    index :read
    route :post, "/evaluate", :evaluate_all
  end
end
```

```elixir
# the domain, with AshTypescript.Rpc in its extensions
typescript_rpc do
  resource MyApp.FeatureFlags.Flag do
    rpc_action :list_feature_flags, :read
    rpc_action :evaluate_feature_flag, :evaluate
    rpc_action :evaluate_feature_flags, :evaluate_all
  end
end
```

Add the domain to the `domains` of your `use AshGraphql` schema (and
`import_types AshFeatureFlags.GraphQL` for the store-independent
`featureFlagEvents` subscription) and of your `use AshJsonApi.Router`.

## Things worth knowing

**Changes are published after commit.** The resource's notifier runs after the
transaction commits. A write inside `Ash.transaction/3` publishes when the
outer transaction commits; a rolled-back transaction publishes nothing, so
caches and subscribers never see a change that did not happen.

**Bulk actions need `notify?: true`.** Ash runs bulk actions with
`notify?: false` by default, which skips every notifier, this one included.
Without it, other instances and caches keep the old definition until their TTL
expires or `MyApp.Flags.refresh()` is called:

```elixir
MyApp.FeatureFlags.Flag
|> Ash.Query.filter(key in ^keys)
|> Ash.bulk_update(:enable, %{}, notify?: true, strategy: [:atomic, :stream])
```

The injected update actions are not atomic (definitions are validated in
Elixir), so bulk updates and destroys stream the records; the injected `read`
action has keyset pagination for that.

**Multitenancy.** Both strategies work. With `strategy :attribute` the
`unique_key` identity (and its index) is per tenant; with `strategy :context`
the table lives in each tenant's schema, created by the generated tenant
migrations (`AshPostgres.MultiTenancy.create_tenant!/2` or your tenant
creation action). Pass the tenant when evaluating:

```elixir
MyApp.Flags.enabled?(:beta, tenant: org.schema, actor: user)
```

Cache keys include the tenant, and change events carry it, so a change in one
tenant only invalidates that tenant's cached flags.
