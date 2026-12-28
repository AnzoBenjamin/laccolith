"""Exercise the signing helper offline, without Apple tools or credentials."""

import base64
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(sys.argv.pop(1)).resolve()
CREDENTIALS = {
    "LACCOLITH_APPLE_CERT_P12_BASE64": base64.b64encode(b"sample-certificate").decode(),
    "LACCOLITH_APPLE_CERT_PASSWORD": "fixture-password",
    "LACCOLITH_APPLE_TEAM_ID": "ABCDEF1234",
    "LACCOLITH_APPLE_NOTARY_KEY_BASE64": base64.b64encode(
        b"-----BEGIN PRIVATE KEY-----\nsample-key\n-----END PRIVATE KEY-----\n"
    ).decode(),
    "LACCOLITH_APPLE_NOTARY_KEY_ID": "KEY1234567",
    "LACCOLITH_APPLE_NOTARY_ISSUER_ID": "00000000-1111-2222-3333-444444444444",
}
SUBMISSION = "11111111-2222-3333-4444-555555555555"
ORIGINAL = b"fixture"
SIGNED = ORIGINAL + b"-signed"

# No fallback to the host PATH. Even on a Mac these commands cannot open a
# real keychain, sign a file with an installed identity or contact Apple.
TOOL = r"""#!/bin/bash
set -eu
tool=${0##*/}
[[ -z ${!LACCOLITH_APPLE_*} && -z ${password-}${cert-}${key-}${unlock-} ]] || exit 99
printf '%s %s\n' "$tool" "${1-}" >> "$TRACE"
case $tool in
  uname)
    if [[ $1 == -s ]]; then echo "${SYSTEM-Darwin}"; else echo "$CPU"; fi ;;
  sysctl) echo "${TRANSLATED-}" ;;
  lipo) [[ $1 == -archs ]]; echo "${ARCHS-$CPU}" ;;
  otool)
    echo "$2:"
    if [[ $1 == -l ]]; then
      echo "Load command 10
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform ${PLATFORM-1}
    minos ${MINOS-15.0}
      sdk 26.0
   ntools 1
Load command 11
      cmd LC_LOAD_DYLIB"
    else
      [[ $1 == -L ]]
      echo '    /usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1356.0.0)'
      echo "    ${LIB-/System/Library/Frameworks/Security.framework/Versions/A/Security} (compatibility version 1.0.0, current version 1.0.0)"
    fi ;;
  base64)
    [[ $1 == -D ]]
    python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.read(), validate=True))' ;;
  shasum)
    [[ $* == '-a 256' ]]
    python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest(), " -")' ;;
  openssl) [[ $* == 'rand -hex 32' ]]; echo temporary-password ;;
  security)
    chain=${!#}
    case $1 in
      create-keychain) : > "$chain" ;;
      unlock-keychain|set-key-partition-list) [[ -f $chain ]] ;;
      import)
        [[ $(< "$2") == sample-certificate && $8 == fixture-password && -f $6 ]]
        [[ $ERROR != import ]] ;;
      find-identity)
        [[ -f $chain ]]
        echo '  1) 1111111111111111111111111111111111111111 "Apple Development: Other (ABCDEF1234)"'
        echo '  2) 2222222222222222222222222222222222222222 "Developer ID Application: Other (XYZ9876543)"'
        [[ $ERROR != missing ]] || exit 0
        echo '  3) 3333333333333333333333333333333333333333 "Developer ID Application: Test (ABCDEF1234)"'
        if [[ $ERROR == ambiguous ]]; then
          echo '  4) 4444444444444444444444444444444444444444 "Developer ID Application: Another (ABCDEF1234)"'
        fi ;;
      delete-keychain) [[ $ERROR != cleanup ]] || exit 1; rm "$chain" ;;
      *) exit 1 ;;
    esac ;;
  codesign)
    cli=${!#}
    case $1 in
      --force)
        [[ $2 == --sign && $* == *'--identifier io.github.anzobenjamin.laccolith '* ]]
        if [[ $MODE == adhoc ]]; then
          [[ $3 == - && $6 == --timestamp=none ]]
        else
          [[ $3 == 3333333333333333333333333333333333333333 && $4 == --keychain && -f $5 ]]
          [[ $* == *'--options runtime --timestamp '* ]]
        fi
        printf '%s' -signed >> "$cli"
        [[ $ERROR != sign ]] ;;
      --verify)
        [[ $2 == --strict && $(< "$cli") == fixture-signed && $ERROR != verify ]] ;;
      --display)
        echo "Identifier=${IDENTIFIER-io.github.anzobenjamin.laccolith}" >&2
        if [[ $MODE == adhoc ]]; then
          echo "Signature=${SIGNATURE-adhoc}" >&2
        else
          echo "CodeDirectory v=20500 size=1542 flags=0x10000(${FLAGS-runtime})" >&2
          echo "Authority=${AUTHORITY-Developer ID Application: Test (ABCDEF1234)}" >&2
          echo "TeamIdentifier=${TEAM-ABCDEF1234}" >&2
          if [[ $ERROR != timestamp ]]; then echo 'Timestamp=Mar 1, 2026 at 1:00:00 PM' >&2; fi
        fi ;;
      *) exit 1 ;;
    esac ;;
  ditto)
    [[ $* == '-c -k --keepParent '* && $(< "$4") == fixture-signed ]]
    : > "$5"
    if [[ $ERROR == changed ]]; then echo change >> "$4"; fi ;;
  xcrun)
    [[ $1 == notarytool && $2 == submit && -f $3 && $4 == --key && $(< "$5") == *sample-key* ]]
    [[ $* == *'--key-id KEY1234567 --issuer 00000000-1111-2222-3333-444444444444 --wait --timeout 20m --output-format json' ]]
    [[ $ERROR != offline ]] || exit 1
    printf '{"id":"%s","status":"%s"}\n' "$SUBMISSION" "${STATUS-Accepted}" ;;
  *) exit 1 ;;
esac
"""


class Signing(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="mac signing ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.temp = self.root / "scratch"
        self.temp.mkdir()
        self.trace = self.root / "trace"
        self.binary = self.root / "staged cli"
        self.tools = self.root / "tools"
        self.tools.mkdir()
        for name in ("bash", "awk", "grep", "install", "mktemp", "mv", "rm"):
            (self.tools / name).symlink_to(shutil.which(name))
        (self.tools / "python3").symlink_to(sys.executable)
        stub = self.tools / "stub"
        stub.write_text(TOOL)
        stub.chmod(0o755)
        for name in ("uname", "sysctl", "lipo", "otool", "base64", "openssl", "shasum",
                     "security", "codesign", "ditto", "xcrun"):
            (self.tools / name).symlink_to(stub)

    def sign(self, mode="adhoc", *, cpu="arm64", target=None, success=False, **changes):
        self.binary.write_bytes(ORIGINAL)
        self.binary.chmod(0o755)
        self.trace.write_text("")
        env = dict(PATH=str(self.tools), RUNNER_TEMP=str(self.temp), TRACE=str(self.trace),
                   CPU=cpu, MODE=mode or "adhoc", ERROR="", SUBMISSION=SUBMISSION)
        if mode == "developer-id":
            env.update(CREDENTIALS)
        env.update(changes)
        args = ["bash", str(SCRIPT), self.binary.name, target or f"macos-{cpu}"]
        if mode is not None:
            args.append(mode)
        run = subprocess.run(args, cwd=self.root, env=env, timeout=15, text=True, capture_output=True)
        log = run.stdout + run.stderr
        calls = self.trace.read_text()
        self.assertEqual(run.returncode == 0, success, log + calls)
        self.assertEqual(list(self.temp.iterdir()), [])
        for secret in (*CREDENTIALS.values(), "temporary-password", "sample-key", "sample-certificate"):
            self.assertNotIn(secret, log)
        if "security create-keychain" in calls:
            self.assertIn("security delete-keychain", calls)
        if success:
            self.assertEqual(self.binary.read_bytes(), SIGNED)
            self.assertIn("codesign --verify", calls)
            self.assertIn("executable_sha256=" + hashlib.sha256(SIGNED).hexdigest(), log)
        else:
            self.assertEqual(self.binary.read_bytes(), ORIGINAL)
            self.assertNotIn("executable_sha256=", log)
        return log, calls

    def test_native_adhoc(self):
        for mode, cpu, platform, minimum in [
            (None, "arm64", "1", "15.0"),
            ("adhoc", "x86_64", "MACOS", "15.0.0"),
        ]:
            log, calls = self.sign(mode, cpu=cpu, PLATFORM=platform, MINOS=minimum, success=True)
            self.assertIn("ad hoc signature only", log)
            self.assertNotIn("security ", calls)
            self.assertNotIn("xcrun ", calls)

    def test_reject_before_signing(self):
        for change in [dict(mode="unknown"), dict(SYSTEM="Linux"), dict(target="macos-x86_64"),
                       dict(cpu="x86_64", TRANSLATED="1"), dict(ARCHS="x86_64 arm64"),
                       dict(PLATFORM="IOS"), dict(MINOS="15.1"), dict(LIB="@rpath/libcurl.dylib"),
                       dict(LIB="/opt/homebrew/lib/libcurl.dylib"), dict(LIB="/usr/lib/../local/lib.dylib"),
                       dict(LACCOLITH_APPLE_TEAM_ID="ABCDEF1234")]:
            with self.subTest(**change):
                _, calls = self.sign(**change)
                self.assertNotIn("codesign ", calls)

    def test_signature_failures(self):
        for change in [dict(ERROR="sign"), dict(ERROR="verify"), dict(IDENTIFIER="other"),
                       dict(SIGNATURE="other")]:
            with self.subTest(**change):
                self.sign(**change)

    def test_no_credential_fallback(self):
        for name in CREDENTIALS:
            with self.subTest(missing=name):
                _, calls = self.sign("developer-id", **{name: ""})
                self.assertEqual(calls, "")

    def test_developer_id(self):
        log, calls = self.sign("developer-id", success=True)
        self.assertIn("notarization accepted (" + SUBMISSION + ")", log)
        self.assertIn("xcrun notarytool", calls)

    def test_reject_before_submission(self):
        for change in [dict(ERROR="import"), dict(ERROR="missing"), dict(ERROR="ambiguous"),
                       dict(ERROR="cleanup"),
                       dict(ERROR="verify"), dict(ERROR="timestamp"), dict(FLAGS="none"),
                       dict(TEAM="OTHER"), dict(AUTHORITY="Apple Development: Other")]:
            with self.subTest(**change):
                _, calls = self.sign("developer-id", **change)
                self.assertNotIn("xcrun ", calls)

    def test_no_success_on_incomplete_notarization_or_changed_bytes(self):
        for change in [dict(ERROR="offline"), dict(STATUS="Invalid"), dict(STATUS="In Progress"),
                       dict(SUBMISSION="missing"), dict(ERROR="changed")]:
            with self.subTest(**change):
                _, calls = self.sign("developer-id", **change)
                self.assertIn("xcrun notarytool", calls)


if __name__ == "__main__":
    unittest.main()
