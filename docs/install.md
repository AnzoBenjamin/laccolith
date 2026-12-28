# Installing Laccolith

The archive contains the native Laccolith CLI, this guide and `BUILD.json`.
The metadata records the Git commit, operating system, CPU, build profile,
version, native ABI and checksums. Compare the archive with the corresponding
entry in the release's `SHA256SUMS` before extracting it.

| Target | Where to run | Runtime dependencies |
|---|---|---|
| `linux-x86_64` | 64-bit Intel or AMD Linux, or x86-64 WSL2 | glibc, libcurl.so.4, libsqlite3.so.0, libzstd.so.1 |
| `linux-arm64` | 64-bit Arm Linux | Same libraries built for AArch64 |
| `macos-x86_64` | Intel Mac, macOS 15 or later | System curl and SQLite libraries |
| `macos-arm64` | Apple Silicon, deployment target macOS 15, CI runner macOS 26 | System curl and SQLite libraries |

Linux builds use Ubuntu 24.04. Use a compatible glibc distribution. Alpine
with musl and native Win32 execution are outside these package targets.
On Fedora, the system loader can warn that libcurl has no symbol-version
information. The package checks exercise loopback HTTP in this environment. On
Windows, install inside a WSL2 Linux distribution and keep the workspace in
its Linux filesystem. macOS binaries are unsigned by a Developer ID and
have no notarization. Your local software policy may require a trusted build.

From the directory containing the four archives and checksum file, check
`sha256sum -c SHA256SUMS` on Linux or `shasum -a 256 -c SHA256SUMS` on macOS.
For a single download, compare its digest with the matching line. A checksum
verifies integrity against that file. It does not authenticate the publisher.

For example, replace the archive name below with your downloaded file.

```sh
archive=laccolith-1.2.3-linux-x86_64.tar.gz
tar -xzf "$archive"
mkdir -p "$HOME/.local/bin"
install -m 755 "${archive%.tar.gz}/laccolith" "$HOME/.local/bin/laccolith"
"$HOME/.local/bin/laccolith" --version
"$HOME/.local/bin/laccolith" doctor
```

Configure your own provider with `laccolith init`. Keep credentials in the
environment referenced by the route. Opening a new workspace normally trusts
its current policy. Start in a directory you intend to share with the chosen
provider. Git, project tools and qualified sandbox backends are required for
the features that use them. Keep earlier binaries and back up private state
before changing versions. On-disk upgrades have no stable compatibility
guarantee yet.

See [Laccolith on GitHub](https://github.com/AnzoBenjamin/laccolith) for
configuration, approvals and recovery.
