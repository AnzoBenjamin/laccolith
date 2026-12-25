# Ocamlbuff implementation plan

## Goal

Build a separate OCaml 5 coding CLI that preserves Openbuff’s strongest safety,
verification, memory, and retrieval contracts while making typed effects,
capabilities, and evidence the center of the implementation.

## Phase 0 — Prove the language and host boundary

Deliver a minimal headless executable with:

- `openbuff.json`-style provider configuration
- one OpenAI-compatible streaming request
- one Anthropic-compatible streaming request
- cancellation and timeout
- one read tool and one process tool
- one structured JSON event stream
- one durable checkpoint and restart reconstruction

Acceptance requires real provider-compatible fixtures, a deterministic fake
provider, cancellation with child cleanup, and an unavailable path when the
required host capability is absent.

## Phase 1 — Pure core and typed effects

Implement IDs, digests, workspace identity, tool GADTs, error variants,
capability scopes, effect declarations, event schemas, and the canonical
evidence reducer. Add property tests and an independent model comparison.

Do not connect the reducer to UI or storage until its decision table covers
positive, negative, stale, contradictory, incomplete, and unavailable cases.

## Phase 2 — Workspace authority and deterministic edits

Implement read snapshots, content digests, scoped capabilities, conditional
writes, multi-file transactions, cooperative writer admission, external change
detection, crash recovery, symlink/FIFO controls, protected paths, and exact
postimage receipts.

Acceptance requires race fixtures with cooperating and external writers,
restart during each transaction stage, and zero writes for stale admission.

## Phase 3 — Toolchain verification

Implement the TV-01 through TV-04 foundation as OCaml contracts and host
services. Add candidate staging, two-revision comparison, process ownership,
bounded output, environment scrubbing, platform isolation profiles, and
content-addressed evidence.

Port the bounded investigation and witness replay ideas from TV-22 and TV-32.
Keep formal tools external and record their exact identities and inputs.

## Phase 4 — Repository intelligence and memory

Implement path and metadata indexing first, then structural parsing, imports,
graph queries, incremental generations, language producer receipts, and durable
memory projections. Keep source access and execution authority separate.

Use a portable baseline implementation before introducing native parser workers.
Each acceleration needs equivalence receipts against the baseline.

## Phase 5 — Agent runtime and built-in roles

Implement live, replay, and deterministic handlers over the same agent effects.
Port scout, planner, implementer, verifier, investigator, reviewer, and
archivist roles. Load Markdown agent definitions with typed metadata and scope.

Subagents receive authenticated task IDs and return typed reports. Their text
does not create authority. Skills can register prompt guidance and hooks only
after workspace trust is established.

## Phase 6 — TUI and headless automation

Build the TUI after the headless engine has stable event contracts. Provide a
conversation pane, timeline, workspace pane, evidence pane, change pane,
approval prompts, diff review, plan commands, and replay navigation.

The headless mode emits the same versioned events and receipts. No UI-only
execution path is allowed.

## Phase 7 — Plugin and integration surface

Add MCP client and server support, reviewed agent plugins, a deterministic WASM
ABI where justified, language server producers, and editor integration. Each
extension receives explicit capabilities and has an observed input/output
receipt.

## Phase 8 — Qualification and release

Run paired BuffBench-style tasks against a frozen baseline. Measure completion
quality, stale-write refusal, recovery, latency, memory, binary size, startup,
and evidence completeness. Qualify Linux, macOS, and Windows independently.

Only then remove temporary compatibility paths and publish standalone binaries.

## Stop conditions

Pause the migration if any of these occur.

- The provider vertical slice cannot stream and cancel reliably.
- A platform cannot enforce its advertised isolation profile.
- Stale basis detection cannot guarantee zero writes in the tested race.
- Durable recovery cannot distinguish settled from uncertain effects.
- The evidence reducer diverges across live, replay, and headless paths.
- The TUI requires a separate execution model.

