# Laccolith implementation plan

## Goal

Build a separate OCaml 5 coding CLI that preserves Openbuff's strongest safety,
verification, retrieval, and recovery contracts while making versioned commands,
capabilities, evidence levels, and explicit host interpretation the center of
the implementation. Durable effects are data. OCaml effects are an optional
local implementation detail inside the live interpreter.

This plan describes the complete product. The phases establish dependencies and
qualification gates. They do not remove roles, memory, subagents, formal and
polyglot verification, extensions, browser tools, worktrees, or provider routes
from the target.

## Phase 0 — Prove the language and host boundary

Deliver a runnable headless vertical slice with:

- `laccolith.toml` provider configuration
- a direct OpenAI Responses or Anthropic Messages route
- a qualified local or router route
- cancellation and timeout
- one read tool and one process tool
- one versioned JSON command and event stream
- one durable checkpoint and restart reconstruction

Acceptance requires route-specific fixtures, a deterministic fake provider,
cancellation with child cleanup, and an unavailable path when a required host
capability is absent.

## Phase 1 — Pure core and versioned commands

Implement IDs, digests, workspace identity, versioned command and result ADTs,
error variants, capability scopes, event envelopes, evidence levels, and the
canonical evidence reducer. Keep internal GADTs small and erase them before
persistence.

The reducer distinguishes unverified, observed, validated, reviewed, verified,
incomplete, blocked, unavailable, cancelled, and uncertain states. Add property
checks, serialization round trips, migration fixtures, and an independent
decision table.

## Phase 2 — Host, policy, and process supervision

Implement Eio based fibers and switches, workspace trust, risk classes,
credential redaction, process ownership, deadlines, output bounds, executable
identity, cleanup observation, local network policy, and host capability
reports. Keep read, write, process, remote target, credential, publication, and
extension policy separate.

The live interpreter may use local OCaml effects. It lowers every external
operation to a versioned command, host admission, observed result, and
settlement event. Replay consumes results. Resume reconciles unsettled effects.
Reexecute creates a new attempt.

## Phase 3 — Providers and BYOK

Implement the production route registry and route specific adapters for:

- OpenAI Responses
- OpenAI Chat Completions
- Anthropic Messages
- Anthropic OpenAI compatibility
- OpenRouter Responses
- LM Studio native
- vLLM, Ollama, and other qualified local endpoints
- documented provider CLI bridges

Add stream state machines, tool correlation, structured output validation,
reasoning and thinking representation, image and document policy, state and
retention controls, retries, cost accounting, model discovery, capability
probes, credential references, rotation, deletion, effective configuration,
and `doctor` diagnostics. Each route gets complete, malformed, truncated,
unknown event, disconnect, cancellation, retry, usage, redaction, and uncertain
attempt fixtures.

## Phase 4 — Workspace authority and mutation modes

Implement read snapshots, content digests, scoped capabilities, exact
conditional create, update, delete, move, and no-clobber operations. Make direct
guarded edits the normal path. Add isolated managed worktrees or overlays for
risky and multi-file work. Keep immutable baseline and candidate staging for
verification.

Implement cooperative mutation admission, multi-file transaction preflight,
commit, rollback, recovery, external editor conflicts, symlink/FIFO/hardlink
controls, directory replacement, permissions, protected paths, postimage
receipts, publication approval, worktree leases, and managed job ownership.

## Phase 5 — Durable store and session recovery

Qualify SQLite and migrations. Implement the journal for admissions, results,
settlements, claims, approvals, capabilities, changes, receipts, errors,
worktree leases, provider attempts, memory records, and artifact references.

Add snapshots, projections, crash repair, idempotency, orphan cleanup,
bounded retention, redaction, session list, inspect, resume, replay, reexecute,
export, deletion, migration receipts, and uncertain-effect reconciliation.

## Phase 6 — Repository intelligence and context compiler

Implement ignored path discovery, metadata and path index, text and documentation
search, script and CI discovery, structural outlines, import resolution, symbol
and call relations, dependency graphs, language server producers, content
addressed generations, incremental updates, watcher invalidation, query caches,
and freshness reports.

Implement trusted instruction scopes, context budgeting, progressive
disclosure, retrieval evidence, pinned control state, semantic compaction, and
prompt assembly. Compaction must preserve active obligations, authority state,
route policy, and exact evidence references.

## Phase 7 — Agent roles and subagents

Implement Scout, Planner, Implementer, Verifier, Investigator, Reviewer, and
Archivist over one run engine. Each role declares tools, context, evidence
obligations, output schema, and authority limits.

Implement authenticated subagent tasks with captured role hashes, bounded child
context, separate budgets, parent owned cancellation, typed reports, source
references, and no authority minting. Add child crash recovery, result
reconciliation, and independent review custody.

## Phase 8 — Memory and learning

Implement session records, explicit pinned notes, project and user memory
scopes, source links, dependency hashes, privacy labels, expiry, correction,
supersession, forgetting, contradiction handling, and retrieval freshness.

Add a post turn extraction outbox with deduplication, poison job quarantine,
redaction, user review, explicit promotion, and deletion. Memory can guide a
hypothesis or context selection. It cannot grant execution authority, clear a
verification obligation, or override current repository evidence.

## Phase 9 — Toolchain verification and external engines

Implement versioned verification plans and typed DAGs, input manifests, tool
profiles, attempts, artifacts, claims, witnesses, comparisons, decisions,
coverage, freshness, contradiction, revocation, and unresolved obligations.

Add project test/build/lint/format profiles, compilers, language servers, Lean,
TLA+, Alloy, Z3, Coq/Rocq, Souffle, Rust, Python, C, Go, JVM, HDL, and other
qualified polyglot profiles. Add candidate staging, baseline/candidate
comparison, bounded investigation, hypothesis budgets, witness reduction and
replay, repeat confirmation for flaky results, and independent model checks.

Every profile records exact inputs, engine identity, output artifacts, actual
consumption, cleanup, and limitations. A version probe or generated callback
never qualifies an engine.

## Phase 10 — TUI and headless automation

Build the TUI as a projection over the stable headless engine. Provide
conversation, run timeline, workspace, evidence, change, approval, diff,
provider, trust, worktree, memory, verification, investigation, review, and
replay surfaces.

Qualify terminal resize, bracketed paste, Unicode width, mouse, dumb output,
interrupt, scrollback, alternate screen cleanup, reconnect, crash restoration,
keyboard navigation, accessibility labels, and plain output. Headless JSON
exposes the same commands, events, receipts, and terminal states.

## Phase 11 — Hooks, skills, MCP, browser, and plugins

Define reviewed Markdown/TOML hooks, skills, agent definitions, lifecycle
policies, capability declarations, versions, and failure behavior.

Implement supervised process extensions, MCP client and server transports,
per-server grants, browser and visual artifact tools, isolated browser sessions,
read-only defaults, interaction approval, target identity, capture budgets,
language server producers, editor integration, import/export adapters, and
managed worktree jobs.

Qualify WASM modules only after runtime, resource, ABI, and capability controls
are proven. Dynlink is reserved for trusted in process OCaml modules. Every
extension must survive revocation, crash, timeout, malformed output, cleanup,
and host restart.

## Phase 12 — Qualification, security, and release

Freeze a repository and task corpus. Run paired agent tasks, role and subagent
scenarios, memory invalidation cases, provider fixtures, mutation races,
verification profiles, extension failures, TUI sessions, and recovery faults.

Measure task outcome, evidence completeness, stale write refusal, authority
violations, recovery, cancellation, startup, latency, memory, binary size,
index freshness, provider cost, and artifact retention. Qualify Linux, macOS,
and Windows independently.

Run threat model review for prompt injection, path traversal, symlink races,
credential exposure, malicious MCP servers, browser targets, plugin escape,
worktree publication, and log leakage. Produce reproducible binaries,
checksums, signatures, manifests, SBOM/license records, clean machine smoke,
upgrade, rollback, and removal receipts.

## Stop conditions

Pause a feature family when:

- its host enforcement cannot be demonstrated on a claimed platform
- stale or revoked authority can produce an unintended write
- recovery cannot distinguish settled from uncertain external effects
- the feature has no positive, negative, unavailable, incomplete, and cleanup
  cases
- live, replay, headless, and TUI semantics diverge
- an adapter silently substitutes another engine, route, or evidence level
