// Node tests for priv/static/ash_feature_flags.js.
//
// Run from ExUnit (test/ash_feature_flags/web/typescript_client_test.exs), which
// starts a real Bandit/Phoenix server and passes:
//   FLAGS_URL      base URL of the test endpoint (http://127.0.0.1:PORT)
//   CLIENT_JS      path of the compiled client
//   REACT_JS       path of the compiled React bindings
//   PHOENIX_JS     path of phoenix.mjs (from the phoenix dependency)
//   BUCKET_VECTORS JSON [[salt, value, bucket], ...] computed by AshFeatureFlags.Bucketing
//
// Every wait is event driven (client listeners) with a timeout as a failure guard.
import { test } from "node:test";
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const base = process.env.FLAGS_URL;
assert.ok(base, "FLAGS_URL must be set");
const client = await import(pathToFileURL(process.env.CLIENT_JS).href);
const react = await import(pathToFileURL(process.env.REACT_JS).href);
const { Socket } = await import(pathToFileURL(process.env.PHOENIX_JS).href);
const { createFlagClient, SseParser, diffSnapshots, bucket, pickVariant } = client;

const fastBackoff = { initialDelay: 20, maxDelay: 100, jitter: 0 };

/** Resolves with the first change for which `predicate(client)` holds (checked now and on every change). */
function waitFor(flags, predicate, label, timeout = 5000) {
  return new Promise((resolve, reject) => {
    if (predicate(flags)) return resolve(undefined);
    const timer = setTimeout(() => {
      unsubscribe();
      reject(new Error(`timed out waiting for ${label}; flags: ${JSON.stringify(flags.all())}`));
    }, timeout);
    const unsubscribe = flags.subscribe((change) => {
      if (predicate(flags)) {
        clearTimeout(timer);
        unsubscribe();
        resolve(change);
      }
    });
  });
}

function waitForStatus(flags, status, timeout = 5000) {
  return new Promise((resolve, reject) => {
    if (flags.status === status) return resolve();
    const timer = setTimeout(() => {
      off();
      reject(new Error(`timed out waiting for status ${status}, now ${flags.status}`));
    }, timeout);
    const off = flags.onStatus((s) => {
      if (s === status) {
        clearTimeout(timer);
        off();
        resolve();
      }
    });
  });
}

async function control(method, path, body) {
  const response = await fetch(`${base}${path}`, {
    method,
    headers: { "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  assert.equal(response.status, 204, `${method} ${path}`);
}

const putFlag = (flag) => control("POST", "/test/flags", flag);
const deleteFlag = (key) => control("DELETE", `/test/flags/${key}`);

// -- pure helpers -------------------------------------------------------------------

test("SseParser handles fields, comments, multi-line data and split chunks", () => {
  const events = [];
  const parser = new SseParser((e) => events.push(e));
  parser.push("retry: 200\n\n: ping\n\nevent: flags\nid: a");
  parser.push("bc\ndata: {\"x\":\ndata: 1}\r\n\r");
  parser.push("\ndata: plain\n\n");
  assert.deepEqual(events, [
    { event: "message", retry: 200 },
    { event: "flags", id: "abc", data: '{"x":\n1}' },
    { event: "message", id: "abc", data: "plain" },
  ]);
});

test("diffSnapshots reports changed and removed keys", () => {
  const a = { x: { key: "x", value: 1, reason: "STATIC" }, y: { key: "y", value: { a: [1] }, reason: "STATIC" } };
  const b = { y: { key: "y", value: { a: [1] }, reason: "STATIC" }, z: { key: "z", value: true, reason: "STATIC" } };
  assert.deepEqual(diffSnapshots(a, b), { changed: { z: b.z }, removed: ["x"] });
});

test("bucket and pickVariant match AshFeatureFlags.Bucketing", async () => {
  const vectors = JSON.parse(process.env.BUCKET_VECTORS ?? "[]");
  assert.ok(vectors.length > 0);
  for (const [salt, value, expected, variant] of vectors) {
    const b = await bucket(salt, value);
    assert.equal(b, expected, `bucket(${salt}, ${value})`);
    assert.equal(pickVariant({ control: 33.333, treatment: 33.333, zz: 33.334 }, b), variant);
  }
});

// -- SSE ------------------------------------------------------------------------------------

test("sse: snapshot, live updates, removals, context changes and reconnects", async () => {
  const errors = [];
  const flags = createFlagClient({
    transport: "sse",
    url: `${base}/flags`,
    context: { targetingKey: "user-1", country: "NL" },
    headers: async () => ({ "x-user-id": "user-1" }),
    backoff: fastBackoff,
    onError: (e) => errors.push(e),
  });

  try {
    await flags.ready(5000);
    assert.equal(flags.status, "ready");
    assert.equal(flags.isEnabled("new_checkout"), true);
    assert.equal(flags.isEnabled("dark_mode", true), false);
    assert.equal(flags.isEnabled("admin_panel"), false);
    assert.equal(flags.getValue("theme", "classic"), "neo");
    assert.equal(flags.getVariant("theme"), "neo");
    assert.deepEqual(flags.getValue("limits", {}), { max: 10 });
    // wrong type -> the given default
    assert.equal(flags.getValue("theme", false), false);
    assert.equal(flags.getValue("missing", "fallback"), "fallback");

    const snapshot = flags.all();
    assert.equal(flags.all(), snapshot, "all() is stable between changes");

    // a new flag arrives as a diff
    const added = waitFor(flags, (f) => f.isEnabled("sse_live"), "sse_live on");
    await putFlag({ key: "sse_live", enabled: true });
    const change = await added;
    assert.equal(change.reset, false);
    assert.deepEqual(Object.keys(change.changed), ["sse_live"]);
    assert.notEqual(flags.all(), snapshot);

    // an update
    const disabled = waitFor(flags, (f) => f.getEvaluation("sse_live")?.value === false, "sse_live off");
    await putFlag({ key: "sse_live", enabled: false });
    await disabled;

    // a deletion
    const removed = waitFor(flags, (f) => f.getEvaluation("sse_live") === undefined, "sse_live removed");
    await deleteFlag("sse_live");
    assert.deepEqual((await removed).removed, ["sse_live"]);

    // a new context reconnects and replaces the state
    await flags.setContext({ targetingKey: "user-1", country: "DE" });
    assert.equal(flags.getValue("theme", "x"), "classic");
    assert.deepEqual(flags.getContext(), { targetingKey: "user-1", country: "DE" });

    // the server ends the stream: the client reconnects (Last-Event-ID) and gets a fresh snapshot
    const stale = waitForStatus(flags, "stale");
    const reset = new Promise((resolve) => {
      const off = flags.subscribe((c) => {
        if (c.reset) {
          off();
          resolve(c);
        }
      });
    });
    await control("POST", "/test/close-streams");
    await stale;
    await reset;
    await waitForStatus(flags, "ready");

    // and still receives changes afterwards
    const again = waitFor(flags, (f) => f.isEnabled("sse_after"), "sse_after on");
    await putFlag({ key: "sse_after", enabled: true });
    await again;
    await deleteFlag("sse_after");
    assert.ok(errors.length >= 1, "the closed stream was reported to onError");
  } finally {
    flags.close();
  }
  assert.equal(flags.status, "closed");
});

test("sse: keys limit the subscription and admin actors get their own evaluation", async () => {
  const flags = createFlagClient({
    transport: "sse",
    url: `${base}/flags/`,
    keys: ["admin_panel"],
    headers: { "x-user-id": "root", "x-admin": "true" },
    backoff: fastBackoff,
  });
  try {
    await flags.ready(5000);
    assert.deepEqual(Object.keys(flags.all()), ["admin_panel"]);
    assert.equal(flags.isEnabled("admin_panel"), true);
  } finally {
    flags.close();
  }
});

test("offline: defaults are served while the server cannot be reached", async () => {
  const errors = [];
  const flags = createFlagClient({
    transport: "sse",
    // port 9 (discard) on loopback is closed in the test environment
    url: "http://127.0.0.1:9/flags",
    defaults: { new_checkout: true, theme: "offline" },
    initial: { cached: { key: "cached", value: 3, reason: "STATIC" } },
    backoff: fastBackoff,
    onError: (e) => errors.push(e),
  });
  try {
    await waitForStatus(flags, "error");
    assert.equal(flags.isEnabled("new_checkout"), true);
    assert.equal(flags.getValue("theme", "x"), "offline");
    assert.equal(flags.getValue("theme", 1), 1, "defaults of another type are ignored");
    assert.equal(flags.getValue("cached", 0), 3, "initial evaluations are used");
    assert.ok(errors.length >= 1);
  } finally {
    flags.close();
  }
});

// -- OFREP polling ----------------------------------------------------------------------------

test("ofrep-poll: bulk evaluation, ETag revalidation and changes", async () => {
  const statuses = [];
  const recordingFetch = async (input, init) => {
    const response = await fetch(input, init);
    statuses.push({ status: response.status, ifNoneMatch: new Headers(init?.headers).get("if-none-match") });
    return response;
  };

  const flags = createFlagClient({
    transport: "ofrep-poll",
    url: `${base}/flags`,
    context: { targetingKey: "user-2", country: "NL" },
    pollInterval: 50,
    fetch: recordingFetch,
    backoff: fastBackoff,
  });

  try {
    await flags.ready(5000);
    assert.equal(flags.isEnabled("new_checkout"), true);
    assert.equal(flags.getValue("theme", "classic"), "neo");
    assert.equal(flags.getEvaluation("theme").reason, "TARGETING_MATCH");
    assert.equal(flags.getEvaluation("theme").ruleId, "beta");
    assert.deepEqual(flags.getValue("limits", {}), { max: 10 });

    // the next polls revalidate with If-None-Match and get 304s
    const snapshot = flags.all();
    await new Promise((resolve, reject) => {
      const deadline = setTimeout(() => reject(new Error(`no 304 in ${JSON.stringify(statuses)}`)), 5000);
      const check = setInterval(() => {
        if (statuses.some((s) => s.status === 304 && s.ifNoneMatch)) {
          clearInterval(check);
          clearTimeout(deadline);
          resolve();
        }
      }, 10);
    });
    assert.equal(flags.all(), snapshot, "a 304 keeps the state object");

    const changed = waitFor(flags, (f) => f.isEnabled("dark_mode"), "dark_mode on");
    await putFlag({ key: "dark_mode", enabled: true });
    const change = await changed;
    assert.deepEqual(Object.keys(change.changed), ["dark_mode"]);

    const back = waitFor(flags, (f) => !f.isEnabled("dark_mode", true), "dark_mode off");
    await putFlag({ key: "dark_mode", enabled: false });
    await back;

    await flags.setContext({ targetingKey: "user-2", country: "BE" });
    assert.equal(flags.getValue("theme", "x"), "classic");
  } finally {
    flags.close();
  }
});

// -- Phoenix channel ------------------------------------------------------------------------------

test("phoenix: join snapshot, flags_changed pushes and set_context", async () => {
  const socket = new Socket(`${base.replace(/^http/, "ws")}/socket`, {
    params: { user_id: "admin-1", admin: "true" },
    reconnectAfterMs: () => 50,
  });
  socket.connect();

  const flags = createFlagClient({
    transport: "phoenix",
    socket,
    context: { country: "NL" },
  });

  try {
    await flags.ready(5000);
    assert.equal(flags.isEnabled("admin_panel"), true);
    assert.equal(flags.getValue("theme", "classic"), "neo");

    const added = waitFor(flags, (f) => f.isEnabled("ws_live"), "ws_live on");
    await putFlag({ key: "ws_live", enabled: true });
    const change = await added;
    assert.equal(change.reset, false);

    const removed = waitFor(flags, (f) => f.getEvaluation("ws_live") === undefined, "ws_live removed");
    await deleteFlag("ws_live");
    await removed;

    await flags.setContext({ country: "FR" });
    assert.equal(flags.getValue("theme", "x"), "classic");
  } finally {
    flags.close();
    socket.disconnect();
  }
});

// -- React bindings ------------------------------------------------------------------------------------

test("react hooks read through useSyncExternalStore", async () => {
  const flags = createFlagClient({
    transport: "sse",
    url: `${base}/flags`,
    autoStart: false,
    initial: { beta: { key: "beta", value: true, variant: "on", reason: "STATIC" } },
  });
  const subscriptions = [];
  const fakeReact = {
    useSyncExternalStore(subscribe, getSnapshot) {
      subscriptions.push(subscribe(() => {}));
      assert.equal(getSnapshot(), getSnapshot(), "snapshots are stable");
      return getSnapshot();
    },
  };
  const hooks = react.createFlagHooks(fakeReact, flags);
  assert.equal(hooks.useFlagEnabled("beta"), true);
  assert.equal(hooks.useFlag("beta", false), true);
  assert.equal(hooks.useFlagVariant("beta"), "on");
  assert.equal(hooks.useFlags(), flags.all());
  assert.equal(hooks.useFlagStatus(), "connecting");
  for (const unsubscribe of subscriptions) unsubscribe();
  flags.close();
});
