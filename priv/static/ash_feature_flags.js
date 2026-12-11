/**
 * ash_feature_flags browser/Node client.
 *
 * Dependency-free and framework-agnostic. Keeps the flag evaluations of one
 * evaluation context up to date over one of three transports served by the
 * `ash_feature_flags` Elixir library:
 *
 *  - `"sse"`: Server-Sent Events from `AshFeatureFlags.Plug.SSE` (read with
 *    `fetch` streaming, so custom headers and `Last-Event-ID` work everywhere)
 *  - `"ofrep-poll"`: OpenFeature Remote Evaluation Protocol bulk evaluation from
 *    `AshFeatureFlags.Plug.OFREP`, polled with `If-None-Match`
 *  - `"phoenix"`: the `AshFeatureFlags.Phoenix.Channel` channel over a phoenix.js
 *    `Socket` you pass in (phoenix.js is not bundled)
 *
 * @example
 * import { createFlagClient } from "./ash_feature_flags";
 *
 * const flags = createFlagClient({
 *   transport: "sse",
 *   url: "/feature-flags",
 *   context: { country: "NL" },
 *   defaults: { new_checkout: false },
 * });
 *
 * await flags.ready();
 * if (flags.isEnabled("new_checkout")) showNewCheckout();
 * const unsubscribe = flags.subscribe(({ changed }) => console.log("changed", Object.keys(changed)));
 */
class HttpError extends Error {
    constructor(status, retryAfter) {
        super(`HTTP ${status}`);
        this.status = status;
        this.retryAfter = retryAfter;
    }
}
/** The JSON type of a value: "null", "array", "object", "boolean", "number" or "string". */
export function jsonType(value) {
    if (value === null || value === undefined)
        return "null";
    if (Array.isArray(value))
        return "array";
    return typeof value;
}
/** Computes `{changed, removed}` between two snapshots. */
export function diffSnapshots(previous, next) {
    const changed = {};
    for (const key of Object.keys(next)) {
        if (!(key in previous) || !jsonEqual(previous[key], next[key]))
            changed[key] = next[key];
    }
    const removed = Object.keys(previous).filter((key) => !(key in next));
    return { changed, removed };
}
function jsonEqual(a, b) {
    if (a === b)
        return true;
    if (typeof a !== "object" || typeof b !== "object" || a === null || b === null)
        return false;
    if (Array.isArray(a) !== Array.isArray(b))
        return false;
    const ka = Object.keys(a);
    const kb = Object.keys(b);
    if (ka.length !== kb.length)
        return false;
    return ka.every((k) => jsonEqual(a[k], b[k]));
}
/**
 * The deterministic bucket (0..99999) of `value` for a flag `salt`, identical
 * to `AshFeatureFlags.Bucketing.bucket/2`: the first 32 bits (big endian) of
 * sha256(`${salt}.${value}`) modulo 100000. Uses Web Crypto.
 */
export async function bucket(salt, value) {
    const data = new TextEncoder().encode(`${salt}.${value ?? ""}`);
    const digest = await globalThis.crypto.subtle.digest("SHA-256", data);
    return new DataView(digest).getUint32(0, false) % 100000;
}
/**
 * Picks the variant of a percentage split (weights in percent, up to three
 * decimals) for a bucket, walking variants in sorted name order, exactly like
 * `AshFeatureFlags.Bucketing.pick/2`.
 */
export function pickVariant(weights, bucketValue) {
    const names = Object.keys(weights).sort(compareNames);
    let upper = 0;
    for (const name of names) {
        upper += Math.round(weights[name] * 1000);
        if (bucketValue < upper)
            return name;
    }
    return names[names.length - 1];
}
// Elixir sorts binaries bytewise; compare UTF-16 code units of ASCII-like keys the same way.
function compareNames(a, b) {
    return a < b ? -1 : a > b ? 1 : 0;
}
/** Creates a client. See `FlagClientOptions`. */
export function createFlagClient(options) {
    return new FlagClientImpl(options);
}
const EMPTY = Object.freeze({});
class FlagClientImpl {
    constructor(options) {
        this.options = options;
        this.listeners = new Set();
        this.statusListeners = new Set();
        this.currentStatus = "connecting";
        this.hasServerState = false;
        this.readyWaiters = [];
        this.contextWaiters = [];
        this.generation = 0;
        this.attempt = 0;
        this.timer = null;
        this.abort = null;
        this.lastEventId = null;
        this.serverRetry = null;
        this.etag = null;
        this.channel = null;
        this.started = false;
        this.context = { ...(options.context ?? {}) };
        this.state = options.initial ? Object.freeze({ ...options.initial }) : EMPTY;
        if (options.transport === "phoenix" && !options.socket)
            throw new Error("the phoenix transport needs `socket`");
        if (options.transport !== "phoenix" && !options.url && !options.sseUrl && !options.ofrepUrl) {
            throw new Error(`the ${options.transport} transport needs \`url\``);
        }
        if (options.autoStart !== false)
            this.start();
    }
    get status() {
        return this.currentStatus;
    }
    // -- reading -------------------------------------------------------------------
    getEvaluation(key) {
        return Object.prototype.hasOwnProperty.call(this.state, key) ? this.state[key] : undefined;
    }
    getValue(key, defaultValue) {
        const evaluation = this.getEvaluation(key);
        if (evaluation && !evaluation.errorCode && matchesType(evaluation.value, defaultValue)) {
            return evaluation.value;
        }
        const defaults = this.options.defaults;
        if (!evaluation && defaults && Object.prototype.hasOwnProperty.call(defaults, key)) {
            const offline = defaults[key];
            if (matchesType(offline, defaultValue))
                return offline;
        }
        return defaultValue;
    }
    isEnabled(key, defaultValue = false) {
        return this.getValue(key, defaultValue) === true;
    }
    getVariant(key) {
        const variant = this.getEvaluation(key)?.variant;
        return variant ?? undefined;
    }
    all() {
        return this.state;
    }
    getContext() {
        return { ...this.context };
    }
    subscribe(listener) {
        this.listeners.add(listener);
        return () => {
            this.listeners.delete(listener);
        };
    }
    onStatus(listener) {
        this.statusListeners.add(listener);
        return () => {
            this.statusListeners.delete(listener);
        };
    }
    ready(timeoutMs) {
        if (this.hasServerState)
            return Promise.resolve();
        return new Promise((resolve) => {
            let timer;
            const done = () => {
                if (timer !== undefined)
                    clearTimeout(timer);
                resolve();
            };
            this.readyWaiters.push(done);
            if (timeoutMs !== undefined)
                timer = setTimeout(done, timeoutMs);
        });
    }
    // -- lifecycle -------------------------------------------------------------------
    start() {
        if (this.started)
            return;
        this.started = true;
        this.attempt = 0;
        if (this.currentStatus === "closed")
            this.setStatus(this.hasServerState ? "stale" : "connecting");
        this.connect();
    }
    close() {
        this.started = false;
        this.generation++;
        this.clearTimer();
        this.abort?.abort();
        this.abort = null;
        if (this.channel) {
            this.channel.leave();
            this.channel = null;
        }
        this.setStatus("closed");
        this.flushContextWaiters();
    }
    setContext(context) {
        this.context = { ...context };
        const done = new Promise((resolve) => this.contextWaiters.push(resolve));
        if (!this.started) {
            this.flushContextWaiters();
            return done;
        }
        switch (this.options.transport) {
            case "phoenix":
                if (this.channel) {
                    const generation = this.generation;
                    this.channel
                        .push("set_context", { context: this.context })
                        .receive("ok", (reply) => {
                        if (generation === this.generation && reply?.flags)
                            this.replace(reply.flags);
                    })
                        .receive("error", (error) => this.reportError(error))
                        .receive("timeout", () => this.reportError(new Error("set_context timed out")));
                }
                break;
            default:
                // reconnect (sse) or poll at once (ofrep) with the new context
                this.lastEventId = null;
                this.etag = null;
                this.restart(0);
        }
        return done;
    }
    // -- state ---------------------------------------------------------------------------
    replace(flags) {
        const next = Object.freeze({ ...flags });
        const { changed, removed } = diffSnapshots(this.state, next);
        this.state = next;
        this.serverStateArrived();
        this.emit({ changed, removed, reset: true, flags: next });
    }
    apply(changed, removed) {
        const next = { ...this.state, ...changed };
        for (const key of removed)
            delete next[key];
        this.state = Object.freeze(next);
        this.emit({ changed, removed, reset: false, flags: this.state });
    }
    serverStateArrived() {
        this.hasServerState = true;
        this.attempt = 0;
        this.setStatus("ready");
        const waiters = this.readyWaiters;
        this.readyWaiters = [];
        for (const resolve of waiters)
            resolve();
        this.flushContextWaiters();
    }
    flushContextWaiters() {
        const waiters = this.contextWaiters;
        this.contextWaiters = [];
        for (const resolve of waiters)
            resolve();
    }
    emit(change) {
        if (Object.keys(change.changed).length === 0 && change.removed.length === 0 && !change.reset)
            return;
        for (const listener of [...this.listeners]) {
            try {
                listener(change);
            }
            catch (error) {
                this.reportError(error);
            }
        }
    }
    setStatus(status) {
        if (status === this.currentStatus)
            return;
        this.currentStatus = status;
        for (const listener of [...this.statusListeners]) {
            try {
                listener(status);
            }
            catch (error) {
                this.reportError(error);
            }
        }
    }
    reportError(error) {
        if (this.options.onError)
            this.options.onError(error);
    }
    // -- connection management ----------------------------------------------------------
    connect() {
        if (!this.started)
            return;
        const generation = ++this.generation;
        switch (this.options.transport) {
            case "sse":
                void this.runSse(generation);
                break;
            case "ofrep-poll":
                void this.poll(generation);
                break;
            case "phoenix":
                this.joinChannel(generation);
                break;
        }
    }
    restart(delay) {
        this.generation++;
        this.clearTimer();
        this.abort?.abort();
        this.abort = null;
        this.timer = setTimeout(() => this.connect(), delay);
    }
    clearTimer() {
        if (this.timer !== null)
            clearTimeout(this.timer);
        this.timer = null;
    }
    failed(generation, error, retryAfter = null) {
        if (generation !== this.generation || !this.started)
            return;
        this.reportError(error);
        this.setStatus(this.hasServerState ? "stale" : "error");
        const delay = retryAfter ?? this.backoffDelay();
        this.attempt++;
        this.clearTimer();
        this.timer = setTimeout(() => this.connect(), delay);
    }
    backoffDelay() {
        const b = this.options.backoff ?? {};
        const initial = b.initialDelay ?? this.serverRetry ?? 1000;
        const max = b.maxDelay ?? 30000;
        const factor = b.factor ?? 2;
        const jitter = Math.min(Math.max(b.jitter ?? 0.3, 0), 1);
        const delay = Math.min(max, initial * Math.pow(factor, this.attempt));
        return Math.round(delay * (1 - jitter * Math.random()));
    }
    async headers(extra) {
        const option = this.options.headers;
        const custom = typeof option === "function" ? await option() : (option ?? {});
        return { ...extra, ...custom };
    }
    fetchImpl() {
        const impl = this.options.fetch ?? globalThis.fetch;
        if (!impl)
            throw new Error("no fetch implementation available");
        return impl;
    }
    // -- SSE -------------------------------------------------------------------------------
    sseUrl() {
        const base = this.options.sseUrl ?? `${trimSlash(this.options.url ?? "")}/sse`;
        const params = [];
        if (Object.keys(this.context).length > 0)
            params.push(`context=${encodeURIComponent(JSON.stringify(this.context))}`);
        if (this.options.keys && this.options.keys.length > 0)
            params.push(`keys=${encodeURIComponent(this.options.keys.join(","))}`);
        if (params.length === 0)
            return base;
        return base + (base.includes("?") ? "&" : "?") + params.join("&");
    }
    async runSse(generation) {
        const controller = new AbortController();
        this.abort = controller;
        let inactivity = null;
        const timeout = this.options.inactivityTimeout ?? 45000;
        const touch = () => {
            if (inactivity !== null)
                clearTimeout(inactivity);
            inactivity = setTimeout(() => controller.abort(), timeout);
        };
        try {
            const extra = { accept: "text/event-stream" };
            if (this.lastEventId)
                extra["last-event-id"] = this.lastEventId;
            touch();
            const response = await this.fetchImpl()(this.sseUrl(), {
                headers: await this.headers(extra),
                credentials: this.options.credentials ?? "same-origin",
                cache: "no-store",
                signal: controller.signal,
            });
            if (!response.ok || !response.body)
                throw new HttpError(response.status, retryAfter(response));
            const reader = response.body.getReader();
            const decoder = new TextDecoder();
            const parser = new SseParser((event) => {
                if (generation === this.generation)
                    this.handleSseEvent(event);
            });
            for (;;) {
                const { done, value } = await reader.read();
                if (done)
                    break;
                touch();
                if (generation !== this.generation) {
                    controller.abort();
                    return;
                }
                parser.push(decoder.decode(value, { stream: true }));
            }
            // the server ended the stream (deploy, max duration): reconnect after `retry`
            this.failed(generation, new Error("stream ended"), this.serverRetry ?? null);
        }
        catch (error) {
            if (generation !== this.generation)
                return;
            this.failed(generation, error, error instanceof HttpError ? error.retryAfter : null);
        }
        finally {
            if (inactivity !== null)
                clearTimeout(inactivity);
        }
    }
    handleSseEvent(event) {
        if (event.retry !== undefined)
            this.serverRetry = event.retry;
        if (event.id !== undefined)
            this.lastEventId = event.id;
        if (event.data === undefined)
            return;
        let data;
        try {
            data = JSON.parse(event.data);
        }
        catch (error) {
            this.reportError(error);
            return;
        }
        if (event.event === "flags") {
            this.replace(data.flags ?? {});
        }
        else if (event.event === "flag_changed") {
            this.apply(data.flags ?? {}, data.removed ?? []);
        }
    }
    // -- OFREP polling -------------------------------------------------------------------------
    async poll(generation) {
        const controller = new AbortController();
        this.abort = controller;
        const base = trimSlash(this.options.ofrepUrl ?? this.options.url ?? "");
        try {
            const extra = { "content-type": "application/json", accept: "application/json" };
            if (this.etag)
                extra["if-none-match"] = this.etag;
            const response = await this.fetchImpl()(`${base}/ofrep/v1/evaluate/flags`, {
                method: "POST",
                headers: await this.headers(extra),
                credentials: this.options.credentials ?? "same-origin",
                cache: "no-store",
                body: JSON.stringify({ context: this.context }),
                signal: controller.signal,
            });
            if (generation !== this.generation)
                return;
            if (response.status === 304) {
                this.serverStateArrived();
            }
            else if (response.ok) {
                const body = (await response.json());
                if (generation !== this.generation)
                    return;
                this.etag = response.headers.get("etag");
                this.replace(fromOfrep(body.flags ?? []));
            }
            else {
                throw new HttpError(response.status, retryAfter(response));
            }
            this.clearTimer();
            this.timer = setTimeout(() => this.connect(), this.options.pollInterval ?? 30000);
        }
        catch (error) {
            if (generation !== this.generation)
                return;
            this.failed(generation, error, error instanceof HttpError ? error.retryAfter : null);
        }
    }
    // -- Phoenix channel ---------------------------------------------------------------------------
    joinChannel(generation) {
        const socket = this.options.socket;
        const params = () => {
            const p = { context: this.context };
            if (this.options.keys)
                p.keys = this.options.keys;
            return p;
        };
        const channel = socket.channel(this.options.topic ?? "feature_flags", params);
        this.channel = channel;
        channel.on("flags_changed", (payload) => {
            if (generation === this.generation)
                this.apply(payload?.flags ?? {}, payload?.removed ?? []);
        });
        // phoenix.js rejoins after reconnects and runs these callbacks again
        channel
            .join()
            .receive("ok", (reply) => {
            if (generation === this.generation)
                this.replace(reply?.flags ?? {});
        })
            .receive("error", (error) => {
            if (generation !== this.generation)
                return;
            this.reportError(error);
            this.setStatus(this.hasServerState ? "stale" : "error");
        })
            .receive("timeout", () => {
            if (generation === this.generation)
                this.setStatus(this.hasServerState ? "stale" : "error");
        });
    }
}
function fromOfrep(items) {
    const flags = {};
    for (const item of items) {
        if (item.errorCode) {
            flags[item.key] = {
                key: item.key,
                value: null,
                reason: "ERROR",
                errorCode: item.errorCode,
                errorDetails: item.errorDetails,
            };
        }
        else {
            const metadata = item.metadata ?? {};
            const evaluation = {
                key: item.key,
                value: item.value === undefined ? null : item.value,
                variant: item.variant ?? null,
                reason: typeof metadata.reason === "string" ? metadata.reason : (item.reason ?? "UNKNOWN"),
                version: typeof metadata.version === "number" ? metadata.version : null,
            };
            if (typeof metadata.ruleId === "string")
                evaluation.ruleId = metadata.ruleId;
            flags[item.key] = evaluation;
        }
    }
    return flags;
}
function matchesType(value, defaultValue) {
    if (defaultValue === null || defaultValue === undefined)
        return true;
    return jsonType(value) === jsonType(defaultValue);
}
function trimSlash(url) {
    return url.endsWith("/") ? url.slice(0, -1) : url;
}
function retryAfter(response) {
    const header = response.headers.get("retry-after");
    if (!header)
        return null;
    const seconds = Number(header);
    if (!Number.isNaN(seconds))
        return seconds * 1000;
    const date = Date.parse(header);
    return Number.isNaN(date) ? null : Math.max(0, date - Date.now());
}
/**
 * An incremental `text/event-stream` parser (WHATWG rules: `event`, `data`,
 * `id`, `retry` fields, comments, CRLF/LF/CR line endings).
 */
export class SseParser {
    constructor(onEvent) {
        this.onEvent = onEvent;
        this.buffer = "";
        this.eventName = "";
        this.data = [];
        this.sawField = false;
    }
    push(text) {
        this.buffer += text;
        for (;;) {
            const match = /\r\n|\r|\n/.exec(this.buffer);
            if (!match)
                return;
            // a lone CR at the end may be the first half of CRLF
            if (match[0] === "\r" && match.index === this.buffer.length - 1)
                return;
            const line = this.buffer.slice(0, match.index);
            this.buffer = this.buffer.slice(match.index + match[0].length);
            this.line(line);
        }
    }
    line(line) {
        if (line === "") {
            this.dispatch();
            return;
        }
        if (line.startsWith(":"))
            return;
        const colon = line.indexOf(":");
        const field = colon === -1 ? line : line.slice(0, colon);
        let value = colon === -1 ? "" : line.slice(colon + 1);
        if (value.startsWith(" "))
            value = value.slice(1);
        this.sawField = true;
        switch (field) {
            case "event":
                this.eventName = value;
                break;
            case "data":
                this.data.push(value);
                break;
            case "id":
                if (!value.includes("\0"))
                    this.id = value;
                break;
            case "retry":
                if (/^\d+$/.test(value))
                    this.retry = Number(value);
                break;
        }
    }
    dispatch() {
        if (!this.sawField)
            return;
        const event = { event: this.eventName || "message" };
        if (this.data.length > 0)
            event.data = this.data.join("\n");
        if (this.id !== undefined)
            event.id = this.id;
        if (this.retry !== undefined)
            event.retry = this.retry;
        this.eventName = "";
        this.data = [];
        this.retry = undefined;
        this.sawField = false;
        this.onEvent(event);
    }
}
