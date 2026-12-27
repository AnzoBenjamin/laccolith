# Laccolith

Laccolith is a local-first, BYOK coding CLI in development. Dune builds
one native OCaml 5 executable with a Zig static library and system SQLite
and libcurl bindings. This is a development build, not a packaged release.

## Run the development build

With the [build dependencies](docs/roadmap/implementation-audit.md#reproduce)
installed, run these commands from the repository root:

```sh
dune build @all
cli="$PWD/_build/default/bin/laccolith.exe"
"$cli" --version
"$cli" doctor
"$cli" provider presets
```

Launching `laccolith init` interactively offers provider preset categories and a
custom endpoint flow for any of the four implemented wire dialects. Custom
setup asks for a route name, dialect, base URL, model and credential reference;
it never asks for a raw provider key. `provider add` remains the equivalent
non-interactive path. There is no automatic migration of old flat
config files; back up an old file before creating a named registry. Inspect
`"$cli" provider show --effective` before sending prompts. `provider probe`
requests metadata; only `--allow-billable` requests a completion.

Launching Laccolith in a new workspace trusts its current policy by default.
Run it only in workspaces you intend to share with the selected provider:
trust enables model-initiated reads, project instructions, and explicit `@file`
attachments. Writes and commands still require approval. In the TUI, use
`/untrust` to disable workspace tools and `/trust` to review and restore access.
The equivalent CLI commands are `trust revoke`, `trust inspect`, and
`trust grant DIGEST`. A revocation persists across restarts, and changing the
pinned policy requires a new grant. Historical context is
scoped to the same workspace, trust epoch, route, endpoint, model and resolved
credential fingerprint. Common credential patterns are redacted before output
and persistence as defense in depth; redaction never authorizes disclosure.

The TUI also measures display cells for wide Unicode, combining marks and
common emoji clusters, with narrow terminal fallbacks. Use the reviewed
headless resume form `laccolith resume ID -p PROMPT --json --review` to answer
`approve DIGEST`, `always DIGEST`, `deny REASON`, or `cancel` on stdin.

An explicit cache diagnostic is available for a Chat Completions route:
`laccolith provider cache-probe ROUTE --model MODEL --allow-billable --json`.
It sends a bounded synthetic prefix and reports a cache hit only when the
provider returns cached input-token usage. The loopback fixture exercises this
path; it does not establish live-provider cache behavior.

Eight route-specific dialect paths are implemented for OpenAI Responses, OpenAI
Chat Completions, Anthropic Messages, Gemini, Vertex Gemini, native LM Studio,
Bedrock Converse and supervised CLI bridges.
Chat Completions, Anthropic Messages, Gemini, Vertex Gemini, native LM Studio,
Bedrock Converse and supervised CLI bridges. Bedrock credentials use explicit
AWS environment references; Vertex binds project and location in the route;
native LM Studio and bridges require explicit route configuration. Generic
OpenAI compatibility remains separate from the native adapters.

Use `"$cli" provider models` to see provider-reported limits, tool support,
modalities and pricing. `/models` opens the picker; `/model ID` switches
models. The TUI shows `ctx` for a combined window or `input` for a separate
input limit. Unknown counts display as `?`. Headless `turn_started` JSON
separates `context_window_tokens`, `max_input_tokens`, `max_output_tokens`
and the estimated `input_budget_tokens`. Missing limits are `null`.

Laccolith reserves output space only in a combined window, then keeps 10%
headroom on the tighter known input bound. It estimates tokens from bytes,
compacts whole prior turns, and refuses an oversized current turn rather than
truncating it. With no known input bound, only the local 8 MiB request cap applies. A
reported output maximum is sent using the selected dialect’s request field;
Anthropic retains a default cap of 4,096, reduced by a lower reported maximum
or half the combined window. Catalog prices are not measured costs.

## Long turns, timeouts and cancellation

An agent turn can make as many model calls as it needs. There is no fixed
step count or total turn deadline. Each request can incur provider charges.
Context limits, the local request size cap and tool approvals still apply.

| Operation | Default | CLI flag | Environment variable |
|---|---|---|---|
| Each model request, including streaming or a supervised provider | 5 minutes | `--model-timeout-ms` | `LACCOLITH_MODEL_TIMEOUT_MS` |
| Each shell command, including pipe, PTY and `!cmd` | 10 minutes | `--command-timeout-ms` | `LACCOLITH_COMMAND_TIMEOUT_MS` |

Use whole milliseconds from 1 through 2147483647. Flags override the
environment for that invocation. Use them with `tui`, `-p`, `resume` or `reexecute`.
Run `doctor` to check the effective values. Discovery, diagnostics and
verification have separate deadlines.

```sh
export LACCOLITH_MODEL_TIMEOUT_MS=900000
export LACCOLITH_COMMAND_TIMEOUT_MS=1800000
laccolith doctor
laccolith tui --model-timeout-ms 600000
laccolith -p 'Review the build logs' --json --command-timeout-ms 120000
```

While waiting for a model, press `Esc` or `Ctrl+C` in the TUI, even before
the first response arrives. Send another prompt immediately or use `/models`
to switch models. In headless mode, `Ctrl+C` during a model request exits
with code 5. Resume with `laccolith resume ID`. A local cancellation leaves
remote completion and billing unknown. Laccolith keeps the turn in local
history, excludes it from future requests and never retries it automatically.
Earlier completed turns remain available within the same disclosure scope.
Already executed tools and edits stay in effect.

## Review actions

Start `"$cli" tui`. On a proposal, press `d` to page through the change,
`Esc` to return, `y` to allow once, `n` to deny with feedback, or `Esc` at
the decision to cancel. **`a` Always** appears only for eligible operations:

- Repeat the exact parsed command with the same arguments, executable and
  pipe/PTY mode. Build and test commands may run changing project code.
- After creating or editing a file, allow further edits on that path while
  its contents match the last successful result. This is not approval for a
  directory, a deletion or a move.

Use `/revoke` to clear all rules. They last at most one hour in the live
session, never survive restart, and clear on a trust, workspace or model
switch. Shell syntax, publication and discard always require separate review.

Multi-file edits require a fresh approval. The basis and result digests cover
every file in order, including its path, contents and permissions. If one file
changes before admission, the entire proposal expires. Each file installs
separately, so another process can see intermediate states.

`/undo` compensates the latest eligible file change; `/rewind` removes a
conversation turn, not files or audit history. `/fork` branches history.
`/worktree` starts an independently trusted checkout from Git HEAD. `/publish`
reviews the patch and retains the checkout after applying it; `/discard`
reviews its removal. Use `/verify` for the default Dune profile. `!cmd` is a
direct user command, not sandboxed model execution.

## Headless and recovery

`"$cli" -p 'prompt' --json` emits NDJSON and stops with exit 3 if approval is
needed. Add `--review` to read decisions from stdin: `approve DIGEST`,
`always DIGEST` (only with a non-null `always_scope`), `deny REASON` or
`cancel`. `-p -` instead reserves stdin for the prompt. Review rules do not
carry into another CLI invocation.

Use `sessions`, `inspect ID` and `replay ID --json` to examine prior work.
`recover ID --confirm --json` reconciles known edits and durable publications.
Uncertain commands and provider attempts have no inferred result; continuation
stays blocked until inspection and `resolve ID OP --acknowledge-unknown --json`.
That records an unknown outcome and never retries it. Incomplete recovery
records have no acknowledgement path. `resume ID` takes exclusive ownership
and refuses any remaining pending effect. `reexecute ID --confirm --json` makes
a new request from the last retained prompt, not a replay of recorded results.
Prior context is withheld when trust, destination or credential scope changed.

If a previous version left a session blocked after cancellation, or a model
request timed out or disconnected, close the active session and run
`laccolith inspect ID`. For a pending provider operation marked
`"resolvable":true`, use its `operation_id` as `OP` below if you accept that
the provider may have processed the request. This resets provider context.

```sh
laccolith resolve ID OP --acknowledge-unknown --json
laccolith resume ID
```

`verify --json` runs the built-in Dune test profile with read-only source
and private scratch space on qualified Linux hosts. It reports unavailable
when that boundary is missing. For arbitrary commands, `--sandbox` requires
a platform backend that passes the local probes. The result stays at the
observation level. Use `doctor` to see the backend or the reason it failed.
For comparisons, declare the eligible implementation files that may differ:
`verify compare BASE CAND --json --implementation src/main.ml --profile test`.
Changed checkers or undeclared inputs can make a comparison inconclusive.

## Repository map

- `lib/` contains the pure run state machine, policy and evidence reducers.
- `bin/` contains the TUI, headless and setup command entry points.
- `docs/product-vision.md` describes the product, multi-step loop, and UX.
- `docs/architecture/` describes the OCaml 5 + Zig host, pure state machine,
  capabilities, storage, and Architecture Decision Records (ADRs).
- `docs/research/` records research on OCaml, existing coding CLIs, provider
  protocols, feature suitability, and the provisional product name.
- `docs/roadmap/` contains the dogfood-first implementation plan and gates.
- `AGENTS.md` contains repository-level working rules for agents.

Key starting points:
- [Architecture overview](docs/architecture/overview.md) and [Decisions](docs/architecture/decisions.md)
- [Production workplan](docs/roadmap/production-workplan.md)
- [Provider and setup plan](docs/roadmap/provider-and-setup-plan.md)
- [Feature set review](docs/research/feature-set-review.md)
- [UI and UX review](docs/research/ui-ux-review.md)

## Current status

Implementation has reached Phase 6. The Milestone 1 and 2 gates remain open.
See the [implementation audit](docs/roadmap/implementation-audit.md) for
tested behavior, limitations and reproduction steps.
