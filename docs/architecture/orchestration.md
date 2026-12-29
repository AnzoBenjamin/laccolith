# Orchestration contract

## Status and precedence

Design decision, 2026-12-28. This is the canonical target contract for task
supervision, scheduling, resource admission and native worker lifetime.
[ADR-037](decisions.md#adr-037--compose-task-supervision-and-admit-bounded-work)
records the decision. The [production workplan](../roadmap/production-workplan.md)
owns delivery order; the [implementation audit](../roadmap/implementation-audit.md)
owns evidence of implemented behavior. Research documents explain alternatives
and must not override these contracts or imply qualification.

| Area | Current scope | Additional target requiring qualification |
|---|---|---|
| Run engine | Checked pure transitions, journal replay and one session owner | Composed child reducers and durable joins |
| Tool batches | Sequential live tool dispatch and paired results | Bounded concurrent reads and explicit conflict scheduling |
| Resources | Bounded provider queue, request/command deadlines, dedicated store writer and scoped workers | Shared resource governor, fair queues and hierarchical budget ledger |
| Native boundary | ABI v6 checks, four blocking permits, a lazy one-domain TUI executor and a writer per open store | Qualify the remaining backend-specific faults, responsiveness and shared admission |
| Subagents | Product target; unavailable as a shipped feature | Lifecycle, authenticated reports, budget return and recovery gates below |

The [stabilization decisions](decisions.md#adr-039--version-the-native-observations-as-abi-v6)
describe the implemented native and journal changes. The target task ledger
still requires versioned events, codecs and unsupported-version handling.

## Ownership and language boundaries

The run hierarchy remains `Session -> Turn -> Step -> Command / Attempt`. A
turn also owns a tree of tasks. Each task uses the same step/command vocabulary
and may declare acyclic dependencies on sibling results. The task tree gives
cancellation and budget ownership; dependency edges give readiness. Neither
creates permission to execute. UI checklist entries are a separate projection
and cannot create executable tasks.

- `laccolith-core` owns the pure task, supervisor and scheduler reducers,
  dependency validation, versioned event/command ADTs and evidence reduction.
  Reducers receive clock, resource and worker observations as data. They expose
  no raw paths, descriptors, Eio resources or process handles.
- `laccolith-agents` owns role definitions, bounded context compilation and
  agent-specific policies expressed through the core contracts. A role does
  not implement another scheduler, admission path or recovery loop.
- `laccolith-host` interprets commands, owns authority and workspace locks,
  arbitrates resources and authenticates worker observations. One session
  owner serializes parent and child transitions, approvals and journal results.
  Concurrent workers send messages; they never advance mutable run state.
- `laccolith-store` owns the durable journal and budget ledger on its dedicated
  SQLite writer. The initial child implementation uses the parent's session
  journal and authoritative store so admission and accounting can commit
  together. Cross-store or distributed task supervision is unavailable.
- Zig and C stay inside `laccolith-sys`. Zig implements native resource and OS
  operations behind the versioned C ABI. C supplies OCaml runtime glue, direct
  C-library bindings and platform adapters. Scheduling, policy, budgets and
  evidence semantics remain in OCaml. No source-language percentage is a goal.

## Task lifecycle and durable handoff

Use small task reducers composed by a supervisor reducer. A task descriptor
binds its task and parent IDs, owning turn, captured role/configuration hashes,
input artifact references and digests, disclosure scope, permitted tools,
dependency IDs, join/failure policy and budget allocation. Authority references
are audit identities; persisted descriptors cannot restore live grants.
Dependency references bind already recorded tasks or descriptors recorded in
the same atomic batch. Reject missing references and cycles before admission.

Every command and observation carries a schema version, session/turn/task ID,
operation or attempt ID, causal command ID and current owner generation.
Provider call IDs remain separately correlated with their step and batch. A
stable operation ID survives reconciliation; a fresh execution attempt gets a
fresh attempt ID. Distinguish child-execution, model-request and tool-attempt
identities with typed ID kinds and explicit encoded kinds. Resuming acquires
exclusive ownership and advances the owner
generation before considering new dispatch. Old workers cannot authorize a
new continuation.

The following are required event meanings, not an already implemented wire
schema. Implement them as closed, versioned ADTs with exhaustive transitions.

| Event | Transition and required durable effect |
|---|---|
| `Child_requested` | Validate the descriptor, dependency DAG, depth/fan-out and parent authority scope; record a queued child without starting work |
| `Child_admitted` | Move a ready child into admitted state, atomically recording its allocation and admission; the host may then start its owned execution scope |
| `Child_report_received` | Validate task/attempt identity, owner generation, captured inputs, report digest and referenced observations; record at most one accepted report for that attempt |
| `Child_cancel_requested` | Close that subtree to new dispatch and request worker cleanup; keep admitted effects and reservations visible |
| `Child_settled` | Record the terminal outcome, cleanup facts and reconciled accounting; an accepted report alone cannot establish cleanup |
| `Child_joined` | Let the parent consume a settled child's typed result once under the captured join policy |

Queued children may settle as denied, cancelled-before-admission or unavailable
without an admission. Admitted children pass through report/cleanup or an
explicit uncertain state. Reject impossible transitions, cycles, duplicate
identities and children admitted after their parent stops. A duplicate event
cannot spend, settle or join twice. Keep closed IDs in retained checkpoints.

A typed child report separates outcome, source-linked findings, proposed
changes, receipt references, usage and outstanding effects. Host identity and
stored provenance authenticate the handoff; a task ID supplied in model text
does not. Proposed edits still need fresh host admission and appropriate user
authority. A child receives no provider credentials in its context or worker
inputs; the host makes its configured BYOK calls.

The initial join policy waits for every required child to settle. An optional
child's failure may be consumed as an explicit incomplete result. Expected
denials, timeouts and tool failures become typed outcomes and leave siblings
running by default. An explicitly captured fail-fast policy may cancel
siblings; it must still drain and account for them. Parent success cannot hide
a required child's unresolved effects or missing evidence.
Optional means failure-tolerant, not detached: before parent success, close
every queued child and settle every admitted descendant. Any unresolved
descendant effect keeps the parent pending/uncertain, even for an optional child.

On parent cancellation, queued descendants stop and admitted descendants enter
cleanup. After parent or host death, replay reconstructs all children and
reservations before any new work is admitted. Reconcile admitted effects using
their existing protocols; never respawn a child merely because a report is
missing. An undispatched queued child requires fresh authority before later
admission. Existing unknown-outcome acknowledgement may abandon a continuation
without proving remote completion or refunding uncertain spending.

## Scheduling and conflict rules

Readiness requires satisfied dependencies, current policy/authority, budget,
resource capacity and compatible workspace access. An approval wait holds no
worker, provider slot, workspace lock or SQLite transaction. Recheck the
reviewed basis and grant when the operation becomes dispatchable.

| Operation pair or class | Target scheduling rule |
|---|---|
| Independent bounded reads/searches/outlines | May overlap under shared workspace read access and queue/output bounds |
| Read versus a direct mutation or arbitrary command in the same workspace | Serialize; admit the reader wholly before or after the writer |
| Direct create/edit/delete/move, transaction, undo or publication | One exclusive mutation owner per target workspace, including across sessions |
| Arbitrary shell command | Treat as potentially mutating; require exclusive workspace access through observed cleanup, even if its name sounds read-only |
| Parallel editing tasks | Use distinct managed worktrees with separate grants; publication serializes against the destination and requires fresh review |
| Verification | May overlap against independently staged inputs when its qualified profile establishes isolation and its resource limits fit |
| Index building | May overlap on captured immutable inputs; direct workspace discovery uses the read rules and reports freshness/coverage |

Declare the whole access set before execution. Acquire multi-workspace claims
in stable workspace-ID order, or refuse when that access set is unknown. Use
cooperative OS locks as well as in-process arbitration where operations can
cross host processes. Shared read locking is a new target, not a guarantee of
current reads. External uncooperative editors still require digest and
generation revalidation; these locks do not establish snapshot isolation.

A command's grant covers only its admitted effect scope. Serializing a shell
command cannot authorize undeclared external writes. Missing isolation or
unknown child-group cleanup keeps conflicting work blocked until the existing
reconciliation or explicit unknown-outcome acknowledgement path permits it;
neither path claims the process is gone.

Record admission order and accepted completion order. Reduce observations in
that journal order; keep model tool results in original provider batch order.
Each call gets exactly one paired success, error or denial before normal
continuation. A cancelled/abandoned turn receives no further model continuation.
A result dependency must be explicit or use a later step; list position within
a parallel batch is not a hidden dependency. Replay follows the recorded
schedule and emits no executable commands.

## Resource admission and budgets

One host resource governor arbitrates all sessions, routes and background work
in that process. Session owners retain authority decisions. The governor
enforces temporary execution permits; the store serializes durable budget
decisions. Independent CLI processes do not share a provider-wide concurrency
guarantee. They must share the authoritative ledger when using the same budget,
and workspace exclusion still uses OS locks. Unsupported shared accounting
must be refused rather than silently creating another allowance.

| Resource | Ownership and lifetime |
|---|---|
| Request/token/spend allowance | Durable session/turn/task ledger; survives restart and uncertain outcomes |
| Provider in-flight slot | Temporary route-scoped permit from dispatch until local transport cleanup; remote uncertainty is separately bounded |
| Process and blocking-worker capacity | Bounded host permits retained until the worker is joined and cleanup status is recorded |
| CPU capacity | One application-wide bounded executor for measured CPU work; packages cannot create independent unbounded pools |
| Workspace access | Shared reads or exclusive mutation claims; never held while waiting for user approval |
| Input/event/output capacity | Bounded queues, event byte sizes, captures and artifact retention; overflow has an explicit result |

### Durable ledger

A child's allocation is carved from its parent's available allowance. Each
ancestor's remaining allowance accounts for child allocations and its own
attempts without charging the same usage twice. Returning an unused child
allocation requires that child to be closed to dispatch and every relevant
reservation to be reconciled. No child can increase limits or borrow a
sibling's allocation. Trusted user configuration or an explicit user action
owns budget increases.

Reservations distinguish available allowance, reserved capacity, consumed
usage, returned capacity and unresolved liability. Persist reservation and
effect admission in one SQLite transaction before dispatch. Persist terminal
settlement, receipts, known usage and the ledger change together, with uniqueness
on attempt identity. A cancelled request may still consume provider usage. A
request count is consumed when dispatched; token/spend differences are returned
only when the observations justify them. Missing usage and prices remain
unknown. An ambiguous attempt keeps its unresolved liability, including after
the user abandons its continuation. Later reconciliation can settle that
liability once without reopening the task.
Reconciliation appends an adjustment against the original reservation and
deduplicated usage observation; it is not another terminal settlement. Apply
only the difference from previously accounted cumulative usage.

Record whether token and cost bounds are qualified, estimated or unknown. A
hard token/spend guarantee requires a qualified bound and applicable provider
limits; an estimate alone cannot establish it. Refuse a requested hard guarantee
when the route cannot supply that basis. Request-count and local byte limits
remain enforceable independently. Output reservations are included before
dispatch, and retries and failover consume the same ancestor budgets.

### Queueing and admission order

Use bounded per-session queues, round-robin service between ready sessions and
FIFO order within each work class. Reserve interactive service capacity so
background work cannot consume every shared permit. Age ready background jobs
into service under a configured finite service bound while capacity is
available. Admission tests use an injected clock and fixed capacities to check
both interactive progress and background starvation.
At capacity one, alternate eligible service under that policy rather than
inventing another reserved slot. Workspace arbitration must not let a stream
of new readers bypass an earlier waiting exclusive operation indefinitely.
Service bounds apply while the required resources are available; dependency,
approval and uncertain-cleanup waits expose their blocking reason separately.

Acquire the required permit bundle without holding a partial bundle while
waiting for another permit. The admission owner revalidates authority and
budget, obtains compatible workspace access and commits durable intent before
starting external work. Failed pre-dispatch admission releases temporary
permits and records any reservation release. No governor mutex or SQLite
transaction spans a user prompt, network call or native filesystem operation.
The store never waits for a workspace lock or a worker result.

Retries release execution permits during backoff, retain any unresolved
liability, use a fresh attempt ID and re-enter the same queues. Route-specific
retry safety and disclosure checks still apply. Budget exhaustion, full queues
and unavailable resources produce distinct typed outcomes without dispatch.
Finite operation deadlines and configured queue waits apply; the turn has no
new fixed step count or overall wall-clock cutoff.

## Cancellation and failure propagation

Logical task state and worker lifetime are separate. Closing dispatch does not
establish cleanup. Workers carry the admitted task/attempt identity and owner
generation and can only report observations through host-owned channels.

| Operation | Stop action | Required observation and late-result handling |
|---|---|---|
| Queued work or approval wait | Remove from readiness and revoke unused proposals | Record no dispatch; release unused allocation only under ledger rules |
| Provider request | Stop local transport, wake blocked producers and join worker | Keep usage and remote uncertainty; discard late text/actions; local stop does not prove no charge |
| Supervised process | Request group termination and drain/reap under its cleanup deadline | Record exit and group cleanup independently; missing cleanup stays pending |
| Native read or CPU job | Request cooperative stop and join the worker | Ignore late task output; bound retained data and record unavailable cancellation where necessary |
| Admitted filesystem mutation/publication | Stop later operations; allow the current native operation to yield an observed result | Preserve admission, before/after images and durability uncertainty; no thread kill or automatic reapplication |
| Store admission/settlement | Finish the bounded transaction or record its failure | Establish whether it committed before dispatch or refund; caller cancellation alone is insufficient |

The owner records cancellation order. If it has accepted a terminal settlement
first, a later cancel does not rewrite that history. If cancellation closes
dispatch first, a later report cannot restart the continuation, but valid
usage, installed-file and cleanup observations can still reconcile the admitted
operation. Late reports from an old generation are retained only as untrusted
diagnostics until the current owner validates them through reconciliation.
Duplicate reports never cause a second result, debit, refund or join.

Catch expected task errors at their child boundary and convert them to typed
reports before they can cancel an Eio sibling scope. An invariant violation,
contradictory journal or store failure closes new dispatch for the affected
session/store and requests cleanup of affected workers. Record outstanding IDs
when possible; missing terminal records remain pending. A shared service
failure affects every scope depending on that service. Terminal restoration
follows owned-worker cleanup; unconfirmed cleanup remains visible.

## Work placement and the native behavioral contract

| Work | Target execution context |
|---|---|
| Pure transitions, scheduling decisions, approvals and settlement ordering | OCaml session owner; short, bounded work |
| Nonblocking host I/O and worker notifications | Eio fibers under the owning request/session switch |
| libcurl, process waits and potentially blocking native filesystem operations | Bounded blocking workers; owner receives immutable observations |
| Parsing, hashing and other measured CPU work | Shared bounded domain executor when measurements justify offload |
| SQLite reads/writes and transactions | Dedicated single-writer Eio domain per authoritative store |
| Native buffers, descriptors, terminal and OS operations | Zig/C within `laccolith-sys`, invoked under the contract below |

In particular, filesystem reads, writes and `fsync` must be qualified for
worker placement. Moving them off the owner must preserve the admitted basis,
workspace lock lifetime, private recovery images and owner-only settlement.
Immutable copies or explicitly owned native buffers cross worker boundaries;
mutable host capability tables do not.

Every exported primitive and OCaml binding needs a per-operation contract with:

1. ABI version, argument validation, bounded sizes and supported platforms.
2. Owning thread/domain, whether it may block, required worker context and
   any declared nonblocking exception with a qualification measurement.
3. Borrowed versus transferred inputs, pointer validity, output initialization
   on every error, allocator identity and the exact matching free operation.
4. OCaml root registration and runtime-lock rules. Copy OCaml-owned inputs
   before releasing the runtime; reacquire it before heap access or callbacks.
   Runtime-lock release alone does not provide an Eio scheduling point.
5. Callback thread, reentrancy and exception handling. A synchronous native
   callback cannot suspend an Eio fiber. Capture exceptions, perform native
   cleanup, then report/raise at the OCaml boundary.
6. Cancellation polling, deadlines and cleanup. State when an operation cannot
   be interrupted safely; a timeout cannot falsely establish no effect.
7. Outcomes before and after an external effect, including installed bytes with
   uncertain directory sync. Never collapse partial effects into unapplied.
8. Failure containment: expected failures use explicit results. Callback
   exceptions cannot escape active native frames; a C binding may raise back
   into OCaml after native cleanup. Zig safety traps/panics are fatal process
   failures handled by durable recovery, not ordinary operation errors.

Keep ABI layout checks and native fault fixtures. Direct C bindings to existing
libraries are valid; an extra Zig wrapper is justified only by a concrete
native ownership or portability responsibility. A Zig terminal cell buffer or
vendored C dependency remains a separate decision with its own qualification.

### Native operations in ABI v6

The CLI installs `Native_worker.with_pool` around the session. Four permits
bound system-thread work in that scope. A library caller without the CLI
scope must supply its own scheduling context. Verification jobs share one
lazy Eio executor domain within the TUI session. This limits execution, while
the owner retains the current generation, policy, journal and settlement.

| Operation | Inputs and ownership | Completion and failure |
|---|---|---|
| Workspace open, directory listing, path checks and locks | C copies path bytes before unlocking the runtime. The owner retains the root handle and lock until borrowers join. | Never follow a workspace child symlink. Release owned descriptors on return or protected cleanup. An unavailable or incomplete listing cannot establish a complete manifest. |
| Snapshot read and mode | A joined worker borrows the root. Zig owns a bounded allocation until success. The bridge copies the result and calls `laccolith_sys_free` once. | Retry interrupted reads. Reject early EOF, metadata or name drift and unrepresentable permissions. A cancelled observation issues no lease. |
| Install, move, unlink and parent synchronization | Immutable input copies cross the runtime boundary. Zig closes temporary descriptors and removes uninstalled temporary entries. Private preimages stay in host storage. | Keep the cooperative lock until the worker returns. Distinguish a failure before installation from a visible change with uncertain durability. The owner alone settles it. |
| Process, PTY and installer | C owns copied argv, cwd and environment. The installer alone can retain the explicitly supplied lock. The parent synchronously polls a rooted cancellation callback. Free native stream buffers on return or callback exception. | The deadline starts before spawn. POSIX cleanup has a separate 200 ms allowance, including up to 25 ms for TERM. Bound retries on clock failure. Record launch, exit, timeout, local cancellation, drained loss and observed cleanup separately. |
| HTTP GET and streaming POST | The worker owns curl's easy handle, copied inputs and headers. Copy media type and protocol before cleanup. Reacquire the runtime for rooted callbacks and never suspend an Eio fiber inside curl. | A stop wakes blocked producers. Release native resources before propagating a callback exception. Retain late usage and remote uncertainty. A wrong media type cannot produce accepted model events. |
| SQLite setup, statements, queries and close | The store domain owns the connection, prepared statements and writer order. Bind with `SQLITE_TRANSIENT`, copy output columns before the next step and finalize on completion or driver failure. | Configuration readback precedes readiness. Accepted calls await a committed result or an error. A failed transaction rolls back. An unmatched earlier admission stays pending. |
| Terminal enter, leave, read, size and synchronized write | Keep input decoding and frame state with the owner. C owns the bytes while the runtime lock is released. POSIX uses readiness and a zero-timeout read. Windows waits on a worker. | A blocked write must allow other runtime threads to progress. Join owned work and attempt restoration on all exits. A disconnected terminal can make restoration uncertain. |

For a Linux sandbox, a separate [exec relay](../../sys/exec_relay.c) reports
the inner program's launch through descriptor 3. Its writer closes on exec.
The owner closes both ends after joining the wrapper and reads at most three
bytes without blocking. A missing or malformed report cannot establish a
successful launch. This channel and the inherited installer lock are mutually
exclusive. The relay is part of the captured Dune runtime image.

The Linux test linker injects clock, probe, read, allocation and synchronization
faults. Blocking syscalls cannot be forcibly cancelled safely. The tests show
progress of other fibers while the worker is outstanding, and check settlement
after release. They do not bound the duration of an indefinitely stalled OS
call or establish equivalent behavior on another backend.

## Acceptance scenarios and delivery gates

Use deterministic reducer fixtures with injected clocks, capacities and worker
observations, then exercise native boundaries with independent process and
fault fixtures. At every durable admission, external-effect and settlement
boundary, crash and reopen; full replay and checkpoint-plus-tail must agree.
Replay performs no provider call, process spawn or mutation. Vary valid event
orders to test invariants; different live schedules need not observe identical
workspace bytes, but replay of each recorded history must agree with that run.

| Scenario | Required result |
|---|---|
| Children complete in reverse order | One accepted result and join per child; dependency policy holds and provider results retain batch order |
| Optional child is still active when parent finishes its own steps | Drain/cancel it before parent success; unresolved descendant effects keep the parent pending |
| Duplicate/forged report or stale owner generation | No extra result, authority, usage debit/refund or join |
| Parent dies before admission, during an effect or before join | Queued/admitted/settled work stays distinguishable; recover without automatic child respawn |
| Cancellation races with report/settlement | Journal order decides continuation eligibility; retain valid usage, effects and cleanup facts |
| Two workers compete for the final reservation | One admission; no parent/child overspend, including after restart |
| Child fails under normal and fail-fast policies | Default siblings continue; fail-fast siblings drain and account for effects before closure |
| Approval wait or dependency wait under saturation | No execution permit or workspace lock held; another eligible session progresses |
| Background indexing floods queues | Interactive service progresses and ready background work meets its declared finite service bound |
| Two edits share a basis, or a read races a write | Conflict rules serialize host access; stale basis refuses before target writes; isolate concurrent editing |
| Cancellation under event backpressure | Wake blocked producers, bound count and bytes, join workers and retain accounting |
| Slow filesystem or failed sync after installation | Owner remains responsive; worker retains resources; installed/uncertain result survives restart |
| Missing worker, parser, sandbox, route bound or unsupported ABI | Explicit unavailable/incomplete outcome; no fallback execution or verification upgrade |

Each gate needs an executable positive case, planted negative case and honest
unavailable path, with revision/platform/invocation and receipt references.
The scenario table is a requirement, not evidence that those fixtures exist.

- **Before broader responsiveness claims:** qualify native blocking placement,
  behavioral FFI contracts, slow-I/O cancellation and cleanup cases in Phases
  0/2, including every newly supported native backend.
- **Before enabling concurrent batches:** qualify conflict ordering, bounded
  queues, permits, fairness and durable budget accounting in Phases 1/2/3.
  Sequential dispatch remains the available fallback until these gates pass.
- **Before Phase 8 subagents:** require those foundations plus lifecycle,
  report provenance, joins, parent-death recovery and subtree budget fixtures.
  A schema or adapter alone cannot satisfy this gate.
