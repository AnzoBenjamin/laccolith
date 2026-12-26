#!/usr/bin/env bash
# Run in an active opam environment. No dependency installation or live providers.
# Usage: scripts/validate.sh [absolute-output-directory [dev|release]]
# By default use a fresh temporary directory and run both profiles.
set -euo pipefail

usage() {
  printf 'Usage: %s [absolute-output-directory [dev|release]]\n' "$0" >&2
  exit 2
}

[[ $# -le 2 ]] || usage
case ${2-both} in
  dev|release) profiles=("$2") ;;
  both) profiles=(dev release) ;;
  *) usage ;;
esac
cd "$(dirname "$0")/.."
root=${1-}
if [[ $# == 0 ]]; then
  root=$(mktemp -d "${TMPDIR:-/tmp}/laccolith-ci.XXXXXXXX")
fi
[[ $root == /* ]] || usage
mkdir -p "$root"
root=$(cd "$root" && pwd -P)
case "$root/" in
  "$(pwd -P)/"*) printf 'Use an output directory outside the checkout\n' >&2; exit 2 ;;
esac
mkdir -p "$root/evidence"
printf 'Validation directory: %s\n' "$root"

# Don't allow optimised Python to silently skip fixture assertions.
unset PYTHONOPTIMIZE
platform=$(uname -s)
log() { printf '%s\n' "$*" | tee -a "$report"; }
run() {
  log "+ $*"
  "$@" 2>&1 | tee -a "$report"
}

for profile in "${profiles[@]}"; do
  build="$root/$profile"
  # Never silently reuse an earlier build, its Zig caches, or its evidence.
  mkdir "$build"
  report="$root/evidence/$profile.log"
  links="$root/evidence/$profile.links"
  (set -C; : > "$report"; : > "$links")
  trap 'status=$?; log "Validation incomplete: $profile (exit $status)"' EXIT
  log "Profile: $profile"
  run date -u
  run uname -srm
  run git --version
  run git rev-parse HEAD
  run git status --short
  manifest="$root/evidence/$profile.source.json"
  log "+ python3 source tree manifest"
  python3 - "$PWD" >"$manifest" <<'PY'
import hashlib
import json
import os
import stat
import sys
root = os.path.realpath(sys.argv[1])
hash_tree = hashlib.sha256()
files = 0
bytes_seen = 0
for current, dirs, names in os.walk(root, followlinks=False):
    dirs[:] = sorted(d for d in dirs if d not in {".git", "_build"})
    for name in sorted(names):
        path = os.path.join(current, name)
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode):
            data = os.readlink(path).encode("utf-8", "surrogateescape")
            kind = b"symlink"
        elif stat.S_ISREG(info.st_mode):
            with open(path, "rb") as source:
                data = source.read()
            kind = b"file"
        else:
            continue
        encoded = rel.encode("utf-8", "surrogateescape")
        digest = hashlib.sha256(data).digest()
        hash_tree.update(len(encoded).to_bytes(8, "big")); hash_tree.update(encoded)
        hash_tree.update(kind); hash_tree.update((info.st_mode & 0o7777).to_bytes(4, "big"))
        hash_tree.update(len(data).to_bytes(8, "big")); hash_tree.update(digest)
        files += 1; bytes_seen += len(data)
print(json.dumps({"root": root, "tree_sha256": hash_tree.hexdigest(),
                  "files": files, "bytes": bytes_seen}, sort_keys=True))
PY
  tree_before=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tree_sha256"])' "$manifest")
  run python3 --version
  run opam --version
  packages="$root/evidence/$profile.packages"
  run opam list --installed --short --columns=package | tee "$packages"
  # Check the portable direct set, not the Linux switch's compiler package
  # and transitive dependency graph. Record the full platform resolution.
  for package in ocaml.5.5.2 dune.3.25.0 eio_main.1.7 angstrom.0.16.1 yojson.3.0.0; do
    run grep -Fx "$package" "$packages"
  done
  run ocamlopt -config
  run dune --version
  run zig version
  [[ $(zig version) == 0.17.1 && $(dune --version) == 3.25.0 && $(ocamlopt -version) == 5.5.2 ]] || {
    log 'Unexpected active compiler or build tool version'; exit 1;
  }
  run cc --version
  case $platform in
    Linux)
      if command -v bwrap >/dev/null; then run bwrap --version; fi
      ;;
    Darwin)
      run sw_vers
      run xcrun --sdk macosx --show-sdk-version
      ;;
    *) log "Unsupported platform: $platform"; exit 2 ;;
  esac

  # Probe the system headers and runtime, not an unrelated curl/sqlite CLI.
  run cc -x c - -o "$root/native-$profile" -lsqlite3 -lcurl <<'C'
#include <stdio.h>
#include <curl/curl.h>
#include <sqlite3.h>
int main(void) {
  printf("libcurl header=%s runtime=%s\n", LIBCURL_VERSION, curl_version());
  printf("sqlite3 header=%s runtime=%s\n", SQLITE_VERSION, sqlite3_libversion());
  return 0;
}
C
  run "$root/native-$profile"

  flags=(--profile "$profile" --build-dir "$build" --cache=disabled --no-config)
  run dune build "${flags[@]}" @all
  cli="$build/default/bin/laccolith.exe"
  run ocamlobjinfo "$build/default/sys/laccolith_sys.cmxa"
  # Require both *direct* dynamic dependencies on the actual executable.
  case $platform in
    Linux)
      run readelf -d "$cli" | tee "$links"
      run grep -E 'NEEDED.*\[libcurl\.so[.0-9]*\]' "$links"
      run grep -E 'NEEDED.*\[libsqlite3\.so[.0-9]*\]' "$links"
      run ldd "$cli"
      ;;
    Darwin)
      run otool -L "$cli" | tee "$links"
      run grep -E '/libcurl[.0-9]*\.dylib ' "$links"
      run grep -E '/libsqlite3[.0-9]*\.dylib ' "$links"
      ;;
  esac
  run "$cli" --version
  if [[ $platform == Linux ]]; then
    mkdir "$root/missing-lib-$profile"
    run cc -x c -shared -fPIC -Wl,-soname,libcurl.so.4 - -o "$root/missing-lib-$profile/libcurl.so.4" <<'C'
void laccolith_deliberately_missing(void) {}
C
    set +e
    LD_LIBRARY_PATH="$root/missing-lib-$profile${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      "$cli" --version >"$root/evidence/$profile.missing-lib.log" 2>&1
    missing_status=$?
    set -e
    [[ $missing_status != 0 ]]
    run grep -E 'undefined symbol|symbol not found|version .* not found' "$root/evidence/$profile.missing-lib.log"
  fi
run_bounded() {
  label=$1
  limit=$2
  shift 2
  log "+ $label (timeout=${limit}s)"
  python3 -c '
import os, signal, subprocess, sys, tempfile
limit = float(sys.argv[1])
argv = sys.argv[2:]
with tempfile.TemporaryFile() as output:
    proc = subprocess.Popen(argv, stdout=output, stderr=subprocess.STDOUT,
                            start_new_session=True)
    try:
        status = proc.wait(timeout=limit)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        status = 124
    output.seek(0)
    sys.stdout.buffer.write(output.read())
if status == 124:
    print(f"fixture timeout after {limit:g}s: {argv[0]}", file=sys.stderr)
raise SystemExit(status)
' "$limit" "$@" 2>&1 | tee -a "$report"
}

for name in test_laccolith core_properties tui_regressions disclosure_regressions \
            publication_regressions registry_regressions projection_regressions \
            runtime_regressions mutation_regressions verification_regressions; do
  run_bounded "fixture $name" 300 "$build/default/test/$name.exe"
done
run_bounded 'fixture CLI smoke' 120 sh test/cli_smoke.sh "$cli"
run_bounded 'fixture verification evidence' 120 python3 test/evidence_fixture.py "$cli"
run_bounded 'fixture session PTY' 180 python3 test/session_fixture.py "$cli"
run_bounded 'fixture provider loopback' 180 python3 test/provider_fixture.py "$cli"
  run python3 - "$manifest" <<'PY'
import hashlib
import json
import os
import stat
import sys
root = os.path.realpath(json.load(open(sys.argv[1]))["root"])
hash_tree = hashlib.sha256(); files = 0; bytes_seen = 0
for current, dirs, names in os.walk(root, followlinks=False):
    dirs[:] = sorted(d for d in dirs if d not in {".git", "_build"})
    for name in sorted(names):
        path = os.path.join(current, name); rel = os.path.relpath(path, root).replace(os.sep, "/")
        info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode): data=os.readlink(path).encode("utf-8", "surrogateescape"); kind=b"symlink"
        elif stat.S_ISREG(info.st_mode):
            with open(path,"rb") as source: data=source.read()
            kind=b"file"
        else: continue
        encoded=rel.encode("utf-8","surrogateescape"); digest=hashlib.sha256(data).digest()
        hash_tree.update(len(encoded).to_bytes(8,"big")); hash_tree.update(encoded); hash_tree.update(kind)
        hash_tree.update((info.st_mode & 0o7777).to_bytes(4,"big")); hash_tree.update(len(data).to_bytes(8,"big")); hash_tree.update(digest)
        files+=1; bytes_seen+=len(data)
actual={"root":root,"tree_sha256":hash_tree.hexdigest(),"files":files,"bytes":bytes_seen}
expected=json.load(open(sys.argv[1]))
assert actual == expected, {"before":expected,"after":actual}
print(json.dumps({"result":"source_tree_unchanged","tree_sha256":actual["tree_sha256"],
                  "files":files,"bytes":bytes_seen},sort_keys=True))
PY
  log "Validation completed: $profile"
  trap - EXIT
done
