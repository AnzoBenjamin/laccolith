#!/usr/bin/env bash
# Run in an active opam environment. No dependency installation or live providers.
# Usage: scripts/validate.sh [absolute-output-directory [dev|release]]
# By default use a fresh temporary directory and run both profiles.
set -euo pipefail
unset COMMANDCODE_API_KEY PYTHONOPTIMIZE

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
cd "$(pwd -P)"
cwd=$PWD
manifest_tool="$cwd/scripts/source_manifest.py"
root=${1-}
if [[ $# == 0 ]]; then
  root=$(mktemp -d "${TMPDIR:-/tmp}/laccolith-ci.XXXXXXXX")
fi
[[ $root == /* ]] || usage
mkdir -p "$root"
root=$(cd "$root" && pwd -P)
case "$root/" in
  "$cwd/"*) printf 'Use an output directory outside the checkout\n' >&2; exit 2 ;;
esac
mkdir -p "$root/evidence"
printf 'Validation directory: %s\n' "$root"
platform=$(uname -s)

native_fixtures=(
  test_laccolith core_properties tui_regressions disclosure_regressions
  publication_regressions registry_regressions projection_regressions
  runtime_regressions mutation_regressions verification_regressions
)
expected_fixtures=(
  native_abi source_manifest
  "${native_fixtures[@]}"
  cli_smoke verification_evidence session_pty provider_loopback
)

# Write one structured result even when a profile exits before all fixtures run.
write_evidence() {
  local exit_status=$1
  python3 - "$outcome" "$profile" "$revision" "$cwd" "$manifest" "$after_manifest" \
    "$exit_status" "$fixture_results" "${expected_fixtures[@]}" <<'PY'
import json
import os
import sys
import tempfile

path, profile, revision, cwd, before_path, after_path, exit_status, records = sys.argv[1:9]
expected = sys.argv[9:]
# Fixture identifiers are fixed shell words. A started fixture may have no
# terminal record if validation was interrupted.
observed = dict(record.split("=", 1) for record in records.split())
unresolved = [name for name in expected if observed.get(name) not in ("passed", "failed")]
results = [{"name": name, "completion_status": observed.get(name, "unresolved")}
           for name in expected]

def load_manifest(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}

before, after = load_manifest(before_path), load_manifest(after_path)
if not before or not after:
    source_status = "unresolved"
else:
    source_status = "unchanged" if before == after else "changed"

status = int(exit_status)
if status == 0 and (source_status != "unchanged" or list(observed) != expected or
                    any(value != "passed" for value in observed.values())):
    raise SystemExit("validation evidence incomplete")
payload = {
    "schema_version": 1,
    "profile": profile,
    "revision": revision or None,
    "cwd": cwd,
    "before_digest": before.get("tree_sha256"),
    "after_digest": after.get("tree_sha256"),
    "after_revision": after.get("revision"),
    "source_status": source_status,
    "expected_fixture_names": expected,
    "observed_fixture_names": list(observed),
    "unresolved_fixture_names": unresolved,
    "fixture_results": results,
    "completion_status": "completed" if status == 0 else "incomplete",
    "status": "passed" if status == 0 else "failed",
    "exit_status": status,
}

directory = os.path.dirname(path)
fd, temporary = tempfile.mkstemp(prefix=os.path.basename(path) + ".", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, sort_keys=True)
        output.write("\n")
    os.replace(temporary, path)
except BaseException:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
}

capture_source() {
  local target=$1 head=${2-}
  if [[ -z $head ]]; then head=$(git rev-parse HEAD) || return; fi
  log "+ python3 $manifest_tool $cwd $head"
  python3 "$manifest_tool" "$cwd" "$head" 2> >(tee -a "$report" >&2) | tee "$target" | tee -a "$report"
}

on_exit() {
  local status=$?
  trap - EXIT
  set +e
  if [[ -s $manifest && ! -s $after_manifest ]]; then
    capture_source "$after_manifest"
  fi
  write_evidence "$status"
  log "Validation incomplete: $profile (exit $status)"
  exit "$status"
}

log() { printf '%s\n' "$*" | tee -a "$report"; }
run() {
  log "+ $*"
  "$@" 2>&1 | tee -a "$report"
}

run_bounded() {
  local label=$1
  local limit=$2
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

fixture() {
  local name=$1
  local limit=$2
  shift 2
  fixture_results+=" $name=started"
  if run_bounded "fixture $name" "$limit" "$@"; then
    fixture_results+=" $name=passed"
    log "Fixture passed: $name"
  else
    local status=$?
    fixture_results+=" $name=failed"
    log "Fixture failed: $name"
    return "$status"
  fi
}

for profile in "${profiles[@]}"; do
  build="$root/$profile"
  report="$root/evidence/$profile.log"
  links="$root/evidence/$profile.links"
  manifest="$root/evidence/$profile.source.json"
  after_manifest="$root/evidence/$profile.source.after.json"
  comparison="$root/evidence/$profile.source.comparison.json"
  outcome="$root/evidence/$profile.evidence.json"
  fixture_results=''
  revision=''
  (set -C; : > "$report"; : > "$links"; : > "$outcome"; : > "$manifest"; : > "$after_manifest"; : > "$comparison")
  trap on_exit EXIT
  log "Profile: $profile"
  mkdir "$build"
  run date -u
  run uname -srm
  run git --version
  log "+ git rev-parse HEAD"
  revision=$(git rev-parse HEAD)
  printf '%s\n' "$revision" | tee -a "$report"
  run git status --short

  capture_source "$manifest" "$revision"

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
      log "+ otool -l liblaccolith_sys.a (deployment target)"
      otool -l "$build/default/sys/liblaccolith_sys.a" | awk '
        $1 == "minos" { print; seen++; if ($2 !~ /^15\.0(\.0)?$/) mismatch=1 }
        END { if (!seen || mismatch) exit 1 }
      ' | tee -a "$report"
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

  fixture native_abi 60 sh test/native_abi.sh "$build/default/sys/liblaccolith_sys.a" "$root/abi-$profile"
  fixture source_manifest 30 python3 test/source_manifest_fixture.py "$manifest_tool"
  for name in "${native_fixtures[@]}"; do
    fixture "$name" 300 "$build/default/test/$name.exe"
  done
  fixture cli_smoke 120 sh test/cli_smoke.sh "$cli"
  fixture verification_evidence 120 python3 test/evidence_fixture.py "$cli"
  fixture session_pty 180 python3 test/session_fixture.py "$cli"
  fixture provider_loopback 180 python3 test/provider_fixture.py "$cli"

  capture_source "$after_manifest"
  log "+ python3 $manifest_tool --compare $manifest $after_manifest"
  python3 "$manifest_tool" --compare "$manifest" "$after_manifest" \
    2> >(tee -a "$report" >&2) | tee "$comparison" | tee -a "$report"
  log "Source tree unchanged for revision $revision"
  write_evidence 0
  log "Validation completed: $profile"
  trap - EXIT
done
