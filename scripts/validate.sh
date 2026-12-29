#!/usr/bin/env bash
# Run in an active opam environment. No dependency installation or live providers.
# Usage: scripts/validate.sh [absolute-output-directory [dev|release|both]]
# Default to the same development gate used on pushes and pull requests.
set -euo pipefail
unset COMMANDCODE_API_KEY PYTHONOPTIMIZE

usage() {
  printf 'Usage: %s [absolute-output-directory [dev|release|both]]\n' "$0" >&2
  exit 2
}

[[ $# -le 2 ]] || usage
case ${2-dev} in
  dev|release) profiles=("${2-dev}") ;;
  both) profiles=(dev release) ;;
  *) usage ;;
esac
cd "$(dirname "$0")/.."
cd "$(pwd -P)"
cwd=$PWD
manifest_tool="$cwd/scripts/source_manifest.py"
validation_tool="$cwd/scripts/validation.py"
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
case "$platform:$(uname -m)" in
  Linux:x86_64) target=linux-x86_64 ;;
  Linux:aarch64) target=linux-arm64 ;;
  Darwin:x86_64) target=macos-x86_64 ;;
  Darwin:arm64) target=macos-arm64 ;;
  *) echo "Unsupported host $platform $(uname -m)" >&2; exit 2 ;;
esac
if [[ ${LACCOLITH_TARGET:-$target} != "$target" ]]; then
  echo "Expected $LACCOLITH_TARGET, running on $target" >&2
  exit 2
fi
version=${LACCOLITH_BUILD_VERSION:-0.1.0-dev}

native_fixtures=(
  test_laccolith core_properties search_regressions outline_regressions tui_regressions disclosure_regressions
  publication_regressions registry_regressions projection_regressions
  runtime_regressions mutation_regressions capability_regressions verification_regressions
  sqlite_regressions provider_contracts streaming_regressions bedrock_regressions runtime_io_regressions
)
expected_fixtures=(
  native_abi capability_types source_manifest validation_helper release_helper
  "${native_fixtures[@]}"
  cli_smoke headless_contracts verification_evidence session_pty provider_loopback provider_switch installer macos_signing
)

# Write one structured result even when a profile exits before all fixtures run.
write_evidence() {
  local exit_status=$1
  python3 "$validation_tool" evidence --output "$outcome" --profile "$profile" \
    --revision "$revision" --cwd "$cwd" --before "$manifest" --after "$after_manifest" \
    --exit-status "$exit_status" --records "$fixture_results" "${expected_fixtures[@]}"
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
  python3 "$validation_tool" run "$limit" "$@" 2>&1 | tee -a "$report"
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
  log "Native target: $target ($version)"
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
  for package in ocaml.5.5.2 dune.3.25.0 eio.1.7 eio_main.1.7 angstrom.0.16.1 csexp.1.6.0 qcheck-core.0.91 yojson.3.0.0; do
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
  run cc -std=c11 -Wall -Werror -I sys test/abi_layout.c -o "$root/layout-$profile"
  run "$root/layout-$profile" "${target#*-}"

  flags=(--profile "$profile" --build-dir "$build" --cache=disabled --no-config)
  run dune build "${flags[@]}" @all
  cli="$build/default/bin/laccolith.exe"
  if [[ $platform == Darwin ]]; then
    run bash scripts/ci/macos-sign.sh "$cli" "$target" adhoc
  fi
  binary="$root/evidence/$profile.binary.json"
  log "+ Check the binary format, architecture, version and native ABI"
  python3 scripts/release.py inspect --target "$target" --cli "$cli" --version "$version" \
    | tee "$binary" | tee -a "$report"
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
    # Resolve libcurl even with a distribution linker that defaults to lazy
    # binding. --version deliberately performs no network request.
    LD_BIND_NOW=1 LD_LIBRARY_PATH="$root/missing-lib-$profile${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      "$cli" --version >"$root/evidence/$profile.missing-lib.log" 2>&1
    missing_status=$?
    set -e
    [[ $missing_status != 0 ]]
    run grep -E 'undefined symbol|symbol not found|version .* not found' "$root/evidence/$profile.missing-lib.log"
  fi

  fixture native_abi 180 sh test/native_abi.sh "$build/default/sys/liblaccolith_sys.a" "$root/abi-$profile"
  fixture capability_types 30 sh test/capability_types.sh "$build/default"
  fixture source_manifest 30 python3 test/source_manifest_fixture.py "$manifest_tool"
  fixture validation_helper 30 python3 test/validation_fixture.py "$validation_tool"
  fixture release_helper 60 python3 -B test/release_fixture.py "$cwd/scripts/release.py"
  for name in "${native_fixtures[@]}"; do
    fixture "$name" 300 "$build/default/test/$name.exe"
  done
  fixture cli_smoke 120 sh test/cli_smoke.sh "$cli"
  fixture headless_contracts 90 python3 test/headless_contracts.py "$cli"
  fixture verification_evidence 120 python3 test/evidence_fixture.py "$cli"
  fixture session_pty 180 python3 test/session_fixture.py "$cli"
  fixture provider_loopback 180 python3 test/provider_fixture.py "$cli"
  fixture provider_switch 120 python3 test/provider_switch_fixture.py "$cli"
  fixture installer 90 python3 -B test/install_fixture.py install.sh
  fixture macos_signing 90 python3 -B test/macos_sign_fixture.py scripts/ci/macos-sign.sh

  python3 scripts/release.py inspect --target "$target" --cli "$cli" --version "$version" \
    | cmp "$binary" -
  capture_source "$after_manifest"
  log "+ python3 $manifest_tool --compare $manifest $after_manifest"
  python3 "$manifest_tool" --compare "$manifest" "$after_manifest" \
    2> >(tee -a "$report" >&2) | tee "$comparison" | tee -a "$report"
  log "Source tree unchanged for revision $revision"
  write_evidence 0
  log "Validation completed: $profile"
  trap - EXIT
done
