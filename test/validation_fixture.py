"""Check the validation helper using real subprocesses and disposable evidence."""

import fcntl
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def run(*args, status=0):
    result = subprocess.run([sys.executable, sys.argv[1], *args], capture_output=True, timeout=10)
    assert result.returncode == status, (args, result.returncode, result.stderr)
    return result


def bounded(base):
    output = run("run", "5", sys.executable, "-c",
                 "import os; os.write(1, b'x' * 200000); os.write(2, b'\\x00\\xff')")
    assert output.stdout == b"x" * 200000 + b"\x00\xff" and not output.stderr
    for status in (37, 124):
        failure = run("run", "5", sys.executable, "-c", f"raise SystemExit({status})", status=status)
        assert b"timeout" not in failure.stderr
    missing = run("run", "5", base / "missing", status=1)
    assert b"missing" in missing.stderr

    # An inherited process group must be killed in full. A file lock tests
    # the grandchild's lifetime even if it is waiting to be reaped as a zombie.
    lock = base / "grandchild.lock"
    grandchild = """
import fcntl, sys, time
with open(sys.argv[1], "w") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    print("locked", flush=True)
    time.sleep(15)
"""
    child = """
import subprocess, sys
subprocess.run([sys.executable, "-c", *sys.argv[1:]], check=True)
"""
    expired = run("run", "1", sys.executable, "-c", child, grandchild, lock, status=124)
    assert expired.stdout == b"locked\n" and b"fixture timeout after 1s" in expired.stderr
    with lock.open("r+") as handle:
        deadline = time.monotonic() + 2
        while True:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise AssertionError("grandchild survived fixture timeout")
                time.sleep(0.01)


def reports(base):
    before, after, output = (base / name for name in ("before", "after", "report"))
    manifest = dict(root=str(base), revision="rev", tree_sha256="a" * 64, files=1, bytes=1)
    before.write_text(json.dumps(manifest))
    after.write_text(json.dumps(manifest))
    expected = ["one", "two"]
    passed = " one=started one=passed two=started two=passed"

    def report(records=passed, *, profile_status=0, status=0):
        result = run("evidence", "--output", output, "--profile", "dev",
                     "--revision", "rev", "--cwd", base, "--before", before, "--after", after,
                     "--exit-status", str(profile_status), "--records", records, *expected, status=status)
        payload = json.loads(output.read_text())
        assert payload["schema_version"] == 1 and payload["expected_fixture_names"] == expected
        assert payload["exit_status"] == (profile_status or status)
        if profile_status or status:
            assert payload["status"] == "failed" and payload["completion_status"] == "incomplete"
        if status:
            assert b"evidence incomplete" in result.stderr
        assert not list(base.glob("report.*"))
        return payload

    complete = report()
    assert complete["status"] == "passed" and complete["completion_status"] == "completed"
    assert complete["source_status"] == "unchanged"
    assert complete["before_digest"] == complete["after_digest"] == manifest["tree_sha256"]
    assert complete["observed_fixture_names"] == expected and not complete["unresolved_fixture_names"]
    failed = report("one=started one=failed", profile_status=37)
    assert failed["observed_fixture_names"] == ["one"] and failed["unresolved_fixture_names"] == ["two"]
    assert failed["fixture_results"] == [{"name": "one", "completion_status": "failed"},
                                         {"name": "two", "completion_status": "unresolved"}]
    interrupted = report("one=started", profile_status=130)
    assert interrupted["unresolved_fixture_names"] == expected
    assert interrupted["fixture_results"][0]["completion_status"] == "started"
    for invalid in ("", "one=started one=passed", "one=started one=failed" + passed,
                    "two=started two=passed one=started one=passed", passed + " extra=passed"):
        report(invalid, status=1)

    after.write_text(json.dumps(dict(manifest, revision="other")))
    changed = report(status=1)
    assert changed["source_status"] == "changed" and changed["after_revision"] == "other"
    after.unlink()
    unavailable = report("", profile_status=2)
    assert unavailable["source_status"] == "unresolved" and unavailable["after_digest"] is None
    before.write_text("{}")
    after.write_text("{}")
    assert report(status=1)["source_status"] == "unresolved"


with tempfile.TemporaryDirectory(prefix="validation fixture ") as tmp:
    bounded(Path(tmp))
    reports(Path(tmp))

print("Validation helper passed command, timeout, source and fixture accounting checks")
