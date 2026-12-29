#!/bin/sh
# Type-check against the same interfaces as a downstream caller. A missing
# interface must fail the positive case before any rejection can count.
set -eu
build=$(cd "$1" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
typecheck() {
  ocamlc -color never -error-style short -i -I "$build/host/.laccolith_host.objs/byte" \
    -I "$build/bin/.laccolith_runtime.objs/byte" -I "$build/lib/.laccolith_core.objs/byte" "$1.ml" >/dev/null
}
reject() {
  if typecheck "$1" 2>"$1.err"; then
    echo "Compiler accepted $1" >&2
    exit 1
  fi
  for expected in "$2" "$3"; do
    grep -Fq "$expected" "$1.err" || { cat "$1.err" >&2; exit 1; }
  done
}
cat > positive.ml <<'ML'
open Laccolith_host.Workspace_tools
module Other = Laccolith_core.Types.Make_capability ()
let lease ctx path =
  let r = Result.get_ok (read_file ctx ~rel_path:path ~max_bytes:4096) in
  lease_from_read ctx r.cap
let lines ctx path =
  let r = Result.get_ok (read_lines ctx ~rel_path:path ~max_bytes:4096 ~start_line:1 ~end_line:1) in
  r.cap
let other (cap : Other.whole Other.read_cap) = Other.Host_mint.issue_edit_lease cap
ML
typecheck positive
cat positive.ml - > scoped.ml <<'ML'
let invalid ctx path = lease_from_read ctx (lines ctx path)
ML
reject scoped 'Capability.scoped' 'Capability.whole'
cat positive.ml - > core_scope.ml <<'ML'
let invalid (cap : Other.scoped Other.read_cap) = Other.Host_mint.issue_edit_lease cap
ML
reject core_scope 'Other.scoped' 'Other.whole'
cat positive.ml - > foreign.ml <<'ML'
let invalid ctx (cap : Other.whole Other.read_cap) = lease_from_read ctx cap
ML
reject foreign 'Other.read_cap' 'Capability.read_cap'
cat positive.ml - > mint.ml <<'ML'
let invalid = Capability.Host_mint.issue_read_cap
ML
reject mint 'Unbound module' 'Capability.Host_mint'
echo "Whole-file lease and capability type checks passed"
cat positive.ml - > transaction.ml <<'ML'
let approved ctx digest (review : reviewed transaction) =
  let grant = Result.get_ok (confirm_transaction ctx ~approval_digest:digest review) in
  apply_transaction ctx grant
ML
typecheck transaction
cat transaction.ml - > unapproved.ml <<'ML'
let invalid ctx (review : reviewed transaction) = apply_transaction ctx review
ML
reject unapproved reviewed approved
cat transaction.ml - > repeated.ml <<'ML'
let invalid ctx digest (grant : approved transaction) = confirm_transaction ctx ~approval_digest:digest grant
ML
reject repeated approved reviewed
echo "Reviewed and approved transaction stage checks passed"
cat positive.ml - > raw_batch.ml <<'ML'
let invalid = edit_files_transaction
ML
reject raw_batch 'Unbound value' edit_files_transaction
cat > requests.ml <<'ML'
open Laccolith_host.Tool_dispatch
let observe ctx : dispatch_outcome =
  dispatch Execute_read ctx ~name:"read_file" ~arguments_json:"{}"
let propose ctx timeouts : (proposal,string) result =
  dispatch (Prepare timeouts) ctx ~name:"edit_file" ~arguments_json:"{}"
ML
typecheck requests
cat requests.ml - > mixed.ml <<'ML'
let invalid ctx : (proposal,string) result =
  dispatch Execute_read ctx ~name:"edit_file" ~arguments_json:"{}"
ML
reject mixed dispatch_outcome proposal
echo "Tool request and result type checks passed"
cat > verification.ml <<'ML'
open Verification_job
let permit (requested : Attempt.requested Attempt.t) = Attempt.admit requested
let run (admitted : Attempt.admitted Attempt.t) =
  Attempt.execute ~worker:local ~should_cancel:(fun () -> false) ~on_progress:ignore admitted
ML
typecheck verification
cat verification.ml - > unadmitted_check.ml <<'ML'
let invalid (requested : Attempt.requested Attempt.t) = run requested
ML
reject unadmitted_check requested admitted
cat verification.ml - > early_settlement.ml <<'ML'
let invalid (admitted : Attempt.admitted Attempt.t) result = Attempt.settle admitted result
ML
reject early_settlement admitted executing
cat verification.ml - > repeated_check.ml <<'ML'
let invalid (settled : Attempt.settled Attempt.t) = run settled
ML
reject repeated_check settled admitted
echo "Verification admission, execution and settlement stage checks passed"
