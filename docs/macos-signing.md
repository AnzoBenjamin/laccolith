# macOS CLI signing

The [release workflow](../.github/workflows/release.yml) defaults to **ad hoc
signing**, including for drafts and published releases. CI uses the same mode.
An ad hoc signature lets macOS check the integrity of the executable. It
establishes no publisher identity and has no Apple notarization ticket.
Gatekeeper or organizational policy may block a downloaded ad hoc build.

The [signing helper](../scripts/ci/macos-sign.sh) checks the staged CLI before
validation records its SHA-256. It requires a single architecture matching
the native runner, a macOS deployment target of 15.0, and direct dependencies
under `/usr/lib/` or `/System/Library/Frameworks/`. CI uses `macos-26` for
Apple Silicon and `macos-15-intel` for Intel. The deployment target alone
cannot establish runtime coverage on earlier Apple Silicon systems.

## Sign a local build

Use a native Mac with the Xcode command line tools. Build with
`MACOSX_DEPLOYMENT_TARGET=15.0` and point the helper at a disposable copy of
the executable. For example, from the repository root after a Dune build,

```sh
stage=$(mktemp -d)
install -m 755 _build/default/bin/laccolith.exe "$stage/laccolith"
bash scripts/ci/macos-sign.sh "$stage/laccolith" "macos-$(uname -m)" adhoc
```

The helper replaces the staged file with the signed copy and prints its
SHA-256. Signing changes the bytes. Perform all validation and packaging on
that same copy. Re-signing after validation invalidates the recorded digest.

To inspect either a local build or an unpacked release, run these commands
in the directory containing `laccolith`.

```sh
codesign --verify --strict --verbose=2 ./laccolith
codesign --display --verbose=4 ./laccolith
shasum -a 256 ./laccolith
```

Check for `Identifier=io.github.anzobenjamin.laccolith`. Ad hoc builds show
`Signature=adhoc`. Compare the hash of a release executable with
`executable_sha256` in `BUILD.json` and verify the downloaded archive against
the published `SHA256SUMS`. A checksum by itself cannot authenticate a signer.

## Optional Developer ID and notarization

The helper's local `developer-id` mode is for a reviewed release revision. It requires
Apple Developer Program access, a valid **Developer ID Application**
certificate with its private key, and an App Store Connect team API key
authorized to submit to Apple's notary service. Supply the six settings below
in the signing process's environment and invoke the helper with
`developer-id` as the third argument. The GitHub release workflow uses ad hoc
signing. Keep private files and their base64 encodings out of the repository,
logs and artifacts. Base64 provides no confidentiality.

| Environment variable | Value |
|---|---|
| `LACCOLITH_APPLE_CERT_P12_BASE64` | Single-line base64 of the exported PKCS#12 identity, including its private key |
| `LACCOLITH_APPLE_CERT_PASSWORD` | Nonempty password for that export |
| `LACCOLITH_APPLE_TEAM_ID` | Ten-character Apple Developer team ID on the signing certificate |
| `LACCOLITH_APPLE_NOTARY_KEY_BASE64` | Single-line base64 of the App Store Connect API private key file (`.p8`) |
| `LACCOLITH_APPLE_NOTARY_KEY_ID` | Ten-character ID of that API key |
| `LACCOLITH_APPLE_NOTARY_ISSUER_ID` | Issuer UUID of the App Store Connect team key |

This mode **sends each signed macOS executable to Apple**. The helper uses a temporary
keychain and selects exactly one matching identity. It requires a strict
signature check, the expected team, a secure timestamp and hardened runtime.
The helper deletes the keychain before submitting a ZIP with
`xcrun notarytool`. Missing credentials, a timeout or any result other than
`Accepted` with a submission UUID fails the step. There is no automatic
fallback to ad hoc signing.

For a Developer ID release, compare the displayed `Authority` and
`TeamIdentifier` with the expected publisher. Check the signing log for
each architecture's submission UUID and executable hash. Apple associates
the ticket with the signed code. A standalone executable cannot carry a
stapled ticket, so Gatekeeper may need network access to retrieve it.
The final archive contains the same signed executable that was submitted.

## Offline regression check

```sh
python3 test/macos_sign_fixture.py scripts/ci/macos-sign.sh
```

This fixture simulates Apple tools with synthetic credentials and makes no
network calls. It covers both CPU targets, signature checks, failure paths,
keychain cleanup and changes to signed bytes. A successful offline run cannot
establish Apple acceptance or native compatibility. Those require evidence
from the corresponding macOS jobs.
