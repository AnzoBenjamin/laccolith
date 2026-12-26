# Feature set suitability review

Research date: 2026-12-26

This review evaluates the complete Laccolith feature set as a product. The
verdicts describe the best contract and implementation shape for each feature.
The roadmap phases show construction order and qualification. They do not remove
features from the target system.

## Review criteria

A feature is suitable when it gives a coding task a meaningful capability, fits
the local BYOK trust model, can recover after interruption, has a clear
authority boundary, and can report incomplete or unavailable behavior honestly.
A feature is the best solution when its implementation cost and failure modes
are justified by a stronger user outcome than a simpler design.

| Feature family | Suitability | Best current design | Main qualification question |
|---|---|---|---|
| Local first BYOK host | Essential | All inference calls originate in the local process. Provider routes, credentials, data destinations, and retention are visible. | Can a user prove what left the machine and recover a failed request without hidden service state? |
| Native OCaml executable | Suitable and distinctive | OCaml owns the domain model, host, journal, provider adapters, index, verification, and TUI. External tools remain admitted processes. | Do platform bindings, packaging, and terminal behavior pass the same gates as the pure kernel? |
| Versioned command and event algebra | Best foundation | Pure run state emits serializable commands. The host records admission, observed result, and settlement. | Can live, replay, resume, reexecute, headless, and TUI paths agree on the same state transitions? |
| Local OCaml effects | Useful implementation technique | Use effects inside the live interpreter where they simplify direct control flow. Keep commands and events as the durable boundary. | Can effects remain invisible to recovery and plugin protocols? |
| GADTs | Useful selectively | Use them for internal request/result coupling. Persist ordinary versioned ADTs and validate at boundaries. | Do they remove real errors without making codecs and migrations harder to inspect? |
| Evidence and verification | Core differentiator | Separate unverified, observed, validated, reviewed, verified, incomplete, blocked, unavailable, and uncertain. Apply the strict reducer to requested claims. | Does the UI preserve this distinction without making ordinary conversation unusable? |
| Guarded edits | Essential | Exact basis, path identity, generation, preimage, approval, write fence, postimage, and receipt. | Do stale, revoked, symlink, hardlink, FIFO, permission, and external writer races produce zero unintended writes? |
| Direct edits, isolated edits, candidates | All three are needed | Direct guarded edits are normal. Worktrees or overlays isolate risky work. Verification candidates compare immutable baseline and candidate inputs. | Does the user always know which mode is active and which approval publishes a candidate? |
| Workspace trust and permissions | Essential | Workspace identity, trust policy, risk classes, scoped capabilities, and explicit escalation. | Does policy reduce prompt fatigue while keeping high impact effects visible? |
| Process supervision | Essential | Host owns cwd, argv, environment, process group, deadlines, output bounds, executable identity, and cleanup. | Can every child be stopped, accounted for, and classified after crash or cancellation on each OS? |
| Repository retrieval | Essential | Path and metadata baseline, text search, structural outlines, import and symbol producers, graph relations, generations, and freshness. | Does partial or stale index coverage remain visible and never grant authority? |
| Context compiler | Essential | Bounded retrieval, trusted instruction scopes, source citations, pinned control state, progressive disclosure, token and cost budgets. | Does compaction preserve active obligations, authority state, and exact evidence references? |
| Built in roles | Suitable | Scout, planner, implementer, verifier, investigator, reviewer, and archivist are role definitions over one run engine. | Do role differences come from declared tools, context, and obligations rather than divergent execution paths? |
| Subagents | Suitable and valuable | Bounded child context, captured role hash, authenticated task identity, separate budgets, parent owned cancellation, typed report, and no authority minting. | Can a child fail or disappear without corrupting parent state or receiving broader authority? |
| Memory | Suitable with strict governance | Session history, project and user memory, explicit pinned notes, source links, dependency hashes, privacy scopes, expiry, correction, supersession, and forgetting. | Can stale, injected, private, or contradicted memory be found, corrected, and prevented from satisfying current verification? |
| Durable local journal | Essential | SQLite event journal plus content addressed bounded artifacts and rebuildable projections. | Does restart preserve order and distinguish settled, uncertain, cancelled, and orphaned effects? |
| Session resume | Essential | Reconstruct local state from journal and snapshots. Reconcile unsettled effects before continuation. | Does resume avoid silently replaying provider calls, writes, or remote effects? |
| Replay and reexecute | Suitable if distinct | Replay consumes recorded results. Reexecute creates a new attempt. Inspect opens data without running anything. | Are users protected from treating replay as a fresh validation or reexecute as a harmless resume? |
| Toolchain verification | Strong and unique | Typed DAG plans, exact tool admission, immutable staging, baseline/candidate comparison, coverage, freshness, contradiction, witness replay, and accepted/shipped maturity. | Does each language and engine have real positive, negative, unavailable, incomplete, and cleanup evidence? |
| Formal and polyglot engines | Suitable for the full product | Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle, compilers, language servers, and project runners use the same host contract. | Are engine claims tied to actual inputs and outputs rather than version probes, labels, or generated fixtures? |
| Provider route registry | Essential | Separate OpenAI Responses, OpenAI Chat, Anthropic Messages, Anthropic compatibility, routers, local native APIs, local compatibility APIs, and CLI bridges. | Does each route preserve its stream, state, tool, retention, cost, and error semantics? |
| BYOK setup and doctor | Essential | Goal based wizard, credential references, redacted effective config, endpoint validation, metadata check, consented capability probe, rotation, deletion, and diagnostics. | Can a new user configure a route without understanding protocol internals or exposing a key? |
| Retry and failover | Essential but constrained | One admission owner, reservations, route specific retry rules, idempotency, circuit breaking, and uncertain state. | Can a disconnect after dispatch avoid duplicating a provider call or external side effect? |
| TUI | Core product surface | Conversation, timeline, workspace, evidence, change, approvals, diff, replay, and recovery projections over the host journal. | Does terminal cleanup, resize, paste, Unicode, dumb output, and reconnect work across supported platforms? |
| Headless JSON | Essential integration surface | Stable schemas, machine readable events, explicit exit states, no UI only authority. | Can CI inspect and act on the same evidence and terminal states as the TUI? |
| Hooks and skills | Suitable | Declarative prompt and lifecycle extensions with trusted scopes, capability declarations, versions, and failure policy. | Can a hook fail or be removed without creating an invisible execution path? |
| MCP | Suitable integration | Per server identity, tool grants, transport limits, prompt injection handling, observed I/O, and external target policy. | Can an untrusted server obtain or exercise only the capabilities it was granted? |
| Browser and visual tools | Suitable for coding tasks | Isolated browser session, read only default, explicit interaction approval, target identity, screenshot/PDF evidence, and cleanup. | Can browser state changes and uploads be attributed, bounded, and recovered? |
| Plugins | Suitable with process isolation | Supervised process protocol first. WASM only after runtime, resource limits, ABI versioning, and capability enforcement qualify. Dynlink only for trusted in process code. | Can an extension be revoked or crash without taking authority or corrupting the journal? |
| Worktrees and managed jobs | Suitable | Worktree leases, host identity, publication policy, validation receipts, cleanup, and reconnect. | Can concurrent jobs avoid foreign dirt, stale publication, and hidden ownership? |
| No public SDK | Correct initial choice | Stable JSON and event schemas are the integration surface. Internal OCaml packages can evolve until an external consumer justifies a public API. | Do schemas remain versioned and useful without prematurely freezing internal modules? |
| Local diagnostics without telemetry | Suitable | Structured local logs, receipts, timing, resource counters, and explicit export. | Are diagnostics useful while redacting prompts, keys, private files, and provider payloads? |
| Evaluation and release qualification | Essential | Frozen tasks, paired runs, fault injection, platform matrices, security review, reproducible artifacts, rollback, and clean machine smoke. | Does every advertised feature have a retained receipt on every claimed platform? |

## Findings that change the implementation

### The full feature set needs one authority model

The complete system is suitable when every feature becomes a command, a host
admission, an observed result, and a journal settlement. This applies equally to
a file write, subagent spawn, memory promotion, MCP call, browser upload, formal
engine run, worktree publication, and provider retry. The feature families should
not each invent their own permission or evidence semantics.

### Evidence should be strict where the user asks for certainty

The product should show model suggestions and ordinary observations quickly.
The evidence reducer becomes strict for claims that the user or workflow marks
as validated, reviewed, or verified. This preserves the product's truthfulness
without turning every explanation into a verification job.

### The complete feature set needs multiple mutation modes

Direct guarded edits, isolated worktrees, and verification candidates solve
different problems. Treating one as universal would either slow ordinary edits,
expose risky work, or make verification hard to compare. They share the write
fence and receipt schema while keeping user visibility different.

### Memory is part of the product, not an unbounded prompt cache

Memory earns its place only when it has provenance, scope, validity, correction,
and deletion. A memory system without those controls would undermine the
repository and evidence model. The governed memory design is suitable and should
remain in the product plan.

### Verification is more than tests, but tests remain a core profile

The formal and polyglot verification program is suitable for the product's
long-term goal. It must coexist with ordinary project tests, builds, linters,
formatters, compiler diagnostics, and language server checks. The user should
see which oracle ran and what it establishes. No oracle family should be
silently substituted by another.

### Integration features are suitable when they remain optional capabilities

MCP, browser tools, plugins, and CLI bridges add real coding value. They should
be installed, enabled, and granted through the same host capability system. A
route or extension being unavailable reduces coverage and appears in the run.
It does not change the core claim semantics.

## Recommendation

Keep the full feature set. Change the implementation contracts in this review,
then build and qualify the feature families in dependency order. The best
Laccolith is a single host with one journal, one command protocol, one evidence
model, and many independently qualified capabilities.
