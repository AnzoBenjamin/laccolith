# Complete product feature map

Laccolith is a local-first, BYOK coding CLI built as a single native
**OCaml 5 + Zig (`laccolith-sys`)** executable with a versioned command and
event protocol, an explicit pure run state machine, a guarded workspace
authority, and a first-class evidence model. The feature families below are the
product target. [production-workplan.md](production-workplan.md) defines the
dogfood-first milestone order and gates for building them.
The [implementation audit](implementation-audit.md) distinguishes exercised
paths from outstanding qualification work through Phase 6.

## Interaction and control

- Conversational TUI with live HUD (context fill, prompt-cache hit ratio,
  active mutation mode, session cost) and run timeline, workspace, evidence,
  and change views.
- Headless JSON commands with the same events, receipts, terminal states, and
  stable exit codes (`0`–`6`) as the TUI.
- Non-interactive approval review tied to the exact pending intent, denial
  with feedback, cancellation and explicit reconciliation of interrupted
  actions. One terminal outcome per run, with machine output separated
  from diagnostics.
- Scoped `Always` for eligible exact commands and follow-up edits, with
  `/revoke`, expiry and no persistence across live sessions.
- Daily-driver ergonomics: mid-run `Esc` interrupt/steering, receipt-based
  `/undo`, transcript-only `/rewind`, `/fork` session branching, `!cmd`
  shell escape, `@file` fuzzy completion, image attachments, and stdin piping.
- Plan, inspect, run, verify, investigate, review, replay, context, provider,
  trust, worktree, and session controls.
- Risk-based policy with argv-only execution or shell AST permission validation
  for reads, writes, process execution, remote targets, credential use,
  publication, and extension installation.
- Keyboard navigation, plain output, color-independent state, resize, bracketed
  paste, synchronized output, interrupt, scrollback, reconnect, and crash
  restoration over `laccolith-sys` VT cell buffers.

## Agent runtime

- Explicit multi-step run hierarchy (`Session -> Turn -> Step -> Command / Attempt`) over
  a pure state machine with mixed-approval parallel tool batch handling.
- Stable call correlation and dependency order, bounded concurrency, shared
  request and token budgets, and explicit outcomes on budget exhaustion.
- Core built-in toolset: `read_file`, `edit_file` (structured search/replace
  and anchored patches), `create_file`, `delete_file`, `move_file`, `glob`,
  `list_dir`, `grep`, `run_command` (PTY/pipe + spill-to-CAS), `ask_user`, and
  `web_fetch`.
- Scout, planner, implementer, verifier, investigator, reviewer, and archivist
  roles interpreted by one run engine.
- Prompt and programmatic roles with declared tools, context budgets, evidence
  obligations, and authority limits.
- Authenticated subagents with bounded context, independent budgets, parent
  owned cancellation, typed reports, and no authority minting.
- Prefix-stable context compiler (immutable session prefix, append-only
  transcript, volatile suffix) with hierarchical `AGENTS.md` / `CLAUDE.md`
  discovery, pre-dispatch token counting, semantic compaction preserving
  provider invariants, prompt-cache/cost accounting, and generation-backed
  repository retrieval that injects source-linked facts under the context
  budget.
- Durable session records, explicit pinned notes, governed semantic memory,
  source links, dependency validity, correction, supersession, expiry, and
  forgetting.

## Workspace and change authority

- Workspace identity, trust inspection, digest-pinned grants, revocation,
  dirty state, expiring leases and worktree ownership.
- Private host state outside repository control, protected paths and
  disclosure checks on file mentions, instructions, images and remote reads.
- Bounded child environments, closed inherited handles, process group
  supervision and distinct process exit, cancellation and cleanup outcomes.
- Whole file and scoped reads with exact digests and generation identities.
- Direct guarded edits with preimage checks, write fences, no clobber behavior,
  exact postimages, and receipts.
- Isolated worktrees or overlays for risky and multi file changes.
- Internal immutable baseline and candidate staging for verification.
- Multi file transactions, rollback and recovery, external editor conflicts,
  symlink, FIFO, hardlink, directory replacement, and permission controls.
- Publication from isolated work with full patch review, approval bound to
  target preimages and base revision, and retained work on cleanup failure.

## Repository intelligence

- Ignored path discovery, file metadata and language classification, text,
  documentation and script search, structural outlines, import resolution,
  symbol definitions and references, call and dependency graphs, and language
  server producers.
- Immutable content-addressed index generations keyed by workspace identity,
  repository revision, ignore-policy digest, producer identity and input
  digests. Generations report `fresh`, `partial`, `stale`, or `invalid` status,
  coverage, unresolved closure, and producer failures.
- Incremental updates for edits, creates, deletes, renames, branch changes and
  ignore-rule changes, with watcher invalidation, overflow recovery, and a
  full-scan comparison path.
- A durable index namespace with file metadata, symbols, relations, producer
  receipts, codemap projections, and generation-scoped retrieval cache entries.
  Exact source bodies use a separate private retention policy from redacted
  observation artifacts.
- Codemaps are derived projections over indexed facts. They expose repository
  roots, packages/modules, entry points, configuration, build/test structure,
  documentation, scripts, generated files and dependency neighborhoods, with
  source references and generation dependencies for each item.
- Retrieval queries return bounded ranked results with source paths/ranges,
  content digests, generation identity, producer identity, coverage,
  unresolved closure, freshness, and truncation status. Results guide context
  and investigation without granting mutation or verification authority.
- Explicit index and codemap inspection, refresh and query controls expose
  freshness, coverage, unresolved dependencies and unavailable producers.

## Verification and toolchains

- Versioned verification plans, typed DAGs, input manifests, tool profiles,
  attempts, artifacts, claims, witnesses, comparisons, decisions, and receipts.
- Native project profiles for tests, builds, linters, formatters, compilers,
  and language servers.
- External formal profiles for Lean, TLA+, Alloy, Z3, Coq/Rocq, and Souffle.
- Polyglot profiles for Rust, Python, C, Go, JVM, HDL, and other supported
  languages where a real engine and oracle are available.
- Candidate staging, baseline and candidate execution, same scope comparison,
  bounded investigation, hypothesis budgets, witness reduction and replay.
- Per-platform sandbox policies for file reads, writes, child processes and
  network access, with enforcement probes and explicit unavailable results.
- Honest maturity states for every tool and host profile. No version probe,
  generated result, callback simulation, or caller supplied success boolean
  qualifies a feature.

## Providers and BYOK

- Native OpenAI Responses and Chat Completions routes.
- Native Anthropic Messages route and explicitly declared Anthropic OpenAI
  compatibility route.
- Native Google Gemini, AWS Bedrock, Google Vertex AI, and Azure OpenAI routes.
- OpenRouter, LM Studio native, vLLM, Ollama, custom local endpoints, and other
  qualified local or router routes.
- Documented CLI bridges for supported provider login flows.
- Strict trust separation between user-global provider/credential config and
  untrusted repository `laccolith.toml`.
- Route-specific encoders, Angstrom stream state machines over `libcurl`,
  capability reports, model discovery, retention and state policy, prompt-cache
  and token-count accounting, retry, cancellation, cost accounting, and
  redaction.
- Goal-based setup wizard, credential references, OS keychain or environment
  integration, effective configuration view, provider probe, doctor, rotation,
  deletion, and headless CI setup.
- One named route registry, per-purpose defaults,
  distinct metadata and billable probes, and explicit destination changes.
  Four native wire dialects are implemented: OpenAI Responses, OpenAI Chat
  Completions, Anthropic Messages and Gemini. Azure, OpenRouter and Anthropic
  compatibility reuse those dialects with narrower route-specific
  qualification. Bedrock signing, Vertex identity, native LM Studio and
  supervised CLI bridges are unavailable. See the
  [route qualification matrix](provider-and-setup-plan.md#route-qualification-matrix).

## External tools and extensions

- Hooks and skills with trusted scope, versioning, lifecycle, and failure policy.
- MCP client and server support with per server identity and tool grants.
- Browser and visual artifact tools with isolated sessions, target identity,
  read only defaults, interaction approval, capture budgets, and cleanup.
- Supervised process extensions, qualified WASM modules, language server
  producers, editor integration, and import/export adapters.
- Native Dynlink only for trusted in process OCaml code. It is not the untrusted
  extension boundary.

## Storage, recovery, and diagnostics

- SQLite journal on a dedicated single-writer Eio domain (WAL mode) with schema
  migrations, projections, snapshots, retention, orphan cleanup, idempotency,
  and recovery receipts.
- Separate durable namespaces for sessions/effects, repository index facts,
  codemap projections, retrieval caches, and governed memory. Index and memory
  writes use the same host-owned writer but keep their domain models separate.
- Content-addressed bounded artifacts (CAS) with private selectors, large tool
  output spilling, and redacted persistence. Repository source artifacts are
  governed by an explicit private retention and disclosure policy; redacted
  observation CAS is not used as the source identity for index generations.
- Exact private recovery data kept separate from redacted transcripts,
  checkpoint-aware retention, integrity checks and deletion controls.
- Exclusive session resumption, crash reconciliation, rejection of unsupported
  state, storage exhaustion handling and a release-time upgrade policy.
- Separate `resume`, `replay`, `reexecute`, and `inspect` operations.
- Local structured diagnostics, timing, resource counters, cleanup outcomes,
  and explicit user export. No hidden telemetry.

## Release qualification

- Tiered platform qualification: Linux and macOS as Tier 1; Windows via WSL2
  first, with native Windows promoted to Tier 1 only after passing its
  independent qualification suite.
- Positive, negative, unavailable, incomplete, cancellation, crash, stale basis,
  malformed protocol, cleanup, and redaction cases for each feature family.
- Frozen paired task corpus, fault injection, security review, reproducible
  binaries, checksums, signatures, SBOM, clean machine smoke, upgrade, rollback,
  and release receipts.
