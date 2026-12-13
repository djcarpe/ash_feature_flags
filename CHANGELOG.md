# Changelog

## 0.1.0 (unreleased)

Fix actor isolation for authorized `Store.Ash` reads: bypass definition, list,
negative and remote-evaluation result caching when read authorization is enabled,
including through nested composites. Permission changes are checked on every
subsequent read. Authorization-independent stores keep their existing caching.

First version: the flag model and evaluator, the `AshFeatureFlags.Resource` and
`AshFeatureFlags.AuditResource` extensions, stores (Ash, memory, LaunchDarkly,
Unleash, Flagsmith, PostHog, OFREP, OpenFeature, composite), caches (ETS,
persistent_term, Redis, Valkey, Cachex, Nebulex, tiered), propagation (`:pg`,
Phoenix.PubSub, Redis/Valkey, Absinthe), the GraphQL notation, the snapshot, OFREP
and SSE plugs, the Phoenix channel, the ash_typescript helpers, the TypeScript client,
the LiveView dashboard and the Igniter installer.
