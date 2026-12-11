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

/** Any JSON value a flag can evaluate to. */
export type FlagValue = boolean | number | string | null | FlagValue[] | { [key: string]: FlagValue };

/** Widens literal defaults (`"classic"`, `true`, `3`) to their primitive type. */
export type Widen<T> = T extends boolean ? boolean : T extends number ? number : T extends string ? string : T;

/** The evaluation context sent to the server (OpenFeature style). */
export interface EvaluationContext {
  targetingKey?: string;
  [attribute: string]: unknown;
}

/** One evaluated flag, as sent by the snapshot, SSE and channel endpoints. */
export interface FlagEvaluation {
  key: string;
  value: FlagValue;
  variant?: string | null;
  reason: string;
  version?: number | null;
  ruleId?: string;
  errorCode?: string;
  errorDetails?: string;
}

/** Every evaluation by flag key. The object is immutable and replaced on change. */
export type FlagSnapshot = Readonly<Record<string, FlagEvaluation>>;

/**
 * `connecting`: no data yet; `ready`: connected and up to date; `stale`: had
 * data, connection lost, reconnecting; `error`: never got data, retrying;
 * `closed`: `close()` was called.
 */
export type FlagStatus = "connecting" | "ready" | "stale" | "error" | "closed";

/** What a listener receives. */
export interface FlagChange {
  /** Evaluations that are new or differ from the previous state. */
  changed: Record<string, FlagEvaluation>;
  /** Keys that disappeared. */
  removed: string[];
  /** True when the whole state was replaced (snapshot, reconnect, context change). */
  reset: boolean;
  /** The full state after the change. */
  flags: FlagSnapshot;
}

export type FlagListener = (change: FlagChange) => void;
export type StatusListener = (status: FlagStatus) => void;

/** The subset of a phoenix.js `Push` the client uses. */
export interface PhoenixPushLike {
  receive(status: string, callback: (response?: any) => unknown): PhoenixPushLike;
}

/** The subset of a phoenix.js `Channel` the client uses. */
export interface PhoenixChannelLike {
  join(timeout?: number): PhoenixPushLike;
  leave(timeout?: number): unknown;
  push(event: string, payload: object, timeout?: number): PhoenixPushLike;
  on(event: string, callback: (payload?: any) => void): number;
  off(event: string, ref?: number): void;
}

/** The subset of a phoenix.js `Socket` the client uses. */
export interface PhoenixSocketLike {
  channel(topic: string, params?: object | (() => object)): PhoenixChannelLike;
}

export interface BackoffOptions {
  /** First reconnect delay in ms (default 1000, or the server's `retry:` for SSE). */
  initialDelay?: number;
  /** Largest delay in ms (default 30000). */
  maxDelay?: number;
  /** Growth factor per failed attempt (default 2). */
  factor?: number;
  /** Random reduction of each delay, 0..1 (default 0.3). */
  jitter?: number;
}

export type HeadersOption = Record<string, string> | (() => Record<string, string> | Promise<Record<string, string>>);

export interface FlagClientOptions {
  transport: "sse" | "ofrep-poll" | "phoenix";
  /** Where `AshFeatureFlags.Plug` is mounted, e.g. `"/feature-flags"` (sse, ofrep-poll). */
  url?: string;
  /** Explicit SSE endpoint (defaults to `${url}/sse`). */
  sseUrl?: string;
  /** Explicit OFREP base (defaults to `url`; `/ofrep/v1/evaluate/flags` is appended). */
  ofrepUrl?: string;
  /** phoenix.js socket (phoenix transport). It is not connected or disconnected by the client. */
  socket?: PhoenixSocketLike;
  /** Channel topic (default `"feature_flags"`). */
  topic?: string;
  /** The evaluation context (default `{}`). */
  context?: EvaluationContext;
  /** Only these flags (sse, phoenix). */
  keys?: string[];
  /** Values used while no server evaluation is known (offline, before the first snapshot). */
  defaults?: Record<string, FlagValue>;
  /** A snapshot to start from, e.g. rendered into the page by the server. */
  initial?: Record<string, FlagEvaluation>;
  /** OFREP polling interval in ms (default 30000). */
  pollInterval?: number;
  /** SSE: reconnect when nothing (not even a heartbeat) arrived for this long, in ms (default 45000). */
  inactivityTimeout?: number;
  /** Extra request headers (sse, ofrep-poll), e.g. an `authorization` header. */
  headers?: HeadersOption;
  /** `fetch` credentials mode (default `"same-origin"`). */
  credentials?: RequestCredentials;
  /** A `fetch` implementation (default `globalThis.fetch`). */
  fetch?: typeof fetch;
  backoff?: BackoffOptions;
  /** Connect immediately (default true); otherwise call `start()`. */
  autoStart?: boolean;
  /** Called with transport errors (the client keeps retrying). */
  onError?: (error: unknown) => void;
}

export interface FlagClient {
  readonly status: FlagStatus;
  /** Resolves when the first server state arrived (or after `timeoutMs`, if given). */
  ready(timeoutMs?: number): Promise<void>;
  /**
   * The flag's value, or `defaultValue` when the flag is unknown, failed to
   * evaluate or has a value of another JSON type than `defaultValue`
   * (`null` as default accepts any type).
   */
  getValue<T extends FlagValue>(key: string, defaultValue: T): Widen<T>;
  /** `getValue(key, defaultValue) === true`. */
  isEnabled(key: string, defaultValue?: boolean): boolean;
  /** The served variant, if known. */
  getVariant(key: string): string | undefined;
  /** The full evaluation, if known. */
  getEvaluation(key: string): FlagEvaluation | undefined;
  /** Every known evaluation; the same object until something changes. */
  all(): FlagSnapshot;
  /** Calls `listener` on every change; returns an unsubscribe function. */
  subscribe(listener: FlagListener): () => void;
  /** Calls `listener` when the status changes; returns an unsubscribe function. */
  onStatus(listener: StatusListener): () => void;
  /** Replaces the evaluation context; resolves when the new evaluations arrived. */
  setContext(context: EvaluationContext): Promise<void>;
  getContext(): EvaluationContext;
  /** Connects (when `autoStart: false`, or again after `close()`). */
  start(): void;
  /** Disconnects and stops retrying. */
  close(): void;
}

class HttpError extends Error {
  constructor(
    readonly status: number,
    readonly retryAfter: number | null,
  ) {
    super(`HTTP ${status}`);
  }
}

/** The JSON type of a value: "null", "array", "object", "boolean", "number" or "string". */
export function jsonType(value: unknown): string {
  if (value === null || value === undefined) return "null";
  if (Array.isArray(value)) return "array";
  return typeof value;
}

/** Computes `{changed, removed}` between two snapshots. */
export function diffSnapshots(
  previous: FlagSnapshot,
  next: FlagSnapshot,
): { changed: Record<string, FlagEvaluation>; removed: string[] } {
  const changed: Record<string, FlagEvaluation> = {};
  for (const key of Object.keys(next)) {
    if (!(key in previous) || !jsonEqual(previous[key], next[key])) changed[key] = next[key];
  }
  const removed = Object.keys(previous).filter((key) => !(key in next));
  return { changed, removed };
}

function jsonEqual(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  const ka = Object.keys(a as object);
  const kb = Object.keys(b as object);
  if (ka.length !== kb.length) return false;
  return ka.every((k) => jsonEqual((a as Record<string, unknown>)[k], (b as Record<string, unknown>)[k]));
}

/**
 * The deterministic bucket (0..99999) of `value` for a flag `salt`, identical
 * to `AshFeatureFlags.Bucketing.bucket/2`: the first 32 bits (big endian) of
 * sha256(`${salt}.${value}`) modulo 100000. Uses Web Crypto.
 */
export async function bucket(salt: string, value: string | null | undefined): Promise<number> {
  const data = new TextEncoder().encode(`${salt}.${value ?? ""}`);
  const digest = await globalThis.crypto.subtle.digest("SHA-256", data);
  return new DataView(digest).getUint32(0, false) % 100000;
}

/**
 * Picks the variant of a percentage split (weights in percent, up to three
 * decimals) for a bucket, walking variants in sorted name order, exactly like
 * `AshFeatureFlags.Bucketing.pick/2`.
 */
export function pickVariant(weights: Record<string, number>, bucketValue: number): string | undefined {
  const names = Object.keys(weights).sort(compareNames);
  let upper = 0;
  for (const name of names) {
    upper += Math.round(weights[name] * 1000);
    if (bucketValue < upper) return name;
  }
  return names[names.length - 1];
}

// Elixir sorts binaries bytewise; compare UTF-16 code units of ASCII-like keys the same way.
function compareNames(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

/** Creates a client. See `FlagClientOptions`. */
export function createFlagClient(options: FlagClientOptions): FlagClient {
  return new FlagClientImpl(options);
}

const EMPTY: FlagSnapshot = Object.freeze({});

class FlagClientImpl implements FlagClient {
  private state: FlagSnapshot;
  private context: EvaluationContext;
  private listeners = new Set<FlagListener>();
  private statusListeners = new Set<StatusListener>();
  private currentStatus: FlagStatus = "connecting";
  private hasServerState = false;
  private readyWaiters: Array<() => void> = [];
  private contextWaiters: Array<() => void> = [];
  private generation = 0;
  private attempt = 0;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private abort: AbortController | null = null;
  private lastEventId: string | null = null;
  private serverRetry: number | null = null;
  private etag: string | null = null;
  private channel: PhoenixChannelLike | null = null;
  private started = false;

  constructor(private readonly options: FlagClientOptions) {
    this.context = { ...(options.context ?? {}) };
    this.state = options.initial ? Object.freeze({ ...options.initial }) : EMPTY;
    if (options.transport === "phoenix" && !options.socket) throw new Error("the phoenix transport needs `socket`");
    if (options.transport !== "phoenix" && !options.url && !options.sseUrl && !options.ofrepUrl) {
      throw new Error(`the ${options.transport} transport needs \`url\``);
    }
    if (options.autoStart !== false) this.start();
  }

  get status(): FlagStatus {
    return this.currentStatus;
  }

  // -- reading -------------------------------------------------------------------

  getEvaluation(key: string): FlagEvaluation | undefined {
    return Object.prototype.hasOwnProperty.call(this.state, key) ? this.state[key] : undefined;
  }

  getValue<T extends FlagValue>(key: string, defaultValue: T): Widen<T> {
    const evaluation = this.getEvaluation(key);
    if (evaluation && !evaluation.errorCode && matchesType(evaluation.value, defaultValue)) {
      return evaluation.value as Widen<T>;
    }
    const defaults = this.options.defaults;
    if (!evaluation && defaults && Object.prototype.hasOwnProperty.call(defaults, key)) {
      const offline = defaults[key];
      if (matchesType(offline, defaultValue)) return offline as Widen<T>;
    }
    return defaultValue as Widen<T>;
  }

  isEnabled(key: string, defaultValue = false): boolean {
    return this.getValue(key, defaultValue) === true;
  }

  getVariant(key: string): string | undefined {
    const variant = this.getEvaluation(key)?.variant;
    return variant ?? undefined;
  }

  all(): FlagSnapshot {
    return this.state;
  }

  getContext(): EvaluationContext {
    return { ...this.context };
  }

  subscribe(listener: FlagListener): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  onStatus(listener: StatusListener): () => void {
    this.statusListeners.add(listener);
    return () => {
      this.statusListeners.delete(listener);
    };
  }

  ready(timeoutMs?: number): Promise<void> {
    if (this.hasServerState) return Promise.resolve();
    return new Promise<void>((resolve) => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const done = () => {
        if (timer !== undefined) clearTimeout(timer);
        resolve();
      };
      this.readyWaiters.push(done);
      if (timeoutMs !== undefined) timer = setTimeout(done, timeoutMs);
    });
  }

  // -- lifecycle -------------------------------------------------------------------

  start(): void {
    if (this.started) return;
    this.started = true;
    this.attempt = 0;
    if (this.currentStatus === "closed") this.setStatus(this.hasServerState ? "stale" : "connecting");
    this.connect();
  }

  close(): void {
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

  setContext(context: EvaluationContext): Promise<void> {
    this.context = { ...context };
    const done = new Promise<void>((resolve) => this.contextWaiters.push(resolve));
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
            .receive("ok", (reply: { flags?: Record<string, FlagEvaluation> }) => {
              if (generation === this.generation && reply?.flags) this.replace(reply.flags);
            })
            .receive("error", (error: unknown) => this.reportError(error))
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

  private replace(flags: Record<string, FlagEvaluation>): void {
    const next = Object.freeze({ ...flags });
    const { changed, removed } = diffSnapshots(this.state, next);
    this.state = next;
    this.serverStateArrived();
    this.emit({ changed, removed, reset: true, flags: next });
  }

  private apply(changed: Record<string, FlagEvaluation>, removed: string[]): void {
    const next: Record<string, FlagEvaluation> = { ...this.state, ...changed };
    for (const key of removed) delete next[key];
    this.state = Object.freeze(next);
    this.emit({ changed, removed, reset: false, flags: this.state });
  }

  private serverStateArrived(): void {
    this.hasServerState = true;
    this.attempt = 0;
    this.setStatus("ready");
    const waiters = this.readyWaiters;
    this.readyWaiters = [];
    for (const resolve of waiters) resolve();
    this.flushContextWaiters();
  }

  private flushContextWaiters(): void {
    const waiters = this.contextWaiters;
    this.contextWaiters = [];
    for (const resolve of waiters) resolve();
  }

  private emit(change: FlagChange): void {
    if (Object.keys(change.changed).length === 0 && change.removed.length === 0 && !change.reset) return;
    for (const listener of [...this.listeners]) {
      try {
        listener(change);
      } catch (error) {
        this.reportError(error);
      }
    }
  }

  private setStatus(status: FlagStatus): void {
    if (status === this.currentStatus) return;
    this.currentStatus = status;
    for (const listener of [...this.statusListeners]) {
      try {
        listener(status);
      } catch (error) {
        this.reportError(error);
      }
    }
  }

  private reportError(error: unknown): void {
    if (this.options.onError) this.options.onError(error);
  }

  // -- connection management ----------------------------------------------------------

  private connect(): void {
    if (!this.started) return;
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

  private restart(delay: number): void {
    this.generation++;
    this.clearTimer();
    this.abort?.abort();
    this.abort = null;
    this.timer = setTimeout(() => this.connect(), delay);
  }

  private clearTimer(): void {
    if (this.timer !== null) clearTimeout(this.timer);
    this.timer = null;
  }

  private failed(generation: number, error: unknown, retryAfter: number | null = null): void {
    if (generation !== this.generation || !this.started) return;
    this.reportError(error);
    this.setStatus(this.hasServerState ? "stale" : "error");
    const delay = retryAfter ?? this.backoffDelay();
    this.attempt++;
    this.clearTimer();
    this.timer = setTimeout(() => this.connect(), delay);
  }

  private backoffDelay(): number {
    const b = this.options.backoff ?? {};
    const initial = b.initialDelay ?? this.serverRetry ?? 1000;
    const max = b.maxDelay ?? 30000;
    const factor = b.factor ?? 2;
    const jitter = Math.min(Math.max(b.jitter ?? 0.3, 0), 1);
    const delay = Math.min(max, initial * Math.pow(factor, this.attempt));
    return Math.round(delay * (1 - jitter * Math.random()));
  }

  private async headers(extra: Record<string, string>): Promise<Record<string, string>> {
    const option = this.options.headers;
    const custom = typeof option === "function" ? await option() : (option ?? {});
    return { ...extra, ...custom };
  }

  private fetchImpl(): typeof fetch {
    const impl = this.options.fetch ?? globalThis.fetch;
    if (!impl) throw new Error("no fetch implementation available");
    return impl;
  }

  // -- SSE -------------------------------------------------------------------------------

  private sseUrl(): string {
    const base = this.options.sseUrl ?? `${trimSlash(this.options.url ?? "")}/sse`;
    const params: string[] = [];
    if (Object.keys(this.context).length > 0) params.push(`context=${encodeURIComponent(JSON.stringify(this.context))}`);
    if (this.options.keys && this.options.keys.length > 0) params.push(`keys=${encodeURIComponent(this.options.keys.join(","))}`);
    if (params.length === 0) return base;
    return base + (base.includes("?") ? "&" : "?") + params.join("&");
  }

  private async runSse(generation: number): Promise<void> {
    const controller = new AbortController();
    this.abort = controller;
    let inactivity: ReturnType<typeof setTimeout> | null = null;
    const timeout = this.options.inactivityTimeout ?? 45000;
    const touch = () => {
      if (inactivity !== null) clearTimeout(inactivity);
      inactivity = setTimeout(() => controller.abort(), timeout);
    };

    try {
      const extra: Record<string, string> = { accept: "text/event-stream" };
      if (this.lastEventId) extra["last-event-id"] = this.lastEventId;
      touch();
      const response = await this.fetchImpl()(this.sseUrl(), {
        headers: await this.headers(extra),
        credentials: this.options.credentials ?? "same-origin",
        cache: "no-store",
        signal: controller.signal,
      });
      if (!response.ok || !response.body) throw new HttpError(response.status, retryAfter(response));

      const reader = response.body.getReader();
      const decoder = new TextDecoder();
      const parser = new SseParser((event) => {
        if (generation === this.generation) this.handleSseEvent(event);
      });

      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        touch();
        if (generation !== this.generation) {
          controller.abort();
          return;
        }
        parser.push(decoder.decode(value, { stream: true }));
      }
      // the server ended the stream (deploy, max duration): reconnect after `retry`
      this.failed(generation, new Error("stream ended"), this.serverRetry ?? null);
    } catch (error) {
      if (generation !== this.generation) return;
      this.failed(generation, error, error instanceof HttpError ? error.retryAfter : null);
    } finally {
      if (inactivity !== null) clearTimeout(inactivity);
    }
  }

  private handleSseEvent(event: SseEvent): void {
    if (event.retry !== undefined) this.serverRetry = event.retry;
    if (event.id !== undefined) this.lastEventId = event.id;
    if (event.data === undefined) return;

    let data: {
      flags?: Record<string, FlagEvaluation>;
      removed?: string[];
    };
    try {
      data = JSON.parse(event.data);
    } catch (error) {
      this.reportError(error);
      return;
    }

    if (event.event === "flags") {
      this.replace(data.flags ?? {});
    } else if (event.event === "flag_changed") {
      this.apply(data.flags ?? {}, data.removed ?? []);
    }
  }

  // -- OFREP polling -------------------------------------------------------------------------

  private async poll(generation: number): Promise<void> {
    const controller = new AbortController();
    this.abort = controller;
    const base = trimSlash(this.options.ofrepUrl ?? this.options.url ?? "");

    try {
      const extra: Record<string, string> = { "content-type": "application/json", accept: "application/json" };
      if (this.etag) extra["if-none-match"] = this.etag;
      const response = await this.fetchImpl()(`${base}/ofrep/v1/evaluate/flags`, {
        method: "POST",
        headers: await this.headers(extra),
        credentials: this.options.credentials ?? "same-origin",
        cache: "no-store",
        body: JSON.stringify({ context: this.context }),
        signal: controller.signal,
      });
      if (generation !== this.generation) return;

      if (response.status === 304) {
        this.serverStateArrived();
      } else if (response.ok) {
        const body = (await response.json()) as { flags?: OfrepItem[] };
        if (generation !== this.generation) return;
        this.etag = response.headers.get("etag");
        this.replace(fromOfrep(body.flags ?? []));
      } else {
        throw new HttpError(response.status, retryAfter(response));
      }

      this.clearTimer();
      this.timer = setTimeout(() => this.connect(), this.options.pollInterval ?? 30000);
    } catch (error) {
      if (generation !== this.generation) return;
      this.failed(generation, error, error instanceof HttpError ? error.retryAfter : null);
    }
  }

  // -- Phoenix channel ---------------------------------------------------------------------------

  private joinChannel(generation: number): void {
    const socket = this.options.socket as PhoenixSocketLike;
    const params = () => {
      const p: Record<string, unknown> = { context: this.context };
      if (this.options.keys) p.keys = this.options.keys;
      return p;
    };
    const channel = socket.channel(this.options.topic ?? "feature_flags", params);
    this.channel = channel;

    channel.on("flags_changed", (payload: { flags?: Record<string, FlagEvaluation>; removed?: string[] }) => {
      if (generation === this.generation) this.apply(payload?.flags ?? {}, payload?.removed ?? []);
    });

    // phoenix.js rejoins after reconnects and runs these callbacks again
    channel
      .join()
      .receive("ok", (reply: { flags?: Record<string, FlagEvaluation> }) => {
        if (generation === this.generation) this.replace(reply?.flags ?? {});
      })
      .receive("error", (error: unknown) => {
        if (generation !== this.generation) return;
        this.reportError(error);
        this.setStatus(this.hasServerState ? "stale" : "error");
      })
      .receive("timeout", () => {
        if (generation === this.generation) this.setStatus(this.hasServerState ? "stale" : "error");
      });
  }
}

interface OfrepItem {
  key: string;
  value?: FlagValue;
  reason?: string;
  variant?: string;
  metadata?: Record<string, unknown>;
  errorCode?: string;
  errorDetails?: string;
}

function fromOfrep(items: OfrepItem[]): Record<string, FlagEvaluation> {
  const flags: Record<string, FlagEvaluation> = {};
  for (const item of items) {
    if (item.errorCode) {
      flags[item.key] = {
        key: item.key,
        value: null,
        reason: "ERROR",
        errorCode: item.errorCode,
        errorDetails: item.errorDetails,
      };
    } else {
      const metadata = item.metadata ?? {};
      const evaluation: FlagEvaluation = {
        key: item.key,
        value: item.value === undefined ? null : item.value,
        variant: item.variant ?? null,
        reason: typeof metadata.reason === "string" ? metadata.reason : (item.reason ?? "UNKNOWN"),
        version: typeof metadata.version === "number" ? metadata.version : null,
      };
      if (typeof metadata.ruleId === "string") evaluation.ruleId = metadata.ruleId;
      flags[item.key] = evaluation;
    }
  }
  return flags;
}

function matchesType(value: unknown, defaultValue: unknown): boolean {
  if (defaultValue === null || defaultValue === undefined) return true;
  return jsonType(value) === jsonType(defaultValue);
}

function trimSlash(url: string): string {
  return url.endsWith("/") ? url.slice(0, -1) : url;
}

function retryAfter(response: Response): number | null {
  const header = response.headers.get("retry-after");
  if (!header) return null;
  const seconds = Number(header);
  if (!Number.isNaN(seconds)) return seconds * 1000;
  const date = Date.parse(header);
  return Number.isNaN(date) ? null : Math.max(0, date - Date.now());
}

/** One parsed Server-Sent Event. */
export interface SseEvent {
  event: string;
  data?: string;
  id?: string;
  retry?: number;
}

/**
 * An incremental `text/event-stream` parser (WHATWG rules: `event`, `data`,
 * `id`, `retry` fields, comments, CRLF/LF/CR line endings).
 */
export class SseParser {
  private buffer = "";
  private eventName = "";
  private data: string[] = [];
  private id: string | undefined;
  private retry: number | undefined;
  private sawField = false;

  constructor(private readonly onEvent: (event: SseEvent) => void) {}

  push(text: string): void {
    this.buffer += text;
    for (;;) {
      const match = /\r\n|\r|\n/.exec(this.buffer);
      if (!match) return;
      // a lone CR at the end may be the first half of CRLF
      if (match[0] === "\r" && match.index === this.buffer.length - 1) return;
      const line = this.buffer.slice(0, match.index);
      this.buffer = this.buffer.slice(match.index + match[0].length);
      this.line(line);
    }
  }

  private line(line: string): void {
    if (line === "") {
      this.dispatch();
      return;
    }
    if (line.startsWith(":")) return;
    const colon = line.indexOf(":");
    const field = colon === -1 ? line : line.slice(0, colon);
    let value = colon === -1 ? "" : line.slice(colon + 1);
    if (value.startsWith(" ")) value = value.slice(1);
    this.sawField = true;

    switch (field) {
      case "event":
        this.eventName = value;
        break;
      case "data":
        this.data.push(value);
        break;
      case "id":
        if (!value.includes("\0")) this.id = value;
        break;
      case "retry":
        if (/^\d+$/.test(value)) this.retry = Number(value);
        break;
    }
  }

  private dispatch(): void {
    if (!this.sawField) return;
    const event: SseEvent = { event: this.eventName || "message" };
    if (this.data.length > 0) event.data = this.data.join("\n");
    if (this.id !== undefined) event.id = this.id;
    if (this.retry !== undefined) event.retry = this.retry;
    this.eventName = "";
    this.data = [];
    this.retry = undefined;
    this.sawField = false;
    this.onEvent(event);
  }
}
