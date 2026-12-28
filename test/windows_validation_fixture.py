"""Check Windows validation on POSIX using a disposable checkout and synthetic PEs."""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
helper = runpy.run_path(str(ROOT / "scripts/ci/windows-validate.py"))
Gate = helper["Gate"]
snapshot = helper["source_snapshot"]
release = helper["release"]
source_manifest = helper["source_manifest"]
# Reuse the inert PE images from the release tests and exercise real archive
# creation, import validation and source checks. No toolchains are required.
with patch.object(sys, "argv", ["release_fixture.py", str(ROOT / "scripts/release.py")]):
    images = runpy.run_path(str(ROOT / "test/release_fixture.py"))


class WindowsValidation(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory(prefix="laccolith windows ")
        self.addCleanup(sandbox.cleanup)
        self.base = Path(sandbox.name)
        self.addCleanup(os.chdir, Path.cwd())
        checkout = self.base / "repo"
        checkout.mkdir()
        os.chdir(checkout)
        self.enterContext(patch.dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull,
                                     GIT_CONFIG_NOSYSTEM="1", SystemRoot="C:/Windows"))
        os.environ.pop("GITHUB_SHA", None)
        self.enterContext(redirect_stdout(io.StringIO()))
        self.git("init", "--quiet")
        Path("docs").mkdir()
        Path("docs/install.md").write_bytes(b"installation\n")
        Path("docs.txt").write_bytes(b"sort after the docs directory\n")
        Path("run \u03bb.sh").write_bytes(b"#!/bin/sh\n")
        Path(".gitattributes").write_bytes(b"* text eol=lf\n")
        Path(".gitignore").write_bytes(b"ignored\n")
        for path in Path.cwd().rglob("*"):
            if ".git" not in path.parts and path.is_file():
                path.chmod(0o755 if path.suffix == ".sh" else 0o644)
        self.git("add", ".")
        self.git("-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "--quiet", "-m", "fixture")
        self.head = self.git("rev-parse", "HEAD").strip()
        self.expected = source_manifest.manifest(".", self.head)
        self.gate = Gate(self.base / "out", "release", images["VERSION"])

    def git(self, *args):
        return subprocess.check_output(["git", *args], text=True, timeout=10)

    def test_manifest_matches_posix(self):
        self.assertEqual(snapshot(), self.expected)
        for name in ("ignored", "_opam", "_build"):
            Path(name).mkdir()
            Path(name, "file").write_bytes(b"not part of the checkout")
        self.assertEqual(snapshot(), self.expected)
        Path("new").touch()
        with self.assertRaisesRegex(ValueError, "untracked"):
            snapshot()

    def test_dirty_checkout(self):
        with patch.dict(os.environ, GITHUB_SHA="f" * 40), self.assertRaisesRegex(ValueError, "commit"):
            snapshot()
        path = Path("docs/install.md")
        path.unlink()
        with self.assertRaises(subprocess.CalledProcessError):
            snapshot()
        path.write_bytes(b"edited\n")
        self.git("add", str(path))
        with self.assertRaises(subprocess.CalledProcessError):
            snapshot()

    def test_hidden_changes_and_links(self):
        path = Path("docs/install.md")
        self.git("update-index", "--assume-unchanged", str(path))
        path.write_bytes(b"installation\r\n")
        with self.assertRaisesRegex(ValueError, "working bytes"):
            snapshot()
        path.unlink()
        outside = self.base / "outside"
        outside.write_bytes(b"installation\n")
        path.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "link or reparse"):
            snapshot()
        path.unlink()
        path.parent.rmdir()
        path.parent.symlink_to(self.base, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "link or reparse"):
            snapshot()

    def start_build(self):
        gate = self.gate
        self.enterContext(patch.object(release, "host_target", return_value=release.WINDOWS))
        self.enterContext(patch.object(release, "CURL_SHA256",
                                       release.digest(images["RUNTIME"][release.CURL_DLL])))
        check = subprocess.check_output

        def capabilities(command, **kwargs):
            if command == [str(gate.cli), "--capabilities", "--json"]:
                return json.dumps(dict(version=gate.version, sys_abi_version=release.ABI))
            return check(command, **kwargs)

        self.enterContext(patch.object(subprocess, "check_output", capabilities))
        self.commands = []

        def run(*args, **kwargs):
            self.commands.append((args, kwargs))
            if args[-1] == "--version":
                return f"laccolith {gate.version} (sys-abi {release.ABI})"

        gate.run = run
        gate.before()
        self.assertEqual(self.report()["completion_status"], "incomplete")
        gate.cli.parent.mkdir(parents=True)
        gate.cli.write_bytes(images["TARGETS"][release.WINDOWS])
        for name, data in images["RUNTIME"].items():
            (gate.cli.parent / name).write_bytes(data)

    def report(self):
        return json.loads(self.gate.path("evidence.json").read_text())

    def test_package_and_installers(self):
        self.start_build()
        gate = self.gate
        with patch.dict(os.environ, PSModulePath="pwsh-only"):
            gate.after()
            self.assertEqual(os.environ["PSModulePath"], "pwsh-only")
        source = release.validate_report(self.report(), self.head, "release")
        self.assertEqual(source, self.expected["tree_sha256"])
        archive, = gate.package.glob("*.zip")
        self.assertEqual(release.check_archive(archive.read_bytes(), gate.version, release.WINDOWS,
                                               self.head), source)
        for name in helper["NATIVE"]:
            args, options = next(c for c in self.commands if Path(c[0][0]).name == name + ".exe")
            self.assertEqual(options["cwd"], gate.cli.parent)
            self.assertTrue(options["env"]["PATH"].startswith(str(gate.cli.parent) + os.pathsep))
            if name == "windows_tui":
                self.assertEqual(args[1:], (gate.cli,))
        for shell in ("pwsh.exe", "powershell.exe"):
            args, options = next(c for c in self.commands if c[0][0] == shell)
            self.assertEqual(args[-1], "test/install_windows.ps1")
            self.assertNotIn("PSMODULEPATH", {key.upper() for key in options["env"]})
            self.assertEqual(options["env"]["LACCOLITH_TEST_PACKAGE_DIR"], str(gate.package))
        smoke, = [c for c in self.commands if c[0][-1] == "--version" and "env" in c[1]]
        self.assertEqual(smoke[1]["env"]["PATH"], "C:/Windows/System32")

    def test_build_changed_source(self):
        self.start_build()
        Path("new").touch()
        with self.assertRaisesRegex(ValueError, "untracked"):
            self.gate.after()
        self.assertEqual(self.report()["source_status"], "unresolved")
        self.assertFalse(self.gate.package.exists())

    def test_development_zip(self):
        self.gate = Gate(self.base / "out", "dev", "0.1.0-dev")
        self.start_build()
        self.gate.after()
        self.assertEqual(release.validate_report(self.report(), self.head, "dev"),
                         self.expected["tree_sha256"])
        archive, = self.gate.package.glob("*.zip")
        self.assertEqual(archive.name, "laccolith-0.1.0-dev-windows-x86_64.zip")

    def test_timeout_stops_packaging(self):
        run = self.gate.run
        self.start_build()
        self.gate.run = lambda *args, **kwargs: run(
            sys.executable, "-c", "import time; time.sleep(60)", timeout=0.1)
        with self.assertRaises(subprocess.TimeoutExpired):
            self.gate.after()
        self.assertEqual(self.report()["fixture_results"][0]["completion_status"], "failed")
        self.assertEqual(self.report()["status"], "failed")
        self.assertFalse(self.gate.package.exists())

    def test_corrupt_archive_fails_final_report(self):
        self.start_build()
        package = release.package

        def damage(*args):
            package(*args)
            archive, = self.gate.package.glob("*.zip")
            archive.write_bytes(archive.read_bytes() + b"changed")

        with patch.object(release, "package", damage), self.assertRaisesRegex(ValueError, "checksum"):
            self.gate.after()
        self.assertEqual(self.report()["status"], "failed")
        self.assertIn("install_pwsh", self.report()["unresolved_fixture_names"])

    def test_installer_changed_source(self):
        self.start_build()
        run = self.gate.run

        def change(*args, **kwargs):
            if args[0] == "powershell.exe":
                Path("new").touch()
            return run(*args, **kwargs)

        self.gate.run = change
        with self.assertRaisesRegex(ValueError, "untracked"):
            self.gate.after()
        self.assertEqual(self.report()["source_status"], "unresolved")
        self.assertEqual(self.report()["status"], "failed")

    def test_unavailable(self):
        with patch.object(release, "host_target", return_value="linux-x86_64"):
            with self.assertRaisesRegex(ValueError, "native x64 Windows"):
                self.gate.before()
        self.assertEqual(self.report()["completion_status"], "incomplete")
        self.assertFalse(self.gate.package.exists())


if __name__ == "__main__":
    unittest.main()
