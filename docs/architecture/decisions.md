# Architecture decisions

ADRs record decisions and amendments, not completion claims. Later numbered
decisions qualify earlier text where they overlap. ADR-038 through ADR-045
record the current stabilization changes, including ABI v6. ADR-037 and the
[orchestration contract](orchestration.md) define the additional scheduling
target. See the [implementation audit](../roadmap/implementation-audit.md) for
qualified scope.

## ADR-001 — OCaml 5 + Zig (`laccolith-sys`) is the product stack

**Decision**

Use **OCaml 5** for the pure domain core, policy and
capability engine, explicit run state machine, evidence reducer, verification
DAG planner, provider protocol codecs, repository intelligence, and Eio
orchestration.

Pair it with **Zig** compiled into a small, versioned static library
(`liblaccolith_sys.a`, module `laccolith-sys`) and **C** for OCaml runtime glue,
C-library bindings and platform adapters, linked into the single Dune-built
native executable. Language proportions follow responsibility, not quotas.
Keep external compilers, test runners, and formal engines in their native
languages and access them through
admitted subprocess or qualified WASM profiles.

**Drivers**

- OCaml 5 excels at algebraic data types, exhaustive pattern matching, abstract
  capability types, pure reducers, and protocol state machines.
- Pure OCaml carries high FFI and cross-platform risk for OS primitives,
  cross-platform terminals, HTTP/TLS/corporate proxies, and C-library bundling.
- Zig compiles to a zero-runtime, zero-GC C-ABI static library with explicit
  allocators, bounds checking, first-class OS syscall access, and `zig cc` for
  vendoring C dependencies (`sqlite3`, `libcurl`, `tree-sitter`) without
  introducing a second heavy runtime or competing domain model.
- Keeping native operations in Zig/C and domain decisions in OCaml makes the
  intended ownership boundary explicit. ABI, lifetime and blocking behavior
  still require the contracts and qualification in ADR-027 and ADR-037.

**Alternatives considered**

- Pure OCaml 5: high risk of bogging down in C/ObjC/Win32 stubs, Lwt/Notty TUI
  friction, and HTTP/TLS proxy edge cases.
- Rust + OCaml: strong ecosystem, but unstable boundary; once Rust owns the
  host, TUI, network, and store, maintaining two high-level languages stops
  paying for itself.
- Single-language Rust: viable if OCaml were not a core goal, but trades away
  OCaml's concise algebraic modeling and module abstraction.
- Go or TypeScript on top: introduces a second GC/runtime or breaks the single
  native executable model.

**Consequences**

- One single native executable is produced with Dune driving the Zig static
  library build.
- All Zig code stays strictly inside `laccolith-sys` behind a small, versioned
  C ABI; no domain logic, policy, or evidence semantics live in Zig.
- ADR-032 defines the separate native x64 Windows target and its qualification.

**Follow-ups**

- Build the Phase 0 `laccolith-sys` vertical slice (`libcurl` SSE + proxy + TLS,
  dedicated-domain `sqlite3`, POSIX `openat`/`O_NOFOLLOW`, PTY/process-group
  cleanup, and raw-mode VT terminal I/O).

## ADR-002 — Evidence is a first class product surface

**Decision**

Every verified claim has a typed evidence graph and a pure reducer decision.
The pure reducer lives in `laccolith-core` (not `laccolith-verify`) so storage,
agents, headless JSON, and the TUI consume it without depending on subprocess
execution. The TUI shows evidence gaps and contradictions directly.

**Drivers**

- Openbuff’s toolchain-verification work distinguishes execution from proof.
- Coding agents often report successful text without independent validation.
- Replay and learning require durable source-linked events.

**Consequences**

The implementation has more data modeling up front. It also gains stable
semantics across live runs, replay, headless JSON, and future integrations.

## ADR-003 — Provider compatibility is an explicit route contract

**Decision**

Model OpenAI Responses, OpenAI Chat Completions, Anthropic Messages, Anthropic
OpenAI compatibility, Google Gemini native, AWS Bedrock, Google Vertex AI,
Azure OpenAI, OpenRouter Responses, LM Studio native, vLLM/Ollama local
endpoints, and CLI bridges as separate route profiles. Normalize events after
route-specific decoding and retain the route's observed capability report.

**Drivers**

- Similar endpoint labels do not imply the same stream, history, tool, caching,
  or retention semantics.
- Anthropic's compatibility layer documents feature loss relative to native
  Messages.
- Enterprise BYOK developers frequently require Bedrock, Vertex AI, or Azure
  OpenAI as their only permitted inference routes.
- Local servers and routers expose different subsets and state models.

**Consequences**

- The provider package has more adapters and fixtures.
- A route can report `unavailable` for a feature instead of silently degrading.
- Protocol documentation, fixtures, and capability states become release inputs.

## ADR-004 — BYOK configuration is a local credential reference system

**Decision**

Store human-readable route configuration and references to environment values,
OS credential stores, or short-lived tokens. Keep raw credentials out of
project files, event logs, prompts, process arguments, crash reports, and TUI
state. Separate metadata connection checks from user-approved billable probes.

**Drivers**

- OpenAI, Anthropic, and cloud providers document environment or secret-manager
  use and key rotation practices.
- A model catalog response cannot prove streaming or tool behavior.
- Users need to understand where repository data will go before a request.

**Consequences**

- The setup wizard needs endpoint validation, redacted effective config,
  provider retention display, and credential rotation commands.
- Headless CI can use environment references without creating local secrets.
- Provider probes require a cost and quota policy.

## ADR-005 — The durable boundary is a versioned command and event algebra

**Decision**

Use versioned serializable commands, admissions, results, and journal events as
the boundary between pure run logic and the host.

**Drivers**

- Effect continuations are process-local.
- Durable recovery and schema migration need inspectable data.
- GADTs are valuable internally but awkward as an external versioned format.

**Consequences**

- Test codec round trips and reject unsupported versions. Pre-release
  formats carry no implicit migration promise (ADR-017).
- Replay, resume, and reexecute are separate operations.

## ADR-006 — Evidence requirements follow the claim

**Decision**

Represent unverified explanation, observation, validation, review, and verified
claims separately. Apply the strict evidence reducer to claims that request
validation, review, or verification. Ordinary conversation can remain useful
without creating a proof obligation.

**Drivers**

- A strict evidence graph for every response would make the normal interaction
  slow and bureaucratic.
- Tool output and model text have different authority, but both can be useful
  observations.
- Users need a clear distinction between “the agent suggests” and “the check
  established.”

**Consequences**

- The TUI and headless schemas expose an evidence level and terminal state.
- Verified claims retain the existing freshness, coverage, contradiction, and
  receipt requirements.
- Unverified output cannot authorize a mutation or clear a verification gate.

## ADR-007 — Direct guarded edits are the default mutation mode

**Decision**

Use guarded in-place edits for ordinary approved changes. Use isolated managed
worktrees or overlays for risky, multi-file, and experimental work. Keep
verification candidates as an internal baseline/candidate mechanism.

**Drivers**

- A second checkout for every small edit adds latency and can surprise users.
- Exact basis checks and postimage receipts protect direct edits when the write
  fence is correct.
- Isolated candidates remain valuable for comparison and destructive checks.

**Consequences**

- The UI must show which mode is active before the first write.
- All modes share the same admission and receipt contracts.
- Publication from an isolated candidate is a separate approved action.

## ADR-008 — The complete feature set shares one host contract

**Decision**

Keep subagents, semantic memory, formal and polyglot verification, MCP, browser
and visual tools, worktrees, supervised plugins, and the full role model in the
product target. Build them in dogfood-first milestones behind the same versioned
command, capability, journal, and evidence contracts.

**Drivers**

- These features are part of the intended coding CLI, not optional examples.
- They have different failure modes and need independent support gates.
- A feature can be staged without creating a private execution path.

**Consequences**

- The roadmap delivers a usable, dogfoodable single-agent CLI with TUI and
  guarded edits in Milestone 1 before expanding into verification engines,
  repository graphs, subagents, memory, and extensions.
- Subagents, memory, extensions, and formal tools cannot bypass the host.

## ADR-009 — Zig (`laccolith-sys`) boundary and platform tiering

**Decision**

This original platform target is qualified by ADR-027 and ADR-030. The
current build uses system libraries, a C terminal writer and OCaml row diffs.
Limit the native layer to low-level OS, terminal and C-library bridging.

1. **Filesystem primitives:** Pinned root directory FDs (`openat` with
   `O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK`), atomic temp-file + `fsync` +
   `rename`, stat/inode/digest checks, symlink/FIFO/hardlink rejection.
2. **Process & PTY supervision:** PTY allocation and resize, process-group
   creation and reaping (`setsid` / `killpg` on POSIX, Job Objects on Windows),
   deadline enforcement, and bounded pipe/PTY capture.
3. **OS sandboxing & credentials:** Landlock/seccomp or `bwrap` bridge on Linux,
   Seatbelt on macOS, OS keychain access (macOS Keychain, Linux Secret Service /
   keyutils, Windows Credential Manager).
4. **Terminal I/O & cell buffer:** Raw mode, `SIGWINCH`/ConPTY resize,
   bracketed paste, synchronized output (`\x1b[?2026h`), Kitty keyboard protocol,
   Unicode grapheme width, and minimal diff-based ANSI rendering.
5. **Vendored C libraries via `zig cc`:** `sqlite3`, `libcurl` (HTTP/2, SSE,
   system cert stores, `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY`), and
   `tree-sitter`.

**Consequences**

- `laccolith-tui` in OCaml computes pure screen layouts and diffs; `laccolith-sys`
  performs terminal I/O and cell-buffer flushes without Lwt or POSIX-only
  `Notty` coupling.
- Every `laccolith-sys` function returns explicit error codes across a narrow C
  ABI and never allocates unmanaged GC-visible OCaml memory.

## ADR-010 — Explicit pure state machine for the run core; dedicated SQLite domain

**Decision**

Implement the resumable agent/run core as an **explicit pure state machine**
(`step : run_state -> event -> run_state * command list`) rather than direct-style
resumable OCaml 5 effect continuations. Reserve OCaml 5 effects for Eio's I/O
layer at the host edge.

Run all `sqlite3` writes and reads on a **dedicated single-writer Eio domain**
communicating over a bounded queue (WAL mode, `BEGIN IMMEDIATE`, explicit busy
timeout) rather than calling synchronous C SQLite directly on the main Eio fiber
scheduler.

**Drivers**

- Resuming a crashed direct-style effect loop requires deterministic
  event-sourced replay from turn 0, which breaks on binary upgrades, prompt
  changes, or map reordering.
- An explicit state machine can be replayed and property-tested. The current
  implementation replays the journal, not a snapshot. Checkpointing and
  upgrades are separate qualification tasks.
- Synchronous C `sqlite3` calls (`fsync`, lock waits) on the main Eio domain
  would stall TUI input, SSE streaming, and cancellation timers.

**Consequences**

- `laccolith-effects` is retired as a separate library; pure state transitions
  live in `laccolith-core` and `laccolith-agents`, while `laccolith-host` runs
  the Eio interpreter.
- `sqlite3` is used directly (no `caqti` abstraction layer) so WAL, transactions,
  and busy handling remain explicit.

## ADR-011 — Strict trust separation between user config and project config

**Decision**

User/machine configuration (`~/.config/laccolith/config.toml`, CLI overrides,
and environment variables) exclusively owns provider endpoints (`base_url`),
credential references, TLS/proxy settings, CLI bridges, and global trust
policies.

Repository-local `laccolith.toml` is treated as **untrusted input** by default.
It may declare workspace hints, preferred model *aliases* (resolved against
user-configured routes), verification profiles, and ignored paths. It must
**never** override `base_url`, bind credential references, relax TLS/proxy rules,
or register executable CLI bridges or hooks. Granting workspace trust pins
instructions and enables workspace tools; it does not change this boundary.

**Drivers**

- Allowing a cloned repository's `laccolith.toml` to override `base_url` while
  referencing `env:OPENAI_API_KEY` would allow immediate API key exfiltration
  or arbitrary code execution on first run.

**Consequences**

- Config precedence is split into two domains: **trusted host/provider config**
  and **workspace project config**.
- Reject project provider overrides rather than offering to upgrade their
  authority. The selected user route owns its endpoint and credential reference.

## ADR-012 — Prefix-stable context compilation for BYOK prompt caching

**Decision**

Design the context compiler around **prompt-cache prefix stability** as a
first-class invariant:

1. **Immutable session prefix:** System prompt, role definition, tool schemas,
   and trusted top-level instructions remain byte-stable across turns.
2. **Append-only conversation transcript:** Prior turns and tool outputs are
   never re-sorted or mutated between steps except during explicit compaction.
3. **Volatile suffix only:** Dirty workspace state, index freshness notes, and
   evidence reminders are attached only to the latest user/step message.

Compaction must preserve provider structural invariants (matched
`tool_use`/`tool_result` IDs, Anthropic thinking signatures, OpenAI encrypted
reasoning items). Token counting (provider `count_tokens` endpoints or local
estimators) runs before dispatch to trigger compaction before context overflow.

**Drivers**

- In a BYOK coding CLI, prompt caching reduces input token cost and time-to-first-token
  by 80–90%. Dynamic prompt re-ranking in the prefix destroys cache hit rates.

**Consequences**

- The TUI HUD and usage receipts report cache-read vs cache-write tokens and
  estimated cost per turn.

## ADR-013 — Structured LLM edit protocol and honest write-fence guarantees

**Decision**

Models never submit whole-file replacements for routine edits. Instead, models
emit structured edits (exact search/replace blocks or anchored line patches)
which the host resolves deterministically in memory against the active read
capability's snapshot into an exact `(preimage_digest, postimage_bytes)` pair.

Direct guarded edits enforce:
- **Zero target writes** for stale reads, revoked capabilities, symlink/FIFO
  targets, protected paths, and cooperating-writer races (via pinned dirfd +
  `O_NOFOLLOW`, cooperative lock, and pre-write digest recheck).
- **Best-effort narrow-window detection** (not mathematical zero-TOCTOU) against
  uncooperative external editors, because POSIX `rename(2)` and NTFS lack an
  atomic compare-and-swap file write syscall.

When strict isolation from external editors is required, users or policies
select **isolated worktree** mode.

**Drivers**

- Whole-file rewrites fail on real repositories due to token cost, latency, and
  truncation.
- Claims about filesystem race immunity must match real OS syscall guarantees.

**Consequences**

- `/undo` uses an eligible receipt and checks for intervening file changes.
  `/rewind` changes only the conversation projection. Neither erases history.

## ADR-014 — Shell command permission parsing and core tool/loop contracts

**Decision**

- **Shell approval safety:** A prepared command captures its exact argv and
  execution mode. The host executes simple vectors directly; reviewed shell
  expressions use `/bin/sh -c` once. Both paths use the same host process
  supervisor. Neither text prefixes nor argv prefixes grant permission.
  Malformed command modes and incomplete quotes fail before review.
- **Multi-step run hierarchy:** Model runs explicitly as
  `Session -> Turn -> Step -> Command/Attempt`. A single turn may execute many
  steps and parallel tool batches.
- **Mixed-approval batches:** Within a parallel tool batch, policy-allowed
  read-only calls may run while write/process calls await approval. Denied calls
  emit explicit structured denial tool results so every `tool_call_id` receives
  a paired response.
- **Bounded command output:** The host retains a bounded capture and spills
  large output to redacted CAS. This does not implement model-side CAS slicing.

## ADR-015 — Craft-grade TUI design system (single-column + drawer, custom glyphs, mouse + keyboard)

**Decision**

This original rendering target is qualified by ADR-027/030: current layout and
row comparison are in OCaml and synchronized output is written by C. A Zig
cell buffer and native grapheme-width engine remain separate targets.

Build `laccolith-tui` as a pure OCaml layout/diff engine rendered through
`laccolith-sys`'s synchronized-output (`CSI ? 2026`) Zig VT cell buffer with:

- **Responsive single-column stream + on-demand Inspector Drawer** (`Timeline`,
  `Changes`, `Evidence`, `Workspace`) rather than five simultaneous panes.
- **Full dual-mode navigation:** SGR mouse (`1000`/`1002`/`1003`/`1006` hover,
  click-to-expand, clickable approvals, hover-aware scrolling, resizable
  divider, OSC 8 links, OSC 52 copy, `Shift+Drag` native selection) paired with
  complete keyboard shortcuts and a fuzzy `/` (`Ctrl+K`) command palette.
- **Three-tier custom glyph system** (Nerd Font / Unicode Precision / ASCII)
  with exact grapheme-width calculation in `laccolith-sys`.
- **`tree-sitter` syntax highlighting + word-level inline diffs** and OSC 11
  adaptive light/dark themes (`obsidian`, `chalk`, `native` ANSI-16, `NO_COLOR`).

See [tui-design.md](tui-design.md) for the complete specification.

## ADR-016 — Cooperative locking and evidence limits during qualification

**Decision**

Direct file tools acquire a nonblocking exclusive advisory lock on a fresh
descriptor for the pinned workspace directory. The lock covers the basis
check, write and receipt or rollback. Contention and unsupported locking
refuse the mutation. Creation installs a fully written file only when the
destination is absent. Publication requires a patch identical to the one
presented for approval.

The current CLI records arbitrary commands at the observed level and its
built-in Dune test profile at most at the validated level. A changed manifest
invalidates a result. A partial scan prevents a passing receipt from satisfying
the check. Missing usage or pricing stays unknown.

**Consequences**

Cooperating writers serialize within the same root. Publication locks the base
and checkout, rechecks the approved patch, revision, staged paths and target
preimages, and checks the installed postimages. Locks do not constrain arbitrary
commands or other editors. A process crash can expose mixed target images. A
journaled plan and child-retained base lock let recovery inspect exact before
and after states without reapplying. Conflicts remain pending and the checkout
stays available for inspection. Publication never authorizes deleting the
checkout. Exact edit preimages live in private recovery storage separate from
redacted CAS. Releasing database rows does not promise secure disk erasure. See
the [gate audit](../roadmap/implementation-audit.md).

## ADR-017 — One development format per authority boundary

**Decision**

Use the current registry, trust and mutation formats directly. Do not add a
second decoder or a feature flag to keep a pre-release path alive. Preserve
version tags to **reject** unsupported inputs, not to infer missing authority.
This is separate from supporting real upstream API dialects or the native ABI.

- Use the first named entry in `registry_version = 1` as the default. The
  CLI passes typed route records to the host. Registry updates lock the
  directory and atomically replace the file; rotation checks the prior route.
  Removal requires a name. No route means unconfigured, even with ambient keys.
- Trust requires both the current policy digest and a fresh grant nonce.
  Direct recovery needs a typed operation, workspace and session scopes, and
  the original mode for existing files. A transaction receipt must match its
  structured intent. An ID prefix or unscoped record supplies no authority.
- Commit edit receipts with their settlement or roll back the SQLite batch.
  A file receipt alone cannot settle the enclosing model call. Unresolved
  admissions block automatic continuation; never infer ownership of an
  interrupted create from equal bytes.

**Consequences**

Unsupported configuration is not rewritten. Recreate development configuration
explicitly and grant trust again. Preserve unresolved journals for inspection;
do not discard or migrate them silently. Establish an upgrade policy before
promising a stable release format.

## ADR-018 — Reuse a scoped decision, never a proposal

**Decision**

Every write or process call still needs a freshly prepared, five-minute,
single-use proposal. `Always` is a live host rule installed after success.
Bind it to workspace identity, session, trust epoch, route name, endpoint and
model. It expires one hour after the original choice; reuse does not extend it.

- Eligible commands require exact parsed argv, pipe/PTY mode, resolved
  executable path and file digest. Project scripts and dependencies can still
  change. Interpreters, compound shell syntax and unrecognized commands do not
  get repeat approval.
- An eligible create/edit permits further edits to that path only when the
  new basis equals the last installed digest. Policy files, deletes, moves,
  publication and discard are never repeatable. A move invalidates both paths.
- Clear on `/revoke`, context switches, fork, undo, rewind or `!cmd`. Journal
  the choice and reuse link for inspection, never as restart authority.

**Consequences**

TUI and JSON review use the same decision path. Headless execution does not
read approvals from arbitrary stdin. Retain explicit consent for billable probes
and live reexecution; workspace trust authorizes disclosure and file access,
and a fresh single-use proposal authorizes a specific mutation. These govern
different operations.

## ADR-019 — Record unknown effects and make publication observable

**Decision**

Journal typed process admission, argv fingerprint, session/workspace scope,
mode and limits before execution. Retain terminal exit, timeout, truncation and
process-group cleanup. If the host stops before a terminal record, keep the
effect pending. An explicit unknown-outcome acknowledgement cancels its old
continuation, clears its future provider context, and never retries the command
or request.

Persist the reviewed publication plan before installing a patch, including its
base revision, checkout identity and every target's exact digest/mode preimage
and postimage. Hold cooperative locks for the base and checkout, and retain the
base lock in the installer child. After restart, compare both trees under lock.
Settle only exact all-before or all-after images; keep mixed, conflicting or
unowned states pending for inspection without reapplying or removing the
checkout.

**Consequences**

A local verification bundle can establish consistency of stored scope, outcome
and artifacts, not cryptographic authenticity or remote provider completion.
Built-in Dune validation has an enforced Linux read-only source boundary and
separate scratch output. Local and arbitrary commands remain observations.
Private exact recovery images stay outside redacted CAS; retention does not
promise secure erasure of old database pages, backups or storage blocks. See
the [implementation audit](../roadmap/implementation-audit.md).

## ADR-020 — First-launch workspace trust and model catalog limits

Starting the CLI in a workspace with no prior decision pins the current policy
and creates a revocable workspace trust epoch. Opening a raw session, reading
status, or changing provider settings does not admit workspace tools. Explicit
revocation persists across launches. An existing stale grant is not renewed
automatically. TUI regrant presents the workspace and current policy digest for
approval; writes and commands still require their separate review.

The selected route’s catalog provides optional model limits and capabilities.
Catalog IDs are opaque; only Gemini resource names lose the `models/` prefix.
A separate input ceiling is not a combined window. Reserve output only against
a combined window, then apply 10% estimation headroom to the tighter known
input bound. The reservation is at most half the window. For Anthropic it
matches the explicit `max_tokens` sent, capped at 4,096 and any lower reported
output limit. Other dialects retain their own output defaults. Unreported
limits remain unknown; a separate local request byte limit still applies.
Catalog claims are not model qualification, and prices are not measured costs.

Rejecting a tool batch from a model that declares tools unsupported does not
undo receipt of the completed provider response. Journal its settlement and
usage with the refusal, without admitting any tool effect. Interrupted
responses still follow the unknown-outcome policy in ADR-019.

## ADR-021 — Bind transaction review to ordered file images

A multi-file edit requires a fresh one-use decision. Compute two independent
digests over the full resolved images. Each input is compact UTF-8 JSON of
the form `["transaction-images-v1", side, rows]`. The side is `preimage` or
`postimage`. Each row contains the zero-based index, relative path, ordinary
permission bits as an integer and the corresponding full-file digest in
lowercase hex. Preserve request order. Use the host's BLAKE2b-256 content
digest for the file bytes and for each encoded manifest.

The proposal binds both roots along with the request and existing approval
scope. Under the workspace lock, resolve every lease and patch again and
recompute both roots before writing intent rows or recovery images. A mode
change alone invalidates review. For a reviewed operation, the preflight
event records the approval digest and both roots in the same batch as the
ordered intents. These fields allow inspection and confer no restart authority.
Per-file replacement and reverse rollback retain their immediate checks.
Readers can observe intermediate states between file replacements.

## ADR-022 — Qualify sandboxed observations separately from validation

Use a system-installed wrapper only after its generated policy passes tests
in a disposable workspace. Require a readable workspace file, an inaccessible
sibling, denied read-only writes, a successful writable file and a blocked
loopback connection with a working positive control. A missing prerequisite,
an ambiguous result or incomplete cleanup leaves the backend unavailable.
Verify the caller's selected backend against the detected backend.

A sandboxed arbitrary command produces an observation. The built-in Dune
profile additionally needs a read-only source mount, separate scratch space
and a controlled environment. Seatbelt cannot provide that profile here.

An unconfirmed cleanup during qualification, a Dune probe, checker execution
or staging produces an `Uncertain` verification receipt with
`cleanup_observed=false`. This takes precedence over cancellation or a failed
probe. Record the timeout flag independently so replay can distinguish a
timeout from missing cleanup evidence. Either prevents a successful claim.

## ADR-023 — Per-operation deadlines and explicit model cancellation

Keep the step index for attempt identity and replay. Remove the eight-step
cutoff and impose no overall turn timer. The host chooses a deadline for each
model request (300,000 ms) and each shell command (600,000 ms). CLI flags
override environment values. The host validates both before dispatch and
includes the command deadline in the approval preview and process admission.
Neither project instructions nor tool arguments can change these limits.
Existing context, request size and authorization checks apply at every step.

Poll for cancellation while waiting for a response, including before the
first byte. HTTP uses libcurl's progress callback and a bounded socket poll. The supervised provider
uses the optional parent-side poll in process ABI v4, which retains the v3
entry point. Require observed process cleanup before accepting a local stop.

An explicit user stop of an admitted request abandons that attempt locally.
Atomically record `Turn_stopped Cancelled`, `attempt_cancelled_local.v1` with
its ID, any observed usage and the turn outcome. Release only that attempt.
This neither confirms remote cancellation nor rules out charges. Discard
partial tool calls and exclude the entire cancelled turn from subsequent
provider requests while retaining local history, receipts and disclosure
boundaries. Earlier effects remain in force. Reexecution refuses a cancelled
latest prompt. No automatic retry occurs.

This narrows ADR-019 and ADR-020 only for explicit local cancellation.
Timeouts, unexpected disconnects, crashes after admission, unconfirmed bridge
cleanup and old ambiguous records retain the unknown-outcome recovery path.

## ADR-024 — Pinned progress and read-only command inspection

Supersede the earlier hover, automatic drawer and inline expansion targets.
Use SGR click and wheel reports only. Render after input, size changes and
host updates. Keep the conversation independent of a bounded command list,
the selected result, the plan and the journal. Approval review takes priority.
Navigation during provider waits cannot submit a prompt or approve a tool.

Use complete Markdown checklist snapshots from settled assistant replies.
The interactive system prompt describes the four states. The same projection
applies on resume, rewind and workspace switches. A checklist changes neither
host run state nor evidence. No planning tool or new authority is required.

Keep live display data separate from provider and journal payloads. Only a
successful mutation carries the signed lines from its admitted proposal.
Use the captured read and redacted process streams within the existing host
limits. Escape controls before styling. Recorded tool exchanges support a
reduced history after replay without storing extra workspace contents,
reconstructing diffs from proposals or rerunning commands.

## ADR-025 — Session plans and retained observations

Supersede ADR-024's checklist-only projection and live-only result storage.
Keep Markdown as an advisory fallback. The pure core plan reducer owns
revision, identity, order, transitions and the review flag. Reapply canonical
`plan_change.v1` entries on resume and refuse malformed, unknown or stale
changes. Record a model update in the same transaction as its run event
and tool exchange. The session owner alone can apply the tool. Only explicit
user input may change review mode. The execution gate runs before proposal
preparation and approval reuse and also covers TUI execution shortcuts.

Keep titles in budgeted user context, scoped to the workspace, trust epoch
and provider destination. Suppress automated changes and disclosure after
a context reset or removal of the turn that supplied a plan update. Keep the
local plan and task links through conversation rewind. Clearing a plan
leaves old IDs retired. Completing the active task is explicit; the reducer
may promote the first pending task only after that completion, and never
infers completion from a tool result. Task status carries no authority or
evidence.

Record `observation.v1` metadata with an immutable ID, optional active task
ID and digest. Commit model observations with their settlements and checks
with their receipt bundles. Store redacted typed bodies in a separate
content-addressed cache under the existing SQLite writer. Bound observation
pins by count and distinct bodies by encoded bytes, retaining newest first.
Forks share historical pins. Pruning cannot release evidence or private undo
images. Check the pin, byte count and digest on read. Missing bodies remain
unavailable. Use legacy model results only for exchanges without observation
references. Preserve the difference between historical receipt consistency
and a fresh check of the current workspace.

## ADR-026 — Durable repository intelligence, derived codemaps, and governed memory

**Decision**

Implement repository intelligence as a durable, generation-based layer owned by
`laccolith-index` and persisted through separate namespaces in
`laccolith-store`. Keep the index model, graph resolution, producer contracts,
codemap projection, and retrieval logic pure in OCaml. Keep filesystem access,
trust, watcher lifecycle, and mutation invalidation in `laccolith-host`. Keep
parser and OS bridges in `laccolith-sys` behind its narrow C ABI.

An index generation is keyed by workspace identity, repository revision when
available, ignore-policy digest, producer identities, and input content
digests. It stores file metadata, structural facts, graph relations, producer
receipts, coverage, unresolved closure, and status. Status is explicit:
`fresh`, `partial`, `stale`, or `invalid`. Incremental generations may reuse
facts only when their input digests and producer identities still match a
fresh-build comparison.

A codemap is a derived projection over index facts. It has no independent
truth source and carries source paths/ranges, content digests, producer
identity, and generation dependencies for each item. Retrieval returns bounded
ranked results with generation, source links, coverage, unresolved closure,
freshness, truncation, and unavailable producer information. Query caches are
scoped to workspace, generation, query, producer set, and disclosure scope.

The context compiler may inject a bounded codemap summary and task-specific
retrieval results into the volatile suffix while keeping the immutable prompt
prefix stable. Retrieval results are contextual observations only. They never
mint capabilities, approvals, receipts, or verification authority. The host
must perform a current read and basis check before a mutation or verification
claim relies on a file.

Governed memory is a separate projection for project and user learning. Memory
records have source references, dependency and generation hashes, privacy
scope, expiry, correction, supersession, contradiction, deletion, and
promotion provenance. The extraction outbox is redacted, deduplicated,
idempotent, explicitly promoted, and quarantineable. Forgotten, stale,
injected, contradicted, expired, or unavailable memory cannot reappear through
index projections, codemap summaries, retrieval caches, retries, or replay.

**Drivers**

- Agents need reusable repository structure without treating an old summary as
  current truth.
- Graph facts require producer identity, coverage, and unresolved closure to
  prevent partial parsers from creating false dependency claims.
- Prompt-cache prefix stability requires repository retrieval to be a bounded
  volatile context input rather than a continually rewritten system prefix.
- Session/effect storage, repository facts, and cross-session learning have
  different retention, freshness, privacy, and deletion semantics.
- The existing redacted observation CAS cannot serve as the exact source
  identity for repository indexing because redaction changes persisted bytes.

**Consequences**

- Phase 7 includes durable schema, generation lifecycle, incremental updates,
  producer receipts, codemap projections, retrieval, user inspection controls,
  and context integration as one qualified repository-intelligence feature.
- Stale and partial results remain useful for investigation but are visibly
  marked and cannot satisfy verification or authority requirements.
- Index and memory writes share the store's single-writer runtime while their
  schemas, reducers, retention, and deletion controls remain independent.
- Missing grammars, language servers, watcher events, and source bodies produce
  explicit unavailable or incomplete states rather than fabricated coverage.
- A repository index is an intelligence and context service. The host remains
  the only authority for current file reads, mutations, process execution, and
  verified claims.

**Follow-ups**

- Define the versioned index and retrieval types in `laccolith-core` or a
  dependency-free `laccolith-index` model module.
- Add SQLite migrations for generation, file, symbol, relation, producer,
  codemap, retrieval-cache, memory, and extraction-outbox records.
- Add `index status`, `index refresh`, `codemap`, symbol/reference, and
  dependency-neighborhood inspection surfaces with stable headless events.
- Add positive, planted-negative, unavailable, stale, overflow, deletion, and
  fresh-rebuild comparison fixtures before treating Phase 7 or Phase 9 as
  accepted.

## ADR-027 — Check the native boundary and preserve uncertain durability

**Decision**

The current build uses ABI v5. Dune translates the C header and Zig compares
the version, structure sizes, alignment, named field offsets and error values
at compile time. The C bridge still checks the linked ABI at runtime. Zig owns
descriptor-relative operations and process supervision. C supplies the OCaml
bridge, terminal writes and bindings to **system** libcurl
and SQLite. This qualifies the current scope of ADR-009. Vendoring libraries,
a Zig cell buffer and additional platform backends remain separate decisions.

Before publishing a SQLite connection, OCaml sets and reads back a 5,000 ms
busy timeout, FULL synchronization, foreign keys and secure deletion. A file
database requires WAL. A memory database uses MEMORY and a temporary database
allows MEMORY or DELETE. An open, configuration or readback failure closes the
connection. C checks parameter counts, binds and statement completion. The
store's dedicated writer signals readiness only after schema initialization.
If it cannot initialize, the CLI reports `storage_unavailable` and exits 6.

Zig distinguishes a failed installation, an applied change and a visible
change with unconfirmed directory sync. A failed file flush prevents rename
and removes the temporary file. Ensure every ancestor is synced during a
creation walk, including a retry after a failed directory flush. After a
move, confirm both parents. An uncertain outcome invalidates older leases
and records `durability_uncertain.v1` while retaining the admission and
private recovery image. This diagnostic grants no authority.

Recovery checks the workspace and session, observes the names and flushes
the affected directories before recording an installed or undone result.
Retryable flush failures leave the operation pending. A transaction can
settle a complete postimage set or compensate a valid installed prefix.
Recorded rollback intent prevents a later commit. Matching bytes alone never
establish ownership of an interrupted no-replace creation.

**Checks**

`test/native_abi.sh` tests incompatible versions, equal-size field swaps,
renumbered errors and the Zig fault paths. The Linux mutation test alone
wraps `fsync` at link time. It exercises the real host, store and restart
paths. The SQLite fixture includes a competing writer and an in-memory
database that accepts the WAL request while retaining MEMORY mode.

## ADR-028 — Carry tool types and read authority through the host

**Decision**

One declarative registry describes nested task and edit objects, validates
fields and bounds and returns typed lists. The host translates the JSON tree
once at the argument boundary. Its dispatch GADT couples read execution to
an observation and preparation to a fallible proposal. Only the host can
construct a proposal. Approval remains an explicit user or live grant decision.

A generative OCaml module distinguishes whole snapshots and line slices.
Only a whole read can supply a whole-file edit lease. A slice covering every
line is still a slice. The host binds the original session as well as the
workspace, generation, path and digest. Revocation or successful member
preflight consumes the shared observation for all aliases. A failed later
member requires fresh reads on retry.

Reviewed and approved transactions have distinct phantom stages. The review
challenge binds the ordered file images, scope, generation and a fresh ID.
The host confirms it inside the approval callback. Both stages and the
proposal are single-use. Under the workspace lock admission rechecks
contents, permission bits and the reviewed manifests. The unstaged batch
runner is confined to the explicit fault-test interface.

The pure core keeps `step` and supplies `checked_step` to live execution and
replay. Invalid phases, batches, calls and pending effects have explicit
errors. Typed journal records distinguish malformed data, unsupported versions
and contradictory ordering. A settled checkpoint retains closed IDs so a
duplicate in a later suffix cannot reopen a grant. Archived arguments must be
a valid JSON object. Recovered successful edits require matching stored
receipts. Replay never executes a command.

## ADR-029 — Scope blocking work to the owning request or session

**Decision**

Keep reducers and durable continuation state in OCaml data. Use Eio switches
for session jobs, provider requests and supervised commands. Verification
runs on a separate domain. Metadata requests, provider transports and command
waits use blocking workers. The session owner alone consumes UI input,
presents approvals, advances the run and records results in order.

A provider worker delivers ordered events through a bounded queue of 32.
Backpressure waits on the worker thread. No C callback suspends an Eio fiber.
The owner polls input during a silent wait and discards late text, tool calls
and completion after a stop. Observed token accounting and uncertain cleanup
survive the handoff. Shutdown wakes blocked producers and joins workers before
releasing the terminal and session. The native curl loop polls at most 50 ms
between cancellation checks during socket waits.

ADR-023 governs model cancellation. A local command cancellation records
`process_cancelled.v1` with the exit and cleanup observations. A confirmed
stop ends the current model turn without a continuation. Live dispatch and
recovery share one checked settlement and stop batch, including after a crash
between the native observation and the outer settlement. Prior side effects
can remain. Unconfirmed cleanup stays pending under the process protocol.
A cancelled catalog lookup can be retried without sending a completion.

## ADR-030 — Pair wire dialects and version derived observations

**Decision**

Select a first-class provider adapter for each configured dialect. It owns
URL construction, body encoding, headers and the matching stream decoder.
Bedrock uses the signed ConverseStream operation and Amazon EventStream.
Check frame lengths, both CRCs, headers, block indexes, stop reason and final
metadata before accepting a result. A malformed or truncated reply cannot
authorize a tool. SSE uses immutable fragments and joins once per line.

OCaml implements both layout and row comparison. The TUI emits changed rows
only when each row fits and closes its styles and links. Resize, an unsupported
frame or a failed write invalidates the cache. Querying dimensions is separate
from PTY capability discovery. Preview coalescing retains the undisclosed word
and redacts the complete visible prefix.

For `.ml` and `.mli`, the outline producer uses the linked compiler's Parsetree.
It records its own version, compiler version, physical line ranges and source
digest. A parse failure or unsupported language selects a labelled partial
heuristic. These are syntax observations. Type resolution, indexing whole
repositories and the durable generations of ADR-026 remain separate work.

## ADR-031 — Separate continuous validation from versioned releases

**Decision**

Pushes and pull requests run development checks. A manual dispatch chooses
the source ref, release version and delivery mode. Both workflows reuse the
same native build and package checks. Only a requested draft or publication
enables the repository write job. An artifacts-only run creates no tag.

Build natively on x86-64 and ARM64 Linux and macOS. Use baseline Zig CPU
features. Check the executable header, actual host and compiled version
before and after validation. Keep Ubuntu 24.04 as the Linux package build
baseline. Newer rolling systems can require a newer glibc than other targets
provide. Build independently on Arch in CI and exercise the Ubuntu archives
on Arch, Debian and Fedora, using each distribution's system libraries.
The macOS compiler omits its optional Homebrew zstd dependency.

Exercise the x86-64 Linux archive on a Windows runner inside WSL2. ADR-032
adds a separate native Windows x86-64 archive and an end-to-end gate.

**Evidence**

Archive the exact executable covered by the fixture evidence. Require all
five package targets, a common source digest and revision, matching release
versions, correct binary formats and valid checksums before delivery.
Retain per-job logs and source manifests independently of release files.
See [CI and release operations](../ci-and-releases.md).

## ADR-032 — Install per user and validate native Windows and Mac packages

Ship a Windows x64 ZIP with the CLI and its pinned runtime DLLs. Keep the
Win32 filesystem, process and ConPTY adapters inside `laccolith-sys`.
Continue to ship Linux for WSL2. The Windows ARM64 ABI check gives no
assurance of a usable ARM64 CLI. Keep state and configuration directories
user-owned with a DACL restricted to that user and LocalSystem. On elevated
Windows, a regular state file can have the token's default Administrators
owner. Apply the same DACL, reparse-point and single-link checks to it.

Sign the staged Mac executable ad hoc before recording its digest. Qualify
each CPU on its native runner and keep the package bytes tied to that binary.
Ad hoc signing establishes no publisher identity or Apple notarization.

Publish shell and PowerShell installers alongside the five archives and
checksum manifest. Install at user scope and validate the chosen archive and
compiled version before replacing an existing managed installation. Keep
workspaces and credentials out of the installation and package fixtures.

## ADR-033 — Select providers per session and validate Responses completion

Changing the active route is a local instruction. Keep the stored default
and registry unchanged. Load the new provider's catalog separately, and
scope replay and approval reuse to the matching disclosure boundary from
the existing session policy. A switch during an active request waits for
that request to finish or be cancelled.

For OpenAI Responses, allow a single generic `[DONE]` marker after a validated
`response.completed` event. A marker alone cannot establish completion. Refuse
duplicate markers, trailing data, truncated frames and inconsistent tool
arguments before granting any tool authority. Loopback tests qualify this
framing behavior. Live service availability is a separate observation.

## ADR-034 — Distinguish model estimates from route claims

Amend ADR-020 for gateways that list model IDs without context limits.
When neither an input ceiling nor a combined window is reported, match
the returned ID against a bundled reference generated from models.dev.
Include explicit gateway aliases. Never infer an arbitrary deployment from
a substring, add models to the catalog, or rewrite the ID sent on the wire.
Missing or invalid catalogs retain their existing unavailable behavior.

Label estimates in the picker, HUD, CLI and headless metadata. Use them to
reserve local context space. Keep the original provider record for request
encoding, pricing and tool decisions. Lookup requires no additional network
destination, credentials, or access to another client's configuration.
Availability remains a separate generation check for the selected model.

## ADR-035 — Ignore one text trailer on completed Chat replies

Some Chat Completions gateways append a text chunk after the stop reason
and `[DONE]`. On a text-only turn, discard one such chunk with a single
index-zero content delta. Keep it out of the transcript and usage. Reject
extra markers, partial frames, error events and other trailing data. A turn
with any tool calls retains strict terminal validation. Responses framing
continues to follow ADR-033.

## ADR-036 — Gate main and stage releases from validated builds

Use one required CI check on pull requests into `main`. Require a successful
result from each group even if a dependency was cancelled or skipped. Keep
native architecture checks and executable installer tests in the workflow.
On Windows, wait for the process handles of observed job members and confirm
job accounting has reached zero before reporting cleanup. An observation
failure leaves cleanup unconfirmed.

Allow artifact rehearsals on a selected ref. Reserve GitHub release delivery
for a successful push build of that exact main commit. Rebuild under the
release profile and verify all five archives against one source digest.
Bind the write job to the assembly's immutable artifact ID and manifest
digest. Verify the staged draft's uploaded bytes before publishing. Keep
manual dispatch, explicit publication and read-only build jobs.

## ADR-037 — Compose task supervision and admit bounded work

**Decision — 2026-12-28; target contract, implementation gates open**

Adopt [orchestration.md](orchestration.md) as the canonical orchestration
contract. It extends ADR-005/010/014/029 with task supervision, explicit
conflict scheduling, shared resource admission, failure propagation and native
worker behavior. It does not mark concurrent tool dispatch, subagents or a
hierarchical budget ledger as implemented.

- Compose small pure task and supervisor reducers in `laccolith-core` over the
  same versioned command/event algebra. Roles and context policies live in
  `laccolith-agents`; they cannot add private schedulers or admission paths.
  One session owner orders parent/child events in a common authoritative store.
  Admission, report acceptance, cleanup, settlement and join are separate
  transitions. Scope worker messages by task, attempt and owner generation.
- Distinguish task ownership from dependency readiness. Begin with required-child
  joins and explicit optional-child outcomes. Expected child failures are typed
  results; fail-fast cancellation requires a captured policy and still drains
  and accounts for siblings. Missing reports never justify automatic respawn.
- Define parallelism through workspace access sets. Independent bounded reads
  may overlap; direct reads versus writes serialize. Mutations, publication and
  arbitrary shell commands require exclusive access. Parallel edits use
  separate managed worktrees. Journal completion order separately from the
  provider's original call/result order. Shared read locking is additional work.
- Use one process-wide host resource governor for bounded provider, process,
  worker and CPU capacity, with fair bounded queues and interactive service
  capacity. Waiting for approval holds no execution permit or workspace lock.
  There is no new fixed turn step count or overall timer.
- Keep durable allowances separate from temporary permits. Child budgets are
  suballocations of parent budgets. Commit reservation and admission together;
  settle usage once per attempt with its receipts and result. Retain unresolved
  liability after ambiguous outcomes or abandoned continuations. Qualify hard
  token/spend bounds; estimates cannot establish a hard guarantee.
- Place blocking native filesystem operations in bounded workers alongside
  provider/process waits. Preserve workspace locks, approved inputs and owner-only
  settlement. Retain the dedicated SQLite writer and use a shared executor for
  measured CPU work. C remains an appropriate binding and platform language;
  no additional Zig hop or language ratio is required.
- Extend native ABI layout checks with per-operation contracts for blocking,
  thread ownership, buffers/allocators, GC roots/runtime locks, callbacks,
  cancellation, partial effects and failure containment. Runtime-lock release
  alone is insufficient for Eio scheduling. Fatal native failures rely on the
  journal's existing uncertain-outcome recovery protocol.

**Consequences and qualification**

Phases 0/2 close native behavioral and slow-I/O gaps before broader
responsiveness claims. Phases 1/2/3 qualify conflict scheduling, shared admission
and accounting before concurrent batches. Phase 8 depends on those foundations
and adds lifecycle, join, parent-death and report-provenance gates. Current
sequential dispatch remains available until its replacement is qualified.

Require the orchestration scenario matrix, deterministic event-order and
replay checks, crash boundaries and independent native fault cases. Each gate
needs a positive case, a planted negative and an honest unavailable result.
Adding this ADR or a schema does not satisfy a gate.

## ADR-038 — Qualify the OCaml 5.5.2 baseline

**Decision, 2026-12-29.** Use the previously pinned OCaml 5.5.2 compiler as
both the package minimum and the development and release control. Keep Dune
3.25.0, Eio 1.7, Angstrom 0.16.1, Csexp 1.6.0, Yojson 3.0.0 and Zig 0.17.1
in the qualification set. QCheck Core 0.91 is a test dependency. The earlier
5.3 minimum could not resolve the selected Eio release. A separate matcher
would have left the package claim inaccurate.

`Substring` uses the standard library's non-overlapping `String.find_all` and
`String.includes`. Patch resolution still rejects an empty target. The search
fixture compares against the previous behavior and checks cumulative allocation
on increasing inputs. Keep the measured cases and results in the
[remediation ledger](../roadmap/phase-6-remediation.md#measurements).

## ADR-039 — Version the native observations as ABI v6

**Decision, 2026-12-29.** Require the same ABI version in the header, compiled
library, OCaml bridge, installer and release manifest. The v6 entry points add
created-mode observation and process metadata. Retain v3/v4 process wrappers
for callers that use the earlier result layout. Mixing different library and
bridge versions is unsupported. Check signatures, callback convention, field
types, offsets, widths, alignment and numeric outcomes at compile time. Check
the scalar version before reading capabilities.

Zig distinguishes an error before installation from a visible change with
unconfirmed synchronization. A whole-file observation requires the expected
length and matching descriptor and directory-entry metadata. A mode-bearing
POSIX observation refuses special bits outside the supported rwx contract.
Creation records the installed descriptor's actual mode after umask. Undo
requires a proven creation and matching mode and contents. A legacy creation
without that proof stays ineligible for automatic compensation.

On POSIX, start the execution deadline before spawning and retain a separate,
bounded cleanup allowance. A close-on-exec report pipe distinguishes child
setup, executable lookup and exec failures from a real program exit. A clock
failure before spawn refuses launch. A failure while waiting ends observation
and triggers cleanup without assigning a successful exit. Confirm cleanup only
when the leader was reaped and the group probe establishes absence. Reap
adopted descendants only within that group. A permission error or unobserved
reap leaves cleanup uncertain. An OS call already in progress can overrun a
userspace deadline. See the [native ownership table](orchestration.md#native-operations-in-abi-v6).

On Linux, the outer exec only establishes that Bubblewrap started. Embed a
small [exec relay](../../sys/exec_relay.c) in the CLI and stage it read-only.
The relay marks its borrowed report pipe close-on-exec before calling the
checker directly. It reports an absent program separately from an existing
program with a missing interpreter. Neither stderr nor an exit of 126 or
127 determines launch. The host binds the relay identity to the scope.
The private OCaml bridge reuses the v6 descriptor slot exclusively for the
report pipe or an installer lock. The exported ABI and layouts stay fixed.

## ADR-040 — Admit verification through the owning session

**Decision, 2026-12-29.** CLI and TUI use `Verification_job`. A GADT separates
single and paired requests. An abstract attempt moves from requested to
admitted, executing and settled. Each advance consumes the live token. Check
the owner generation and the persisted session, including its review flag,
unresolved effects and last sequence, before admitting. The pure `Plan.permits`
policy allows inspection during review and pauses mutation, execution,
verification and reexecution. Accepting a plan does not grant tool authority.

Commit `verification_admitted.v1` before the checker or sandbox probes. Bind
workspace, source, session, requested argv digest, postimage, paths, side,
comparison, timeout and sandbox requirement. Each side has a fresh receipt.
Atomically write the redacted streams, `verification_receipt.v2`, execution,
bundle and settlement. A crash or storage failure can leave an open admission.
An explicit acknowledgement records an unknown outcome. Replay and recovery
never retry it. A candidate that was never started has no receipt. A comparison
row binds both available results in order and any revocation from the final
source recheck. Offline inspection recomputes the verdict and leaves missing
or contradictory pairs incomplete.

## ADR-041 — Bind validation to an image, a purpose and an action set

**Decision, 2026-12-29.** Only exact built-in Dune profiles can request
validation. On qualified Linux hosts, build a finite checked image, verify
its contents again while copying, mount the image and staged source read-only,
use private writable scratch and clear the ambient environment. Record the
checker, wrapper, dependency targets, invocation, limits, environment and
manifest in `laccolith.check-scope.v4`. Refuse unavailable runtime identity.
Replay checks target uniqueness, declared dependency links and the same
`Dune_profile` invocation without resolving current host tools. This provides
consistency of local evidence. It cannot attest a mutable database or host.

A claim names a purpose, producer, scope, postimage and obligations. Select
matching receipt identities before checking conflicts and revocations. A
review cannot satisfy validation. Legacy unbound rows are readable but supply
no support. An arbitrary program, even `dune runtest` supplied as a command,
produces a command observation. Comparison reports preserve that distinction.

For `test`, independently enumerate supported static Dune actions before
execution and match the process-finish trace after a forced run, including
multiplicity, directory, program and argument identity. Require a nonempty
selection, complete execution, consistent pass counts and equivalent cases
on both sides. Empty, unknown, unsupported, missing and partial results cannot
establish preservation or improvement. The unit is a Dune action process.
The adapter makes no claim about assertions inside it. Direct file
dependencies are supported. An indirect alias, named group or dynamic
dependency can add unseen actions, so these forms leave the selection
unknown. A build, compile, format or lint result applies only to its
declared target.

## ADR-042 — Confirm writer transactions and bound native work

**Decision, 2026-12-29.** The single writer for each open store owns its SQLite
connection. C binds text, BLOB, int64, real and NULL distinctly. Use transient
copies and clear bindings on statement reuse. Reuse is scoped to contiguous
identical statements within a transaction. Do not reorder events or retain a
statement across jobs. Private undo bytes remain BLOBs outside the public CAS.

A successful SQLite step alone cannot prove that a row was inserted. Read back
the session root and exact journal suffix in the transaction. Compare display
rows after redaction and refuse lossy authority records. Check referenced
artifacts, recovery pins, receipt and undo projections and inspection pins.
Failure rolls back the batch. A failed settlement leaves prior admissions
available for reconciliation. Surface storage failure without arbitrary driver
or trigger text. Cancellation cannot detach an accepted store submission.

The CLI shares four permits for blocking system threads. Join a submitted
operation before releasing its inputs or workspace lock. Discard cancelled
reads before issuing capabilities. Preserve mutation observations for owner
settlement. The TUI lazily starts a single reusable CPU domain for verification
work. Its lifetime encloses submitted jobs. Standalone checks use a joined
blocking worker. Neither arrangement authorizes concurrent tool batches.

## ADR-043 — Budget the encoded request and pin applicable instructions

**Decision, 2026-12-29.** Measure the exact encoded body for each model step.
The local estimate is the byte count divided by four, rounded up. Use the
tighter input limit after reserving output on a combined window, apply 10%
headroom and enforce the independent 8 MiB body cap. Drop only whole earlier
turns. If the current turn cannot fit, refuse generation. Fingerprint the
selected dialect, stable system text and actual tool declarations. Keep
volatile metadata outside that fingerprint and out of prior user messages.

Pin and load from the same bounded, no-follow policy snapshot. Nested
`AGENTS.md` and `CLAUDE.md` apply in ancestor order for explicit attachments
and typed path-bearing calls. A proposal targeting unseen instructions is
returned for reconsideration before approval. Content from tools cannot add
instructions. A changed policy invalidates prior trust. Retain the instruction
digest and explain a change on resume without disclosing the old contents.

## ADR-044 — Separate transport observations from declared capabilities

**Decision, 2026-12-29.** One first-class adapter binds discovery, URL, auth,
encoding and decoding. Reject dialect and endpoint type mismatches during
registration. HTTP probes require a JSON media type. Generation checks the
selected stream media type before forwarding bytes. Copy libcurl metadata
before handle cleanup. Report the negotiated HTTP version separately from
route capabilities. A supervised executable has no implicit HTTP catalog.
Ordinary probes perform no generation. A billable probe needs an explicit
request and a usable model.

Qualify the LM Studio REST v1 fixture separately from Chat Completions. Send
single-message text with `store=false`, suppress reasoning, and wait for
`chat.end` with matching aggregate output and accounting. Reject server tool
events as unsupported. Do not silently substitute a compatibility dialect,
forward client tools or infer remote retention from the request.

## ADR-045 — Report observations without inventing completeness

**Decision, 2026-12-29.** Separate native bytes discarded while draining from
redacted preview bytes omitted. Capture faults can leave additional loss
unknown. Clip valid UTF-8 at a character boundary. A missing or corrupt spill
or expired inspection body stays unavailable. Inspection never recovers raw
argv or reruns a process. Incremental headless output delays uncertain text
for redaction and emits one terminal event for each turn or verification
outcome. Report session phase independently of the current advisory lock.

Discovery applies a bounded subset of Git-style patterns and nested ignore
rules. Refuse unsupported globs and mark unknown subtrees partial. Strict
verification discovery remains separate. Transaction schemas describe ordered
preflight, individually visible installs and conditional rollback. An external
reader may observe a prefix of the transaction, and conflicts during rollback
remain visible to recovery.

## ADR-046 — Session discovery and independent databases

**Decision**

Amend ADR-026's storage layout. Keep one host-owned SQLite writer on the
dedicated Eio domain and give each data set a separate lifecycle. This is a
[planned change](../roadmap/production-workplan.md#before-phase-7).

| Target under private user state | Responsibility |
|---|---|
| `sessions.db` | Rebuildable directory of session IDs, workspace identities and locations, redacted titles, activity times, route/model labels and status hints |
| `<workspace-id>/journal.db` | Authoritative session events, tool exchanges, plans, approvals, evidence, recovery and undo records |
| `<workspace-id>/artifacts/` | Bounded, content-addressed retained output with journal references and separate protection for required recovery material |
| `<workspace-id>/index.db` | Disposable source-derived generations, symbols, relations, codemaps and retrieval caches |
| `<workspace-id>/memory.db` | Governed project knowledge with provenance, expiry and deletion controls |
| `user-memory.db` | Separately governed user preferences and learning across projects |

Preserve existing workspace directory names and journal locations. Commit
session activity and explicit titles to the journal first. Refresh the directory
idempotently from committed records. A crash between writes can leave a stale
listing. Reconcile it on restart without requiring a transaction across files.
Keep local listing and explicit local resume available during directory repair.

**Why**

Users need to find work from any directory. Only the owning workspace can
authorize execution. Indexing session transcripts or tool captures duplicates
potentially sensitive content and makes repository facts depend on what a
previous agent happened to read.

**Consequences**

- Treat directory entries as hints. Store no transcript, raw tool payload,
  credential or grant in the directory. Validate the original workspace and
  journal and acquire exclusive session ownership before resuming. Never
  inherit live approvals, silently redirect history or execute a pending effect.
- Refresh the index from current workspace inputs. Tool mutations can trigger
  invalidation. Tool output cannot supply index facts. Rebuilding the index
  leaves sessions, evidence, recovery data and governed memory intact.
- Keep large captures out of the global directory and index. Deduplicate
  retained bodies and preserve the bounded tool exchange needed for replay.
  Report missing captures explicitly. Cache eviction cannot remove a required
  preimage or invalidate an otherwise retained recovery record.

## ADR-047 — Review context handoffs

**Planned decision.** Extend ADR-033 with an explicit way to continue a task
after changing providers or models. Automatic replay stays scoped to the
current destination. The local transcript may contain more than the next
provider is allowed to receive.

The user can prepare a redacted summary, choose turns or review all eligible
history. The host checks disclosure rules and protocol completeness, shows
the destination and outgoing content, then binds confirmation to that
content, workspace, trust epoch, route, model and credential scope. A change
invalidates the preview. Cancelling or declining leaves prior history private.

Record the approved material as new context at the destination. Preserve
the original journal and scope boundaries. Exclude private reasoning,
credentials, recovery images and authority. Historical tool results retain
their status as observations. Clear reusable approvals on every switch.
Resume and replay cannot repeat a transfer or turn a prior confirmation into
permission to share additional history.

## ADR-048 — Resolve model limits per route

**Planned decision.** Extend ADR-034 and ADR-043. Gateways can expose a
namespaced model without limits or impose a smaller window than the base
model. Bind user settings to the selected route and exact resolved model ID.
Preserve the provider record and wire ID. A configured value can fill a
gap or lower a limit. It cannot raise a known hard ceiling or establish
provider support.

Resolve limits once per request and share the values and their sources
across the UI, headless metadata and request builder. Keep local prompt
budgets and compaction thresholds separate from provider parameters.
Record the effective limits with the attempt so later configuration changes
cannot alter the explanation of a past budgeting decision.
