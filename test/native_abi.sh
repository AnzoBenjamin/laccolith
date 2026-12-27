#!/bin/sh
# Compile the real OCaml bridge against a deliberately incompatible header.
# All generated files stay in this validation profile's scratch directory.
set -eu
archive=$1
scratch=$2
mkdir "$scratch"
cp sys/laccolith_sys_stubs.c "$scratch/"
sed 's/^#define LACCOLITH_SYS_ABI_VERSION .*/#define LACCOLITH_SYS_ABI_VERSION 0/' \
  sys/laccolith_sys.h > "$scratch/laccolith_sys.h"
cd "$scratch"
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
