# UI and UX review

Research date: 2026-12-26

## Overall assessment

The interaction model is strong for a coding CLI that values control and
recoverability. The live timeline, evidence levels, exact change receipts,
mid-run steering, undo, branching, headless parity, and visible mutation mode
are better foundations than a chat pane with hidden side effects.

The current design is still a UX specification. There is no implemented TUI in
the repository to validate spacing, keybindings, terminal behavior, or task
completion time. The main design risk is density. A conversation pane, four
persistent projections, a live HUD, approvals, evidence, costs, cache status,
worktree state, and provider state can overwhelm the user's primary task.

## Feature review

| Area | Assessment | UX decision |
|---|---|---|
| Conversation and run timeline | Essential. The user needs a readable account of what the agent is doing. | Keep the conversation as the primary surface. Collapse routine timeline events into action cards and expand details on demand. |
| Workspace, evidence, and change views | Essential for this product's promise. | Keep them as focusable views and drawers. Do not force all four projections onto a narrow terminal at once. |
| Live HUD | Useful for context, cost, route, and mutation mode. Cache hit ratio is too implementation specific for the default view. | Show a compact status bar with route, model, run state, mutation mode, context fill, and cost signal. Put cache details in `/context` or an expanded HUD. |
| Multi step hierarchy | Good internal model. `Session -> Turn -> Step -> Command` gives recovery and inspection a stable structure. | Show the hierarchy as Turn and Step in the normal UI. Reserve Command and Attempt details for expansion. |
| Mid-run steering | High value for coding work. | Keep steering and cancellation distinct. `Esc` should interrupt or open a clear interrupt choice. A queued steering message should use an explicit action so users do not mistake it for cancellation. |
| Mixed approval batches | Necessary when parallel tools have different risk. | Group approvals by risk and show exact effects, paths, targets, command, credential use, cost estimate, and expiry. Approve safe items independently from blocked or high risk items. |
| Direct guarded edits | Excellent default if the preview is clear. | Show the diff, mutation mode, basis status, and write scope before approval. After applying, show the postimage receipt and any conflict. |
| Isolated worktrees | Valuable for risky work and verification. | Make the active workspace root and publication target visible at all times. A worktree must never feel like an invisible branch of the session. |
| `/undo` | Useful for direct edits. | Preview the exact files and preimages being restored. Refuse or explain conflicts when bytes changed outside Laccolith. |
| `/rewind` | Useful, but easy to misunderstand. | Define it as session state rewind. State clearly whether workspace bytes, journal state, provider state, or memory are affected. |
| `/fork` | Strong for comparing approaches. | Show whether the fork creates a conversation branch, workspace copy, worktree, or all three. Give it a visible branch name and parent checkpoint. |
| `!cmd` shell escape | Good daily driver feature. | It must use the same host process policy, receipts, output bounds, and workspace scope as agent commands. The UI should label it as a user initiated command. |
| Evidence levels | Strong differentiator. | Use a compact status badge with a one line reason. Open the full receipt graph only when requested. |
| Uncertain effects | Essential for honest recovery. | Surface an urgent persistent banner with `resume`, `inspect`, `reconcile`, and `reexecute` choices. Do not bury uncertainty in the timeline. |
| Provider setup | Needs to feel like onboarding rather than configuration editing. | Start from the user's goal, show where data goes, separate connection checks from billable probes, and provide a redacted effective configuration. |
| Memory | Valuable but sensitive. | Make memory inspectable and scoped. Show when a response used a memory record and whether it is current, pinned, expired, or contradicted. |
| Subagents | Useful for parallel work and independent review. | Give each child a visible task card, budget, scope, status, and result. Do not make child activity look like unowned background work. |
| MCP, browser, and plugins | Useful integrations with high trust cost. | Show server or extension identity, granted capabilities, target, and cleanup. Treat installation and first use as explicit review moments. |
| Headless JSON | Excellent automation surface. | Keep stable schemas, exit codes, and receipts. Provide a compact human summary on stderr when a command is interactive enough to need one. |
| Accessibility | Required for a terminal product. | Support keyboard navigation, plain output, color independent state, focus indication, reduced motion, narrow terminals, and terminal recovery after crashes. |

## Recommended default layout

The default view should keep one clear task surface and make the rest available
through focus and drawers.

```text
┌──────────────────────────────────────────────────────────────┐
│ repo / branch · route / model · running · direct edit · 42% │
├──────────────────────────────────────────────────────────────┤
│                                                              │
│ Conversation and current response                            │
│                                                              │
│   assistant summary                                          │
│   proposed actions                                           │
│   tool activity cards                                        │
│   result and evidence badge                                  │
│                                                              │
├──────────────────────────────────────────────────────────────┤
│ [timeline] [changes] [evidence] [workspace]   [approve] [stop]│
└──────────────────────────────────────────────────────────────┘
```

A focused drawer can replace the conversation area when the user reviews a
diff, evidence graph, worktree, provider route, or recovery decision. The
current task remains visible in the status bar and the drawer can close without
changing execution state.

## Interaction contracts to define before TUI implementation

### Approval card

Every approval card should show:

- the requested effect and why it is needed
- exact paths, command, network target, provider, or credential scope
- direct versus isolated mutation mode
- expected side effects and cost signal
- expiration and retry behavior
- the policy rule that allowed the request to reach approval
- approve, reject, edit scope, inspect details, and remember policy actions

### Change card

Every change card should show:

- proposed diff and file status
- read basis and preimage digest
- active workspace or worktree
- validation state and receipts
- conflicts or foreign edits
- undo and publication actions

### Recovery card

Every interrupted or uncertain run should show:

- the effect that may have happened
- what the host knows and what it cannot know
- whether the provider, process, filesystem, or remote target may have accepted it
- available reconciliation actions
- what resume, replay, and reexecute will do

### Evidence card

Every evidence summary should show one level and one reason.

```text
VALIDATED · project tests passed on current postimage
3 receipts · 12 cases · 0 unresolved obligations
```

The user can expand the card into inputs, commands, tool identities, output
artifacts, freshness, coverage, contradictions, and reviewer decisions.

## Keybinding and command rules

- `Esc` interrupts an active operation or opens an interrupt choice. It does not
  silently queue a new instruction.
- A separate explicit action queues steering while preserving settled work.
- `/undo` operates on workspace bytes and requires conflict checks.
- `/rewind` operates on session state and explains its effect on pending work.
- `/fork` creates a named branch with an explicit workspace policy.
- `!cmd` is a user initiated command routed through the same host policy.
- Long running child work has a visible task card and a stop action.
- Headless commands never wait for an interactive approval. They return a stable
  approval blocked state and an exit code.

## First UX evidence to collect

Before committing to the final terminal layout, exercise the following tasks
with a real prototype on narrow and wide terminals.

1. Configure a provider and understand the data destination before the first
   model request.
2. Ask a read only repository question and find the source evidence.
3. Approve a direct edit after inspecting its exact diff.
4. Reject a shell command while allowing a safe read in the same batch.
5. Interrupt a stream and continue with a steering message.
6. Recover an uncertain provider or process effect after restart.
7. Fork an approach, compare the two diffs, and publish one.
8. Inspect why a claim is validated, incomplete, or unavailable.
9. Find and correct a stale memory record.
10. Run the same task through headless JSON and compare its receipts with the
    TUI.

Measure task completion time, approval errors, recovery errors, navigation
steps, unexplained statuses, and whether users can distinguish unverified
output from validated evidence without reading internal documentation.
