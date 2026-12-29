#!/usr/bin/env bash
# Verify the delivered archive, then run the CLI from a fresh directory.
set -euo pipefail
package_dir=$(cd "$1" && pwd)
target=$2
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$package_dir"
shopt -s nullglob
archives=(laccolith-*-"$target".tar.gz)
[[ ${#archives[@]} == 1 ]] || { echo "Expected one archive for $target" >&2; exit 1; }
archive=${archives[0]}
if [[ $(uname -s) == Darwin ]]; then
  shasum -a 256 -c "$archive.sha256"
else
  sha256sum -c "$archive.sha256"
fi
tar -xzf "$archive" -C "$work"
dir="$work/${archive%.tar.gz}"
version=${archive#laccolith-}
version=${version%-"$target".tar.gz}
cd "$work"
test -x "$dir/laccolith"
if [[ $(uname -s) == Darwin ]]; then
  codesign --verify --strict --verbose=2 "$dir/laccolith"
fi
test -s "$dir/BUILD.json"
test -s "$dir/README.md"
test "$("$dir/laccolith" --version)" = "laccolith $version (sys-abi 6)"
"$dir/laccolith" --capabilities --json
sh "$here/cli_smoke.sh" "$dir/laccolith"
if [[ ${3:-} == --providers ]]; then
  python3 "$here/provider_fixture.py" "$dir/laccolith"
fi
