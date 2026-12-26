# Production workplan

This plan takes Laccolith from a research kernel to a production coding CLI.
It assumes a single native OCaml executable, local BYOK provider calls, and no
public SDK in the first product release.

The work is ordered around the parts that can invalidate the product choice.
The provider and host vertical slice comes first. The TUI and advanced agents
come after the execution contracts are stable. Every phase has a runnable gate.

## Production definition

Laccolith is production grade when all of the following are true.

- A new user can install the binary, configure a provider, trust a workspace,
  run a task, inspect the resulting diff, and resume an interrupted session.
- The CLI never presents a model assertion, tool stdout, stale artifact, or
  incomplete run as verified evidence.
- A stale or conflicting edit basis produces zero target writes in the tested
  admission races.
- Every child process owned by a run has a bounded lifetime and an explicit
  cleanup outcome.
- Live, replay, headless, and deterministic test paths share the same event and
  decision semantics.
- Supported platforms independently pass their filesystem, process, terminal,
  provider, and packaging qualification suites.
- A failed, cancelled, or uncertain effect can be inspected and reconciled
  after restart without silently repeating an external side effect.
- Release artifacts are reproducible, checksummed, documented, and smoke tested
  from a clean machine.

Before Phase 1, record the exact support matrix, security assumptions,
performance targets, provider list, retention policy, and release channels in a
versioned product requirements document. These choices must not remain implicit
in implementation work.

## Full product delivery bands

The complete feature set is the production target. Delivery bands describe
construction order and dependency boundaries. A feature moves from planned to
scaffolding, working integration, accepted capability, and shipped only after
its own evidence gates pass.

### Band A — Host and authority foundation

Build the pure command and event model, Eio host, provider routes, workspace
identity, trust policy, guarded direct edits, isolated workspaces, durable
journal, recovery, process supervision, and headless JSON surface.

### Band B — Agent and repository intelligence

Build the full role model, subagents, context compiler, compaction, retrieval
baseline, structural and graph index, memory records, semantic memory
promotion, and TUI projections over the same host journal.

### Band C — Verification and external engines

Build project validation profiles, toolchain verification plans, candidate
staging, comparison, bounded investigation, witness replay, formal adapters,
polyglot profiles, and evidence qualification. Each external engine has an
independent support row and host receipt.

### Band D — Extensions and managed collaboration

Build hooks, skills, MCP, browser and visual tools, supervised plugins, WASM
where justified, editor integration, language server producers, worktree
leases, managed jobs, publication, import, and export.

### Band E — Qualification and release

Qualify every advertised feature and host independently through security,
recovery, fault injection, performance, compatibility, packaging, and clean
machine release gates.

The bands are sequencing constraints. They do not authorize dropping a product
capability when a band is hard. A difficult feature remains planned with an
honest maturity state until its own acceptance gate passes.

## Workstream layout

The repository should converge on these libraries and one executable.

```text
laccolith-core       pure domain types, IDs, paths, digests, errors, reducer
laccolith-effects    typed effect declarations and handler contracts
laccolith-host       workspace authority, files, processes, isolation, trust
laccolith-store      SQLite event log, projections, migrations, recovery
laccolith-provider   BYOK config, streaming providers, OAuth, retry policy
laccolith-index      repository metadata, structure, graph, generations
laccolith-verify     plans, staging, receipts, comparison, investigation
laccolith-agents     built-in roles, prompts, subagents, context compiler
laccolith-tui        terminal state, rendering, input, approvals, projections
bin/laccolith        CLI entrypoint and command routing
```

The pure libraries must not import terminal, provider, or filesystem modules.
The host must not receive authority from model supplied strings. The TUI must
consume events and issue commands through the same host interface as headless
mode.

## Phase 0 — Product contract and repository foundation

### Deliverables

- Define the product name, configuration file, state directory, command names,
  supported operating systems, minimum OS versions, and release channels.
- Define the local-only and BYOK threat model. List what may leave the machine,
  which provider calls are allowed, and what is never uploaded.
- Establish a Dune workspace with separate libraries, an executable, formatting,
  linting, documentation, and test commands.
- Add CI for the supported OCaml compiler versions and every target platform.
- Add reproducible build metadata, dependency lock policy, generated version
  information, and a clean checkout build.
- Choose package candidates through small runnable probes for Eio, SQLite,
  HTTP/SSE, JSON, terminal UI, process control, OAuth, parser bindings, and
  extension runtimes. Each candidate enters its own qualification gate before
  the feature that depends on it is marked working.

### Gate P0

The repository builds from a clean checkout on every target host. The binary
prints version and capability information. CI can distinguish a build failure,
an unavailable platform feature, and a skipped test. No production feature is
allowed to depend on an unqualified package choice.

## Phase 1 — Pure kernel and versioned protocol

### Deliverables

- Define abstract types for workspace, project, run, actor, task, path, digest,
  revision, operation, capability, artifact, receipt, claim, and evidence.
- Define versioned command and result ADTs. Use small internal GADTs only where
  request/result coupling is erased before persistence.
- Define explicit result states: success, failed, blocked, incomplete,
  unavailable, cancelled, and uncertain.
- Define the versioned event envelope used by live, headless, replay, and TUI
  paths. Include schema version, causality, owner, timestamps, and digests.
- Define typed errors by subsystem. Keep user display text separate from stable
  error identity and recovery instructions.
- Implement the pure evidence reducer and decision table.
- Add property tests for reducer invariants and serialization round trips.

### Gate P1

The reducer has positive, negative, stale, contradictory, incomplete, and
unavailable cases. Live projections and JSON projections produce identical
decisions from identical event inputs. A small independent model or decision
table catches planted omissions in freshness, scope, and coverage checks.

## Phase 2 — Host vertical slice

### Deliverables

- Build the live effect handler on Eio with switches, cancellation, deadlines,
  bounded output, and structured process ownership.
- Implement provider configuration loading with secret redaction and explicit
  trust boundaries.
- Implement native OpenAI Responses and Anthropic Messages routes plus one
  qualified local or router route behind a normalized typed interface. Keep
  OpenAI Chat, compatibility routes, and CLI bridges separate with their own
  decoder and fixtures when they enter qualification.
- Implement a deterministic fake provider and a local HTTP fixture server.
- Implement `read_file` and `run_process` with workspace scoping and JSON events.
- Implement the initial append-only journal for admissions, results, checkpoints,
  and artifact references. The full projection store follows in Phase 4.
- Implement one checkpoint event, restart reconstruction, and an explicit
  uncertain-effect state.
- Provide a headless command that streams events without the TUI.

### Gate P2

On each supported host, a headless run can stream a response, read a file, run a
bounded command, cancel the run, clean up its child process, and resume from a
checkpoint. Provider failures, malformed streams, timeouts, and missing host
capabilities produce structured outcomes.

Do not begin the full agent port until this gate passes. It is the proof that
OCaml and the selected host libraries can support the product’s basic loop.

## Phase 3 — Workspace authority and edit transactions

### Deliverables

- Canonicalize workspace roots and bind every operation to a workspace identity.
- Implement whole-file and scoped read snapshots with content digests.
- Issue abstract read capabilities with path, scope, run, generation, and basis.
- Implement exact conditional create, update, delete, move, and no-clobber
  operations.
- Make direct guarded edits the default mutation mode. Use isolated worktrees
  or overlays for explicitly risky or multi-file tasks.
- Extend the initial journal into a cooperative mutation broker and durable
  operation journal. Do not start a mutation without a journal admission.
- Implement multi-file transaction preflight, commit, rollback, and recovery.
- Recheck generation, bytes, path identity, and approval at the write fence.
- Add symlink, FIFO, hardlink, directory replacement, permission, and external
  editor controls.
- Keep foreign editor changes visible as conflicts rather than absorbing them
  into the agent’s ownership.

### Gate P3

Race fixtures cover cooperating writers, external writers, stale reads, changed
dependencies, crashes at every transaction stage, and restart during recovery.
The stale and revoked cases perform zero target writes. Every successful commit
has an exact postimage receipt. Ambiguous writes remain uncertain until the
operation identity is reconciled.

## Phase 4 — Durable store and event recovery

### Deliverables

- Qualify the SQLite binding and migration mechanism selected for the initial
  journal.
- Implement an append-only event source with atomic event and artifact refs.
- Add projections for runs, effects, workspaces, capabilities, changes,
  approvals, receipts, claims, and errors.
- Add crash repair, idempotency, orphan cleanup, bounded retention, and schema
  migration receipts.
- Store large artifacts by content address with private access selectors.
- Redact credentials and sensitive environment values before persistence.
- Implement session listing, resume, inspect, export, and deletion.

### Gate P4

Kill and restart tests preserve event order, do not duplicate settled effects,
and leave uncertain effects explicitly marked. A migration rehearsal covers an
older database, interrupted migration, rollback, and recovery. Deleting a
session removes authorized payloads while retaining only the documented
redacted tombstone or audit reference.

## Phase 5 — Toolchain verification and evidence

This phase ports the strongest ideas from Openbuff’s toolchain-verification
program. The implementation must preserve its distinction between scaffolding,
working integration, accepted capability, and shipped capability.

### Deliverables

- Define versioned verification plans, nodes, attempts, artifacts, claims,
  witnesses, comparisons, decisions, and live receipts.
- Implement typed DAG validation for composite and polyglot plans.
- Admit external tools with exact cwd, argv, environment, executable identity,
  deadline, output bounds, process ownership, and cleanup observation.
- Implement candidate staging from an immutable input manifest.
- Implement baseline/candidate execution and same-scope comparison.
- Implement evidence coverage, freshness, revocation, contradiction, and
  unresolved-obligation handling.
- Implement bounded investigation with budgets, hypotheses, revisions,
  checkpoints, and restart reconciliation.
- Implement witness reduction and executable replay against the system under
  test.
- Keep Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle, and target compilers external.

### Gate P5

A real compiler or test fixture can produce a receipt, a planted stale artifact
  is rejected, a skipped input blocks the dependent claim, and a missing tool
  produces unavailable rather than success. The same claim decision is visible
  in headless JSON, the TUI, the session store, and the agent context.

## Phase 6 — Repository intelligence

### Deliverables

- Implement path and metadata indexing with ignored paths and bounded file
  discovery.
- Add structural outlines for the initial supported language set.
- Add language-aware import extraction and conservative resolution.
- Build a content-addressed index generation with incremental updates and watch
  invalidation.
- Add path, symbol, import, text, script, documentation, and graph queries.
- Return generation identity, match evidence, unresolved closure, and freshness
  state with every query.
- Add trusted language-server or compiler producers only after the baseline
  index is correct.
- Add query caches keyed by normalized query and workspace generation.

### Gate P6

Repeated queries over unchanged input return equivalent results. Edits and
  watcher gaps invalidate the affected generation. A missing parser or language
  tool is shown as partial coverage. The index never grants edit authority.

## Phase 7 — Agent runtime, context, and memory

### Deliverables

- Implement agent computations over versioned commands and explicit host
  results. Local effects may be used inside the live interpreter.
- Add live, replay, and deterministic interpreters without separate agent logic.
- Add prompt loading with trusted scopes, tool declarations, role metadata, and
  versioned built-in prompts.
- Implement planner, implementer, and verifier responsibilities first. Keep
  scouting as a planner mode and review as a policy step.
- Add context budget accounting, pinned control state, retrieval caching, and
  bounded compaction.
- Store recoverable session records and explicit pinned notes, then add semantic
  memory extraction through the same governed record and invalidation model.
- Add subagents after single-run authority and recovery are stable, using the
  same command, budget, cancellation, and evidence contracts.

### Gate P7

The agent can complete a read-only task, an edit task, and a failed validation
task through the same command interpreter. Replay consumes recorded results,
resume reconciles unsettled admissions, and reexecute creates a new attempt.
Compaction retains control state, active obligations, and pinned evidence refs.

## Phase 8 — Provider completeness and external tools

### Deliverables

- Complete the explicit provider profiles and dialects described in
  `docs/research/provider-protocols.md`. Compatibility labels alone are not
  sufficient for a production integration.
- Add ChatGPT/OAuth only after token storage, refresh, revocation, and failure
  behavior are explicitly specified.
- Implement retries and failover under one admission owner with durable
  reservations and no duplicate external side effects.
- Add provider capability catalogs with exact route and model identity.
- Add route-specific provider profiles and capability fixtures.
- Implement hooks and skills with trust, scope, lifecycle, and failure policy.
- Keep MCP, browser, and visual tools behind their external target admission
  and extension supervision gates while the host foundation is being built.

### Gate P8

Provider route fixtures cover malformed messages, partial streams, disconnects,
duplicate events, cancellation, retry, and credential redaction. MCP and other
remote extension fixtures are required when those extension capabilities are
being qualified.
An untrusted extension cannot obtain tools outside its grant. Remote side
effects require an explicit target and are never silently retried after
uncertain completion.

## Phase 9 — TUI and CLI experience

### Deliverables

- Implement the TUI over the same event stream used by headless mode.
- Provide conversation, run timeline, workspace, evidence, and change views.
- Add diff review, approval prompts, plan controls, inspect and replay views.
- Add slash commands for plan, inspect, run, verify, investigate, review,
  replay, context, provider, trust, and worktree.
- Add terminal resize, paste, interrupt, scrollback, and long-output handling.
- Add noninteractive commands for CI and scripts with stable JSON schemas.
- Add accessibility basics: keyboard navigation, readable status labels,
  color-independent state, and plain output mode.

### Gate P9

The TUI does not introduce a second execution path. Every action can be traced
to the same event and receipt stream as headless mode. Interactive interrupt,
approval, resize, reconnect, and session resume work on each supported host.

## Phase 10 — Extension and integration surface

### Deliverables

- Define the Markdown/TOML agent and skill format with schema validation.
- Add supervised process extensions before considering a WASM ABI.
- Add a qualified WASM ABI only after runtime, resource, and schema controls are
  proven. Never use Dynlink as the untrusted extension boundary.
- Add language server integrations and editor protocol support through adapters.
- Add worktree coordination and managed jobs after single-workspace recovery is
  stable.
- Provide migration and import tools for selected session and prompt formats.

### Gate P10

Every extension declares inputs, outputs, capabilities, limits, and identity.
The host observes actual reads and writes where the contract requires them.
Removing or disabling an extension leaves the core CLI and stored sessions
usable.

## Phase 11 — Qualification, security, and release

### Deliverables

- Freeze a baseline repository/task corpus and run paired agent evaluations.
- Measure task outcome, evidence completeness, stale-write refusal, recovery,
  cancellation, startup, latency, memory, binary size, and index freshness.
- Qualify Linux, macOS, and Windows independently. Do not infer platform status
  from another host.
- Run threat-model review for prompt injection, path traversal, symlink races,
  credential exposure, malicious MCP servers, plugin escape, and log leakage.
- Produce release binaries, checksums, signatures, manifests, SBOM/license
  records, and clean-machine smoke receipts.
- Add `laccolith doctor` for installation, provider, trust, platform, and state
  diagnostics.
- Write user guides for configuration, permissions, sessions, evidence,
  plugins, privacy, and recovery.

### Gate P11

The release candidate passes all required platform suites, security controls,
clean-install smoke tests, upgrade and rollback rehearsals, and paired task
evaluation thresholds recorded in the product requirements. Any skipped or
unavailable required capability blocks the release instead of being counted as
passing.

## Cross-cutting engineering rules

### Testing

Use several layers instead of relying on the agent evaluation alone.

- Pure unit and property tests for reducers, parsers, schemas, and state
  machines.
- Integration tests for SQLite, providers, process ownership, file authority,
  and index generations.
- Fault injection for cancellation, crash points, partial writes, disconnects,
  stale bases, and missing cleanup.
- Pseudo-terminal tests for the TUI and headless equivalence.
- Cross-platform qualification for every advertised host capability.
- Paired end-to-end tasks against a frozen baseline and held-out repositories.

### Observability without telemetry

Local diagnostics should include structured event logs, run receipts, timing
breakdowns, resource counters, and redacted failure reports. Nothing leaves the
machine unless a user explicitly exports it. Diagnostics must never become an
alternate authority path.

### Security

Treat model output, project instructions, repository files, tool stdout, MCP
responses, and imported artifacts as untrusted input. Keep trust, capability,
execution, evidence, and UI display as separate domains. Apply least privilege
to every child process and plugin. Fail closed when enforcement or observation
is missing.

### Release discipline

Each phase lands behind a runnable command or fixture. A schema, adapter,
descriptor, mock, or generated test does not close a feature. Every claimed
capability needs a positive case, a planted negative case, an unavailable case,
and a retained receipt showing which implementation actually ran.

## Recommended sequencing after Phase 2

Once the vertical slice and workspace authority are stable, the following lanes
can proceed in parallel while preserving the gates. They implement the complete
feature set rather than alternate product scopes.

- **Data lane** — store, event recovery, evidence graph, and memory projections.
- **Intelligence lane** — indexing, parsing, generations, and query retrieval.
- **Execution lane** — toolchain admission, staging, comparisons, and
  investigations.
- **Agent lane** — effect runtime, prompts, roles, context, and subagents.
- **Experience lane** — headless commands first, then TUI projections.

The lanes must integrate through versioned core events and capability contracts.
No lane may create a private mutation or evidence semantics.

## Production milestone

The production milestone is the complete product described in
`docs/roadmap/feature-map.md`. A release is ready when the user can configure
BYOK routes, run all built in roles and subagents, inspect and modify a
workspace through direct or isolated modes, retrieve repository intelligence,
run project and formal/polyglot verification profiles, inspect evidence and
memory, use qualified extensions and browser tools, resume or replay sessions,
and automate the same work through headless JSON.

Each feature reports its maturity and host coverage independently. A missing
provider capability, unavailable OS enforcement, incomplete index producer, or
unqualified extension is visible as unavailable or incomplete and cannot be
presented as shipped.

## Research-derived release controls

The production gate also requires the decisions in
`docs/research/technical-gaps-and-decisions.md` and the route details in
`docs/research/provider-protocols.md`.

### OCaml boundary controls

- Keep the pure kernel independent of Eio, HTTP, terminal, and filesystem
  modules.
- Keep all effect continuations process-local. Recovery is always event based.
- Keep domain parallelism behind owned queues or message passing and record
  worker identity in receipts.
- Keep compiler-libs producers versioned and separate from the portable index.
- Treat Dynlink as trusted in-process loading only. Untrusted extensions use a
  supervised process or a qualified WASM boundary.
- Reject `Marshal`, raw polymorphic variants, and unchecked C values at durable
  persistence boundaries.

### Provider drift controls

- Every route has a source manifest with documentation URL, retrieval date,
  API version, adapter version, fixture set, and observed capability digest.
- OpenAI Responses, OpenAI Chat, Anthropic Messages, Anthropic compatibility,
  routers, local native APIs, and CLI bridges cannot share a decoder or a
  capability claim without a route-specific fixture.
- `declared`, `observed`, `effective`, and `unavailable` capability states are
  stored separately. A model catalog or HTTP success response is discovery only.
- Provider state and retention are explicit user-visible settings. A route that
  stores remote state cannot be treated as equivalent to a stateless route.
- Any stream ending after dispatch is uncertain until reconciled. Retry and
  failover are owned by one admission coordinator.

### BYOK quality controls

- Setup separates authentication checks from billable generation probes.
- The effective configuration view identifies every source and shows the data
  destination, retention, route limitations, and cost signal.
- Credential references, redaction, rotation, deletion, endpoint validation,
  and CLI bridge supervision each have positive, negative, and unavailable
  fixtures.
- Provider setup never sends repository content. Capability probes use a small
  synthetic prompt and require user approval when they can consume quota.
