# Laccolith TUI & UX Design Specification

This document defines the visual design system, layout geometry, custom glyph
tiers, mouse + keyboard interaction model, and terminal rendering pipeline for
`laccolith-tui` (pure OCaml layout, state and row comparison) and
`laccolith-sys` (native terminal I/O).

The goal is an **award-winning, craft-grade terminal interface**: calm,
high-density without clutter, flicker-free, instantly navigable by both mouse
and keyboard, and visually unmistakable for Laccolith's evidence-first identity.

---

## Current development controls

`/` starts an exact command; `Ctrl+K` searches the available commands. The
palette and typed commands share one action table. `/providers` lists saved
providers and marks the active provider and saved default. Type to filter by
name, use the arrows or wheel to move, and press Enter or click a row to
switch. Esc closes the picker. `/provider CodexFree` selects a saved name
directly. Exact spelling wins, and a unique case-insensitive match also works.
`/models` opens the active provider's model picker and `/model NAME` selects
directly. Unsupported slash commands stay local. `/undo` restores the latest
eligible file change, `/rewind` hides the
last conversation turn, and `/fork` starts a new session without approvals.
`/verify`, `/worktree`, `/publish`, `/discard` and `/revoke` are local actions.

The model picker shows reported context, input and output limits and tool
support. The HUD compares total reported input and output against `ctx` for a
shared window. When only an input ceiling is known, it compares input alone
against `input`. `?` denotes a missing limit or usage count; changing models
clears prior usage, cache and cost indicators. `/untrust` disables workspace
tools across launches; `/trust` opens the workspace and policy digest review.

**Planned for P0.** [`/model config`](../roadmap/provider-and-setup-plan.md#manual-model-limits)
opens the active route and exact model's settings. Show Context window,
Max output, Working context, Auto-compaction and Reasoning effort. Offer
Apply to session, Save and Reset to defaults. Preview the effective prompt
budget and compaction threshold. Label configured limits in the picker and
HUD. A configured window can replace the denominator in `? / ?` while
usage stays unknown until reported.

The header and the journal's Workspace tab show the active provider and
model. Switching affects this session only. Use `laccolith provider set-default NAME`
to change the default for future launches. A switch resolves the destination's
configured model, including `auto` discovery, and refreshes its metadata.
Missing credentials, refused access, cancellation or a failed automatic
selection keep the previous provider and model. If a switch fails, text typed
during discovery stays in the composer for review. An explicit model can work
without catalog metadata and displays an unavailable notice in that case.

Switching clears reusable approvals and usage indicators. The local transcript
and workspace trust stay in place. Each request includes only the latest
continuous history with the same provider, endpoint, model, credentials and
trust scope. Returning to a provider after chatting with another starts a new
context. Trusted project instructions still apply at the new destination.

The [planned handoff](decisions.md#adr-047--review-context-handoffs) adds
an explicit sharing step. Show the destination, preview the selected summary
or eligible turns and let the user cancel or start clean. Mark the boundary
between local history and the context available to the new model.

A slow initial lookup, provider switch or `/models` refresh shows a cancellable status.
The terminal still handles resize. Press `Esc` or `Ctrl+C` to cancel a lookup,
verification or a running approved command. The owner waits for cleanup
before continuing. A cancelled command can leave earlier effects in place.
A lost terminal ends the session with status 6 and cancels active workers.
An interrupted poll with a connected terminal remains an ordinary input wait.

While the model is waiting or streaming, `Esc` closes an open inspector.
In the conversation it stops the turn locally. `Ctrl+C` stops the model
request from either view. Input after the cancel key can open `/models` or submit a new prompt
in the same session. The provider may still process or bill the earlier
request. A timeout or unexpected disconnection requires inspection before
continuing. See [recovery](../../README.md#headless-and-recovery).

The approval card offers `y` once, `d` for paged review, `n` for denial with
feedback and `Esc` to cancel. In review, `j`/`k`, arrows or the mouse wheel
scroll; Space pages forward and `Esc` returns without deciding. `a` and its
mouse target appear only with a scope description. `[Always]` marks reuse.
`/revoke` clears all rules. A model change invalidates them immediately,
even if the user switches back before submitting another prompt.

## 1. Conversation and inspection

The terminal uses one column at every width. A history of 100 commands
occupies the same single row as one. An empty history takes no rows. The
journal stays closed until requested, including on wide screens.

```text
  ◆ laccolith  app                            local · shared  ✎ direct-guarded
  ┃ Plan  ^T  1/3  ━━──────  ▸ Update the renderer
  │ Done                     ✓ Trace tool dispatch
  ───────────────────────────────────────────────────────────────────────────
  You
  Make the output readable.

  ◆ Assistant
  I found the result in the tool exchange.

  · Waiting for model (Esc to cancel)
  ▸ 4 commands  ^O  ◇ read tui/tui_render.ml (316 lines, 14500B)
  ❯ _
  ctx ?/32k (? cached)           trusted   ^K palette   ^B journal   ^C quit
```

At 34×10 the plan uses a single row. At 18 rows the most recent completed
item in list order can get a second row. At 70 columns the plan adds an
eight-cell progress meter. Smaller than 34×10 shows a resize notice.
The slash palette shows at most five matches. Arrow keys explicitly select
a match, clicking fills the query, and Enter confirms. Partial typed slash
commands never select a destructive action by default.

### Pinned plan

`Ctrl+T`, `/plan` and the pinned progress row open a bounded task list.
The selected row has a stronger rail, an explicit status and a count of
linked results and checks. Up/Down selects. Enter or click opens a filtered
command list. Esc restores the task selection. Opening the plan from chat
focuses active work, then pending or blocked work. Only completed tasks
advance the meter. The plan remains readable during model waits.

The host assigns increasing task IDs and a revision. A trusted model submits
`update_plan` alone with a decimal string revision and an ordered array of
tasks. Each contains a string ID (`new` for additions), a single-line title
and one of `pending`, `in_progress`, `completed`, `blocked` or `skipped`.
The reducer preserves existing IDs, labels and order, accepts only pending
or active additions, and limits the plan to 100 tasks with titles up to 240
UTF-8 bytes. A model may finish only active work and cannot reopen closed
tasks. The host rejects stale revisions and multiple active tasks.

Users can add (`a`), reorder (`J`/`K`), start (`s`), mark pending (`p`),
block (`b`), finish (`d`) and skip (`x`). Starting one task returns the
previous active task to pending. Review (`r` or `/plan review`) clears live
grants and pauses execution. Shift+A ends review. Both transitions are
user actions. No progress transition approves a tool, triggers execution
or establishes evidence. `/plan clear` preserves review and the ID counter.

### Checklist fallback

When native planning is unavailable the interactive prompt requests a
complete Markdown checklist on each progress change. A leading block like this one
folds into a one-line update in the conversation.

```text
## Plan
- [x] Trace tool dispatch
- [-] Update the renderer
- [ ] Test in a small terminal
- [!] Publish after approval
```

The latest settled assistant reply with checkbox items supplies the list.
Plain Markdown checkbox lists work without a heading. User text, tool output,
fenced examples and partial streams cannot update it. The first current item
takes precedence, followed by pending, then blocked. `Ctrl+T` opens the full
list. The checklist is advisory and cannot produce receipts or approvals.

### Results and journal

| Input | Result |
|---|---|
| `Ctrl+O` or click command row | Browse a moving window of up to five commands and one wrapped result |
| Up/Down or wheel over history | Select older/newer command |
| `/`, then Enter | Filter command summaries within the current list. Esc clears the filter |
| `j`/`k`, wheel over output, Page Up/Down, `g`/`G` | Scroll active output, plan or journal |
| `Ctrl+B`, then Tab | Open the journal and cycle Timeline, Changes, Evidence, Workspace |
| `Esc`, `q` or click the back row | Restore conversation scroll and composer |

The host supplies redacted file captures, the applied lines of successful
edits, preimage and result digests, and captured process streams. PTY output can combine streams. Empty,
withheld, truncated and unavailable data have explicit labels. Exiting with
code zero is a process observation. Only the evidence path can verify a
claim. Each observation records the active task ID at settlement. With no
active task, results stay in the global list. A check includes the recorded
output and receipt IDs. The viewer validates historical receipts against
their recorded bundles before presenting replayed results. Missing or
damaged records stay explicitly incomplete. The viewer never rereads the
current file or executes a historical command. See the [retention
settings](../../README.md#retained-command-output).
Pending approval and full proposal review take priority over every inspector.

### Current rendering pipeline

The host discovers terminal capabilities at startup. The input loop checks
the window size through a separate Zig call on its 50 ms idle poll. This
avoids opening a new pseudoterminal during each poll. A resize clears stale
mouse targets and forces a full redraw.

OCaml lays out a complete screen and computes hitboxes on each render.
`Frame_diff` compares the styled rows with the last successful write.
Changed rows are addressed by position, erased, then rewritten. The cursor
ends in the same place as after a full draw. An unchanged screen needs no
write. The C terminal bridge encloses each nonempty update in synchronized
output (`CSI ? 2026 h/l`). The first draw, a resize, a failed write or a
return from a standalone view such as the proposal pager requires a fresh
frame. If terminal output fails during a session, the host stops accepting
input and releases the session. Rows that might wrap or leave a style or hyperlink open bypass the
cache. Per-cell comparison in Zig remains a design target.

During a streamed reply the host coalesces text previews to at most 30 per
second. Each preview ends at a whitespace boundary and applies redaction
to the whole prefix, so credentials split across chunks stay withheld.
The final reply uses the complete redacted text. Input, cancellation,
approval and completion updates do not wait for the preview timer.

The following sections include further design targets. See the
[gate audit](../roadmap/implementation-audit.md).

### Scrollback & Modal Strategy

- **Main surface:** Future work includes smooth virtual scrolling and
  **OSC 52 clipboard copy** with `Shift+Drag` passthrough to native terminal
  selection.
- **Full-screen overlays:** Side-by-side diff review (`d`), full Evidence graph
  inspector (`e`), `/replay` timeline scrubber, and session picker open as
  focused full-screen overlays and restore exact scroll position on `Esc`/`q`.

---

## 2. Visual Craft & Design System

### Typography & Visual Hierarchy
- **Left-rail step grouping:** Active and settled tool steps within a turn sit
  along a crisp vertical rail (`┃` active, `│` settled) so the eye separates
  agent work from final answers instantly.
- **Restrained borders:** Rounded corners (`╭─╮╰─╯`) are reserved strictly for
  interactive focus surfaces (Approval Cards, Composer, Modals, Command
  Palette). Ordinary stream content relies on spacing and hairline rails.
- **Syntax & diff craft:** The design calls for `tree-sitter` in
  `laccolith-sys` for syntax-highlighted markdown code fences and
  **word-level inline diff highlights** (highlighting the exact changed tokens
  within a modified line, not just full-line red/green).
- **Evidence without banner blindness:**
  - Ordinary conversational prose has **no noisy `[UNVERIFIED]` banner**.
  - Tool observations render as a quiet muted metadata line (`· observed 3 files`).
  - Claims and checks render as crisp, color-independent status pills:
    - `[✓ verified]` (emerald) — fresh admissible receipt
    - `[◐ validated]` (cyan) — project check passed
    - `[! incomplete]` (amber) — skipped input or missing engine
    - `[✗ stale]` (rose) — workspace changed after receipt
    - `[? uncertain]` (violet) — interrupted/disconnected external effect

### Adaptive Color Palettes
- Startup queries terminal background luminance via **OSC 11** to auto-select
  dark or light polarity.
- Ships three built-in themes (configurable in `~/.config/laccolith/config.toml`):
  1. `obsidian` (TrueColor dark, high-contrast neutral slate with emerald/amber/rose semantic accents)
  2. `chalk` (TrueColor light, paper-warm neutrals with deep accessible foregrounds)
  3. `native` (ANSI-16 semantic palette inheriting the user's own terminal colors)
- Strictly honors `NO_COLOR` and `TERM=dumb` (zero ANSI escape codes).

---

## 3. Three-Tier Custom Glyph System

Iconography is semantic, geometric, and degrades cleanly across every terminal:

| Semantic role | Tier 1: Nerd Font / Custom | Tier 2: Unicode Precision (default) | Tier 3: ASCII / Plain |
|---|---|---|---|
| Brand / prompt | `󰣇` / `❯` | `◆` / `❯` | `>` |
| Verified receipt | `󰄬` (seal check) | `✓` | `[ok]` |
| Validated / partial | `󰦖` / `󰀪` | `◐` / `!` | `[~]` / `[!]` |
| Stale / failed | `󰅙` / `󰌊` | `✗` / `△` | `[x]` / `[stale]` |
| Uncertain effect | `󰋗` | `?` | `[?]` |
| Collapsible open/closed | `` / `` | `▾` / `▸` | `v` / `>` |
| Active spinner | Custom smooth arc / Braille | `⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏` | `-\|/` |
| Direct edit / Worktree | `󰏫` / `󰘬` | `✎` / `⎇` | `[edit]` / `[wt]` |
| Read / Search / Shell | `󰈙` / `󰍉` / `` | `◇` / `⌕` / `$` | `[R]` / `[S]` / `[$]` |
| Lock / Trust / Capability | `󰌾` / `󰒃` | `⚿` / `◈` | `[cap]` |
| Progress / Context bar | Smooth segmented glyphs | `━╺─` | `===---` |

- `glyph_tier = "auto" | "nerd" | "unicode" | "ascii"` in user config.
- `laccolith-tui` computes deterministic display widths for Unicode grapheme
  clusters, combining marks, wide characters and common emoji sequences, so
  borders and right-aligned badges do not skew in the covered cases. Terminal
  emulator-specific accessibility and untested grapheme sequences remain
  qualification work.

---

## 4. Dual-Mode Navigation: Mouse + Keyboard

Every interactive element supports **both** direct mouse manipulation and fast
keyboard shortcuts, with subtle key hints rendered inline on buttons and tabs.

### Mouse interactions

Use SGR 1000/1006 for clicks and wheel events. Pointer motion has no visual
effect and idle frames are never repainted for motion. Clicks on the pinned
rows open their views. Approval buttons respond only on the active card.
The wheel follows the visible view and distinguishes history from output.

- **Clickable paths & receipts (`OSC 8`):** Clicking a `file:line` link opens
  it via the terminal's link handler; clicking a copy icon copies code blocks
  or receipts via **OSC 52** (works seamlessly over SSH and tmux).
- **Native selection escape:** `Shift+Drag` always passes through to native
  terminal text selection.

### Keyboard Shortcuts

| Context | Shortcut | Action |
|---|---|---|
| Global | `Ctrl+K` or `/` (empty composer) | Open fuzzy Command Palette (all slash commands + shortcuts) |
| Global | `Ctrl+B` | Toggle journal |
| Global | `Ctrl+1` / `2` / `3` / `4` | Focus Inspector tab: Timeline / Changes / Evidence / Workspace |
| Global | `Ctrl+O` | Toggle command history and output |
| Global | `Ctrl+T` | Open the plan or checklist |
| Global | `Tab` / `Shift+Tab` | Cycle focus: Composer → Stream → Approval Bar → Inspector |
| Global | `Esc` | Cancel active stream/command, close overlay, or steer mid-run |
| Composer | `Enter` | Send prompt (or queue steering message if turn is active) |
| Composer | `Shift+Enter` / `Alt+Enter` | Insert newline (Kitty keyboard protocol + fallback) |
| Composer | `Ctrl+G` | Open `$EDITOR` for long multi-line prompts |
| Composer | `@` / `!` | `@file` fuzzy path completion / `!cmd` local shell escape |
| Composer | `Up` / `Down` | Navigate prompt history |
| Stream / Cards | `j` / `k` or `↑` / `↓` | Move card selection |
| Stream / Cards | `Enter` / `Space` | Expand / collapse focused tool card or receipt |
| Stream / Cards | `e` / `d` / `c` | Inspect evidence receipt / open full diff / copy block (OSC 52) |
| Approval Bar | `y` / `a` / `d` / `n` | Allow once / Always within displayed scope (when eligible) / Full diff / Deny with feedback |

---

## 5. Progressive Disclosure & Frictionless Flows

- **Tool execution** keeps the conversation clear. Completed calls update the
  single command row. The browser exposes the captured streams and exit
  status, including the spill reference when available.
- **Mixed-approval parallel batches:** Policy-allowed reads execute immediately
  while write/command requests are reviewed individually. No blanket approval
  applies to an entire model batch. Publication and discard are separate reviews.
- **Deny with feedback:** Pressing `n` (or clicking `Deny`) opens a 1-line
  inline input so the user can redirect the agent immediately instead of
  triggering blind retries.
- **Large paste collapsing:** Pasting >10 lines shows a compact screen-only
  placeholder. The original bytes, including whitespace and control sequences,
  remain in the composer, are submitted unchanged, and appear in the transcript.
- **Non-interactive parity:** `laccolith -p "..."` streams clean plain text for
  Unix pipes; `laccolith -p "..." --json` emits versioned NDJSON events with
  stable exit codes (`0`–`6`).
