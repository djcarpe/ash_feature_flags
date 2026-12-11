# The LiveView dashboard

`ash_feature_flags` ships an optional management page built with Phoenix
LiveView and AshPhoenix. It lists, searches and toggles flags, edits their
variants, percentage rollouts and targeting rules, previews evaluations for a
context, archives and deletes flags, and shows each flag's audit log. Every
write goes through your flag resource's Ash actions with the actor you
configure, so your policies decide who may do what.

The page is self-contained: it brings its own root layout, inline CSS (every
class is prefixed `aff-`, no Tailwind needed) and a JavaScript bundle with the
Phoenix and LiveView clients. Your application only needs the standard
LiveView socket in its endpoint.

## Requirements

The dashboard modules compile when `phoenix_live_view` and `ash_phoenix` are
dependencies of your application:

```elixir
{:phoenix_live_view, "~> 1.0"},
{:ash_phoenix, "~> 2.1"}
```

Your endpoint must expose the LiveView socket (generated Phoenix apps already
do):

```elixir
socket "/live", Phoenix.LiveView.Socket,
  websocket: [connect_info: [session: @session_options]]
```

## Mounting

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  import AshFeatureFlags.Dashboard.Router

  scope "/admin" do
    pipe_through [:browser, :require_admin]

    feature_flags_dashboard "/flags",
      instance: MyApp.Flags,
      actor: :current_user,
      on_mount: [{MyAppWeb.UserAuth, :ensure_admin}]
  end
end
```

Use it in a scope that pipes through your browser pipeline (`fetch_session`,
`fetch_live_flash`, `protect_from_forgery`), outside any `live_session`: the
macro defines its own `live_session` (named after `:as`) so it can use its
own root layout and add its `on_mount` hook after yours.

It defines these routes under the path:

| route | page |
|---|---|
| `GET /js-:md5` | the JavaScript bundle (cached forever; the md5 changes with its content) |
| `live /` | the flag list |
| `live /new` | create a flag |
| `live /flags/:key` | overview and evaluation preview |
| `live /flags/:key/edit` | edit form |
| `live /flags/:key/audit` | audit log |

### Options

| option | default | |
|---|---|---|
| `instance:` | required | the instance module (`use AshFeatureFlags`) |
| `resource:` | the instance's `Store.Ash` resource | the flag resource used for reads and writes |
| `on_mount:` | `[]` | your `on_mount` hooks, run before the dashboard's own |
| `actor:` | `nil` | the actor for every action: an assign name (`:current_user`), a remote capture `&MyApp.Auth.flags_actor/1`, `{Mod, :fun}` or `{Mod, :fun, args}`; functions receive the socket assigns |
| `tenant:` | `nil` | the tenant for every action and evaluation, resolved like `actor:` |
| `read_only?:` | `false` | hide every write control |
| `live_socket_path:` | `"/live"` | the path of your endpoint's LiveView socket |
| `csp_nonce_assign_key:` | `nil` | conn assign holding your CSP nonce, or `%{script: key, style: key}` |
| `as:` | `:feature_flags_dashboard` | route helper and `live_session` name; give each dashboard in a router its own |
| `title:` | `"Feature flags"` | page title and header text |

Options are compiled into the router, so functions must be remote captures,
not anonymous functions (the macro raises if you pass one).

## Authentication and authorization

Two layers, as for any LiveView:

1. **Who may open the page.** The first request is a plain HTTP request
   through your pipeline (`:require_admin` above), and the LiveView then
   connects over the socket, where only `on_mount` hooks run. Give both: a
   plug in `pipe_through` and a hook in `on_mount:`. A hook that halts (for
   example `{:halt, redirect(socket, to: ~p"/login")}`) keeps the dashboard
   from mounting at all.
2. **What they may do.** The dashboard reads the actor from the assigns your
   hooks set (`actor: :current_user`) and passes it to every Ash call: reads,
   the `create`/`update` forms (through `AshPhoenix.Form`), `enable`,
   `disable`, `archive`, `unarchive` and `destroy`. Add policies to the flag
   resource to restrict writes:

   ```elixir
   policies do
     policy action_type([:read, :action]) do
       authorize_if always()
     end

     policy action_type([:create, :update, :destroy]) do
       authorize_if actor_attribute_equals(:role, :admin)
     end
   end
   ```

   A forbidden action shows an error on the page and changes nothing. With an
   audit resource configured, every entry records the actor's id.

## What the page does

**Flag list.** Search (key, description and tags), filter by tag and by
active/archived, the enable switch, kind, tags, version and last update. The
filters live in the URL. The list subscribes to the instance
(`MyApp.Flags.subscribe/1`), so it follows every change: other dashboard
users, your own code, and other nodes through the instance's propagation
adapters.

**Create and edit.** The form covers the description, kind, tags, enabled
switch and bucketing salt, then:

- *Variants*: name and value, typed by the kind (a true/false select for
  boolean flags, numbers for number flags, JSON for json flags). Renaming a
  variant renames it in the default and off variants and in rules.
- *Default and off variants*: served when the flag is enabled and nothing
  else applies, and when it is disabled.
- *Percentage rollout*: one weight per variant, with a live sum check.
- *Targeting rules*, in order: an id and description, "all"/"any"
  conditions (attribute, operator, comma-separated values, negate), and either
  a variant or a percentage split with its `bucket_by` attribute. Rules can be
  added, reordered and deleted, and so can conditions.

Saving submits an `AshPhoenix.Form` for the resource's `create` or `update`
action. The resource validates the whole definition (variant types, default
and off variants, weights adding up to 100, rule operators and values), and
its errors are shown on the form. If the flag changes elsewhere while you
edit it, a banner offers to reload.

**Overview.** The definition at a glance, the enable switch, archive and
unarchive, and delete (with a confirmation step). Archived flags evaluate as
`:flag_not_found`.

**Evaluate for a context.** Enter a targeting key and attributes (a JSON
object), optionally evaluate as yourself (the dashboard actor), and see the
value, variant, reason and matching rule. Evaluation goes through the
instance, so caching and `AshFeatureFlags.Testing` overrides apply exactly as
in your application.

**Audit log.** When the flag resource sets `audit_resource`, a tab lists the
flag's entries, newest first and 20 per page, with the action, version, actor
and the fields that changed.

## Read-only dashboards

The dashboard hides every write control when:

- `read_only?: true` is given, for example for a support team:

  ```elixir
  feature_flags_dashboard "/flags-view", instance: MyApp.Flags, read_only?: true, as: :flags_view
  ```

- the instance's store cannot write (LaunchDarkly, Unleash, Flagsmith,
  PostHog, OFREP and other providers), or
- the store is not backed by an Ash resource (for example `Store.Memory`).

Stores that only evaluate remotely and cannot list definitions are shown from
an evaluation for an empty context; the evaluation preview works for every
store.

## Content-Security-Policy

The stylesheet is an inline `<style>` and the script a `<script src>` served
by the dashboard. With a strict CSP, put a per-request nonce in an assign and
name it:

```elixir
pipeline :browser do
  # ...
  plug :put_csp_nonce
end

feature_flags_dashboard "/flags", instance: MyApp.Flags, csp_nonce_assign_key: :csp_nonce
```

Both tags then carry `nonce="..."`. Use `%{script: :script_nonce, style:
:style_nonce}` when your app uses separate nonces.

## Several dashboards, tenants and mount paths

Mount the macro once per instance or audience, each with its own `as:`.
For multitenant flag resources pass `tenant:` (for example
`tenant: {MyAppWeb.Tenancy, :current_org}`); it is used for every action and
evaluation. If your endpoint is served under a path (`url: [path: "/app"]`),
the dashboard's links and assets include it.

## Testing your integration

The dashboard is plain LiveView, so `Phoenix.LiveViewTest` works against your
router:

```elixir
{:ok, view, _html} = live(conn, "/admin/flags")
view |> element("[phx-value-key=new_checkout][role=switch]") |> render_click()
assert MyApp.Flags.enabled?(:new_checkout)
```
