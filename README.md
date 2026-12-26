# Laccolith

Laccolith is a local-first, BYOK coding CLI built as a single native executable
combining **OCaml 5** (pure domain core, explicit run state machine, capability
and policy engine, evidence reducer, provider codecs, and Eio orchestration)
with **Zig** (`laccolith-sys`, a small static C-ABI library for OS filesystem
primitives, PTY/process supervision, sandboxing, keychains, raw VT terminal
rendering, and `zig cc`-vendored `sqlite3`, `libcurl`, and `tree-sitter`).

It is a separate product from Openbuff. This repository contains the design,
architecture decisions, roadmap, and the initial executable kernel.

## What the CLI should feel like

The default experience is a fast terminal conversation with a live HUD (context
fill, prompt-cache hit ratio, active mutation mode, session cost) and a visible
run timeline. Each multi-step turn shows discoveries, proposed edits, tool
activity, validation receipts, changed paths, and an honest completion state.
The user can interrupt or steer mid-run (`Esc`), approve capability
escalations, inspect evidence behind claims, undo edits safely (`/undo`),
branch sessions (`/fork`), run local shell escapes (`!cmd`), resume a
checkpoint, or replay a prior investigation.

Useful commands include `/plan`, `/inspect`, `/run`, `/verify`, `/investigate`,
`/review`, `/replay`, `/undo`, `/rewind`, `/fork`, `/context`, `/provider`,
`/trust`, `/worktree`, and `/memory`. Every command is a projection over the
same host command and event protocol.

Headless mode emits versioned JSON events, receipts, and stable exit codes so
CI, scripts, and other tools use the exact same execution engine as the TUI.

## Repository map

- `lib/` contains the pure kernel vocabulary prototype (scheduled for Phase 1
  replacement with opaque capability types and the pure state machine).
- `bin/` contains the executable probe.
- `docs/product-vision.md` describes the product, multi-step loop, and UX.
- `docs/architecture/` describes the OCaml 5 + Zig host, pure state machine,
  capabilities, storage, and Architecture Decision Records (ADRs).
- `docs/research/` records research on OCaml, existing coding CLIs, provider
  protocols, feature suitability, and the provisional product name.
- `docs/roadmap/` contains the dogfood-first implementation plan and gates.
- `AGENTS.md` contains repository-level working rules for agents.

Key starting points:
- [Architecture overview](docs/architecture/overview.md) and [Decisions](docs/architecture/decisions.md)
- [Production workplan](docs/roadmap/production-workplan.md)
- [Provider and setup plan](docs/roadmap/provider-and-setup-plan.md)
- [Feature set review](docs/research/feature-set-review.md)
- [UI and UX review](docs/research/ui-ux-review.md)

## Current status

This is a research and architecture repository preparing for Phase 0
(`laccolith-sys` Zig static library + Dune single-binary vertical slice).
Linux and macOS are Tier 1 platforms; Windows is supported via WSL2 first, with
native Windows promoted after its independent qualification spike.
