# Product vision

## Product identity

Laccolith is a local-first, BYOK coding CLI built on an **OCaml 5 + Zig** native
executable that places the agent's actions inside an inspectable execution
model. It does not host inference, sell model access, or proxy provider calls.
Users configure their own providers and keys. The local process owns repository
context, tool execution, changes, validation, evidence, and recovery.

The product is designed around a distinction that ordinary coding agents blur.
A model can propose a fact, a tool can report an observation, a verifier can
establish a bounded result, and a reviewer can approve a change. Those are
different events with different authority.

## The multi-step turn

A session consists of turns, each containing one or more model steps and tool
batches (`Session -> Turn -> Step -> Command / Attempt`):

1. The host identifies the workspace, selected revision, trust policy,
   hierarchical instruction files (`AGENTS.md` / `CLAUDE.md`), and dirty state.
2. The prefix-stable context compiler assembles the immutable session prefix
   (system prompt, role, tool schemas, trusted instructions), append-only
   transcript, and volatile suffix (dirty state, index freshness, evidence
   status) under a counted token budget so BYOK prompt caching stays warm.
3. Across one or more steps, the agent inspects files (`read_file`, `glob`,
   `grep`), proposes structured edits (`edit_file` search/replace or anchored
   patches), or requests bounded commands (`run_command`).
4. The host interprets requested commands through an explicit pure state
   machine, checks capabilities and shell AST permission rules before each
   effect runs, and handles mixed-approval parallel batches cleanly.
5. The host resolves structured edits against the active read snapshot into
   exact `(preimage_digest, postimage_bytes)` pairs, selects direct guarded
   editing or an isolated worktree, and commits through the write fence.
6. Validation runs in an admitted toolchain profile with explicit limits when
   the task asks for a check.
7. The pure evidence reducer classifies requested claims. Ordinary explanations
   can remain unverified, while validation, review, and verification claims
   require the appropriate receipts.
8. The user sees the decision, supporting receipts, active mutation mode,
   cache/cost accounting, and exact paths changed.

The agent can continue after an inconclusive result. It cannot turn a missing
receipt into a successful claim by changing the wording of its response.

## Interaction model

The TUI uses a single conversation column with a pinned plan, one command
history row and a compact usage display. Open the full plan with `Ctrl+T`,
inspect captured results with `Ctrl+O` or browse the journal with `Ctrl+B`.
Each task links to its recorded changes, commands and verification receipts.
Review mode lets the user shape a plan before execution. A plan can change
as work proceeds, with stable task IDs across moves, forks and resume.
Inline approvals and independent verification receipts keep proposed work,
observations and verified outcomes distinct. See
[tui-design.md](architecture/tui-design.md).

It starts with a policy-selected read allowance and asks for approval via a
non-jarring inline approval bar (`[y] Allow once`, `[a] Always` for eligible
live-session scopes, `[d] Full diff`, `[n] Deny with feedback`) when a
run crosses into writes or process execution. `/revoke` clears repeat decisions.
Publication and discard are always reviewed separately.

Daily-driver interaction features include:

- **Mouse and keyboard navigation** pairs clicks and wheel scrolling with
  explicit shortcuts. Pointer motion leaves the view unchanged. The
  `Ctrl+K` palette presents a moving window of matching actions.
- **Craft-grade polish:** Synchronized-output (`CSI ? 2026`) 60fps diff
  rendering, 3-tier custom glyph packs (Nerd Font / Unicode Precision / ASCII),
  `tree-sitter` syntax highlighting + word-level inline diffs, and OSC 11
  light/dark adaptive themes with `NO_COLOR` and `TERM=dumb` support.
- **Mid-run steering & interrupt:** press `Esc` to cancel an active stream or
  child process, or queue a steering message without losing settled steps.
- **Safe rollback & branching:** `/undo` compensates a guarded file change
  using its receipt, with conflict detection. `/rewind` changes conversation
  context only; `/fork` branches history without inheriting live grants.
- **Fast input ergonomics:** `@file` fuzzy completion, clipboard/file image
  attachments, large-paste collapsing, `Ctrl+G` `$EDITOR` handoff, `!cmd` local
  shell escape, and Unix stdin piping (`git diff | laccolith -p -`).
- **Quiet, high-signal evidence:** ordinary prose stays clean without noisy
  banners; observations appear as subtle metadata lines; checks and claims
  display crisp color-independent pills (`verified`, `validated`, `incomplete`,
  `stale`, `uncertain`) expandable in one click or keystroke.

The four Inspector Drawer projections are:

- **Timeline** shows steps, commands, waits, retries, cancellations, and
  checkpoints.
- **Changes** shows diffs, preimage/postimage receipts, review state,
  validation state, and publication history.
- **Evidence** shows claims, supporting receipts, gaps, contradictions, and
  replay actions.
- **Workspace** shows selected roots, dirty paths, worktrees, and trust.

The user can collapse detail without losing the underlying event stream. A
headless JSON mode exposes the same events, uses the same reducers, and emits
stable machine-readable exit codes (`0` success, `1` runtime/provider error,
`2` usage/config error, `3` approval blocked in headless mode, `4` verification
failed, `5` cancelled, `6` uncertain unsettled effect).

The conversation is the primary view. Timeline, workspace, evidence, and
change views open as focusable drawers or replace the conversation area during
review. The default status bar stays compact and shows repository, route,
model, run state, mutation mode, context fill, and cost signal. Cache details,
provider diagnostics, and full receipt graphs open on demand.

Approval cards show the exact effect, paths or target, command, credential
scope, mutation mode, cost signal, expiry, retry behavior, and policy reason.
Change cards show the diff, basis, preimage, postimage, validation, conflicts,
undo, and publication actions. Recovery cards distinguish resume, replay,
reexecute, inspect, and reconcile so the user can choose the operation that
matches their intent.

## Built-in roles

- **Scout** gathers structure and relevant source without mutating files.
- **Planner** turns a request into bounded steps and declared effects.
- **Implementer** proposes and applies edits through the mutation broker.
- **Verifier** runs declared checks and records evidence.
- **Investigator** compares revisions, generates bounded hypotheses, and keeps
  failed attempts as replayable history.
- **Reviewer** checks current postimages and evidence before publication.
- **Archivist** extracts durable lessons through the governed memory outbox.

Roles are ordinary definitions interpreted by one pure run state machine. Each
role declares its tools, context policy, evidence obligations, and authority
limits. Prompt text never creates authority. Subagents use the same roles with
bounded child context, authenticated task identity, and typed result handoff.
The target [orchestration contract](architecture/orchestration.md) composes
small task reducers under a supervisor. Child admission, report receipt, cleanup,
settlement and parent join are distinct. Child budgets are allocations from the
parent; unresolved effects and spending survive cancellation. Independent reads
may overlap after qualification, while direct writes and arbitrary commands
serialize against workspace access. Concurrent editing uses separate worktrees
with independently reviewed publication.

## Product principles

1. **Evidence is first class.** Every important conclusion has a traceable
   basis and explicit coverage.
2. **Effects are visible.** Provider calls, reads, writes, process launches,
   approvals, and checkpoints are typed host commands and journal events.
3. **Mutation is conditional.** A proposal is not permission, and a stale basis
   cannot be applied.
4. **Incomplete is honest.** Unsupported tools, missing cleanup, partial runs,
   and contradictory results remain visible.
5. **The TUI and headless mode share one engine.** UI projections never create
   execution authority or alter claim semantics.
6. **The durable boundary is data.** Commands, results, admissions, and journal
   events are versioned values driven by an explicit pure state machine.
7. **Dogfood early, earn complexity through gates.** Deliver a fast, usable
   single-agent CLI with guarded edits and TUI in Milestone 1, then earn
   formal verification, repository graphs, semantic memory, subagents, MCP,
   browser tools, worktrees, and plugins behind explicit qualification gates.
