# A native MCP SDK for Ship

Design decision · 15 December 2026 · [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28)

**Build a standalone Ship library with a path upstream.** The [SDK](../README.md) implements a July client and server for tools, resources, prompts, completions, subscriptions, progress, logging and multi-round-trip requests over stdio and Streamable HTTP. It mounts Ship's optional `Mcp` and `JsonSchema` packages and keeps the new code in `McpSdk`. This lets an application keep its existing typed handlers and switch dispatchers at startup. Hosts that require `initialize` still need a legacy adapter.

## Original feasibility experiment

The [Ship nightly source](https://ship-lang.dev/download/) declares optional `Mcp` and `JsonSchema` libraries in `workspace.sexp`. In that archive, `libs/mcp/program.sexp` defines `Mcp.tool`, `Mcp.tool_def` and the legacy dispatcher. Its tests in `libs/mcp/core-tests.sexp` demonstrate typed arguments, structured results and effectful handlers.

These excerpts show the handler and its registration inside the test program. Ship derived a schema requiring a single string field named `name` and rejected a number before the handler ran. [Ship's serialization chapter](https://ship-lang.dev/book/serialization/) explains the underlying codecs.

```lisp
(type Greeting (meta (JsonSchema.Schema true)) (record (.name String)))
(fn greet ((input Greeting) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
  (Mcp.ToolResult.text (interpolate "Hello, " (hole (.name input)) "!")))

(let tool (Mcp.tool (~name "greet") (~description "Greet someone by name") (~handle greet)))
```

Two native programs were compiled with that registration and the same unmodified Ship libraries. Both ran over subprocess pipes on Linux x86-64.

| Probe | Observed result |
| --- | --- |
| Ship's bundled `Mcp.Stdio.serve` | `server/discover` returned `-32601`. Direct list and call returned `-32600`. The call worked after the `2024-11-05` handshake. |
| Experimental dispatcher using `Mcp.tool_def` and `tool.invoke` | The official TypeScript client 2.5.0 discovered the server, listed `greet`, received `Hello, Ship!` and got `isError: true` for a numeric name. |
| Raw stdio requests | Eight replies passed the [dated response schemas](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/583690ba12fa3fd1c30a316495151226ac37f090/schema/2026-07-28/schema.json). Cases included a call before discovery, missing metadata, unsupported version, unknown tool and an escaped newline with Unicode. |

The [TypeScript client](https://github.com/modelcontextprotocol/typescript-sdk/blob/main/packages/client/src/client/client.ts) defaults to legacy negotiation. Setting `versionNegotiation: { mode: { pin: "2026-07-28" } }` made the original fail and the experiment pass. Use [Inspector's modern mode](https://modelcontextprotocol.io/docs/2026-07-28/tools/inspector/protocol-eras) for the same reason.

**Evidence limits.** The original experiment used the bootstrap compiler (stage0). All 14 of Ship's bundled MCP tests passed in both interpreter and native modes with that compiler. The separate July experiment handled one synchronous text tool. It did not establish cancellation, general schema validation, HTTP or full conformance.

## Where the SDK boundary belongs

1. **Tool definitions.** Keep one typed record as the source of both `inputSchema` and argument decoding. Retain Ship's context and effects so the handler can use a test service in memory. The [Go SDK's typed `AddTool`](https://github.com/modelcontextprotocol/go-sdk#getting-started) is a good model for extending this to typed output.
2. **Protocol.** Decode one request into its ID, method, metadata and parameters. Pass the request and an immutable registry to the dispatcher. Keep protocol errors, completed tool results and requests for more input distinct. Start with hand-written types for the methods below. Use the [official schemas and examples](https://github.com/modelcontextprotocol/modelcontextprotocol/tree/583690ba12fa3fd1c30a316495151226ac37f090/schema/2026-07-28) as independent tests. Evaluate Ship's schema generator against those fixtures before generating a larger API.
3. **Transport.** Keep bounded line reads, flushing and EOF handling in [stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio). Ship's `Mcp.JsonRpc.Line.read` tolerates a missing `jsonrpc` field and loses that distinction during parsing. Validate the raw object first. Require `jsonrpc: "2.0"` and string or integer request IDs. Reject batches. Keep stdout for messages only. Track in-flight work by ID so a reader can accept [cancellation](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation) while a handler runs. Serialize writes and suppress subsequent output for cancelled work.

The [TypeScript stdio adapter](https://github.com/modelcontextprotocol/typescript-sdk/blob/main/packages/server/src/server/serveStdio.ts) and [Rust client lifecycle modes](https://github.com/modelcontextprotocol/rust-sdk#client-lifecycle-modes) show where to put compatibility. Share the registry across versions and keep legacy initialization state inside the legacy adapter. Setting Ship's `initialized` flag to true would still produce legacy responses.

## The first interoperability contract

Every [July request](https://modelcontextprotocol.io/specification/2026-07-28/basic#_meta) supplies `io.modelcontextprotocol/protocolVersion` and `io.modelcontextprotocol/clientCapabilities` in `params._meta`. An empty capabilities object is valid. Check both fields on every request, even after discovery. Return `resultType: "complete"` for final results and include server identity in `result._meta` by default.

| Method | Expected behavior |
| --- | --- |
| [`server/discover`](https://modelcontextprotocol.io/specification/2026-07-28/server/discover) | Implement it even though callers can skip it. Return `supportedVersions: ["2026-07-28"]` and advertise capabilities from the registry. |
| [`tools/list`](https://modelcontextprotocol.io/specification/2026-07-28/server/tools) | Return deterministic definitions derived from the registry. Both discovery and listing require [cache hints](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/caching). Start with `ttlMs: 0` and `cacheScope: "private"`. |
| [`tools/call`](https://modelcontextprotocol.io/specification/2026-07-28/server/tools#error-handling) | Allow it as the first request. A malformed call or unknown tool gets `-32602`. Invalid arguments for a known tool or a domain failure get a completed result with `isError: true` and actionable text. |
| [`resources/list`, `resources/templates/list`](https://modelcontextprotocol.io/specification/2026-07-28/server/resources) | Return direct resources and URI templates separately. A template-only server still supports an empty direct listing. |
| `resources/read` | Return text or binary items and cache hints. A missing item gets `-32602` with the requested URI in the error data. |
| [`prompts/list`, `prompts/get`](https://modelcontextprotocol.io/specification/2026-07-28/server/prompts) | List definitions with cache hints. Validate argument types and required keys before rendering an ordered set of messages. |
| [`completion/complete`](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/completion) | Validate the reference, argument and context before calling the application provider. Return at most 100 suggestions. |
| [`subscriptions/listen`](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/subscriptions) | Acknowledge only accepted filters, stamp notifications with the original ID and stop on cancellation. |

Missing required metadata gets `-32602`. An [unsupported version](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning) gets `-32022` with `data.requested` and `data.supported`. When a requested input needs an undeclared client capability, the server returns `-32021` with `data.requiredCapabilities`. Notifications have no JSON-RPC response.

## Native client

The [client](../libs/mcp_sdk/client.sexp) shares the protocol revision, metadata keys and ID rules with the server. A scoped `Client.Connection` carries a transport-specific exchange function and its effect row. Both adapters use the same [request metadata](../libs/mcp_sdk/protocol.sexp), [response decoder](../libs/mcp_sdk/response.sexp) and typed operations. The SDK can send a tool call first. An omitted `resultType` defaults to `complete`. An explicit unknown value or null fails validation. The [CLI](../apps/client/main.sexp) discovers capabilities first. It walks the tool list before a tool call to learn HTTP header bindings. Resource reads and prompt renders go directly to their requested methods after discovery.

`Client.with_stdio` scopes one child process to a callback. It passes a non-escaping handle to the callback and assigns increasing integer IDs. A connection has one outstanding request. On ordinary requests the reader delivers selected events, checks the exact response ID and requires either a result or a JSON-RPC error. A matching remote error leaves the connection usable. If framing or correlation fails, the session refuses additional calls. Replaying a failed request could duplicate a tool's side effects, so callers decide whether to restart and retry.

The [pipe adapter](../libs/mcp_sdk/client-pipe.sexp) uses nonblocking process I/O and a reactor deadline shared by writes, reads and notifications. It scans for LF with `Std.Bytes.Slice.find_byte`, keeps unread bytes between messages and rejects EOF mid-frame. On a reply timeout the client attempts a nonblocking cancellation. After a local subscription cancellation, the client tracks up to 64 cancelled IDs and ignores up to 256 late correlated frames per exchange. A partial write leaves the connection unusable, so the client never appends a cancellation to unfinished JSON. Normal shutdown closes stdin, gives the server 500 ms to exit, then sends SIGTERM and waits another 200 ms. Ship's `Process.close` kills and reaps the remaining direct child. Descendants are outside this guarantee.

[Typed results](../libs/mcp_sdk/client-result.sexp) retain unknown fields. HTTP removes rejected tool definitions from both the typed list and its raw JSON. The decoder checks required fields for the implemented methods and validates standard tool content blocks. It preserves unknown block types as extensions. The server can publish discovery instructions, private or public cache hints and [rich tool definitions](../libs/mcp_sdk/tools.sexp). Applications choose how to interpret non-text content and validate tool-specific output schemas. By default the client advertises no optional capabilities and surfaces `input_required` as a typed error. An application can enable individual capabilities with a handler on either transport.

## Multi-round-trip requests

In [July's input protocol](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/mrtr), a server can return `resultType: "input_required"` from `tools/call`, `resources/read` or `prompts/get`. The result can contain a map of requests keyed by server-assigned strings, opaque state, or both. Each response ends one JSON-RPC exchange. The server never issues an independent request on the connection.

The [client](../libs/mcp_sdk/input-client.sexp) validates the entire map against the [declared capabilities](../libs/mcp_sdk/inputs.sexp) before calling application code. It checks each answer against its original request. The retry uses the original method and arguments, a fresh request ID, and only the current round's responses and state. Even the empty state string survives unchanged. A state-only round does not call the application. The default limit of eight rounds includes these retries. A network failure still ends the exchange.

The [server hook](../libs/mcp_sdk/input-server.sexp) runs before the normal handler and before HTTP commits response headers. Route by method and target, validate the original operation and authorize the caller before requesting information. `InputServer.collect` checks expected state and answers, discards unknown keys and indicates when input is still missing. `Step.Need` requests the round after checking capabilities. With `Step.Ready`, the dispatcher strips both retry fields and passes the new context to the original handler. Perform side effects only after validation. A server cannot assume the client will return.

Treat all state and answers as untrusted. `InputServer.token` computes HMAC-SHA256 over an application-supplied scope with a key of at least 32 random bytes. The [greeter](../apps/greeter/inputs.sexp) uses a fresh process key to authenticate demonstration stages. Its tokens can be replayed in the same process and grant no access. For sensitive operations, bind the state to the authenticated caller, operation, arguments, stage and expiry with an unambiguous encoding. Enforce expiry and single-use rules on the server. A successful form or URL response alone proves no identity or authorization.

- [Elicitation](../libs/mcp_sdk/elicitation.sexp) validates required fields, primitive constraints and single- or multi-select choices in flat forms. It rejects common credential field names and titles. That heuristic cannot detect every request for sensitive information. Review the server identity, destination and requested data. URL mode accepts HTTPS or loopback HTTP and performs no navigation.
- [Sampling](../libs/mcp_sdk/sampling.sexp) validates messages, media, model preferences and tool call histories. The SDK checks separate capabilities for tools and context inclusion. The application chooses a provider, enforces token budgets and user consent, and must check proposed tool arguments against the tool schema before any execution.
- [Roots](../libs/mcp_sdk/roots.sexp) accepts explicit absolute `file://` URIs, rejecting parent segments, invalid escapes and NUL bytes. No root is inferred from the working directory. A URI is a scope hint. Enforce filesystem access independently.

July marks [sampling and roots as deprecated](https://modelcontextprotocol.io/specification/2026-07-28/deprecated). Both remain available through explicit client capabilities. The [CLI](../apps/client/answers.sexp) reads answers from stdin and never calls a model, visits a URL or scans a directory.

## Resource and prompt handlers

[Resource readers](../libs/mcp_sdk/resources.sexp) and [prompt renderers](../libs/mcp_sdk/prompts.sexp) share the registry's context and effect row with tools. The registry validates entries before serving. An entry in either resource list enables the entire resources capability. Unregistered capabilities produce method-not-found errors across both transports.

The [template matcher](../libs/mcp_sdk/resource-uri.sexp) uses Ship's RFC 3986 parser for the URI boundaries. It supports simple RFC 6570 variables occupying complete path segments. It compares the scheme, authority, query, fragment and static segments literally. It splits the path before decoding variables, so `a%2Fb` is one captured value. A handler must treat these values as untrusted. Neither the SDK nor the greeter dereferences supplied URIs.

A [shared validator](../libs/mcp_sdk/prompt-content.sexp) checks content types and message roles on both sides. The server keeps internal handler diagnostics out of protocol replies. The client exposes text and decoded bytes on reads and retains the original JSON for extension fields. The client can walk opaque list cursors. The [pagination module](../libs/mcp_sdk/pagination.sexp) binds cursors to the method, page size, count and page boundary. The server projects only the current page. Tokens are stable for a fixed registry. They are neither secrets nor authorization grants. Replacing a catalog with one of the same size does not invalidate old cursors. Restart pagination after a change event.

## Completions and subscriptions

The [completion codec](../libs/mcp_sdk/completions.sexp) handles prompt and resource references. A registered static resource has no variables, so the server returns an empty list without invoking the provider. Registered providers see resolved argument strings in `.arguments`. Unknown references and argument names yield `-32602`. Invalid provider output or private handler errors yield `-32603`. Stdio and HTTP share a fixed-window budget per server using Ship's monotonic clock. Over-budget requests return application error `429`. Applications using direct dispatch supply their own admission control.

The [change hub](../libs/mcp_sdk/changes.sexp) broadcasts explicit application events to listeners on one scheduler. The registry and catalog entries remain fixed. An application replacing a registry can retain its hub and publish list changes after the replacement. The hub grants access only to explicitly enabled sources. Keep it scoped to callers allowed to see the same resource URIs. Each listener has a separate registration, so two HTTP clients can reuse an ID. A queue holds up to 64 events per listener. Overflow ends that stream and requires a refresh. A scoped guard removes the registration on exit.

The [subscription client](../libs/mcp_sdk/client-stream.sexp) validates the first acknowledgment, subsequent filters and exact ID type. Stdio client cancellation sends `notifications/cancelled` and server cancellation raises `:mcp.cancelled`. The HTTP adapter holds open the original POST and sends keep-alive comments every five seconds when the application runs `Changes.keep_alive`. A write failure stops delivery. A graceful server close includes a result with the original subscription ID. Neither transport persists subscriptions across reconnections. The native stdio client handles one request at a time, while the server can multiplex several listeners on a pipe.

## Request-scoped logging and progress

A handler raises [`Events.Emit`](../libs/mcp_sdk/events.sexp) during execution. The transport owns the current request's token, minimum log level, last progress value and remaining notification budget. Each stdio task uses the same output lock for notifications and its final response. A streaming HTTP handler yields events on the originating POST. No event is broadcast to subscribers. The [timer fixture](../tests/delay/main.sexp) and [concurrency tests](../tests/interop/concurrency.test.mjs) exercise cancellation and interleaving with distinct numeric and string tokens.

- [Logging](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/logging) requires both a server capability and `io.modelcontextprotocol/logLevel` in the current request's `params._meta`. The [codec](../libs/mcp_sdk/logging.sexp) implements all eight syslog levels and arbitrary JSON data. The server sends only messages at or above the requested severity. July deprecates this protocol feature and removes the session-wide setter.
- [Progress](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/progress) uses the unprefixed `progressToken` in that same metadata. The [codec](../libs/mcp_sdk/progress.sexp) preserves the exact token type and accepts finite fractional updates with optional totals and messages. A new exchange resets the increasing sequence. Invalid tokens and unknown log levels return `-32602` before dispatch.
- The [client observer](../libs/mcp_sdk/client-events.sexp) chooses metadata per request. Both adapters validate recognized, requested notifications before delivering them. Unknown notifications, other active tokens, repeated or decreasing progress, and logs below the threshold are ignored. Delivery shares the original response deadline. The CLI uses a fresh numeric token for each exchange.

**TypeScript 2.5.0 compatibility.** When the stdio transport reads progress notifications and the final response together, the official client can remove the token before its queued `onprogress` callback runs. It then reports an unknown token. The [server tests](../tests/interop/events-server.test.mjs) verify every frame on the wire and account for those callback errors. The [Ship client](../tests/interop/events-client.test.mjs) delivers each notification before processing the next frame. For the TypeScript client, HTTP SSE delivered all callbacks in these tests.

## Streamable HTTP

The [July transport](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http) sends each message as a POST to one endpoint. It has no handshake, session ID or GET stream. [HttpServer](../libs/mcp_sdk/http-server.sexp) validates the configured Host, Origin, route, media types and body size. Configure the underlying HTTP listener's body limit too, since the handler receives a buffered request. The example uses Ship's 16 MiB limit.

`Protocol.parse` reads an envelope once. HTTP compares the mirrored fields to the submitted values before `Protocol.validate` checks whether this SDK supports the revision. This ordering distinguishes a header mismatch (HTTP 400, `-32020`) from an unsupported version (HTTP 400, `-32022`). Unknown methods return HTTP 404 with `-32601`. Accepted notifications receive an empty 202. JSON and SSE share the same registry, validation and dispatcher.

The [header codec](../libs/mcp_sdk/http-headers.sexp) walks static schema property paths, validates field names and applies the case-sensitive Base64 sentinel. Servers check bindings at startup. Clients collect them while paging through tool definitions. Starting a fresh listing resets the index. Annotated integers must fit the JavaScript safe range. An absent or null argument has no mirror.

The [client](../libs/mcp_sdk/http-client.sexp) opens a response stream for each POST. Its [incremental SSE decoder](../libs/mcp_sdk/sse.sexp) accepts split UTF-8, CR, LF and CRLF, joins data lines and ignores comments. Ordinary calls can deliver logs and progress through the same incremental decoder. Listen streams deliver acknowledged events as they arrive. The first matching terminal response ends the exchange. Dropping an unfinished response closes it, including on timeout. The time budget is checked between chunks. A blocking HTTP operation can overrun that budget until its own timeout.

Ship's `ChunkStream` producer can yield bytes. The SSE adapter sends a comment before dispatch, then individual notification events and a final response. The event adapter supports the `Events.Emit` effect inside the stream. Input validation runs before headers are committed. A rejected write stops the producer. Ship detects disconnects on write, so a running CPU-bound handler cannot be preempted by a disconnect. Effectful handlers can use the JSON adapter. Legacy HTTP transports remain outside this implementation.

### Stateless multicore HTTP

Both programs accept `--http PORT` or `--listen HOST:PORT`. Plain HTTP binds are limited to loopback. For multiple workers, bind a socket once in the supervisor and pass it to each [stateless transport server](../tests/transport/server/main.sexp). Use `--listen fd:3` for descriptor 3 or `--listen systemd` for socket activation. [HttpListen](../libs/mcp_sdk/http-listen.sexp) requires an explicit `--authority HOST[:PORT]` for inherited sockets. Ship reports a wildcard address on adoption, which would give the wrong Host check. Configure allowed origins separately.

[HttpServer.is_stateless](../libs/mcp_sdk/http-server.sexp) checks for subscriptions and task services. It cannot inspect the application context or authentication callbacks. The [greeter](../apps/greeter/main.sexp) always rejects inherited listeners because it maintains a counter and a change hub. It rejects `--conformance` and `--task-store` with inherited sockets before opening a task directory. Keep replay, nonce and revocation state in a shared store. Each worker has its own completion budget, so the aggregate limit grows with the worker count.

The [multicore integration tests](../tests/transport/multicore.test.mjs) exercise inherited `fd:3` and `systemd` workers serving concurrent HTTP connections. The inherited server disables spinning and accepts one connection per turn. A 1 ms delay before listening again gives other workers a chance to accept connections from the same burst. This limits a worker to roughly 1,000 new connections per second. Ordinary `--http` keeps the default batch of 32. On SIGTERM, workers close their own socket copies and drain pending writes until the configured deadline.

#### Upstream prerequisites

Ship `a1982691` lacks a TCP `SO_REUSEPORT` option for distributing short-lived connections among independent listeners. A supervisor would need to resolve an ephemeral port once before workers bind it. An in-process `--workers N` launcher would also need access to `ship_rt_self_exe` via `Std.Env.Service` or descriptor passing through `Std.Process.Command`. Today the runtime maps only descriptors 0–2 and creates sockets with `SOCK_CLOEXEC`. The `Std.Domain` worker capability list excludes TCP and reactor services.

### OAuth and authorization

[July authorization](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization) operates at the HTTP boundary. An external authorization server owns login, consent and token issuance. The SDK implements the MCP client and protected resource roles. Stdio and direct dispatch rely on the application for access control.

**Protected resources.** Pass an [authorization policy](../libs/mcp_sdk/authorization.sexp) as `~auth` when building the endpoint. Configure the canonical public URL and trusted issuers independently of request headers. The endpoint checks Host and Origin before answering even the public RFC 9728 metadata GET. POSTs reject query-string access tokens and ambiguous credentials. The application supplies a pure `~verify` callback that authenticates an opaque credential or verifies a signed token and returns a principal. Never trust an unverified JWT payload. The SDK enforces exact issuer, audience and expiry in Unix seconds plus baseline `~required` scopes before decoding MCP messages. A missing or invalid token gets 401. Malformed credentials get 400.

`~require` computes extra scopes from the validated request. Insufficient scope gets 403 with a Bearer challenge. `~allow` can deny an operation independently of scope. Optional `HttpServer.endpoint` argument `~bind` builds request-local context from the base context and principal before input collection or dispatch. Do not mutate shared identity in that callback. Every new HTTP POST passes through the same checks. A subscription is authorized when opened. Use `~allow` to check its filters and separate hubs for disjoint audiences. Applications that need immediate revocation must close affected long-lived streams.

**Clients.** Supply an [AuthClient.oauth](../libs/mcp_sdk/auth-client.sexp) provider as `~oauth` to [HttpClient.with_http](../libs/mcp_sdk/http-client.sexp). Use `Registration.Registered` for a trusted issuer and [OAuthFlow.Client](../libs/mcp_sdk/oauth-flow.sexp), or `Registration.Dynamic` with a client name, application type and an explicit issuer selection callback. The [CLI implementation](../apps/client/access.sexp) shows both. The consent callback receives an authorization URL and returns the complete redirect. Include its effects and `Std.Crypto.Random.Service` in the connection's effect row. The SDK defaults to HTTPS for the MCP resource and issuer. Enable `~loopback` only for local HTTP development.

1. Parse [Bearer challenges](../libs/mcp_sdk/auth-headers.sexp). Prefer `resource_metadata`, then try the path-specific and root well-known URLs. [Validate the resource](../libs/mcp_sdk/auth-discovery.sexp), select an approved issuer and try RFC 8414 followed by the applicable OpenID Connect discovery paths. Only missing endpoints trigger fallback. Exact issuer equality and advertised S256 support are mandatory.
2. Use the challenge scopes, falling back to resource metadata when absent. Send the resource indicator on authorization and token requests. Bind the redirect, issuer, random state and S256 verifier to one attempt. Validate state and RFC 9207 `iss` before exchanging a code or acting on an error. [Metadata and token exchanges](../libs/mcp_sdk/oauth-http.sexp) have a 1 MiB limit, disallow redirects and keep remote error bodies out of diagnostics.
3. On expiry or a 401, refresh when possible. An insufficient-scope 403 triggers new consent with the union of granted and required scopes. Each POST allows at most one retry of each kind. Network errors and partially read responses never trigger a replay. If the resource switches issuers, pinned credentials fail closed. [Dynamic registration](../libs/mcp_sdk/oauth-registration.sexp) requires a fresh approval and new credentials for the replacement issuer.

**Proof-bound tokens.** Supply a [P-256 signing key](../libs/mcp_sdk/oauth-proof.sexp) as `~key` to `AuthClient.oauth`. The issuer must advertise ES256 for DPoP. A resource proof binds the POST target, a fresh ID, issuance time and the access token hash. A token endpoint proof omits the hash. The client keeps the authorization server nonce separate from the resource nonce and limits each nonce challenge to one retry. A Bearer token response fails a proof-bound exchange.

**Service credentials.** [AuthClient.machine](../libs/mcp_sdk/auth-client.sexp) validates the protected resource and pins its issuer before [OAuthGrants.acquire](../libs/mcp_sdk/oauth-grants.sexp) checks the grant and authentication methods in issuer metadata. For enterprise authorization, the trusted identity provider exchanges the ID token for an assertion addressed to the authorization server. The application supplies fresh credentials if the grant expires or the resource rejects it. The greeter's own resource verifier accepts Bearer tokens only.

### Scheduled tool results

The [HTTP endpoint](../libs/mcp_sdk/http-server.sexp) advertises `extensions["io.modelcontextprotocol/tasks"]` only with a [Tasks.service](../libs/mcp_sdk/tasks.sexp). Pass the service as `~tasks` and run `Tasks.run` on the listener's scheduler. Register each tool with the normal registry, designate its task support as optional or required, and supply a preparation callback. A call can run synchronously, request input before scheduling, or schedule a short pure callback after a delay or an input round. See the [greeter examples](../apps/greeter/jobs.sexp).

The service checks per-request negotiation and binds each task to the issuer and subject on protected endpoints. Unauthenticated callers must keep the task ID private. All three task operations mirror `taskId` in `Mcp-Name`. `tasks/get` includes outstanding inputs or the terminal result or error. `tasks/update` validates all supplied answers for pending keys before committing any. `tasks/cancel` is idempotent.

**Clients.** [`ClientTasks`](../libs/mcp_sdk/client-tasks.sexp) is a separate module so that the extension is declared per request and never by `Client.call_tool`. The server alone decides whether a declaring call becomes a task, so `call_tool` returns either a tool result or a [`TaskView.Created`](../libs/mcp_sdk/task-view.sexp). Ordinary input rounds finish first, as the specification asks of servers. A task result in reply to a request that did not declare the extension is an invalid response. `TaskView.State` carries only the fields a status allows. The decoder reuses the [server's validation](../libs/mcp_sdk/task-status.sexp) and requires the `resultType` the extension mandates. `get` also rejects a snapshot for a different task ID. A completed result stays raw until the caller asks for a tool result, because the extension may cover other request types later.

`settle` polls with `tasks/get`, sleeping for the latest snapshot's `pollIntervalMs` on the session's timer. A floor of 50 ms stops a zero interval from spinning. The client fetches the first details immediately if creation reports a terminal state or `input_required`. `run_tool` validates timing options before invoking the tool. Time spent creating a task counts toward its polling deadline. One final poll at the deadline can arrive earlier than the server's interval. Each network operation still has its own timeout. Input requests go through the same [handler and capability check](../libs/mcp_sdk/input-client.sexp) as ordinary rounds. Acknowledgments are eventually consistent, so the client remembers answered keys for the duration of one `settle` call and never asks twice. The handler's round limit also bounds task updates. Cancellation uses `tasks/cancel` only and does not wait for the status to change. The HTTP client mirrors the task ID in `Mcp-Name`. Task IDs are not stored by the SDK. Persist them in the application to resume after a restart. Poll intervals and deadlines are capped at 2,147,483,647 ms because a larger value overflows the nanosecond clock and would wake at once.

Unlike the official TypeScript task client, `settle` without an input handler raises `:mcp.input_required` and leaves the task running. It never answers an elicitation with a synthetic cancel. The pinned conformance runner has no client-role task scenarios. The [scripted peer tests](../tests/interop/task-client-wire.test.mjs) and the [official server tests](../tests/interop/task-client-official.test.mjs) cover the client instead. TypeScript SDK 2.5.0 ships no task runtime, so the [official fixture](../tests/interop/fixtures/task-official.mjs) implements the extension through its server extension hooks.

**Status subscriptions.** A July [Tasks extension](https://github.com/modelcontextprotocol/ext-tasks/tree/main/schema/2026-07-28) client can pass `notifications.taskIds` to `subscriptions/listen`. On a task-enabled endpoint, declare the extension on that request or receive `-32021`. Servers without Tasks omit the filter from the acknowledgment. The server deduplicates IDs and acknowledges only accessible tasks. It registers the listener and captures the current state on one scheduler turn before yielding the acknowledgment. One snapshot follows for each accepted ID, even if that task has already finished. Each subsequent committed change produces a flat `notifications/tasks` payload with the same task details as `tasks/get` and the original subscription ID in `_meta`. A partial answer can change the pending requests without changing the status. Repeated answers and idempotent cancellation produce no event. Reconnect with a new subscription to receive a fresh snapshot. There is no event history.

**Persistent storage.** Use [`TaskStore.with_directory`](../libs/mcp_sdk/task-store.sexp) with the registered tools, preparation callback, recovery callback and `~serve` function. Its exclusive lock spans recovery, the HTTP listener and worker shutdown. A second process waits for the lock. Pass the service to `HttpServer.endpoint` as `~tasks`. Use `HttpServer.handle_stored` for JSON handlers, `stream` for pure SSE handlers or `respond` for event handlers. The [greeter](../apps/greeter/main.sexp) uses `Tasks.run_monitored` to report a storage failure once per outage. The scheduler retries failed transitions. A client operation that cannot commit returns an internal error and leaves the previous state visible.

Store only the application data needed for recovery in `Tasks.Job.state`. The recovery callback receives the tool name and this JSON value and returns a job with its pure finish callback, or `None` for an unsupported descriptor. The SDK restores the original delay, requests and validated answers. Keep callbacks safe to repeat if a process exits before the result is saved. Terminal snapshots drop the pending job. The SDK stores owner identity and application data. It excludes HTTP headers and credentials. Treat user inputs and results as sensitive.

The [file store](../libs/mcp_sdk/task-files.sexp) writes a sibling temporary file, closes it and atomically renames it before acknowledging or publishing a change. This protects against a process crash. Ship exposes no file or directory `fsync` for power-loss durability. Use a trusted, private directory for each logical endpoint. The store validates all snapshots before serving, rejects corruption and unknown versions, and ignores interrupted temporary writes. Limits are 256 tasks and 1 MiB per JSON file. If the final result exceeds that limit, the worker persists a small `failed` snapshot instead. Recovery counts elapsed wall time toward delays and expiration, then uses the monotonic clock while running. Two minutes of input inactivity cancels a waiting task. The service removes terminal records and their files after two minutes.

### July conformance probes

Run `make test-conformance` for the [frozen July requirements](https://github.com/modelcontextprotocol/conformance/blob/main/requirements/2026-07-28.yaml). The [driver](../tests/conformance/run.mjs) uses the locked `@modelcontextprotocol/conformance@0.2.0-alpha.12` with `--requirements 2026-07-28`. It runs the native greeter with `--conformance --http 0` and again with `--sse`. The [client adapter](../tests/interop/fixtures/client-conformance.mjs) drives the native CLI. The driver checks the scenario reports and client exits, including expected OAuth denials, and fails on unscored extension errors.

| Role | Required scenarios | Other scenarios |
| --- | ---: | ---: |
| Server, each HTTP mode | 37 | 10 Tasks scenarios and 3 pending header or schema scenarios |
| Client | 32 | 6 OAuth extensions and 1 later schema scenario |

The runner skips the pending task status notification scenario and two legacy initialization header checks on the stateless client. Separate [live notification tests](../tests/interop/task-notifications.test.mjs) validate the official extension schema and [storage tests](../tests/interop/task-storage.test.mjs) restart the native server after `SIGKILL`. Its July requirements exclude the separate authorization server role. The [OAuth adapter](../tests/interop/fixtures/auth-conformance.mjs) supplies local test credentials and acts as the browser and issuer selector. The Ship binary performs discovery, signing and token exchanges. These tests contact loopback fixtures only. Reports contain temporary OAuth credentials and should remain private.

After installing the runner, reproduce a single scenario from the project root with the following command.

```sh
tests/conformance/node_modules/.bin/conformance client --command 'node tests/interop/fixtures/client-conformance.mjs' --scenario sep-2322-client-request-state --spec-version 2026-07-28 --output-dir .build/request-state
```

## Integration path

The [workspace](../workspace.sexp) mounts both optional packages directly from the [nightly source](https://ship-lang.dev/releases.json). The [Makefile](../Makefile) pins and verifies the archive. This keeps third-party sources out of the repo. Verify redistribution terms before publishing a bundled build. A fresh workspace build and the tests under [tests/interop](../tests/interop) exercise two typed tools, a separate timer-based handler, cancellation, partial input frames, capacity limits and clean shutdown.

For an upstream port, move the shared protocol definitions and client together. The [registry and dispatcher](../libs/mcp_sdk/server.sexp) reuse `Mcp.Tool`, `Mcp.ToolDef` and `Mcp.ToolResult`. They never construct legacy `Mcp.State`. Keep the new dispatcher alongside the existing one until callers explicitly select a revision. The [server stdio adapter](../libs/mcp_sdk/stdio.sexp) owns the server's in-flight state. Preserve the handler signatures and run both the legacy tests and the July interoperability suite during integration.

### Upstream test compatibility

The rebuilt nightly compiler passes all 14 original `Mcp` tests natively. Its interpreter fails the blank-line framing assertion in `libs/mcp/json-rpc.sexp` at line 268. This also reproduces in a freshly extracted, unmodified Ship source tree with no `McpSdk` code. The standalone transport reads raw lines and bypasses the legacy `Line.read` parser. Its own tests pass with the rebuilt compiler in both modes.

To reproduce the upstream failure after `make`, run the single test in the dependency workspace.

```sh
.build/local/usr/local/bin/ship test --workspace .build/ship Mcp --mode interpreted \
  --test-name 'Line.write and Line.read round-trip newline-delimited payloads and skip blank lines'
```
