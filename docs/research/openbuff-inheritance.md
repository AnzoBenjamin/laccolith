# Openbuff contracts to inherit

This is a product contract inventory, not a porting checklist. Each item must
be re-expressed in OCaml with an executable positive case, a planted negative
case, and an honest unavailable state before it is considered complete.

## Request and agent runtime

- Local BYOK provider routing with no hosted fallback.
- Prompt agents and programmatic agents under one host loop.
- Subagents with authenticated role and task identity.
- Context budgets, semantic compaction, pinned control state, and retrieval
  cache invalidation.
- Provider retry, failover, admission, and cancellation with one owner.

## Workspace and mutation authority

- Exact-byte conditional writes and deletes.
- Read-before-edit capabilities bound to path, scope, run, project, and basis.
- Cooperative mutation serialization for participating instances.
- External editor detection and workspace revision invalidation.
- Multi-file transactions with durable receipts and recovery.
- No-clobber moves, symlink and FIFO negative controls, and protected paths.

## Repository intelligence

- Path, symbol, import, markdown, script, and CI metadata indexing.
- Language-aware import resolution with unresolved closure surfaced honestly.
- Incremental native watches and content addressed generations.
- Query results with match evidence and generation identity.
- Precise producer integration through trusted language tools.

## Verification and toolchains

- Versioned plans, result payloads, evidence references, and composite graphs.
- Native execution admission with cwd, argv, environment, limits, ownership,
  cleanup, and executable identity.
- Linux, macOS, Windows, and deterministic WASM profiles with fail-closed
  unavailable states.
- Candidate staging, two-revision comparison, bounded investigation, and
  witness replay.
- Pure canonical evidence reducer checked against an independent model.
- Independent receipts for actual consumption of generated artifacts.

## Memory and durable records

- Six memory layers with project and user-global privacy boundaries.
- Append-only event source with derived projections and recovery.
- Extraction outbox and poison-job quarantine.
- Source-linked claims with freshness, revocation, contradiction, and expiry.
- Session snapshots that reference immutable message bodies.

## Toolchain verification source

The main reference is the Openbuff toolchain-verification plan at
`../.agents/sessions/toolchain-verification/PLAN.md`. Laccolith should preserve
its distinction between planned, scaffolding, working integration, accepted
capability, and shipped capability. A descriptor, parser, or simulated callback
does not close a feature row.


## Inheritance review

Openbuff provides a strong source of safety contracts, but Laccolith does not
inherit every subsystem at the same release priority.

### Keep for the first production loop

- Exact basis checks, no-clobber writes, protected path handling, and
  postimage receipts.
- Host-owned process admission, output bounds, cleanup observation, and
  explicit uncertain outcomes.
- Versioned claims and receipts with freshness, coverage, contradiction, and
  unavailable states.
- Bounded repository retrieval with generation identity and honest partial
  coverage.
- Local BYOK routing with redacted configuration and one retry/admission owner.
- Headless and interactive projections over one host journal.

### Rewrite before implementation

- Replace the inherited “typed effects everywhere” framing with a versioned
  command and event algebra. Local OCaml effects may implement the interpreter,
  but are not the recovery protocol.
- Use direct guarded edits for ordinary work and isolated worktrees or overlays
  for risky tasks. Keep immutable candidates for verification comparisons.
- Replace approval on every conceptual capability with risk classes and a
  workspace policy that allows bounded reads by default.
- Replace “verified” as a general response property with explicit evidence
  levels for unverified, observed, validated, reviewed, and verified output.
- Keep all inherited feature families in the product. Give subagents, memory,
  formal engines, MCP, browser tools, plugins, and worktrees their own host
  contracts and acceptance gates.
