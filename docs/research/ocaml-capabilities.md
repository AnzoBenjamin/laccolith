# What OCaml offers this product

This assessment focuses on language and runtime capabilities rather than
developer popularity.

## Algebraic modeling

OCaml algebraic data types and exhaustive pattern matching fit agent protocols,
tool results, verification outcomes, and durable event schemas. GADTs can tie a
request constructor to its result type. Abstract modules can hide capability
constructors so only the authority implementation can mint them.

The design should use these features for the stable domain model rather than
for every transport detail. Serialized values still need explicit schema
versions and runtime validation at process and plugin boundaries.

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

OCaml 5 effect handlers support resumable operations and delimited
continuations. They can represent agent requests for a model call, tool call,
approval, checkpoint, or verification run. The handler decides whether the
operation runs live, returns a deterministic fixture, or resumes from a stored
event.

Effect continuations are process-local. Durable recovery must therefore store a
typed event and enough state to reconstruct the computation. A continuation
cannot itself be treated as a durable checkpoint.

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

The repository isolates those operations in `laccolith-sys` — a small,
versioned **Zig** static library (`liblaccolith_sys.a`) linked into the single
Dune-built OCaml executable. Zig provides bounds-checked syscall access,
zero-GC C-ABI interop, raw-mode VT/ConPTY terminal cell-buffer rendering, and
`zig cc` vendoring for `sqlite3`, `libcurl`, and `tree-sitter`. The OCaml core
receives observations and capabilities through typed interfaces, never raw
descriptors or unrestricted path strings.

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
- SQLite storage and migrations.
- HTTP, streaming response, OAuth, and MCP transports.
- A terminal UI with input editing, markdown, diffs, panes, and resize support.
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

The revised design also resolves the TUI, HTTP/TLS, and SQLite ecosystem risks
through `laccolith-sys` (Zig):
- `laccolith-tui` computes pure layouts and diffs in OCaml and renders through
  a thin Zig VT/ConPTY cell buffer rather than coupling to Lwt (`Lambda-term`)
  or POSIX-only `Notty`.
- `laccolith-provider` uses `libcurl` via `laccolith-sys` for HTTP/2, SSE,
  system cert stores, and corporate proxies, paired with Angstrom decoders in
  OCaml.
- `laccolith-store` runs `sqlite3` (WAL mode) directly on a dedicated
  single-writer Eio domain so synchronous C calls never stall the main fiber
  scheduler.

The initial design assumed domains would improve responsiveness. Eio fibers are
sufficient for many I/O tasks on one core. Domains are justified for measured
CPU work such as parsing or hashing, and all domains must share one coordinated
executor policy rather than creating independent pools in each package.
