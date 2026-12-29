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
import stat
import struct
import subprocess
import sys
import tarfile
import zipfile


WINDOWS = "windows-x86_64"
TARGETS = {"linux-x86_64", "linux-arm64", "macos-x86_64", "macos-arm64", WINDOWS}
CURL_DLL = "libcurl-x64.dll"
CURL_SHA256 = "7db229f43ec39f070b92b97e4504358d6e4666edae54dcf2b2a5c3fc79ae62e6"
COMPILER_DLLS = {"libwinpthread-1.dll", "libgcc_s_seh-1.dll", "libstdc++-6.dll"}
WINDOWS_RUNTIME = {CURL_DLL, "THIRD_PARTY.txt"}
MAX_FILE = 128 * 1024 * 1024
# Stable SemVer and prereleases. Keep the tag and every asset name unambiguous.
NUMBER = r"(?:0|[1-9][0-9]*)"
IDENTIFIER = rf"(?:{NUMBER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
VERSION = re.compile(rf"{NUMBER}\.{NUMBER}\.{NUMBER}(?:-{IDENTIFIER}(?:\.{IDENTIFIER})*)?")
ABI = 6


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def require_version(version: str) -> str:
    require(len(version) <= 64 and VERSION.fullmatch(version) is not None,
            "expected a version such as 1.2.3 or 1.2.3-rc.1, without a v prefix")
    return version


def require_release_version(version: str) -> str:
    require(version != "0.1.0-dev", "choose a release version distinct from the development build")
    return require_version(version)


def host_target() -> str:
    system = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}.get(platform.system())
    machine = platform.machine().lower()
    arch = {"x86_64": "x86_64", "amd64": "x86_64", "aarch64": "arm64", "arm64": "arm64"}.get(machine)
    require(f"{system}-{arch}" in TARGETS, f"unsupported host {platform.system()} {machine}")
    return f"{system}-{arch}"


def pe_layout(data: bytes, *, dll: bool) -> tuple[int, int, int]:
    """Check the PE32+ signature, COFF machine, image kind and section bounds."""
    require(len(data) >= 64 and data[:2] == b"MZ", "missing PE header")
    pe = int.from_bytes(data[60:64], "little")
    require(64 <= pe <= len(data) - 24 and data[pe:pe + 4] == b"PE\0\0", "invalid PE signature")
    machine, count, size, flags = struct.unpack_from("<HH12xHH", data, pe + 4)
    optional = pe + 24
    sections = optional + size
    require(machine == 0x8664 and flags & 2 and bool(flags & 0x2000) == dll
            and data[optional:optional + 2] == b"\x0b\x02" and size >= 128
            and 0 < count <= 96 and sections + count * 40 <= len(data),
            "expected an x64 Windows DLL" if dll else "expected an x64 Windows executable")
    return optional, sections, count


def pe_imports(data: bytes, *, dll: bool) -> set[str]:
    """Read normal DLL imports without needing Windows tools on the assembly runner."""
    optional, sections, count = pe_layout(data, dll=dll)

    def offset(rva: int) -> int:
        for index in range(count):
            base, size, start = struct.unpack_from("<III", data, sections + 40 * index + 12)
            if base <= rva < base + size and start + size <= len(data):
                return start + rva - base
        raise ValueError("invalid PE import address")

    address, size = struct.unpack_from("<II", data, optional + 120)
    if address == size == 0:
        return set()
    imports = set()
    for delta in range(0, min(size, 20 * 256), 20):
        start = offset(address + delta)
        require(start + 20 <= len(data), "incomplete PE import descriptor")
        if data[start:start + 20] == bytes(20):
            return imports
        name = offset(struct.unpack_from("<I", data, start + 12)[0])
        end = data.find(b"\0", name, name + 256)
        require(end > name, "invalid PE import name")
        imports.add(data[name:end].decode("ascii").lower())
    raise ValueError("unterminated PE import directory")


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
    if data.startswith(b"MZ"):
        pe_layout(data, dll=False)
        return WINDOWS
    raise ValueError("unsupported executable format or CPU")


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def runtime_files(directory: Path) -> dict[str, bytes]:
    files = [directory / "THIRD_PARTY.txt", *(p for p in directory.iterdir() if p.suffix.lower() == ".dll")]
    require(all(p.is_file() and not p.is_symlink() and 0 < p.stat().st_size <= MAX_FILE for p in files),
            "missing or unsafe Windows runtime file")
    return {p.name: p.read_bytes() for p in files}


def runtime_hashes(binary: bytes, files: dict[str, bytes]) -> dict[str, str]:
    require(WINDOWS_RUNTIME <= files.keys() <= WINDOWS_RUNTIME | COMPILER_DLLS, "unexpected Windows runtime set")
    hashes = {name: digest(data) for name, data in files.items()}
    require(hashes[CURL_DLL] == CURL_SHA256, "libcurl does not match the pinned release")
    needed = pe_imports(binary, dll=False)
    require(CURL_DLL in needed, "executable does not import libcurl-x64.dll")
    checked = set()
    while pending := (needed & (COMPILER_DLLS | {CURL_DLL})) - checked:
        name = pending.pop()
        require(name in files, f"missing imported DLL: {name}")
        needed.update(pe_imports(files[name], dll=True))
        checked.add(name)
    require(checked == files.keys() - {"THIRD_PARTY.txt"}, "unneeded DLL in Windows package")
    return hashes


def inspect_cli(cli: Path, target: str, version: str) -> dict:
    require(host_target() == target, f"wrong runner for {target}")
    binary = cli.read_bytes()
    require(binary_target(binary) == target, f"wrong binary for {target}")
    metadata = dict(target=target, version=version, sys_abi_version=ABI, executable_sha256=digest(binary))
    if target == WINDOWS:
        metadata["runtime_sha256"] = runtime_hashes(binary, runtime_files(cli.parent))
    output = subprocess.check_output([str(cli), "--capabilities", "--json"], timeout=15)
    observed = json.loads(output)
    require(observed["version"] == require_version(version), "unexpected compiled CLI version")
    require(observed["sys_abi_version"] == ABI, "unexpected native ABI")
    return metadata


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


def archive_name(version: str, target: str) -> str:
    return f"laccolith-{version}-{target}" + (".zip" if target == WINDOWS else ".tar.gz")


def write_archive(path: Path, files: dict[str, bytes]) -> None:
    # Fixed owner, modes, ordering and timestamps give identical packaging
    # for identical inputs, without claiming reproducible compiler output.
    if path.suffix == ".zip":
        with zipfile.ZipFile(path, "x") as archive:
            for name, data in sorted(files.items()):
                entry = zipfile.ZipInfo(f"{path.stem}/{name}")
                entry.create_system = 3
                entry.external_attr = (stat.S_IFREG | 0o644) << 16
                archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
        return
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
    require(metadata == inspect_cli(cli, target, version), "binary or runtime changed after validation")
    binary = cli.read_bytes()
    require(digest(binary) == metadata["executable_sha256"], "binary changed during packaging")
    metadata.update(revision=revision, profile=profile, source_sha256=source)
    files = {"laccolith.exe" if target == WINDOWS else "laccolith": binary,
             "README.md": Path("docs/install.md").read_bytes(),
             "BUILD.json": (json.dumps(metadata, sort_keys=True, indent=2) + "\n").encode()}
    if target == WINDOWS:
        runtime = runtime_files(cli.parent)
        require(runtime_hashes(binary, runtime) == metadata["runtime_sha256"], "runtime changed during packaging")
        files.update(runtime)
    output.mkdir(parents=True, exist_ok=True)
    path = output / archive_name(version, target)
    write_archive(path, files)
    checksum = f"{digest(path.read_bytes())}  {path.name}\n"
    path.with_name(path.name + ".sha256").write_bytes(checksum.encode("ascii"))
    print(checksum, end="")


def read_windows_archive(data: bytes, prefix: str) -> tuple[bytes, dict]:
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        entries = archive.infolist()
        required = WINDOWS_RUNTIME | {"laccolith.exe", "README.md", "BUILD.json"}
        names = {e.filename.removeprefix(prefix + "/") for e in entries}
        require(required <= names <= required | COMPILER_DLLS and len(names) == len(entries)
                and sum(e.file_size for e in entries) <= 2 * MAX_FILE
                and all(e.filename == e.orig_filename and e.filename.startswith(prefix + "/")
                        and stat.S_ISREG(e.external_attr >> 16) and 0 < e.file_size <= MAX_FILE
                        and e.compress_type == zipfile.ZIP_DEFLATED and not e.flag_bits & 1 for e in entries),
                "unexpected or unsafe Windows package contents")
        files = {name: archive.read(f"{prefix}/{name}") for name in names}
    binary = files.pop("laccolith.exe")
    metadata = json.loads(files.pop("BUILD.json"))
    files.pop("README.md")
    require(runtime_hashes(binary, files) == metadata.get("runtime_sha256"), "Windows runtime changed")
    return binary, metadata


def read_unix_archive(data: bytes, prefix: str) -> tuple[bytes, dict]:
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        entries = archive.getmembers()
        required = {"laccolith", "README.md", "BUILD.json"}
        require(len(entries) == 3 and {e.name for e in entries} == {f"{prefix}/{n}" for n in required}
                and all(e.isfile() and 0 < e.size <= MAX_FILE for e in entries),
                "unexpected or unsafe package contents")
        cli = archive.getmember(f"{prefix}/laccolith")
        require(cli.mode == 0o755, "non-executable CLI")
        return archive.extractfile(cli).read(), json.load(archive.extractfile(f"{prefix}/BUILD.json"))


def check_archive(data: bytes, version: str, target: str, revision: str) -> str:
    reader = read_windows_archive if target == WINDOWS else read_unix_archive
    binary, metadata = reader(data, f"laccolith-{version}-{target}")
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
            "expected exactly five native packages")
    assets = {}
    sources = set()
    sums = []
    for target in sorted(TARGETS):
        directory = incoming / f"package-{target}"
        name = archive_name(version, target)
        path = directory / name
        require({p.name for p in directory.iterdir()} == {name, name + ".sha256"},
                f"wrong files for {target}")
        data = path.read_bytes()
        checksum = f"{digest(data)}  {name}\n"
        require((directory / (name + ".sha256")).read_text() == checksum, f"bad checksum for {target}")
        sources.add(check_archive(data, version, target, revision))
        assets[name] = data
        sums.append(checksum)
    require(len(sources) == 1, "platform builds used different source trees")
    # Ship the installer scripts from the same checkout as the release workflow.
    for name in ("install.sh", "install.ps1"):
        script = Path(__file__).resolve().parents[1] / name
        require(script.is_file() and not script.is_symlink(), f"missing installer {name}")
        data = script.read_bytes()
        require(0 < len(data) <= 65536, f"invalid installer size for {name}")
        assets[name] = data
        sums.append(f"{digest(data)}  {name}\n")
    output.mkdir(parents=True, exist_ok=False)
    for name, data in assets.items():
        (output / name).write_bytes(data)
    (output / "SHA256SUMS").write_bytes("".join(sums).encode("ascii"))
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
            require_release_version(version)
            print(version)
        elif args.command == "inspect":
            print(json.dumps(inspect_cli(args.cli, args.target, version), sort_keys=True))
        elif args.command == "package":
            package(args.root, args.output, args.revision, args.target, version, args.profile)
        else:
            assemble(args.incoming, args.output, version, args.revision)
        return 0
    except (ValueError, OSError, KeyError, TypeError, tarfile.TarError, zipfile.BadZipFile,
            subprocess.SubprocessError) as exc:
        print(f"Release check failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
