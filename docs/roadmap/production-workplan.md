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

## Production definition

Laccolith reaches its **dogfoodable core** at Milestone 1 and its **full
production release** when all milestones pass their gates:

- A new user can install the binary, configure a provider in user-global
  config, trust a workspace, run a multi-step task, inspect/undo diffs, and
  resume an interrupted session.
- Untrusted repository `laccolith.toml` files cannot redirect `base_url`, bind
  user credential references, or execute CLI bridges/hooks without explicit
  digest-pinned approval.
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
                                   WAL journal, CAS artifacts, recovery
laccolith-provider   (OCaml)       route registry, Angstrom SSE decoders,
                                   token counting, cache accounting, retries
laccolith-index      (OCaml)       gitignore discovery, tree-sitter outlines,
                                   graph queries, generations, freshness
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

## Milestone 1 — Dogfoodable Core CLI (Phases 0–4)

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

**Gate M1.0:** Clean checkout builds a single binary on Linux and macOS; all
five `laccolith-sys` probes pass with cancellation and fault cases.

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

**Gate M1.3 (Dogfood Gate):** Laccolith can be used daily on its own repository
in both TUI and headless modes, with prompt-cache hits verified in usage
receipts, `/undo` conflict detection working, and full TUI/headless parity.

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

**Gate M2.1:** A real test/compiler run produces an admissible receipt; a
planted stale artifact or skipped input blocks the claim; missing sandbox or
tool reports `unavailable`.

### Phase 6 — Complete BYOK provider suite & setup wizard

- Implement `laccolith init`, `laccolith provider ...`, and `laccolith doctor`
  with goal-based setup, separate metadata vs user-approved billable probes,
  credential rotation/deletion, and redacted effective config.
- Add native **Google Gemini**, **AWS Bedrock**, **Google Vertex AI**,
  **Azure OpenAI**, **OpenAI Chat Completions**, **Anthropic OpenAI
  compatibility** (with explicit feature-loss report), **OpenRouter Responses**,
  **LM Studio native**, **vLLM/Ollama**, and supervised **CLI bridges**.
- Add multi-file transaction preflight, commit, rollback, and recovery.

**Gate M2.2:** Every route passes complete, malformed, truncated, disconnect,
cancellation, retry, usage, and redaction fixtures; clean-machine setup works
without exposing keys.

---

## Milestone 3 — Repository Intelligence, Roles, Subagents & Memory (Phases 7–9)

### Phase 7 — Repository intelligence (`laccolith-index`)

- Implement content-addressed index generations, incremental updates, watcher
  invalidation, `tree-sitter` structural outlines (via `laccolith-sys`), import
  resolution with unresolved closure, symbol/call graphs, and freshness reports.
- Add optional trusted language-server / `compiler-libs` producers behind
  explicit producer receipts.

**Gate M3.1:** Repeated queries over unchanged generations match; edits
invalidate affected generations; partial coverage is surfaced and never grants
mutation authority.

### Phase 8 — Full role model & authenticated subagents

- Implement all seven built-in roles (Scout, Planner, Implementer, Verifier,
  Investigator, Reviewer, Archivist) over the single run state machine.
- Implement authenticated subagents with captured role hashes, bounded child
  context, separate budgets, parent-owned cancellation, typed reports, and no
  authority minting.

**Gate M3.2:** Child crash/cancellation leaves parent state intact; subagents
cannot escalate capabilities or convert prose into receipts.

### Phase 9 — Governed memory & learning

- Implement session records, explicit pinned notes, project and user memory
  scopes with source links, dependency hashes, privacy labels, expiry,
  correction, supersession, forgetting, and contradiction handling.
- Implement the post-turn extraction outbox with deduplication, poison-job
  quarantine, redaction, and explicit promotion. Memory never grants execution
  or verification authority.

**Gate M3.3:** Stale, injected, or contradicted memory is detected and cannot
satisfy current verification obligations.

---

## Milestone 4 — Formal Verification, Extensions & Release Qualification (Phases 10–12)

### Phase 10 — Formal & polyglot verification engines

- Implement composite typed verification DAGs, bounded investigation with
  hypothesis budgets, witness reduction and executable replay, and repeat
  confirmation for flaky checks.
- Add external adapters for Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle, and
  polyglot compiler/oracle profiles (Rust, Python, C, Go, JVM, HDL). Each earns
  planned → scaffolding → working → accepted → shipped independently.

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

---

## Cross-cutting engineering rules

- **Testing:** Pure unit/property tests, SQLite/provider/FS/process integration
  tests, fault injection (crash points, disconnects, stale bases), PTY TUI
  tests, and paired end-to-end benchmarks.
- **Zero hidden telemetry:** Local structured logs and receipts only; nothing
  leaves the machine unless explicitly exported by the user.
- **Honest stop conditions:** Pause any feature family if host enforcement
  cannot be demonstrated on a claimed platform, stale/revoked authority can
  write, recovery cannot distinguish settled from uncertain effects, or live,
  replay, headless, and TUI semantics diverge.
