# Laccolith

Laccolith is a proposed local-first, BYOK coding CLI built around OCaml 5.
It is a separate product from Openbuff. This repository contains the design,
research, architecture decisions, and the first small executable kernel.

The product goal is a coding agent that can inspect a repository, plan work,
make guarded changes, run real validation, investigate failures, and retain
replayable evidence. OCaml is chosen for the program model. The host is built
around typed effects, abstract capabilities, immutable evidence reducers, and
explicit handlers for live execution, replay, and deterministic testing.

## What the CLI should feel like

The default experience is a terminal conversation with a visible run timeline.
Each turn has a plan, discoveries, proposed effects, tool activity, validation
receipts, changed paths, and an honest completion state. The user can interrupt
an effect, approve a capability escalation, inspect the evidence behind a claim,
resume a checkpoint, or replay a prior investigation.

Useful commands include `/plan`, `/inspect`, `/run`, `/verify`, `/investigate`,
`/review`, `/replay`, `/context`, `/provider`, `/trust`, `/worktree`, and
`/memory`. Every command is a projection over the same host command and event
protocol.

Headless mode emits versioned JSON events and receipts so CI, scripts, and other
tools can use the same execution engine as the TUI.

## Repository map

- `lib/` contains the pure kernel vocabulary and typed tool call prototype.
- `bin/` contains the executable probe.
- `docs/product-vision.md` describes the product and user experience.
- `docs/architecture/` describes the host, effects, capabilities, storage, and
  extension model.
- `docs/research/` records research on OCaml, existing coding CLIs, provider
  protocols, the feature suitability review, and the provisional product name.
- `docs/roadmap/` contains the staged implementation plan and gates.
- `.agents/` contains repository level working rules for future agents.

The production sequencing document is [Production workplan](docs/roadmap/production-workplan.md).
The provider and BYOK expansion is [Provider and setup plan](docs/roadmap/provider-and-setup-plan.md).
The feature review is [Feature set review](docs/research/feature-set-review.md).

## Current status

This is a research and architecture repository. The executable kernel is
deliberately small. It is intended to make the type vocabulary concrete while
the design is being tested against Openbuff’s contracts and real coding CLI
workflows.

