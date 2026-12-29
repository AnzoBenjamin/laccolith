# Continuous integration and releases

## Merge policy

Open pull requests against `main`. The required **CI gate** runs after the
workflow checks, native platforms, Arch build and Windows ABI matrix. A
failed, cancelled or skipped group blocks the gate. Keep the branch up to
date and use GitHub's merge button after the checks pass. The ruleset
requires a pull request with zero mandatory reviewers and blocks force
pushes and deletion.

[CI](../.github/workflows/ci.yml) runs the development profile on pull
requests into `main`, merge groups, pushes to `main` and manual dispatches.
A new commit cancels the previous run for that pull request. A feature
branch without a pull request can be checked with
`gh workflow run ci.yml --ref BRANCH`. Tags never publish a release.

Inspect failed steps with `gh run view RUN_ID --log-failed`. Each native
job uploads its validation logs and evidence when validation starts,
including failures. Inspect the job annotations for runner allocation
failures. After fixing a code failure, push the fix. For a transient
runner failure, rerun the failed jobs on the same commit with
`gh run rerun RUN_ID --failed`. Keep all required checks enabled.

## Platform checks

| Environment | CPUs | Checks |
|---|---|---|
| Ubuntu 24.04 | x86-64 and ARM64 | Native OCaml and Zig build, full suite, package and unpacked CLI |
| Arch Linux rolling | x86-64 | Native development build and full suite in the Arch build image, plus the Linux package in the Arch base image |
| Debian 13 and Fedora 44 | x86-64 and ARM64 | Linux package with each distribution's runtime libraries |
| macOS 15 | Intel x86-64 | Native build, full suite, package and unpacked CLI |
| macOS 15 | Apple Silicon ARM64 | Native build, full suite, package and unpacked CLI with deployment target 15.0 |
| Windows Server 2025 | x86-64 | Native CLI, filesystem and process fixtures, provider loopback, ConPTY, ZIP and both PowerShell installers |
| Windows 11 | ARM64 | Native C ABI and package validation |
| Windows Server 2025 with WSL2 | x86-64 | Linux package inside Ubuntu 24.04, including a WSL2 kernel check |

The [shared platform workflow](../.github/workflows/platforms.yml) exercises
five native package targets, Linux distribution tests and WSL2 in both
workflows. The extra Arch source build, Windows C ABI and package-validation
matrix, and workflow lint run in ordinary CI. A failed job remains visible
while the other targets finish.

The macOS deployment target is 15.0. The matrix runs the Intel and Apple
Silicon binaries on the OS releases shown above. A deployment target is a
build setting and cannot establish runtime coverage of earlier OS releases.
The workflow [signs the staged Mac executable ad hoc](macos-signing.md) before
recording the digest and packaging it. Published builds have no Developer ID
signature or notarization ticket.

The Linux jobs build once per CPU on Ubuntu 24.04. Each distribution job
uses that exact archive. This tests compatibility with different userlands
and shared libraries. Docker containers share the runner's Linux kernel.
The Windows WSL2 job uses a Windows host and a separate Linux kernel. The
native x64 Windows job runs the unpacked EXE with the bundled DLLs and tests
installation in Windows PowerShell 5.1 and PowerShell 7. The Windows ARM64
job checks the C ABI and package validator. It produces no ARM64 EXE.

The runtime jobs verify SHA-256, unpack into a temporary directory, check
the compiled version and run the CLI and loopback provider fixtures. They
use no real provider credentials. Sandboxing can be unavailable inside a
container. The CLI must then refuse a request that requires it. Fedora
builds of libcurl can produce a loader warning about absent symbol-version
metadata. The loopback tests exercise actual HTTP requests in that environment.

## Build a release

1. Open [Actions → Release](https://github.com/AnzoBenjamin/laccolith/actions/workflows/release.yml)
   and select **Run workflow**. Use `main` for drafts and publication.
   Its push CI must have passed on the selected commit. A branch or tag
   can also be used for an artifacts-only rehearsal.
2. Enter a version such as `1.2.3` or `1.2.3-rc.1`. Omit the `v` prefix and
   build metadata. A prerelease suffix marks a GitHub release as a prerelease.
3. Choose the delivery mode and run the workflow. Review the selected commit
   and the checksums in the summary.

| Mode | Result |
|---|---|
| `artifacts` (default) | Downloadable Actions bundle. No tag or GitHub Release is created. |
| `draft` | The same files attached to a new draft GitHub Release for review. |
| `publish` | A new published GitHub Release for the selected commit, with generated release notes. |

The CLI equivalent for an artifacts-only build on the selected branch is

```sh
gh workflow run release.yml --ref "$(git branch --show-current)" \
  -f version=1.2.3-rc.1 -f delivery=artifacts
gh run list --workflow release.yml --limit 5
```

To download the assembled files after a successful run, set `run_id` to
the numeric ID printed by GitHub and use the same version.

```sh
gh run download "$run_id" --name laccolith-1.2.3-rc.1 --dir dist
(cd dist && sha256sum -c SHA256SUMS)
```

On macOS use `shasum -a 256 -c SHA256SUMS`. See [installation and runtime
requirements](install.md). The bundle contains four Unix archives, one Windows
ZIP, both installers and `SHA256SUMS`. The Unix archives contain `laccolith`,
`README.md` and `BUILD.json`. The ZIP includes `laccolith.exe`, runtime DLLs and
their notices. The metadata binds the version, target, ABI, Git commit,
validated source digest and executable digest. GitHub delivery uses the tag
`v<version>`. Choose an unused version. A matching tag or existing release
blocks delivery. Jobs for one version are serialized.

The delivery job downloads the assembly by artifact ID and checks the digest
of `SHA256SUMS` from the assembly job before checking its seven files. It
creates a draft and downloads the uploaded assets to check them again.
Only `publish` promotes that draft automatically. A failed upload or check
can leave a draft. Inspect its commit and compare every asset with the
Actions bundle before publishing it through GitHub. Issue a new patch
version to correct a published release. Never replace an existing asset.

Development evidence is retained for 14 days and release evidence for 90.
The assembled bundle is available for 30 days. Intermediate native archives
are available for seven days. After they expire, start a new build.

Only the optional GitHub Release job has permission to write repository
contents. It downloads the assembled files and verifies their checksums
without running a binary or checking out repository code. Build jobs have
read-only repository permissions. Development jobs can reuse an opam
toolchain cache separated by platform, CPU and dependency inputs. Release
jobs resolve a fresh switch. The native action verifies Zig and the standalone
macOS opam binaries against per-architecture SHA-256 digests. The opam resolution is recorded in the
job artifacts. Repackaging fixed inputs uses fixed archive metadata. This
does not guarantee bit-identical recompilation, signing or notarization.

## Local checks

With the [pinned tools](roadmap/implementation-audit.md#reproduce) active,
`scripts/validate.sh` uses the development profile by default. A fresh
directory outside the checkout keeps validation output out of the source
manifest. The optional `both` profile runs both local gates explicitly.

The compiler minimum and CI pin are OCaml 5.5.2. The runner checks Dune
3.25.0, Zig 0.17.1, Eio and Eio Main 1.7, Angstrom 0.16.1, Csexp 1.6.0,
Yojson 3.0.0 and QCheck Core 0.91. Include test dependencies when preparing
the switch. Keep the system libcurl and SQLite headers and libraries available.

On Linux with working Bubblewrap namespaces, repeat the [isolated checks](roadmap/phase-6-remediation.md#qualification-procedure)
after both profiles pass. Each invocation needs its own fresh output directory.
The script exports the working source, exercises the built-in profiles and
then replays the retained receipts offline. It runs outside `@runtest` so
the test target cannot invoke itself recursively. Keep the journals private.

For a separate packaging rehearsal, set a version before building the CLI.

```sh
scripts/validate.sh
export LACCOLITH_BUILD_VERSION=1.2.3-rc.1
root=$(mktemp -d)
scripts/validate.sh "$root" release
python3 scripts/release.py package --root "$root" --profile release \
  --target linux-x86_64 --version "$LACCOLITH_BUILD_VERSION" \
  --revision "$(git rev-parse HEAD)" --output "$root/package"
bash test/package_smoke.sh "$root/package" linux-x86_64
LACCOLITH_TEST_PACKAGE_DIR="$root/package" python3 -B test/install_fixture.py install.sh
unset LACCOLITH_BUILD_VERSION
```

Replace `linux-x86_64` with the actual host target. Inspect
`evidence/<profile>.binary.json` and `evidence/<profile>.evidence.json`
in the validation directory. Validation checks CPU and format against
the running host, compares binary hashes before and after all fixtures,
and checks the source tree for changes. Packaging rejects a mismatched
commit, stale executable, failed fixture or incomplete evidence.
