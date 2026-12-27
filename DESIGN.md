# Design

## Source of truth

Active, refreshed 2026-12-27. This brief covers the interactive terminal.
See [the TUI specification](docs/architecture/tui-design.md) for the wider
roadmap and [architecture decisions](docs/architecture/decisions.md) for the
trust model. Implementation references are `tui/tui_render.ml`,
`tui/tui_model.ml`, `bin/terminal_session.ml` and `test/session_fixture.py`.

## Brand

Laccolith is a calm, precise coding workspace. Distinguish observations,
proposed changes, approvals and verification receipts at a glance.

## Product goals

Keep the latest answer readable through a long turn. Let people see progress
and inspect exactly what a tool returned without losing their place or draft.
Reading history must never execute a command or grant permission.

## Personas and jobs

Developers alternate between typing, following a running task, checking file
contents or process output, and reviewing proposed changes. Support keyboard
users, mouse users and small remote terminals.

## Information architecture

Keep workspace and model identity at the top. Pin the current checklist below
it. Give the conversation the remaining space above a single command history
row, composer and usage line. Open detailed history, todos and the journal on
demand. Pending approvals take priority over inspection.

## Design principles

Use stable geometry and progressive disclosure. A hundred commands use the
same space at rest as one. Keep explicit focus visible. Pointer motion has no
effect. Preserve the distinction between a model's checklist and host evidence.

## Visual language

Reuse `tui/theme.ml` and `tui/glyphs.ml`. Use two cells of inset, quiet slate rails,
cyan selection and active work, emerald additions and completed tasks, rose
deletions and errors, and amber warnings. Use signed diffs, line numbers and
named output streams. Reserve borders for focus and separators. Avoid animation
and decoration that competes with code.

## Components

Keep transcript, approval review, model picker and evidence pill independent.
The command browser pairs a short selectable history with one scrollable
result. The todo strip opens a scrollable list. The command palette shows
only a moving window of matches.

## Accessibility

Use textual labels and markers in addition to color. Show shortcuts where they
act, provide keyboard equivalents to clicks, and support plain colors and ASCII
markers. Keep output in reading order. Screen-reader behavior needs separate
terminal qualification.

## Responsive behavior

At 34×10 prioritize the current task, command count and navigation. Add recent
completion context and longer hints as space permits. Below that size show a
resize notice. Measure display cells before styling. Keep the final cell free.

## Interaction states

Avoid empty panels at rest. Show waiting and streaming status during model
calls. Label empty, withheld, unavailable and truncated results explicitly.
Keep failed commands inspectable and distinguish an exit code from a check.
Esc returns to the previous surface. Preserve independent scroll positions.

## Content voice

Use short verbs, concrete paths, counts and outcomes. Keep tool output literal.
Never imply a file was changed by a rejected proposal or that a task checkmark
is proof of verification.

## Implementation constraints

Keep layout and event handling pure in OCaml. Only the host supplies redacted
observations. Escape controls before inserting terminal styling. Test narrow,
standard and wide frames, actual PTY input, negative cases and missing data
without contacting a live provider.

## Open questions

The current source for todos is the assistant's explicit Markdown checklist.
A future structured planning protocol would need its own contract.
