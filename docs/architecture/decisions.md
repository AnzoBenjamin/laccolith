# Architecture decisions

## ADR-001 — OCaml 5 is the product language

**Decision**

Use OCaml 5 for the host, agent runtime, verification core, storage adapters,
and TUI. Keep external engines in their native languages and access them through
admitted subprocess or WASM profiles.

**Drivers**

- Typed effects match the agent and host interaction model.
- GADTs and private modules make tool and capability protocols explicit.
- Pure reducers are compact and exhaustively checked.
- Eio provides direct style concurrency, cancellation, process, filesystem, and
  network abstractions.

**Alternatives considered**

- Rust offers stronger resource and platform safety with a broader systems
  library base.
- A polyglot TypeScript/Rust design can ship sooner but retains protocol and
  packaging duplication.
- Swift offers strong structured concurrency but has less uniform desktop
  systems support.

**Why chosen**

The new product values a unified typed model for agent effects, capabilities,
evidence, replay, and deterministic testing. The missing host packages are
acceptable only if the early vertical slices prove that platform bindings and
distribution can be made reliable.

**Consequences**

- The project must fund and test its own native bindings.
- The TUI and provider layer cannot be postponed until the end of the project.
- Effect continuations remain process-local, so durable checkpoints need event
  reconstruction.
- The language choice is revisitable if the platform acceptance gates fail.

**Follow-ups**

- Build the headless provider and tool vertical slice.
- Validate Eio cancellation and child cleanup on each target OS.
- Select the SQLite, HTTP, terminal, tree-sitter, and OAuth packages only after
  runnable probes.

## ADR-002 — Evidence is a first class product surface

**Decision**

Every verified claim has a typed evidence graph and a reducer decision. The TUI
shows evidence gaps and contradictions directly.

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
OpenAI compatibility, local native APIs, routers, and CLI bridges as separate
route profiles. Normalize events after route-specific decoding and retain the
route's observed capability report.

**Drivers**

- Similar endpoint labels do not imply the same stream, history, tool, or
  retention semantics.
- Anthropic's compatibility layer documents feature loss relative to native
  Messages.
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

- OpenAI and Anthropic document environment or secret-manager use and key
  rotation practices.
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
the boundary between pure run logic and the host. Custom OCaml effects may be
used inside the live interpreter but are not the persistence, replay, plugin, or
headless protocol.

**Drivers**

- Effect continuations are process-local.
- Eio already provides an effect-based I/O runtime.
- Durable recovery and schema migration need inspectable data.
- GADTs are valuable internally but awkward as an external versioned format.

**Consequences**

- The core has explicit protocol types and migration tests.
- Replay, resume, and reexecute are separate operations.
- The live interpreter can remain direct style without making continuations a
  recovery mechanism.

## ADR-006 — Evidence has levels and strict verification is opt-in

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

Use guarded in place edits for ordinary approved changes. Use isolated managed
worktrees or overlays for risky, multi file, and experimental work. Keep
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
product target. Build them in stages behind the same versioned command,
capability, journal, and evidence contracts.

**Drivers**

- These features are part of the intended coding CLI, not optional examples.
- They have different failure modes and need independent support gates.
- A feature can be staged without creating a private execution path.

**Consequences**

- The roadmap is longer and each feature family has its own acceptance matrix.
- Subagents, memory, extensions, and formal tools cannot bypass the host.
- The first working loop provides the foundation. Later gates prove the richer
  features against the same contracts.
