# Implementation audit through Phase 6

**2026-12-26 · Linux x86-64 · fresh development and release-profile validation passed · cross-platform gates remain open**

This is a working-tree assessment, not a release certification. The current
HEAD is `ec951ac`; the assessed tree includes uncommitted implementation,
test, CI and documentation changes. Both Dune profiles built in fresh
out-of-checkout directories. `release` here means Dune's release profile, not a
packaged or signed release. The executable reports `0.1.0-dev` and native ABI
3. There is no stable on-disk upgrade contract. The
[workplan](production-workplan.md) defines six gates through Phase 6; Phase 4
is unassigned. Later features remain out of scope.

## Gate checklist

| Gate | Exercised in the current Linux tree | Still unqualified |
|---|---|---|
| M1.0 · Native foundation | Fresh local dev/release and GitHub Ubuntu 24.04 dev/release passed. macOS 15 dev/release compiled and linked system curl/SQLite and ran binaries; fixture failures exposed `waitpid(EINTR)`, unqualified Seatbelt behavior, and PTY output drainage. Local fixes now pass both profiles. The Zig archive deployment target is pinned to macOS 15.0. | Commit `221f75d` is awaiting another macOS matrix run. WSL2, clean-machine provisioning, full OS-specific failure matrix, terminal cell-width behavior and exhaustive descendant cleanup remain unqualified. |
| M1.1 · Pure core | 8,010 property checks: evidence decisions, invalid transitions, replay/codec truncation, shell eligibility, patch equivalence and typed tool-registry decoding including transaction arrays. | Exhaustive correlation for every future attempt, claim and receipt; cryptographic authenticity of local journal data. Some host and persistence boundary fields remain strings. |
| M1.2 · Host and store | Mutation and runtime fixtures cover no-clobber, ambiguous create, mode preservation, stale bases, lock contention, interrupted edits, rollback, process admissions/results, transaction kill boundaries and restart recovery. Model-facing multi-file edits use one reviewed, ordered transaction manifest and private per-path recovery images. | Full-disk, storage corruption and every native syscall failure combination; secure erasure of old DB pages/backups; exhaustive descendant and platform cleanup behavior. Mixed publication/transaction images remain pending for inspection. |
| M1.3 · Agent and UI | A same-script read-tool fixture compares ordered journal kinds and tool outcomes through headless JSON and a real narrow PTY; separate narrow and wide PTYs run prompts. A fixture provider-reported cache hit is shown in the TUI HUD and persisted in the usage journal; replay emits no provider requests. macOS exposed and drove a PTY-drain shutdown fix that passes in the fresh local dev/release suites. | The fix awaits macOS CI rerun. macOS/Windows terminal behavior, display-cell width/accessibility and a live-provider cache hit remain unqualified. Fixture counters are not live-service qualification. |
| M2.1 · Verification | Verification manifests bind admitted file content/modes, test selection, declared implementation paths, checker identity, controlled environment and sandbox invocation; stale mutations, removed cases, unavailable backend and denied source writes have negative fixtures. Linux Dune read-only/source and scratch probes passed locally. macOS Seatbelt is now reported unavailable until its allowed/denied probes pass. | Full transitive host-library/toolchain identity, a qualified macOS Seatbelt backend, complete case coverage and cryptographic provenance. Arbitrary commands remain observations, not verified claims. |
| M2.2 · BYOK and transactions | Four native stream dialects have loopback tests for request/response, model limits, usage, redaction, malformed/disconnected streams and conservative no-retry behavior. Azure auth and OpenRouter retention semantics have unit coverage; preset, doctor and custom-route setup paths are exercised. Model-facing multi-file tool preflight, review, commit, rollback, interruption after commit and reconciliation, and direct transaction crash recovery are exercised. | Bedrock signing, Vertex identity, native LM Studio, supervised CLI bridges and the complete Azure/OpenRouter/compatibility route qualification matrix remain open. No live provider calls. |

## Verified simplifications and authority boundaries

- **One approval path.** [Read dispatch](../../host/tool_dispatch.ml) cannot
  invoke mutations or processes. A proposal captures validated arguments,
  preview and application closure. `Always` is scoped to a live workspace,
  session, trust epoch and selected route/model; it is revocable, expires, and
  requires a fresh one-use proposal for each application. It is not recovered
  as authority from a journal. See
  [ADR-018](../architecture/decisions.md#adr-018--reuse-a-scoped-decision-never-a-proposal).
- **One source of route selection.** [Registry](../../host/config_trust.ml)
  accepts typed route records and a restricted `registry_version = 1`
  grammar. Unknown, incomplete, duplicate or malformed values are rejected
  without silent rewrite. `init` and `provider add` require explicit route
  details; ambient credentials do not choose a destination. Trust cannot
  override the user-owned provider endpoint.
- **Disclosure before redaction.** Explicit `@file` attachments require current
  workspace trust. Prior context is bound to workspace/trust and resolved
  destination/credential scope. Output and persistence are sanitized as defense
  in depth; redaction never grants disclosure. These checks have local planted
  secret fixtures, not live-provider qualification.
- **No inferred recovery authority.** Direct mutation recovery uses typed
  operation/workspace/session scope and the original mode. Exact preimages are
  private and digest-checked. Process admissions retain argv fingerprint,
  origin, limits and cleanup observations; a missing terminal record stays
  pending. Explicit unknown acknowledgement cancels the old continuation,
  resets future provider context and never retries an ambiguous effect.
- **Publication is observable, not magically atomic.** A reviewed plan is
  durable before Git application. The installer inherits the base lock. On
  restart, recovery only settles exact all-before/all-after states; mixed,
  conflicting, malformed or foreign states remain pending, and the checkout is
  retained. Recovery does not reapply a patch.
- **One typed tool registry.** Provider schemas, host argument validation and
  risk classification derive from the same pure declarations. This does not
  imply every planned tool exists.
- **Incremental projection is an optimization.** Bounded journal queries and
  `Session_view` checkpoints are compared with the authoritative journal/replay.
  The 14,000-row fixture reports full projection, bounded drawer, delta and
  refresh timings; local measurements are not a performance guarantee.
- **Verification is conservative.** Evidence bundles keep redacted CAS output
  and replayable scope/outcome metadata. Replay validates consistency of local
  records; it is not a signature and cannot prove a remote provider completed
  work. Linux built-in Dune checks use enforced read-only source and separate
  scratch output when the sandbox passes its positive/negative probes. An
  unavailable backend is reported as unavailable, not validation.

## Remaining debt and acceptance conditions

No known P0 contract violation remains in the exercised Linux paths. That is
not a claim of routine-use safety on unqualified platforms or release
readiness. The following gaps remain before broader claims or Phase 7 scope.

### P1 · Before broader platform or evidence claims

1. **Qualify native platforms and the CI matrix.** Fresh local Linux dev/release
   and GitHub Ubuntu dev/release passed. GitHub macOS 15 compiled and linked the
   native binary but fixture runs failed on `waitpid(EINTR)`, unqualified
   Seatbelt behavior and PTY output drainage. Fixes are present locally and
   await a rerun. WSL2 and clean-machine user setup remain untested. The script
   records platform package resolution and pre/post source-tree digest; its
   Linux missing-lib probe fails closed. GitHub also warns that current
   workflow actions target Node 20 and are forced to Node 24. Acceptance:
   successful macOS dev/release fixtures and qualification for each claimed OS.
2. **Bound the verification claim to captured inputs.** The built-in Linux
   Dune path has read-only source and scratch output checks. Arbitrary commands
   stay at observation level. Dynamic dependency closure, all environmental
   inputs and every temporary source mutation are not proven for general
   profiles. Acceptance: expand immutable-input and changed-dependency tests
   per profile before raising its evidence level.
3. **Keep local evidence limits explicit.** Bundle replay checks receipt,
   recorded decision, scope and redacted artifacts, and detects missing,
   corrupt or inconsistent data. It does not authenticate a mutable local
   database, attest the host, or prove a provider's remote outcome. Secure
   erasure of old SQLite pages, backups and storage blocks is not promised.
4. **Expand process cleanup qualification.** Kill fixtures cover selected
   before-admission, admitted and post-result boundaries and model/local
   request interruption. They do not exhaust every native spawn, timeout,
   descendant, disk-full and OS-specific interleaving. Ambiguous outcomes must
   remain pending; do not add automatic retries as a substitute for those tests.

### P2 · Before expanding product scope

- Add a complete route/credential matrix and local fixtures for remaining
  adapters before describing them as qualified. There were no live provider
  requests in this validation.
- Add model-facing multi-file transactions only with explicit approval,
  rollback and restart cases; current direct multi-file install can have
  visible intermediate states.
- Expand the TUI's terminal geometry, display-cell width, accessibility and
  platform tests. Current paste regression proves exact bytes through a local
  PTY, not every terminal emulator.
- Keep the registry's restricted line grammar explicit. It is not general TOML;
  nested config and migration require a deliberate versioned design.
- Keep planned index producers, interactive child input, `ask_user`, `web_fetch`,
  broader formal profiles and subagents out of the shipped-feature list until
  each has positive, planted-negative and honest-unavailable tests.

## Provider fixture coverage

The local HTTP fixture exercises the real curl/CLI boundary for OpenAI
Responses, OpenAI Chat Completions, Anthropic Messages and Google Gemini. It
checks grouped calls across steps, continuation order, replay/resume, missing
versus zero usage, explicit denials, invalid JSON, terminal ordering, HTTP
errors, disconnects, probes and interruption. The fixture also checks that:

- `models/fixture` and `fixture` select distinct Chat Completions records,
  and a failed catalog fetch preserves the explicitly selected ID.
- A Gemini input limit of 8,192 gives a 7,372-token estimated input budget
  independent of its output limit. A combined 8,192-token window with 2,048
  reserved for output gives 5,529 instead.
- Anthropic requests, including continuations and probes, respect a reported
  2,048-token output maximum. Unknown or higher maxima retain the 4,096 default
  unless the combined window constrains it further.
- A completed response with unexpected tools from a text-only model records
  usage and settlement, admits no tools, and leaves the session resumable.
  An interrupted response still leaves a pending attempt.
- A simulated SQLite failure after the model-facing multi-file transaction
  commits leaves its outer tool admission pending; resume reconstructs one
  transaction result from the ordered manifest and does not repeat the write.

The route registry currently supports four native wire dialects: OpenAI
Responses, OpenAI Chat Completions, Anthropic Messages and Gemini. Azure
OpenAI, OpenRouter, Anthropic compatibility and local OpenAI-compatible
services use the applicable generic dialect and have narrower route-specific
coverage. The setup menu offers those presets and a custom endpoint path.
Bedrock, Vertex authentication/signing, native LM Studio and supervised CLI
bridges remain unavailable; they are not counted as qualified routes.

The PTY fixture checks input-only versus combined usage displays, trust
revocation and reviewed regrant, same-script headless/TUI journal parity,
and narrow/wide terminal runs. Session tests also assert that switched
destinations and changed credential fingerprints do not inherit old provider
context. These fixtures are loopback-only; no live endpoint or billable request
was used. Provider reasoning/signature replay, retry-after interpretation,
rate/cost limits, full-route retention, and live cache-hit behavior remain
unqualified. See the
[route matrix](provider-and-setup-plan.md#route-qualification-matrix).

## Reproduce

Use the pinned development environment described in the repository setup. No
provider keys or external inference services are required.

```sh
export PATH="$HOME/.cache/laccolith-tools/usr/bin:$PATH"
export OPAMROOT="$HOME/.cache/laccolith-tools/opam"
eval "$(opam env --switch=laccolith)"

scripts/validate.sh "$(mktemp -d)" dev
scripts/validate.sh "$(mktemp -d)" release
git diff --check
```

On **2026-12-26**, fresh out-of-checkout Linux x86-64 validation directories
`/tmp/laccolith-filebounded-dev.DGN1i0YP` and
`/tmp/laccolith-filebounded-release.wwPr1D3q` completed with the toolchain checks in
the script (OCaml 5.5.2, Dune 3.25.0, Zig 0.17.1). Each profile ran `dune
build @all` and forced the full test suite. The main Laccolith unit suite
reported 257 passed and 0 failed; separate fixtures reported 8,010 core
property checks, 51 verification regression checks, 129 publication regression
checks and four provider dialects, plus registry, projection, mutation,
disclosure, runtime, session, TUI, CLI and sandbox coverage. The sandbox
negative probe denied an external read. Both profiles completed; the executable
identified itself as `0.1.0-dev` (sys ABI 3). `git diff --check`, local
Markdown-target checks, shell syntax and Python fixture syntax also passed
after the final documentation/test edits.

The source-tree manifest recorded 140 files and 1,122,213 bytes; both profiles
reported digest `9024804dd37cff18588944299b75d02d59c07918fb0591bf74aea9e310d2b57b`
and confirmed the tree stayed unchanged. The validation script runs native
regressions and loopback fixtures serially with per-fixture timeouts, named start markers and process-group cleanup, so a
stalled platform case reports its identity and bound.
The missing-lib probe failed with an unresolved `curl_easy_cleanup` symbol as
expected. Both profiles disabled Dune's cache but used the installed local
opam/system toolchain; they are not clean-machine builds. The Ubuntu remote artifacts are available from run 52013613581. Its macOS jobs
remain queued for runners; a preceding macOS run failed on the `EINTR`,
Seatbelt and PTY issues above. Fixes are pushed in `221f75d`; no final macOS
runtime qualification is claimed. The Apple Silicon Zig-library cross-compile
is not a substitute.
