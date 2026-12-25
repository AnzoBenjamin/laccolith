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
