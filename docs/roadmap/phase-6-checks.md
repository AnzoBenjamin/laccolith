# Phase 6 review checks and observations

[Findings and fixes](phase-6-review.md) · [Current actions](production-workplan.md#current-audit-actions)

These observations describe the original controls. For the later ABI v6
commands, acceptance checks and measured results, see the
[remediation ledger](phase-6-remediation.md).

## Build receipt

Both profiles ran locally on 28 December 2026 UTC before the audit documentation
edits. The worktree contained existing changes to documentation. No application
or test changes were present. A clean checkout will have a different working-tree
digest. The built-in self-check below used a clean Git export separately.

| Input or observation | Value |
|---|---|
| Revision | `3ffefd16415bbb216720beb429ea41102ae817b5` |
| Source manifest, before and after each run | 234 files, 2,039,171 bytes, SHA-256 `00da204712a25c88b849d43cd9edf2738e2de11487b26cb7ffe5eb7bb76f6d7b` |
| Platform | Linux x86-64, Bubblewrap 0.13.1, CLI 0.1.0-dev, ABI v5 |
| Toolchain | OCaml 5.5.2, Dune 3.25.0, Zig 0.17.1, Eio 1.7, Yojson 3.0.0, Angstrom 0.16.1, SQLite 3.55.0, libcurl 8.24.0 |
| Dev | 28/28 fixtures, exit 0, executable SHA-256 `dfe00e51bcad69dd82aeb7a2937a03bd2fd963a230f104d309f8f1d5bd0ac04d` |
| Release | 28/28 fixtures, exit 0, executable SHA-256 `5f9ec9b97ecae3b2506e6939c92a7587600d43cd82f432423ea0c6c066a757b1` |

Each run reported 273 main checks, 8,118 core property checks, 130 publication
checks, 66 verification checks and 39 runtime I/O checks. The 28 fixtures
include helpers and simulations. A Linux pass for a packaging helper cannot
qualify a different operating system. The extra probes below used the dev
build and are outside those counts.

Use the [pinned environment](implementation-audit.md#reproduce) at the
repository root. The validation runner requires local sockets and a PTY.
Inspect `evidence/{dev,release}.evidence.json` for expected and observed
fixture names, unresolved cases, exit status and source identity.

```sh
out="$(mktemp -d)"
scripts/validate.sh "$out" both
cli="$out/dev/default/bin/laccolith.exe"
```

## A01–A03, A11 and A16 · Verification

This standalone probe uses a temporary home, a temporary SQLite writer and
local commands. It prints observations, including the CLI status separately
from the checker's exit. Run after building above. It never requests inference.

```sh
python3 - "$cli" <<'PY'
import json, os, shutil, sqlite3, subprocess, sys, tempfile
from pathlib import Path

cli = Path(sys.argv[1]).resolve(strict=True)
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    root = home / 'project'
    root.mkdir()
    path = os.environ['PATH']

    def run(cwd, *args, tools=path):
        p = subprocess.run([cli, *args], cwd=cwd, capture_output=True,
            text=True, timeout=90, env={'HOME': tmp, 'TMPDIR': tmp, 'PATH': tools})
        if '--json' not in args:
            p.check_returncode()
            return []
        rows = [json.loads(row) for row in p.stdout.splitlines()]
        if args[0] != 'replay':
            print(args[0:2], p.returncode, rows[-1] if rows else p.stderr)
        return rows

    run(root, 'sessions')
    db, = home.glob('.local/state/laccolith/*/journal.db')
    writer = sqlite3.connect(db)
    try:
        assert writer.execute('PRAGMA journal_mode=DELETE').fetchone() == ('delete',)
        writer.execute('BEGIN IMMEDIATE')
        marker = home / 'marker'
        run(root, 'verify', '--json', 'sh', '-c', 'printf ran > "$1"', 'sh', str(marker))
        print('ran', marker.exists(), 'sessions', writer.execute('select count(*) from sessions').fetchone()[0])
    finally:
        writer.close()

    for i, name in enumerate(['base', 'candidate']):
        side = root / name
        side.mkdir()
        (side / 'dune-project').write_text('(lang dune 3.0)\n')
        (side / 'main.ml').write_text(f'let x = {i + 1}\n')
    compare = ['verify', 'compare', 'base', 'candidate', '--json']
    declared = ['--implementation', 'main.ml', '--profile', 'test']
    run(root, *compare, *declared)
    for name in ['base', 'candidate']:
        (root / name / 'dune').write_text(
            '(rule (alias runtest) (deps main.ml) (action (run grep -q let main.ml)))\n')
    only = home / 'only'
    only.mkdir()
    (only / 'dune').symlink_to(shutil.which('dune'))
    for tools in [path, str(only)]:
        row, = run(root / 'base', 'verify', '--json', tools=tools)
        replay = run(root / 'base', 'replay', row['receipt_id'], '--json')
        data = next(json.loads(e['payload']) for e in replay
                    if e.get('kind') == 'verification_execution.v1')
        scope = data['scope_evidence']['scope_inputs']
        print(scope['runtime_identity']['status'], scope['case_selection'], replay[-1]['evidence'])
    run(root, *compare, *declared)
    run(root, *compare, '--profile', 'test')
    run(root, 'verify', '--json', 'sh', '-c', 'exit 127')
    run(root, 'verify', '--json', 'laccolith_missing_fixture_command')
PY
```

| Case | Observed at the audited revision | Result needed for closure |
|---|---|---|
| A01 · journal unavailable | Exit 6, marker present, zero session rows. A clean reopen accepted a local check. | No marker without durable admission. |
| A02 · same rule, different caller path | Normal capture had 190 files. Dune alone on PATH produced an unavailable identity. Both returned validated, and both replays were consistent. | Missing required identity prevents validation in both paths. |
| A03 · no test rules | Both satisfied, `preserved_pass`, exit 0. | Inconclusive test comparison. |
| A11 · real grep rule on both sides | Declared change preserved the pass. Omitting the declaration caused scope mismatch, exit 4. | Retain the strict default and offer the same explicit selection in the TUI. |
| A16 · exit 127 versus absent executable | Both returned unavailable, exit 4. | Retain the executed checker's failure separately. |

**Unavailable control.** With the local listener blocked, Bubblewrap
qualification failed. The built-in single check returned `unavailable`, exit 4,
and an explicit socket diagnostic. This environment can reproduce A01 and
A16, but cannot demonstrate the positive Linux Dune paths. A separate run on
the same host with the listener available exercised the real sandbox.

**Repository check.** On a fresh `git archive 3ffefd1` export, run
`verify --json` with the pinned PATH and a new HOME outside the export.
The manifest had 212 files and zero skipped inputs. Stored stderr named
missing `angstrom`, `eio.unix` and `yojson`. The receipt reported
`timed_out=true`, `cleanup_observed=true` and `uncertain`. This is a separate
execution environment from the successful host validation runner.

## A04–A07 and A11 · Host and native checks

These were temporary extensions of the indicated fixture setups. The cases
below describe the inputs to repeat and the observations to assert. The
native fault probes substitute one syscall outcome at link time on Linux.
No persistent fault hooks or new CI tests were installed.

| Case | Repeat | Observed |
|---|---|---|
| A04 · plan review | Use the [PTY helper](../../test/session_fixture.py#L181) in a new session. Send `/plan review`, wait for `Review active`, close the panel with `q` and send `/verify`. Inspect journal kinds in sequence order. | A review change was followed by a verification receipt, execution and bundle with no accept event. This probe had an unavailable backend. It establishes that the job started, without claiming a checker completed. |
| A05 · create undo | In the [mutation fixture](../../test/mutation_regressions.ml#L22), create a file containing `sample`. Close the session, toggle owner execute with `mode lxor 0o100`, reopen the same session and call `undo_last_edit`. Repeat on separate names with no change and with changed bytes. | Undo removed both the unchanged and chmod-only files. With changed bytes, undo refused and the file remained. |
| A06 · cleanup | Link a C caller against `$out/dev/default/sys/liblaccolith_sys.a` with `-Wl,--wrap=kill`. Run `/usr/bin/true` using `laccolith_sys_run_process_v4`, 1,000 ms, pipe mode. For a negative process group ID and signal zero only, return −1 with `errno` set to `ESRCH` or `EPERM`. Forward all real signals and also run without substitution. | All three returned exit 0 and cleanup 1. Each simulated run intercepted one existence check. Only the normal and absent cases should confirm cleanup. |
| A07 · whole read | Link the same archive with `-Wl,--wrap=read`. Open a directory containing a ten-byte regular file. Call `laccolith_sys_read_file_mode_nofollow_v2` with a 32-byte limit. Forward the first three bytes, then return zero. Compare real reads and a forced `EIO`. | Normal `(rc=0,len=10)`, early EOF `(0,3)`, I/O error `(7,0)`. Early EOF must not succeed. |
| A11 · comparison cancellation | Call [compare_baseline_candidate](../../verify/laccolith_verify.mli#L56) with the `true` observation profile. Set the cancellation flag at the `Verifying baseline` or `Verifying candidate` progress notification. Compare receipt IDs and decisions. | Cancelling the baseline returned two identical IDs. Cancelling the candidate returned two distinct IDs, one satisfied and one cancelled. Without cancellation both IDs were distinct and satisfied. The TUI selection of only the first receipt was traced in source. |

## A08–A20 · Request, tool and reporting checks

For local HTTP tests use the [loopback fixture](../../test/provider_fixture.py#L561)
with a new HOME, no inherited credentials, an explicit `fixture` model and a
loopback-only route. For JSONL tests use the [local bridge pattern](../../test/provider_fixture.py#L946)
with a temporary executable. Inspect the messages read from the private
request file during the callback. Keep the test values synthetic.

| Case | Input and result |
|---|---|
| A08 · budget | Return a Chat catalog row with `max_input_tokens=512` and `supports_tools=true`. Run `-p ping --json`. One POST was sent. Count UTF-8 bytes of the tools array serialized with compact JSON and no ASCII escaping. It measured 3,770 bytes. The CLI showed 265 of 460 estimated tokens. |
| A08 · continuation | Increase the limit to 8,192. Return one indexed `read_file` call for `note.txt` and then `OK`. The first user message contained the index suffix, the next request contained only `ping` for that message. |
| A09 · instructions | Grant the current policy digest after each change. Put a distinct label plus spaces in the root `AGENTS.md` and another label in `src/AGENTS.md`. Send `check @src/note`, then resume after resizing the root file. The bridge saw the root label at 1,024 and 32,768 bytes, never at 32,769 or 40,960. Trust was true throughout. The nested label never arrived. |
| A10 · claim purpose | In the [scoped claim property](../../test/core_properties.ml#L72), keep one passing receipt fixed. Change only the claim ID. Both were satisfied. Change the required scope and the decision becomes incomplete. |
| A12 · native protocol | Call `extract_model_catalog` for LM Studio with a `models` array containing an LLM row with `key=fixture` and no id or name. Zero models were returned. Feed `chat.start` with `model_instance_id`, a bare `message.start`, an OK delta, `message.end` and `chat.end` with result and stats. The decoder emitted `invalid stream`. The [fixture sequence](../../test/provider_fixture.py#L237) completed. Inspecting the encoded native request showed 12 function tools and no store field. |
| A13 · diagnostics | Return the valid Chat catalog as `text/html`. The metadata probe exited 0. The local bridge completed a turn, but its probe with explicit generation enabled stopped at catalog lookup with curl code 1. A temporary HTTP route with dialect `supervised_cli` was saved as configured. No external URL was contacted. |
| A14 · output | Return a read of 15,992 ASCII `a` characters followed by 100 copies of `界`. The next request contained a binary placeholder. A 16,100-byte ASCII control returned a numbered, marked preview. Explicitly approve a local command printing 10,000 `z` characters plus newline. The continuation had 4,096 of them and no clipping notice. |
| A15 · discovery | Create `src/a.ml`, `b.ml`, `file.log`, `keep.log` and a two-line `.gitignore` containing `*.log` then `!keep.log`. Call `list_files` with a 200-file limit. Compare with `git ls-files --others --exclude-standard` in an empty Git repository with the same files. Only Git returned `keep.log`. Neither `src/*.ml` nor `**/*.ml` found the nested source. |
| A17 · headless | Flush one complete Chat text delta. Hold back the terminal chunk and `[DONE]` for 500 ms. Only `turn_started` appeared before release. After release came usage, one merged text delta and completion. Separately, `-p ping --json --model-timeout-ms 0` produced stderr and no stdout, exit 2. |
| A18 · allocations | Build the snapshot and needle before measuring `Gc.allocated_bytes ()` around one `Edit_patch.apply`. Use 65,536 copies of `a`, a missing string of `b` characters and one expected occurrence. For lengths 4, 64, 1,024, 4,096 and 8,192 the deltas were 1.00, 5.00, 63.99, 240.94 and 448.88 MiB respectively. These are cumulative allocations, not peak memory. |
| A19 · session state | Close three completed bridge invocations. `inspect` reported completed with zero pending effects. `sessions` listed all three as active. Standalone verification-only rows also displayed active. |
| A20 · transaction description | Source comparison of the public tool declaration, per-path commit loop and [existing transaction fault fixtures](../../test/mutation_regressions.ml). The schema says atomic. The loop exposes an installed prefix before the next write. No additional concurrency experiment was performed. |
