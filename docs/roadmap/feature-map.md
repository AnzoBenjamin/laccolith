# Complete product feature map

Laccolith is a local first, BYOK coding CLI with a single OCaml host, a
versioned command and event protocol, a guarded workspace authority, and an
evidence model. The feature families below are the product target. The
production workplan defines the order and gates for building them.

## Interaction and control

- Conversational TUI with run timeline, workspace, evidence, and change views.
- Headless JSON commands with the same events, receipts, terminal states, and
  exit codes as the TUI.
- Plan, inspect, run, verify, investigate, review, replay, context, provider,
  trust, worktree, and session controls.
- Risk based policy for reads, writes, process execution, remote targets,
  credential use, publication, and extension installation.
- Keyboard navigation, plain output, color independent state, resize, paste,
  interrupt, scrollback, reconnect, and crash restoration.

## Agent runtime

- Scout, planner, implementer, verifier, investigator, reviewer, and archivist
  roles interpreted by one run engine.
- Prompt and programmatic roles with declared tools, context budgets, evidence
  obligations, and authority limits.
- Authenticated subagents with bounded context, independent budgets, parent
  owned cancellation, typed reports, and no authority minting.
- Context compiler with trusted instruction scopes, repository retrieval,
  progressive disclosure, semantic compaction, pinned control state, and cost
  accounting.
- Durable session records, explicit pinned notes, governed semantic memory,
  source links, dependency validity, correction, supersession, expiry, and
  forgetting.

## Workspace and change authority

- Workspace identity, trust policy, dirty state, leases, and worktree ownership.
- Whole file and scoped reads with exact digests and generation identities.
- Direct guarded edits with preimage checks, write fences, no clobber behavior,
  exact postimages, and receipts.
- Isolated worktrees or overlays for risky and multi file changes.
- Internal immutable baseline and candidate staging for verification.
- Multi file transactions, rollback and recovery, external editor conflicts,
  symlink, FIFO, hardlink, directory replacement, and permission controls.
- Publication from isolated work with explicit review and approval.

## Repository intelligence

- Ignored path discovery, metadata and path index, text search, documentation
  and script search, structural outlines, import resolution, symbol relations,
  call and dependency graphs, and language server producers.
- Content addressed index generations, watcher invalidation, query caching,
  unresolved closure, producer identity, coverage, and freshness.
- Retrieval results that guide context without granting mutation authority.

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
- Honest maturity states for every tool and host profile. No version probe,
  generated result, callback simulation, or caller supplied success boolean
  qualifies a feature.

## Providers and BYOK

- Native OpenAI Responses and Chat Completions routes.
- Native Anthropic Messages route and explicitly declared Anthropic OpenAI
  compatibility route.
- OpenRouter, LM Studio native, vLLM, Ollama, custom local endpoints, and other
  qualified local or router routes.
- Documented CLI bridges for supported provider login flows.
- Route specific encoders, stream state machines, capability reports, model
  discovery, retention and state policy, retry, cancellation, cost accounting,
  and redaction.
- Goal based setup wizard, credential references, OS keychain or environment
  integration, effective configuration view, provider probe, doctor, rotation,
  deletion, and headless CI setup.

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

- SQLite journal with schema migrations, projections, snapshots, retention,
  orphan cleanup, idempotency, and recovery receipts.
- Content addressed bounded artifacts with private selectors and redacted
  persistence.
- Separate `resume`, `replay`, `reexecute`, and `inspect` operations.
- Local structured diagnostics, timing, resource counters, cleanup outcomes,
  and explicit user export. No hidden telemetry.

## Release qualification

- Independent Linux, macOS, and Windows support matrices.
- Positive, negative, unavailable, incomplete, cancellation, crash, stale basis,
  malformed protocol, cleanup, and redaction cases for each feature family.
- Frozen paired task corpus, fault injection, security review, reproducible
  binaries, checksums, signatures, SBOM, clean machine smoke, upgrade, rollback,
  and release receipts.
