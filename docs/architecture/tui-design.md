# Laccolith TUI & UX Design Specification

This document defines the visual design system, layout geometry, custom glyph
tiers, mouse + keyboard interaction model, and terminal rendering pipeline for
`laccolith-tui` (pure OCaml layout/state) + `laccolith-sys` (Zig VT cell buffer).

The goal is an **award-winning, craft-grade terminal interface**: calm,
high-density without clutter, flicker-free, instantly navigable by both mouse
and keyboard, and visually unmistakable for Laccolith's evidence-first identity.

---

## Current development controls

`/` starts an exact command; `Ctrl+K` searches the available commands. The
palette and typed commands share one action table. `/models` opens the model
picker and `/model NAME` selects directly. Unsupported slash commands stay
local. `/undo` restores the latest eligible file change, `/rewind` hides the
last conversation turn, and `/fork` starts a new session without approvals.
`/verify`, `/worktree`, `/publish`, `/discard` and `/revoke` are local actions.

The model picker shows reported context, input and output limits and tool
support. The HUD compares total reported input and output against `ctx` for a
shared window. When only an input ceiling is known, it compares input alone
against `input`. `?` denotes a missing limit or usage count; changing models
clears prior usage, cache and cost indicators. `/untrust` disables workspace
tools across launches; `/trust` opens the workspace and policy digest review.

While the model is waiting or streaming, `Esc` and `Ctrl+C` stop the turn
locally. Input after the cancel key can open `/models` or submit a new prompt
in the same session. The provider may still process or bill the earlier
request. A timeout or unexpected disconnection requires inspection before
continuing. See [recovery](../../README.md#headless-and-recovery).

The approval card offers `y` once, `d` for paged review, `n` for denial with
feedback and `Esc` to cancel. In review, `j`/`k`, arrows or the mouse wheel
scroll; Space pages forward and `Esc` returns without deciding. `a` and its
mouse target appear only with a scope description. `[Always]` marks reuse.
`/revoke` clears all rules. A model change invalidates them immediately,
even if the user switches back before submitting another prompt.

The following sections describe **design targets**, not a list of shipped
shortcuts. See the [gate audit](../roadmap/implementation-audit.md).

## 1. Layout Geometry & Responsive Breakpoints

Rather than permanently splitting the screen into five cramped panes, the TUI
uses a **single-column primary conversation stream** paired with an **on-demand
Inspector Drawer** and full-screen modals when needed.

| Terminal width | Default layout |
|---|---|
| `< 80 cols` (narrow) | Single-column stream, compact 1-line HUD, compact composer; Inspector opens as a temporary overlay (`Ctrl+1..4`). |
| `80–139 cols` (standard) | Full-width conversation stream with inline collapsible tool/diff/evidence cards; Inspector Drawer toggles on demand (`Ctrl+B` or `Ctrl+1..4`). |
| `>= 140 cols` (wide) | Conversation stream (~65%) + optional docked right-hand Inspector Drawer (~35%, mouse-resizable divider) with 4 tabs: `Timeline` \| `Changes` \| `Evidence` \| `Workspace`. |

### Primary Viewport Wireframe

```text
╭─ laccolith · ~/Code/app (main*) ───────── claude-sonnet-4 · direct-guarded ─╮
│                                                                             │
│  You                                                                        │
│  Fix the stale-read race in lib/edit.ml and verify with dune runtest        │
│                                                                             │
│  ┃ ▾ read lib/edit.ml:40-115 · 2.4KB                              12ms      │
│  ┃ ▸ grep "write_fence" lib/ · 4 matches                          18ms      │
│  ┃ ▾ edit lib/edit.ml (+14 -5) · receipt #8f3a                              │
│  ┃   ╭─ Proposed edit · lib/edit.ml ─────────────────────────────────────╮  │
│  ┃   │  64   let commit_file cap postimage =                             │  │
│  ┃   │ -65     write_atomic cap.path postimage                           │  │
│  ┃   │ +65     recheck_basis cap >>= fun () ->                           │  │
│  ┃   │ +66     write_atomic_nofollow cap.dirfd cap.path postimage        │  │
│  ┃   ├───────────────────────────────────────────────────────────────────┤  │
│  ┃   │ [y] Allow once  [a] Always (session ≤1h)  [d] Full diff  [n] Deny │  │
│  ┃   ╰───────────────────────────────────────────────────────────────────╯  │
│  ┃ ✓ run dune runtest (14/14 passed · 1.2s) · CAS #a9f2                     │
│                                                                             │
│  Fixed the race by rechecking the read-capability digest under the write    │
│  fence before invoking `openat`/`O_NOFOLLOW` atomic replacement.            │
│  [✓ verified · dune runtest (14/14) · fresh]  [e Inspect receipt]           │
│                                                                             │
├─────────────────────────────────────────────────────────────────────────────┤
│ ❯ _                                                [/ commands · @ files]   │
╰─ ctx 28k/200k (84% cached) · $0.03 · direct-guarded · [Timeline^1 Evid^3] ──╯
```

### Scrollback & Modal Strategy

- **Main surface:** Uses a synchronized-output (`CSI ? 2026 h/l`) cell-buffer
  renderer in `laccolith-sys` with smooth virtual scrolling, mouse-wheel
  support, and **OSC 52 clipboard copy** (plus `Shift+Drag` passthrough to
  native terminal selection).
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
- **Syntax & diff craft:** Uses the `tree-sitter` already vendored in
  `laccolith-sys` for real syntax-highlighted markdown code fences and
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

### Mouse Interactions (SGR 1000 / 1002 / 1003 / 1006)
- **Hover feedback:** Hovering over clickable pills (`[y] Allow`, `[d] Full diff`,
  `[✓ verified]`, drawer tabs, collapsed tool rows) highlights the target
  surface at 60fps via synchronized diff rendering.
- **Click to expand/collapse:** Click any tool card, diff hunk, or evidence
  pill to expand or collapse details in place.
- **Click approval actions:** Click `[Allow once]`, `[Always]`, `[Full diff]`,
  or `[Deny]` directly on the inline approval card.
- **Hover-aware scrolling:** Mouse wheel scrolls whichever pane the pointer is
  over (conversation stream vs. Inspector Drawer vs. diff modal).
- **Resizable drawer:** Drag the vertical divider between the stream and the
  Inspector Drawer to resize.
- **Clickable paths & receipts (`OSC 8`):** Clicking a `file:line` link opens
  it via the terminal's link handler; clicking a copy icon copies code blocks
  or receipts via **OSC 52** (works seamlessly over SSH and tmux).
- **Native selection escape:** `Shift+Drag` always passes through to native
  terminal text selection.

### Keyboard Shortcuts

| Context | Shortcut | Action |
|---|---|---|
| Global | `Ctrl+K` or `/` (empty composer) | Open fuzzy Command Palette (all slash commands + shortcuts) |
| Global | `Ctrl+B` | Toggle right-hand Inspector Drawer |
| Global | `Ctrl+1` / `2` / `3` / `4` | Focus Inspector tab: Timeline / Changes / Evidence / Workspace |
| Global | `Ctrl+O` | Expand / collapse all tool cards in current turn |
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

- **Tool execution:** Active `run_command` shows a 1-line header + rolling
  3–5 line live tail; on completion it collapses to a 1-line summary with exit
  status, duration, and CAS handle (`CAS #a9f2`) if output spilled.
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
