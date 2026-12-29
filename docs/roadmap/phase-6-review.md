# Implementation review through Phase 6

**28 December 2026 UTC · Linux x86-64 · 3ffefd1 · Request changes**

> Historical findings at the reviewed revision. The
> [remediation ledger](phase-6-remediation.md) tracks subsequent fixes,
> regression fixtures and remaining qualification limits.

Keep Milestones 1 and 2 open. Both local builds passed all 28 scheduled
fixtures. Additional checks found six blockers. The first fix should be to
journal verification **before** spawning a checker. A user can currently see
an error about storage after the command has already changed something.

The [workplan](production-workplan.md#current-audit-actions) sets closure order.
The [checks and observations](phase-6-checks.md) record the build identity,
controls, inputs and outcomes. This review covers Phases 0–3 and 5–6, including
the existing search tools. Phase 4 is unassigned. Phase 7 and later features
are outside the assessment. The working documents include the December 28
orchestration changes. They describe open requirements.

**Evidence limits.** Tests used temporary repositories, local transports and
synthetic inputs. No live provider, macOS, Windows or WSL2 qualification was
attempted. Independent review was unavailable. Source references below refer
to the audited revision. P0 blocks a current safety or evidence claim, P1
blocks the affected feature or route, and P2 covers narrower correctness,
performance and reporting issues. Each item is open.

## P0 blockers

### A01 · Verification can run before its journal is available

**Phases 2 and 5.** With SQLite held in rollback mode by another writer,
`verify --json` ran a local marker command, then returned
`storage_unavailable` (exit 6). The marker existed and the session count was
zero. Standalone checks open the store after execution. Compare saves its two
sides separately after both run. The TUI starts a job and records results on
completion. A crash can leave no attempt to reconcile.

[Standalone and TUI dispatch](../../bin/verify_cli.ml#L9) ·
[Result persistence](../../bin/verification_log.ml#L35) ·
[Checker launch](../../verify/laccolith_verify.ml#L125)

Commit a scoped attempt before each external command, including both sides of
a comparison. Refuse launch if admission fails. Record cleanup, settlement and
receipt linkage durably. Test lock contention, interrupted launch, and death
between execution and settlement. Replay must never rerun an uncertain check.

### A02 · Runtime identity is recorded but does not govern validation

**Phase 5.** A Dune rule passed with 190 runtime files captured. With only
Dune on the caller's `PATH`, the same rule returned `satisfied / validated`
and exit 0 while its bundle recorded `runtime_identity.status=unavailable`.
Offline replay called the bundle consistent. The sandbox binds the host
system directories and Dune. The captured runtime's `materialize` function has
no caller. Even a successful capture does not establish which files ran.

[Capture and replay](../../verify/replay.ml#L35) ·
[Unused materialization](../../verify/runtime.ml#L107) ·
[Actual mounts](../../verify/sandbox.ml#L29) ·
[Verdict](../../verify/laccolith_verify.ml#L213)

Bind the checked inputs to the runtime actually used. Require that identity
for validation in both live reduction and replay. A missing identity must
leave the claim unavailable or incomplete. Keep an observation when useful.
Exercise a real repository with dependencies. In this environment, the
built-in test profile on a clean Laccolith export reported missing Angstrom,
Eio and Yojson packages and timed out at 60 seconds with exit 6. The cause of
the timeout itself was not isolated.

### A03 · An empty test target can report a preserved pass

**Phases 1 and 5.** Two projects containing only `dune-project` and a declared
`main.ml` change returned `same_scope=true`, `preserved_pass` and exit 0.
Neither tree defined a test. Both receipts explicitly describe only a Dune
target. Scope equality and two successful exits cannot distinguish this case
from a comparison that ran tests.

[Case selection](../../verify/replay.ml#L82) ·
[Comparison decision](../../verify/laccolith_verify.ml#L264) ·
[Phase 5 coverage rule](production-workplan.md#phase-5--project-validation-isolated-worktrees--evidence-ux)

Keep successful target execution observable. Require positive evidence of
applicable cases and equivalent selection before reporting test improvement
or preservation. Empty, unknown, removed or changed cases must produce an
inconclusive comparison. Test passing, failing and zero-case projects with
the same implementation change.

### A04 · Plan review still starts verification

**Phases 3 and 5.** In a PTY, `/plan review`, closing the panel and typing
`/verify` produced a verification bundle with no intervening plan acceptance.
The verify branch runs before the guard used by the other execution shortcuts.
The existing review fixture invokes verification only after acceptance.

[Action handling](../../bin/terminal_session.ml#L567) ·
[PTY fixture](../../test/session_fixture.py#L780) ·
[Plan contract](../architecture/decisions.md#adr-025--session-plans-and-retained-observations)

Check the persisted review state in a single host action gate before starting
any verification job. Test the typed command and palette on both sides of a
restart. During review expect a paused notice and zero jobs. After acceptance
expect normal admission, including an explicit unavailable outcome if needed.

### A05 · Undo deletes a created file after a permission-only change

**Phases 2 and 3.** Create, close, change the mode from `0644` to `0744`,
reopen, then undo. The host removed the file. Changing the contents instead
correctly preserved it. Creation stores no installed mode and the undo branch
checks only the content digest. Move and edit already compare modes.

[Create receipt](../../host/direct_mutation.ml#L76) ·
[Undo](../../host/direct_mutation.ml#L157) ·
[Recovery observation](../../host/direct_mutation.ml#L194)

Persist the observed installed mode with the creation settlement, accounting
for the umask. Check it before compensation and during recovery. Refuse an
ambiguous historical image. Cover unchanged, chmod-only, byte-changed and
missing-image cases across restart.

### A06 · A failed process-group probe can be mistaken for confirmed cleanup

**Phases 0 and 2.** A Linux link-time fixture ran a successful child and
substituted only the result of the final group existence probe. Both `ESRCH`
and `EPERM` yielded `cleanup_observed=true`. The latter means the probe lacks
permission. No surviving child is claimed from this simulated result.

[Normal exit](../../sys/laccolith_sys.zig#L783) ·
[Timeout and cancellation](../../sys/laccolith_sys.zig#L812) ·
[Linux kill(2)](https://man7.org/linux/man-pages/man2/kill.2.html)

Share one Zig helper for group observation. Distinguish present, absent and
unknown. Require confirmed absence and leader reaping for success. Preserve
uncertainty on other errors and bound the final wait. The current deadline
starts after spawn, followed by a fixed grace period and a blocking wait.
Exercise normal exit, cancellation, timeout and an unavailable probe.

## P1 feature gaps and defects

### A07 · A short read becomes a whole-file observation

**Phases 0 and 2.** A ten-byte file returned success with three bytes when
the next read reported EOF. An injected I/O error correctly failed. The Zig
loop breaks on early EOF and returns success. The host hashes the bytes and
issues a whole-file read. This demonstrates an incomplete observation, with
no claim that a subsequent mutation succeeded.

[Native read](../../sys/laccolith_sys.zig#L346) ·
[Whole-file observation](../../host/workspace_tools.ml#L23)

Reject unexpected EOF and detectable snapshot drift. Retain retry of
interrupted syscalls. Exercise short reads that finish normally, truncation,
growth, zero-length files and an unavailable source. Never issue a whole-file
observation from a partial read.

### A08 · Input budgeting omits the tool definitions

**Phases 2 and 3.** The loopback Chat route reported a 512-token input limit.
The CLI computed a budget of 460 and an estimate of 265, then sent twelve
tools occupying 3,770 bytes. Those declarations alone add 943 under the
project's four-bytes-per-token heuristic. This is a discrepancy in the local
estimate. Actual server token counts were not measured.

The prefix has an empty schema list. The adapter attaches schemas after
compaction, so they also escape the reported prefix digest. On the next
request after a read, the first user message changed from `ping\n\n[INDEX] gen-0`
to `ping`. The encoder appends the suffix only to a final user message.

[Prefix](../../bin/cli_common.ml#L60) · [Estimate](../../agents/context_compiler.ml#L95) ·
[Admission](../../bin/engine.ml#L119) · [Encoding](../../provider/request_builder.ml#L507)

Budget the actual dialect's fixed fields, serialized schemas, mandatory user
content and whole continuation groups once. Include schema identity in the
prefix fingerprint. Keep volatile context on the latest step without
rewriting prior turns or breaking result adjacency. Test tools on/off, a
changed schema, a tight budget with zero POSTs, and a multi-step continuation.

### A09 · Pinned instructions can disappear silently

**Phase 3.** The policy digest allows 64 KiB per file. Discovery silently drops
read errors above 32 KiB. With explicit grants, a root instruction at 32,768
bytes reached the synthetic bridge. At 32,769 it disappeared while trust still
reported true. A nested `src/AGENTS.md` never accompanied an explicit
`@src/note`. Resume emitted a prefix digest but no change explanation.

[Trust inputs](../../host/workspace_state.ml#L126) ·
[Discovery](../../host/config_trust.ml#L403) · [Resume output](../../bin/headless.ml#L58)

Make pinning and discovery consume the same bounded snapshot and distinguish
missing, unreadable and oversized files. Fail explicitly when required policy
cannot fit. Qualify the planned hierarchy with path-specific scope and a
resume notice for changed instructions. Never silently expand a prior grant.

### A10 · The reducer cannot distinguish claim purposes

**Phase 1.** One passing receipt satisfied two different claim IDs with the
same engine, scope, level and postimage. Changing the scope produced
`incomplete`. The receipt carries neither a claim binding nor an admissible
purpose. `reduce_claim` ignores `claim_id` and replay supplies `offline`.
This is a pure API limitation. The current CLI normally constructs a single
claim from its own check.

[Reducer](../../lib/evidence.ml#L230) · [Codec](../../lib/journal_codec.ml#L181) ·
[Offline reconstruction](../../bin/verification_log.ml#L61)

Model purposes and obligations explicitly, including any permitted reuse.
Persist the claim and its supporting links in a versioned form. Test a
same-scope wrong-purpose pass, a failing validation alongside a successful
review, and an older receipt with no binding. Preserve partial evidence.

### A11 · Worktree comparisons lose scope and cancellation information

**Phases 3 and 5.** The TUI always omits `implementation_paths`. The underlying
comparison then includes all file contents, so an ordinary implementation
change forces `scope_mismatch` even when both tests pass. The CLI can declare
the changed file. The API also copies a cancelled baseline into the candidate
slot. When cancellation happens on the candidate, it has a distinct receipt,
but the TUI persists only the baseline for every cancelled comparison. These
are API observations and a source trace of the TUI persistence branch.

[TUI comparison](../../bin/verify_cli.ml#L101) · [Receipt selection](../../bin/verify_cli.ml#L224) ·
[Baseline cancellation](../../verify/laccolith_verify.ml#L251) · [Input classification](../../verify/manifest.ml#L74)

Offer explicit reviewed implementation paths in the TUI. Keep the conservative
default when none are supplied. Represent a side that never started separately
from a cancelled attempt. Persist every actual attempt exactly once and link
both to the comparison. Test baseline and candidate cancellation independently.

### A12 · Native LM Studio v1 is incompatible with the local fixture

**Phase 6.** The decoder accepted the repository fixture and rejected a
synthetic sequence following the vendor's v1 reference. The parser requires a
model at `message.start` and completes at `message.end`. The documented chat
lifecycle ends at `chat.end`. A `models` row identified by `key` produced zero
models. The encoder sent role/content history and custom function tools and
omitted `store`. The documented native input uses text or typed items, custom
client tools are unsupported, and storage defaults to enabled. The local
`remote_store=false` summary therefore promises more than the request ensures.
No live service or remote retention outcome was tested.

[Fixture](../../test/provider_fixture.py#L237) · [Catalog](../../provider/request_builder.ml#L293) ·
[Encoder](../../provider/request_builder.ml#L539) · [Decoder](../../provider/providers.ml#L184) ·
[Native chat](https://lmstudio.ai/docs/developer/rest/chat) ·
[Streaming](https://lmstudio.ai/docs/developer/rest/streaming-events) ·
[Catalog](https://lmstudio.ai/docs/developer/rest/list) ·
[API comparison](https://lmstudio.ai/docs/developer/rest)

Mark native tool use and unqualified history behavior unavailable. Pin a
server version, correct catalog and event shapes, enforce explicit retention,
and test missing or late chat completion. Require explicit user selection for
an alternative dialect. Keep native and compatibility qualifications separate.

### A13 · Setup probes disagree with the transport

**Phases 0, 2 and 6.** A JSON-shaped catalog served as `text/html` passed the
metadata probe. C retains the status but drops the media type. A working
local JSONL bridge failed its explicit generation probe before launch because
catalog discovery attempted a curl transfer to `cli:///`. Conversely, the
registry accepted a `supervised_cli` route with an HTTP URL and printed
`configured=true`, although the bridge requires an executable path.

[HTTP result](../../sys/laccolith_sys_stubs.c#L569) ·
[Registry](../../host/config_trust.ml#L101) · [Discovery](../../provider/request_builder.ml#L693) ·
[Probe](../../bin/provider_cli.ml#L67) · [Bridge](../../provider/providers.ml#L447)

Match transport and endpoint at registration. Return content type from curl
and validate it before accepting a catalog. Separate unsupported discovery
from generation. Exercise a bridge with no catalog, a missing executable, an
incompatible endpoint and wrong media types. Ordinary probes must stay free
of generation requests.

### A14 · Text previews can hide valid output or omit the truncation warning

**Phases 2 and 3.** A successful read of valid UTF-8 delivered only
`[binary content withheld]` when the 16,000-byte numbered preview cut a
three-byte character. A command printing 10,000 characters and a newline
returned only 4,096 characters to the model, with no clipping indication.
The host separately retained redacted output. Grep also slices by byte.

[Numbered reads](../../host/tool_dispatch.ml#L89) · [Command formatting](../../host/tool_dispatch.ml#L143) ·
[Spill](../../host/workspace_tools.ml#L93) · [Grep](../../index/laccolith_index.ml#L146) ·
[Text filter](../../bin/disclosure_policy.ml#L23)

Clip validated text at a complete UTF-8 boundary. Preserve withholding of real
binary data. Distinguish inline shortening from native capture truncation and
show both to the model and inspector. Test split characters, nonempty stderr,
full capture, spill and unavailable retained output.

### A15 · Glob and ignore rules can silently miss existing files

**Phase 2.** Both `src/*.ml` and `**/*.ml` returned no matches for
`src/a.ml` with `partial=false`. The simple suffix `*.ml` worked. With
`*.log` followed by `!keep.log`, Git listed `keep.log` while discovery
omitted it. The implementation skips negations and treats most patterns as
literal substrings. This affects the current public tools independently of
future persistent indexing.

[Advertised behavior](../../lib/tool_registry.ml#L163) ·
[Matcher](../../index/laccolith_index.ml#L45) · [Tool output](../../host/tool_dispatch.ml#L101)

Implement the declared pattern semantics or reject unsupported forms and
report partial coverage. Test nested paths, negations, unreadable rules and a
real empty result. Keep verification's strict discovery policy independent.

## P2 correctness and performance

| ID | Phase | Observation and consequence | Acceptance check |
|---|---|---|---|
| A16 | 0, 5 | [Spawn](../../sys/laccolith_sys.zig#L629) maps failed exec to 127. [Verification](../../verify/laccolith_verify.ml#L213) maps every 127 to unavailable. An existing shell that deliberately exits 127 and an absent tool produced the same status. | Report spawn errors separately from an executed command's exit. Distinguish failed setup, missing executable and a real exit of 126 or 127. |
| A17 | 3 | [Headless](../../bin/headless.ml#L92) buffers text until completion. A 500 ms gap after a complete SSE text event showed only `turn_started`. [The TUI](../../bin/terminal_session.ml#L328) can show a redacted preview. Invalid timeout values also returned exit 2 and no JSON terminal event via [the CLI handler](../../bin/laccolith.ml#L190). | Test a delayed second chunk and a credential pattern split across events. Release only safe text, signal buffered output explicitly when necessary, and emit exactly one terminal JSON record for invalid configurations. |
| A18 | 1, 2 | [Edit search](../../lib/edit_patch.ml#L45) creates a substring at every candidate offset. A missing 8 KiB needle in 64 KiB allocated 448.88 MiB cumulatively in the dev build. [Grep](../../index/laccolith_index.ml#L64) uses the same pattern. | Use a shared pure matcher with no substring per position. Compare exact results and non-overlap semantics with current properties. Measure allocations across increasing lengths, early matches and no matches. |
| A19 | 2, 3 | [Session creation and listing](../../store/laccolith_store.ml#L234) preserve the initial `active` string. Completed, closed headless sessions and standalone verification records remained `[active]` while `inspect` reported completed turns. | Display durable phase and current ownership separately, or omit the misleading label. Cover complete, stopped, interrupted, active and verification-only records. |
| A20 | 6 | The [model-facing schema](../../lib/tool_registry.ml#L177) calls the multi-file operation atomic. [Commit and compensation](../../host/edit_transaction.ml#L321) install paths one by one. Intermediate states are visible, as the workplan correctly states. | Describe ordered preflight, individual installs and conditional rollback in the generated schema. Keep the kill-boundary fixtures and assert the description in every wire dialect. |

## Previously planned work that is still open

The findings above narrow existing gates. These other items were already
planned and should remain visible even after the defects are fixed.

| Gate | Exercised foundation | Remaining contract |
|---|---|---|
| M1.0 | ABI v5 layout and mismatch checks, filesystem and process fixtures, terminal input and output | Demonstrate negotiated HTTP/2, proxy and CA behavior and end-to-end deadlines per platform. Qualify worker placement and partial effects independently of layout. |
| M1.1 | Typed IDs, checked transitions, evidence table, patch and shell tests | Close claim-purpose and attempt correlation. Exercise cancellation, late events and split replay with the new task and supervisor states. |
| M1.2 | Dedicated SQLite writer per open store, durable edits, protected undo bytes, selected restart and contention tests | Cross-session unresolved-effect fence, durable reservations, bounded filesystem workers, migration and storage faults, retained snapshots and export/deletion. `ask_user` and `web_fetch` remain absent. |
| M1.3 | Shared interpreter, local plans, PTY controls, provider-ordered tool batches, whole-turn compaction | Event-driven approvals, hierarchical instructions, streaming parity, cost accounting, attachment completion, image input and broader accessibility. The current [checkpoint](../../bin/session_view.ml#L17) is owner-local. |
| M2.1 | Guarded worktrees, staged checks, replayable bundles, selected Linux sandbox checks | Complete input and case coverage, runtime identity, immutable macOS profile, and user-declared comparison scope in both interfaces. |
| M2.2 | Eight selectable paths with different fixture depth, named routes, reviewed multi-file writes, rollback and recovery | Per-route qualification, reasoning and signature continuity, state and retention, safe retry and rate handling, managed credentials, clean-account setup and per-purpose defaults. |

Keep dispatch sequential until the existing [orchestration gates](production-workplan.md#orchestration-follow-up-gates)
pass. The worker and store domains do not qualify concurrent tool execution.

## Where the languages can do more

**OCaml.** Keep the pure reducer, typed IDs, host-only capabilities and
[dispatch GADT](../../host/tool_dispatch.mli). Use a closed comparison type
such as `Baseline_cancelled of run_result | Both_ran of run_result * run_result`
so a missing side cannot masquerade as a second receipt. Model the admissible
purpose of a check and the distinction between a catalog and an executable
bridge in types. Reuse reviewed/approved phantom stages for attempt admission,
with runtime single-use and generation checks. Use one pure UTF-8 clipping
helper and a non-copying matcher. Move blocking filesystem calls to bounded
Eio workers while the session owner retains journaling and settlement.

**Zig.** Keep `comptime` layout checks, error sets, `defer` and `errdefer`.
Use a tagged result for group liveness and a shared deadline helper. Extend
native fault tests to cover short reads and ambiguous group probes. Check the
exported function signatures against the C header as well as field offsets,
with a changed callback signature as a negative fixture. Keep policy in OCaml.

**C.** Return owned copies of [content type](https://curl.se/libcurl/c/CURLINFO_CONTENT_TYPE.html)
and negotiated [HTTP version](https://curl.se/libcurl/c/CURLINFO_HTTP_VERSION.html)
before cleaning up the curl handle. OCaml decides what the route accepts.
Use a narrow typed SQLite binding for text versus [binary values](https://www.sqlite.org/c3ref/bind_blob.html)
if extending the store. The current [all-text binder](../../sys/laccolith_sys_stubs.c#L354)
and [explicit BLOB cast](../../store/laccolith_store.ml#L412) already pass
binary round trips. Preserve those tests and distinguish SQL NULL from empty
bytes before adding nullable fields. Avoid a second wrapper for the same C
library. No language migration or new ABI is approved by this review.
