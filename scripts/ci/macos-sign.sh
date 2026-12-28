#!/usr/bin/env bash
# Sign a staged CLI before validation records the executable's SHA-256.
set +x
set +a
set -euo pipefail
export LC_ALL=C
umask 077

fail() { printf 'macos-sign: %s\n' "$*" >&2; exit 1; }

[[ $# == 2 || $# == 3 ]] || fail "usage: $0 BINARY macos-{arm64,x86_64} [adhoc|developer-id]"
binary=$1
target=$2
mode=${3-adhoc}
identifier=io.github.anzobenjamin.laccolith

# Keep signing credentials out of each tool's inherited environment.
unset cert password team key key_id issuer unlock
cert=${LACCOLITH_APPLE_CERT_P12_BASE64-}
password=${LACCOLITH_APPLE_CERT_PASSWORD-}
team=${LACCOLITH_APPLE_TEAM_ID-}
key=${LACCOLITH_APPLE_NOTARY_KEY_BASE64-}
key_id=${LACCOLITH_APPLE_NOTARY_KEY_ID-}
issuer=${LACCOLITH_APPLE_NOTARY_ISSUER_ID-}
unset LACCOLITH_APPLE_CERT_P12_BASE64 LACCOLITH_APPLE_CERT_PASSWORD LACCOLITH_APPLE_TEAM_ID
unset LACCOLITH_APPLE_NOTARY_KEY_BASE64 LACCOLITH_APPLE_NOTARY_KEY_ID LACCOLITH_APPLE_NOTARY_ISSUER_ID
case $mode in
  adhoc)
    [[ -z $cert$password$team$key$key_id$issuer ]] ||
      fail "Apple credentials supplied for ad hoc signing. Select developer-id explicitly or remove them."
    ;;
  developer-id)
    [[ -n $cert && -n $password && -n $team && -n $key && -n $key_id && -n $issuer ]] ||
      fail "Incomplete Developer ID credentials. Supply all six LACCOLITH_APPLE_* settings in docs/macos-signing.md."
    [[ $team =~ ^[A-Z0-9]{10}$ && $key_id =~ ^[A-Z0-9]{10}$ ]] || fail "Invalid Apple team or API key ID"
    [[ $issuer =~ ^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$ ]] || fail "Invalid Apple issuer ID"
    ;;
  *) fail "Unknown signing mode $mode" ;;
esac

case $target in
  macos-arm64|macos-x86_64) cpu=${target#macos-} ;;
  *) fail "Unexpected signing target $target" ;;
esac
[[ $(uname -s) == Darwin && $(uname -m) == "$cpu" ]] || fail "Expected a native $target runner"
if [[ $cpu == x86_64 ]]; then
  # Intel Macs lack this sysctl. Rosetta also reports x86_64 via uname.
  translated=$(sysctl -in sysctl.proc_translated)
  [[ -z $translated || $translated == 0 ]] || fail "Expected a native Intel runner"
fi
[[ $binary = /* ]] || binary=$PWD/$binary
[[ -f $binary && -x $binary && ! -L $binary ]] || fail "Expected a regular executable"

scratch=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/laccolith-sign.XXXXXXXX")
keychain=
cleanup() {
  local result=$?
  trap - EXIT
  if [[ -n $keychain ]] && ! security delete-keychain "$keychain"; then
    printf '%s\n' 'macos-sign: Could not delete temporary signing keychain' >&2
    result=1
  fi
  rm -r -- "$scratch" || result=1
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

cli="$scratch/laccolith"
install -m 755 "$binary" "$cli"
[[ $(lipo -archs "$cli") == "$cpu" ]] || fail "Expected a thin $cpu binary"
otool -l "$cli" | awk '
  $1 == "cmd" { build = ($2 == "LC_BUILD_VERSION"); builds += build }
  build && $1 == "platform" && ($2 == "1" || toupper($2) == "MACOS") { platform++ }
  build && $1 == "minos" && $2 ~ /^15\.0(\.0)?$/ { minimum++ }
  END { if (builds != 1 || platform != 1 || minimum != 1) exit 1 }
' || fail "Expected a macOS deployment target of 15.0"
otool -L "$cli" | awk '
  NR == 1 { next }
  $1 !~ /^\/(usr\/lib|System\/Library\/Frameworks)\// || $1 ~ /\/\.\.(\/|$)/ {
    print "Unexpected dependency " $1 > "/dev/stderr"
    bad = 1
  }
  END { if (NR < 2 || bad) exit 1 }
' || fail "Expected only macOS system dependencies"

if [[ $mode == adhoc ]]; then
  codesign --force --sign - --identifier "$identifier" --timestamp=none "$cli"
else
  printf '%s' "$cert" | base64 -D > "$scratch/cert.p12"
  printf '%s' "$key" | base64 -D > "$scratch/notary.p8"
  unset key cert
  if [[ ! -s "$scratch/cert.p12" ]] || ! grep -q '^-----BEGIN PRIVATE KEY-----' "$scratch/notary.p8"; then
    fail "Expected a PKCS#12 identity and App Store Connect .p8 key"
  fi

  # Restrict the search to the disposable keychain. Never choose an identity
  # from the user's login keychain or replace the keychain search list.
  unlock=$(openssl rand -hex 32)
  keychain="$scratch/signing.keychain-db"
  security create-keychain -p "$unlock" "$keychain"
  security unlock-keychain -p "$unlock" "$keychain"
  security import "$scratch/cert.p12" -f pkcs12 -k "$keychain" -P "$password" -T /usr/bin/codesign
  unset password
  rm "$scratch/cert.p12"
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$unlock" "$keychain" >/dev/null
  unset unlock
  identity=$(security find-identity -v -p codesigning "$keychain" | awk -v team="$team" '
    /"Developer ID Application: / && index($0, "(" team ")\"") { print $2 }
  ')
  [[ $identity =~ ^[0-9a-fA-F]{40}$ ]] || fail "Expected exactly one Developer ID Application identity for this team"
  codesign --force --sign "$identity" --keychain "$keychain" --identifier "$identifier" \
    --options runtime --timestamp "$cli"
fi

codesign --verify --strict --verbose=2 "$cli"
details=$(codesign --display --verbose=4 "$cli" 2>&1)
grep -Fxq "Identifier=$identifier" <<< "$details" || fail "Unexpected code signing identifier"
digest() { shasum -a 256 < "$1" | awk '{print $1}'; }
sha=$(digest "$cli")
[[ $sha =~ ^[0-9a-f]{64}$ ]] || fail "Missing signed executable digest"
if [[ $mode == adhoc ]]; then
  grep -Fxq 'Signature=adhoc' <<< "$details" || fail "Expected an ad hoc signature"
  evidence="ad hoc signature only, no publisher identity or notarization"
else
  if ! grep -Fxq "TeamIdentifier=$team" <<< "$details" ||
     ! grep -q '^Authority=Developer ID Application: ' <<< "$details" ||
     ! grep -q '^Timestamp=.' <<< "$details" ||
     ! grep -q '^CodeDirectory .*flags=.*runtime' <<< "$details"; then
    fail "Missing Developer ID, secure timestamp, expected team or hardened runtime"
  fi
  # Retire the signing identity before waiting for the notary service.
  security delete-keychain "$keychain" || fail "Could not delete temporary signing keychain"
  keychain=
  # Apple's ticket is associated with the signed code. A bare executable
  # cannot be stapled. Submit a ZIP, then package the identical signed bytes.
  ditto -c -k --keepParent "$cli" "$scratch/laccolith.zip"
  xcrun notarytool submit "$scratch/laccolith.zip" --key "$scratch/notary.p8" \
    --key-id "$key_id" --issuer "$issuer" --wait --timeout 20m --output-format json \
    > "$scratch/notary.json" || fail "Apple notarization request failed"
  submission=$(python3 - "$scratch/notary.json" <<'PY'
import json
import sys
import uuid
with open(sys.argv[1], encoding="utf-8") as response:
    result = json.load(response)
if result.get("status") != "Accepted":
    sys.exit("macos-sign: Apple notarization was not accepted")
try:
    print(uuid.UUID(str(result.get("id"))))
except ValueError:
    sys.exit("macos-sign: Missing or invalid Apple submission ID")
PY
  )
  evidence="Developer ID Application, Apple notarization accepted ($submission)"
fi

[[ $(digest "$cli") == "$sha" ]] || fail "Signed bytes changed before installation"
mv -f "$cli" "$binary"
[[ $(digest "$binary") == "$sha" ]] || fail "Signed bytes changed during installation"
printf '%s\n' "$target $evidence" "executable_sha256=$sha"
