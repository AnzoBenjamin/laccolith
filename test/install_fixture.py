"""Exercise the piped installer with offline releases and a disposable home."""

import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest


INSTALLER = Path(sys.argv.pop(1)) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "install.sh"
RELEASES = "https://github.com/AnzoBenjamin/laccolith/releases"
SCRIPT = "https://github.com/AnzoBenjamin/laccolith/releases/latest/download/install.sh"
PACKAGE = os.environ.get("LACCOLITH_TEST_PACKAGE_DIR")


class Installer(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / "user with spaces"
        self.home.mkdir()
        self.profile = self.home / ".bashrc"
        self.cli = self.home / ".local/bin/laccolith"
        self.sums = self.root / "SHA256SUMS"
        self.requests = self.root / "requests"
        self.env = dict(HOME=str(self.home), PATH=f"{self.root}:/usr/bin:/bin:/usr/sbin:/sbin",
                        SHELL="/bin/bash", MOCK=str(self.root), SYSTEM="Linux", CPU="x86_64",
                        INSTALLER=str(INSTALLER.resolve()), SCRIPT=SCRIPT)
        self.stub("curl", """
            if [ "$1" = -fsSL ] && [ "$2" = "$SCRIPT" ]; then
                exec cat "$INSTALLER"
            fi
            # The latest asset URL redirects to GitHub's release storage.
            [ "$1" = -q ] && [ "$2" = -fsSL ] && [ "$3" = --proto ] &&
                [ "$4" = '=https' ] && [ "$5" = --proto-redir ] && [ "$6" = '=https' ] || exit 2
            while [ "$1" != -o ]; do shift; done
            printf '%s\\n' "$3" >> "$MOCK/requests"
            cp "$MOCK/${3##*/}" "$2" || exit 22
        """)
        self.stub("uname", 'case "$1" in -s) echo "$SYSTEM" ;; -m) echo "$CPU" ;; esac')
        self.stub("sysctl", 'echo "${ROSETTA-0}"')
        self.release()

    def stub(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/sh\nset -eu\n" + body + "\n")
        path.chmod(0o755)

    def release(self, version="1.2.3", target="linux-x86_64", *, extra=False, reported=None, link=False):
        prefix = f"laccolith-{version}-{target}"
        self.archive = self.root / f"{prefix}.tar.gz"
        binary = f'#!/bin/sh\n[ "$1" = --version ] || exit 1\necho "laccolith {reported or version} (sys-abi 5)"\n'
        files = {"laccolith": binary.encode(), "BUILD.json": b"{}", "README.md": b"docs"}
        if extra:
            files["../escape"] = b"wrong"
        with tarfile.open(self.archive, "w:gz") as package:
            for name, data in files.items():
                info = tarfile.TarInfo(f"{prefix}/{name}")
                if link and name == "laccolith":
                    info.type = tarfile.SYMTYPE
                    info.linkname = str(self.profile)
                else:
                    info.size = len(data)
                package.addfile(info, io.BytesIO(data))
        self.record = f"{hashlib.sha256(self.archive.read_bytes()).hexdigest()}  {self.archive.name}\n"
        others = [f"laccolith-{version}-windows-x86_64.zip", "install.sh", "install.ps1"]
        self.sums.write_text(self.record + "".join("a" * 64 + f"  {name}\n" for name in others))

    def install(self, *args, fail=False, **env):
        command = f"curl -fsSL {SCRIPT} | sh" + (' -s -- "$@"' if args else '')
        result = subprocess.run(["sh", "-c", command, "sh", *args],
                                env={**self.env, **env}, capture_output=True, text=True,
                                cwd=self.root, timeout=60)
        self.assertEqual(result.returncode != 0, fail, result.stdout + result.stderr)
        self.assertFalse(list(self.cli.parent.glob(".laccolith.????????")))
        return result.stdout + result.stderr

    def test_latest_rerun_and_upgrade(self):
        self.profile.write_text("# existing content")
        self.assertIn('export PATH="$HOME/.local/bin:$PATH"\n  laccolith\n', self.install())
        self.assertEqual(self.requests.read_text().splitlines(), [
            f"{RELEASES}/latest/download/SHA256SUMS", f"{RELEASES}/download/v1.2.3/{self.archive.name}"])
        self.assertTrue(os.access(self.cli, os.X_OK))
        self.install()
        self.release("1.2.4-rc.1")
        self.install("--version", "v1.2.4-rc.1")
        self.assertIn(f"{RELEASES}/download/v1.2.4-rc.1/SHA256SUMS", self.requests.read_text())
        self.assertIn("1.2.4-rc.1", self.cli.read_text())
        self.assertTrue(self.profile.read_text().startswith("# existing content\n"))
        self.assertEqual(self.profile.read_text().count("# Laccolith"), 1)
        subprocess.run(["sh", "-ec", '. "$HOME/.bashrc"; laccolith --version'], env=self.env, check=True)

    def test_platforms_and_no_profile(self):
        for system, cpu, translated, target in [
                ("Linux", "aarch64", "0", "linux-arm64"), ("Darwin", "arm64", "0", "macos-arm64"),
                ("Darwin", "x86_64", "0", "macos-x86_64"), ("Darwin", "x86_64", "1", "macos-arm64")]:
            self.release(target=target)
            self.install("--no-modify-path", SYSTEM=system, CPU=cpu, ROSETTA=translated,
                         LACCOLITH_VERSION="1.2.3")
            self.assertFalse(self.profile.exists())
        self.release()
        self.assertIn("Run laccolith", self.install(PATH=f"{self.cli.parent}:{self.env['PATH']}"))
        self.assertFalse(self.profile.exists())

    def test_startup_files(self):
        for shell, name in [("sh", ".profile"), ("zsh", ".zshrc"), ("fish", ".config/fish/config.fish")]:
            self.install(SHELL=f"/bin/{shell}")
            self.install(SHELL=f"/bin/{shell}")
            self.assertEqual((self.home / name).read_text().count("# Laccolith"), 1)
        self.install(SHELL="/bin/zsh", ZDOTDIR=f"{self.home}/..")
        self.assertFalse((self.root / ".zshrc").exists())
        self.release(target="macos-x86_64")
        self.install(SYSTEM="Darwin")
        self.assertFalse((self.home / ".bash_profile").exists())
        self.assertEqual((self.home / ".profile").read_text().count("# Laccolith"), 1)

    def test_refuse_unmanaged_or_modified(self):
        self.cli.parent.mkdir(parents=True)
        self.cli.write_text("foreign")
        self.assertIn("--force", self.install(fail=True))
        self.assertEqual(self.cli.read_text(), "foreign")
        self.profile.symlink_to(self.root / "ignored")
        self.install("--force")
        self.assertFalse(self.profile.exists())
        self.cli.write_text("edited")
        self.install(fail=True)
        self.assertEqual(self.cli.read_text(), "edited")

    def test_links(self):
        outside = self.root / "outside"
        outside.mkdir()
        (self.home / ".local").symlink_to(outside)
        self.install("--force", fail=True)
        self.assertFalse((outside / "bin").exists())
        (self.home / ".local").unlink()
        (self.home / ".config").symlink_to(outside)
        self.install(SHELL="/bin/fish")
        self.assertFalse((outside / "fish").exists())
        self.cli.unlink()
        self.cli.symlink_to(outside / "foreign")
        self.install("--force", fail=True)
        self.assertTrue(self.cli.is_symlink())

    @unittest.skipUnless(PACKAGE, "Set LACCOLITH_TEST_PACKAGE_DIR to test the native bundle")
    def test_built_package(self):
        package = Path(PACKAGE)
        archive, = package.glob("*.tar.gz")
        self.assertEqual({p.name for p in package.iterdir()}, {archive.name, archive.name + ".sha256"})
        match = re.fullmatch(r"laccolith-(.+)-(?:linux|macos)-(?:x86_64|arm64)\.tar\.gz", archive.name)
        self.assertIsNotNone(match)
        version = match[1]
        shutil.copyfile(archive, self.root / archive.name)
        shutil.copyfile(package / (archive.name + ".sha256"), self.sums)
        for stub in ["uname", "sysctl"]:
            (self.root / stub).unlink()
        self.install(SHELL="/bin/sh", LACCOLITH_VERSION=version)
        self.assertEqual(self.requests.read_text().splitlines(), [
            f"{RELEASES}/download/v{version}/SHA256SUMS", f"{RELEASES}/download/v{version}/{archive.name}"])
        result = subprocess.run(["sh", "-ec", '. "$HOME/.profile"; laccolith --capabilities --json'],
                                env=self.env, cwd=self.root, capture_output=True, text=True, check=True, timeout=15)
        capabilities = json.loads(result.stdout)
        self.assertEqual(capabilities["version"], version)
        self.assertEqual(capabilities["sys_abi_version"], 5)
        print(f"Installed and ran {archive.name} from PATH")

    def test_bad_inputs_do_not_download(self):
        for version in ("", "1.01.3", "1.2.3-01", "../1.2.3", "1.2.3-rc.1\n", "1.2.3+meta"):
            self.install("--version", version, fail=True)
        self.install(fail=True, CPU="i686")
        self.install(fail=True, SYSTEM="FreeBSD")
        self.assertFalse(self.requests.exists())

    def test_failed_upgrade_preserves_previous_install(self):
        self.install()
        old = self.cli.read_bytes()
        self.release("2.0.0")
        for invalid in ("", self.record * 2, self.record.replace("  ", " "), self.record + "bad  " + self.archive.name,
                        self.record.replace("2.0.0", "2.0.0-rc.1"), self.record.replace("linux", "macos"),
                        self.record.replace("laccolith", "wrong"), "0" * 64 + self.record[64:]):
            self.sums.write_text(invalid)
            self.install(fail=True)
            self.assertEqual(self.cli.read_bytes(), old)
        self.sums.write_text(self.record)
        self.install("--version", "v1.2.3", fail=True)
        self.archive.write_bytes(self.archive.read_bytes()[:32])
        self.install(fail=True)
        self.archive.unlink()
        self.install(fail=True)
        self.sums.unlink()
        self.assertIn("Cannot download", self.install(fail=True))
        for changes in [dict(extra=True), dict(link=True), dict(reported="1.2.3")]:
            self.release("2.0.0", **changes)
            self.install(fail=True)
            self.assertEqual(self.cli.read_bytes(), old)


if __name__ == "__main__":
    unittest.main()
