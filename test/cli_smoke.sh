#!/bin/sh
set -eu
case $1 in
  /*) cli=$1 ;;
  *) cli="$(pwd)/$1" ;;
esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/workspace"
cd "$tmp/workspace"
run() {
  env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp" XDG_CONFIG_HOME="$tmp/config" "$cli" "$@"
}
expect_status() {
  expected=$1
  shift
  code=0
  run "$@" >out 2>&1 || code=$?
  if [ "$code" -ne "$expected" ]; then
    cat out >&2
    exit 1
  fi
}

# Bare interactive invocation is covered with a PTY in session_fixture.py.
# A redirected command must remain a diagnostic and never open a session.
run </dev/null | grep 'workspace trust: not granted' >/dev/null
run --help | grep 'Open the interactive terminal' >/dev/null
expect_status 2 init
expect_status 2 init --provider ollama --provider openai
expect_status 2 provider add ambiguous
expect_status 2 provider add ambiguous --base-url http://localhost:8080/v1 --base-url https://example.org/v1 --credential-ref none
test -z "$(run provider list)"
run init --provider ollama >/dev/null
test "$(run provider list)" = ollama
run provider presets | grep 'Implemented dialects:.*vertex_gemini.*lmstudio_native.*bedrock_converse.*supervised_cli' >/dev/null
run provider presets | grep 'Shared dialect profiles: Azure OpenAI, OpenRouter, Anthropic compatibility' >/dev/null
run doctor provider ollama | grep 'Local configuration ready' >/dev/null
run doctor | grep 'workspace trust: not granted (tools and project instructions withheld)' >/dev/null
run doctor | grep 'model 300000 ms · command 600000 ms' >/dev/null
run --command-timeout-ms 1 doctor --model-timeout-ms 2147483647 | grep 'model 2147483647 ms · command 1 ms' >/dev/null
for flag in --model-timeout-ms --command-timeout-ms; do
  for invalid in '' 0 -1 0x10 1_000 10s 1.5 ' 11' 2147483648 18446744073709551617; do
    expect_status 2 doctor "$flag" "$invalid"
    grep -q 'whole number of milliseconds' out
  done
  expect_status 2 doctor "$flag"
  expect_status 2 doctor "$flag" 100 "$flag" 100
done
run provider capabilities ollama | grep 'requires_auth=false' >/dev/null
expect_status 2 provider remove
expect_status 2 provider remove missing
expect_status 2 provider remove --bad-flag
test "$(run provider list)" = ollama
run provider rotate ollama --credential-ref env:TEST_ONLY_TOKEN >/dev/null
run provider show --effective ollama >out
grep -q 'credential=env configured=false' out
if grep -q TEST_ONLY_TOKEN out; then exit 1; fi
expect_status 2 doctor provider ollama
expect_status 2 -p ping --json
grep -q '"exit_code":2' out
run provider remove ollama >/dev/null
test -z "$(run provider list)"
# Removing the last selected destination must not select another provider
# simply because the shell happens to contain an API key.
test -z "$(env -i HOME="$tmp" XDG_CONFIG_HOME="$tmp/config" OPENAI_API_KEY=fixture "$cli" provider list)"
expect_status 2 provider add custom --base-url http://localhost:8080/v1 --model --credential-ref
expect_status 2 provider add custom --base-url http://localhost:8080/v1
test -z "$(run provider list)"
run init --provider ollama --output .laccolith-user.toml >/dev/null
test -z "$(env -i PATH="$PATH" XDG_CONFIG_HOME=. "$cli" provider list)"
run verify --json true | grep '"achieved_level":"observed"' >/dev/null
# A verification command owns its whole argv, including option-shaped data.
run verify --json sh -c 'test "$1" = --command-timeout-ms && test "$2" = 0' sh --command-timeout-ms 0 >/dev/null
expect_status 4 verify --json nonexistent_laccolith_engine
grep -q '"status":"unavailable"' out
receipt=$(run verify --json true | sed -n 's/.*"receipt_id":"\([^"]*\)".*/\1/p')
test -n "$receipt"
run replay "$receipt" --json >out
grep -q verification_receipt.v2 out
grep -q verification_execution.v1 out
expect_status 4 verify --json sh -c 'echo staged > stage-only'
test ! -e stage-only
grep -q '"status":"stale"' out
touch source-sentinel
echo private >"$tmp/private"
code=0
run verify --json --sandbox sh -c 'test ! -r "$1" && test -f source-sentinel' sh "$tmp/private" >out || code=$?
if grep -q '"status":"unavailable"' out; then
  test "$code" = 4
  echo 'platform sandbox unavailable, refusal passed'
else
  test "$code" = 0 || { cat out; exit 1; }
  grep -q '"status":"satisfied"' out
  echo 'platform sandbox denied external read'
fi
mkdir base candidate
printf 'fail\n' > base/main.ml
printf 'pass\n' > candidate/main.ml
for dir in base candidate; do
  printf 'grep -qx pass main.ml\n' > "$dir/check.sh"
done
expect_status 4 verify compare base candidate --json sh check.sh
grep -q 'inconclusive:scope_mismatch' out
run verify compare base candidate --json --implementation main.ml sh check.sh >out
grep -q '"verdict":"improved"' out
printf 'exit 0\n' >candidate/check.sh
expect_status 4 verify compare base candidate --json --implementation main.ml --implementation check.sh sh check.sh
grep -q '"same_scope":false' out
expect_status 2 verify compare base candidate --implementation ../bad sh check.sh
echo "laccolith CLI smoke checks passed"
