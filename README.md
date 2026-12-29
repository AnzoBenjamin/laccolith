# Laccolith

Laccolith is a local-first, bring-your-own-key coding CLI in development.
It runs as a native OCaml 5 executable with SQLite and libcurl bindings.

## Install

On Linux or macOS, run this in your terminal.

```sh
curl -fsSL https://github.com/AnzoBenjamin/laccolith/releases/latest/download/install.sh | sh
```

On x64 Windows, run this in PowerShell.

```powershell
irm https://github.com/AnzoBenjamin/laccolith/releases/latest/download/install.ps1 | iex
```

Open a new terminal and type `laccolith` to launch the CLI. Run `laccolith init`
to configure a provider. The [installation guide](docs/install.md) covers
manual downloads, checksums, PATH settings, and platform requirements.

[CI and releases](docs/ci-and-releases.md) describes the Linux distributions,
macOS and Windows checks. Open pull requests against `main`. The required **CI gate** checks the development profile. Use
[Actions → Release](https://github.com/AnzoBenjamin/laccolith/actions/workflows/release.yml)
for versioned Linux and macOS archives on x86-64 and ARM64 and a native
Windows x64 ZIP. The default delivery mode builds an Actions bundle.
Drafts and publication require a successful CI run on the selected `main` commit.

## Run the development build

The package requires OCaml 5.5.2 or newer. The qualified local toolchain uses
Dune 3.25.0, Eio 1.7 and Zig 0.17.1. With the
[build dependencies](docs/roadmap/implementation-audit.md#reproduce)
installed, run these commands from the repository root.

```sh
dune build @all
cli="$PWD/_build/default/bin/laccolith.exe"
"$cli" --version
"$cli" doctor
"$cli" provider presets
```

Launching `laccolith init` interactively offers provider preset categories and a
custom endpoint flow for the supported wire dialects. Custom
setup asks for a route name, dialect, base URL, model and credential reference.
Keep raw keys in the referenced environment variables. `provider add` remains the equivalent
non-interactive path. There is no automatic migration of old flat
config files; back up an old file before creating a named registry. Inspect
`"$cli" provider show --effective` before sending prompts. `provider probe`
requests metadata; only `--allow-billable` requests a completion.

Use `/providers` in the TUI to pick a saved provider, or enter `/provider NAME`.
To start on a particular route, run `laccolith --provider NAME`. These choices
leave the saved default and other routes in place. After switching, use
`/models` to select the exact model ID you expect. Check a named route with
`laccolith provider probe NAME`. Add `--allow-billable` to test generation.
The generation probe uses the model timeout, including any
`LACCOLITH_MODEL_TIMEOUT_MS` override. With `auto`, the first listed model
may be unavailable even when other models work. To test one directly, run
`LACCOLITH_MODEL=ID laccolith provider probe NAME --allow-billable`.

For a local HTTP proxy, use a loopback address such as
`http://127.0.0.1:8317/v1` and the exact model ID from the proxy, including
any provider prefix. Run `laccolith doctor provider NAME` to check discovery.
If the connection fails with `curl=7`, check the listener and port. If the
proxy requires a key, set the environment variable and run
`laccolith provider rotate NAME --credential-ref env:PROXY_API_KEY`.
The proxy may accept that key for discovery while an upstream account
lacks quota for generation.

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

The trust snapshot includes root and nested `AGENTS.md` and `CLAUDE.md`.
Explicit attachments and tool paths select applicable ancestor instructions.
If a proposed change first introduces a new scope, the model must see those
instructions before proposing the change again. Policy files must be readable
UTF-8 without NUL bytes and at most 65,536 bytes each. Oversized or unreadable
instructions block loading. Resume explains changes to the instruction set.

### Following a long turn

The conversation keeps a single row for command history. Click it or press
`Ctrl+O` to inspect a read, applied diff, search result or process output.
Use Up/Down to select a command, `j`/`k` or the wheel to scroll, and
Page Up/Page Down to move a page. `Esc` returns to your draft. These controls
also work while waiting for a model. Approval prompts take priority.

### Planning and reviewing work

Press `Ctrl+T` or type `/plan`. The header keeps progress and the current
task in view, with a completed item when space permits. The plan opens on
the current task. Click a task or press Enter to see its reads, edits, runs,
denials and checks. Esc returns to the same task. In either command list,
`/` filters command summaries by name or path. Enter keeps the filter and
Esc clears it. `Ctrl+B` opens the journal and Tab switches sections.

| Plan key | Action |
|---|---|
| `a`, then Enter | Add a task. The composer also accepts `/plan add TITLE` |
| Up/Down or `j`/`k` | Select a task |
| `J` / `K` | Move the task down or up, keeping its results |
| `s` / `p` / `b` | Start, return to pending, or mark blocked |
| `d` / `x` | Mark done or skip remaining work |
| `r` / Shift+A | Enter review mode or accept the plan and leave review |

For a planning pass, run `/plan review`, press Esc and describe the work.
The model can inspect the workspace and propose steps. Review pauses
workspace edits, process execution, local shell escapes, verification and
worktree changes in this session. It survives restart. Accepting a plan
grants no permissions and starts no work. Send a follow-up to continue.
The usual approval prompts still apply.

Trusted tool-capable models can use `update_plan`. Each task keeps its ID
through reordering. One task can be active at a time. Changes to a plan
are locked while the model runs. Skipping a task changes its status and
does not interrupt a running process. Task completion is a progress report.
Only verification receipts support a check result. Without a native plan,
the header can display an assistant Markdown checklist.

`laccolith inspect ID` and the final `replay ID --json` record include the
plan and revision. Plan titles are shared with the same trusted provider
destination as the conversation. A cancelled or rewound turn that updated
the plan leaves it local. Use `/plan clear` to start fresh. This retains
the audit trail, existing results and review mode.

### Retained command output

Resuming opens redacted captures from local host storage. The inspector
shows numbered reads, applied diffs, process streams and exit details,
and recorded checks. A PTY can combine streams. Local `!` results survive
restart under a generic command label to keep shell source out of the
inspector log. Older sessions can show shorter model results. Missing,
damaged and evicted bodies are labeled unavailable. Opening a result
never reruns a tool or sends the capture to a provider.

`laccolith inspect ID --json` includes `command_outputs`. Native omission
counts cover bytes drained beyond the retained prefix. Preview counts cover
additional redacted bytes shortened for the model. A capture error can leave
further loss unknown. The inspector reports whether a referenced redacted
spill is available. A shorter preview never authorizes a whole-file edit.

By default each workspace keeps up to 500 captures and 32 MiB of distinct
encoded bodies. Set `LACCOLITH_HISTORY_ENTRIES` and
`LACCOLITH_HISTORY_BYTES` to nonnegative integers. Either limit at zero
disables retention and prunes existing inspector bodies when the TUI
opens or the next capture is written. This affects all sessions and forks
in that workspace. These limits cover the inspector cache only. Journal
metadata, provider exchanges, process spill artifacts, evidence and undo
images have separate lifetimes. Redaction covers common patterns and may
miss secrets. Pruning is logical deletion, without secure erasure.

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
Bedrock ConverseStream and supervised CLI bridges. Vertex binds the project
and location in the route. Native LM Studio and bridges require explicit
route configuration.

Native LM Studio uses REST v1 with a single text input and `store=false`.
The native route refuses history and client tool calls. Select a separate
compatibility route explicitly if those features are needed. A supervised
bridge uses a `cli:///absolute/path` endpoint and `--credential-ref none`.
Its ordinary probe checks the executable without launching it. Only a
generation probe with an explicit model and `--allow-billable` starts it.

The `bedrock_converse` dialect uses the regional Bedrock Runtime endpoint
and an explicit model ID. The credential reference supplies the access key
ID. Set `AWS_SECRET_ACCESS_KEY` and, when needed, `AWS_SESSION_TOKEN`.
[Bedrock generation](docs/roadmap/provider-and-setup-plan.md#bedrock-streaming-contract)
uses signed requests and checked binary event frames. Catalog discovery is
unavailable for this route. Local fixtures cover text and client tool calls.
Live AWS behavior remains unqualified.

Use `laccolith provider models [NAME]` to inspect a saved route without changing
the default. In the TUI, `/models` opens the picker and `/model ID` switches
models. The TUI shows `ctx` for a combined window or `input` for a separate
input limit. A `~` marks an estimate and `?` means unknown.

When a catalog lists IDs without context or input limits, Laccolith checks
a bundled [models.dev](https://github.com/anomalyco/models.dev) snapshot.
The lookup runs offline. An estimate may differ from a gateway's actual limit.
It can guide local context budgeting. Only provider-reported output limits
and tool support affect request parameters and tool availability. Prices and
modalities come only from the route.

Headless `turn_started` JSON separates `context_window_tokens`, `max_input_tokens`,
`max_output_tokens` and `input_budget_tokens`. When `metadata_status` is
`estimated`, the context and any missing output limit use reference values.
`limits_unknown` means no usable context or input limit was found. Missing
values are `null`. The `tool_calling` field combines adapter restrictions and
reported capabilities. Unknown support stays `null`.

Laccolith reserves output space only in a combined window, then keeps 10%
headroom on the tighter known input bound. It estimates tokens from the
serialized body, including instructions, schemas, history, attachments, tool
exchanges and request fields. Compaction removes whole prior turns. An
oversized current turn is refused before generation. With no known input
bound, only the local 8 MiB request cap applies. A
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

While waiting for a model, press `Esc` in the conversation or `Ctrl+C` anywhere in the TUI, even before
the first response arrives. Send another prompt immediately or use `/models`
to switch models. In headless mode, `Ctrl+C` during a model request exits
with code 5. Resume with `laccolith resume ID`. A local cancellation leaves
remote completion and billing unknown. Laccolith keeps the turn in local
history, excludes it from future requests and never retries it automatically.
Earlier completed turns remain available within the same disclosure scope.
Already executed tools and edits stay in effect.

In the TUI, `Esc` or `Ctrl+C` also cancels a slow model lookup, verification,
or a running approved command. Headless `Ctrl+C` can stop an approved
command. Laccolith waits for process cleanup and records the outcome.
A cancelled command may have changed files. It ends the current agent turn
without sending a continuation. Unconfirmed cleanup requires inspection.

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
separately, so another process can see intermediate states. Rollback is
conditional on the installed images still matching. Undo of a created file
checks both content and installed permissions and refuses an older receipt
without mode proof.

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

Safe text arrives incrementally. A `text_buffered` event explains a delay for
redaction or stream validation. The terminal event reports the CLI exit code.
For verification, `cli_exit_code` is separate from the program's `exit_code`.
Exit 0 indicates success, 1 a runtime or invocation failure, 2 invalid or
missing configuration, 3 required approval, 4 an unsatisfied check, 5 local
cancellation and 6 uncertain effects, contested ownership or unavailable storage.

A persistent session requires SQLite WAL, FULL synchronization and foreign
key enforcement. When initialization or a journal write cannot be confirmed,
the CLI reports `storage_unavailable` in JSON mode and exits with code 6.
An admission failure prevents launch. If a settlement failed, inspect the
session before taking further action because the command may already have run.

Use `sessions`, `inspect ID` and `replay ID --json` to examine prior work.
The list shows durable phase and current ownership separately. Verification
sessions use their first receipt ID as the standalone session ID.
When a file change is visible but a directory sync fails, the operation
stays pending. Avoid repeating it. Recovery checks the affected paths and
syncs their directories before settlement. An interrupted creation can stay
unresolved even if the contents match, because another writer could have
created the file.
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

`verify --json` runs the built-in Dune test profile with read-only source,
a checked runtime image and private scratch space on qualified Linux hosts.
It reports unavailable if the boundary or required runtime is missing. Use
`--profile build`, `compile`, `format` or `lint` for the corresponding Dune
target. Test coverage counts completed Dune actions. Empty, unsupported and
partial selections cannot establish a pass. For example, a test depending
on another alias reports unknown coverage. For arbitrary commands, `--sandbox`
requires a platform backend that passes the local probes. The result stays
at the observation level. Use `doctor` to see the backend or the reason it
failed. On Linux, the launch report distinguishes a missing interpreter from
an executed program returning 126 or 127.

For comparisons, declare the eligible implementation files that may differ
with `verify compare BASE CAND --json --implementation src/main.ml --profile test`.
Changed checkers or undeclared inputs can make a comparison inconclusive.
In an isolated TUI worktree, use `/verify --implementation src/main.ml`.
Repeat `--implementation` for additional eligible files. Without a declaration
all input bytes remain in scope. Both sides retain separate receipts. A
candidate that never started is shown as `not_run`.

## Repository map

- `lib/` contains the pure run state machine, policy and evidence reducers.
- `host/` checks capabilities, approvals and the results of filesystem changes.
- `index/` extracts qualified OCaml declarations and physical line ranges.
  `outline` reports its producer and compiler version. Unsupported languages
  and failed parses use a labelled partial fallback.
- `sys/` contains the Zig and C native boundary.
- `scripts/validate.sh` runs development checks locally. Pass a directory and `release` or `both` for other profiles.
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
- [Orchestration contract](docs/architecture/orchestration.md), including target/current scope and acceptance scenarios
- [Production workplan](docs/roadmap/production-workplan.md)
- [Phase 6 remediation and qualification](docs/roadmap/phase-6-remediation.md)
- [Provider and setup plan](docs/roadmap/provider-and-setup-plan.md)
- [Feature set review](docs/research/feature-set-review.md)
- [UI and UX review](docs/research/ui-ux-review.md)

## Current status

Implementation has reached Phase 6. The Milestone 1 and 2 gates remain open.
See the [implementation audit](docs/roadmap/implementation-audit.md) for
tested behavior, limitations and reproduction steps.
