# Provider protocol and BYOK design

Research date: 2026-12-26

Provider integrations are protocol adapters. The product cannot safely treat a
base URL plus an `OpenAI-compatible` label as a complete contract.

## Why compatibility labels drift

An endpoint can share a path and a few field names while differing in:

- authentication headers and project or workspace scope
- API version headers and beta feature headers
- message versus item history and server-managed state
- streaming framing, event names, ordering, and terminal conditions
- tool-call identity, partial argument assembly, parallel calls, and strictness
- structured output, refusal, reasoning, image, document, audio, citation, and
  prompt-cache behavior
- model catalogs, context limits, rate limits, usage accounting, and pricing
- retry, timeout, cancellation, idempotency, and retention behavior

A route profile must select an exact request encoder, stream state machine,
capability map, authentication method, model discovery method, retry policy, and
redaction policy. Unknown fields belong under a namespaced extension map and are
never silently converted into portable semantics.

## OpenAI Responses

Responses uses typed input and output items. A response can contain messages,
reasoning items, function calls, function call outputs, refusals, annotations,
and built-in tool events. Function calls carry a `call_id`; a continuation sends
a correlated `function_call_output` item.

The API can carry state with `previous_response_id` or the Conversations API.
Responses are stored by default, so `store`, retention, and stateless replay are
privacy choices. If the route is configured stateless, Laccolith must replay
items itself and preserve any encrypted reasoning items required for a later
turn.

Streaming is an SSE event stream with lifecycle and item events. The decoder
must handle partial function arguments, unknown future event types, duplicate or
missing terminal events, refusal and incomplete states, and a disconnect after
the provider may have accepted the request.

Structured outputs are configured differently from Chat Completions. Function
schemas and result submission also use different shapes. The adapter must keep
these schemas separate rather than sharing a JSON template with Chat.

## OpenAI Chat Completions

Chat Completions uses a client-managed `messages` transcript and returns
`choices`. It can produce multiple generations with `n`. Streaming function
calls arrive as incremental fragments in choice deltas, so the adapter must
assemble each tool call by choice and tool-call index before validation.

The route has different capabilities from Responses. OpenAI's own migration
comparison lists built-in tools, MCP, image generation, computer use, code
interpreter, and reasoning summaries as Responses capabilities. Chat state is
managed by the client and structured output uses `response_format` instead of
Responses' `text.format`.

The host validates tool arguments after assembly even when a provider advertises
strict schemas. A malformed or incomplete argument is a provider failure or an
incomplete result, never permission to execute a guessed call.

## Anthropic Messages

Messages is a structured, stateless turn API. System guidance is a top-level
field and content is an ordered list of blocks. Native blocks cover text, tool
use, tool results, thinking, citations, images, documents, and provider tools.

The native stream is an SSE sequence of `message_start`, content block start,
content block delta, content block stop, `message_delta`, and `message_stop`, with
possible `ping` and error events. Tool input is partial JSON in
`input_json_delta`. Thinking has separate deltas and signatures. Unknown event
types must be retained for diagnostics and ignored only when they cannot change
the terminal state.

Parallel tool use is route policy. Anthropic exposes
`disable_parallel_tool_use` inside `tool_choice`. Laccolith must send all tool
results for a batch in one user message when the route requires that shape, and
must never run calls in parallel when the declared dependency graph forbids it.

Native Anthropic requests require an API version header. Credential scope can
also require an Anthropic workspace header. The adapter records both values in
the route identity without retaining the secret.

Prompt caching, thinking display, citations, PDFs, and resumable message
features are provider-specific capabilities. Prompt caching is a first-class
BYOK economic invariant (ADR-012): the context compiler preserves an immutable
session prefix and append-only transcript so cache breakpoints hit reliably,
while cache hints remain advisory for authority and evidence semantics.

## Anthropic OpenAI compatibility

Anthropic documents its compatibility layer as a way to test and compare Claude
through the OpenAI SDK. It is not the production substitute for the native
Messages API.

The current compatibility documentation states that Responses is unsupported,
function `strict` is ignored, `reasoning_effort` is ignored, audio and file
inputs are rejected, prompt caching is unavailable, system and developer
messages are hoisted and concatenated, and most unrecognized fields are ignored.
The response does not include native thinking. Some forced tool choices and
sampling settings are model-dependent errors.

Laccolith exposes this route only when a user explicitly selects it. The route
shows a feature-loss report, validates tool arguments locally, and refuses to
claim native Anthropic capabilities from a compatibility response.

## Google Gemini native and enterprise cloud routes

### Google Gemini native

Gemini's native API uses `contents` with `parts` (text, function calls,
function responses, inline/file media, thought parts), SSE streaming, native
context caching, and a dedicated `countTokens` endpoint. It is modeled as its
own native adapter rather than routed through an OpenAI compatibility layer.

### AWS Bedrock, Google Vertex AI, and Azure OpenAI

Enterprise BYOK developers frequently cannot use direct consumer API keys.
These routes differ in authentication (AWS SigV4 / SSO profiles, Google ADC /
OAuth2, Azure Entra ID / API keys), regional endpoint templates, deployment
IDs, and event framing (e.g., Bedrock EventStream binary framing vs SSE). Each
is a separate route profile with its own auth signer, stream decoder, and
redaction rules.

## Routers and local servers

### OpenRouter

OpenRouter's Responses endpoint is stateless. It requires the complete history
on every request and rejects `store` and `previous_response_id`. Provider
routing metadata and upstream model identity are separate fields. Rate limits,
pricing, and retry semantics belong to the OpenRouter route unless the provider
returns a stronger upstream receipt.

### LM Studio

The native [catalog](https://lmstudio.ai/docs/developer/rest/list) uses
`GET /api/v1/models`. Laccolith selects `type=llm` entries by `key` and
uses available loaded-instance context limits. It sends one text `input`,
`system_prompt`, `stream=true` and `store=false` to the
[chat endpoint](https://lmstudio.ai/docs/developer/rest/chat). That setting
expresses a retention request. It cannot prove deletion on the server.

The [stream decoder](../../provider/lmstudio_stream.ml) checks the
[named events](https://lmstudio.ai/docs/developer/rest/streaming-events)
from `chat.start` to `chat.end`, consumes load and prompt progress, suppresses
reasoning and compares message deltas with the final result and usage.
Unexpected tool events cannot issue client proposals. Native conversation
history, server integrations and custom client tools are unavailable.
An explicitly selected compatibility route needs its own qualification.
See [A12 and A13](../roadmap/phase-6-remediation.md#high-priority-findings).

### vLLM, Ollama, and other OpenAI-compatible servers

These servers implement subsets of Chat Completions and, in some versions,
Responses. Tool templates, strictness, parallel calls, context sizing, and
stream details depend on the exact server build and model. vLLM documents that
parallel tool calls are model-dependent even when the request allows them.

The profile therefore records server identity, model identity, endpoint path,
observed features, and fixture results. `/models` or a successful text request
is discovery only.

### CLI bridge

A bridge to an existing provider CLI is a supervised process adapter. It uses
only a documented command or JSON protocol, records executable identity and
version, bounds stdout and stderr, scrubs environment values, and observes
cleanup. It does not read or copy private provider credential files.

## Normalized request and event model

The agent runtime issues a provider-neutral request with:

- ordered conversation items and explicit content block types
- tool declarations with JSON schemas and safety metadata
- structured-output policy and local validation rules
- reasoning preference as a capability request
- image and document references with disclosure policy
- cache hints where the route supports them
- deadline, cancellation token, attempt identity, and budget reservation

The adapter returns normalized events and a report containing:

- provider, endpoint, API version, model, route, and adapter versions
- declared, observed, and effective capabilities
- state model and retention setting
- stream framing and terminal state
- tool-call correlation, argument validity, and parallel behavior
- usage (including prompt-cache read/write tokens), rate limits, request ID,
  and cost estimate or provider-reported cost
- pre-dispatch token-count support (via provider `count_tokens` / `countTokens`
  endpoint or local estimator) so compaction triggers before context overflow
- raw event digest and redacted diagnostics

The normalized event stream has explicit `started`, `delta`, `tool_call`,
`usage`, `completed`, `failed`, `cancelled`, `incomplete`, and `uncertain`
states. An adapter may preserve provider-specific details in an extension
payload, but it may not collapse uncertainty into success.

## Capability probing

`laccolith provider probe` performs bounded, redacted discovery.

1. Resolve the route and credential reference without printing a secret.
2. Canonicalize the URL, validate TLS and redirect policy, and identify the
   configured dialect.
3. Query a model catalog when the route exposes one.
4. Ask for explicit consent before a billable generation probe.
5. Send the smallest request that tests the selected capability. Do not send
   repository content during setup.
6. Record stream framing, terminal events, tool-call assembly, structured output,
   refusal, usage, rate-limit headers, cancellation, and request IDs.
7. Cache the result against provider, endpoint, model, API version, credential
   scope, and configuration digests.

Probe results are discovery. They do not grant file, process, network, or
publication authority. They expire when the endpoint, model, API version,
credential scope, or requested feature policy changes.

## Reliability and privacy

One admission owner reserves request and token budgets before dispatch, records
attempt identity, and settles the reservation only after a terminal event. A
connection that ends after dispatch is an uncertain attempt. Retry requires an
idempotency or reconciliation policy and must not duplicate an external side
effect or tool call.

The target provider layer supplies route-specific backoff, `retry-after`,
timeout, cancellation, circuit-breaking and safe-failover rules plus usage
observations. The host owns dispatch and shared concurrency/budget admission
under the [orchestration contract](../architecture/orchestration.md). Child
allowances are parent suballocations; local execution permits and unresolved
remote liability have different lifetimes. Missing usage stays unknown.
Retention policy and redacted diagnostics remain explicit; all raw request
and response payload retention is opt-in and bounded. These reliability
targets require their own fixtures before being described as implemented.

## Sources

- [OpenAI Responses migration](https://developers.openai.com/api/docs/guides/migrate-to-responses)
- [OpenAI streaming Responses](https://developers.openai.com/api/docs/guides/streaming-responses)
- [OpenAI function calling](https://developers.openai.com/api/docs/guides/function-calling)
- [Anthropic Messages streaming](https://platform.claude.com/docs/en/build-with-claude/streaming)
- [Anthropic parallel tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/parallel-tool-use)
- [Anthropic OpenAI compatibility limitations](https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk)
- [Anthropic API versioning](https://platform.claude.com/docs/en/api/versioning)
- [OpenRouter Responses](https://www.openrouter.ai/docs/api_reference/responses/overview)
- [LM Studio REST API](https://lmstudio.ai/docs/developer/rest)
- [LM Studio API comparison](https://beta.lmstudio.ai/docs/developer/rest)
- [vLLM OpenAI-compatible server](https://docs.vllm.ai/en/stable/serving/openai_compatible_server/)
