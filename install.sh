#!/bin/sh
# Keep all work inside functions so an interrupted curl | sh cannot run a partial install.
die() {
    printf 'Laccolith install: %s\n' "$*" >&2
    exit 1
}

download() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 \
        --max-time 300 --retry 2 --max-filesize "$3" -o "$2" "$1" ||
        die "Cannot download $1. Check the network and that the release is published."
}

valid_version() {
    case "$1" in ''|*[!0-9a-zA-Z.-]*) return 1 ;; esac
    awk -v v="$1" 'BEGIN {
        n = "(0|[1-9][0-9]*)"
        id = "(" n "|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
        exit !(length(v) <= 64 && v ~ ("^" n "[.]" n "[.]" n "(-" id "([.]" id ")*)?$"))
    }'
}

sha256() {
    case "$hasher" in
        sha256sum) sha256sum < "$1" ;;
        shasum) shasum -a 256 < "$1" ;;
    esac
}

# Check the parent chain before mkdir or redirection follows a link out of HOME.
home_directory() {
    dir=$1
    case "$dir/" in */../*) return 1 ;; "$HOME"/*) ;; *) return 1 ;; esac
    while [ "$dir" != "$HOME" ]; do
        [ ! -L "$dir" ] || return 1
        dir=${dir%/*}
    done
}

add_to_profile() {
    # Skip symlinks, special files, and configs managed by a different user.
    if [ -L "$1" ]; then return 1; fi
    if [ -e "$1" ]; then
        [ -f "$1" ] && [ -w "$1" ] && [ -r "$1" ] || return 1
        owner=$(stat -c %u "$1" 2>/dev/null || stat -f %u "$1") || return 1
        [ "$owner" = "$(id -u)" ] || return 1
        if grep -Fqx "$2" "$1"; then return 0; fi
    fi
    printf '\n# Laccolith\n%s\n' "$2" >> "$1" || return 1
    printf 'Updated %s for future sessions.\n' "$1"
}

# Profile entries must expand in the next shell.
# shellcheck disable=SC2016
configure_path() {
    case ":${PATH-}:" in
        *":$bin:"*)
            if [ "$(command -v laccolith)" != "$bin/laccolith" ]; then
                printf 'Another laccolith takes precedence. Run %s directly.\n' "$bin/laccolith"
            else
                printf 'Run laccolith in a terminal to start.\n'
            fi
            return ;;
    esac
    line='case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac'
    hint='export PATH="$HOME/.local/bin:$PATH"'
    profile=
    SHELL=${SHELL-}
    case "${SHELL##*/}" in
        zsh) profile=${ZDOTDIR:-$HOME}/.zshrc ;;
        bash)
            profile=$HOME/.bashrc
            # Terminal on macOS starts a login shell. Respect Bash's search order.
            if [ "$os" = macos ]; then
                profile=$HOME/.bash_profile
                for file in .bash_profile .bash_login .profile; do
                    if [ -e "$HOME/$file" ]; then profile=$HOME/$file; break; fi
                done
            fi ;;
        sh|dash|ksh) profile=$HOME/.profile ;;
        fish)
            profile=${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish
            line='fish_add_path --path "$HOME/.local/bin"'
            hint=$line ;;
    esac
    if [ "$modify_path" = yes ] && [ -n "$profile" ]; then
        if home_directory "${profile%/*}"; then
            if [ "${SHELL##*/}" = fish ]; then mkdir -p "${profile%/*}" || :; fi
            add_to_profile "$profile" "$line" || printf 'Skipped %s. Add the PATH entry manually.\n' "$profile"
        else
            printf 'Skipped linked profile directory or path outside home. Add the PATH entry manually.\n'
        fi
    fi
    printf 'To start in this terminal, run:\n  %s\n  laccolith\n' "$hint"
}

main() {
    set -eu
    umask 077
    export LC_ALL=C
    unset TAR_OPTIONS
    version=${LACCOLITH_VERSION-}
    modify_path=yes
    force=no
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --version)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then die "Missing version"; fi
                version=$2; shift ;;
            --no-modify-path) modify_path=no ;;
            --force) force=yes ;;
            --help|-h) printf '%s\n' 'Usage: sh install.sh [--version vX.Y.Z] [--no-modify-path] [--force]'; return ;;
            *) die "Unknown option $1. See --help." ;;
        esac
        shift
    done
    if [ -n "$version" ]; then
        version=${version#v}
        valid_version "$version" || die "Invalid version. Use v1.2.3 or v1.2.3-rc.1."
    fi
    case "${HOME-}" in /*) ;; *) die 'Set HOME to an absolute path.' ;; esac
    case "$(uname -s)" in
        Linux) os=linux ;;
        Darwin) os=macos ;;
        *) die 'Unsupported OS. Use Linux, macOS or install.ps1 on Windows.' ;;
    esac
    case "$(uname -m)" in
        x86_64|amd64) arch=x86_64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) die 'Unsupported CPU. Expected x86_64 or arm64.' ;;
    esac
    if [ "$os" = macos ] && [ "$(sysctl -in sysctl.proc_translated 2>/dev/null || :)" = 1 ]; then
        arch=arm64
    fi
    target=$os-$arch
    if command -v sha256sum >/dev/null; then hasher=sha256sum
    elif command -v shasum >/dev/null; then hasher=shasum
    else die 'Install sha256sum or shasum to verify downloads.'
    fi

    bin=$HOME/.local/bin
    dest=$bin/laccolith
    receipt=$bin/.laccolith.sha256
    home_directory "$bin" || die "Refusing a linked installation directory under $HOME."
    mkdir -p "$bin"
    work=$(mktemp -d "$bin/.laccolith.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' HUP INT TERM

    releases=https://github.com/AnzoBenjamin/laccolith/releases
    channel=latest/download
    if [ -n "$version" ]; then channel=download/v$version; fi
    download "$releases/$channel/SHA256SUMS" "$work/sums" 65536
    # Require exactly one full checksum record for this platform.
    record=$(awk -v suffix="-$target.tar.gz" '
        substr($2, length($2)-length(suffix)+1) == suffix {
            if (++n != 1 || $0 != $1 "  " $2 || length($1) != 64 || $1 ~ /[^0-9a-f]/) exit 1
            print
        }
        END { if (n != 1) exit 1 }
    ' "$work/sums") || die "Missing, duplicate or malformed checksum for $target."
    asset=${record#*  }
    if [ -z "$version" ]; then
        version=${asset#laccolith-}
        version=${version%"-$target.tar.gz"}
        if ! valid_version "$version" || [ "${version%%-*}" != "$version" ]; then
            die 'Invalid latest stable release.'
        fi
    fi
    prefix=laccolith-$version-$target
    [ "$asset" = "$prefix.tar.gz" ] || die "Expected a checksum for $prefix.tar.gz."
    printf 'Downloading %s\n' "$asset"
    download "$releases/download/v$version/$asset" "$work/package" 268435456
    actual=$(sha256 "$work/package")
    [ "${actual%% *}" = "${record%% *}" ] || die "SHA-256 mismatch for $asset."

    # Stream only the requested member to a new regular file. Never unpack archive paths.
    (ulimit -f 128 && tar -tzf "$work/package") > "$work/list" || die 'Unreadable archive.'
    awk -v p="$prefix/" '
        $0 == p "laccolith" { cli++ }
        $0 == p "README.md" { doc++ }
        $0 == p "BUILD.json" { meta++ }
        END { exit !(NR == 3 && cli == 1 && doc == 1 && meta == 1) }
    ' "$work/list" || die 'Unexpected archive contents.'
    cli=$work/laccolith
    (ulimit -f 262144 && tar -xOzf "$work/package" "$prefix/laccolith") > "$cli" ||
        die 'Cannot extract the executable.'
    if [ ! -s "$cli" ] || [ "$(wc -c < "$cli")" -gt 134217728 ]; then die 'Invalid executable size.'; fi
    chmod 755 "$cli"
    reported=$("$cli" --version) || die 'Cannot run Laccolith. Check OS and runtime library requirements.'
    [ "$reported" = "laccolith $version (sys-abi 6)" ] || die "Unexpected CLI version. Expected $version."

    # Never execute an unrelated existing command to identify it.
    sha256 "$cli" > "$work/receipt"
    if [ -L "$dest" ] || [ -L "$receipt" ] || [ -d "$dest" ] || [ -d "$receipt" ]; then
        die "Move the existing symlink or directory at $dest or $receipt first."
    fi
    if [ -e "$dest" ] && [ "$force" = no ]; then
        [ -f "$dest" ] || die "Unexpected file at $dest."
        sha256 "$dest" > "$work/old"
        cmp -s "$work/old" "$work/receipt" ||
            { [ -f "$receipt" ] && cmp -s "$work/old" "$receipt"; } ||
            die "Refusing to replace an unmanaged or changed $dest. Use --force to replace it."
    fi
    mv -f "$cli" "$dest"
    mv -f "$work/receipt" "$receipt"
    printf 'Installed %s at %s\n' "$reported" "$dest"
    configure_path
}

main "$@"
