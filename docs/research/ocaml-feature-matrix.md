# OCaml features to use deliberately

The current implementation and the remaining design options serve different
purposes. For the implemented boundaries and test cases, see
[the language review](../roadmap/implementation-audit.md#language-review-follow-up)
and [ADRs 038–045](../architecture/decisions.md#adr-038--qualify-the-ocaml-552-baseline).
The table also includes options for future work.
The [orchestration contract](../architecture/orchestration.md) and ADR-037
separate current workers from target scheduling, accounting and child semantics.

| Feature | Laccolith use | Boundary or caution |
|---|---|---|
| Algebraic data types | Events, claims, tool results, failure states, policies | Keep serialized forms versioned |
| GADTs | Read observations and prepared proposals in `Tool_dispatch`, single and paired results in `Verification_job` | Pack heterogeneous values at the host boundary |
| Extensible variants | Internal diagnostics where extension is useful | Durable/plugin boundaries use closed, versioned events; no alternate effect protocol |
| Private and abstract types | Capabilities, digests, workspace IDs, prepared transactions | Runtime revalidation still protects stale state |
| Phantom types | Read scope, transaction approval and requested, admitted, executing and settled verification attempts | Check single use and generation at runtime |
| Polymorphic variants | Adapter diagnostics and extensible internal error classification | Avoid open variants in persisted schemas |
| First-class modules | Route-selected provider protocol adapters | Do not hide ordinary records behind modules |
| Functors | `Worktree.Make` shares review and installation logic across inline and joined workers | Inject only the worker boundary |
| First-class functions | Reducers, selectors, policies, and injected clocks | Keep closures out of durable event data |
| OCaml 5 effect handlers | Eio scheduling at the host I/O boundary | Continuations are process-local and not checkpoints |
| Eio switches and cancellation | Child-process ownership, request scopes, cleanup | Cancellation after an external side effect remains uncertain |
| Domains | Dedicated SQLite writer per store and a lazy single-domain TUI verification executor | Parallel tool dispatch remains unqualified |
| Standard library strings | `String.find_all` for non-overlapping edits, `String.includes` for membership and UTF-8 decoding for previews | OCaml 5.5.2 is the qualified minimum |
| Csexp and QCheck2 | Read Dune action traces and exercise generated run and recovery histories | Action counts do not measure assertions |
| Typed formatters and printers | Stable user and JSON projections | Human text must not become the protocol |
| PPX deriving | Schema codecs and test generators where it reduces drift | Generated code still needs versioned fixtures |
| Inline and expect tests | Reducer tables, parser fixtures, TUI snapshots | Keep integration tests outside pure library tests |
| Flambda 2 | Release startup and hot retrieval paths | Measure before enabling complexity |
| Native compiler and Dune | Reproducible single binary builds | Native dependencies still need platform qualification |

## Additional design opportunities

### Typed tool dispatch

The core registry derives tool schemas and argument validators from the
same declarations. Nested plan tasks and edits arrive as typed records.
`Tool_dispatch.dispatch` requires a caller to choose a read observation or
a proposal. No wire string can construct a host capability. Only a whole-file
observation can supply an edit lease, and only a confirmed review can reach
the public transaction apply function.

### First-class provider adapters

`Request_builder.Adapter` binds URL construction, generation and catalog
headers, body encoding and a matching response decoder. A dialect selection
keeps these operations together across model changes. The SSE parser keeps
immutable fragments and joins them once at a line boundary.

### Resource scopes with Eio

A session switch owns the verification executor and catalog jobs. Request
switches wait for blocking transports and wake stalled producers on
cancellation. Command supervision records the process result and cleanup
separately from local intent to stop. UI, approval and journal actions stay
with the owner fiber.
The CLI shares four blocking-worker permits. It joins submitted filesystem
operations before releasing their resources, discards cancelled reads and
preserves observed mutations for settlement. See the [Linux controls](../roadmap/phase-6-remediation.md#measurements).
Shared admission across sessions, fairness and durable accounting remain
[open](../roadmap/production-workplan.md#orchestration-follow-up-gates).

### Pure state machines and model tests

Live dispatch and replay share the checked run transition. Deterministic
generators exercise valid and contradictory recovery histories at every
split point. QCheck2 also generates and shrinks recovery and run traces in
[runtime regressions](../../test/runtime_regressions.ml).
Native fault tests and process kill tests independently check
the filesystem and SQLite behavior.
The target composes task/supervisor reducers in the core, using closed child
admission, report, cleanup, settlement and join events. Parent-budget
suballocations, cancellation races and stale-generation reports need their own
[acceptance scenarios](../architecture/orchestration.md#acceptance-scenarios-and-delivery-gates).

## Other language features and tradeoffs

| Feature | Use | Boundary or caution |
|---|---|---|
| `Atomic`, `Mutex`, `Condition`, domain-local storage | Store ownership, bounded queues, domain coordination | Keep authority in one owner and make synchronization observable |
| `Ephemeron`, weak tables | Memory bounded caches for parsed trees and provider metadata | Never use as durable memory or evidence |
| `Dynarray`, immutable arrays | Event buffers, index tables, ordered output | Do not expose mutable arrays across the core boundary |
| `compiler-libs` and `Parsetree` | Precise OCaml source producers | Compiler-version coupled. Keep a portable parser baseline |
| `Dynlink` | Trusted in-process OCaml extensions | Native support is platform constrained and not an isolation boundary |
| Eio mocks and runtime event traces | Deterministic host fixtures and local diagnostics | Mocks do not establish OS enforcement |
| Dune lock files and `-opaque` | Reproducible dependency and interface builds | Release builds still need clean-host receipts |
| Native complete executable | Distribution without a runtime install | C libraries and platform bindings still need qualification |
| `Format` and typed printers | Human output and stable projections | Human text cannot be the machine protocol |
| `Marshal` | None for durable Laccolith data | Not a versioned or trusted wire format |
| Ownership and borrowing | No direct OCaml feature | Compensate with abstract types and runtime admission |
