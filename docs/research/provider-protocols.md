# Provider protocol and BYOK design

## The compatibility label is too broad

The product must not model providers as one generic `OpenAI-compatible` or
`Anthropic-compatible` endpoint. Those labels describe families of dialects.
Each endpoint has its own request schema, response schema, streaming event
vocabulary, tool-call behavior, context state model, authentication headers,
retry semantics, limits, and optional features.

The provider layer should use a normalized internal model with versioned
provider profiles and explicit feature preservation.

```text
ProviderProfile
  identity: provider, endpoint, account scope, model
  transport: https, proxy, local loopback, cli bridge
  request dialect: openai-chat, openai-responses, anthropic-messages, native
  stream dialect: sse-events, data-only-sse, json-lines, cli-events
  auth: bearer, anthropic-key, oauth, env, local-no-auth
  capabilities: tools, parallel-tools, images, reasoning, cache, citations,
                computer-use, structured-output, stateful-responses
  limits: context, output, rate, concurrency, request bytes, tool calls
  pricing: optional and explicitly marked as estimated or provider reported
```

The normalized model must retain provider specific fields that affect behavior.
Unknown fields are stored only under a namespaced extension map and never
silently treated as portable semantics.

## OpenAI family

### Responses API

The Responses API is a semantic event stream. A run can emit response lifecycle
events, text deltas, annotations, refusals, reasoning related items, function
call argument deltas, function call completion, and errors. Tool calls use a
call identity and the client sends a correlated function call output in a later
request. Some models require Responses for tool calling.

The provider adapter must assemble a complete response event state machine. It
must handle repeated terminal events, partial tool arguments, refusals,
incomplete responses, and a connection that ends before a terminal event.

### Chat Completions

Chat Completions uses message choices and delta chunks. Tool calls arrive as
incremental fragments inside choices, and multiple calls may appear in one
response. Provider implementations vary in whether parallel tool calls are
supported, whether reasoning fields are exposed, and how JSON schema output is
enforced.

### OpenAI compatible servers

OpenRouter, vLLM, LM Studio, Ollama, and other servers may implement different
subsets of Chat Completions, Responses, embeddings, images, or local extensions.
OpenRouter Responses is stateless and requires the full conversation history.
LM Studio exposes both compatibility endpoints and a native API with features
that do not exist on the compatibility endpoints. vLLM documents model
dependent parallel tool behavior.

Nacre must probe the endpoint and record the result. A base URL alone cannot
establish that a model supports tools, Responses, vision, structured output,
parallel calls, or the declared context size.

## Anthropic family

### Messages API

Anthropic Messages streams SSE events for message lifecycle, content blocks,
text deltas, tool-use input deltas, thinking deltas, and message completion.
Tool use is represented as content blocks with an input schema and a subsequent
tool-result message. Thinking, citations, PDFs, prompt caching, token budgets,
and content block ordering are native features.

### OpenAI compatibility layer

Anthropic documents its OpenAI compatibility layer as a way to test and compare
Claude capabilities. It does not expose the full native feature set and is not
the long-term integration path for most production applications. Nacre should
use the native Messages adapter whenever Anthropic is the selected provider.

## Normalized internal request

The agent runtime should issue a provider neutral request containing:

- ordered conversation items with explicit role and content block types
- tool declarations with JSON schemas and safety metadata
- requested output mode and structured output policy
- reasoning preference as a capability request, not a universal parameter
- image, document, or binary references with disclosure policy
- cache hints where the selected adapter supports them
- deadline, cancellation token, attempt identity, and budget reservation

The adapter translates this to the selected dialect. It returns a normalized
event stream plus the raw provider event hash and a capability report.

## Capability probing

`nacre doctor provider` and the first request can perform bounded probes.

1. Resolve the endpoint and credentials without printing secrets.
2. Query a model catalog when the provider exposes one.
3. Validate TLS, status, content type, and streaming framing.
4. Run a small user-approved capability probe against the selected model.
5. Record supported request dialect, event dialect, tools, images, reasoning,
   structured output, context, output limit, and observed failure behavior.
6. Cache the result with provider, endpoint, model, date, and configuration
   digests. Expire it when the endpoint or model identity changes.

Probe results are discovery. They do not grant file, process, network, or
publication authority.

## BYOK setup experience

The first-run setup should start from a goal instead of asking the user to know
provider vocabulary.

```text
nacre init
  1. Choose local model, API key, or existing CLI login
  2. Choose a provider or paste an endpoint URL
  3. Enter the key through a hidden prompt or environment reference
  4. Choose a model from a bounded catalog or enter its ID
  5. Run a redacted connection and capability probe
  6. Choose the default route for chat, coding, review, and cheap background work
  7. Show exactly what will be sent and where it will be stored
```

The wizard writes a human readable `nacre.toml` plus a credential reference. It
should prefer environment variable references and the operating system
credential store. It should never write a raw key to the project file, shell
history, event log, or prompt transcript.

Useful setup paths include a detected local endpoint, a direct provider key, an
existing signed-in provider CLI, an OpenRouter-style router, and a headless CI
environment reference. Each path states its capabilities and limitations.

## Request admission and reliability

Provider calls use one admission owner for retry, failover, descendants, and
parallel tool attempts. The owner reserves request and token budgets before
dispatch, records the attempt identity, and settles the reservation after the
terminal event. A connection that ends after the provider may have accepted the
request is uncertain. Nacre must not blindly retry a request with external side
effects or duplicate a tool call without a new idempotency policy.

The provider layer must implement exponential backoff, retry-after handling,
per-provider concurrency limits, timeout budgets, cancellation, circuit
breaking, safe failover, token and cost accounting, and redacted diagnostics.

## Sources

- https://developers.openai.com/api/docs/guides/streaming-responses
- https://developers.openai.com/api/docs/guides/function-calling
- https://platform.claude.com/docs/en/build-with-claude/streaming
- https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk
- https://www.openrouter.ai/docs/api_reference/overview
- https://www.openrouter.ai/docs/api_reference/responses/overview
- https://www.openrouter.ai/docs/api_reference/models
- https://lmstudio.ai/docs/developer/rest
- https://docs.vllm.ai/en/latest/serving/openai_compatible_server/
