#!/usr/bin/env python3
"""Exercise an existing Linux CLI on a clean export and replay its receipts offline.

This runs the project's own test suite inside the built-in Dune boundary. Keep it
outside @runtest to avoid recursive self-verification. Retain the export and its
private journal under a fresh, user-selected output path for independent review.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

sys.dont_write_bytecode = True
from source_manifest import manifest


REPO = Path(__file__).resolve().parents[1]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def git(*args):
    return subprocess.check_output(['git', *args], cwd=REPO, timeout=30)


def export(destination):
    names = git('ls-files', '--cached', '--others', '--exclude-standard', '-z')
    for name in names.split(b'\0'):
        if not name:
            continue
        source = REPO / os.fsdecode(name)
        # Exclude tracked deletions, and never follow links during export.
        if not os.path.lexists(source):
            continue
        require(source.resolve(strict=True) == source and source.is_file(),
                f'expected a regular source file at {source.relative_to(REPO)}')
        target = destination / source.relative_to(REPO)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target, follow_symlinks=False)


def check_case(cli, parent, case, workspace, args, expected, coverage):
    root = parent / case
    root.mkdir(mode=0o700)
    home, tmp, empty = (root / name for name in ('home', 'tmp', 'empty-path'))
    for path in (home, tmp, empty):
        path.mkdir(mode=0o700)
    env = {'HOME': str(home), 'TMPDIR': str(tmp), 'PATH': os.environ['PATH']}

    def run(command, timeout):
        process = subprocess.run([cli, *command], cwd=workspace, env=env, timeout=timeout,
                                 capture_output=True, stdin=subprocess.DEVNULL)
        (root / (command[0] + '.ndjson')).write_bytes(process.stdout)
        (root / (command[0] + '.stderr')).write_bytes(process.stderr)
        require(process.returncode == 0, f'{case} {command[0]} exited {process.returncode}, see {root}')
        return [json.loads(line) for line in process.stdout.splitlines()]

    start = time.monotonic()
    print(f'Checking {case} in {workspace}', flush=True)
    [result] = run(['verify', *args], 780 * len(expected))
    require(result['cli_exit_code'] == 0, 'CLI exit mismatch')
    if len(expected) == 1:
        require(result['event'] == 'verification_decision' and result['status'] == 'satisfied'
                and result['exit_code'] == 0 and result['achieved_level'] == 'validated'
                and result['cleanup_observed'] and result['skipped_inputs'] == 0,
                'missing clean, validated run')
        ids = [result['receipt_id']]
        counts = [result['coverage']]
    else:
        require(result['event'] == 'verification_comparison' and result['same_scope']
                and result['verdict'] == 'improved' and result['candidate_achieved_level'] == 'validated'
                and result['baseline_cleanup_observed'] and result['candidate_cleanup_observed'],
                'inconclusive comparison')
        ids = [result['baseline_receipt'], result['candidate_receipt']]
        counts = [result['baseline_coverage'], result['candidate_coverage']]
        require(ids[0] != ids[1] and counts[0]['selection'] == counts[1]['selection'],
                'comparison lacks two distinct attempts with matching selection')
    require(result['purpose'] == ('test' if coverage else 'build'), 'wrong evidence purpose')
    # No compiler, shell or sandbox is discoverable on the replay PATH.
    env['PATH'] = str(empty)
    rows = run(['replay', ids[0], '--json'], 45)
    [inspection] = run(['inspect', ids[0], '--json'], 45)
    summary = rows[-1]
    require(summary['event'] == 'replay_completed' and summary['pending_effects'] == 0
            and inspection['pending_effects'] == 0 and inspection['evidence'] == summary['evidence']
            and inspection['comparisons'] == summary['comparisons'], 'replay and inspection disagree')
    require([(e['receipt'], e['recorded_status'], e['replay']) for e in summary['evidence']]
            == [(rid, status, 'consistent') for rid, status in zip(ids, expected)], 'inconsistent evidence')
    if len(ids) == 2:
        [pair] = summary['comparisons']
        require(pair['replay'] == 'consistent' and pair['verdict'] == result['verdict']
                and [pair['baseline'], pair['candidate']] == ids, 'inconsistent comparison replay')
    records = [json.loads(row['payload']) for row in rows[:-1] if row['kind']=='verification_execution.v1']
    require([r['receipt'] for r in records] == ids, 'missing or extra execution record')
    runtime_counts = []
    for record, count, status in zip(records, counts, expected):
        scope = record['scope_evidence']['scope_inputs']
        runtime = scope['runtime_identity']
        require(scope['skipped_inputs'] == 0 and runtime['status'] == 'captured' and runtime['files']
                and record['launch'] == 'executed' and not record['timed_out']
                and not record['truncated'] and not record['capture']['capture_error'], 'incomplete execution')
        targets = {f['target'] for f in runtime['files'] if f['staged']}
        require(len(targets) == len(runtime['files']) and
                {'/tools/dune', '/tools/ocamlc', '/tools/laccolith-exec'} <= targets and
                all(set(f['dependencies']) <= targets for f in runtime['files']), 'incomplete runtime image')
        require(record['exit_code'] == 0 if status == 'satisfied' else record['exit_code'] > 0,
                'checker exit disagrees with its decision')
        runtime_counts.append(len(runtime['files']))
        if coverage:
            require(count['status'] == 'complete' and count['unit'] == 'dune_action'
                    and count['selected'] == count['executed'] == coverage
                    and count['passed'] == (coverage if status == 'satisfied' else 0), 'action count mismatch')
        else:
            require(count['status'] == 'not_applicable', 'build inferred test coverage')
    require(not any(tmp.iterdir()), f'{case} left temporary files')
    report = dict(case=case, receipts=ids, coverage=counts, runtime_files=runtime_counts,
                  replay=summary['evidence'], comparisons=summary['comparisons'],
                  seconds=round(time.monotonic()-start, 2), result=result)
    (root / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(f'{case} passed, {ids}, {runtime_counts} runtime files', flush=True)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('cli', type=Path)
    parser.add_argument('output', type=Path, help='fresh directory outside the checkout')
    parser.add_argument('--actions', type=int, default=31, help='expected self-test action count')
    options = parser.parse_args()
    cli = options.cli.resolve(strict=True)
    root = options.output.resolve()
    require(not root.is_relative_to(REPO) and options.actions > 0, 'invalid destination or action count')
    root.mkdir(mode=0o700)
    revision = git('rev-parse', 'HEAD').decode().strip()
    source = manifest(str(REPO), revision)
    (root / 'checkout.before.json').write_text(json.dumps(source, indent=2) + '\n')
    executable = hashlib.sha256(cli.read_bytes()).hexdigest()
    project, ocaml, pair = (root / name for name in ('source', 'ocaml-project', 'trees'))
    for directory in (project, ocaml, pair):
        directory.mkdir()
    export(project)
    exported = manifest(str(project), revision)
    (ocaml / 'dune-project').write_text('(lang dune 3.0)\n')
    (ocaml / 'dune').write_text('(test (name sample))\n')
    (ocaml / 'sample.ml').write_text('let () = assert (List.rev [1;2] = [2;1])\n')
    for name, data in [('baseline','fail'), ('candidate','pass')]:
        side = pair / name
        side.mkdir()
        (side / 'dune-project').write_text('(lang dune 3.0)\n')
        (side / 'main.ml').write_text(data + '\n')
        (side / 'dune').write_text('(rule (alias runtest) (deps check.sh main.ml) (action (run sh check.sh)))\n')
        (side / 'check.sh').write_text('grep -qx pass main.ml\n')
    results = [check_case(cli, root, *case) for case in [
        ('ocaml', ocaml, ['--json'], ['satisfied'], 1),
        ('comparison', pair, ['compare','baseline','candidate','--implementation','main.ml','--json'],
         ['blocked', 'satisfied'], 1),
        ('build', project, ['--json','--profile','build'], ['satisfied'], None),
        ('test', project, ['--json'], ['satisfied'], options.actions)]]
    after = manifest(str(REPO), git('rev-parse', 'HEAD').decode().strip())
    (root / 'checkout.after.json').write_text(json.dumps(after, indent=2) + '\n')
    require(manifest(str(project), revision) == exported, 'export changed during verification')
    require(after == source, 'checkout changed')
    require(hashlib.sha256(cli.read_bytes()).hexdigest() == executable, 'CLI changed during verification')
    summary = dict(source=source, export=exported, binary_sha256=executable, results=results)
    (root / 'qualification.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(f'Offline replay and source checks passed. Evidence in {root}')


if __name__ == '__main__':
    main()
