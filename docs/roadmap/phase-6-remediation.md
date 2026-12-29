# Phase 6 remediation ledger

**29 December 2026 · Linux x86-64 · ABI v6 · Milestones 1 and 2 open**

The [original review](phase-6-review.md) and [reproduction notes](phase-6-checks.md)
record the failures at `3ffefd1`. This ledger covers Phases 0–3 and 5–6.
The [workplan](production-workplan.md#current-audit-actions) tracks broader
acceptance gates separately. Phase 4 remains unassigned.

## Implementation order

1. Confirm each admission before dispatch. Preserve unresolved operations on
   interruption and check installed file modes before compensation.
2. Report native launch, cleanup, read completeness and capture loss
   independently. Keep policy in the OCaml reducer.
3. Bind claims to purpose, runtime, input snapshot and applicable cases.
   Recompute single and paired decisions during offline replay.
4. Exercise the contracts through context compilation, transports, workspace
   tools, headless JSON and the terminal. Keep failure cases in CI.
5. Run both native profiles and the separate isolated checks on the same
   source. Retain manifests and receipts alongside the logs for that run.

Each row links to the implementation and names permanent fixtures in
[test/](../../test/). A correct refusal can pass its control while the missing
capability remains unqualified.

## Blockers

| Finding | Positive control | Planted failure and unavailable path | Permanent fixtures |
|---|---|---|---|
| [A01 · Verification admission](../../bin/verification_job.ml) and [writer](../../store/laccolith_store.ml) | Commit the session and exact admission before launch. Store redacted streams, receipt, execution, bundle and settlement together. | Lock SQLite or suppress session/admission insertion. Exit 6 with zero marker writes. Suppress settlement after launch and recover one pending attempt. Acknowledgement and replay never repeat it. | `evidence_fixture.py`, `headless_contracts.py`, `sqlite_regressions.ml`, `capability_types.sh` |
| [A02 · Runtime identity](../../verify/runtime.ml) and [replay](../../verify/replay.ml) | Materialize the checked compiler, packages, tools and native dependencies. Run with read-only input and image mounts and private scratch. | Remove a dependency, alter the invocation or supply only Dune. A missing image, failed sandbox probe or inconsistent bundle cannot support validation. | `verification_regressions.ml`, `evidence_fixture.py`, [isolated qualification](../../scripts/qualify_verification.py) |
| [A03 · Test selection](../../verify/dune_cases.ml) | Match a nonempty static selection to completed Dune actions, including multiplicity. Compare equivalent selections with independent pass counts. | Empty projects, changes to tests, unsupported selection, partial execution and missing trace evidence cannot preserve a pass or prove improvement. Printed success alone supplies no coverage. | `verification_regressions.ml`, `core_properties.ml`, [isolated qualification](../../scripts/qualify_verification.py) |
| [A04 · Plan review](../../lib/plan.ml) and [dispatch](../../bin/terminal_session.ml) | Inspection remains available. Accepting a plan re-enables normal admission and any required approval. | Close the panel, type `/verify`, resume and use the palette. No verification event may appear. Reject a shell escape, model edit and reexecution. An unreadable plan cannot authorize a check. | `session_fixture.py`, `runtime_regressions.ml`, `core_properties.ml` |
| [A05 · Undo](../../host/direct_mutation.ml) | Record the creation mode after umask. Undo an unchanged creation after reopen. | Toggle executable or special bits, change bytes or lose the original mode proof. Preserve the file. A conflicting interrupted undo remains unresolved. | `mutation_regressions.ml`, `test_laccolith.ml` |
| [A06 · Process supervision](../../sys/laccolith_sys.zig) | Reap the leader and confirm group absence. Under a Linux subreaper, collect only adopted members of that group. | Inject `EPERM`, `EIO` or a stalled reap. Unconfirmed cleanup stays uncertain. A missing clock refuses launch or ends observation with bounded cleanup. Exercise timeout and cancellation. | `native_faults.c` via `native_abi.sh`, `verification_regressions.ml`, `session_fixture.py` |

## High-priority findings

| Finding | Positive control | Planted failure and unavailable path | Permanent fixtures |
|---|---|---|---|
| [A07 · Whole-file reads](../../sys/laccolith_sys.zig) | Retry interrupted reads and assemble short chunks to the observed length. Accept an empty regular file. | Force early EOF, truncation, growth, chmod, path replacement, allocation failure or I/O failure. Return no whole-file observation on failure. | `native_faults.c`, `capability_regressions.ml`, `mutation_regressions.ml` |
| [A08 · Request budgeting](../../provider/request_builder.ml) and [compaction](../../agents/context_compiler.ml) | Estimate the serialized dialect body with schemas, instructions, history, attachments, tool exchanges and suffix. Reserve output on combined windows. Drop only whole old turns. | Change a schema and check the prefix digest. A 512-token input ceiling refuses the mandatory request before POST. Keep missing limits explicit and enforce the byte cap. | `provider_contracts.ml`, `provider_fixture.py` |
| [A09 · Instruction snapshots](../../host/policy_snapshot.ml) and [scope](../../bin/instruction_context.ml) | Load trusted ancestors in order for attachments and typed paths through 65,536 bytes per file. Explain changes on resume. | Keep sibling instructions out. Reject an obsolete grant, 65,537 bytes, binary data or a symlink. Reconsider proposals touching new instructions before approval. | `headless_contracts.py`, `runtime_regressions.ml`, `session_fixture.py` |
| [A10 · Claim binding](../../lib/evidence.ml) | Require matching claim, purpose, obligations, producer, scope and postimage. Identical repeated rows are idempotent. | Change each binding, revoke a receipt or retain two different bodies for its ID. Missing bindings and wrong-purpose evidence supply no support. | `core_properties.ml`, `verification_regressions.ml`, `evidence_fixture.py` |
| [A11 · Comparisons](../../bin/verification_log.ml) and [typed attempts](../../bin/verification_job.ml) | Use explicit implementation paths and inspect both sides independently, including launch, cancellation, cleanup and coverage. | Cancel the baseline and leave the candidate absent. Cancel the candidate and preserve its own ID. Change the source or damage or remove the pair record and refuse a stronger verdict. | `verification_regressions.ml`, `session_fixture.py`, `evidence_fixture.py` |
| [A12 · LM Studio REST v1](../../provider/lmstudio_stream.ml) | Select an LLM by key. Send one message with `store=false` and validate progress, message deltas, final output and usage. Withhold reasoning. | Reject out-of-order or incomplete events, unexpected retention IDs and aggregate mismatches. Client tools and continuation history are unavailable on this path. | `provider_contracts.ml`, `provider_fixture.py` |
| [A13 · Transport selection](../../provider/request_builder.ml) and [curl observations](../../sys/laccolith_sys_stubs.c) | Test eight local paths. Report media type and negotiated version where available. Check a bridge executable without launching it. | Refuse mismatched transports, JSON served as HTML, invalid stream types, missing executables and unavailable credentials. Bedrock catalog discovery remains unavailable. | `registry_regressions.ml`, `provider_fixture.py`, `bedrock_regressions.ml`, `runtime_io_regressions.ml` |
| [A14 · Output fidelity](../../lib/disclosure.ml) and [command history](../../bin/command_history.ml) | Clip on UTF-8 boundaries. Report native omissions separately from preview loss. Reopen redacted output by digest. | Split a multibyte character, fail capture allocation, remove or corrupt a retained body. Distinguish binary, partial and unavailable output without rerunning a command. | `disclosure_regressions.ml`, `native_faults.c`, `provider_fixture.py`, `session_fixture.py`, `evidence_fixture.py` |
| [A15 · Globs and ignore rules](../../index/path_pattern.ml) | Compare nested ignores, anchoring, negation and directory pruning with Git. Exercise `src/*.ml` and `**/*.ml`. | Reject malformed globs. Oversized, malformed or linked ignore files and unavailable roots yield partial discovery. Strict verification enumerates inputs independently. | `search_regressions.ml`, `test_laccolith.ml` |

## Other findings

| Finding | Positive control | Planted failure and unavailable path | Permanent fixtures |
|---|---|---|---|
| [A16 · Launch reporting](../../sys/laccolith_sys.zig) | Preserve real exits 126 and 127 as executed failures, including in replay. | Distinguish a missing executable, non-executable file, missing interpreter and failed setup. Never infer launch from an exit number alone. | `test_laccolith.ml`, `verification_regressions.ml`, `evidence_fixture.py` |
| [A17 · Headless events](../../bin/headless.ml) | Observe safe text before releasing a delayed final chunk. Require one terminal event with the process exit code for exits 0–6. | Split a credential across events, interrupt a stream, pass invalid settings and suppress journal writes. Report buffered text, unknown outcomes and storage failure without disclosing private values. | `headless_contracts.py`, `session_fixture.py` |
| [A18 · Substring search](../../lib/substring.ml) | Match the reference for non-overlapping replacement and membership. Measure early matches and misses at multiple sizes. | Reject an empty edit, fail missing targets and avoid per-offset copies on long near-misses. Package constraints reject unsupported compiler versions. | `search_regressions.ml`, `core_properties.ml`, [package constraints](../../laccolith.opam) |
| [A19 · Session listing](../../bin/session_cli.ml) | Project completed, cancelled, interrupted and verification-only records separately from current ownership. | Retain the waiting phase after owner loss. A closed session cannot inherit an active label from its initial row. Report unavailable state separately. | `session_fixture.py`, `evidence_fixture.py`, `runtime_regressions.ml` |
| [A20 · Transaction description](../../lib/tool_registry.ml) and [installer](../../host/edit_transaction.ml) | Check ordered preflight, individually visible installs and conditional rollback wording on every tool-bearing dialect. | Reject stale bases or an unavailable member before writing. Interrupt between installs and retain unresolved mixed images when compensation cannot be established. | `provider_contracts.ml`, `mutation_regressions.ml`, `provider_fixture.py` |

## Additional controls from final review

- **Admission and ownership.** Suppress just the candidate admission after
  the baseline settles. Only the baseline writes its marker. Its receipt
  replays independently and the missing comparison stays incomplete. Remove
  the closed session's lock file and check that listing reports unknown
  ownership without recreating the file.
- **Coverage.** A direct `runtest` rule depending on a second alias initially
  reported one passing action when two ran. The static selector now reports
  unknown coverage for indirect dependencies. A successful target exit in
  that fixture leaves the decision incomplete.
- **Launch.** A missing script interpreter inside Bubblewrap initially
  appeared as an executed failure of the wrapper. The [inner launch report](../../sys/exec_relay.c)
  distinguishes this from ordinary exits, a program outside the visible
  mounts and a malformed executable. The test also checks that the program
  cannot inherit the report descriptor or change its status by printing text.
- **Transport.** Check every `transport.v1` record against its request ID,
  HTTP status, negotiated version, media type and curl result across all
  eight local paths. A supervised bridge records no HTTP observations.

## Measurements

These are local controls. Timings vary by host and load. Use the permanent
correctness and allocation assertions as the regression gates.

- **Search.** [The original probe](phase-6-checks.md#a08a20--request-tool-and-reporting-checks)
  allocated 448.88 MiB cumulatively for one absent 8 KiB target in 64 KiB.
  [The development fixture](../../test/search_regressions.ml) measured 376
  bytes for the same call, also at 16 and 256 KiB. It checks 63,426 pairs
  against the earlier algorithm. The counter measures cumulative OCaml
  allocations, independent of resident memory or elapsed time.
- **SQLite.** [The insert benchmark](../../test/sqlite_benchmark.c) writes
  4,096 events into a new WAL database with full synchronization. Two runs
  with batches of 64 took 425 and 398 ms preparing each statement, and 348
  and 293 ms with contiguous reuse. A repeat measured 929 and 598 ms versus
  612 and 668 ms. Small batches also varied. These trials show no guaranteed
  latency improvement. The writer clears bindings between uses and finalizes
  at transaction end.
- **CPU worker.** [The executor benchmark](../../test/cpu_benchmark.ml)
  compares three trials of 100 sequential BLAKE2b-256 digests of a preallocated
  64 KiB string. Creating a domain per job took 36–42 ms. The production
  executor took 9–11 ms. Twelve 8 MiB digests took 144–193 ms and 151–177 ms
  respectively. The smaller jobs show the clearest benefit. The TUI uses a
  lazy single-domain executor, with a separate four-permit scope for blocking
  operations. These sequential trials do not measure parallel throughput.
- **State and streams.** QCheck2 runs 1,000 recovery and 1,000 run histories
  with seed `618032` and shrinking on failure. The LM Studio fixture exercises
  1,197 two-chunk splits. Bedrock exercises 2,093 splits, 2,092 incomplete
  prefixes and bytewise delivery. These are deterministic fixture inputs.

To repeat the optional timing controls, run the following from the root.
The SQLite benchmark creates and removes only its own temporary databases.

```sh
dune exec ./test/cpu_benchmark.exe
bench="$(mktemp -d)"
cc -O2 test/sqlite_benchmark.c -lsqlite3 -o "$bench/sqlite_benchmark"
(cd "$bench" && ./sqlite_benchmark)
```

## Qualification procedure

Follow the [pinned setup](implementation-audit.md#reproduce). Use a fresh
absolute output directory on a filesystem with room for the compiler image,
two builds and private journals. Run from the repository root.

```sh
dune build @all
dune runtest --force --no-buffer
git diff --check
out="$(mktemp -d)"
scripts/validate.sh "$out" both
for profile in dev release; do
  cli="$out/$profile/default/bin/laccolith.exe"
  python3 -B scripts/qualify_verification.py "$cli" "$out/isolated-$profile"
done
```

The [runner](../../scripts/validate.sh) schedules 31 fixtures per profile.
Inspect `evidence/<profile>.evidence.json` for exact fixture names, exit 0 and
no unresolved fixtures. Check the before/after source comparison, binary
identity, direct library links and ABI v6. The native ABI fixture deliberately
compiles incompatible declarations and requires the expected failures.

[Self-qualification](../../scripts/qualify_verification.py) exports current
tracked and non-ignored untracked source without the working Git directory,
build products or ignored local state. It exercises a real OCaml test, a
failing-to-passing pair, the Laccolith build and the Laccolith test target.
Inspect `isolated-<profile>/qualification.json` for both manifests, the CLI
digest, all five receipt IDs, action counts, runtime file counts and offline
replay with an empty executable search path. The export digest can differ
from the checkout digest because the latter also covers ignored local files.
Keep the private journals with the reports. A source-specific digest belongs
in that external evidence to avoid changing the source being measured.

If an editor or another session changes the tree during a run, keep that
run as a failed integrity check. To qualify a snapshot, use a separate local
checkout at the same revision. Copy the current tracked and untracked source
and modes with the same export function. Compare its file list and bytes
with the working files before and after qualification. The manifest checks
still apply in full within that checkout. Never use an archive of HEAD alone
to qualify uncommitted changes.

## Scope of the results

The forced Linux development run passed 289 main checks, 8,422 core
properties, 129 verification checks, 136 publication checks and 63 runtime
worker checks. The generated histories above are counted separately.
Use the profile evidence for the exact source, binary and fixture results.

The local Linux self-check exercised 31 selected, executed and passing Dune
action processes, zero skipped inputs and observed cleanup. These action
counts and the host runner's fixture counts measure different things. Each
action can contain multiple assertions, simulated platform checks or a
conditional skip. The package-dependent installer case requires a built
archive and a separate invocation. A successful build makes no test claim.

Replay establishes internal consistency of retained local evidence. It cannot
authenticate the host or database. A missing dependency, unsupported selection,
unconfirmed cleanup or lost artifact limits the claim. No live provider,
independent reviewer, other CPU architecture, macOS, native Windows or WSL2
qualification follows from these runs. See the [milestone gates](implementation-audit.md#gate-checklist)
and [architecture decisions](../architecture/decisions.md#adr-038--qualify-the-ocaml-552-baseline).
