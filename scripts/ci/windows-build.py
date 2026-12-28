"""Build the Win32 C ABI and the shared OCaml CLI in an opam MinGW switch."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import release

CC = "x86_64-w64-mingw32-gcc"
AR = "x86_64-w64-mingw32-ar"
CURL = "curl-8.24.0_5-win64-mingw"
SQLITE = "sqlite-amalgamation-3550000"
SOURCES = ["windows_files.c", "windows_process.c", "windows_terminal.c"]


def run(*args):
    print("+", subprocess.list2cmdline(args), flush=True)
    subprocess.run(args, check=True)


def fetch(directory, name, url, expected):
    path = directory / name
    if not path.exists():
        run("curl.exe", "--fail", "--location", "--retry", "4", "--max-time", "180",
            "--proto", "=https", url, "-o", path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        raise ValueError(f"Unexpected checksum for {name}")
    return zipfile.ZipFile(path)


def dependencies(deps):
    for sub in ("include/curl", "lib"):
        (deps / sub).mkdir(parents=True, exist_ok=True)
    with fetch(deps, "curl.zip", f"https://curl.se/windows/dl-8.24.0_5/{CURL}.zip",
               "601c5d07538d7dfe3350f4c73c6ed6a49b21a6cf2c8d072fb609fb1cb8340042") as archive:
        licenses = [b"Laccolith uses SQLite 3.55.0 (public domain) and curl 8.24.0 for Windows.\n"]
        for path in sorted(archive.namelist()):
            rel = path.removeprefix(CURL + "/")
            if rel.startswith("include/curl/") and rel.endswith(".h"):
                (deps / "include/curl" / Path(rel).name).write_bytes(archive.read(path))
            if rel.endswith(("COPYING.txt", "LICENSE.txt")):
                licenses.extend([rel.encode(), archive.read(path)])
        (deps / "THIRD_PARTY.txt").write_bytes(b"\n\n".join(licenses))
        (deps / "lib/libcurl.dll.a").write_bytes(archive.read(f"{CURL}/lib/libcurl.dll.a"))
        (deps / release.CURL_DLL).write_bytes(archive.read(f"{CURL}/bin/{release.CURL_DLL}"))
    with fetch(deps, "sqlite.zip", f"https://www.sqlite.org/2026/{SQLITE}.zip",
               "c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782") as archive:
        (deps / "include/sqlite3.h").write_bytes(archive.read(f"{SQLITE}/sqlite3.h"))
        (deps / "sqlite3.c").write_bytes(archive.read(f"{SQLITE}/sqlite3.c"))
    run(CC, "-O2", "-DSQLITE_THREADSAFE=1", "-DSQLITE_OMIT_LOAD_EXTENSION", "-c",
        deps / "sqlite3.c", "-o", deps / "sqlite3.o")
    run(AR, "rcs", deps / "lib/libsqlite3.a", deps / "sqlite3.o")


def archive():
    objects = []
    for src in SOURCES:
        obj = Path(src).with_suffix(".o")
        run(CC, "-O2", "-std=c11", "-Wall", "-Wextra", "-Werror", "-c", src, "-o", obj)
        objects.append(obj)
    run(AR, "rcs", "liblaccolith_sys.a", *objects)


def runtime_libraries(deps, directory):
    for name in release.WINDOWS_RUNTIME:
        shutil.copyfile(deps / name, directory / name)
    pending = [directory / "laccolith.exe", directory / release.CURL_DLL]
    seen = set()
    while pending:
        path = pending.pop()
        needed = release.pe_imports(path.read_bytes(), dll=path.suffix == ".dll")
        print(path.name, "imports", sorted(needed))
        for name in sorted(needed & release.COMPILER_DLLS - seen):
            location = subprocess.check_output([CC, f"-print-file-name={name}"], text=True).strip()
            if location == name or not Path(location).is_file():
                location = shutil.which(name)
            if not location:
                raise ValueError(f"Compiler runtime missing: {name}")
            seen.add(name)
            shutil.copyfile(location, directory / name)
            pending.append(directory / name)


def build():
    profile = os.environ["PROFILE"]
    if profile not in ("dev", "release"):
        raise ValueError("Expected dev or release")
    root = Path(os.environ["RUNNER_TEMP"]) / "laccolith-ci"
    deps = root / "deps"
    destination = root / profile
    dependencies(deps)
    os.environ["LACCOLITH_WIN_DEPS"] = deps.as_posix()
    suites = ["core_properties", "disclosure_regressions", "tui_regressions", "windows_state"]
    run("dune", "build", "--profile", profile, "--cache=disabled", "--no-config",
        "--build-dir", destination, "bin/laccolith.exe", *(f"test/{s}.exe" for s in suites))
    directory = destination / "default"
    runtime_libraries(deps, directory / "bin")
    tests = {
        "abi_layout": [],
        "windows_files": ["-DLACCOLITH_TEST_WINDOWS_FILES", "sys/windows_files.c",
                          "-ladvapi32", "-lbcrypt", "-lntdll"],
        "windows_process": ["sys/windows_process.c", "sys/windows_terminal.c"],
        "windows_tui": [],
    }
    for name, options in tests.items():
        run(CC, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-I", "sys",
            f"test/{name}.c", *options, "-o", directory / f"test/{name}.exe")


if __name__ == "__main__":
    if sys.argv[1:] == ["archive"]:
        archive()
    elif sys.argv[1:] == ["build"]:
        build()
    else:
        sys.exit("expected build or archive")
