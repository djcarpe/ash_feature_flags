/**
 * Optional React bindings for the ash_feature_flags client.
 *
 * Only React's *types* are imported; you pass your React module in, so this
 * file adds no runtime dependency and works with any React 18+ build.
 *
 * @example
 * import * as React from "react";
 * import { createFlagClient } from "./ash_feature_flags";
 * import { createFlagHooks } from "./ash_feature_flags_react";
 *
 * const client = createFlagClient({ transport: "sse", url: "/feature-flags" });
 * export const { useFlag, useFlagEnabled, useFlags, useFlagStatus } = createFlagHooks(React, client);
 *
 * function Checkout() {
 *   const enabled = useFlagEnabled("new_checkout");
 *   const theme = useFlag("theme", "classic");
 *   return enabled ? <NewCheckout theme={theme} /> : <OldCheckout />;
 * }
 */

import type { useSyncExternalStore as UseSyncExternalStore } from "react";
import type { FlagClient, FlagSnapshot, FlagStatus, FlagValue, Widen } from "./ash_feature_flags.js";

/** The part of the React module the hooks need. */
export interface ReactLike {
  useSyncExternalStore: typeof UseSyncExternalStore;
}

export interface FlagHooks {
  /** The flag's value (see `FlagClient.getValue`); re-renders when it changes. */
  useFlag<T extends FlagValue>(key: string, defaultValue: T): Widen<T>;
  /** Whether a boolean flag is on; re-renders when it changes. */
  useFlagEnabled(key: string, defaultValue?: boolean): boolean;
  /** The served variant of a flag. */
  useFlagVariant(key: string): string | undefined;
  /** Every evaluation; re-renders on any change. */
  useFlags(): FlagSnapshot;
  /** The connection status. */
  useFlagStatus(): FlagStatus;
}

/** Builds hooks bound to one client. */
export function createFlagHooks(react: ReactLike, client: FlagClient): FlagHooks {
  const subscribe = (onChange: () => void) => client.subscribe(() => onChange());
  const subscribeStatus = (onChange: () => void) => client.onStatus(() => onChange());

  return {
    useFlag<T extends FlagValue>(key: string, defaultValue: T): Widen<T> {
      // primitive values compare by value; objects stay the same reference until the flag changes
      const read = () => client.getValue(key, defaultValue);
      return react.useSyncExternalStore(subscribe, read, read);
    },
    useFlagEnabled(key: string, defaultValue = false): boolean {
      const read = () => client.isEnabled(key, defaultValue);
      return react.useSyncExternalStore(subscribe, read, read);
    },
    useFlagVariant(key: string): string | undefined {
      const read = () => client.getVariant(key);
      return react.useSyncExternalStore(subscribe, read, read);
    },
    useFlags(): FlagSnapshot {
      const read = () => client.all();
      return react.useSyncExternalStore(subscribe, read, read);
    },
    useFlagStatus(): FlagStatus {
      const read = () => client.status;
      return react.useSyncExternalStore(subscribeStatus, read, read);
    },
  };
}
