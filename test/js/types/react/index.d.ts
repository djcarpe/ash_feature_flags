// Minimal stand-in for @types/react, used only to type-check
// priv/static/ash_feature_flags_react.ts without network access.
// The signature matches @types/react 18/19.
export function useSyncExternalStore<Snapshot>(
  subscribe: (onStoreChange: () => void) => () => void,
  getSnapshot: () => Snapshot,
  getServerSnapshot?: () => Snapshot,
): Snapshot;
