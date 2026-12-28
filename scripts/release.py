#!/usr/bin/env python3
"""Package the exact tested native binary and check the complete release set."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import platform
import re
import subprocess
import sys
import tarfile


TARGETS = {"linux-x86_64", "linux-arm64", "macos-x86_64", "macos-arm64"}
# Stable SemVer and prereleases. Keep the tag and every asset name unambiguous.
NUMBER = r"(?:0|[1-9][0-9]*)"
IDENTIFIER = rf"(?:{NUMBER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
VERSION = re.compile(rf"{NUMBER}\.{NUMBER}\.{NUMBER}(?:-{IDENTIFIER}(?:\.{IDENTIFIER})*)?")
ABI = 5


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def require_version(version: str) -> str:
    require(len(version) <= 64 and VERSION.fullmatch(version) is not None,
            "expected a version such as 1.2.3 or 1.2.3-rc.1, without a v prefix")
    return version


def host_target() -> str:
    system = {"Darwin": "macos", "Linux": "linux"}.get(platform.system())
    machine = platform.machine().lower()
    arch = {"x86_64": "x86_64", "amd64": "x86_64", "aarch64": "arm64", "arm64": "arm64"}.get(machine)
    require(system is not None and arch is not None, f"unsupported host {platform.system()} {machine}")
    return f"{system}-{arch}"


def binary_target(data: bytes) -> str:
    # ELF64 e_machine and little-endian 64-bit Mach-O cputype.
    if len(data) >= 64 and data.startswith(b"\x7fELF\x02\x01"):
        cpu = int.from_bytes(data[18:20], "little")
        if cpu in (62, 183):
            return "linux-x86_64" if cpu == 62 else "linux-arm64"
    if len(data) >= 32 and data.startswith(b"\xcf\xfa\xed\xfe"):
        cpu = int.from_bytes(data[4:8], "little")
        if cpu in (0x01000007, 0x0100000C):
            return "macos-x86_64" if cpu == 0x01000007 else "macos-arm64"
    raise ValueError("unsupported executable format or CPU")


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def inspect_cli(cli: Path, target: str, version: str) -> dict:
    require(host_target() == target, f"wrong runner for {target}")
    binary = cli.read_bytes()
    require(binary_target(binary) == target, f"wrong binary for {target}")
    output = subprocess.check_output([str(cli), "--capabilities", "--json"], timeout=15)
    observed = json.loads(output)
    require(observed["version"] == require_version(version), "unexpected compiled CLI version")
    require(observed["sys_abi_version"] == ABI, "unexpected native ABI")
    return dict(target=target, version=version, sys_abi_version=ABI, executable_sha256=digest(binary))


def validate_report(report: dict, revision: str, profile: str) -> str:
    require(report["status"] == "passed" and report["completion_status"] == "completed"
            and report["exit_status"] == 0 and report["profile"] == profile,
            "profile did not complete successfully")
    require(report["revision"] == report["after_revision"] == revision,
            "validation belongs to another revision")
    source = report["before_digest"]
    require(report["source_status"] == "unchanged" and source == report["after_digest"]
            and re.fullmatch("[a-f0-9]{64}", source), "source changed during validation")
    fixtures = report["expected_fixture_names"]
    require(fixtures and len(set(fixtures)) == len(fixtures)
            and report["observed_fixture_names"] == fixtures and not report["unresolved_fixture_names"]
            and report["fixture_results"] == [dict(name=name, completion_status="passed") for name in fixtures],
            "incomplete fixture evidence")
    return source


def write_archive(path: Path, files: dict[str, bytes]) -> None:
    # Fixed owner, modes, ordering and timestamps give identical packaging
    # for identical inputs, without claiming reproducible compiler output.
    with path.open("xb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", filename="", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for name, data in sorted(files.items()):
                entry = tarfile.TarInfo(f"{path.name[:-7]}/{name}")
                entry.size = len(data)
                entry.mode = 0o755 if name == "laccolith" else 0o644
                archive.addfile(entry, io.BytesIO(data))


def package(root: Path, output: Path, revision: str, target: str, version: str, profile: str) -> None:
    evidence = root / "evidence"
    report = json.loads((evidence / f"{profile}.evidence.json").read_text())
    source = validate_report(report, revision, profile)
    cli = root / profile / "default/bin/laccolith.exe"
    metadata = json.loads((evidence / f"{profile}.binary.json").read_text())
    require(metadata == inspect_cli(cli, target, version), "binary changed after validation")
    binary = cli.read_bytes()
    require(digest(binary) == metadata["executable_sha256"], "binary changed during packaging")
    metadata.update(revision=revision, profile=profile, source_sha256=source)
    files = {"laccolith": binary, "README.md": Path("docs/install.md").read_bytes(),
             "BUILD.json": (json.dumps(metadata, sort_keys=True, indent=2) + "\n").encode()}
    output.mkdir(parents=True, exist_ok=True)
    path = output / f"laccolith-{version}-{target}.tar.gz"
    write_archive(path, files)
    checksum = f"{digest(path.read_bytes())}  {path.name}\n"
    path.with_suffix(".gz.sha256").write_text(checksum)
    print(checksum, end="")


def check_archive(path: Path, version: str, target: str, revision: str) -> str:
    prefix = f"laccolith-{version}-{target}"
    require(path.name == f"{prefix}.tar.gz", "wrong archive name")
    with tarfile.open(path, mode="r:gz") as archive:
        entries = archive.getmembers()
        required = {"laccolith", "README.md", "BUILD.json"}
        require(len(entries) == 3 and {e.name for e in entries} == {f"{prefix}/{n}" for n in required}
                and all(e.isfile() and 0 < e.size <= 128 * 1024 * 1024 for e in entries),
                "unexpected or unsafe package contents")
        cli = archive.getmember(f"{prefix}/laccolith")
        require(cli.mode == 0o755, "non-executable CLI")
        binary = archive.extractfile(cli).read()
        metadata = json.load(archive.extractfile(f"{prefix}/BUILD.json"))
    require(metadata["profile"] == "release" and metadata["revision"] == revision
            and metadata["version"] == version and metadata["sys_abi_version"] == ABI
            and metadata["target"] == target == binary_target(binary)
            and metadata["executable_sha256"] == digest(binary), "archive does not match this release")
    source = metadata["source_sha256"]
    require(re.fullmatch(r"[0-9a-f]{64}", source), "invalid source digest")
    return source


def assemble(incoming: Path, output: Path, version: str, revision: str) -> None:
    # download-artifact retains each platform's directory. Refuse conflicting
    # assets, extra targets, renamed binaries, mixed revisions or dev builds.
    require({p.name for p in incoming.iterdir()} == {f"package-{t}" for t in TARGETS},
            "expected exactly four native packages")
    assets = {}
    sources = set()
    sums = []
    for target in sorted(TARGETS):
        directory = incoming / f"package-{target}"
        name = f"laccolith-{version}-{target}.tar.gz"
        path = directory / name
        require({p.name for p in directory.iterdir()} == {name, name + ".sha256"},
                f"wrong files for {target}")
        checksum = f"{digest(path.read_bytes())}  {name}\n"
        require((directory / (name + ".sha256")).read_text() == checksum, f"bad checksum for {target}")
        sources.add(check_archive(path, version, target, revision))
        assets[name] = path
        sums.append(checksum)
    require(len(sources) == 1, "platform builds used different source trees")
    output.mkdir(parents=True, exist_ok=False)
    for name, path in assets.items():
        (output / name).write_bytes(path.read_bytes())
    (output / "SHA256SUMS").write_text("".join(sums))
    print("".join(sums), end="")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("version", "inspect", "package", "assemble"):
        sub = commands.add_parser(command)
        sub.add_argument("--version", required=True)
        if command in ("inspect", "package"):
            sub.add_argument("--target", choices=sorted(TARGETS), required=True)
        if command == "inspect":
            sub.add_argument("--cli", type=Path, required=True)
        if command in ("package", "assemble"):
            sub.add_argument("--revision", required=True)
            sub.add_argument("--output", type=Path, required=True)
        if command == "package":
            sub.add_argument("--root", type=Path, required=True)
            sub.add_argument("--profile", choices=("dev", "release"), required=True)
        if command == "assemble":
            sub.add_argument("--incoming", type=Path, required=True)
    args = parser.parse_args()
    try:
        version = require_version(args.version)
        if args.command in ("package", "assemble"):
            require(re.fullmatch("[0-9a-f]{40}", args.revision), "expected a full Git commit SHA")
        if args.command == "version":
            require(version != "0.1.0-dev", "choose a release version distinct from the development build")
            print(version)
        elif args.command == "inspect":
            print(json.dumps(inspect_cli(args.cli, args.target, version), sort_keys=True))
        elif args.command == "package":
            package(args.root, args.output, args.revision, args.target, version, args.profile)
        else:
            assemble(args.incoming, args.output, version, args.revision)
        return 0
    except (ValueError, OSError, KeyError, TypeError, tarfile.TarError, subprocess.SubprocessError) as exc:
        print(f"Release check failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
