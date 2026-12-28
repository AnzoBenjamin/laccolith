"""Exercise archive and release checks independently of native builds."""

import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest

script = Path(sys.argv.pop(1)).resolve()
sys.path.insert(0, str(script.parent))
import release

VERSION = "1.2.3-rc.1"
REVISION = "e" * 40
SOURCE = "d" * 64
TARGETS = {
    "linux-x86_64": b"\x7fELF\x02\x01" + bytes(12) + b"\x3e\x00",
    "linux-arm64": b"\x7fELF\x02\x01" + bytes(12) + b"\xb7\x00",
    "macos-x86_64": b"\xcf\xfa\xed\xfe\x07\x00\x00\x01",
    "macos-arm64": b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01",
}


class Release(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.incoming = self.root / "incoming"
        self.output = self.root / "output"

    def test_version(self):
        for value in ["0.0.0", VERSION, "12.20.33", "2.3.4-preview-2"]:
            self.assertEqual(release.require_version(value), value)
        for invalid in ["", "v1.2.3", "1", "1.2", "1.2.3/", ".1.2.3", "01.2.3",
                        "1.02.3", "1.2.3-01", "1.2.3-", "1.2.3-..", "1.2.3\nother",
                        "1.2.3; echo", "1.2.3-$(id)", "1.2.3-" + "a" * 64]:
            with self.assertRaises(ValueError, msg=invalid):
                release.require_version(invalid)

    def test_headers(self):
        self.assertEqual(release.TARGETS, set(TARGETS))
        for target, header in TARGETS.items():
            self.assertEqual(release.binary_target(header + bytes(64)), target)
            with self.assertRaises(ValueError):
                release.binary_target(header)
        for invalid in [bytes(80), b"MZ" + bytes(128), b"\x7fELF\x01\x01" + bytes(128)]:
            with self.assertRaises(ValueError):
                release.binary_target(invalid)

    def test_refuse_incomplete_or_foreign_results(self):
        good = dict(revision=REVISION, after_revision=REVISION, profile="release",
                    before_digest=SOURCE, after_digest=SOURCE, source_status="unchanged",
                    expected_fixture_names=["one"], observed_fixture_names=["one"],
                    fixture_results=[dict(name="one", completion_status="passed")],
                    unresolved_fixture_names=[], exit_status=0, status="passed", completion_status="completed")
        self.assertEqual(release.validate_report(good, REVISION, "release"), SOURCE)
        for changed in [dict(profile="dev"), dict(revision="0" * 40), dict(after_digest="b" * 64),
                        dict(observed_fixture_names=[]), dict(unresolved_fixture_names=["one"]),
                        dict(exit_status=1), dict(fixture_results=[]), dict(status="failed")]:
            with self.assertRaises(ValueError, msg=changed):
                release.validate_report(dict(good, **changed), REVISION, "release")

    def write(self, target, *, binary_target=None, extra=False, **changes):
        directory = self.incoming / f"package-{target}"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / f"laccolith-{VERSION}-{target}.tar.gz"
        path.unlink(missing_ok=True)
        binary = TARGETS[binary_target or target] + bytes(64)
        metadata = dict(profile="release", version=VERSION, target=target, sys_abi_version=5,
                        revision=REVISION, source_sha256=SOURCE, executable_sha256=release.digest(binary))
        metadata.update(changes)
        files = {"laccolith": binary, "README.md": b"install", "BUILD.json": json.dumps(metadata).encode()}
        if extra:
            files["../escape"] = b"bad"
        release.write_archive(path, files)
        path.with_suffix(".gz.sha256").write_text(f"{release.digest(path.read_bytes())}  {path.name}\n")
        return path

    def populate(self):
        for target in TARGETS:
            self.write(target)

    def test_release_set(self):
        self.populate()
        first = self.write("linux-arm64").read_bytes()
        self.assertEqual(first, self.write("linux-arm64").read_bytes())
        result = subprocess.run([sys.executable, "-B", script, "assemble",
                                 "--incoming", self.incoming, "--output", self.output,
                                 "--version", VERSION, "--revision", REVISION],
                                check=True, capture_output=True, text=True)
        self.assertEqual(len(list(self.output.glob("*.tar.gz"))), 4)
        self.assertEqual(len((self.output / "SHA256SUMS").read_text().splitlines()), 4)
        self.assertEqual(result.stdout, (self.output / "SHA256SUMS").read_text())
        with tarfile.open(fileobj=io.BytesIO(first)) as archive:
            self.assertEqual(archive.getmember(f"laccolith-{VERSION}-linux-arm64/laccolith").mode, 0o755)

    def refuse(self):
        with self.assertRaises(ValueError):
            release.assemble(self.incoming, self.output, VERSION, REVISION)
        self.assertFalse(self.output.exists())

    def test_bad_delivery(self):
        self.write("linux-arm64")
        self.refuse()
        self.populate()
        for changed in [dict(profile="dev"), dict(revision="a" * 40), dict(version="1.2.4"),
                        dict(binary_target="macos-arm64"), dict(source_sha256="1" * 64),
                        dict(executable_sha256="0" * 64), dict(extra=True)]:
            self.write("macos-x86_64", **changed)
            self.refuse()
        path = self.write("macos-x86_64")
        path.write_bytes(path.read_bytes() + b"damaged")
        self.refuse()


if __name__ == "__main__":
    unittest.main()
