# Product vision

## Product identity

Laccolith is a local coding environment that places the agent’s actions inside
an inspectable execution model. It does not host inference, sell model access,
or proxy provider calls. Users configure their own providers and keys. The
local process owns repository context, tool execution, changes, validation,
evidence, and recovery.

The product is designed around a distinction that ordinary coding agents often
blur. A model can propose a fact, a tool can report an observation, a verifier
can establish a bounded result, and a reviewer can approve a change. Those are
different events with different authority.

## The default turn

1. The host identifies the workspace, selected revision, trust policy, and
   current dirty state.
2. The context compiler retrieves relevant instructions, repository structure,
   memory, and prior evidence under a bounded budget.
3. The agent proposes an investigation or edit plan.
4. The host interprets requested effects and checks capabilities before each
   effect runs.
5. The host selects direct guarded editing or an isolated candidate mode and
   binds proposed changes to an immutable basis.
6. Validation runs in an admitted toolchain profile with explicit limits when
   the task asks for a check.
7. The evidence reducer classifies requested claims. Ordinary explanations can
   remain unverified, while validation and verification claims require the
   appropriate receipts.
8. The user sees the decision, the receipts supporting it, the active mutation
   mode, and the exact paths changed.

The agent can continue after an inconclusive result. It cannot turn a missing
receipt into a successful claim by changing the wording of its response.

## Interaction model

The TUI combines a conversation pane with four persistent projections. It starts
with a policy-selected read allowance. It asks for approval when a run crosses
into writes, process execution, remote network targets, credential use, or
publication. The user can change these defaults per workspace.

The user sees whether a response is unverified, observed, validated, reviewed,
or verified. The strict evidence view appears when a task requests a claim that
needs validation or verification.


- **Run timeline** shows effects, waits, retries, cancellations, and checkpoints.
- **Workspace view** shows selected roots, dirty paths, worktrees, and trust.
- **Evidence view** shows claims, supporting receipts, gaps, contradictions, and
  replay actions.
- **Change view** shows candidate diffs, review state, validation state, and
  publication history.

The user can collapse detail without losing the underlying event stream. A
headless JSON mode exposes the same events and uses the same reducers.

## Built-in roles

- **Scout** gathers structure and relevant source without mutating files.
- **Planner** turns a request into bounded steps and declared effects.
- **Implementer** proposes and applies edits through the mutation broker.
- **Verifier** runs declared checks and records evidence.
- **Investigator** compares revisions, generates bounded hypotheses, and keeps
  failed attempts as replayable history.
- **Reviewer** checks current postimages and evidence before publication.
- **Archivist** extracts durable lessons through the governed memory outbox.

Roles are ordinary definitions interpreted by one run engine. Each role declares
its tools, context policy, evidence obligations, and authority limits. A role can
be prompt-driven or programmatic, but prompt text does not create authority.
Subagents use the same roles with bounded child context, authenticated task
identity, and typed result handoff.

## Product principles

1. **Evidence is first class.** Every important conclusion has a traceable
   basis and explicit coverage.
2. **Effects are visible.** Provider calls, reads, writes, process launches,
   approvals, and checkpoints are typed host operations.
3. **Mutation is conditional.** A proposal is not permission, and a stale basis
   cannot be applied.
4. **Incomplete is honest.** Unsupported tools, missing cleanup, partial runs,
   and contradictory results remain visible.
5. **The TUI and headless mode share one engine.** UI projections never create
   execution authority or alter claim semantics.
6. **The durable boundary is data.** Commands, results, admissions, and journal
   events are versioned values. Process-local continuations are implementation
   details.
7. **The full product earns complexity through gates.** Semantic memory,
   subagents, formal verification, remote MCP, browser tools, worktrees, and
   plugins are built behind explicit authority, recovery, and qualification
   contracts.

