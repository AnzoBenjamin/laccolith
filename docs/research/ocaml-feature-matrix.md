# OCaml features to use deliberately

The earlier plan used effects, GADTs, modules, and Eio. This matrix adds the
features that matter for a production implementation and defines where they
belong.

| Feature | Nacre use | Boundary or caution |
|---|---|---|
| Algebraic data types | Events, claims, tool results, failure states, policies | Keep serialized forms versioned |
| GADTs | Request/result coupling for tools and typed effects | Pack heterogeneous values at the host boundary |
| Extensible variants | Cross-library effect declarations and plugin event extension | Register constructors in one versioned namespace |
| Private and abstract types | Capabilities, digests, workspace IDs, prepared transactions | Runtime revalidation still protects stale state |
| Phantom types | Whole versus scoped read authority, staged versus published artifacts | OCaml does not enforce affine use |
| Polymorphic variants | Adapter diagnostics and extensible internal error classification | Avoid open variants in persisted schemas |
| First-class modules | Runtime-selected provider, store, parser, and terminal backends | Do not hide ordinary records behind modules |
| Functors | Compile-time test and production implementations for pure subsystems | Use sparingly to avoid module indirection |
| First-class functions | Reducers, selectors, policies, and injected clocks | Keep closures out of durable event data |
| OCaml 5 effect handlers | Agent operations, provider calls, approvals, replay handlers | Continuations are process-local and not checkpoints |
| Eio switches and cancellation | Child-process ownership, request scopes, cleanup | Cancellation after an external side effect remains uncertain |
| Domains | Parallel parsing, independent verification lanes, CPU work | Mutable state needs explicit synchronization |
| Typed formatters and printers | Stable user and JSON projections | Human text must not become the protocol |
| PPX deriving | Schema codecs and test generators where it reduces drift | Generated code still needs versioned fixtures |
| Inline and expect tests | Reducer tables, parser fixtures, TUI snapshots | Keep integration tests outside pure library tests |
| Flambda 2 | Release startup and hot retrieval paths | Measure before enabling complexity |
| Native compiler and Dune | Reproducible single binary builds | Native dependencies still need platform qualification |

## Additional design opportunities

### Typed effects as a protocol compiler

Each effect should have a request type, a result type, an admission policy, a
durability class, and a redaction policy. A typed registry can derive the host
dispatch table, event names, and test fixtures. The model never receives a raw
effect constructor. It emits a validated external tool request that the host
converts into an internal effect.

### First-class module provider packs

Providers can implement a shared module signature with a profile value. This
lets the runtime select OpenAI Responses, OpenAI Chat, Anthropic Messages, local
OpenAI dialects, and CLI bridges while keeping profile-specific state machines
private.

### Resource scopes with Eio

Eio switches and resources can form the dynamic lifetime layer under the typed
capability layer. A run switch owns child processes, network streams, watcher
handles, and temporary directories. The journal records cleanup before the
switch is considered settled.

### Pure state machines and model tests

Session lifecycle, provider stream assembly, mutation transactions, and evidence
reduction should each have a pure transition function. Eio performs the I/O at
the edges. This makes crash points and event replay testable without pretending
that a mock is an independent proof.
