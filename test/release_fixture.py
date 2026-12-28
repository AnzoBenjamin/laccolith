"""Exercise archive and release checks independently of native builds."""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

script = Path(sys.argv.pop(1)).resolve()
sys.path.insert(0, str(script.parent))
import release


def pe_image(*imports, dll=False, machine=0x8664):
    # Minimal PE32+ COFF, one section, terminated import descriptors and DLL names.
    data = bytearray(1024)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 64)
    struct.pack_into("<4sHH12xHH", data, 64, b"PE\0\0", machine, 1, 240, 0x2002 if dll else 2)
    struct.pack_into("<H", data, 88, 0x20b)
    struct.pack_into("<III", data, 88 + 112, 16, 0, 0)
    struct.pack_into("<III", data, 88 + 240 + 12, 0x1000, 512, 512)
    if imports:
        struct.pack_into("<II", data, 88 + 120, 0x1000, (len(imports) + 1) * 20)
    for i, name in enumerate(imports):
        struct.pack_into("<I", data, 512 + 20 * i + 12, 0x1100 + i * 32)
        struct.pack_into("32s", data, 768 + 32 * i, name.encode("ascii"))
    return bytes(data)


VERSION = "1.2.3-rc.1"
REVISION = "e" * 40
SOURCE = "d" * 64
WINDOWS = "windows-x86_64"
RUNTIME = {"libcurl-x64.dll": pe_image("kernel32.dll", dll=True), "THIRD_PARTY.txt": b"licenses"}
TARGETS = {
    "linux-x86_64": b"\x7fELF\x02\x01" + bytes(12) + b"\x3e\x00",
    "linux-arm64": b"\x7fELF\x02\x01" + bytes(12) + b"\xb7\x00",
    "macos-x86_64": b"\xcf\xfa\xed\xfe\x07\x00\x00\x01",
    "macos-arm64": b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01",
    WINDOWS: pe_image("libcurl-x64.dll", "ws2_32.dll"),
}


class Release(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.incoming = self.root / "incoming"
        self.output = self.root / "output"
        # Synthetic DLLs never satisfy the production pin (checked in a fresh interpreter below).
        curl = patch.object(release, "CURL_SHA256", release.digest(RUNTIME["libcurl-x64.dll"]))
        curl.start()
        self.addCleanup(curl.stop)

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
                release.binary_target(header[:24])
        for invalid in [bytes(80), b"MZ" + bytes(128), b"\x7fELF\x01\x01" + bytes(128)]:
            with self.assertRaises(ValueError):
                release.binary_target(invalid)
        for image in [pe_image(dll=True), pe_image(machine=0xaa64), pe_image(machine=0x14c), pe_image()[:256]]:
            with self.assertRaises(ValueError):
                release.binary_target(image)
        with patch.object(release.platform, "system", return_value="Windows"):
            with patch.object(release.platform, "machine", return_value="AMD64"):
                self.assertEqual(release.host_target(), WINDOWS)
            with patch.object(release.platform, "machine", return_value="ARM64"):
                with self.assertRaises(ValueError):
                    release.host_target()

    def test_dependencies(self):
        binary = pe_image("LIBCURL-X64.DLL", "libgcc_s_seh-1.dll")
        compiler = {"libgcc_s_seh-1.dll": pe_image("libwinpthread-1.dll", dll=True),
                    "libwinpthread-1.dll": pe_image(dll=True)}
        full = {**RUNTIME, **compiler}
        self.assertEqual(release.runtime_hashes(binary, full), {k: release.digest(v) for k, v in full.items()})
        for invalid in [RUNTIME, {**full, "libstdc++-6.dll": pe_image(dll=True)},
                        {**full, "other.dll": pe_image(dll=True)}, {**full, "libwinpthread-1.dll": pe_image()},
                        {**full, "libcurl-x64.dll": pe_image(dll=True)}]:
            with self.assertRaises(ValueError):
                release.runtime_hashes(binary, invalid)
        with self.assertRaises(ValueError):
            release.runtime_hashes(pe_image("kernel32.dll"), RUNTIME)

    def report(self):
        return dict(revision=REVISION, after_revision=REVISION, profile="release",
                    before_digest=SOURCE, after_digest=SOURCE, source_status="unchanged",
                    expected_fixture_names=["one"], observed_fixture_names=["one"],
                    fixture_results=[dict(name="one", completion_status="passed")],
                    unresolved_fixture_names=[], exit_status=0, status="passed", completion_status="completed")

    def test_refuse_incomplete_or_foreign_results(self):
        good = self.report()
        self.assertEqual(release.validate_report(good, REVISION, "release"), SOURCE)
        for changed in [dict(profile="dev"), dict(revision="0" * 40), dict(after_digest="b" * 64),
                        dict(observed_fixture_names=[]), dict(unresolved_fixture_names=["one"]),
                        dict(exit_status=1), dict(fixture_results=[]), dict(status="failed")]:
            with self.assertRaises(ValueError, msg=changed):
                release.validate_report(dict(good, **changed), REVISION, "release")

    def write(self, target, *, binary_target=None, extra=False, runtime=RUNTIME, **changes):
        directory = self.incoming / f"package-{target}"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / release.archive_name(VERSION, target)
        path.unlink(missing_ok=True)
        binary = TARGETS[binary_target or target] + bytes(64)
        metadata = dict(profile="release", version=VERSION, target=target, sys_abi_version=5,
                        revision=REVISION, source_sha256=SOURCE, executable_sha256=release.digest(binary))
        files = {"README.md": b"install"}
        if target == WINDOWS:
            files["laccolith.exe"] = binary
            files.update(runtime)
            metadata["runtime_sha256"] = {k: release.digest(v) for k, v in RUNTIME.items()}
        else:
            files["laccolith"] = binary
        metadata.update(changes)
        files["BUILD.json"] = json.dumps(metadata).encode()
        if extra:
            files["../escape"] = b"bad"
        release.write_archive(path, files)
        path.with_name(path.name + ".sha256").write_text(f"{release.digest(path.read_bytes())}  {path.name}\n")
        return path

    def populate(self):
        for target in TARGETS:
            self.write(target)

    def test_release_set(self):
        self.populate()
        first = self.write("linux-arm64").read_bytes()
        self.assertEqual(first, self.write("linux-arm64").read_bytes())
        windows = self.write(WINDOWS).read_bytes()
        self.assertEqual(windows, self.write(WINDOWS).read_bytes())
        args = [str(script), "assemble", "--incoming", str(self.incoming), "--output", str(self.output),
                "--version", VERSION, "--revision", REVISION]
        result = subprocess.run([sys.executable, "-B", *args], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("pinned release", result.stderr)
        self.assertFalse(self.output.exists())
        with patch.object(sys, "argv", args), redirect_stdout(io.StringIO()) as stdout:
            self.assertEqual(release.main(), 0)
        self.assertEqual(len(list(self.output.glob("*.tar.gz"))), 4)
        self.assertEqual(len(list(self.output.glob("*.zip"))), 1)
        checksums = (self.output / "SHA256SUMS").read_text()
        self.assertEqual(len(checksums.splitlines()), 7)
        for name in ("install.sh", "install.ps1"):
            self.assertEqual((self.output / name).read_bytes(), (script.parents[1] / name).read_bytes())
        self.assertEqual(stdout.getvalue(), checksums)
        for line in checksums.splitlines():
            digest, name = line.split("  ")
            self.assertEqual(release.digest((self.output / name).read_bytes()), digest)
        with tarfile.open(fileobj=io.BytesIO(first)) as archive:
            self.assertEqual(archive.getmember(f"laccolith-{VERSION}-linux-arm64/laccolith").mode, 0o755)

    def test_windows_package_evidence(self):
        cli = self.root / "release/default/bin/laccolith.exe"
        cli.parent.mkdir(parents=True)
        evidence = self.root / "evidence"
        evidence.mkdir()
        (evidence / "release.evidence.json").write_text(json.dumps(self.report()))
        (self.root / "docs").mkdir()
        (self.root / "docs/install.md").write_text("Install")
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.root)
        files = {**RUNTIME, "laccolith.exe": TARGETS[WINDOWS]}
        for name, data in files.items():
            (cli.parent / name).write_bytes(data)
        caps = json.dumps(dict(version=VERSION, sys_abi_version=5))
        with patch.object(release, "host_target", return_value=WINDOWS), \
                patch.object(release.subprocess, "check_output", return_value=caps), redirect_stdout(io.StringIO()):
            metadata = release.inspect_cli(cli, WINDOWS, VERSION)
            (evidence / "release.binary.json").write_text(json.dumps(metadata))
            for name, data in files.items():
                (cli.parent / name).write_bytes(data + b"changed")
                with self.assertRaises(ValueError):
                    release.package(self.root, self.output, REVISION, WINDOWS, VERSION, "release")
                self.assertFalse(self.output.exists())
                (cli.parent / name).write_bytes(data)
            release.package(self.root, self.output, REVISION, WINDOWS, VERSION, "release")
        path = self.output / f"laccolith-{VERSION}-{WINDOWS}.zip"
        self.assertEqual(release.check_archive(path.read_bytes(), VERSION, WINDOWS, REVISION), SOURCE)
        with zipfile.ZipFile(path) as archive:
            for name, data in files.items():
                self.assertEqual(archive.read(f"{path.stem}/{name}"), data)
            self.assertEqual(archive.read(f"{path.stem}/README.md"), b"Install")

    def refuse(self):
        with self.assertRaises(ValueError):
            release.assemble(self.incoming, self.output, VERSION, REVISION)
        self.assertFalse(self.output.exists())

    def test_bad_delivery(self):
        self.write("linux-arm64")
        self.refuse()
        self.populate()
        for changed in [dict(profile="dev"), dict(revision="a" * 40), dict(binary_target="macos-arm64"),
                        dict(source_sha256="1" * 64), dict(runtime_sha256={}), dict(extra=True),
                        dict(runtime={"libcurl-x64.dll": RUNTIME["libcurl-x64.dll"]}),
                        dict(runtime={**RUNTIME, "THIRD_PARTY.txt": b"changed"}),
                        dict(runtime={**RUNTIME, "other.dll": pe_image(dll=True)})]:
            self.write(WINDOWS, **changed)
            self.refuse()
        self.write(WINDOWS)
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
