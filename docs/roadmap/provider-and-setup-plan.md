# Provider and setup workplan

This workstream makes BYOK understandable, safe to configure, and honest about
provider differences. It assumes direct local calls from the executable to a
selected route. No Laccolith service receives prompts or keys.

## Route registry

Implement a versioned provider registry. Each route entry contains:

- provider and endpoint identity, canonical base URL, API version, and model ID
- request dialect and stream decoder
- authentication kind, credential reference, and project or workspace scope
- state model, retention mode, and replay policy
- model discovery method and observed catalog digest
- declared, observed, effective, and unavailable capabilities
- context, output, request-size, rate, concurrency, and tool-call limits
- retry, timeout, cancellation, idempotency, and failover policy
- usage, pricing, and cost-estimate policy
- redaction and raw-payload retention policy

The production route set includes OpenAI Responses, OpenAI Chat Completions,
Anthropic Messages, explicitly selected Anthropic OpenAI compatibility,
Google Gemini native, AWS Bedrock, Google Vertex AI, Azure OpenAI,
OpenRouter Responses, qualified local OpenAI-compatible endpoints, LM Studio
native, and documented CLI bridges. Each route has its own encoder, stream
state machine, retention policy, prompt-cache and token-count adapter,
capability report, and failure fixtures. The roadmap qualifies the routes in
dependency order (starting with native OpenAI Responses and Anthropic Messages
in Milestone 1), while all remain part of the product contract.

## Reasoning effort

Planned for [Milestone 2](production-workplan.md#before-phase-7). Keep the
provider default when the user has made no selection. Existing registries
must keep working without an effort field.

| Planned control | Behavior |
|---|---|
| `/effort` | Open a picker for the active route and exact model. Show the current value, supported levels and unavailable capabilities. |
| `/effort high` | Change the active session's effort for subsequent requests when supported. |
| `--effort high` | Override the initial effort for one interactive, headless or resumed invocation. |
| `reasoning_effort` | Save a preference in trusted user configuration for a specific route and model. Offer an explicit save action in the picker. |
| `/effort default` | Return to the provider default for the session and omit the wire override. |

Resolve the concrete model before applying preferences. At startup prefer
the CLI override, then the saved route/model preference, then the provider
default. A session change takes effect at the next request boundary. Recheck
capabilities on provider or model changes and resume. Keep overrides scoped
to their original route and model. Show the effective selection in the HUD,
model picker, redacted effective configuration and headless turn metadata.

Use typed adapter mappings for each qualified dialect. Test Responses
`reasoning.effort` and Chat Completions `reasoning_effort` independently,
including through a loopback gateway. Qualify native thinking levels or
budgets separately. An alias or model name alone cannot establish support.
Reject unsupported explicit values before dispatch. When support is unknown,
show that limitation and leave the default available. Never silently downgrade,
change routes or retry a rejected setting. Distinguish the requested setting
from any provider-confirmed behavior.

Record the selected effort with the attempt, account for applicable token
budgets and check continuation requirements. Test that no private reasoning
text enters the HUD, session directory or diagnostics. Cover missing metadata,
unsupported values, a provider rejection and recovery after interruption.

## Manual model limits

Planned for [P0 before Phase 7](production-workplan.md#before-phase-7)
alongside reasoning effort. Follow [ADR-048](../architecture/decisions.md#adr-048--resolve-model-limits-per-route).
AgentRouter can list `agentrouter/gpt-6.3-astra` without token limits.
The bundled entry for `gpt-6.3-astra` alone does not identify that deployment.

### Controls and persistence

- [ ] Add `/model config` for the active route and exact model. Edit the
  context window, max output, working context, auto-compaction percentage
  and [reasoning effort](#reasoning-effort). Preview changes before applying
  them to the session or explicitly saving them. Reset to defaults removes
  selected overrides for this model and shows the fallback values.
- [ ] Accept `--context-window 1000000`, `--max-output-tokens 128000` and
  `--context-budget 200000` for one interactive, headless or resumed invocation.
  Recompute limits on resume and on each route or model change.
- [ ] Extend the versioned trusted registry with optional per-model settings.
  Load v1 unchanged and upgrade only on explicit save. Reject duplicate IDs
  within a route. Preserve other models and routes through edits and resets.

Proposed TOML for a future registry version. These example values are user
preferences. They do not verify AgentRouter's limits or effort support.
The current v1 parser does not accept the nested model table.

```toml
[[routes]]
name = "agentrouter"
dialect = "openai_responses"
base_url = "http://127.0.0.1:8317/v1"
model = "agentrouter/gpt-6.3-astra"
credential_ref = "env:CLIPROXY_API_KEY"
tls_verify = true

[[routes.models]]
id = "agentrouter/gpt-6.3-astra"
context_window = 1000000
max_output_tokens = 128000
context_budget = 200000
auto_compact_percent = 85
reasoning_effort = "high"
```

### Resolution and budgeting

1. Resolve `auto` first. For each model limit prefer a session or CLI
   override, then a saved route/model value, provider metadata, an exact
   bundled reference or explicit alias, then unknown. Session edits apply
   at the next request boundary. Never strip prefixes or change the wire ID.
   Reject nonpositive counts, impossible output reservations, percentages
   outside 1–100 and overrides above known hard provider limits.
2. Reserve output once from a combined window. Take the tighter of the
   remaining space and any independent input ceiling. Apply the existing
   10% headroom once, then cap the result at `context_budget` when set.
   A local budget can stand alone when model limits are unknown. Preserve
   the encoded body cap and refuse overflow of mandatory protocol groups.
3. Trigger automatic compaction at `auto_compact_percent` of that effective
   prompt budget. With the example settings and no tighter input limit,
   the working budget is 200,000 tokens and compaction starts at 170,000.
   If no budget is known, mark percentage-based compaction unavailable.
4. Keep context, local budgets and compaction settings off the wire.
   Encode an explicit output cap only through a qualified adapter. Report
   unsupported requests before dispatch. Preserve each dialect's existing
   defaults when no override is set. Never send a bundled estimate as a
   requested output cap.
5. Show configured, reported, estimated or unknown sources per limit in the
   picker, HUD, `/context`, redacted effective configuration and headless
   metadata. Distinguish a configured window from actual usage and show
   which constraint determines the working budget.

### Acceptance cases

- [ ] Replay a sparse AgentRouter catalog. Save and reload the example
  limits, verify the unchanged wire ID on initial and continuation requests,
  and test compaction at 169,999 and 170,000 estimated prompt tokens.
- [ ] Plant a lower provider ceiling and an invalid output reservation.
  Reject conflicts before dispatch. Verify a one-run override expires and
  cannot affect the bare model ID or the same ID on another route.
- [ ] Remove catalog access. An explicitly selected model retains its
  configured limits while discovery stays unavailable. Reset the overrides
  and verify `?` for unresolved limits and usage. Never invent an `auto`
  selection when discovery fails.

## Provider management and handoff

These [P1 additions](production-workplan.md#alongside-phase-7) are planned
alongside Phase 7. Existing probe, disclosure and credential rules apply.

- [ ] **Compatibility profiles.** Persist capabilities per route, endpoint,
  model, adapter version and credential scope. Distinguish declared, observed,
  estimated, unsupported, unknown and untested values. Cover streaming, tool
  calls, parallel calls, reasoning effort, images, caching, structured output,
  context limits and usage. Use one effective profile in the picker and
  request builder. Invalidate stale observations on configuration changes.
- [ ] **Editing.** Add `laccolith provider edit NAME` and
  `laccolith provider set-model NAME MODEL`. Support interactive route and
  endpoint edits, saving the active model, aliases, favorites, recent models,
  and route timeouts. Preserve [manual model limits](#manual-model-limits).
  Label user overrides. Restrict custom headers to trusted user
  configuration, reference secrets indirectly and prevent conflicts with
  adapter authentication. Apply the same validators and atomic saves as setup.
- [ ] **Testing and health.** Add `laccolith provider test NAME` using the
  existing probe path and `laccolith provider status` using local observations.
  Require explicit billable consent for generation. Show the measurement
  window, catalog and generation status, tool support, time to first token,
  generation speed, failure counts and last sanitized error. Distinguish
  connection, first-token, stream inactivity and total request timeouts,
  request encoding errors, provider refusals, decoder failures and quota.
  Display unavailable measurements honestly.
- [ ] **Context handoff.** Start clean by default when the provider or model
  changes. Offer a reviewed task summary, selected turns or eligible history.
  Preview the exact destination and shareable content before confirmation.
  Follow [ADR-047](../architecture/decisions.md#adr-047--review-context-handoffs).
  Make the new context boundary visible in the conversation.
- [ ] **Acceptance.** Edit and reopen a route, compare two models on one
  endpoint, expire a capability observation and simulate a silent stream.
  Test missing metadata, conflicting headers and unavailable credentials.
  Switch between two fixture endpoints and verify the exact approved payload.
  Cancellation, stale previews and destination changes must send no history.

## Route qualification matrix

Use the [protocol research](../research/provider-protocols.md) to design
fixtures and record the API version and selected dialect in each fixture.
These are test requirements. Current support is tracked in the
[implementation audit](implementation-audit.md#provider-fixture-coverage).

| Route | Distinguishing round trip | Planted failure |
|---|---|---|
| OpenAI Responses | Carry typed items, call IDs, outputs and required reasoning across two stateless requests | Missing function name, mismatched ID or incomplete terminal item |
| Anthropic Messages | Reassemble indexed tool blocks, preserve signatures and send all results in one user message | Missing block stop, invalid partial JSON or error after text |
| Chat Completions | Correlate interleaved tool deltas by choice and call index, then submit grouped assistant calls and matching results | Duplicate ID or finish before all arguments arrive |
| Anthropic compatibility | Show feature losses before dispatch and validate arguments locally | Request a required native-only feature and check refusal before sending |
| Gemini | Preserve ordered parts, function responses, usage and thought signatures where required | Malformed part, blocked candidate or missing completion |
| Bedrock | Sign a ConverseStream request and replay indexed tool calls and correlated results | Corrupt checksum, missing credentials or partial exception stream |
| Vertex AI | Bind project, location and model to the selected credential identity | Wrong project, token expiry or unavailable endpoint |
| Azure OpenAI | Resolve resource, deployment, API version and authentication mode explicitly | Unknown deployment or accidental header selection by URL substring |
| OpenRouter Responses | Replay full local history, omit unsupported state fields and report router and upstream identities separately | Unapproved upstream or unsupported retention requirement |
| LM Studio native | Resolve an LLM key and check one stateless text stream through `chat.end` | Native API absent, history requested, server tool event or unexpected response ID |
| vLLM and Ollama | Run separate fixtures per server build, model, tool template and selected dialect | Missing usage or tool support, invalid template or unavailable local service |
| Supervised CLI bridges | Pin executable and protocol versions, bound the environment, parse structured output and reap descendants | Changed executable, malformed output, interactive login prompt or hung child |

The route registry supports eight explicit wire/transport paths. Azure OpenAI,
OpenRouter, Anthropic compatibility and local OpenAI-compatible services use
the applicable generic dialect and have narrower route-specific coverage.
Bedrock ConverseStream, Vertex Gemini, LM Studio and supervised CLI bridges
have deterministic local fixtures. The [A12 and A13 regressions](phase-6-remediation.md#high-priority-findings)
check the LM Studio REST v1 catalog and event lifecycle, transport selection
and HTTP media types. Native LM Studio sends one text input with `store=false`.
It rejects history and client tools before dispatch. Qualify compatibility
dialects, server-side state, actual retention and live services separately.

In the CLI, `/providers` opens the saved-provider picker and `/provider NAME`
switches the current session. `laccolith --provider NAME` starts on a named
route. Auto selection uses the first model returned by the selected provider.
If a compatible client uses a different model, select that exact ID with
`/model ID` before comparing requests. On catalog routes the default probe
checks the JSON response and resolves `auto` from the first usable row.
A supervised bridge probe checks the configured executable without running
it. Bedrock reports catalog discovery unavailable. Use an explicit model
on routes without a catalog. Generation requires `--allow-billable`.
The generation probe asks for exactly `OK` in the user message and uses
the normal model timeout, including `LACCOLITH_MODEL_TIMEOUT_MS`. A completed
stream with different text fails the probe separately from an incomplete
stream or unexpected tool call. An HTTP rejection ends the request.
Only known error codes produce fixed diagnostic text. A 429 does not
trigger a retry, model switch or change of endpoint.

For a loopback gateway, check connection, catalog authentication and
generation separately. An HTTP 401 with no credential configured should
point to credential rotation. A generation error with code
`insufficient_user_quota` reports insufficient quota even on HTTP 403.
For Responses requests, keep the host's index metadata in `instructions`
so that a short user message stays intact across the first turn and replay.
Report the gateway code `content-blocked` as a provider refusal and stop
the attempt. Never print the gateway's raw error message.

`laccolith provider models [NAME]` lists the selected route's catalog.
If a row has neither a combined window nor an input ceiling, look up its
exact ID in the bundled reference. Mark estimates with `~` in text and
`metadata_status: "estimated"` in headless JSON. An unmatched ID without
limits has status `limits_unknown`. Preserve provider order and explicit
limits, including separate input limits. Do not send reference output
limits in generation requests. Tool hints in the picker have no authority.

To refresh the offline data, obtain a local copy of the public
[models.dev catalog](https://models.dev/api.json), then run
`python3 scripts/model_reference.py api.json > provider/model_reference.ml`
and review the generated changes. The source digest is recorded in the
generated file. See `provider/MODELS-DEV-LICENSE` for attribution.

The Responses decoder accepts one optional `[DONE]` marker after a validated
`response.completed` event. It rejects a marker in place of completion, an
extra terminal or trailing data. The probe reports HTTP errors, transport
timeouts and invalid streams separately. The loopback gate checks the
decoder without sending a real prompt or using a provider credential.

For Chat Completions, a text-only reply ending in `stop` and `[DONE]` can
have one additional text-only chunk. Discard that chunk. Any trailing
chunk on a tool turn invalidates the entire batch.

For every native tool route, capture the outgoing continuation in a local
fixture server. Feed the first response in chunks split inside UTF-8,
framing delimiters and escaped arguments. Interleave independent requests.
Verify no tool is admitted from partial or invalid input, including after
an HTTP error with a valid-looking body. Require one correlated success,
denial or error per admitted batch member. Preserve unknown optional fields
without using them for authority. Reject unsupported mandatory semantics.

### Bedrock streaming contract

Each dialect selects an OCaml adapter for its URL, headers, request encoding
and response decoder. The existing `bedrock_converse` configuration selects
[ConverseStream](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_ConverseStream.html).
Use a regional Bedrock Runtime base URL and an explicit model. The route's
environment reference supplies the access key ID. Signing also uses
`AWS_SECRET_ACCESS_KEY` and the optional `AWS_SESSION_TOKEN`. The runtime
route reports catalog discovery unavailable. An explicitly authorized
billable probe can still check generation for the selected model.

The adapter sends a signed JSON POST to `/model/{modelId}/converse-stream`.
The model ID occupies one escaped URL segment. The body contains system
blocks, messages and, when permitted, native `toolConfig.tools` declarations.
A continuation sends the assistant's `toolUse` blocks followed by one user
message containing the corresponding `toolResult` blocks.

The [EventStream decoder](https://smithy.io/2.0/aws/amazon-eventstream.html)
checks both CRCs, lengths, typed headers and unwrapped JSON payloads. The
local response budget is 8 MiB. The decoder follows the
[documented event order](https://docs.aws.amazon.com/bedrock/latest/userguide/conversation-inference.html),
joining tool input fragments within the current indexed block. Only client
tool calls and text are supported. Server-side tool requests and unsupported
content such as reasoning blocks fail closed. Success requires a matching
stop reason, final usage metadata, clean EOF and a successful HTTP status.
A partial stream leaves the attempt uncertain. A late exception prevents
tool admission even if usage was already reported.

`test/provider_fixture.py` exercises this path against a local server with
synthetic credentials, independent request signing checks and binary frames.
It tests split delivery, cancellation, corrupt headers and checksums, late
errors, incomplete output and multiple tool batches. Live AWS qualification
and Bedrock control-plane catalog discovery remain open.

## Protocol fixtures

Record redacted fixtures for every route covering:

- ordinary text and empty output
- multiple tool calls and dependency-ordered tool calls
- partial tool arguments and malformed JSON
- parallel-call enable and disable behavior
- strict and non-strict structured output
- refusal, reasoning or thinking, citations, images, documents, and caching
- usage and rate-limit headers
- malformed SSE, unknown events, disconnects, duplicate terminal events, and
  provider errors after partial output
- stateful response IDs, stateless full-history requests, and retention policy
- cancellation before dispatch, during streaming, after tool admission, and
  after an uncertain disconnect

A fixture asserts normalized events, raw-event digest, terminal state, retry
classification, privacy classification, and whether a second request is safe.

## Setup commands

```text
laccolith init
laccolith provider add
laccolith provider probe <route> [--allow-billable]
laccolith provider cache-probe <route> --model MODEL --allow-billable --json
laccolith provider list
laccolith provider show --effective <route>
laccolith provider capabilities <route>
laccolith provider set-default <route>
laccolith provider rotate <route> --credential-ref <reference>
laccolith provider remove <route>
laccolith doctor provider <route>
```

The first-run wizard follows a goal-oriented flow.

1. Select local model, direct provider key, existing provider CLI login, router,
   custom endpoint, or headless CI environment.
2. Detect local endpoints and supported CLIs without reading private secrets.
3. Select a provider and route dialect, then discover or enter a model ID.
4. Supply a key through hidden input, `env:NAME`, an OS credential store, or a
   short-lived token reference.
5. Validate URL, TLS, redirects, proxy mode, and endpoint allowlist.
6. Run a metadata check. Ask separately before a billable generation probe.
7. Show the effective redacted configuration, what data leaves the machine,
   provider-managed retention, route-specific features, and unavailable
   features.
8. Choose defaults for interactive work, verification, review, and cheap
   background work.
9. Save route configuration and credential references to user-global
   `~/.config/laccolith/config.toml` (never raw credentials, and never putting
   provider endpoints or credential references in untrusted repository files).

### Registry lifecycle

- Support a non-interactive path through the same validators. A missing
  required value reports the field and exits without prompting, reading
  repository instructions, consuming piped task input or sending a request.
- Use one versioned registry even for a single route. `init` and `provider add`
  write the same format. Do not import flat development configurations or
  infer missing credential references. Fail without rewriting unsupported
  files. Lock concurrent mutations, compare the loaded revision and replace
  the file atomically. Test concurrent saves and interrupted replacement.
- Reject duplicate route names, unknown dialects and unknown requested
  routes. Adding a route does not change the active destination implicitly.
  Removing a default needs a replacement or an explicit unconfigured state.
  Distinguish deleting a route from deleting a managed credential. Report
  other references before deleting a shared credential.
- Invalidate probes on a change of endpoint, deployment, model, API version,
  credential scope, proxy policy or adapter. A resumed attempt retains its
  recorded destination. Require a new admission before changing destinations.

## Credential and configuration rules

Configuration is split into two distinct trust domains (ADR-011) so cloning an
untrusted repository can never exfiltrate API keys or redirect inference:

### Trusted host & provider config (owns `base_url`, credentials, TLS/proxy, CLI bridges)

The current registry uses `registry_version = 1`, one `[[routes]]` table
per named route, and `tls_verify = true`. The first route is the default.
`provider remove NAME` never deletes an unnamed route. Rotation checks the
previous selection including its credential reference. An environment key
resolves the reference for a route selected explicitly with `init --provider
NAME` or `provider add NAME --credential-ref REF`. `init` does not select a
destination from ambient keys. `LACCOLITH_MODEL` can change the model within a
route. Catalog selection updates model-dependent URLs.

The intended precedence **within a selected route** is CLI overrides, process
environment references, user configuration, credential store and safe defaults.
Managed credential storage is not implemented.

### Workspace project config (repo `laccolith.toml` — untrusted by default)

Project `laccolith.toml` may declare preferred model *aliases* (resolved
against user-configured routes), workspace hints, ignored paths, and
verification profiles. It **cannot** override `base_url`, bind credential
references (`env:...`, `keychain:...`), weaken TLS/proxy/redirect policy, or
enable executable CLI bridges/hooks. Trusting project instructions does not
make the repository a provider configuration source.

User config may contain `env:OPENAI_API_KEY`, `keychain:...`, or a
short-lived token reference. Neither user nor project files may contain raw
keys. Laccolith does not accept raw keys in ordinary command-line flags because
process listings and shell history can expose them. A one-off hidden prompt or
stdin value is held only for the process lifetime.

Apply precedence **within** an explicitly selected route. A new endpoint
cannot silently inherit an unrelated credential. Bind the reference to the
approved origin, reject URL userinfo, credential-bearing queries and header
control characters, and refuse credential forwarding across redirects.
Allow loopback development transports only under the selected local policy.
Use independent network grants for provider traffic, model-requested fetches
and remote extensions. Test an origin change with a planted credential and
assert the unapproved server receives no request.

Redaction covers authorization headers, common OpenAI, Anthropic, Google, and
cloud key prefixes, cookies, OAuth/SigV4 tokens, credential-like JSON fields,
and provider error payloads. Redaction runs before event persistence,
diagnostic rendering, child process launch, and crash reporting.

Routes expose credential rotation, validation, and deletion separately from
session deletion. The effective configuration view identifies the source and
trust domain of each field and includes the credential reference kind without
revealing its value.

## Probe and doctor behavior

The probe runs bounded checks in sequence.

1. Parse and canonicalize the route URL and credential reference.
2. Check DNS, TLS, proxy, response content type, redirect policy, and endpoint
   allowlist.
3. Call a model catalog endpoint when available. Report unavailable discovery
   separately from inference. A user-specified model can be tested without
   discovery when the route supports that flow.
4. Send a small, user-approved generation request only for capabilities that
   metadata cannot establish. Never send repository context during setup.
5. Validate stream framing, terminal events, tool-call assembly, structured
   output, refusal, cancellation, usage, rate-limit headers, and request IDs.
6. Store the result against provider, endpoint, model, API version, credential
   scope, and config digests.

`doctor provider` groups failures into discovery, configuration,
authentication, capability, quota, transport, or provider behavior. Each item
includes an observed fact, the policy consequence, and a safe next action.

Probe results are not permission. They never grant workspace reads, process
execution, network access, mutation, or publication authority.

An HTTP success with a malformed catalog, HTML login page or wrong content
type fails the metadata check. A generation probe needs a valid terminal
event and the expected response. Show unsupported, untested and observed
capabilities separately. A probe must never dispatch returned tool calls.

## Reliability and cost controls

The [orchestration contract](../architecture/orchestration.md#resource-admission-and-budgets)
defines the target governor and ledger. These requirements extend the current
route fixtures; they do not imply that shared admission or hierarchical budgets
are already implemented.

One admission owner controls retries, failover, descendant requests, and
parallel tools. It reserves token and request budgets before dispatch, records
an attempt ID, and settles the reservation after a terminal event. A disconnect
after dispatch is `uncertain` until reconciled. The runtime cannot blindly
repeat a request with an external side effect.

Every route has explicit timeout, concurrency, backoff, `retry-after`, circuit
breaking, and cancellation rules. Cost is shown as provider-reported, estimated,
or unknown. A route with no trustworthy cost signal must still enforce local
request and token budgets.

Persist budget reservations in the same transaction as the admission.
Settle usage once per attempt, including cancelled attempts with reported
usage. Keep an unresolved reservation on an ambiguous disconnect. Retry only
when the route establishes safety, within bounded wait and request limits.
Test cancellation during backoff, duplicate completion, restart before
settlement and a second worker competing for the final reservation.
Failover to another destination requires an explicit disclosure policy and
fresh capability checks. Missing prices and missing token counts stay unknown.

Child allocations reduce the parent's available allowance. A returned
allocation cannot include an unresolved attempt. Local provider slots and
worker permits are temporary resources; they are separate from durable usage
and unresolved liability. Releasing a local connection does not establish
remote completion. Bound ambiguous outstanding requests explicitly.

Use bounded queues and fair service across sessions and background work.
Approval waits and retry backoff occupy no execution slot. A retry uses a new
attempt ID and the same governor and ancestor budgets. Token/cost values carry
qualified, estimated or unknown status; refuse a requested hard guarantee
when no qualified bound exists. This introduces no fixed overall turn timer.

## Acceptance gates

### Setup gate

A clean machine can run `laccolith init`, configure a direct provider or local
endpoint, probe it without exposing a key, inspect the redacted effective
configuration, and start a headless session without hand-editing configuration.

### Protocol gate

Every required route passes recorded fixtures for text, tool calls, partial
streams, errors, cancellation, retry, usage, and redaction. Unsupported
features are reported as unavailable. A successful HTTP status never qualifies
an adapter by itself.

### Privacy gate

Keys and credential-like values never appear in logs, event files, prompt
context, crash reports, child arguments, or TUI rendering. Raw provider
payloads are retained only through an explicit bounded policy.

### Recovery gate

A disconnect or process crash after a request is sent produces an uncertain
attempt. The runtime can reconcile it, resume from local state, or ask the user.
It never blindly repeats a possibly accepted request.
Exercise duplicate terminal usage, cancellation after reported usage, parent
death before child settlement, competing final reservations, backoff under
saturation and restart with unresolved liability. No case may debit, refund
or return a child allocation twice. Include missing usage/bounds and unavailable
shared accounting paths; retain their incomplete status.
