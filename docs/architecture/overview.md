# Architecture overview

## Runtime shape

The diagram and library inventory describe the target architecture. See the
[implementation audit](../roadmap/implementation-audit.md) for tested scope.
The current build uses system libcurl and SQLite through C bindings.
The shared engine orders effects. Eio owns a lazy verification executor,
bounded blocking workers and a dedicated writer per open store. OCaml
computes terminal layouts and row changes. C writes synchronized frames.
Zig supplies the size-only query, filesystem primitives and process supervision.
See ADR-027 through ADR-030 and the [ABI v6 amendment](decisions.md#adr-039--version-the-native-observations-as-abi-v6).
The [orchestration contract](orchestration.md) defines the additional target
for child tasks, conflict scheduling, shared resources and native worker
lifetime. Its status table distinguishes those requirements from current code.

```text
                         ┌──────────────────────────┐
                         │ laccolith TUI / headless │
                         └─────────────┬────────────┘
                                       │ events and commands
                         ┌─────────────▼────────────┐
                         │   Host Eio runtime &     │
                         │   replay / test runner   │
                         └───┬──────┬──────┬───────┘
                             │      │      │
                    ┌────────▼┐ ┌───▼────┐ ┌▼────────────┐
                    │ Agent   │ │ Tool & │ │ Pure core & │
                    │ state   │ │ edit   │ │ evidence    │
                    │ machine │ │ runtime│ │ reducer     │
                    └────┬────┘ └───┬────┘ └─────┬──────┘
                         │          │            │
                   ┌─────▼──────────▼────────────▼─────┐
                   │     Capability and workspace host  │
                   └──┬────────┬────────┬────────┬─────┘
                      │        │        │        │
                  provider   fs/proc  index   SQLite domain
                      │        │                 (WAL writer)
                   ┌──▼────────▼─────────────────▼─────┐
                   │   laccolith-sys (C and Zig)       │
                   │  openat/PTY/process/VT/curl/sqlite│
                   └───────────────────────────────────┘
```

## Library and executable layout

The project is a small set of OCaml 5 libraries plus a native boundary
(`laccolith-sys`, using Zig and C), compiled and linked into **one native
executable**. Responsibility boundaries determine language placement; there is
no target percentage of OCaml, Zig or C.

- `laccolith-core` (OCaml, pure): IDs, opaque path/digest/capability types,
  versioned command and event ADTs, explicit run state-machine types and target
  task/supervisor/scheduler reducers, structured edit/patch resolution,
  shell-permission AST rules, result
  classifications, and the **pure canonical evidence reducer**. Small internal
  GADTs may couple helper requests to results and are erased before persistence.
- `laccolith-sys` uses ABI v6 for pinned workspace handles,
  descriptor-relative I/O, atomic installation, directory synchronization,
  process groups, PTYs and terminal dimensions. C bridges the OCaml runtime,
  raw terminal I/O, system SQLite and libcurl. Policy and evidence stay in
  OCaml. The current build has no managed keychain or bundled tree-sitter.
- `laccolith-host` (OCaml + Eio): workspace identity, trust separation, policy
  enforcement, capability leases, mutation transactions, typed process and
  publication journals, network admission, and the Eio command interpreter.
  The target resource governor arbitrates bounded execution across sessions;
  each session owner serializes its parent and child transitions.
- `laccolith-store` (OCaml): SQLite schema migrations, append-only event
  journal, planned global session directory and independent index and memory
  databases under [ADR-046](decisions.md#adr-046--session-discovery-and-independent-databases),
  content-addressed artifact store (CAS),
  projections, retention, and recovery running on a **dedicated single-writer
  Eio domain** so blocking C SQLite I/O never stalls the main fiber scheduler.
- `laccolith-provider` selects a first-class OCaml adapter per dialect.
  It binds URLs, headers, body encoding and the corresponding SSE, EventStream
  or supervised CLI decoder. It retains prompt-cache and usage observations.
- `laccolith-index` provides bounded discovery, text search and structural
  outlines. OCaml implementations and interfaces use `compiler-libs` and
  Parsetree. Other languages and failed parses use a labelled heuristic.
  The generation and graph services below remain targets.
- `laccolith-verify` (OCaml): candidate staging, toolchain adapters,
  baseline/candidate comparisons, bounded investigations, and witness replay.
  Consumes the pure evidence reducer from `laccolith-core`.
- `laccolith-agents` (OCaml): role definitions and agent policies over the core
  state machine, prefix-stable context compiler, compaction and user agent
  loading. Roles share the host's scheduler, admission and recovery contracts.
- `laccolith-tui` (OCaml): pure terminal layout, diff/evidence/timeline views,
  input parsing and row comparison with a full-frame fallback.
- `bin/laccolith` (OCaml): the only user-facing executable (TUI + headless JSON
  + setup/doctor/session subcommands). Focused provider, session, verification,
  headless, live TUI and worktree modules share this entry point and engine.

Private, versioned helper processes (such as `bwrap`, `sandbox-exec`, or
documented provider CLI bridges) may be launched and supervised by
`laccolith-host`. They are host-owned helpers, not separate user-facing products.

## Repository intelligence, codemaps, and memory boundary

The target repository intelligence flow is:

```text
workspace + revision
  -> immutable index generation
  -> file metadata and structural facts
  -> symbols, imports, calls, and dependency relations
  -> codemap projection
  -> freshness-aware ranked retrieval
  -> bounded source-linked agent context
```

`laccolith-index` owns the pure index model, generation builder, producer
contracts, graph resolution, codemap projection, and retrieval queries.
`laccolith-store` persists the index records and retrieval cache in the
workspace's rebuildable `index.db` through its single writer. Tool calls and
results stay in the session journal. `laccolith-host` owns workspace identity, trust, file
reads, watcher lifecycle, and mutation invalidation. `laccolith-sys` provides
only the OS and parser bridge; it does not own domain, policy, graph, or
freshness logic.

An index generation is identified by the workspace identity, repository
revision when available, ignore-policy digest, producer identities, and input
content digests. It records a parent generation and one of `fresh`, `partial`,
`stale`, or `invalid`. A generation can be queried for investigation when it is
stale or partial, but every result exposes that status and the unresolved
closure. A watcher overflow, branch switch, ignore-rule change, rename, delete,
or producer failure invalidates the affected facts until a rescan establishes a
new generation. Incremental output is accepted only after comparison with a
fresh full build.

A codemap is a derived projection over index facts. It contains repository
roots, packages/modules, entry points, configuration, build/test structure,
documentation, scripts, generated files, and dependency neighborhoods. Each
item carries source paths/ranges, content digests, producer identity, and the
generation dependencies that invalidate it. Retrieval results use the same
source links and return bounded ranking, coverage, freshness, unresolved
closure, and truncation metadata.

The context compiler receives the real index generation and dirty paths in its
volatile suffix. It may add a small codemap summary and task-specific retrieved
facts under the provider token budget while preserving the immutable prompt
prefix. Retrieval is contextual evidence: it never creates a read capability,
edit lease, process approval, verification receipt, or mutation authority. The
host performs a current read and basis check before an effect or verification
claim relies on a file.

Repository intelligence and governed memory remain separate. The index answers
what the current repository contains. Memory stores source-linked project or
user learning with scope, dependency hashes, privacy labels, expiry, correction,
supersession, contradiction, and forgetting. Memory may reference index
facts and generations, but stale, injected, contradicted, expired, or forgotten
records cannot satisfy current verification obligations.


## Run and task ownership

Runs follow an explicit hierarchy:

`Session -> Turn (user request to terminal response) -> Step (one model call + 0..N tool calls) -> Command / Attempt`

The pure run core exposes `step : run_state -> event -> run_state * command list`.
Live execution and replay use `checked_step` to report transition errors.
Each session caches only settled checkpoints with completed operation IDs.
The target adds a task tree within a turn, with small child reducers composed
by a supervisor. Task ownership determines cancellation and budget allocation;
acyclic dependencies determine readiness. UI checklist entries cannot create
executable tasks. Child reports, cleanup, settlement and parent joins are
separate events. See [task lifecycle](orchestration.md#task-lifecycle-and-durable-handoff).

The host admits each emitted command through policy, executes it with Eio (and
`laccolith-sys` where OS/network/storage I/O is needed), and feeds back a
versioned result event. Resumable agent workflows do **not** rely on
process-local OCaml effect continuations (ADR-010); Eio uses OCaml 5 effects
strictly at the host I/O edge.
The owner advances durable state and orders settlements; workers return
observations. The [work placement contract](orchestration.md#work-placement-and-the-native-behavioral-contract)
requires bounded workers for potentially blocking native filesystem work as
well as provider/process waits. The CLI uses a four-permit worker scope. Linux
fixtures stall reads and synchronization on both sides of rename. The owner
joins submitted work, discards cancelled reads and preserves write outcomes.
Cross-platform responsiveness and shared scheduling remain open.

Step numbers identify attempts for replay. A turn has no fixed step or time
limit. The host gives each model request five minutes and each shell command
ten minutes by default. Flags and environment variables can override these
deadlines independently. See [agent settings](../../README.md#long-turns-timeouts-and-cancellation).

- **Cancel** during a model wait abandons the current attempt locally,
  even before the first response byte. The provider may still finish or bill
  the request. Prior tool effects and local history remain intact. The next
  prompt omits the cancelled turn and respects existing disclosure boundaries.
- **Replay** consumes recorded results without running live external effects.
- **Inspect** reports reducer phase and pending effects without applying them.
- **Resume** acquires exclusive session ownership, replays the full journal,
  drops unconsumed grants and reconciles file edits and durable publication
  plans. Command cleanup and provider completion cannot always be known after
  unexpected interruption. Those outcomes stay pending until acknowledged as unknown.
  Acknowledgement resets the provider context and never retries.
- **Reexecute** uses the last retained prompt in a new live session and
  refuses a cancelled latest turn. It requires separate confirmation because
  the request can be billable.

A command admission pins a digest of argv, mode, workspace/session and limits;
its terminal record captures exit status, timeout, truncation and child-group
cleanup. No raw command is reconstructed from the journal on restart. If the
host stops before a terminal record, the effect remains pending. The user may
acknowledge only that its outcome is unknown; the old continuation is cancelled
and later prompts start with a reset provider context.

Before publication, the host persists the exact approved patch digest, base
revision, checkout identity and each target's digest/mode preimage and
postimage. The installer inherits the base lock, preventing observation while
`git apply` remains active. After restart, recovery compares both trees and
records exact all-before or all-after states. It never reapplies the patch;
mixed or conflicting states remain pending and the checkout remains available.


## Core built-in toolset and parallel batches

The current host provides bounded whole-file `read_file`, `outline`,
`glob`, `list_dir`, literal `grep`, search/replace `edit_file`, `edit_files_transaction`,
`create_file`,
`delete_file`, `move_file` and supervised `run_command` with pipe or PTY capture.
Read dispatch has no write or process branch. Approved calls use a single-use
proposal that closes over the reviewed arguments and basis. Model-facing scoped reads,
regex search, interactive child input, `ask_user` and `web_fetch` are targets.

The current dispatcher executes tool commands sequentially. The target allows
independent bounded reads while higher-risk calls await approval, subject to
the [conflict rules](orchestration.md#scheduling-and-conflict-rules). Host reads
and direct mutations serialize against each other; mutations and arbitrary
shell commands require exclusive workspace access. Parallel editing uses
separate managed worktrees and independently approved publication. External
editors still require basis and generation revalidation.

Execution order, accepted completion order and provider result order are
distinct. Journal accepted observations in owner order and pair each call with
one result in its original provider batch order before normal continuation.
Denied calls receive explicit denial results. Approval waits hold no execution
permit or workspace lock. Shared permits, fair bounded queues and durable
parent/child reservations must pass the [orchestration gates](orchestration.md#acceptance-scenarios-and-delivery-gates)
before concurrent dispatch or subagents are enabled.

## Capability boundary and shell permission parsing

The host instantiates a generative capability module and hides its minting
functions. Read capabilities bind the workspace, session, path, scope, digest
and generation. Only a whole-file capability can supply an edit lease.
The host-only `read_lines` API returns a scoped capability even for a range
covering the entire file. It bounds the full snapshot and hashes the returned
lines, preserving their original line endings. Model tools still read whole files.

Lease issuance and use both check ownership and generation. The mutation
broker rechecks the file digest and consumes the observation when that file
passes preflight, even if a later transaction member fails. Revocation and
consumption affect every lease derived from the same read. A retry requires
a fresh read. Proposals separately enforce expiry and single use.

`Always` reuses a live decision, not a lease. Only an eligible exact command
vector, mode and executable identity or a same-path edit on the previous
successful result can match. There is no prefix rule and no persistent grant.
See [ADR-018](decisions.md#adr-018--reuse-a-scoped-decision-never-a-proposal).

## Structured edit protocol and mutation modes

The model proposes structured search/replace edits. Anchored line patches
exist in the pure resolver, not the tool schema. The host resolves the
patch deterministically in memory against the read capability's snapshot to
produce an exact `(preimage_digest, postimage_bytes)` pair before approval and
write-fence checks.

For `edit_files_transaction`, one approval covers the ordered basis and result
manifests. Only an approved transaction can reach the public apply function.
The host rechecks every file and its mode before admission. See
[ADR-021](decisions.md#adr-021--bind-transaction-review-to-ordered-file-images)
for the encoding and journal fields.

An installed change whose parent sync failed stays pending with its private
recovery image. Recovery confirms directory sync and observed state before
settling. Matching bytes cannot prove ownership of an interrupted creation.
Undo of a settled creation also checks the installed mode after umask. A
missing mode, unrepresentable special permission bit or changed image blocks it.

The host exposes three modes through the same admission and receipt contract.

- **Direct guarded edit** (default): applies an approved exact postimage via
  `laccolith-sys` (`openat` + `O_NOFOLLOW` from pinned root dirfd, cooperative
  lock, pre-write digest recheck, atomic temp+`fsync`+rename). Guarantees **zero
  target writes** for stale reads, revoked leases, symlink/FIFO targets, and
  cooperating-writer races, and best-effort narrow-window detection against
  uncooperative external editors. Records exact preimage/postimage receipts for
  guarded `/undo`. `/rewind` only changes the projected transcript.
- **Isolated edit**: uses a managed Git worktree or overlay for risky,
  multi-file, or external-editor-sensitive work and presents a patch for
  separate publication approval.
- **Verification candidate**. Checks run in disposable copies. The
  host compares source and staging manifests and revokes stale receipts.
  All admitted inputs contribute to comparison scope except the content of
  explicitly declared, eligible implementation files. Built-in Dune validation
  requires a read-only captured runtime image, read-only source, a qualified
  Linux Bubblewrap boundary and private scratch space. Each actual side needs
  a durable admission, its own settlement and an independently replayable
  receipt. A never-started side has no receipt. Arbitrary commands
  remain observations even when sandboxed. See
  [ADR-022](decisions.md#adr-022--qualify-sandboxed-observations-separately-from-validation).

## Context compiler and prompt-caching invariant

The selected model can report a combined context window, a separate input
limit, both, or neither. Only a combined window needs an output reservation.
The compiler uses 90% of the tighter remaining input bound and estimates
the fully encoded dialect body at four bytes per token, rounded up. This
includes native schema declarations, escaping, attachments and continuation
groups. The estimate cannot guarantee the provider's tokenizer count.
With neither bound, it skips token-based compaction. Dispatch independently
limits the serialized request to 8 MiB. See [ADR-020](decisions.md#adr-020--first-launch-workspace-trust-and-model-catalog-limits).

To keep BYOK inference affordable and fast, the context compiler enforces
**prefix stability** (ADR-012):

1. **Stable prefix.** Bind the system prompt, role, dialect, serialized tool
   declarations and applicable trusted instructions. The shared policy
   snapshot pins root and nested `AGENTS.md` and `CLAUDE.md`. Explicit paths
   select ancestor instructions. Newly applicable scope changes the digest.
   A trust or content change requires review and is explained on resume.
2. **Append-only transcript:** turns and tool results are never re-ordered
   mid-session; compaction runs explicitly when token-count estimates approach
   budget. The compiler drops whole prior turns and preserves per-step tool
   batches in provider order. Signed reasoning replay is not qualified.
3. **Volatile context.** Each request encodes the current suffix after the
   stable system text. Earlier user turns and adjacent tool results retain
   their original content.

## Evidence boundary

The canonical reducer in `laccolith-core` is pure. It receives immutable claims
and policy inputs and returns a decision with unresolved obligations and
reasons. Persistence, ranking, TUI projections, and agent prompts consume that
decision and never reimplement eligibility logic.

The reducer distinguishes:

- observed execution
- property verdict
- evidence kind
- admissibility for a purpose
- freshness and revocation
- coverage and incomplete work

The [verification contract](decisions.md#adr-041--bind-validation-to-an-image-a-purpose-and-an-action-set)
requires claim and producer identity, purpose, obligation coverage, current
postimage and confirmed cleanup. For tests, only a positive, complete selection
of observed Dune action processes can support a pass. The adapter cannot count
assertions inside an action. A changed test set blocks comparison. Offline
replay checks the retained invocation, runtime dependency references, action
witness, streams, admission and settlement without running the command.

## External engines and platform tiers

Formal tools (Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle), target compilers,
language servers, and project test runners remain external and are admitted
through the same host execution path. Laccolith records engine identity and
observed inputs and never treats a version probe or caller-supplied success
boolean as a verification result.

[CI and release operations](../ci-and-releases.md) distinguishes native
builds, distribution compatibility tests and Windows coverage.

- **Tier 1 Linux and macOS** use native `laccolith-sys` and Eio builds on
  x86-64 and ARM64. Each package is tested on its own CPU architecture.
- **Tier 2 Windows** uses the Linux CLI inside WSL2. Separate native Windows
  component checks cover the C ABI and packaging on both CPUs plus the pure
  x86-64 OCaml suites. Native CLI support still requires independent
  qualification of ConPTY, Job Objects and Win32 handles.
