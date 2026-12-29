#!/usr/bin/env bash
# A single pinned toolchain for native CI and manual builds.
set -euo pipefail
: "${RUNNER_TEMP:?}" "${GITHUB_PATH:?}" "${OPAMROOT:?}"

# Check the hash for this architecture before running any downloaded code.
# https://ziglang.org/download/index.json, 0.17.1
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) target=x86_64-linux; sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
  Linux-aarch64) target=aarch64-linux; sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
  Darwin-x86_64) target=x86_64-macos; sha=9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7 ;;
  Darwin-arm64) target=aarch64-macos; sha=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d ;;
  *) echo "No qualified Zig compiler for this host" >&2; exit 1 ;;
esac
archive="zig-$target-0.17.1.tar.xz"
(
  cd "$RUNNER_TEMP"
  curl --fail --silent --show-error --location --retry 4 --retry-all-errors --max-time 180 \
    --proto '=https' "https://ziglang.org/download/0.17.1/$archive" -o "$archive"
  if [[ $target == *-macos ]]; then
    echo "$sha  $archive" | shasum -a 256 -c -
  else
    echo "$sha  $archive" | sha256sum -c -
  fi
  tar -xf "$archive"
  echo "$RUNNER_TEMP/${archive%.tar.xz}" >> "$GITHUB_PATH"
)

# Only development jobs restore an opam cache. Release builds always use an empty root.
if [[ ! -f "$OPAMROOT/config" ]]; then
  opam init --bare --no-setup --disable-sandboxing --yes
  if [[ $target == *-macos ]]; then
    # The default compiler would embed the runner's Homebrew zstd prefix.
    opam switch create validation --yes --packages=ocaml-variants.5.5.2+options,ocaml-option-no-compression
  else
    opam switch create validation --yes ocaml-base-compiler.5.5.2
  fi
else
  opam update --yes
fi
# The local lockfile includes Linux-only packages. Let eio_main select its
# backend for this platform, while pinning direct dependencies on all runners.
opam install --switch=validation --yes dune.3.25.0 eio.1.7 eio_main.1.7 angstrom.0.16.1 csexp.1.6.0 qcheck-core.0.91 yojson.3.0.0
opam install --switch=validation --yes --deps-only --with-test ./laccolith.opam
