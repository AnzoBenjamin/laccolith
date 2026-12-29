# Architecture critique and decision review

Research date: 2026-12-26

Boundary descriptions refreshed 2026-12-28. The
[orchestration contract](../architecture/orchestration.md) and later ADRs take
precedence over this research review. The full product below includes targets;
consult the [implementation audit](../roadmap/implementation-audit.md) for
implemented and qualified scope.

This review examines the complete Laccolith product. It keeps the feature set
from Openbuff, the toolchain verification program, and the strongest coding CLI
patterns, then checks whether each feature has a clear boundary, authority
model, recovery rule, and qualification path.

The delivery phases describe construction order. They do not remove subagents,
semantic memory, formal verification, polyglot plans, MCP, browser tools,
worktrees, plugins, or the full role model from the product.

## Decisions kept, narrowed, or clarified

| Decision | Review | Clarified decision |
|---|---|---|
| OCaml 5 as the host language | Fits typed domain models, pure reducers and protocol state machines; native I/O still needs explicit lifetime and blocking contracts. | Use OCaml for domain/policy/scheduling and Zig/C inside `laccolith-sys` for native operations, runtime glue and library/platform bindings. No language ratio is a goal (ADR-027/030/037). |
| Custom OCaml effects as the main agent protocol | Process-local continuations cannot survive crashes or binary upgrades cleanly. | Commit to an **explicit pure state machine** (`run_state -> event -> run_state * command list`) over versioned commands and events (ADR-010). Reserve OCaml 5 effects for Eio at the host edge. |
| GADTs for every tool and event | Strong for internal request/result coupling, awkward for external codecs and schema migration. | Use ordinary versioned ADTs for commands, results, events, and plugin messages. Use small internal GADTs where they remove a real class of mistakes. |
| Abstract capabilities | Correct boundary, but OCaml cannot enforce affine or single use capabilities. | Capabilities are opaque host issued leases with scope, basis, owner, expiry, and revocation. Every side effect rechecks them. |
| One native executable | Good distribution shape while helper processes may still be necessary for isolation, bridges, and heavy tools. | Ship one user facing executable. Keep helper processes private, versioned, supervised, and receipt producing. |
| Append only event source | Necessary for control, recovery, receipts, and replay. Persisting every token and raw payload would create cost and privacy problems. | Journal admissions, settlements, claims, receipts, and artifact references. Store bounded payload artifacts separately. Rebuild projections from the journal. |
| Evidence reducer | The strongest inherited differentiator, but strict verification is only one output level. | Model unverified explanation, observed host facts, validated checks, reviewed postimages, and verified claims separately. Strict reducer rules apply to claims that request validation, review, or verification. |
| Direct guarded edits and candidates | Both are needed. Direct edits are ergonomic. Candidates are needed for risky work and verification comparisons. | Make direct guarded edits the normal path. Use isolated worktrees or overlays for risky and multi file changes. Use immutable baseline/candidate pairs inside verification. |
| Approval model | Approval for every read harms flow. One broad approval for all effects is unsafe. | Use risk classes. Workspace policy covers bounded reads. Writes, process execution, remote targets, credential use, publication, and extension installation have distinct approvals. |
| Plan before mutation | A visible plan is useful for complex work. A rigid ceremony for every small edit is not. | Every mutation has a host recorded intent and effect scope. Multi step and high risk work shows a plan. Small approved edits expose the implicit plan in the timeline. |
| Built in roles | The seven roles describe real control responsibilities and should remain. They must not become seven independent execution models. | Scout, planner, implementer, verifier, investigator, reviewer, and archivist are role definitions over one run engine. Each role declares tools, context, evidence obligations, and authority limits. |
| Subagents | Useful for parallel investigation and independent review, but they require custody, budgets, cancellation, and result authentication. | Keep subagents. A child receives a bounded context and captured role, cannot mint authority, and returns a typed report with source and evidence references. |
| Semantic memory | Valuable for learning across sessions, dangerous when stale or injected. | Keep project and user memory layers with source links, dependency hashes, privacy scopes, expiry, correction, supersession, forgetting, and explicit promotion. Memory never grants execution or verification authority. |
| Repository graph index | Needed for large repositories, impact analysis, retrieval, and reverse consumer lookup. A graph must not be trusted before its producer coverage is known. | Build a path and metadata baseline, then structural outlines, imports, symbols, graph relations, incremental generations, language producers, and freshness reporting. Partial graphs remain partial. |
| Toolchain verification | The complete assurance program is part of the product. It is larger than ordinary test execution and must retain honest maturity states. | Keep versioned plans, candidate staging, baseline/candidate comparison, bounded investigation, witness replay, formal adapters, polyglot profiles, and evidence reduction. Each profile earns planned, scaffolding, working, accepted, and shipped status independently. |
| MCP, browser, and plugins | These expand useful reach and external target risk. A native plugin can escape the host policy. | Keep all extension families. Use supervised processes and explicit grants first. Add MCP, browser, and WASM through qualified adapters. Treat Dynlink as trusted in process loading only. |
| TUI | The TUI must show the same truth as headless mode and keep its native boundary qualified. | Current layout/row comparison is OCaml and synchronized output is C. A Zig VT/ConPTY cell buffer remains a separate target (ADR-027/030). |
| Linux, macOS, and Windows | Full support is a long-term goal, but Windows + Eio/ConPTY/Job Objects lags POSIX. Platform capability cannot be inferred from another host. | Tier platforms honestly: **Linux and macOS are Tier 1**; **Windows uses WSL2 first**, with native Windows promoted to Tier 1 only after an independent qualification spike passes. |
| No public SDK | Correct for a BYOK coding CLI while internal protocols are still changing. | Expose stable headless JSON commands and versioned event schemas. Keep OCaml libraries internal until a concrete extension consumer justifies a public package. |

## Complete feature contracts

### Agent roles and subagents

All roles run through one command interpreter and one host. The role definition
contains prompt, tools, context policy, evidence obligations, and authority
limits. A subagent gets a parent task ID, captured role hash, bounded context,
input artifact references, and a budget reservation. It cannot grant itself new
tools, write outside its scope, approve its own work, or convert prose into a
receipt. Parent and child events are linked by causality and ownership.

The investigator can create bounded hypotheses and candidate revisions. The
reviewer evaluates current postimages and evidence. The archivist proposes
memory records through an extraction outbox. These are separate responsibilities
with different authority, but they share the same run, command, journal, and
recovery contracts.
The orchestration contract makes that target compositional: small core task
reducers, one session owner, explicit child lifecycle/join events, shared
resource admission and child allocations carved from the parent's budget.
Concurrent reads and exclusive mutations follow declared workspace access
rules. Report receipt cannot establish cleanup or verification by itself.

### Semantic memory

Memory is a governed projection, not a hidden prompt cache. Each record has
source references, project or user scope, dependency and generation hashes,
privacy classification, creation and expiry policy, correction history,
supersession links, and deletion state. Promotion requires a live receipt or an
explicit user pin. Retrieval reports freshness, scope, and uncertainty. A stale,
revoked, contradictory, or unavailable record is visible and cannot satisfy a
current verification obligation.

### Repository intelligence

The index has a baseline producer and optional language producers. Every query
returns generation identity, source matches, producer identity, coverage,
unresolved closure, and watcher freshness. Query results can guide context and
hypotheses. They cannot mint file or process authority. A missing parser or
language server reduces coverage and appears in the evidence view.

### Toolchain verification

A verification plan is a typed DAG of inputs, tools, checks, comparisons,
claims, witnesses, and decisions. The host admits each tool with exact cwd,
argv, environment, executable identity, limits, ownership, and cleanup
observation. Candidates are materialized from an immutable input manifest.
Baseline and candidate executions are compared on the same scope. A result is
eligible only when required inputs, cases, freshness, coverage, policy, and
cleanup are present. Formal engines and project compilers remain external, but
they use the same host contract and produce the same receipt shape.

### Extensions and external targets

MCP servers, browser sessions, CLI bridges, WASM modules, language servers, and
editor integrations all declare inputs, outputs, capabilities, resource limits,
identity, and failure policy. The host records actual reads, writes, network
targets, and cleanup where the contract requires them. Remote side effects have
an explicit target and idempotency policy. A disconnected request remains
uncertain until reconciled.

### TUI and headless behavior

Headless JSON is the protocol surface for CI and automation. The TUI projects
commands, journal events, evidence levels, approvals, diffs, and recovery state.
It can issue commands through the same host interface, but cannot create
authority. Reconnect reconstructs the projection from journal state. A terminal
backend failure does not alter the underlying run.

## Corrections to inherited assumptions

- A typed effect is not a durable checkpoint. The command, result, admission,
  and settlement records are the recovery unit.
- A repository map is not a complete graph. Coverage and generation identity are
  part of every retrieval result.
- A green command is not a verified claim. The claim needs an admitted check,
  exact inputs, current postimage, and the policy required for its purpose.
- A checkpoint is not automatically safe to replay. Resume reconciles, replay
  consumes recorded results, and reexecute creates a new attempt.
- A memory hit is not current truth. The host reports source, freshness,
  invalidators, and scope before the agent can rely on it.
- A native plugin is not a sandbox. Untrusted extension code needs a supervised
  process or a qualified WASM runtime.
- A compatibility endpoint is not a provider implementation. The route owns its
  encoder, decoder, feature map, retention policy, and fixtures.

## Full production target

Laccolith is production grade when the complete feature set has passed its
independent gates. That includes the core coding loop, all built in roles,
subagents, context compaction, governed memory, repository intelligence,
guarded direct edits, isolated candidates, toolchain verification, provider
routes, headless and TUI surfaces, MCP, browser and visual tools, supervised
plugins, worktrees, and release qualification.

Construction proceeds in stages so each boundary is proven before the next one
uses it. The stages are delivery order, not a reduction in the product target.

## Review evidence

- [OCaml effect handlers](https://ocaml.org/manual/5.5/effects.html)
- [Eio package documentation](https://ocaml.org/p/eio/latest/doc/index.html)
- [Eio multicore guide](https://github.com/ocaml-multicore/eio/blob/main/doc/multicore.md)
- [Notty documentation](https://ocaml.org/p/notty/latest/doc/notty/Notty/index.html)
- [Lambda-term package](https://ocaml.org/p/lambda-term/latest)
- [Nottui package](https://ocaml.org/p/nottui/latest)
