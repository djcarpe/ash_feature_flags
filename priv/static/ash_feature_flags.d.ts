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
export type FlagValue = boolean | number | string | null | FlagValue[] | {
    [key: string]: FlagValue;
};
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
/** The JSON type of a value: "null", "array", "object", "boolean", "number" or "string". */
export declare function jsonType(value: unknown): string;
/** Computes `{changed, removed}` between two snapshots. */
export declare function diffSnapshots(previous: FlagSnapshot, next: FlagSnapshot): {
    changed: Record<string, FlagEvaluation>;
    removed: string[];
};
/**
 * The deterministic bucket (0..99999) of `value` for a flag `salt`, identical
 * to `AshFeatureFlags.Bucketing.bucket/2`: the first 32 bits (big endian) of
 * sha256(`${salt}.${value}`) modulo 100000. Uses Web Crypto.
 */
export declare function bucket(salt: string, value: string | null | undefined): Promise<number>;
/**
 * Picks the variant of a percentage split (weights in percent, up to three
 * decimals) for a bucket, walking variants in sorted name order, exactly like
 * `AshFeatureFlags.Bucketing.pick/2`.
 */
export declare function pickVariant(weights: Record<string, number>, bucketValue: number): string | undefined;
/** Creates a client. See `FlagClientOptions`. */
export declare function createFlagClient(options: FlagClientOptions): FlagClient;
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
export declare class SseParser {
    private readonly onEvent;
    private buffer;
    private eventName;
    private data;
    private id;
    private retry;
    private sawField;
    constructor(onEvent: (event: SseEvent) => void);
    push(text: string): void;
    private line;
    private dispatch;
}
