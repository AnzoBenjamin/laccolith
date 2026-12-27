# Laccolith implementation plan

The canonical, consolidated implementation roadmap lives in
[production-workplan.md](production-workplan.md).

This file is kept as a concise index so phase numbering and delivery order
never diverge across documents.

For current progress see the [implementation audit](implementation-audit.md).
For closure order see [delivery dependencies and acceptance](production-workplan.md#delivery-dependencies-and-acceptance).
Phase 4 is unassigned. Milestone 2 begins at Phase 5.

## Delivery milestones at a glance

| Milestone | Scope | Primary goal |
|---|---|---|
| **Milestone 1 (Phases 0–3)** | `laccolith-sys` (Zig) spikes, pure core state machine + evidence reducer + edit/shell validators, dedicated SQLite domain, OpenAI Responses & Anthropic Messages, core tools, guarded direct edits, prefix-stable context compiler, TUI & headless JSON | **Dogfoodable daily-driver CLI** on Linux & macOS (WSL2 on Windows) |
| **Milestone 2 (Phases 5–6)** | Isolated worktrees, native project verification profiles, OS sandboxes, `laccolith init`/`doctor`, full BYOK provider matrix (Gemini, Bedrock, Vertex, Azure, Chat, OpenRouter, local, CLI bridges), multi-file transactions | **Verification differentiator & complete BYOK** |
| **Milestone 3 (Phases 7–9)** | Durable `laccolith-index` generations, structural and dependency graphs, codemaps, freshness-aware retrieval/context integration, all 7 built-in roles, authenticated subagents, governed semantic memory | **Repository scale & multi-role intelligence** |
| **Milestone 4 (Phases 10–12)** | Formal & polyglot verification DAGs (Lean, TLA+, Alloy, Z3, Coq/Rocq, Souffle), hooks/skills/MCP/browser/supervised plugins/WASM, native Windows Tier-1 spike, security & reproducible release qualification | **Complete platform & release qualification** |

See [production-workplan.md](production-workplan.md) for detailed deliverables,
gates, and stop conditions, and [feature-map.md](feature-map.md) for the
complete feature inventory.

The [provider and setup plan](provider-and-setup-plan.md) applies to both
Milestones 1 and 2. Qualify each adapter and each supported platform
independently. Milestone 4 closes with separate gates for verification
engines, extensions and release qualification.
