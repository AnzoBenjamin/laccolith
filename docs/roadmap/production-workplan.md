# Production workplan

This is the single canonical implementation roadmap for Laccolith. It replaces
earlier phase numbering splits and sequences the complete product around
**early dogfooding**: Milestone 1 delivers a fast, usable, daily-driver OCaml 5
+ Zig coding CLI with guarded edits, durable recovery, and TUI/headless parity
so Laccolith can be used to build Milestones 2–4.

It assumes a single native executable (**OCaml 5 + Zig `laccolith-sys`**),
local BYOK provider calls, Tier 1 Linux/macOS support (Windows via WSL2 first,
native Windows promoted after its dedicated qualification spike), and no public
SDK in the first release.

See the [implementation audit](implementation-audit.md) for current gate status.
The [December 28 review](phase-6-review.md) identified 20 issues through Phase 6.
See [current audit actions](#current-audit-actions) for their priority and
[optional follow-ups](#optional-follow-ups-outside-the-current-plan) for ideas
with no delivery commitment.
The [orchestration contract](../architecture/orchestration.md) and ADR-037 own
task supervision, scheduling, resource accounting and native worker semantics.
Their new requirements remain open until executable qualification.
Phase 4 has no defined deliverables. The numbering resumes at Phase 5.

## Delivery dependencies and acceptance

Use the following order when closing gaps across phases. A later implementation
can provide a test fixture for an earlier gate without satisfying that gate.

| Before enabling | Required foundation | Acceptance exercise |
|---|---|---|
| Workspace tools and provider context | Pinned workspace identity, trusted user configuration and disclosure policy | Open two roots with the same basename, swap a parent directory and plant a journal in a clone. No trust, files or sessions cross roots. |
| Live tool loops | Versioned reducer, host admission and durable attempt IDs | Run a mixed batch with a denied write and delayed read. Deliver a late duplicate completion. Exactly one result per call reaches the next step. |
| Resume, fork and undo | Durable settlements, private recovery data and conflict detection | Kill at each admission, OS effect and settlement boundary. Replay emits no effects. Resume identifies every uncertain attempt. |
| Project checks and publication | Isolated staging, command supervision and guarded mutation | Change the test selection, candidate or base after review. Invalidate the comparison or require fresh approval before writing. |
| Further routes, agents and extensions | Shared budgets, cancellation, credential isolation and host grants | Exhaust a parent budget, revoke a grant and interrupt a child. Descendants cannot dispatch another request or retain broader rights. |
| Concurrent tool execution | Qualified conflict/access rules, bounded queues, fair shared permits and durable accounting | Reverse completion order, race reads/edits and compete for the last reservation. Preserve provider result order and refuse stale writes. |
| Phase 7 durable indexing | [Milestone 2 additions and baseline evaluations](#before-phase-7) | Record results before enabling retrieval. Resume after rebuilding the directory and index. Verify that tool payloads stay out of the index. |
| Phase 8 children | Qualified scheduler plus task lifecycle, report provenance, subtree accounting and joins | Kill the parent during an admitted child effect. Reconcile without respawn, duplicate settlement or hidden unresolved work. |

For each gate retain the source revision and working-tree digest, platform,
toolchain and fixture versions, invocation, expected and observed outcomes,
redacted receipt references and unresolved cases. Include a positive run, a
planted negative and a missing dependency or capability. An unavailable
dependency can demonstrate correct refusal while leaving that platform or
adapter unqualified. Keep live service tests separate from deterministic CI.

### Current audit actions

These actions close **existing** Phases 0–3 and 5–6 requirements. They are
additional to the orchestration checklist. IDs refer to the
[findings](phase-6-review.md) and [reproduction cases](phase-6-checks.md).
Checked items record the local Linux regression scope in the
[remediation ledger](phase-6-remediation.md). Retain the positive, planted
negative and unavailable fixtures for each. Both milestones remain open.
The historical 28-fixture runs predate these changes. Cross-platform and live
service qualification have independent gates.

**P0 · Restore the guarantees users rely on**

- [x] **A01, A04 · M1.2, M1.3, M2.1.** Check plan review before launching
  verification. Journal each attempt before execution in both interfaces.
  Prove zero launches on refused admission and no automatic retry after a crash.
- [x] **A02, A03 · M1.1, M2.1.** Bind the runtime actually used, prove test
  selection and carry the same requirements into replay. An unidentifiable
  runtime cannot validate. Empty or unknown coverage cannot preserve a pass.
  Run the built-in profile against a clean export of Laccolith itself.
- [x] **A05 · M1.2, M1.3.** Retain the installed mode of a creation and refuse
  undo on mode drift, including after restart.
- [x] **A06 · M1.0, M1.2.** Require positive confirmation of process-group
  cleanup. Preserve uncertainty if the group cannot be inspected.

**P1 · Complete the affected features**

- [x] **A07, A14, A15 · M1.0, M1.2.** Reject incomplete whole-file reads.
  Preserve valid UTF-8 and report partial output, search and ignore coverage.
- [x] **A08, A09 · M1.2, M1.3.** Account for native tool schemas and complete
  continuation groups before dispatch. Align instruction pinning and loading,
  including nested scope and explicit changes on resume.
- [x] **A10, A11 · M1.1, M1.3, M2.1.** Bind evidence to its purpose. Carry
  explicit implementation declarations through the TUI and retain every
  attempted comparison side, including cancellation.
- [x] **A12, A13 · M1.0, M2.2.** Exercise the native LM Studio v1 contract
  in an independent local fixture. Match every route to its transport and check response media
  types. Separate unsupported discovery from approved generation probes.

**P2 · Correct reporting and reduce unnecessary work**

- [x] **A16–A20 · M1.0–M2.2.** Distinguish spawn errors from command exits,
  close headless streaming and terminal-event gaps, bound search allocations,
  show accurate session state and correct the transaction tool description.

### Orchestration follow-up gates

These are **open implementation and qualification tasks** under
[ADR-037](../architecture/decisions.md#adr-037--compose-task-supervision-and-admit-bounded-work).
They extend the existing phases, not the list of shipped features. Use the
[scenario matrix](../architecture/orchestration.md#acceptance-scenarios-and-delivery-gates)
and the evidence requirements above for each checkbox. Record passing,
planted-negative and unavailable cases in the [implementation audit](implementation-audit.md)
before closing an item. Previous fixture runs do not qualify these changes.

#### P0 — Define what can run and what survives a crash

- [ ] **Separate task, attempt, cleanup and settlement state (Phases 1–2).**
  Compose small pure OCaml reducers for the run, tasks, supervision, dependency
  readiness, scheduling and accounting. In `lib/state_machine.ml`, distinguish
  queued, admitted, running and worker-finished attempts from durable settlement.
  Cancel a queued read without recording an uncertain effect. After admission,
  stop new dispatch but retain cleanup, usage and effect observations. Crash
  before and after dispatch and settlement; an admission alone proves neither
  execution nor non-execution. Never retry or refund an ambiguous attempt.
- [ ] **Enforce typed admission (Phases 1–2).** Give the host abstract OCaml
  stages for requested, admitted and settled operations. Only the host can
  construct the admitted input to execution. Check scope, owner generation,
  expiry and single use at runtime even for aliases. Add compile-fail tests for
  unadmitted execution and runtime tests for duplicate, revoked and replayed
  grants. Persist versioned IDs and facts, never live capabilities.
- [ ] **Resolve failed dependencies and parent closure (Phases 1 and 8).**
  Specify edges requiring success, settlement or a particular evidence decision.
  Reduce each to waiting, satisfied or impossible. Propagate impossible edges
  as explicit skipped/incomplete outcomes without dispatch. Test a failed
  research → implementation → verification chain, a diamond and an independent
  sibling. Define when optional children finish or are cancelled and drained;
  account for every descendant before closing the parent. Exercise normal and
  fail-fast joins, missing evidence and cancellation during cleanup.
- [ ] **Fence unresolved workspace effects across sessions (Phase 2).**
  Record a durable fence keyed by pinned workspace identity with mutation or
  process admission. Check it under cooperative locks in every CLI process,
  including new sessions. Kill host A while its command survives: host B must
  refuse conflicting work even after A's lock disappears. Test normal release,
  restart reconciliation and permitted unknown-outcome acknowledgement
  separately. Acknowledgement is not proof of cleanup. Refuse dispatch if
  shared state or locking is unavailable.

#### P1 — Qualify bounded execution and owner responsiveness

- [x] **Move blocking workspace I/O off the owner on Linux (Phases 0 and 2).**
  The CLI runs bounded workers for reads, preflight, installs and sync. The
  Linux linker fixtures cover cancellation, joins and recovery before and
  after rename. See [worker ownership](../architecture/orchestration.md#native-operations-in-abi-v6).
- [ ] **Qualify remaining native backends.**
  Trace reads, preflight, installation and directory sync from
  `host/workspace_tools.ml` through the C bindings. Use bounded Eio blocking
  workers, not runtime-lock release alone. Preserve immutable inputs, locks,
  private recovery images and owner-only settlement. Keep OS primitives and
  partial-effect reporting in Zig or the platform adapter, runtime glue and
  direct library bindings in C. Inject slow reads and sync failures before and
  after rename. Check input and cancellation progress, worker joins and recovery
  of unapplied, installed and durability-uncertain outcomes on each backend.
- [ ] **Specify and test fair scheduling (Phases 1–3).** Use a pure scheduler
  with injected clocks and capacities. Round-robin ready sessions, preserve FIFO
  among eligible peers in each class and break ties by enqueue sequence. Bound
  bypass of a blocked head without holding partial permits. Specify finite
  service bounds for aged background jobs and waiting writers, including a
  single shared slot. Test a blocked provider request ahead of a runnable read,
  continuous readers against a writer and indexing under interactive load.
- [x] **Bound TUI verification CPU work.** The session shares one lazy executor
  domain. Hashing measurements and cancellation tests are recorded in the ledger.
- [ ] **Unify capacity and durable accounting (Phase 2).** Use one process-wide
  governor for route, process, worker and queue limits. Benchmark parsing,
  hashing and graph work before moving CPU-heavy jobs to a shared bounded
  domain executor. Keep SQLite on its dedicated writer. Race two sessions for
  the last reservation, including across restart. Check parent/child budget
  conservation, one settlement per attempt, no double return on duplicate
  reports and retained liability for missing usage, cancellation and failover.
- [ ] **Make approval waits event-driven (Phase 3).** Replace the blocking
  decision path in `bin/engine.ml` with pending proposals and correlated decision
  events. Hold no execution permit, workspace lock or store transaction while
  waiting. Keep the session owner processing unrelated completions, accounting,
  cleanup and cancellation. In PTY and headless fixtures delay a decision while
  another worker finishes, then expire or revoke the proposal. Recheck the
  grant and basis at dispatch; reject late answers without repeating effects.
- [x] **Check current recovery and run histories.** QCheck2 generates 1,000
  recovery histories and 1,000 run histories with shrinking and a recorded seed.
- [ ] **Extend event interleavings as scheduling and Phase 8 land.** Generate valid orders,
  duplicate and stale messages, cancellation races and crash points. Check
  dependency progress, workspace exclusion, budget conservation, single
  settlement and join, no dispatch after cancellation and no effects on replay.
  Compare full replay and checkpoint-plus-tail to each recorded run. Retain
  seeds and minimized failing traces; use independent native fault tests for
  actual worker and OS behavior.

#### P2 — Enable concurrency in stages

- [ ] **Independent reads first (Phases 1–3).** Require the P0/P1 foundations
  for these phases. Prove bounded overlap of independent reads, searches and
  outlines. Reverse completion order in a mixed batch, deny a write and race a
  stale edit. Preserve journal order and exactly one result per call in provider
  order on normal continuation. Keep sequential dispatch until this passes.
- [ ] **Authenticated children second (Phase 8).** Require the read gate and
  exercise the P0 dependency and parent-closure rules on real child tasks.
  Extend the generated traces to subtree cancellation, budget return and
  authenticated joins. Keep subagents unavailable until **M3.2** passes,
  including parent death, forged reports and missing worker support.

## Production definition

Laccolith reaches its **dogfoodable core** at Milestone 1 and its **full
production release** when all milestones pass their gates:

- A new user can install the binary, configure a provider in user-global
  config, trust a workspace, run a multi-step task, inspect/undo diffs, and
  resume an interrupted session.
- Repository `laccolith.toml` files cannot redirect `base_url`, bind user
  credentials, or enable CLI bridges/hooks. Workspace trust does not grant
  provider configuration authority.
- The CLI never presents a model assertion, tool stdout, stale artifact, or
  incomplete run as verified evidence.
- A stale, revoked, symlink/FIFO, or cooperating-writer edit race produces zero
  target writes, and uncooperative external-editor conflicts are surfaced
  honestly.
- Every child process owned by a run has a bounded lifetime, process-group
  reaping, and an explicit cleanup outcome.
- Live, replay, headless JSON, and TUI paths share the same pure state-machine
  and evidence-reducer semantics.
- Supported platforms independently pass their filesystem, process, terminal,
  provider, and packaging qualification suites.
- Release artifacts are reproducible, checksummed, documented, and smoke tested
  from a clean machine.

## Workstream layout

```text
laccolith-core       (OCaml, pure) domain types, opaque caps, run/task/supervisor
                                   and scheduler reducers, edit patch resolver,
                                   shell AST validator,
                                   pure canonical evidence reducer
laccolith-sys        (Zig + C)     OS/filesystem/process primitives, terminal
                                   I/O, OCaml glue and C-library bindings
laccolith-host       (OCaml + Eio) workspace trust, policy, mutation broker,
                                   interpreter, resource governor and workers
laccolith-store      (OCaml)       dedicated single-writer Eio SQLite domain,
                                   session directory, WAL journal, separate
                                   index and memory databases,
                                   CAS artifacts, retrieval cache, recovery
laccolith-provider   (OCaml)       route registry, Angstrom SSE decoders,
                                   token counting, cache accounting, retries
laccolith-index      (OCaml)       repository snapshots, file metadata,
                                   structural producers, graph facts,
                                   immutable generations, codemap projections,
                                   retrieval and freshness
laccolith-verify     (OCaml)       candidate staging, toolchain adapters,
                                   comparisons, investigation, witness replay
laccolith-agents     (OCaml)       roles and policies over core task contracts,
                                   prefix-stable context compiler, compaction
laccolith-tui        (OCaml)       pure layout/diff/timeline/evidence views
                                   rendered through laccolith-sys terminal I/O
bin/laccolith        (OCaml)       single native executable (TUI + headless)
```

`laccolith-core` must not import Eio, `laccolith-sys`, terminal, provider, or
filesystem modules. `laccolith-sys` must contain zero domain, policy, or
evidence logic.
The inventory includes targets. Current terminal output is written by C and
libcurl/SQLite are system libraries. Zig cell-buffer rendering, keychain and
vendoring remain separate qualification work. No language percentage is a gate.

---

## Milestone 1 — Dogfoodable Core CLI (Phases 0–3)

Goal: Use Laccolith daily to develop Laccolith itself on Linux and macOS (and
WSL2). Every core safety, recovery, and BYOK economic invariant is proven here.

### Phase 0 — Stack & `laccolith-sys` foundation

- Configure Dune to build and statically link `laccolith-sys` (Zig) into one
  native OCaml 5 executable on Linux and macOS.
- Prove `laccolith-sys` spikes:
  - `libcurl` HTTP/2 + SSE streaming + `HTTPS_PROXY`/`NO_PROXY` + system CA
    verification + mid-stream cancellation
  - `sqlite3` (WAL, `BEGIN IMMEDIATE`) isolated on a dedicated single-writer
    Eio domain
  - `openat` + `O_NOFOLLOW` + atomic temp/`fsync`/rename
  - PTY/pipe process-group spawn and cleanup (`setsid` / `killpg`)
  - Raw-mode VT terminal I/O, resize (`SIGWINCH`), bracketed paste, and
    synchronized output (`\x1b[?2026h`)
- Set up CI, formatting, reproducible lock policy, and clean-checkout builds.
- Pin OCaml, Dune, Zig and native library sources. Record the link map,
  runtime dependencies, library versions and C ABI compatibility in each
  platform build. Exercise a missing library and an incompatible ABI.
- Complete the [native behavioral checklist](../architecture/orchestration.md#work-placement-and-the-native-behavioral-contract)
  for each primitive: thread/worker placement, blocking, buffer ownership,
  allocator/free pairing, runtime roots/locks, callback context, cancellation
  and partial effects. Check slow filesystem I/O and fatal-worker recovery as
  well as ABI layout; current layout fixtures alone cannot close this gate.
- Test cancellation while the server sends no bytes, on partial frames,
  while a process floods both pipes and after it closes them. A wall-clock
  deadline covers spawn through cleanup. Track group cleanup separately
  from leader exit. Restore terminal state after errors and interrupts.

**Gate M1.0:** Clean checkout builds a single binary on Linux and macOS; all
five `laccolith-sys` probes pass with cancellation and fault cases.

**CI coverage.** [The current matrix](../ci-and-releases.md) runs native
checks by CPU, tests Linux package compatibility in separate distributions
and exercises Windows components and WSL2. Versioned release builds require
manual dispatch. See ADR-031 for evidence and delivery rules.

**Historical baseline (2026-12-27)**. Ubuntu 24.04 and macOS 15 passed all 16
fixtures in dev and release at `ceb5f17` in
[run 52067814460](https://github.com/AnzoBenjamin/laccolith/actions/runs/52067814460).
Both platforms rejected an incompatible ABI. Both macOS jobs confirmed
a 15.0 minimum for the Zig archive. The wider native fault matrix and
clean-machine setup remain open.

### Phase 1 — Pure core, state machine & evidence reducer

- Replace the Day-0 sketch in `lib/laccolith_core.ml` with opaque abstract
  types for workspace, path, digest, capability lease, run, turn, step,
  command, event, claim, and receipt.
- Implement the explicit pure run state machine
  (`step : run_state -> event -> run_state * command list`) supporting
  `Session -> Turn -> Step -> Command/Attempt` and mixed-approval parallel tool
  batches.
- Compose pure task and supervisor reducers over that algebra. Keep task
  ownership separate from acyclic dependencies, and separate admission, report
  acceptance, cleanup, settlement and join. Version task/attempt/causal IDs and
  owner generations without persisting live grants or raw handles.
- Define read/write/command access sets and preserve provider batch order
  independently of completion order. Add deterministic scheduler fixtures with
  injected clocks/capacities before enabling concurrent execution.
- Implement the structured LLM edit resolver (search/replace and anchored
  patches → exact `(preimage_digest, postimage_bytes)`).
- Implement the shell-command AST permission validator (rejecting compound
  operators, subshells, command substitutions, and redirections for auto-allow).
- Implement the pure canonical evidence reducer (unverified, observed,
  validated, reviewed, verified, incomplete, blocked, unavailable, cancelled,
  uncertain) with property tests and an independent decision table.
- Keep claim purpose, evidence level, verdict and terminal status separate.
  Require a matching scope, postimage, applicable producer and complete
  obligations. A reviewed change may still fail its tests. Exercise a passing
  receipt for a different claim and conflicting receipts in both orders.
- Reject unknown mandatory event versions and illegal transitions before
  dispatch. Check duplicate call IDs, expired approvals, out-of-order
  results, cancellation during approval and settlement after cancellation.
  Replay a snapshot plus its tail and compare against a full event fold.

**Gate M1.1:** Pure unit/property tests prove reducer invariants, serialization
round trips, edit patch resolution, and shell AST rejection of injection cases.

### Phase 2 — Host, dedicated SQLite store & core providers

- Implement user-vs-project config trust separation (ADR-011): user-global
  `~/.config/laccolith/config.toml` + `env:`/keychain references; untrusted
  repo `laccolith.toml` blocked from overriding endpoints/credentials.
- Implement the dedicated single-writer Eio SQLite journal (`laccolith-store`)
  with CAS artifact spilling, redaction, snapshots, crash recovery, and
  separate `resume`, `replay`, `reexecute`, and `inspect` operations.
- Implement native **OpenAI Responses** and **Anthropic Messages** adapters
  with Angstrom SSE decoders, usage/cache accounting, token counting, retry
  coordination, and deterministic fixture servers.
- Implement core built-in tools: `read_file`, `edit_file`, `create_file`,
  `delete_file`, `move_file`, `glob`, `list_dir`, `grep`, `run_command`
  (PTY/pipe + spill-to-CAS), `ask_user`, and `web_fetch`.
- Implement direct guarded edits via `laccolith-sys` (`openat`/`O_NOFOLLOW`,
  cooperative lock, pre-write digest check, atomic rename, exact
  preimage/postimage receipts).

#### Authority and recovery prerequisites

- Open the root before loading session state. Bind trust to the user, root
  identity and approved configuration digest. Provide inspect, grant and
  revoke operations. A replacement root, changed configuration or deleted
  grant invalidates pending approvals. Keep trusted state outside the clone
  in private user storage. Refuse unsafe state roots and avoid temporary
  fallback databases. Treat imported journals and repository instructions
  as untrusted input.
- Resolve the entire proposed effect before prompting. Bind a single-use
  host grant to the run, workspace, operation, exact target set, basis,
  proposed bytes or argv, policy version and expiry. Headless users can
  review and explicitly authorize the recorded intent. Missing approval
  exits with code 3. A changed target or argument needs fresh review.
  `Always` is a scoped, revocable decision in the live session, not a second
  execution path. Test expiry, `/revoke`, route/model switches, trust regrant,
  external file changes and exact argv/mode matching. Do not restore authority
  from an audit row or inherit it in a fork.
- Use the pinned directory for creation of parents, listing, search and
  attachment reads as well as mutation. Check reserved paths, hardlinks,
  directory swaps and no-replace destinations. Test a concurrent writer and
  interrupted move. Require a no-replace rename and refuse unsupported or
  cross-device moves before changing either target.
- Restrict process environments, inherited descriptors, executable resolution
  and working directories. A simple argv can still invoke an interpreter,
  plugin or repository script. Scope repeat decisions to reviewed semantics.
  Separate `ask_user` answers from grants. For `web_fetch`, restrict schemes
  and destinations, validate resolved peers and redirects, bound decompressed
  bytes and time, and never attach provider credentials.
- Commit intent before the external effect. Settle the outcome, receipts,
  budget change and journal position together in SQLite. SQLite cannot roll
  back a filesystem write or network call. On restart reconcile outstanding
  IDs against observed state or mark them uncertain. Test two simultaneous
  resumers, full disk, interrupted migration and missing CAS objects.
- Implement the shared governor and [resource/ledger rules](../architecture/orchestration.md#resource-admission-and-budgets).
  Atomically admit reservations, carve child allowances from parents, settle
  each attempt once and retain unresolved liability after cancellation or
  abandonment. Qualify hard bounds separately from estimates. Retry and failover
  use the same governor and ancestor budgets.
- Execute potentially blocking native filesystem operations in bounded workers
  while preserving workspace locks, exact inputs and owner-only settlement.
  Serialize host reads against mutations and arbitrary commands; use managed
  worktrees for concurrent edits. Qualify cooperative locks across sessions and
  CLI processes; unsupported access/accounting paths refuse dispatch.
- Separate exact private undo bytes from redacted logs and prompt artifacts.
  Check integrity and availability before admitting a reversible write.
  Pin data needed for active attempts and retained checkpoints during
  collection. Expose retention, deletion and redacted export controls.

**Gate M1.2:** Headless run streams responses, edits files safely, spills large
command outputs to CAS, cancels and cleans up child process groups, and resumes
cleanly after a mid-turn kill without duplicating settled effects.

### Phase 3 — Single-agent loop, prefix-stable context & TUI

- Implement the prefix-stable context compiler (immutable session prefix,
  append-only transcript, volatile suffix) with hierarchical `AGENTS.md` /
  `CLAUDE.md` discovery and pre-overflow compaction preserving provider
  structural invariants.
- Implement the interactive TUI (`laccolith-tui` through `laccolith-sys`
  terminal I/O) projecting the exact same journal as headless JSON:
  - Conversation + live HUD (context fill, cache hit ratio, mutation mode, cost)
  - Run timeline, workspace, evidence, and diff/change views
  - Approval prompts, mid-run `Esc` interrupt/steering, `/undo`, `/rewind`,
    `/fork`, `!cmd` shell escape, `@file` completion, image paste, stdin piping
- Define and enforce stable headless JSON exit codes (`0`–`6`).
- Drive the TUI, JSON and replay from one command interpreter. Replay
  suppresses dispatch, inspect is read-only and reexecute needs a new
  admission. A fork inherits history without inheriting live approvals.
  Undo preflights the affected paths, including absence, moves and deletes.
  Rewind only changes transcript projection. Preserve the original journal
  and record compensating changes separately.
- Test the same script under a real narrow and wide PTY and in JSON mode.
  Compare ordered durable events, receipts and the single terminal outcome.
  Cover success (0), runtime error (1), bad configuration (2), approval
  required (3), failed verification (4), settled cancellation (5) and
  unresolved external effect (6). Exercise turns beyond eight steps,
  per-request and per-command deadlines, and cancellation before first byte.
  Keep diagnostics off JSON stdout and escape untrusted terminal controls
  in tool output, model replies, file names and replayed content.
- Exercise saturation, cancellation under backpressure and slow native I/O.
  Approval/dependency waits hold no execution permits; interactive and aged
  background jobs both meet declared service bounds. Normal child errors become
  typed reports, and invariant/store failures close affected dispatch scopes.
- Enforce input, attachment and output reserves before sending context.
  Retain the latest request and complete protocol groups during compaction.
  If mandatory input alone exceeds the budget, fail before dispatch. Test
  an instruction change during resume and disclose the resulting prefix
  change. Mark missing usage and price signals as unknown.
- Map each palette entry, shortcut and headless operation to a host command
  and capability check. Exercise each advertised action through its public
  entry point. Show an unavailable reason for later features. Keep a local
  plan or review distinct from the specialized agent roles in Phase 8.
  Never send an unrecognized slash command or a denied shell escape as
  ordinary prompt text.

**Gate M1.3 (Dogfood Gate):** Laccolith can be used daily on its own repository
in both TUI and headless modes, with prompt-cache usage recorded, `/undo`
conflict detection working, reviewed resumed turns supported, and full
TUI/headless parity.

**Historical status (2026-12-27).** Both CI platforms passed same-script
headless and PTY parity, reviewed resumed turns, narrow and wide terminal runs,
bidirectional pressure and the large bracketed paste. The renderer has
pinned display-cell tests for wide Unicode, combining marks and common emoji
clusters. Live Command Code qualification with `gpt-6-luna` returned `OK`
(817 input, 5 output), and the repeated cache probe reported 2,513 cached
input tokens on its second HTTP 200 request. Broader model, route, accessibility
and daily-use coverage remain open.

---

## Milestone 2 — Verification Differentiator, Worktrees & Full BYOK (Phases 5–6)

### Phase 5 — Project validation, isolated worktrees & evidence UX

- Implement isolated Git worktree / overlay mutation mode and explicit
  publication approval for risky or multi-file work.
- Implement native project verification profiles (tests, builds, linters,
  formatters, compilers) with exact cwd/argv/env/limits/cleanup receipts.
- Wire candidate staging, baseline/candidate same-scope comparison, and strict
  evidence-reducer decisions into both TUI evidence views and headless JSON.
- Implement OS sandboxing adapters (Linux Landlock/`bwrap`, macOS Seatbelt)
  with fail-closed `unavailable` reporting when absent.
- Materialize immutable input manifests in separate check environments
  with private writable scratch space. Include dirty files, untracked
  inputs, file modes, tool identity, dependency locks, test selection and
  exclusion policy. Compare only declared changes under the same oracle,
  environment policy, limits and case set. A removed test, changed checker
  or unknown coverage makes comparison inconclusive. Recheck both bases
  before presenting a current result.
- Probe each requested sandbox permission with real allowed and denied
  operations. Read-only access to the host home still exposes credentials.
  Test an out-of-scope read, write, network connection and child process.
  Refuse execution when a required restriction cannot be enforced.
- Bind publication to the full reviewed patch, target preimages, base
  revision and worktree ownership. Include staged, unstaged, binary and
  untracked changes. Require access to every hunk before approval and
  reject truncated patches. Preserve the worktree on
  conflict, new commits, unexpected ignored files or uncertain cleanup.
  Keep discard separate from publication and test dirty-base preservation.

**Gate M2.1:** A real test/compiler run produces an admissible receipt; a
planted stale artifact or skipped input blocks the claim; missing sandbox or
tool reports `unavailable`.

**Local status (2026-12-29).** Linux checks use the captured runtime image,
read-only stage and private scratch. The Dune adapter checks supported static
action selection against completed trace events. Tests cover clean exports,
changed sources, unavailable identity, missing or different cases, separate
comparison receipts, cancellation and replay. Arbitrary commands remain
observations. General package provenance, dynamic case discovery, immutable
macOS validation and wider platform qualification remain open under M2.1.

### Phase 6 — Complete BYOK provider suite & setup wizard

- Implement `laccolith init`, `laccolith provider ...`, and `laccolith doctor`
  with goal-based setup, separate metadata vs user-approved billable probes,
  credential rotation/deletion, and redacted effective config.
- Add native **Google Gemini**, **AWS Bedrock**, **Google Vertex AI**,
  **Azure OpenAI**, **OpenAI Chat Completions**, **Anthropic OpenAI
  compatibility** (with explicit feature-loss report), **OpenRouter Responses**,
  **LM Studio native**, **vLLM/Ollama**, and supervised **CLI bridges**.
- Add multi-file transaction preflight, commit, rollback, and recovery.
- Apply the [provider qualification matrix](provider-and-setup-plan.md#route-qualification-matrix)
  to the two Milestone 1 routes as well as every additional route.
- Journal the ordered manifest of operations, old and new identities,
  private recovery references and approval before the first write. Use
  separate per-path outcomes and a durable transaction settlement. Direct
  multi-file writes have intermediate visible states. Use isolation when
  the task cannot tolerate them. Roll back only matching postimages and
  preserve external changes for reconciliation.

**Gate M2.2:** Every route passes complete, malformed, truncated, disconnect,
cancellation, retry, usage, and redaction fixtures; clean-machine setup works
without exposing keys. A real multi-file edit survives a kill before and
after each write and during rollback. Stale preflight writes nothing, a
conflicting rollback reports affected paths, and repeated recovery neither
duplicates settled edits nor overwrites unrelated work.

**Historical status (2026-12-27)**. Local Linux fixtures exercise eight native
or route-specific paths, custom setup, selected-model limits, provider-specific
request bodies, non-retry after HTTP 429, Bedrock ConverseStream signing and EventStream framing,
Vertex project/location binding, synthetic LM Studio events, supervised bridge
JSONL and private request files, multi-file approvals bound to ordered image
and mode manifests, stale review refusal, rollback and crash recovery. Live
Command Code qualification has now observed successful Anthropic Messages and
Chat Completions requests plus a repeated cache hit for `gpt-6-luna`. Full
provider matrix qualification, clean-machine setup, and the complete
Azure/OpenRouter/compatibility retry and rate matrix remain open.

**Local status (2026-12-29).** The revised LM Studio fixture uses the REST v1
catalog, single-message input, `store=false` and the full chat lifecycle. Local
tests cover transport-specific setup and response media checks. Live native
interoperability and provider retention remain unqualified.

### Before Phase 7

These **P0** Milestone 2 additions are open. Deliver them in order. Keep the
existing audit and orchestration gates in force. The priority labels here
and in the following milestones apply to the new feature work.

#### 1. Reasoning effort and manual model limits

- [ ] Implement the [effort controls](provider-and-setup-plan.md#reasoning-effort)
  in the route registry, model picker, TUI, CLI and provider adapters. Start
  with Responses and Chat Completions. Qualify each additional route separately.
- [ ] Capture first requests and tool continuations with a supported override,
  a provider default and an unsupported choice. Switch models and resume.
  Verify the displayed effort matches the encoded request and that unknown
  capabilities never produce a guessed setting.
- [ ] Add [manual model limits](provider-and-setup-plan.md#manual-model-limits)
  to the trusted registry, `/model config` and CLI. Resolve the context window,
  output allowance and local working budget for the exact route and model.
  Show each value's source and use the same limits when building requests.
- [ ] Reproduce AgentRouter's missing limits with a namespaced model ID.
  Save, restart, override for one invocation and reset. Check the HUD,
  headless output and encoded requests. Test conflicting limits and a
  missing catalog without leaking settings across routes or models.

#### 2. Find and resume sessions

- [ ] Build a private, rebuildable global session directory from existing
  workspace journals. Backfill older sessions without opening each project
  in the TUI. Page through the full history beyond the current 30-row limit.
  Generate a short redacted title locally from the first prompt and preserve
  explicit renames. Order conversations by last meaningful activity.
- [ ] Open the same searchable picker from `laccolith resume`, `/resume` and
  `/sessions`. Show title, workspace, last activity, provider, model and
  session status. Support keyboard selection, cancellation, title and
  workspace search, and a current-workspace/all-workspaces toggle. Keep
  `/history` for command output. Add `/new` and `/rename TITLE`.
- [ ] Keep `laccolith sessions` local and add `laccolith sessions --all`.
  Move automatic continuation to `laccolith resume --last` in the current
  workspace. Skip empty launches and verification-only records, and surface
  an active owner or pending recovery instead of silently choosing older work.
  Update help and migration notes for the change to bare `resume`.
- [ ] Resolve `laccolith resume ID` globally. Offer to reopen the original
  workspace when invoked elsewhere, including from a subdirectory. Require
  explicit selection for ambiguous IDs and confirmation for a workspace
  change. Preserve scripted same-workspace resume and refuse an unconfirmed
  switch without a TTY. Recheck identity, ownership, trust, provider and
  disclosure scope before continuing. Show any model or context change.
- [ ] Test more than 30 sessions, two same-named roots, an empty newest
  session, search, rename, restart and a successful cross-workspace reopen.
  Plant a stale catalog row and a replacement root. Exercise a busy session,
  missing workspace, unavailable provider and an interrupted turn. Discovery
  must issue no provider requests, grant no trust and replay no effects.

#### 3. Separate storage and retention

- [ ] Implement [ADR-046](../architecture/decisions.md#adr-046--session-discovery-and-independent-databases).
  Separate the global session directory, workspace journals, disposable
  repository indexes, retained artifacts and project/user memory. Define
  independent size limits, retention, deletion and rebuild rules. Phase 9
  still owns memory extraction and promotion.
- [ ] Make migration restartable. Preserve session IDs, workspace bindings,
  forks, receipts, pending operations, undo data and artifact references.
  Interrupt migration and rebuild the directory from unchanged journals.
  Exercise full disk, missing artifacts and an unavailable directory.
- [ ] Measure storage growth with repeated large tool results. Verify that
  pruning inspector output preserves recovery and that deleting an index
  leaves conversations, memory and evidence intact. Prove the separation
  with a small index fixture before implementing the full Phase 7 graph.

#### 4. Large files, search and retained output

- [ ] Expose bounded line ranges and multiple ranges through `read_file`.
  Support direct symbol reads with qualified names and source ranges.
  Allow single-file and path-filtered `grep` with include patterns and
  surrounding lines. Add continuation cursors to `grep` and `glob`.
- [ ] Add `read_output(command_id, offset, limit)` for retained, redacted
  command output. Distinguish a clipped preview from bytes never captured.
  Bind pages to their workspace, session where applicable, query and source
  digest. A partial read cannot establish a whole-file edit basis.
- [ ] Read the tail of a file larger than the current read limit, page past
  the first search results and recover a diagnostic outside the inline
  preview without rerunning the command. Reject changed or foreign cursors.
  Report ambiguous symbols, missing producers and evicted output explicitly.

#### 5. Context inspection and semantic compaction

- [ ] Add `/context` with an offline preview of the selected model's budget.
  Break down instructions, schemas, attachments, retrieval, conversation,
  tool results and output reserve. Mark estimates and unknown limits. Show
  what will be dropped and warn before significant context loss.
- [ ] Trigger automatic compaction at the configured percentage of the
  effective working budget. Test just below and at the threshold and
  report when the budget is unknown.
- [ ] Add `/compact`, automatic summarization before exhaustion, pinned
  instructions and decisions, and selective exclusion of obsolete tool
  results. Keep protocol groups intact, preserve the current request and
  unresolved work, and link summaries to their source turns. Keep original
  journal records available for replay. Account for any model call used to
  summarize under the same disclosure and spending rules.
- [ ] Test a long session across compaction and restart. Check that pinned
  requirements survive and excluded content stays out. Reject broken tool
  pairs and report unavailable summarization or mandatory input overflow
  without silently dropping required material.

#### 6. Steering and the message queue

- [ ] Keep the composer usable during generation and commands. Distinguish
  corrections to the active task from queued follow-ups. Show pending messages
  and allow editing, removing, pausing and resuming. Apply corrections at a
  safe boundary and invalidate affected proposals before further dispatch.
- [ ] Test steering during a slow request and a command, cancellation,
  restart and an approval arriving during typing. Never treat queued input
  as approval. Show when a running operation cannot be paused safely.

#### 7. Structured questions

- [ ] Expose `ask_user` for grouped questions, single or multiple selections,
  recommended choices and free text. Permit independent work while answers
  are pending. Resume dependent work only when required answers arrive.
  Correlate answers with question IDs in both the TUI and headless protocol.
- [ ] Test deferred answers, cancellation, stale replies and a disconnected
  client. An unanswered question stays pending or reports unavailable input.
  A recommendation, answer or timeout cannot grant tool permission.

#### 8. Agent-requested verification

- [ ] Expose `verify_project(profile, scope)`, `inspect_verification(receipt_id)`
  and `compare_verification(baseline, candidate)` through the shared registry.
  Use the same host-selected profiles, review restrictions, admission,
  cancellation and receipt validation as interactive verification.
- [ ] Return the evidence level, covered inputs and gaps to the model. Test a
  passing profile, a planted failure, stale or incompatible receipts and a
  missing checker. A successful shell command alone cannot validate a claim.

#### 9. Baseline agent evaluations

- [ ] Before enabling repository retrieval, freeze a small versioned set of
  realistic fixes, navigation, edits and recovery tasks with independent
  hidden checks. Include a long conversation with a requirement that must
  survive compaction. Run deterministic fixtures in CI and keep authorized
  live comparisons separate.
- [ ] Record completion, hidden-test results, tokens and cost per successful
  task, exploration reads and searches, provider and tool failures, user
  interventions, unauthorized actions and recovery outcomes. Report missing
  prices and unavailable routes separately. Measure exploration offline only.
- [ ] Pair runs on the same revision and inputs, changing one of provider,
  prompt, compaction or retrieval at a time. Retain settings and receipts.
  Include a deliberately wrong patch and an unavailable oracle. Neither
  counts as a pass. Reuse this baseline for Phase 7 and extend it in Phase 12.

### Optional follow-ups outside the current plan

The remaining audit suggestion has no delivery commitment.

- **Explain a comparison.** A local, read-only view could show the first
  differing scope fields for two retained receipts, such as the runtime,
  case selection or file mode. It would never run a checker or upgrade a claim.

---

## Milestone 3 — Repository Intelligence, Roles, Subagents & Memory (Phases 7–9)

### Alongside Phase 7

These **P1** items can proceed alongside indexing. Apply the same positive,
planted-negative and unavailable checks to each public operation.

- [ ] **Provider controls and handoff.** Deliver the [provider management
  checklist](provider-and-setup-plan.md#provider-management-and-handoff),
  including persistent capability profiles, editing, diagnostics and explicit
  sharing when switching providers or models.
- [ ] **Usage and spending.** Add `/usage` with per-session, daily and
  per-provider totals, input, output and cache accounting, and cost provenance.
  Expose configurable task and session spending limits through the existing
  budget ledger. Test restart, concurrent reservations, cancellation, missing
  prices and budget exhaustion. Never display unknown spend as zero.
- [ ] **Turn checkpoints.** Add `/checkpoints` and `/restore` with a preview
  for conversation only, files only, both or selected paths. Identify shell
  and external changes without a restorable basis. Preserve unrelated edits,
  original receipts and recovery history. Exercise a conflicting edit,
  missing preimage and restart during a multi-file restore.
- [ ] **Selective change review.** Add `/changes` and `/diff` for cumulative,
  per-turn and per-file views against the session baseline. Distinguish user,
  agent and unattributed changes. Accept or reject files and independent
  hunks, and edit proposals before applying them. Recompute the patch,
  revalidate dependencies and obtain fresh approval for every changed
  selection. Test overlapping hunks, stale bases and unavailable attribution.
- [ ] **Managed development processes.** Add `/processes` for approved
  background servers, watchers, builds and tests. Show ownership, readiness,
  ports, elapsed time, live logs and exit status. Support approved interactive
  input and explicit stop. Test terminal loss, occupied ports, missing
  readiness signals and restart. Verify process identity before reconnecting
  or stopping. Surface uncertain cleanup and never relaunch on replay.

### Phase 7 — Durable repository intelligence, codemaps & retrieval (`laccolith-index`)

- Start after the [Milestone 2 additions](#before-phase-7). Derive facts
  from current source files, parsers and qualified language services.
  A read adds no index fact. A write invalidates affected paths and triggers
  a fresh observation. Never ingest conversation, tool arguments or results.
- Define a pure, versioned index model with workspace identity, repository
  revision, ignore-policy digest, generation ID, parent generation, producer
  set, coverage, unresolved closure, and status (`fresh`, `partial`, `stale`,
  or `invalid`). Keep the model independent of SQLite and filesystem effects.
- Use the workspace `index.db` managed by `laccolith-store` for
  generations, file metadata, symbols, relations, producer receipts, codemap
  projections, and retrieval-cache entries. All writes use the existing
  single-writer Eio domain. Keep exact source bodies under an explicit private
  source-artifact policy; never reuse redacted observation CAS as the identity
  store for source code.
- Build the initial file and metadata baseline. Record relative path, content
  digest, size, mode, language, generated/source classification, Git revision
  when available, and the ignore-policy inputs that determined inclusion.
- Add `tree-sitter` structural producers through `laccolith-sys` and keep the
  parsed facts and graph logic in OCaml. Produce qualified symbols, scopes,
  source ranges, imports, definitions, references, calls, and dependency edges.
  The current `compiler-libs` outline producer covers OCaml syntax and reports
  its identity, input digest, compiler, limitations and fallback. Qualify it for
  persistent generations separately. Add trusted language-server producers
  only with explicit coverage and unavailable reasons.
- Resolve imports and relations where the producer supports them. Preserve an
  unresolved closure for missing modules, unsupported languages, generated
  code, and ambiguous resolution. Never turn partial resolution into a complete
  dependency claim.
- Implement incremental generation updates for edits, creates, deletes,
  renames, branch changes, and ignore-rule changes. Add native watcher
  invalidation with overflow recovery and a full-scan fallback. Reuse unaffected
  facts only when their input digests and producer identities still match.
- Add retrieval queries for lexical text, paths, symbols, definitions,
  references, callers, callees, imports, dependency neighborhoods, documents,
  scripts, and CI metadata. Rank bounded results for a task and return source
  paths/ranges, content digests, generation identity, producer identity,
  coverage, unresolved closure, freshness, and truncation status with every
  result.
- Make the codemap a derived projection over indexed facts. Include repository
  roots, packages/modules, entry points, configuration, build/test structure,
  documentation, scripts, generated files, and dependency neighborhoods. Each
  codemap item carries source references and the generation dependencies that
  invalidate it.
- Cache queries by workspace, generation, scope, producer set, and normalized
  query. Invalidate cached results when a generation is stale or a dependency
  changes. Do not present a stale or partial cache entry as current knowledge.
- Add explicit `index` and `codemap` inspection/refresh/query surfaces so a user
  can see generation status, coverage, unresolved dependencies, producer
  failures, and the source of each retrieved fact. Model-facing retrieval stays
  behind the same host read boundary.
- Integrate retrieval with the context compiler. Supply the actual index
  generation and dirty paths to the volatile suffix, inject a small
  source-linked codemap summary for a new task, and select task-specific facts
  and snippets under the provider token budget. Keep the immutable prompt
  prefix stable for provider caching.
- Treat every retrieval result as context only. It can guide investigation and
  context selection, but it cannot mint a read capability, edit lease, process
  approval, verification receipt, or evidence claim. The host still performs
  the current read and basis check before mutation or verification.

#### Repository impact and retrieval quality

- [ ] Rank affected callers, dependencies and relevant tests for a proposed
  change. Use Git changes, recent history, branch differences, package
  manifests, build targets and test commands. Identify generated outputs
  and their editable sources. Surface compiler and language-server diagnostics
  by file or symbol with freshness and coverage.
- [ ] Explain why each result was retrieved and expose disk, memory, CPU and
  background indexing limits. Test a branch switch, stale diagnostics, missing
  build metadata, a missing language service and a resource-limited scan.
  Label incomplete impact analysis. Suggested tests do not establish coverage.
- [ ] Compare retrieval enabled and disabled on the [baseline tasks](#9-baseline-agent-evaluations).
  Measure relevant sources and tests found, task outcomes, tokens, tool reads,
  latency and indexing overhead. Report regressions as well as improvements.

**Gate M3.1:** A positive fixture builds a full generation, repeats queries over
unchanged inputs with identical results, applies a single-file edit through an
incremental update, and shows the changed codemap and dependency neighborhood
while reusing unaffected facts. Retrieval results include source links,
producer identity, generation, coverage, freshness, and bounded ranking. The
context compiler consumes the real generation and a source-linked summary.

A planted-negative fixture covers stale writes, watcher overflow, branch
switches, changed ignore rules, renames, deletions, unresolved imports,
partial parser coverage, and stale query-cache entries. Each case is surfaced
as stale, partial, unresolved, or invalid; no case grants mutation or
verification authority. A missing tree-sitter grammar or language server
returns an explicit unavailable producer result. Incremental output is compared
with a fresh full rebuild before the generation is accepted.
Seed a unique marker in a tool result and leave it out of the source tree.
Verify the marker is absent from index records, codemaps and retrieval
caches. Rebuild with no session history and compare the source facts.

### Phase 8 — Full role model & authenticated subagents

- Implement all seven built-in roles (Scout, Planner, Implementer, Verifier,
  Investigator, Reviewer, Archivist) over the single run state machine.
- Implement authenticated subagents with captured role hashes, bounded child
  context, parent-budget suballocations, parent-owned cancellation, typed reports
  and no authority minting.
- Implement the [child lifecycle and joins](../architecture/orchestration.md#task-lifecycle-and-durable-handoff)
  in the parent's authoritative journal/store. Report receipt, cleanup and
  settlement are distinct. Required-child joins cannot hide unresolved effects;
  optional failures remain explicit. Capture any fail-fast policy before launch.
- Reject forged, duplicate and stale-generation reports. Reconstruct queued,
  admitted and settled children after parent death, reconcile before dispatch
  and never respawn from a missing report. Preserve accounting observations
  after cancellation without accepting late actions or reopening a join.
- Bound fan-out, depth and total spend across descendants. Test forged,
  duplicated and late reports, competing edits, parent death and budget
  return. A child cannot approve its own changes or inherit user credentials.

**Gate M3.2:** Child crash/cancellation leaves parent state intact; subagents
cannot escalate capabilities or convert prose into receipts. All prerequisite
orchestration gates and Phase 8 scenarios pass positive, planted-negative and
unavailable cases, including parent-death recovery, report/cancel races,
competing final reservations and expected-error/fail-fast isolation.

### Phase 9 — Governed memory & learning

- Store governed project memory in workspace `memory.db` and user memory in
  private `user-memory.db` under ADR-046. Memory records may reference index
  generations and source facts, but they never replace current repository
  retrieval.
- Define memory records with project or user scope, source references,
  dependency and generation hashes, privacy labels, creation and expiry
  policy, correction and supersession links, contradiction state, deletion
  state, and provenance for promotion or user pinning.
- Implement the post-turn extraction outbox with redaction, deterministic
  deduplication, idempotency keys, explicit promotion, poison-job quarantine,
  and retry state. Model text or tool output can propose a memory candidate;
  it cannot promote the candidate or create authority by itself.
- Make memory retrieval report scope, freshness, invalidators, uncertainty,
  contradictions, and unavailable sources. Invalidate memory and retrieval
  caches when a source generation changes, a source is deleted, or a record is
  forgotten or superseded.
- Add session, project, and user memory inspection, pin, correct, supersede,
  forget, and retention controls. Keep the audit metadata needed to explain
  when a record was promoted and when it expires.
- Test deletion while extraction is queued, after a session fork, and after
  restore. Ensure forgotten records cannot reappear through index projections,
  codemap summaries, retrieval caches, retries, or replay.

**Gate M3.3:** A positive case promotes a source-linked project memory record
and retrieves it with its scope, generation dependency, and expiry. Planted
negative cases cover stale source facts, prompt injection, contradictory
records, revoked privacy scope, queued extraction after deletion, fork/restore,
and cache replay. These cases remain visible as stale, contradicted, expired,
forgotten, or unavailable and cannot satisfy a current verification obligation
or grant execution authority. Poisoned and unavailable extraction jobs are
retained with explicit terminal status.

---

## Milestone 4 — Formal Verification, Extensions & Release Qualification (Phases 10–12)

### Later milestone deliverables

These **P2** commitments extend the later milestones. Keep the existing
Phase 3 targets for basic input, attachments and terminal interaction.

- [ ] **Git workflows.** Add `/status`, `/diff`, `/log`, `/branch`, `/commit`
  and `/review`. Extend the Phase 7 diff view with staged, unstaged and
  untracked changes, branch divergence, conflicts, task ownership and
  proposed commit boundaries. Preserve unrelated staged work. Require
  explicit approval for commits, pushes and remote actions. Test a mixed
  index, detached HEAD, conflicting changes and a workspace without Git.
- [ ] **Multi-root projects.** Support related repositories and monorepo
  packages with explicit root selection, per-root index generations, trust,
  disclosure and mutation checks. Qualify cross-root dependency navigation
  with duplicate paths, a revoked root and a missing checkout.
- [ ] **Terminal and editor workflows.** Add searchable `/help`, prompt
  history and draft recovery, `Ctrl+G` external editing, and clipboard or
  file image attachments with preview and removal. Support copying individual
  code blocks, results and diffs, configurable color and density, and opt-in
  completion or input notifications. Test cancelled edits, unsupported image
  routes, unavailable clipboard features and narrow or plain terminals.
- [ ] **Configuration and automation.** Add validated `/config` editing,
  reusable custom slash commands, editor integration and advanced workflows
  using the Phase 11 extension controls. Preview changes and preserve the
  last valid configuration. Test command collisions, revoked grants, an
  unavailable editor and a failing workflow step.
- [ ] **Session and storage controls.** Add archive, unarchive, deletion and
  redacted `/export` to Markdown or JSON. Show disk usage and preview selective
  cleanup by workspace, session and cache. Preserve shared bodies, pending
  recovery and retained evidence. Test a fork, an active session, a missing
  artifact and interrupted cleanup.
- [ ] **Diagnostics and updates.** Provide reviewable, sanitized diagnostic
  bundles, version checks, compatibility reports, upgrade and rollback.
  Test planted secrets in logs and configuration, offline checks, incompatible
  state and failed installation. Keep export local unless explicitly shared.

### Phase 10 — Formal & polyglot verification engines

- Implement composite typed verification DAGs, bounded investigation with
  hypothesis budgets, witness reduction and executable replay, and repeat
  confirmation for flaky checks.
- Add external adapters for Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle, and
  polyglot compiler/oracle profiles (Rust, Python, C, Go, JVM, HDL). Each earns
  planned → scaffolding → working → accepted → shipped independently.

**Gate M4.1:** For each claimed profile, replay a passing case and a planted
counterexample with pinned inputs and tool identity. A changed witness,
unsupported tool version, timeout, skipped dependency or inconclusive solver
result cannot satisfy the claim. Preserve every attempt of a flaky check.

### Phase 11 — Hooks, skills, MCP, browser & plugins

- Implement reviewed Markdown/TOML hooks, skills, and user agent definitions
  with trust pinning and lifecycle failure policies.
- Implement MCP client and server transports with per-server identity and tool
  grants.
- Implement isolated browser/visual artifact tools (read-only defaults,
  interaction approval, capture budgets, cleanup).
- Implement supervised process extensions first, then qualified WASM modules
  only after runtime/resource/ABI controls pass. Reserve `Dynlink` strictly for
  trusted in-process OCaml modules.

**Gate M4.2:** Exercise each integration with a scoped grant, a revoked grant
and a missing runtime. Changed tool schemas, helper binaries or remote
identities require review. Test injected tool results, recursive hooks,
oversized messages, browser redirects, leaked child handles and cancellation.
Verify that disabling an extension leaves core sessions usable.

### Phase 12 — Platform parity, security & release qualification

- Execute the independent **native Windows qualification spike** (ConPTY, Job
  Objects, Win32 file handles, Credential Manager) to promote Windows from
  Tier 2 (WSL2) to Tier 1 only when all suites pass.
- Extend the [baseline agent evaluations](#9-baseline-agent-evaluations)
  into a frozen paired release corpus. Measure task outcome, evidence
  completeness, stale-write refusal, cache hit rate, recovery, startup, memory,
  and binary size.
- Complete threat-model audit (prompt injection, config exfiltration, path
  traversal, symlink races, shell AST bypass, malicious MCP/plugins, log
  leakage), reproducible release binaries, checksums, signatures, SBOM, and
  clean-machine smoke/upgrade/rollback receipts.

**Gate M4.3:** Rebuild from pinned sources on each claimed platform, compare
artifacts, exercise upgrade and rollback against retained sessions and verify
the published package from a clean account. Define performance thresholds and
the evaluation corpus before collecting release results. Report unsupported
platforms separately. WSL2 results cannot qualify native Windows.

---

## Cross-cutting engineering rules

- **Testing:** Pure unit/property tests, SQLite/provider/FS/process integration
  tests, fault injection (crash points, disconnects, stale bases), PTY TUI
  tests, and paired end-to-end benchmarks.
- **Zero hidden telemetry:** Keep diagnostics and receipts local by default.
  Account for outbound context sent to the chosen provider, separately
  admitted remote tools and explicit user exports. Disclose each destination,
  scope and retention policy before the relevant transfer.
- **Honest stop conditions:** Pause any feature family if host enforcement
  cannot be demonstrated on a claimed platform, stale/revoked authority can
  write, recovery cannot distinguish settled from uncertain effects, or live,
  replay, headless, and TUI semantics diverge.
