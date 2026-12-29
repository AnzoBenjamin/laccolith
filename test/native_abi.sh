#!/bin/sh
# Compile the real OCaml bridge against a deliberately incompatible header.
# All generated files stay in this validation profile's scratch directory.
set -eu
archive=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
if [ "$#" -eq 2 ]; then
  scratch=$2
  mkdir "$scratch"
else
  scratch=$(mktemp -d)
  trap 'rm -rf "$scratch"' EXIT
fi
if [ "$(uname -s)" = Linux ]; then
  cc -std=c11 -Wall -Wextra -Werror -Isys test/native_faults.c "$archive" \
    -Wl,--wrap=read,--wrap=kill,--wrap=waitpid,--wrap=fork,--wrap=malloc,--wrap=realloc,--wrap=clock_gettime \
    -o "$scratch/native_faults"
  (cd "$scratch" && ./native_faults)
fi
cp sys/laccolith_sys_stubs.c sys/laccolith_sys.zig \
  "$(dirname "$archive")/laccolith_abi.zig" "$scratch/"
sed 's/^#define LACCOLITH_SYS_ABI_VERSION .*/#define LACCOLITH_SYS_ABI_VERSION 0/' \
  sys/laccolith_sys.h > "$scratch/laccolith_sys.h"
cd "$scratch"
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" ZIG_LOCAL_CACHE_DIR="$PWD/.zig-cache"
cat > incompatible.ml <<'ML'
external version : unit -> int = "caml_laccolith_sys_abi_version"
external capabilities : unit -> int * bool * bool * bool * bool * int * int =
  "caml_laccolith_sys_capabilities"

let refused expected f =
  match f () with
  | exception Failure message when message = expected -> print_endline message
  | _ -> failwith ("bridge did not reject " ^ expected)

let () =
  refused "laccolith-sys ABI mismatch" version;
  refused "laccolith-sys capability ABI mismatch" capabilities
ML
ocamlopt -c laccolith_sys_stubs.c
ocamlopt -o incompatible.exe incompatible.ml laccolith_sys_stubs.o "$archive" -cclib -lsqlite3 -cclib -lcurl
./incompatible.exe

zig test laccolith_sys.zig -lc
reject_abi() {
  if zig build-lib -fno-emit-bin -lc "$1.zig" >"$1.log" 2>&1; then
    echo "ABI check accepted $1" >&2
    exit 1
  fi
  grep -F "laccolith-sys ABI $2 mismatch:" "$1.log" || { cat "$1.log"; exit 1; }
}
# Keep size, alignment and version intact while breaking the contract.
sed 's/^    term_cols: u32,/    term_rows: u32,/; t
     s/^    term_rows: u32,/    term_cols: u32,/' laccolith_sys.zig > swapped.zig
reject_abi swapped field
sed 's/^    durability_uncertain = 10,/    durability_uncertain = 11,/' laccolith_sys.zig > renumbered.zig
reject_abi renumbered error
sed 's/^    timeout_ms: u32,/    timeout_ms: i32,/' laccolith_sys.zig > signature.zig
reject_abi signature signature
sed 's/^    missing = 4,/    missing = 7,/;s/exec_failed = 3, missing = 4/exec_failed = 3, missing = 7/' laccolith_sys.zig > launch.zig
reject_abi launch launch
# Change the translated callback alone. Its pointer size stays the same.
sed '/^pub const laccolith_sys_cancel_fn =/s/c_int;/u32;/' laccolith_abi.zig > changed_callback.zig
sed 's/"laccolith_abi.zig"/"changed_callback.zig"/' laccolith_sys.zig > callback.zig
reject_abi callback callback
# Changing the pointee type doesn't move the field or change its size.
sed '/^    stdout_buf:/s/\[\*c\]u8/[*c]u32/' laccolith_abi.zig > changed_buffer.zig
sed 's/"laccolith_abi.zig"/"changed_buffer.zig"/' laccolith_sys.zig > buffer.zig
reject_abi buffer field
