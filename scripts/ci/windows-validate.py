"""Bracket a native Windows build with source checks, fixtures and packaging."""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import re
import stat
import subprocess
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import release
from release import WINDOWS, require
import source_manifest
import validation


NATIVE = ["abi_layout", "core_properties", "disclosure_regressions", "tui_regressions",
          "windows_state", "windows_files", "windows_process", "windows_tui"]
BUILD_TESTS = [*NATIVE, "windows_cli", "release_helper"]
ALL_TESTS = [*BUILD_TESTS, "package_smoke", "install_pwsh", "install_powershell"]


def git(*args: str) -> bytes:
    return subprocess.check_output(["git", *args], timeout=60)


def source_snapshot() -> dict:
    """Use Git for the executable bit Windows lacks, and hash the working files."""
    require(not git("rev-parse", "--show-prefix").strip(), "run from the Git checkout root")
    revision = git("rev-parse", "--verify", "HEAD").decode("ascii").strip()
    require(re.fullmatch("[0-9a-f]{40}", revision) and os.getenv("GITHUB_SHA", revision) == revision,
            "checkout does not match the requested commit")
    git("diff", "--quiet", "--cached", "HEAD", "--")
    git("diff", "--quiet", "--")
    entries = []
    for entry in git("ls-files", "--stage", "-z").split(b"\0"):
        if not entry:
            continue
        header, name = entry.split(b"\t", 1)
        mode, blob, stage = header.split()
        require(mode in (b"100644", b"100755") and stage == b"0", f"unsupported Git entry {name!r}")
        # Match source_manifest's sorted, depth-first directory walk. Git's
        # flat order differs for e.g. the paths "dir/file" and "dir.txt".
        entries.append((name.split(b"/"), int(mode, 8), blob))
    require(entries, "no tracked sources")
    tree = hashlib.sha256()
    total = 0
    for parts, mode, blob in sorted(entries):
        path = Path()
        for part in parts:
            path /= part.decode("utf-8")
            info = path.lstat()
            require(not stat.S_ISLNK(info.st_mode)
                    and not getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT,
                    f"link or reparse point in source {path}")
        require(stat.S_ISREG(info.st_mode), f"missing regular source {path}")
        data = path.read_bytes()
        require(source_manifest._same_file(info, path.lstat()), f"source changed during scan {path}")
        # 'git diff' may consider normalized line endings or an assumed-unchanged
        # file clean. Require byte-for-byte identity with the Git blob as well.
        oid = hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest().encode()
        require(oid == blob, f"working bytes differ from the Git blob for {path}")
        source_manifest._add_entry(tree, path.as_posix(), b"file", mode, len(data),
                                   hashlib.sha256(data).digest())
        total += len(data)
    unknown = git("ls-files", "--others", "--exclude-standard", "--exclude=/_opam",
                  "--exclude=/_build", "-z").partition(b"\0")[0]
    require(not unknown, f"unexpected untracked source {unknown!r}")
    return dict(root=str(Path.cwd()), revision=revision, tree_sha256=tree.hexdigest(),
                files=len(entries), bytes=total)


class Gate:
    def __init__(self, root: Path, profile: str, version: str):
        require(root.is_absolute(), "expected an absolute output directory")
        self.root = root.resolve()
        self.package = self.root.parent / "package"
        require(not self.root.is_relative_to(Path.cwd()) and not self.package.is_relative_to(Path.cwd()),
                "use output directories outside the checkout")
        self.profile = profile
        self.version = release.require_version(version)
        self.build = self.root / profile / "default"
        self.cli = self.build / "bin/laccolith.exe"
        self.revision = ""
        self.records = []
        self.path("log").parent.mkdir(parents=True, exist_ok=True)

    def path(self, suffix: str) -> Path:
        return self.root / "evidence" / f"{self.profile}.{suffix}"

    def log(self, message: str) -> None:
        print(message, flush=True)
        with self.path("log").open("a", encoding="utf-8") as stream:
            print(message, file=stream)

    def run(self, *command, timeout=180, **kwargs) -> str:
        self.log(f"+ {subprocess.list2cmdline(command)} (timeout {timeout}s)")
        # Keep the fixture output out of inherited pipes so a descendant
        # holding a pipe open cannot defeat the Windows subprocess timeout.
        with tempfile.TemporaryFile() as output:
            try:
                subprocess.run(command, check=True, timeout=timeout, stdin=subprocess.DEVNULL,
                               stdout=output, stderr=subprocess.STDOUT, **kwargs)
            finally:
                output.seek(0)
                text = output.read().decode("utf-8", "replace").strip()
                if text:
                    self.log(text)
        return text

    def snapshot(self, suffix: str) -> dict:
        snapshot = dict(source_snapshot(), version=self.version, profile=self.profile)
        self.log(json.dumps(snapshot, sort_keys=True))
        validation.publish(self.path(suffix), snapshot)
        return snapshot

    def report(self, tests: list[str], status: int) -> dict:
        args = argparse.Namespace(profile=self.profile, revision=self.revision, cwd=str(Path.cwd()),
                                  before=self.path("source.json"), after=self.path("source.after.json"),
                                  records=" ".join(self.records), fixtures=tests, exit_status=status)
        report = validation.evidence(args)
        validation.publish(self.path("evidence.json"), report)
        if not status:
            release.validate_report(report, self.revision, self.profile)
        return report

    def before(self) -> None:
        self.path("log").touch(exist_ok=False)
        self.log(f"{platform.platform()} {platform.machine()}, Python {platform.python_version()}")
        try:
            require(release.host_target() == WINDOWS, "native x64 Windows required")
            self.revision = self.snapshot("source.json")["revision"]
            self.run("git", "--version")
            self.run("opam", "--version")
            self.run("opam", "list", "--installed", "--short", "--columns=package")
            self.run("opam", "exec", "--", "ocamlopt", "-config")
            self.run("opam", "exec", "--", "dune", "--version")
        finally:
            # A build failure between steps must leave an incomplete report.
            self.report(ALL_TESTS, 1)

    def fixture(self, name, operation, *args, **kwargs) -> None:
        self.records.append(f"{name}=started")
        try:
            operation(*args, **kwargs)
        except BaseException:
            self.records.append(f"{name}=failed")
            raise
        self.records.append(f"{name}=passed")
        self.log(f"Fixture passed: {name}")

    def build_tests(self) -> dict:
        self.log(f"+ inspect {self.cli} for {WINDOWS} {self.version}")
        binary = release.inspect_cli(self.cli, WINDOWS, self.version)
        validation.publish(self.path("binary.json"), binary)
        self.log(json.dumps(binary, sort_keys=True))
        env = dict(os.environ, PATH=str(self.cli.parent) + os.pathsep + os.environ["PATH"])
        for name in NATIVE:
            args = {"abi_layout": ["x86_64"], "windows_tui": [self.cli]}.get(name, [])
            self.fixture(name, self.run, self.build / "test" / f"{name}.exe", *args,
                         cwd=self.cli.parent, env=env, timeout=300)
        self.fixture("windows_cli", self.run, sys.executable, "-B", "test/windows_cli.py",
                     self.cli, self.version, timeout=300)
        self.fixture("release_helper", self.run, sys.executable, "-B", "test/release_fixture.py",
                     "scripts/release.py")
        require(binary == release.inspect_cli(self.cli, WINDOWS, self.version),
                "staged binary or runtime changed during tests")
        return binary

    def smoke(self, expected: dict) -> None:
        archive = self.package / release.archive_name(self.version, WINDOWS)
        data = archive.read_bytes()
        checksum = f"{release.digest(data)}  {archive.name}\n"
        require(archive.with_suffix(".zip.sha256").read_bytes() == checksum.encode(), "wrong ZIP checksum")
        self.log(checksum.strip())
        exe, metadata = release.read_windows_archive(data, archive.stem)
        require(metadata == expected and release.digest(exe) == expected["executable_sha256"],
                "archive differs from validated build")
        with tempfile.TemporaryDirectory() as tmp:
            with zipfile.ZipFile(io.BytesIO(data)) as package:
                package.extractall(tmp)
            cli = Path(tmp) / archive.stem / "laccolith.exe"
            env = dict(os.environ, PATH=str(Path(os.environ["SystemRoot"]) / "System32"))
            observed = self.run(cli, "--version", cwd=tmp, env=env)
            require(observed == f"laccolith {self.version} (sys-abi {release.ABI})", "wrong ZIP version")
            self.run(sys.executable, "-B", "test/windows_cli.py", cli, self.version, env=env, timeout=300)

    def after(self) -> None:
        status = 1
        try:
            before = source_manifest.load_manifest(self.path("source.json"))
            self.revision = before["revision"]
            require(release.host_target() == WINDOWS, "native x64 Windows required")
            require(before == dict(source_snapshot(), version=self.version, profile=self.profile),
                    "build inputs changed after the initial capture")
            binary = self.build_tests()
            self.snapshot("source.after.json")
            build_report = self.report(BUILD_TESTS, 0)
            self.log(f"+ package {self.profile} {self.revision} to {self.package}")
            release.package(self.root, self.package, self.revision, WINDOWS, self.version, self.profile)
            self.report(ALL_TESTS, 1)
            expected = dict(binary, revision=self.revision, source_sha256=build_report["before_digest"],
                            profile=self.profile)
            self.fixture("package_smoke", self.smoke, expected)
            # The runner starts Python from pwsh. Let each child shell build
            # its own module path so 5.1 can find its inbox Utility module.
            env = {k: v for k, v in os.environ.items() if k.upper() != "PSMODULEPATH"}
            env["LACCOLITH_TEST_PACKAGE_DIR"] = str(self.package)
            for shell in ("pwsh", "powershell"):
                self.fixture("install_" + shell, self.run, shell + ".exe", "-NoProfile", "-NonInteractive",
                             "-ExecutionPolicy", "Bypass", "-File", "test/install_windows.ps1", env=env)
            status = 0
        finally:
            try:
                self.path("source.after.json").unlink(missing_ok=True)
                if self.revision:
                    self.snapshot("source.after.json")
            except BaseException:
                self.report(ALL_TESTS, 1)
                raise
            self.report(ALL_TESTS, status)
        self.log(f"Windows {self.profile} validation completed")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=("before", "after"))
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--profile", choices=("dev", "release"), required=True)
    parser.add_argument("--version", required=True)
    args = parser.parse_args()
    for variable in ("COMMANDCODE_API_KEY", "PYTHONOPTIMIZE", "LACCOLITH_TEST_PACKAGE_DIR"):
        os.environ.pop(variable, None)
    gate = None
    try:
        gate = Gate(args.root, args.profile, args.version)
        if args.phase == "before":
            gate.before()
        else:
            gate.after()
        return 0
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError,
            source_manifest.SourceManifestError, zipfile.BadZipFile) as error:
        message = f"Windows validation failed: {error}"
        if gate:
            gate.log(message)
        else:
            print(message, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
