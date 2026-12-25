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
5. Candidate changes are staged against an immutable basis.
6. Validation runs in an admitted toolchain profile with explicit limits.
7. The evidence reducer classifies the result. It can return verified,
   disproved, inconclusive, blocked, or unavailable.
8. The user sees the decision, the receipts supporting it, and the exact paths
   changed.

The agent can continue after an inconclusive result. It cannot turn a missing
receipt into a successful claim by changing the wording of its response.

## Interaction model

The TUI combines a conversation pane with four persistent projections.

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
- **Reviewer** checks the live postimages and evidence before publication.
- **Archivist** extracts durable lessons without granting execution authority.

Roles are ordinary agent definitions interpreted by the same effect runtime.
They can be prompt-driven, pure programmatic modules, or reviewed plugins.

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

