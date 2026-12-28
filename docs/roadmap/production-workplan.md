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

For each gate retain the source revision and working-tree digest, platform,
toolchain and fixture versions, invocation, expected and observed outcomes,
redacted receipt references and unresolved cases. Include a positive run, a
planted negative and a missing dependency or capability. An unavailable
dependency can demonstrate correct refusal while leaving that platform or
adapter unqualified. Keep live service tests separate from deterministic CI.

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
laccolith-core       (OCaml, pure) domain types, opaque caps, state machine,
                                   edit patch resolver, shell AST validator,
                                   pure canonical evidence reducer
laccolith-sys        (Zig, .a)     openat/O_NOFOLLOW, PTY/process groups,
                                   sandbox/keychain, raw VT cell buffer,
                                   zig-cc sqlite3 + libcurl + tree-sitter
laccolith-host       (OCaml + Eio) workspace trust, policy, mutation broker,
                                   Eio command interpreter, process/net host
laccolith-store      (OCaml)       dedicated single-writer Eio SQLite domain,
                                   WAL journal, index and memory namespaces,
                                   CAS artifacts, retrieval cache, recovery
laccolith-provider   (OCaml)       route registry, Angstrom SSE decoders,
                                   token counting, cache accounting, retries
laccolith-index      (OCaml)       repository snapshots, file metadata,
                                   structural producers, graph facts,
                                   immutable generations, codemap projections,
                                   retrieval and freshness
laccolith-verify     (OCaml)       candidate staging, toolchain adapters,
                                   comparisons, investigation, witness replay
laccolith-agents     (OCaml)       multi-step loop, roles, subagents,
                                   prefix-stable context compiler, compaction
laccolith-tui        (OCaml)       pure layout/diff/timeline/evidence views
                                   rendered over laccolith-sys VT cell buffer
bin/laccolith        (OCaml)       single native executable (TUI + headless)
```

`laccolith-core` must not import Eio, `laccolith-sys`, terminal, provider, or
filesystem modules. `laccolith-sys` must contain zero domain, policy, or
evidence logic.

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
- Implement the interactive TUI (`laccolith-tui` over `laccolith-sys` VT cell
  buffer) projecting the exact same journal as headless JSON:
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

**Current status (2026-12-27).** Both CI platforms passed same-script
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

**Current status (2026-12-27)**. Linux local evidence includes content/mode
manifests, dependency-lock changes, source immutability, stale candidates,
changed checker/test selection, positive/negative sandbox probes and explicit
unavailable results. Bubblewrap and Seatbelt passed both file access policies
and the loopback control for observations. Seatbelt has no immutable Dune adapter. Full transitive
toolchain and library identity remains open under M2.1.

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

**Current status (2026-12-27)**. Local Linux fixtures exercise eight native
or route-specific paths, custom setup, selected-model limits, provider-specific
request bodies, non-retry after HTTP 429, Bedrock ConverseStream signing and EventStream framing,
Vertex project/location binding, native LM Studio events, supervised bridge
JSONL and private request files, multi-file approvals bound to ordered image
and mode manifests, stale review refusal, rollback and crash recovery. Live
Command Code qualification has now observed successful Anthropic Messages and
Chat Completions requests plus a repeated cache hit for `gpt-6-luna`. Full
provider matrix qualification, clean-machine setup, and the complete
Azure/OpenRouter/compatibility retry and rate matrix remain open.

---

## Milestone 3 — Repository Intelligence, Roles, Subagents & Memory (Phases 7–9)

### Phase 7 — Durable repository intelligence, codemaps & retrieval (`laccolith-index`)

- Define a pure, versioned index model with workspace identity, repository
  revision, ignore-policy digest, generation ID, parent generation, producer
  set, coverage, unresolved closure, and status (`fresh`, `partial`, `stale`,
  or `invalid`). Keep the model independent of SQLite and filesystem effects.
- Add separate repository-intelligence namespaces to `laccolith-store` for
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

### Phase 8 — Full role model & authenticated subagents

- Implement all seven built-in roles (Scout, Planner, Implementer, Verifier,
  Investigator, Reviewer, Archivist) over the single run state machine.
- Implement authenticated subagents with captured role hashes, bounded child
  context, separate budgets, parent-owned cancellation, typed reports, and no
  authority minting.
- Bound fan-out, depth and total spend across descendants. Test forged,
  duplicated and late reports, competing edits, parent death and budget
  return. A child cannot approve its own changes or inherit user credentials.

**Gate M3.2:** Child crash/cancellation leaves parent state intact; subagents
cannot escalate capabilities or convert prose into receipts.

### Phase 9 — Governed memory & learning

- Keep repository facts in the index and keep cross-session learning in a
  separate governed memory projection. Memory records may reference index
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
- Freeze a paired evaluation corpus; measure task outcome, evidence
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
