# Implementation audit through Phase 6

## Current Linux scope

The [remediation ledger](phase-6-remediation.md) maps all 20 findings to the
implementation, permanent fixtures and known limits. The current Linux
runner schedules 31 fixtures per profile. Its two source snapshots, fixture
records and binary checks are separate from the isolated Dune action counts.
Keep both milestone gates open. No live service, independent reviewer or
other platform is qualified by these local runs.

## December 28 local review

**Milestones 1 and 2 remain open.** At `3ffefd1` the Linux x86-64 dev and
release profiles each passed 28 of 28 fixtures. Additional checks found six
blockers involving verification admission, runtime identity, empty test sets,
plan review, undo after a mode change and process cleanup. See the
[20 findings](phase-6-review.md), [reproduction cases](phase-6-checks.md) and
[current actions](production-workplan.md#current-audit-actions). This result
covers the local source before the audit edits. Live services and other
platforms were not requalified.

## Historical evidence and scope

See [CI and releases](../ci-and-releases.md) for the current matrix,
per-target evidence, manual packaging and publication controls. The
[prior native validation run](https://github.com/AnzoBenjamin/laccolith/actions/runs/52173174286)
at `395a7fb` passed 24 fixtures per profile on Ubuntu 24.04 x86-64 and
macOS 15 ARM64 with ABI v5. That evidence predates the expanded matrix.
The older ABI v3 results below remain tied to their original commit.
Development builds report `0.1.0-dev`. A manually requested release embeds
its selected version. There is no stable on-disk upgrade contract.

## Orchestration follow-up status

The 2026-12-28 [orchestration contract](../architecture/orchestration.md) and
ADR-037 add target requirements, not new implementation evidence. Existing
fixture results below do not qualify shared resource admission, fair
concurrent tool scheduling, hierarchical budget reservations, child lifecycle
and joins, or the complete native behavioral contract.

Current tool dispatch is sequential. Linux fixtures exercise the bounded
filesystem workers, a reusable TUI executor and the dedicated store writer.
They cover delayed reads and synchronization, joined cancellation, owner-only
settlement and recovery. Track the broader [follow-up gates](production-workplan.md#orchestration-follow-up-gates)
independently. Keep subagents unavailable until the lifecycle, accounting,
parent-death and report-provenance scenarios have executable evidence.

## Language review follow-up

Use the current profile's evidence JSON to establish which fixtures ran.
The earlier hosted matrix cannot qualify the following working-tree changes.

| Boundary | Executable checks and limitations |
|---|---|
| OCaml core and host | `core_properties`, `registry_regressions` and `capability_types.sh` cover checked transitions, typed nested tasks and edits, tool result types, read scope and transaction stages. `capability_regressions` checks range failures, alias revocation and stale or foreign observations. Line reads are host-only. |
| Recovery | `runtime_regressions` checks contradictory admissions and settlements, missing evidence and full versus split projection. `mutation_regressions` checks restarts across real writes, compensation and failed directory sync. The host syscall injection uses the Linux test linker. A visible create with unproven ownership remains unresolved. |
| Native ABI and SQLite | `native_abi.sh` checks ABI v6 layouts, pointer targets, function and callback signatures, error and launch values, clock failure, allocation faults, short reads and process-group probes. `sqlite_regressions` checks setup, contention, typed parameters, statement reuse, redaction and suppressed writes. |
| Providers | `streaming_regressions` checks SSE splits, EOF and allocation growth. `bedrock_regressions` checks binary frame splits and incomplete prefixes. `provider_fixture.py` independently constructs events and checks signed request details. Supported Bedrock content is text and client tool calls. Catalog discovery and live AWS qualification remain open. |
| Eio and TUI | `runtime_io_regressions` checks shutdown, backpressure, owner callbacks and late accounting. `session_fixture.py` verifies cancellation with silent connections, command and verification cleanup, terminal disconnects, redaction, resize and changed rows. Full layout still precedes row comparison. |
| Index | `search_regressions` compares discovery with Git, exercises unsupported rules and measures native substring search. `outline_regressions` checks syntax-only declarations, signatures, ranges and labelled fallback. No graph or persistent index is implied. |
| Validation | `validation_fixture.py` checks process deadlines, cleanup and evidence completeness. Shell orchestrates the pinned build and link probes. Python owns bounded process execution and report validation. |

The SSE allocation fixture measures cumulative allocations with input chunks
already prepared. Its ratio check detects repeated copying of an unfinished
line. Provider latency and peak resident memory require separate measurements.

## Gate checklist

| Gate | Evidence and current implementation | Still unqualified |
|---|---|---|
| M1.0 · Native foundation | ABI v6 on Linux x86-64, C layout and Zig signature checks, fault-injected filesystem and process primitives, terminal backpressure, curl response metadata and typed SQLite. | Current macOS, Windows, WSL2 and other CPU targets, system CA and proxy variations, and all OS-specific faults remain open. |
| M1.1 · Pure core | 8,422 core checks cover purpose and claim binding, conflicting identities, coverage, checked transitions, codec truncation, shell eligibility, patches and typed decoding. Generated recovery and run traces are counted separately. | Some host and persistence fields remain strings. The journal cannot establish its own authenticity. |
| M1.2 · Host and store | Mutation and runtime fixtures cover no-clobber, ambiguous create, mode preservation, stale bases, lock contention, interrupted edits, rollback, process admissions/results, transaction kill boundaries and restart recovery. One-use approvals cover ordered basis and result manifests. Mode or content drift before admission prevents all writes. Recovery images stay private. | Full-disk, storage corruption and every native syscall failure combination; secure erasure of old DB pages/backups; exhaustive descendant and platform cleanup behavior. Mixed publication/transaction images remain pending for inspection. |
| M1.3 · Agent and UI | Linux fixtures exercise headless and PTY journal parity, reviewed resumed turns, narrow and wide terminal runs, the 128 KiB backpressure case and the large paste. The renderer has deterministic Unicode display-cell tests for CJK, combining marks, emoji clusters, wrapping and composer tails. Fixture cache hits appear in the HUD and usage journal; the explicit cache probe uses an identical bounded synthetic prefix and provider-reported cached-token usage. Replay sends no requests. | Wider live cache qualification, full daily-use parity, accessibility and wider terminal coverage. |
| M2.1 · Verification | Separate pre-launch admissions, checked runtime image, exact Dune target, declared paths, observed action coverage, cancellation, final source checks and offline pair replay on Linux. | Dynamic selection and package provenance outside the captured set, assertion counts and an immutable macOS adapter remain open. Arbitrary commands remain observations. |
| M2.2 · BYOK and transactions | Eight route-specific loopback paths cover OpenAI Responses, Chat Completions, Anthropic Messages, Gemini, Vertex Gemini, native LM Studio, Bedrock ConverseStream with SigV4/EventStream and supervised CLI JSONL bridges. Existing tests cover request/response, model limits, usage, redaction, malformed/disconnected streams, conservative no-retry behavior, private bridge input and transaction recovery. Live Command Code qualification observed successful Anthropic Messages and Chat Completions requests plus a repeated cache hit for `gpt-6-luna`. | Full live qualification for every route/model, complete Azure/OpenRouter/compatibility semantics, real credential rotation/keychain/OAuth, clean-machine setup and complete retry/rate/cancellation matrix remain open. |

## Exercised behavior and limits

- **One approval path.** [Read dispatch](../../host/tool_dispatch.ml) cannot
  invoke mutations or processes. A proposal captures validated arguments,
  preview and application closure. `Always` is scoped to a live workspace,
  session, trust epoch and selected route/model; it is revocable, expires, and
  requires a fresh one-use proposal for each application. It is not recovered
  as authority from a journal. See
  [ADR-018](../architecture/decisions.md#adr-018--reuse-a-scoped-decision-never-a-proposal).
- **One source of route selection.** [Registry](../../host/config_trust.ml)
  accepts typed route records and a restricted `registry_version = 1`
  grammar. Duplicate names, unknown dialects and transport mismatches are
  rejected. Ambient credentials do not choose a
  destination. Trust cannot
  override the user-owned provider endpoint.
- **Disclosure before redaction.** Explicit `@file` attachments require current
  workspace trust. Prior context is bound to workspace/trust and resolved
  destination/credential scope. Output and persistence are sanitized as defense
  in depth; redaction never grants disclosure. These checks have local planted
  secret fixtures, not live-provider qualification.
- **No inferred recovery authority.** Direct mutation recovery uses typed
  operation/workspace/session scope. Edits, moves and deletes record the
  original mode. Creates retain the installed mode. Missing mode proof or
  permission drift blocks undo, including after restart. Exact preimages are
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
- **Verification and replay.** Evidence bundles keep redacted CAS output
  and replayable scope/outcome metadata. Replay validates consistency of local
  records; it is not a signature and cannot prove a remote provider completed
  work. Linux built-in Dune checks use enforced read-only source and separate
  scratch output when the sandbox passes its positive and negative probes.
  The checker runs in the materialized runtime. A missing runtime blocks
  validation, as does an empty or unsupported test selection. Replay rechecks
  invocation, image dependencies, purpose, action coverage, artifacts and
  settlement. Both sides of a comparison retain their own outcome.

## Remaining debt and acceptance conditions

Keep the [P0 regressions](phase-6-remediation.md#blockers) in both profiles
and track the [orchestration prerequisites](production-workplan.md#orchestration-follow-up-gates).
The following qualification gaps also remain before broader claims or Phase 7 scope.

### P1 · Before broader platform or evidence claims

1. **Finish native platform qualification.** Examine the current platform
   and package results for the exact revision. WSL2 exercises the Linux
   binary. Native Windows execution, clean-machine upgrades and the wider
   platform fault matrix still need separate qualification.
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
- Keep additional index producers, interactive child input, `ask_user`, `web_fetch`,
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
  A timeout or unexpected disconnect still leaves a pending attempt.
- Twelve successive read batches and a final answer complete in one turn on
  four dialects. The fixture checks the transmitted history, all 13 attempt
  IDs and the replayed step count.
- Terminal and headless fixtures cancel before response headers, send another
  prompt, switch models after a partial response and check retained usage.
  A supervised bridge closes its pipes before cancellation. Its process and
  request file are gone before reuse. Explicit local cancellation leaves the
  remote outcome unknown. Tests also cover timeout overrides for model calls,
  pipe and PTY commands and direct shell escapes.
- The loopback transaction fixture hashes both complete files independently,
  including a quoted Unicode path, and compares the ordered manifests with
  the review and the journal. Mutation tests cover changed surrounding bytes,
  changed mode, target order, one-use grants and unavailable members.
- A simulated SQLite failure after the model-facing multi-file transaction
  commits leaves its outer tool admission pending; resume reconstructs one
  transaction result from the ordered manifest and does not repeat the write.

The route registry supports eight explicit wire/transport paths: OpenAI
Responses, OpenAI Chat Completions, Anthropic Messages, Gemini, Vertex Gemini,
native LM Studio, Bedrock ConverseStream and supervised CLI JSONL bridges. Azure
OpenAI, OpenRouter, Anthropic compatibility and Ollama/vLLM compatibility use
the applicable generic dialect and retain narrower route-specific coverage.
The setup menu offers presets and custom endpoint paths. Bedrock signing,
Vertex project/location identity, native LM Studio events and supervised bridge
input now have deterministic loopback fixtures.

Live Command Code qualification on 2026-12-27 used the configured route
credential without exposing it. `GET /models` returned 119 records. A
Chat Completions completion with model `gpt-6-luna` returned HTTP 200 and
`OK` with 817 input and 5 output tokens. The explicit cache probe returned
HTTP 200 twice: the first request reported 2,529 input and no cache read; the
second reported 2,529 input, 4 output and 2,513 cached input tokens, with
`repeat_hit=true`. Anthropic Messages qualification through the same endpoint
also returned `OK` for `claude-sonnet-5-6` with 96 input and 4 output tokens,
and 2,136 cache-write tokens. These observations qualify the selected
Command Code route/models for this run; they do not qualify every catalog
model, route dialect or future cache window.

The PTY fixture checks input-only versus combined usage displays, trust
revocation and reviewed regrant, same-script headless/TUI journal parity,
reviewed resumed turns, narrow/wide terminal runs, and bidirectional output
backpressure. Session tests also assert that switched destinations and changed
credential fingerprints do not inherit old provider context. The renderer has
pinned display-cell tests for wide and combining Unicode. The explicit cache
probe accepts a hit only from provider-reported cached input tokens. Live
Command Code qualification observed a cache hit for `gpt-6-luna` with 2,513
cached input tokens on the repeated request. Provider reasoning/signature
replay, retry-after interpretation, rate/cost limits, full-route retention,
other live models, accessibility and wider terminal coverage remain
unqualified. See the [route matrix](provider-and-setup-plan.md#route-qualification-matrix).

## Reproduce

Use OCaml 5.5.2, Dune 3.25.0, Zig 0.17.1, Eio and Eio Main 1.7, Angstrom
0.16.1, Csexp 1.6.0, Yojson 3.0.0 and QCheck Core 0.91 for tests. Install
the native SQLite and libcurl headers and libraries. The isolated Linux
profile requires Bubblewrap with functioning namespaces. The host tests use
Git, Python 3, a C compiler, loopback sockets and a PTY. No provider keys or
external inference services are required. The first three lines below select
the local development switch. Adapt them if yours lives elsewhere.

```sh
export PATH="$HOME/.cache/laccolith-tools/usr/bin:$PATH"
export OPAMROOT="$HOME/.cache/laccolith-tools/opam"
eval "$(opam env --switch=laccolith)"

dune build @all
dune runtest --force --no-buffer
out="$(mktemp -d)"
scripts/validate.sh "$out" both
python3 -B scripts/qualify_verification.py "$out/dev/default/bin/laccolith.exe" "$out/isolated"
git diff --check
```

## Historical matrix evidence

All four [run artifacts](https://github.com/AnzoBenjamin/laccolith/actions/runs/52067814460)
recorded revision `ceb5f17f7556223dd3d7581a422b4e5a45b7ad84`, 139 files,
1,101,906 bytes and unchanged SHA-256
`1bfc056efa9be385eb124abf586e7db1a7f7598f3dd2f26c487c81818ff666ac`.
Each reported 257 main checks passed, zero failed, 8,010 core property checks,
129 publication checks, successful bidirectional PTY backpressure and a
completed large paste. The jobs used OCaml 5.5.2, Dune 3.25.0 and Zig 0.17.1.

| Runner | Dev | Release | Verification branch |
|---|---|---|---|
| Ubuntu 24.04 | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52067814460/job/160995427901) | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52067814460/job/160995427503) | 55 checks, Bubblewrap, read-only Dune validation |
| macOS 15 | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52067814460/job/160995427718) | [Passed](https://github.com/AnzoBenjamin/laccolith/actions/runs/52067814460/job/160995427667) | 51 checks, Seatbelt observations, immutable Dune unavailable |

Both backends passed the read-only and writable workspace probes, sibling
canary checks and loopback denial with a successful connection control.
Both CLI smoke tests denied an external read. Each macOS archive contained
two objects with a minimum OS version of 15.0. The previous deployment-target
warning was absent.

The [initial PTY fix](https://github.com/AnzoBenjamin/laccolith/actions/runs/52062197926)
passed at `0033a12`. The [next macOS release job](https://github.com/AnzoBenjamin/laccolith/actions/runs/52066468944/job/160991113763)
failed in publication recovery. A delayed installer reproduced the failure.
The fixture now waits for the inherited base lock after observing the
publisher's death. It still checks that a live installer blocks recovery.
The [macOS dev log](https://github.com/AnzoBenjamin/laccolith/actions/runs/52066468944/job/160991113886)
from that run reported an unavailable Seatbelt probe. Both jobs at `ceb5f17`
ran the observation checks with Seatbelt active.

To inspect the evidence, download the run to a fresh directory.

```sh
receipts=$(mktemp -d)
gh run download 52067814460 --repo AnzoBenjamin/laccolith --dir "$receipts"
python3 -E - "$receipts" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
for platform in ("ubuntu-24.04", "macos-15"):
    for profile in ("dev", "release"):
        folder = root / f"native-{platform}-{profile}"
        report = json.loads((folder / f"{profile}.evidence.json").read_text())
        assert report["revision"] == report["after_revision"] == "ceb5f17f7556223dd3d7581a422b4e5a45b7ad84"
        assert report["before_digest"] == report["after_digest"] == "1bfc056efa9be385eb124abf586e7db1a7f7598f3dd2f26c487c81818ff666ac"
        assert report["completion_status"] == "completed" and report["exit_status"] == 0
        assert report["expected_fixture_names"] == report["observed_fixture_names"]
        assert len(report["fixture_results"]) == 16 and not report["unresolved_fixture_names"]
        assert all(r["completion_status"] == "passed" for r in report["fixture_results"])
        print(folder.name, "passed")
PY
```

The report accompanies the logs, package resolution, direct linkage and
both source manifests. A failed fixture keeps its exit status. A changed
revision or digest prevents a pass. The manifest includes symlink targets
without following them, excludes real `.git` and `_build` directories and
rejects unexpected file types. Pre/post equality cannot detect every
transient change during the run.
