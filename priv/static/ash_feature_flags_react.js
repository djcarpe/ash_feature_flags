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
/** Builds hooks bound to one client. */
export function createFlagHooks(react, client) {
    const subscribe = (onChange) => client.subscribe(() => onChange());
    const subscribeStatus = (onChange) => client.onStatus(() => onChange());
    return {
        useFlag(key, defaultValue) {
            // primitive values compare by value; objects stay the same reference until the flag changes
            const read = () => client.getValue(key, defaultValue);
            return react.useSyncExternalStore(subscribe, read, read);
        },
        useFlagEnabled(key, defaultValue = false) {
            const read = () => client.isEnabled(key, defaultValue);
            return react.useSyncExternalStore(subscribe, read, read);
        },
        useFlagVariant(key) {
            const read = () => client.getVariant(key);
            return react.useSyncExternalStore(subscribe, read, read);
        },
        useFlags() {
            const read = () => client.all();
            return react.useSyncExternalStore(subscribe, read, read);
        },
        useFlagStatus() {
            const read = () => client.status;
            return react.useSyncExternalStore(subscribeStatus, read, read);
        },
    };
}
