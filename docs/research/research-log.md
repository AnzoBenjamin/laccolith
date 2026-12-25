# Research log

## 2026-12-26

### Nacre naming

- The old Buff naming is retired for the new product.
- Initial searches found meaningful adjacent use of Cairn, Skein, Quoin,
  Threadmark, Lumen, Axiomara, Catenary, Tern, Radian, Morrow, Veyra,
  Asterism, Metis, Arbiter, Graft, Groundwork, Waystone, and related names.
- `Nacre` is the provisional product name. It requires later package, domain,
  source-host, and trademark clearance.

### Provider and BYOK research

- OpenAI Responses and Chat Completions have different request and streaming
  state machines. Responses uses semantic lifecycle events and correlated tool
  outputs. Chat Completions uses choice and delta chunks.
- Anthropic Messages has native content-block streaming for text, tool use,
  thinking, and completion. Anthropic’s OpenAI compatibility layer does not
  expose the full native feature set and is intended mainly for evaluation.
- OpenRouter Responses is stateless and requires full history. LM Studio has
  native endpoints with capabilities that compatibility endpoints do not expose.
  vLLM documents model-dependent parallel tool behavior.
- BYOK setup should discover a local endpoint or existing CLI login, probe the
  selected model, show data handling, store only credential references, and
  expose a redacted effective configuration.

Sources

- https://developers.openai.com/api/docs/guides/streaming-responses
- https://developers.openai.com/api/docs/guides/function-calling
- https://platform.claude.com/docs/en/build-with-claude/streaming
- https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk
- https://www.openrouter.ai/docs/api_reference/responses/overview
- https://lmstudio.ai/docs/developer/rest
- https://docs.vllm.ai/en/latest/serving/openai_compatible_server/

### Additional OCaml features

- Extensible variants can support versioned cross-library effect declarations.
- Private and abstract types should protect capabilities, digests, and prepared
  transactions.
- Polymorphic variants are useful for adapter diagnostics but should not leak
  into persisted schemas.
- First-class modules can select provider and storage implementations at run
  time. Functors should remain limited to stable compile-time variation.
- Domains can parallelize parsing and verification, while Eio switches provide
  structured cancellation and resource cleanup.
- PPX-derived codecs, expect tests, typed formatters, and Flambda 2 are useful
  production tools when kept behind explicit package and benchmark gates.

Sources

- https://ocaml.org/manual/5.3/ocaml-5.3-refman.pdf
- https://ocaml.org/p/eio/latest/doc/index.html
- https://ocaml.org/p/caqti/latest
- https://ocaml.org/p/notty/latest
- https://ocaml.org/p/tree-sitter/latest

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

