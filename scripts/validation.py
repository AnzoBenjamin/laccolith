#!/usr/bin/env python3
"""Run bounded validation fixtures and publish one profile's evidence."""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

# Source capture includes untracked files. Importing the manifest reader must
# leave the checkout unchanged between the two scans.
sys.dont_write_bytecode = True
from source_manifest import SourceManifestError, load_manifest


def stop_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def run_bounded(limit: float, command: list[str]) -> int:
    # Keep the merged byte stream out of memory and avoid filling a pipe
    # while the parent waits, including when a fixture produces a large log.
    with tempfile.TemporaryFile() as output:
        proc = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT,
                                start_new_session=True)
        try:
            status = proc.wait(timeout=limit)
        except subprocess.TimeoutExpired:
            stop_group(proc)
            print(f"fixture timeout after {limit:g}s: {command[0]}", file=sys.stderr)
            status = 124
        except BaseException:
            stop_group(proc)
            raise
        finally:
            output.seek(0)
            shutil.copyfileobj(output, sys.stdout.buffer)
    return status


def read_source(path: str) -> dict:
    try:
        return load_manifest(path)
    except (SourceManifestError, UnicodeError):
        return {}


def evidence(args: argparse.Namespace) -> dict:
    before = read_source(args.before)
    after = read_source(args.after)
    if not before or not after or before["root"] != args.cwd or before["revision"] != args.revision:
        source_status = "unresolved"
    else:
        source_status = "unchanged" if before == after else "changed"

    # A started fixture may have no terminal record after interruption.
    # Check the full sequence before collapsing it for the v1 report, so a
    # duplicate pass cannot mask an earlier failure.
    records = args.records.split()
    expected = args.fixtures
    complete = [f"{name}={state}" for name in expected for state in ("started", "passed")]
    observed = dict(record.split("=", 1) for record in records)
    unresolved = [name for name in expected if observed.get(name) not in ("passed", "failed")]
    status = args.exit_status
    if status == 0 and (source_status != "unchanged" or records != complete or
                        len(set(expected)) != len(expected)):
        status = 1
    return {
        "schema_version": 1,
        "profile": args.profile,
        "revision": args.revision or None,
        "cwd": args.cwd,
        "before_digest": before.get("tree_sha256"),
        "after_digest": after.get("tree_sha256"),
        "after_revision": after.get("revision"),
        "source_status": source_status,
        "expected_fixture_names": expected,
        "observed_fixture_names": list(observed),
        "unresolved_fixture_names": unresolved,
        "fixture_results": [{"name": name, "completion_status": observed.get(name, "unresolved")}
                            for name in expected],
        "completion_status": "completed" if status == 0 else "incomplete",
        "status": "passed" if status == 0 else "failed",
        "exit_status": status,
    }


def publish(path: Path, payload: dict) -> None:
    fd, temporary = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(payload, output, sort_keys=True)
            output.write("\n")
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="operation", required=True)
    run = commands.add_parser("run", help="run a fixture with a deadline in seconds")
    run.add_argument("limit", type=float)
    run.add_argument("command", nargs=argparse.REMAINDER)
    report = commands.add_parser("evidence", help="publish a validation evidence JSON file")
    report.add_argument("--output", required=True, type=Path)
    report.add_argument("--profile", required=True, choices=("dev", "release"))
    for field in ("revision", "cwd", "before", "after", "records"):
        report.add_argument("--" + field, required=True)
    report.add_argument("--exit-status", required=True, type=int)
    report.add_argument("fixtures", nargs="+")
    args = parser.parse_args()

    try:
        if args.operation == "run":
            if not math.isfinite(args.limit) or args.limit <= 0 or not args.command:
                run.error("expected a positive timeout and a command")
            return run_bounded(args.limit, args.command)
        payload = evidence(args)
        publish(args.output, payload)
        if args.exit_status == 0 and payload["exit_status"] != 0:
            print("validation evidence incomplete", file=sys.stderr)
            return 1
        return 0
    except (OSError, ValueError) as error:
        print(f"validation error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
