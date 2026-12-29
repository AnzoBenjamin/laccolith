# What OCaml offers this product

This assessment focuses on language and runtime capabilities rather than
developer popularity.
The 2026-12-28 [orchestration contract](../architecture/orchestration.md) and
ADR-037 define the target ownership and worker rules. The
[implementation audit](../roadmap/implementation-audit.md) records qualification;
language capability or a design target alone is not implementation evidence.

## Algebraic modeling

OCaml algebraic data types and exhaustive pattern matching fit agent protocols,
tool results, verification outcomes, and durable event schemas. GADTs can tie a
request constructor to its result type. Abstract modules can hide capability
constructors so only the authority implementation can mint them.

The design should use these features for the stable domain model rather than
for every transport detail. Serialized values still need explicit schema
versions and runtime validation at process and plugin boundaries.

[Verification_job](../../bin/verification_job.ml) ties each single or paired
request to its result. Abstract stages constrain admission, dispatch and
settlement. Runtime checks catch reused tokens and stale owners. The pure
[evidence reducer](../../lib/evidence.ml) checks purposes, obligations,
coverage, revocation and conflicting identities during both execution and replay.

## Modules and functors

Module signatures can define the minimum services required by a subsystem. A
functor can build a reducer, agent runtime, or store over a specific service
implementation. This gives live execution, deterministic tests, replay, and
fault injection a common structure without passing a giant record through every
function.

The design should prefer first class modules or explicit records when runtime
selection matters. Functors are most useful for stable compile time variation,
not as a replacement for every dependency injection decision.

## Effects

OCaml 5 effect handlers support process-local operations and delimited
continuations. Laccolith reserves them for Eio at the host I/O boundary.
Model calls, tools, approvals, checkpoints and child supervision cross the
durable boundary as versioned command/event data. Live execution, deterministic
fixtures and replay interpret the same pure transitions. An effect continuation
cannot be a durable checkpoint or a second agent orchestration protocol.

## Eio and structured host operations

Eio supplies fibers, switches, cancellation, promises, streams, networking,
filesystems, processes, clocks, and test mocks. Its switch model gives the host
an explicit place to stop owned work and release resources.

The host should expose Eio resources through narrow interfaces. Core policy
modules should not depend directly on Eio so reducers remain deterministic and
portable.

## Native execution and the boundary of the language

OCaml can produce native executables and can call C libraries. It does not make
platform authority automatic. Filesystem race resistance, process groups,
terminal modes, Seatbelt, Linux namespaces, and Windows job controls still need
careful bindings and host-specific tests.

The repository isolates those operations in `laccolith-sys`, using Zig and C
linked into the single Dune-built OCaml executable. Zig provides the native
filesystem and process primitives behind a versioned C ABI. C supplies OCaml
runtime glue, terminal output, system `sqlite3`/`libcurl` bindings and platform
adapters. A Zig terminal cell buffer, `zig cc` vendoring and bundled
`tree-sitter` remain separate targets (ADR-027/030). The pure OCaml core
receives typed observations and opaque identities, never raw descriptors or
unrestricted paths. There is no language-proportion target.

ABI layout compatibility does not establish native behavior. Each operation
also needs blocking/worker placement, buffer/allocator ownership, runtime roots
and lock handling, callback context, cancellation and partial-effect rules.
The CLI now submits blocking filesystem operations to a four-permit Eio
worker scope. Linux fixtures stall reads and synchronization, interrupt the
owner and verify recovery after visible effects. The C wrappers own their
buffers across runtime-lock release. See the [operation contracts](../architecture/orchestration.md#native-operations-in-abi-v6)
for callback, cancellation and cleanup rules.

## What OCaml can do better than the existing Openbuff design

- Keep the tool request and result relationship in the type system.
- Make agent effects explicit without callback chains or untyped event unions.
- Compile live, replay, and deterministic handlers from one domain model.
- Express verification reducers as small pure functions with exhaustive cases.
- Use module boundaries to make trust and capability dependencies visible.
- Represent incomplete, contradictory, and blocked states without exceptions
  disguised as success.

## What still needs engineering

- Cross-platform process and sandbox bindings.
- Tree-sitter or equivalent structural parsing bindings.
- Wider SQLite migration and storage-fault coverage.
- Live transport qualification, managed authentication and later MCP support.
- Broader terminal, layout and accessibility qualification.
- A plugin ABI with explicit capability grants and deterministic limits.
- Reproducible packaging for Linux, macOS, and Windows.


## Production features added after the initial assessment

The initial assessment omitted several features that are useful at the host and
release boundaries.

- `Atomic`, `Mutex`, `Condition`, and domain-local storage support small owned
  coordination structures. They must not be used to smuggle authority across a
  capability boundary.
- `Ephemeron` and weak tables can implement bounded caches whose entries do not
  keep large parsed trees or provider metadata alive. They are cache tools, not
  durable memory.
- `Dynarray` and immutable arrays are useful for event buffers and indexed
  projections where append and read costs matter. Content addressed artifacts
  remain immutable values with explicit digests.
- `compiler-libs` and `Parsetree` can produce precise OCaml outlines. They are
  tied to the compiler version, so the repository index needs a portable parser
  and a producer receipt for compiler-specific results.
- `Dynlink` can load type-checked OCaml plugins, but native plugin portability
  and in-process execution make it unsuitable as the untrusted extension
  boundary. Use a supervised process or WASM for untrusted code.
- Eio's mock backend and runtime event traces provide a useful deterministic
  host test seam. They do not prove OS isolation or process cleanup on a real
  host.
- Flambda 2, `-opaque`, complete native executables, and Dune lock files help
  release engineering. They do not replace startup, memory, or reproducibility
  measurements.

## Explicit limits

OCaml has no ownership or borrowing system that can enforce single-use
capabilities. It has no built-in sandbox, durable effect continuation, provider
protocol, or portable native plugin isolation. The product still needs runtime
admission checks, host-specific isolation bindings, event reconstruction,
versioned codecs, and an extension boundary outside the main process.

See the consolidated [technical gaps and decisions](technical-gaps-and-decisions.md)
record for the provider and BYOK implications of these limits.

## Choice review

The revised design commits cleanly to an **explicit pure state machine**
(`step : run_state -> event -> run_state * command list`) over versioned
commands and events (ADR-010). Resumable agent workflows do not use custom
OCaml 5 effect continuations; OCaml 5 effects remain strictly inside Eio at the
host I/O edge.

The current native choices and their remaining gates are:

- `laccolith-tui` computes layouts and row comparison in OCaml; C writes
  synchronized terminal frames. A Zig cell buffer needs a separate decision.
- `laccolith-provider` pairs OCaml codecs with C bindings to system `libcurl`.
  Provider transports use scoped blocking workers and bounded event handoff.
- `laccolith-store` runs SQLite operations on a dedicated single-writer Eio
  domain. This keeps its synchronous I/O off the main scheduler; it does not
  qualify every other native call or establish a hierarchical budget ledger.

The TUI lazily starts one reusable verification domain. The SQLite writer
has its own lifetime. Session owners retain authority and serialize durable
state. The [local measurements](../roadmap/phase-6-remediation.md#measurements)
also cover native substring search on the OCaml 5.5.2 minimum. Csexp reads
the Dune process trace, and QCheck Core supplies generated histories with
shrinking in the test suite. Shared scheduling, child joins and parent-budget
accounting remain targets under the orchestration contract.
