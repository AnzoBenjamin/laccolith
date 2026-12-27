"""Check the validation manifest against a private, disposable tree."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run(*args, status=0):
    proc = subprocess.run([sys.executable, sys.argv[1], *args], capture_output=True,
                          text=True, timeout=5)
    assert proc.returncode == status, (args, proc.returncode, proc.stderr)
    return proc.stdout


with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp)
    root = base / "source"
    root.mkdir()
    file = root / "input"
    file.write_bytes(b"a\x00b")
    file.chmod(0o600)
    outside = base / "outside"
    outside.mkdir()
    link = root / "directory-link"
    link.symlink_to(outside)
    (root / "broken").symlink_to("missing")
    for name in (".git", "_build"):
        (root / name).mkdir()
        (root / name / "ignored").write_text("excluded")

    before = base / "before.json"
    after = base / "after.json"
    before.write_text(run(root, "revision-a"))
    assert json.loads(before.read_text())["files"] == 3
    (outside / "unrelated").write_text("not part of the tree")
    after.write_text(run(root, "revision-a"))
    assert json.loads(run("--compare", before, after))["status"] == "unchanged"

    def changed(revision="revision-a"):
        after.write_text(run(root, revision))
        assert json.loads(run("--compare", before, after, status=1))["status"] == "changed"

    changed("revision-b")
    file.chmod(0o700)
    changed()
    file.chmod(0o600)
    file.write_bytes(b"b\x00a")
    changed()
    file.write_bytes(b"a\x00b")
    link.unlink()
    link.symlink_to("../outside")
    changed()
    os.mkfifo(root / "unexpected")
    assert not run(root, status=1)
    assert not run(base / "missing", status=1)
    after.write_text("{}")
    assert not run("--compare", after, after, status=1)

print("Source manifests passed file, mode, symlink, revision and unavailable checks")
