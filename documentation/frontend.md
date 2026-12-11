# Front-end delivery

AshFeatureFlags evaluates flags on the server, for the request's actor and a
context the client sends. This guide covers the HTTP and WebSocket endpoints
that deliver the evaluations, the bundled TypeScript client, and the
ash_typescript integration. GraphQL and JSON:API have their own guides.

| Need | Use |
|---|---|
| A one-off JSON snapshot (SSR, polling) | `AshFeatureFlags.Plug.Snapshot` |
| An OpenFeature SDK (web or server) | `AshFeatureFlags.Plug.OFREP` |
| Live updates over plain HTTP | `AshFeatureFlags.Plug.SSE` |
| Live updates over an existing Phoenix socket | `AshFeatureFlags.Phoenix.Channel` |
| All three HTTP endpoints at once | `AshFeatureFlags.Plug` |
| A browser/Node client | `priv/static/ash_feature_flags.ts` |
| Typed RPC and typed change events from ash_typescript | `AshFeatureFlags.TypeScript` |

## Mounting the endpoints

```elixir
# lib/my_app_web/router.ex
scope "/" do
  pipe_through :api

  forward "/feature-flags", AshFeatureFlags.Plug,
    instance: MyApp.Flags,
    actor: :current_user,
    context: &MyAppWeb.FlagContext.build/2,
    cors: ["https://app.example.com"]
end
```

Routes, relative to the mount point:

| Method | Path | Answer |
|---|---|---|
| `GET`, `HEAD`, `POST` | `/`, `/snapshot` | `{"flags": {key: evaluation}, "etag": ...}` |
| `GET` | `/sse` | `text/event-stream` (see below) |
| `POST` | `/ofrep/v1/evaluate/flags` | OFREP bulk evaluation |
| `POST` | `/ofrep/v1/evaluate/flags/{key}` | OFREP single evaluation |

Phoenix evaluates `forward` options at compile time, so pass functions as
captures or `{module, function, args}` tuples. Each plug can also be used on
its own with the same options (`plug AshFeatureFlags.Plug.SSE, instance: ...`).

### Options

The full list is in `AshFeatureFlags.Plug.Support`. The ones you will use most:

- `:instance` (required): the module that `use AshFeatureFlags`.
- `:actor` and `:tenant` set where the actor and tenant come from:
  - `:default` reads `conn.private.ash` (`Ash.PlugHelpers`), then the `current_user` / `tenant` assign.
  - An atom names an assign.
  - A one-arity function or `{m, f, a}` receives the conn.
  - `nil` means none.
- `:context`: a `fn conn, %AshFeatureFlags.Context{} -> ... end` that adds server-side attributes, such as the user's plan. It can return a context, a keyword list or a map, which is merged in.
- `:client_context` (default `true`): accept the context the client sends, as the `context` query parameter (JSON) or the body's `"context"`. Set it to `false` when clients must not influence targeting.
- `:client_targeting_key` (default `:fallback`): the client's `targetingKey` is used only when the actor gives none. `:override` lets the client's key win, and `:ignore` drops it.
- `:filter`: restricts which flags are exposed. It takes a list of keys or a function of the key.
- `:authorize`: a function of the conn returning `:ok`/`true`. `{:error, :unauthorized}` answers 401 and anything else answers 403.
- `:cors`: `true` allows any origin. A list of origins allows those origins with credentials, and so does a function of the origin. Preflight requests are answered.
- `:heartbeat` (15 s), `:retry` (3 s) and `:max_duration` apply to SSE.
- `:cache_control` (`"private, no-cache"`) applies to the snapshot and OFREP.
- `:require_targeting_key`: OFREP's `TARGETING_KEY_MISSING`.

Client-supplied attributes are *claims*: target on them for presentation
(country, platform) but derive anything security-relevant from the actor.

### The evaluation JSON

Snapshot, SSE and channel payloads share one shape per flag:

```json
{"key": "theme", "value": "neo", "variant": "neo", "reason": "TARGETING_MATCH",
 "version": 3, "ruleId": "beta"}
```

`reason` is one of the following:

- `STATIC`
- `DEFAULT`
- `TARGETING_MATCH`
- `SPLIT`
- `DISABLED`
- `ERROR`

A failed evaluation also carries `errorCode` and `errorDetails`.

### Snapshot

`GET /feature-flags?context={"country":"NL"}&keys=theme,new_checkout` answers
with every evaluation and a strong `ETag`. The ETag covers the evaluated
values, so it changes only when this client's results change. A request with
a matching `If-None-Match` gets `304`. `POST` with `{"context": {...}}` works
the same and keeps the context out of URLs and logs.

### OFREP

The OFREP plug implements the OpenFeature Remote Evaluation Protocol (v0.4
openapi):

- **Single evaluation.**
  - `200` returns `{key, value, reason, variant, metadata}`.
  - `404` returns `{key, errorCode: "FLAG_NOT_FOUND"}`.
  - `400` returns `{key, errorCode, errorDetails}` for `PARSE_ERROR`, `INVALID_CONTEXT`, `TARGETING_KEY_MISSING`, `TYPE_MISMATCH` and `GENERAL`.
  - `500` returns `{errorDetails}` when the store fails.
- **Bulk evaluation.**
  - `200` returns `{flags: [...], metadata}` with an `ETag`. Failed flags are listed as `{key, errorCode, errorDetails}` items.
  - `If-None-Match` gives `304`.
  - A request error gives `400 {errorCode, errorDetails}`.
- **Auth.** `401` and `403` come from `:authorize`, with no body.
- **Cache-Control.** Every answer sets `Cache-Control` (the spec leaves caching to the server).

Reasons map to the OFREP enum (`STATIC`, `TARGETING_MATCH`, `SPLIT`,
`DISABLED`, `UNKNOWN`). A default-variant result is `STATIC` with
`metadata.reason = "DEFAULT"`. The flag version and rule id are in
`metadata.version` / `metadata.ruleId`. `TYPE_MISMATCH` is an OpenFeature
error code that the OFREP enum does not list. It is used when a flag's
served value doesn't match its declared kind.

When mounted through `AshFeatureFlags.Plug` with SSE enabled, bulk responses
announce the SSE endpoint as an OFREP event stream (`eventStreams: [{type:
"sse", endpoint: {requestUri: ".../sse?format=ofrep"}, inactivityDelaySec:
120}]`). In that mode the stream sends `refetchEvaluation` messages, so OFREP
providers re-fetch on change instead of polling.

Point the OpenFeature web SDK's OFREP provider at the mount point:

```ts
import { OpenFeature } from "@openfeature/web-sdk";
import { OFREPWebProvider } from "@openfeature/ofrep-web-provider";

OpenFeature.setProvider(new OFREPWebProvider({ baseUrl: "https://app.example.com/feature-flags" }));
```

### Server-Sent Events

`GET /feature-flags/sse?context=...&keys=...` holds the request open:

```
retry: 3000

id: 9Jx...
event: flags
data: {"flags": {...every evaluation...}, "etag": "9Jx..."}

id: Qe1...
event: flag_changed
data: {"flags": {...only changed evaluations...}, "removed": ["old_flag"], "etag": "Qe1..."}

: ping
```

The stream works like this:

- It subscribes through the instance (`AshFeatureFlags.Instance` subscribers), so every write is seen. That includes Ash resource writes, other nodes via the instance's propagation, and refreshes.
- On each change it re-evaluates only the affected keys for this connection's actor and context, and sends nothing when the results did not change.
- A reconnect with `Last-Event-ID` gets a fresh `flags` snapshot with `"reset": true`. The server keeps no per-client history, and a full snapshot is always correct.
- Heartbeat comments keep proxies from closing idle streams.
- `:max_duration` ends long-lived streams so clients reconnect. That is useful behind load balancers.
- `AshFeatureFlags.Plug.SSE.close_all(instance)` ends every stream, for example before a deploy.

The plug sends `Cache-Control: no-cache, no-transform` and
`X-Accel-Buffering: no`, so Bandit, Cowboy and nginx don't compress or buffer
the stream. The stream occupies its request process. Size your server's
connection limits accordingly.

## Phoenix channel

```elixir
defmodule MyAppWeb.FlagChannel do
  use AshFeatureFlags.Phoenix.Channel,
    instance: MyApp.Flags,
    actor: :current_user
end

# user_socket.ex
channel "feature_flags", MyAppWeb.FlagChannel
channel "feature_flags:*", MyAppWeb.FlagChannel
```

Or route straight to `AshFeatureFlags.Phoenix.Channel` and put the options in
the socket assigns:

```elixir
channel "feature_flags:*", AshFeatureFlags.Phoenix.Channel,
  assigns: %{ash_feature_flags: [instance: MyApp.Flags, actor: :current_user]}
```

The channel accepts the same options as the plugs. Resolvers receive the
socket instead of the conn.

- **Join.** Join `"feature_flags"` or `"feature_flags:<anything>"` with `%{"context" => %{...}, "keys" => [...]}`. The reply is `%{"flags" => ..., "etag" => ...}`, evaluated for the socket's actor.
- **`flags_changed`.** Pushed with `%{"flags" => changed, "removed" => keys, "etag" => ...}` whenever this socket's evaluations change.
- **`set_context`.** Push `"set_context"` with `%{"context" => ...}` to re-evaluate. The reply is the new snapshot.
- **`snapshot`.** Push `"snapshot"` to fetch the current state.

`join/3`, `handle_in/3` and `handle_info/2` are overridable. Call
`join_flags/4`, `handle_flags_in/4` and `handle_flags_info/3` from your own
versions.

## The TypeScript client

`priv/static/ash_feature_flags.ts` is dependency-free. The compiled
`ash_feature_flags.js` and `ash_feature_flags.d.ts` sit next to it. Copy the
files into your assets, or import them from the dependency's path:

```js
// assets/js/app.js (esbuild resolves deps/ in a Phoenix app)
import { createFlagClient } from "../../deps/ash_feature_flags/priv/static/ash_feature_flags.js";
```

```ts
const flags = createFlagClient({
  transport: "sse",              // or "ofrep-poll" or "phoenix"
  url: "/feature-flags",         // the AshFeatureFlags.Plug mount point
  context: { country: "NL" },
  defaults: { new_checkout: false, theme: "classic" },  // used until (or while not) connected
});

await flags.ready(2000);         // resolves on the first snapshot, or after 2 s

flags.isEnabled("new_checkout");          // boolean
flags.getValue("theme", "classic");       // string; the default if missing, failed or another type
flags.getValue("limits", { max: 1 });     // JSON objects too
flags.getVariant("theme");                // "neo" | undefined
flags.all();                              // frozen {key: evaluation}; same object until a change

const off = flags.subscribe(({ changed, removed, reset }) => render());
await flags.setContext({ country: "DE" }); // resolves when the new evaluations arrived
flags.close();
```

### Transports

- **`"sse"`** reads `${url}/sse` with `fetch` streaming. Unlike `EventSource`, it can send custom headers (`headers: () => ({authorization: ...})`) and works in Node. It reconnects with `Last-Event-ID` and honours the server's `retry:`. It also reconnects when nothing arrives for `inactivityTimeout` (45 s, three heartbeats).
- **`"ofrep-poll"`** POSTs to `${url}/ofrep/v1/evaluate/flags` every `pollInterval` (30 s) with `If-None-Match`. It honours `Retry-After` on `429`/`503`.
- **`"phoenix"`** joins `topic` (default `"feature_flags"`) on a phoenix.js `Socket` you pass as `socket`. phoenix.js is not bundled and the client never connects or disconnects your socket. phoenix.js rejoins after reconnects, and each rejoin replaces the state.

```ts
import { Socket } from "phoenix";
const socket = new Socket("/socket", { params: { token } });
socket.connect();
const flags = createFlagClient({ transport: "phoenix", socket, context: { country: "NL" } });
```

### Resilience

- **Reconnects.** Failed connections retry with exponential backoff and jitter (`backoff: {initialDelay, maxDelay, factor, jitter}`).
- **Status.** `flags.status` is one of:
  - `connecting`
  - `ready`
  - `stale`: had data, now reconnecting
  - `error`: never connected, retrying
  - `closed`

  `onStatus(listener)` reports changes.
- **Offline values.** While no server value is known, `getValue` uses the `defaults` option, then the argument's default. Pass `initial` (for example a snapshot rendered into the page) to start with real values.
- **Listener errors.** An error thrown by a listener is reported to `onError` and doesn't break other listeners.

`bucket(salt, value)` and `pickVariant(weights, bucket)` reproduce
`AshFeatureFlags.Bucketing` exactly (sha256, first 32 bits mod 100000). The
Node tests compare them against vectors computed in Elixir.

### React

`ash_feature_flags_react.ts` imports only React's types. Pass your React
module in:

```tsx
import * as React from "react";
import { createFlagHooks } from "./ash_feature_flags_react.js";

export const { useFlag, useFlagEnabled, useFlagVariant, useFlags, useFlagStatus } =
  createFlagHooks(React, flags);

function Checkout() {
  const enabled = useFlagEnabled("new_checkout");
  const theme = useFlag("theme", "classic");
  return enabled ? <NewCheckout theme={theme} /> : <OldCheckout />;
}
```

The hooks use `useSyncExternalStore`, so they are concurrent-rendering safe.
For object defaults, pass a constant, not an inline literal, so the snapshot
stays referentially stable.

### Building the client

The `.js`/`.d.ts` files are committed. After editing the `.ts` sources,
rebuild them with tsc and run the TypeScript tests:

```sh
tsc -p test/js/tsconfig.json
mix test test/ash_feature_flags/web/typescript_client_test.exs
```

The tests run:

- `tsc --strict --noEmit`
- a check that the committed output is current
- `node --test test/js/client.test.mjs` against a real Bandit server (SSE, OFREP polling, Phoenix channel, React bindings)

## ash_typescript (typed RPC and typed channel)

With [ash_typescript](https://hexdocs.pm/ash_typescript) 0.20, a flag
resource can get generated, typed `evaluateFlag`, `evaluateFlags` and
`listFlags` functions, and typed `flag_created` / `flag_updated` /
`flag_destroyed` channel events. `AshFeatureFlags.TypeScript` provides macros
that expand to the plain DSL:

```elixir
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

  actions do
    AshFeatureFlags.TypeScript.actions()        # evaluate / evaluate_all
  end

  calculations do
    AshFeatureFlags.TypeScript.calculations()   # evaluation
  end

  pub_sub do
    module MyAppWeb.Endpoint
    prefix "flag_events"
    AshFeatureFlags.TypeScript.publish_flag_changes()
  end
end

defmodule MyApp.FeatureFlags do
  use Ash.Domain, extensions: [AshTypescript.Rpc]
  require AshFeatureFlags.TypeScript

  typescript_rpc do
    resource MyApp.FeatureFlags.Flag do
      AshFeatureFlags.TypeScript.flag_rpc_actions()   # evaluateFlag, evaluateFlags, listFlags
    end
  end

  resources do
    resource MyApp.FeatureFlags.Flag
  end
end

defmodule MyAppWeb.FlagEventsChannel do
  use AshFeatureFlags.TypeScript.Channel,
    resource: MyApp.FeatureFlags.Flag,
    authorize: &MyAppWeb.Auth.flag_events?/3
end

# user_socket.ex
channel "flag_events:*", MyAppWeb.FlagEventsChannel

# the ash_typescript manifest
use AshTypescript.Manifest,
  otp_app: :my_app,
  domains: [MyApp.FeatureFlags],
  typed_channels: [MyAppWeb.FlagEventsChannel]
```

`mix ash_typescript.codegen` then emits code like this:

```ts
const result = await evaluateFlag({ input: { key: "theme", context: { country: "NL" } },
                                    fields: ["value", "variant", "reason"] });
if (result.success) result.data.value;   // boolean | number | string | null | unknown[] | {...}

const channel = createFlagEventsChannel(socket, "all");
channel.join();
onFlagEventsChannelMessages(channel, {
  flag_updated: ({ key, version, enabled, archived }) => refetch(key),
});
```

The change events carry `AshFeatureFlags.Types.ChangePayload`, not
evaluations, because a PubSub broadcast is the same for every subscriber.
Re-evaluate after an event, or use the SSE/channel transports above, which
push per-client evaluations. The default topic prefix `flag_events` keeps
these events apart from `AshFeatureFlags.Phoenix.Channel`'s
`feature_flags` topic.

### Why `actions/0` and `calculations/0` are needed

The stock `evaluate`, `evaluate_all` and `evaluation` return
`AshFeatureFlags.Types.EvaluationResult`, whose `value` is
`AshFeatureFlags.Types.JSONValue`. That type is stored as `:map` (it wraps
scalars so they fit map columns). ash_typescript 0.20, through ash_rpc 0.2,
treats every `storage_type :map` type as a map whose fields must be
declared. It rejects such a type even with a `typescript_type/0` callback or
a manifest `scalar` entry, with "returns an undeclared custom type ... at
returns → value". A `read` RPC types every public field of the records,
including the `evaluation` calculation, so `listFlags` is affected too.

`AshFeatureFlags.TypeScript.actions/0` and `calculations/0` define the same
actions and calculation, with the same implementation, returning
`AshFeatureFlags.TypeScript.Evaluation`. Its `value` type
(`AshFeatureFlags.TypeScript.JSONValue`) is not map-like. `AshFeatureFlags.Resource` only adds
what the resource doesn't define, so these replace the stock ones. A future
ash_typescript that accepts scalar declarations for map-stored types would
make them unnecessary.

The integration test (`test/ash_feature_flags/web/typescript_integration_test.exs`)
checks four things:

- It generates the files into `test/tmp/ash_typescript`.
- It type-checks them, plus a consumer file, with `tsc --strict`.
- It calls the RPC actions through `AshRpc.run_action/4`.
- It asserts the typed channel pushes.
