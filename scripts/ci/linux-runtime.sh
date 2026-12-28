#!/usr/bin/env bash
# Run inside a clean Linux userland or WSL2. No SDK or opam switch is mounted.
set -euo pipefail
expected_os=$1
arch=$2
# shellcheck source=/dev/null
source /etc/os-release
echo "Runtime: $PRETTY_NAME / $(uname -m) / $(uname -r)"
[[ $ID == "$expected_os" ]] || { echo "Expected $expected_os, found $ID" >&2; exit 1; }
case "$arch:$(uname -m)" in
  x86_64:x86_64|arm64:aarch64) ;;
  *) echo "Expected $arch, found $(uname -m)" >&2; exit 1 ;;
esac

case "$ID" in
  arch)
    # The base image already contains curl, sqlite and zstd.
    pacman -Q curl sqlite zstd
    pacman -Syu --noconfirm --needed python
    ;;
  debian|ubuntu)
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Acquire::Retries=3 update -qq
    apt-get -o Acquire::Retries=3 install -y --no-install-recommends libcurl4t64 libsqlite3-0 libzstd1 python3
    ;;
  fedora)
    # The standard Fedora image has libcurl (full or minimal) and SQLite.
    rpm -q --whatprovides 'libcurl.so.4()(64bit)' 'libsqlite3.so.0()(64bit)' 'libzstd.so.1()(64bit)'
    dnf -q -y install python3
    ;;
  *) echo "Unknown runtime $ID" >&2; exit 1 ;;
esac
bash test/package_smoke.sh package "linux-$arch" --providers
