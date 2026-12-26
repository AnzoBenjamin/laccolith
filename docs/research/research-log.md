# Research log

## 2026-12-26

### Laccolith naming

- The old Buff naming is retired for the new product.
- Initial searches found meaningful adjacent use of Cairn, Skein, Quoin,
  Threadmark, Lumen, Axiomara, Catenary, Tern, Radian, Morrow, Veyra,
  Asterism, Metis, Arbiter, Graft, Groundwork, Waystone, and related names.
- `Laccolith` is the provisional product name. It requires later package, domain,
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


### 2026-12-26 supplement: protocol and setup verification

The provider pass found that compatibility labels are insufficient. OpenAI
Responses has typed items, correlated function call outputs, provider-managed
state, and a distinct stream. Chat Completions has a client-managed message
transcript and choice deltas. Anthropic Messages has ordered content blocks,
native tool and thinking deltas, prompt caching, citations, and a required API
version header. Anthropic's OpenAI compatibility layer explicitly lacks
Responses, native thinking output, prompt caching, audio and file inputs, and
strict function-call enforcement. OpenRouter Responses rejects stateful
Responses fields and requires full history. LM Studio's native API exposes
state and model-management features that compatibility endpoints do not share.

The setup plan now separates metadata authentication checks from user-approved,
possibly billable generation probes. It stores credential references, reports
provider retention and route limitations, validates custom endpoints, and
records declared, observed, effective, and unavailable capabilities separately.

The OCaml pass added domain-local coordination, atomics and synchronization
boundaries, ephemeron caches, compiler-libs/Parsetree producers, Dynlink
limitations, Eio mocks and runtime traces, incremental parser use, and release
controls for Dune lock files, `-opaque`, and Flambda 2. It also records the
features OCaml does not provide, especially ownership, sandboxing, durable
continuations, and portable plugin isolation.

The provisional name changed from Nacre to Laccolith after the search found a
nearby `nacre.work` agent context product and package namespace. Laccolith had
no direct coding-agent or package collision in the checked search snapshot.

Supplemental sources

- https://developers.openai.com/api/docs/guides/migrate-to-responses
- https://developers.openai.com/api/docs/guides/streaming-responses
- https://developers.openai.com/api/docs/guides/function-calling
- https://platform.claude.com/docs/en/build-with-claude/streaming
- https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk
- https://platform.claude.com/docs/en/api/versioning
- https://platform.claude.com/docs/en/agents-and-tools/tool-use/parallel-tool-use
- https://www.openrouter.ai/docs/api_reference/responses/overview
- https://lmstudio.ai/docs/developer/rest
- https://beta.lmstudio.ai/docs/developer/rest
- https://docs.vllm.ai/en/stable/serving/openai_compatible_server/
- https://ocaml.org/manual/5.5/effects.html
- https://ocaml.org/manual/5.5/native.html
- https://ocaml.org/manual/5.5/stdlib.html
- https://ocaml.org/p/eio/latest/doc/index.html
- https://ocaml.org/p/angstrom/latest/doc/angstrom/Angstrom/index.html

### 2026-12-26 feature suitability audit

The complete feature set remains the product target. The review changed
implementation contracts and sequencing where inherited choices were too broad,
not the intended capabilities.

- Custom OCaml effects are local interpreter machinery. Versioned commands,
  admissions, results, and journal events form the durable protocol.
- Evidence is tiered into unverified, observed, validated, reviewed, and
  verified states so ordinary conversation remains useful while strict claims
  retain the reducer's freshness, scope, coverage, contradiction, and receipt
  rules.
- Direct guarded edits, isolated worktrees or overlays, and immutable
  verification candidates are separate mutation modes sharing one write fence.
- All seven roles, subagents, governed memory, repository graph intelligence,
  formal and polyglot verification, MCP, browser and visual tools, supervised
  plugins, worktrees, and managed jobs remain in scope. Each gets its own host
  contract and maturity gate.
- The full feature review is recorded in
  `docs/research/feature-set-review.md`.

### 2026-12-26 architecture audit & OCaml 5 + Zig decision

An end-to-end audit of the architecture, roadmap, and coding-CLI mechanics
produced the following binding updates (recorded in ADRs 001 and 009–014):

- **Stack:** Adopted **OCaml 5 + Zig (`laccolith-sys`)** linked into one native
  executable. OCaml owns the pure core, state machine, reducer, codecs, and Eio
  orchestration; Zig owns OS filesystem primitives (`openat`/`O_NOFOLLOW`),
  PTY/process-group supervision, sandboxing, keychains, raw VT/ConPTY terminal
  rendering, and `zig cc`-vendored `sqlite3`, `libcurl`, and `tree-sitter`.
- **Platform tiering:** Linux and macOS are Tier 1; Windows uses WSL2 first,
  with native Windows promoted only after an independent qualification spike.
- **Run core & storage:** Committed to an explicit pure state machine
  (`run_state -> event -> run_state * command list`) rather than resumable
  OCaml 5 effect continuations, and isolated synchronous `sqlite3` on a
  dedicated single-writer Eio domain. Moved the pure evidence reducer into
  `laccolith-core`.
- **Security fixes:** Split user-global provider/credential config from
  untrusted repository `laccolith.toml` (preventing `base_url` API-key
  exfiltration) and added argv-only / shell AST permission validation to block
  naive prefix-match bypasses.
- **Coding-CLI mechanics:** Added the structured LLM edit protocol, prefix-stable
  context compilation for BYOK prompt caching, pre-dispatch token counting,
  multi-step loop and mixed-approval parallel batch contracts, spill-to-CAS
  output handling, enterprise/major routes (Gemini, Bedrock, Vertex, Azure),
  daily-driver UX (`/undo`, `/rewind`, `/fork`, `!cmd`, `@file`, stdin piping,
  live HUD, stable exit codes), and plain engineering terminology.
- **Roadmap:** Consolidated `plan.md` and `production-workplan.md` into a
  single dogfood-first milestone plan delivering a usable single-agent CLI +
  TUI in Milestone 1.
