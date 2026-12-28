# Installing Laccolith

## One-command install

On Linux or macOS, run this in your terminal.

```sh
curl -fsSL https://github.com/AnzoBenjamin/laccolith/releases/latest/download/install.sh | sh
```

On x64 Windows, run this in PowerShell 7 or Windows PowerShell 5.1.

```powershell
irm https://github.com/AnzoBenjamin/laccolith/releases/latest/download/install.ps1 | iex
```

The installers choose the archive for your OS and CPU, check its SHA-256
against the release manifest, and verify the executable's version before
installing it. No administrator access is needed. If you prefer to inspect
an installer before running it, download it from the same release first.

On Linux and macOS the installer puts the CLI in `$HOME/.local/bin`. If that
directory is missing from PATH, the installer attempts to update your shell
profile. On Windows it installs under `%LOCALAPPDATA%\Programs\Laccolith`
and updates your user PATH. Open a new terminal and run `laccolith --version`,
then type `laccolith` to open the interactive CLI. The Unix installer prints
a PATH command for the current shell when needed.

Set `LACCOLITH_VERSION` before running either installer to pin a version such
as `0.1.1`. Run a downloaded installer with `--no-modify-path` on Unix or
`-NoModifyPath` in PowerShell to leave PATH settings untouched. The installers
protect an existing unmanaged or locally modified installation. Back up
your local build before using `--force` or `-Force` to replace it.

## Platform requirements

| Target | Where to run | Runtime dependencies |
|---|---|---|
| `linux-x86_64` | 64-bit Intel or AMD Linux, including x64 WSL2 | glibc, libcurl.so.4, libsqlite3.so.0, libzstd.so.1 |
| `linux-arm64` | 64-bit Arm Linux | Same libraries built for AArch64 |
| `macos-x86_64` | Intel Mac, macOS 15 or later | System curl and SQLite libraries |
| `macos-arm64` | Apple Silicon, deployment target macOS 15, CI runner macOS 26 | System curl and SQLite libraries |
| `windows-x86_64` | x64 Windows, CI runner Windows Server 2025 | Bundled libcurl and runtime DLLs. Keep them beside `laccolith.exe`. |

Linux builds use Ubuntu 24.04 and require a compatible glibc distribution.
Alpine with musl is outside the package targets. On Fedora the loader may
warn that libcurl has no symbol-version information. The package tests
exercise loopback HTTP in this environment.

The Windows package runs directly in an x64 Windows terminal. Use a workspace
on a local volume. Some verification and sandbox profiles require a supported
backend and report unavailable when that backend is absent. There is no native
Windows ARM64 package. If you use WSL2, install the Linux package inside the
distribution and keep the workspace on its Linux filesystem.

Mac packages are [ad hoc signed](macos-signing.md) and lack an Apple
notarization ticket. Gatekeeper or managed-device policy may require a
Developer ID build. The installer leaves those protections in place.

## Manual downloads

Download the matching archive and `SHA256SUMS` from the GitHub release. For
all assets together, run `sha256sum -c SHA256SUMS` on Linux or
`shasum -a 256 -c SHA256SUMS` on macOS. For an individual download, compute
its digest and compare it with the matching line in the manifest. In
PowerShell, use `Get-FileHash -Algorithm SHA256 -LiteralPath $archive` with
`$archive` set to the file you downloaded. A checksum verifies the download
against the manifest. It does not independently authenticate the publisher.

The Unix archive contains `laccolith`, this guide and `BUILD.json`. Extract it
and copy `laccolith` to a directory on PATH. On Windows, extract the ZIP and
add its directory to your user PATH. Keep the EXE and DLLs together. The build
metadata records the Git commit, OS, CPU, profile, version, ABI and checksums.

## First run

Run `laccolith init` to configure your provider. Keep credentials in the
environment referenced by the route. Use `laccolith doctor` to check the local
runtime and `laccolith provider probe NAME` to check model discovery without
sending a prompt. In the TUI, `/providers` opens the provider picker and
`/provider NAME` selects a route directly.

Opening a new workspace normally trusts its current policy. Start in a
directory you intend to share with the chosen provider. Git, project tools
and qualified sandbox backends are required for the features that use them.
Keep earlier binaries and back up private state before changing versions.
On-disk upgrades have no stable compatibility guarantee yet.
