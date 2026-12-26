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
laccolith provider probe <route>
laccolith provider list
laccolith provider show --effective <route>
laccolith provider capabilities <route>
laccolith provider set-default <route>
laccolith provider rotate <route>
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

## Credential and configuration rules

Configuration is split into two distinct trust domains (ADR-011) so cloning an
untrusted repository can never exfiltrate API keys or redirect inference:

### Trusted host & provider config (owns `base_url`, credentials, TLS/proxy, CLI bridges)

1. Command-line override
2. Process environment reference
3. User-global `~/.config/laccolith/config.toml`
4. OS credential store reference (via `laccolith-sys`)
5. Safe default

### Workspace project config (repo `laccolith.toml` — untrusted by default)

Project `laccolith.toml` may declare preferred model *aliases* (resolved
against user-configured routes), workspace hints, ignored paths, and
verification profiles. It **cannot** override `base_url`, bind credential
references (`env:...`, `keychain:...`), weaken TLS/proxy/redirect policy, or
enable executable CLI bridges/hooks unless the exact file digest is explicitly
approved and pinned in user-global trust state.

User config may contain `env:OPENAI_API_KEY`, `keychain:...`, or a
short-lived token reference. Neither user nor project files may contain raw
keys. Laccolith does not accept raw keys in ordinary command-line flags because
process listings and shell history can expose them. A one-off hidden prompt or
stdin value is held only for the process lifetime.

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
3. Call a model catalog endpoint when available.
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

## Reliability and cost controls

One admission owner controls retries, failover, descendant requests, and
parallel tools. It reserves token and request budgets before dispatch, records
an attempt ID, and settles the reservation after a terminal event. A disconnect
after dispatch is `uncertain` until reconciled. The runtime cannot blindly
repeat a request with an external side effect.

Every route has explicit timeout, concurrency, backoff, `retry-after`, circuit
breaking, and cancellation rules. Cost is shown as provider-reported, estimated,
or unknown. A route with no trustworthy cost signal must still enforce local
request and token budgets.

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
