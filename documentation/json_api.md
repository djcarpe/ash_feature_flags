# Feature flags over JSON:API

A flag resource that uses `AshFeatureFlags.Resource` is an ordinary Ash
resource, so `ash_json_api` exposes it like any other: CRUD routes for an admin
UI, and the generic `evaluate`/`evaluate_all` actions as routes for front-ends.
JSON:API has no push transport; live updates come from the SSE and OFREP plugs
that sit next to the JSON:API router (section 5).

## 1. Routes on the resource

```elixir
defmodule MyApp.FeatureFlags.Flag do
  use Ash.Resource,
    domain: MyApp.FeatureFlags,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshFeatureFlags.Resource, AshJsonApi.Resource]

  postgres do
    table "feature_flags"
    repo MyApp.Repo
  end

  json_api do
    type "feature_flag"

    routes do
      base "/feature_flags"

      # management
      index :read
      get :read
      get :by_key, route: "/by_key/:key"
      post :create
      patch :update
      patch :enable, route: "/:id/enable"
      patch :disable, route: "/:id/disable"
      patch :archive, route: "/:id/archive"
      delete :destroy

      # evaluation for the current user
      route :post, "/evaluate", :evaluate
      route :get, "/evaluate/:key", :evaluate
      route :post, "/evaluate_all", :evaluate_all
    end
  end
end
```

The domain uses `AshJsonApi.Domain`, and a router serves it:

```elixir
defmodule MyApp.FeatureFlags do
  use Ash.Domain, extensions: [AshJsonApi.Domain]

  resources do
    resource MyApp.FeatureFlags.Flag
  end
end

defmodule MyAppWeb.JsonApiRouter do
  use AshJsonApi.Router, domains: [MyApp.FeatureFlags], open_api: "/open_api"
end

# Phoenix router
scope "/api" do
  pipe_through [:api, :load_actor]     # :load_actor calls Ash.PlugHelpers.set_actor/2
  forward "/", MyAppWeb.JsonApiRouter
end
```

Add `{:open_api_spex, "~> 3.16"}` to your dependencies. ash_json_api 1.8.0
builds the request schema of POST and PATCH routes, and of `route` routes, with
a module that only exists when `open_api_spex` is installed; without it those
routes raise `UndefinedFunctionError` for `AshJsonApi.OpenApi`.

Accept `application/vnd.api+json` in your `:api` pipeline
(`plug :accepts, ["json", "json-api"]`, with the `json-api` MIME type
registered as ash_json_api's getting-started guide shows).

## 2. Who is evaluating

Evaluation uses the actor of the request: whatever your pipeline set with
`Ash.PlugHelpers.set_actor/2` (AshAuthentication's `load_from_bearer` does
this). The tenant comes from `Ash.PlugHelpers.set_tenant/2`. The request body
or query only adds attributes and an optional `targetingKey`; a client cannot
evaluate as someone else. Protect the management routes with Ash policies on
the resource; the evaluate routes return evaluations, not definitions.

## 3. Requests and responses

Create:

```http
POST /api/feature_flags
Content-Type: application/vnd.api+json

{"data": {"type": "feature_flag", "attributes": {
  "key": "checkout",
  "enabled": true,
  "default_variant": "off",
  "rules": [{"id": "pro", "variant": "on",
             "conditions": [{"attribute": "actor.plan", "operator": "eq", "values": ["pro"]}]}]
}}}
```

```json
{"data": {"type": "feature_flag", "id": "6c0f...", "attributes": {
  "key": "checkout", "enabled": true, "kind": "boolean",
  "variants": {"on": true, "off": false}, "default_variant": "off",
  "rules": [{"id": "pro", "variant": "on", "conditions": [...]}],
  "version": 1, "archived": false, "tags": [], "metadata": {}, ...
}}}
```

Maps (`variants`, `rollout`, `metadata`) and the rule list are plain JSON in
both directions. An invalid definition (unknown default variant, weights that
do not add up to 100, an unknown operator) answers `400` with one error per
problem, each pointing at `/data/attributes/<field>`.

Update, toggle, archive, delete:

```http
PATCH /api/feature_flags/6c0f...
{"data": {"type": "feature_flag", "id": "6c0f...", "attributes": {"rules": []}}}

PATCH /api/feature_flags/6c0f.../disable
{"data": {"type": "feature_flag", "id": "6c0f...", "attributes": {}}}

PATCH /api/feature_flags/6c0f.../archive
{"data": {"type": "feature_flag", "id": "6c0f...", "attributes": {}}}

DELETE /api/feature_flags/6c0f...
```

Every write bumps `version`, invalidates the caches and reaches every node and
connected client through the resource's notifier, exactly like a write from
Elixir.

Look a flag up by key, with its evaluation for the current user, using the
`evaluation` calculation:

```http
GET /api/feature_flags/by_key/checkout?fields[feature_flag]=key,enabled,evaluation
```

```json
{"data": {"type": "feature_flag", "id": "6c0f...", "attributes": {
  "key": "checkout", "enabled": true,
  "evaluation": {"key": "checkout", "value": true, "variant": "on", "reason": "TARGETING_MATCH",
                 "rule_id": "pro", "version": 1, "error": null, "error_message": null}
}}}
```

Calculation arguments go in `field_inputs`:

```http
GET /api/feature_flags/by_key/eu_banner?fields[feature_flag]=evaluation&field_inputs[feature_flag][evaluation][attributes][country]=NL
```

### Evaluating

The generic actions return `AshFeatureFlags.Types.EvaluationResult` values,
serialized as plain JSON objects (not JSON:API resource objects):

```http
POST /api/feature_flags/evaluate
{"data": {"key": "checkout", "context": {"targetingKey": "device-42", "country": "NL"}}}
```

```json
{"key": "checkout", "value": true, "variant": "on", "reason": "TARGETING_MATCH",
 "rule_id": "pro", "version": 1, "error": null, "error_message": null}
```

```http
GET /api/feature_flags/evaluate/checkout?context[country]=NL
```

```http
POST /api/feature_flags/evaluate_all
{"data": {"context": {"country": "NL"}}}
```

```json
[{"key": "checkout", "value": true, "variant": "on", "reason": "TARGETING_MATCH", ...},
 {"key": "limits", "value": {"max": 3}, "variant": "v1", "reason": "STATIC", ...}]
```

`value` is any JSON value, matching the flag's kind. An unknown key is not an
HTTP error: it comes back with `"reason": "ERROR", "error": "FLAG_NOT_FOUND"`,
so the client falls back to its default. Archived flags are left out of
`evaluate_all` and evaluate as `FLAG_NOT_FOUND`.

When an instance reads from the resource (`Store.Ash`), the evaluate routes go
through it, so its cache, test overrides and telemetry apply.

## 4. Testing

Call the router with `Plug.Test`:

```elixir
import Plug.Conn
import Plug.Test

test "pro users get the new checkout" do
  conn =
    :post
    |> conn("/feature_flags/evaluate", Jason.encode!(%{data: %{key: "checkout"}}))
    |> put_req_header("content-type", "application/vnd.api+json")
    |> put_req_header("accept", "application/vnd.api+json")
    |> Ash.PlugHelpers.set_actor(pro_user)
    |> MyAppWeb.JsonApiRouter.call(MyAppWeb.JsonApiRouter.init([]))

  assert conn.status == 201
  assert %{"value" => true} = Jason.decode!(conn.resp_body)
end
```

## 5. Live updates: SSE and OFREP

JSON:API is request/response only. For clients that must react when a flag
changes, mount the library's plugs next to the JSON:API router; they work for
every store, not only the Ash resource:

```elixir
scope "/api" do
  pipe_through [:api, :load_actor]

  # a text/event-stream of evaluations for the connection's actor:
  # a full snapshot first, then only what changed for that client
  forward "/feature-flags/sse", AshFeatureFlags.Plug.SSE, instance: MyApp.Flags

  forward "/", MyAppWeb.JsonApiRouter
end
```

`AshFeatureFlags.Plug.SSE` evaluates each change for the connection's own
actor and context, resumes with `Last-Event-ID` after a reconnect and sends
heartbeats; see its module docs for the options (how the actor is read from
the connection, key filters, CORS) and for the event format. In the browser:

```js
const source = new EventSource("/api/feature-flags/sse?keys=checkout,theme");
// event names and payloads: see AshFeatureFlags.Plug.SSE
source.addEventListener("flags", (e) => applySnapshot(JSON.parse(e.data)));
source.addEventListener("flag_changed", (e) => applyChanges(JSON.parse(e.data)));
```

`AshFeatureFlags.Plug.OFREP` serves the OpenFeature Remote Evaluation
Protocol, so the official OpenFeature web SDK's OFREP provider (polling with
ETags, or the SSE stream) works against your app without custom client code.

A typical setup:

* admin UI: the JSON:API management routes;
* front-end: one `evaluate_all` (or the SSE snapshot) on load, then the SSE
  stream for changes;
* other services: OFREP.
