# Research log

## 2026-12-26

### OCaml and Eio

- OCaml 5 effect handlers support resumable operations and delimited
  continuations. They are a natural basis for agent effects, but their
  continuations are not durable process state.
- Eio provides fibers, switches, cancellation, promises, streams, filesystems,
  networking, clocks, processes, and mocks. It is suitable for the live host
  handler, with pure core modules kept independent.

Sources

- https://ocaml.org/manual/5.5/effects.html
- https://ocaml.org/p/eio/latest/doc/index.html
- https://github.com/ocaml-multicore/eio

### Existing coding CLIs

- Claude Code contributes permissions, checkpoints, hooks, skills, subagents,
  context compaction, and MCP.
- Codex CLI contributes a clear separation between sandbox boundaries and
  approval policy, plus resumable sessions and subagents.
- Aider contributes repository maps, explicit context control, architect/editor
  separation, slash commands, and Git integration.
- Cline contributes visible approvals, checkpoints, terminal/browser tools, and
  a user-visible action loop.
- Continue contributes separate agent, edit, chat, autocomplete, and terminal
  modes plus retrieval and completion post-processing.

Sources

- https://code.claude.com/docs/en/how-claude-code-works
- https://code.claude.com/docs/en/hooks
- https://learn.chatgpt.com/docs/codex/cli
- https://learn.chatgpt.com/docs/sandboxing
- https://aider.chat/docs/usage/commands.html
- https://docs.continue.dev/
- https://docs.continue.dev/ide-extensions/autocomplete/how-it-works

### Openbuff inheritance

- The toolchain-verification plan provides the strongest source for evidence
  semantics, native execution qualification, candidate publication, bounded
  investigation, witness replay, and acceptance discipline.
- Openbuff’s architecture and repository-intelligence docs provide the source
  for BYOK routing, local tool execution, index generations, memory boundaries,
  and typed host contracts.

Sources

- `../.agents/sessions/toolchain-verification/PLAN.md`
- `../docs/repository-intelligence.md`
- `../docs/architecture.md`
- `../docs/request-flow.md`

