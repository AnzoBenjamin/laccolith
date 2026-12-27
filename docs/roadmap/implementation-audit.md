# Implementation audit through Phase 6

**2026-12-27 · Ubuntu 24.04 and macOS 15 · dev and release matrix passed at `0033a12`**

[Native validation run 52062197926](https://github.com/AnzoBenjamin/laccolith/actions/runs/52062197926)
covers the PTY fix. The subsequent transaction, sandbox and validation
changes below need their own run artifacts. Check the source revision and
tree digest before applying these results to any checkout. The release profile
is a Dune build configuration. The executable reports `0.1.0-dev` and native ABI
3. There is no stable on-disk upgrade contract. The
[workplan](production-workplan.md) defines six gates through Phase 6. Phase 4
is unassigned.

## Gate checklist

| Gate | Evidence and current implementation | Still unqualified |
|---|---|---|
| M1.0 · Native foundation | Both profiles built and ran on Ubuntu and macOS, linked curl and SQLite, and completed the full fixture list. The Linux missing-library probe failed as expected. | The original macOS artifacts show a deployment target warning. Check the newer deployment and ABI probes before making compatibility claims. WSL2, user provisioning and the full OS-specific fault matrix remain open. |
| M1.1 · Pure core | 8,010 property checks: evidence decisions, invalid transitions, replay/codec truncation, shell eligibility, patch equivalence and typed tool-registry decoding including transaction arrays. | Exhaustive correlation for every future attempt, claim and receipt; cryptographic authenticity of local journal data. Some host and persistence boundary fields remain strings. |
| M1.2 · Host and store | Mutation and runtime fixtures cover no-clobber, ambiguous create, mode preservation, stale bases, lock contention, interrupted edits, rollback, process admissions/results, transaction kill boundaries and restart recovery. Model-facing multi-file edits use one reviewed, ordered transaction manifest and private per-path recovery images. | Full-disk, storage corruption and every native syscall failure combination; secure erasure of old DB pages/backups; exhaustive descendant and platform cleanup behavior. Mixed publication/transaction images remain pending for inspection. |
| M1.3 · Agent and UI | Both CI platforms passed headless and PTY journal parity, narrow and wide terminal runs, the 128 KiB backpressure case and the large paste. Fixture cache hits appear in the HUD and usage journal. Replay sends no requests. | Live-provider cache hits, full daily-use parity, display-cell width, accessibility and wider terminal coverage. |
| M2.1 · Verification | Verification records file contents and modes, selection, declared implementation paths, checker identity, environment and sandbox invocation. Linux exercises read-only source, private scratch and denied writes. Both macOS jobs at `0033a12` correctly refused an unavailable backend. | Full transitive library and toolchain identity, immutable validation on macOS, complete case coverage and authenticated provenance. Arbitrary commands remain observations. |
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

1. **Finish native platform qualification.** The macOS jobs at `0033a12`
   reported Zig objects targeting 15.8.3 while linking for 15.0. The build now
   selects the Zig target explicitly and inspects its Mach-O load commands.
   Preserve the missing-library and incompatible-ABI probes. A successful
   runner does not establish support for every OS patch level. WSL2 and
   clean-machine user setup remain untested.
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
- Keep direct multi-file edits subject to one fresh approval. Readers may see
  intermediate states. Use an isolated checkout when that is unacceptable.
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
- The loopback transaction fixture hashes both complete files independently,
  including a quoted Unicode path, and compares the ordered manifests with
  the review and the journal. Mutation tests cover changed surrounding bytes,
  changed mode, target order, one-use grants and unavailable members.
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

## Matrix evidence

All four [run artifacts](https://github.com/AnzoBenjamin/laccolith/actions/runs/52062197926)
recorded revision `0033a12a6d7c9d7cc14c7fbb7e20d52744d28d34`, 136 files,
1,070,483 bytes and unchanged SHA-256
`5e6c91c2f4ec2f3b3b67dc0cb16c84e1d42e08afe123b2b06eb51ce3ee600faa`.
Each reported 257 main checks passed, zero failed, 8,010 core property checks,
129 publication checks, successful bidirectional PTY backpressure and a
completed large paste. The jobs used OCaml 5.5.2, Dune 3.25.0 and Zig 0.17.1.

| Runner | Dev | Release | Verification branch |
|---|---|---|---|
| Ubuntu 24.04 | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52062197926/job/160977576762) | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52062197926/job/160977577070) | 51 checks, external read denied |
| macOS 15 | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52062197926/job/160977576996) | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52062197926/job/160977577057) | 47 checks, sandbox unavailable and refused |

Later runs produce `evidence/<profile>.evidence.json` alongside the logs,
package resolution, direct linkage and both source manifests. The report
lists expected, observed and unresolved fixtures. A failed fixture keeps its
exit status. A changed source revision or digest prevents a pass. The
manifest includes symlink targets without following them, excludes real
`.git` and `_build` directories and rejects unexpected file types.
Pre/post equality cannot detect every transient change during the run.

The observation probe tests fresh canaries, a read-only workspace, writable
scratch and a loopback listener with a positive control. Failure leaves the
backend unavailable. Even a successful Seatbelt observation probe does not
qualify macOS for the built-in immutable Dune profile.
