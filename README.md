<img src="assets/icon.svg" width="64" height="64" alt="">

# Ship MCP SDK

Native [Ship](https://ship-lang.dev/) SDK for [Model Context Protocol (MCP) `2026-07-28`](https://modelcontextprotocol.io/specification/2026-07-28) servers and clients over stdio and Streamable HTTP.

`McpSdk` compiles to standalone native binaries with no Node runtime or protocol proxy. It mounts Ship's optional `Mcp` and `JsonSchema` packages so one typed record defines both a tool's `inputSchema` and its argument decoder.

> [!NOTE]
> **Independent, experimental source release (Linux x86-64).** This is a community SDK, not an official `modelcontextprotocol` repository. The build downloads a checksum-pinned [Ship nightly archive](https://ship-lang.dev/download/) (`SHIP_SHA` in [Makefile](Makefile)). Build locally while [Ship redistribution terms](THIRD_PARTY_NOTICES) remain unconfirmed.

<details>
<summary>Table of Contents</summary>

- [Protocol Coverage](#protocol-coverage)
- [Quick Start](#quick-start)
  - [Build and Run the Examples](#build-and-run-the-examples)
  - [Build a Server](#build-a-server)
  - [Build a Client](#build-a-client)
- [Server Features](#server-features)
  - [Tools, Rich Content, and Caching](#tools-rich-content-and-caching)
  - [Resources, Templates, and Prompts](#resources-templates-and-prompts)
  - [Pagination, Completions, and Subscriptions](#pagination-completions-and-subscriptions)
  - [Logging, Progress, and Client Input](#logging-progress-and-client-input)
- [Client Features](#client-features)
  - [Session Operations](#session-operations)
  - [Notifications, Input Handlers, and Events](#notifications-input-handlers-and-events)
  - [CLI Reference (`mcp-client`)](#cli-reference-mcp-client)
- [Streamable HTTP, OAuth, and Tasks](#streamable-http-oauth-and-tasks)
  - [HTTP Transport and Header Mirroring](#http-transport-and-header-mirroring)
  - [OAuth 2.1 and Bearer Authorization](#oauth-21-and-bearer-authorization)
  - [Scheduled Tasks](#scheduled-tasks)
- [Build Profiles](#build-profiles)
  - [Choose a Build Profile](#choose-a-build-profile)
  - [Tune Garbage Collection](#tune-garbage-collection)
  - [Serial and Multicore Transports](#serial-and-multicore-transports)
  - [First Build and Offline Setup](#first-build-and-offline-setup)
- [Testing and Conformance](#testing-and-conformance)
- [Repository Layout](#repository-layout)
- [Contributing](#contributing)
- [Security](#security)
- [License](#license)

</details>

## Protocol Coverage

This SDK targets the stateless [`2026-07-28` MCP specification](https://modelcontextprotocol.io/specification/2026-07-28) and rejects legacy `initialize` sessions.

| Area | Server | Client | Key modules |
| --- | --- | --- | --- |
| Discovery, caching, pagination | Yes | Yes | [`server.sexp`](libs/mcp_sdk/server.sexp), [`pagination.sexp`](libs/mcp_sdk/pagination.sexp) |
| Typed tools, rich content, output schemas | Yes | Yes | [`tools.sexp`](libs/mcp_sdk/tools.sexp), [`block-tools.sexp`](libs/mcp_sdk/block-tools.sexp) |
| Resources, URI templates, prompts | Yes | Yes | [`resources.sexp`](libs/mcp_sdk/resources.sexp), [`prompts.sexp`](libs/mcp_sdk/prompts.sexp) |
| Completions and change subscriptions | Yes | Yes | [`completions.sexp`](libs/mcp_sdk/completions.sexp), [`changes.sexp`](libs/mcp_sdk/changes.sexp) |
| Request-scoped logging and progress | Yes | Yes | [`events.sexp`](libs/mcp_sdk/events.sexp), [`client-events.sexp`](libs/mcp_sdk/client-events.sexp) |
| Multi-round-trip input (elicitation, sampling, roots) | Yes | Yes | [`input-server.sexp`](libs/mcp_sdk/input-server.sexp), [`input-client.sexp`](libs/mcp_sdk/input-client.sexp) |
| Stdio transport (concurrent & serial) | Yes | Yes | [`stdio.sexp`](libs/mcp_sdk/stdio.sexp), [`client-pipe.sexp`](libs/mcp_sdk/client-pipe.sexp) |
| Streamable HTTP (JSON, SSE, `x-mcp-header`) | Yes | Yes | [`http-server.sexp`](libs/mcp_sdk/http-server.sexp), [`http-client.sexp`](libs/mcp_sdk/http-client.sexp) |
| OAuth 2.1, Bearer, DPoP, machine grants (HTTP) | Protected resource | Yes | [`authorization.sexp`](libs/mcp_sdk/authorization.sexp), [`auth-client.sexp`](libs/mcp_sdk/auth-client.sexp) |
| Scheduled Tasks extension (HTTP, persistent store) | Yes | Yes | [`tasks.sexp`](libs/mcp_sdk/tasks.sexp), [`client-tasks.sexp`](libs/mcp_sdk/client-tasks.sexp) |

## Quick Start

### Build and Run the Examples

On Linux x86-64, install the [Ship build prerequisites](https://ship-lang.dev/download/) plus Bash, GNU Make, Clang, `curl`, `tar`, `gzip`, `sha256sum`, and `flock` (`util-linux` on Debian). Run these commands from the repository root.

```sh
make
.build/mcp-client .build/greeter
.build/mcp-client --call add '{"a":19,"b":23}' .build/greeter
.build/mcp-client --timeout-ms 5000 --call greet '{"name":"Ship"}' .build/greeter
```

`make` downloads and verifies the pinned Ship archive, builds the local Ship CLI in `.build/local/`, and compiles the example server (`.build/greeter`) and CLI client (`.build/mcp-client`). Each stdout line from `mcp-client` is one JSON result; the `add` call returns `"structuredContent":{"sum":42}`.

To connect an external client to `.build/greeter`, point it at the binary's absolute path. For the official TypeScript client 2.5.0, pin the revision (`versionNegotiation: { mode: { pin: "2026-07-28" } }`) as in [tests/interop/client.test.mjs](tests/interop/client.test.mjs).

### Build a Server

This server registers a typed `greet` tool with [`McpSdk.server`](libs/mcp_sdk/server.sexp) and serves it over stdio.

```lisp
(mount Std)
(mount JsonSchema)
(mount Mcp)
(mount McpSdk)

(add
  (type Greeting (meta (JsonSchema.Schema true)) (record (.name String)))

  (fn greet ((input Greeting) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
    (McpSdk.Tools.text_parts ["Hello, " (.name input) "!"]))

  (fn (program) main ((_args (Std.Array String))) (returns Std.Exit)
    (effects Std.Console.Service Std.Console.Stdin.Service Std.Reactor.Service Std.Time.Clock.Service)
    (match (do
      (let server
        (McpSdk.server (~name "greeter") (~version "1.0.0")
          (~tools [(Mcp.tool (~name "greet") (~description "Greet someone by name") (~handle greet))])))
      (McpSdk.Stdio.serve server ())
      Std.Exit.Success)
      ((error _) (do (Std.Console.Service.eprint "Could not start server") (Std.Exit.Failure 1)))
      (status status))))
```

[`Tools.text_parts`](libs/mcp_sdk/tools.sexp) joins string fragments in one pre-sized buffer. Pass your application context in place of `()`, keep stdout exclusively for MCP messages, and handle `:mcp.registry` at startup (empty or duplicate tool names and non-object schemas are rejected). For a full example, see [apps/greeter/main.sexp](apps/greeter/main.sexp).

To use `McpSdk` from another Ship workspace, run `make deps` and register the `JsonSchema`, `Mcp`, and `McpSdk` libraries from [workspace.sexp](workspace.sexp) with adjusted paths.

### Build a Client

[`McpSdk.Client.with_stdio`](libs/mcp_sdk/client.sexp) starts a child server and shuts it down when the callback returns. This example calls the `add` tool in the full `.build/greeter` program.

```lisp
(mount Std)
(mount McpSdk)

(add
  (type Operands (record (.a Int) (.b Int)))

  (fn add ((session (at (local) McpSdk.Client.Session)))
    (returns (at (global) McpSdk.ClientResult.Call))
    (effects McpSdk.Client.Effects) (errors McpSdk.Client.Errors)
    (McpSdk.Client.call_tool session (~name "add") (~arguments (Operands .a 19 .b 23))))

  (fn example ((program String))
    (returns (at (global) McpSdk.ClientResult.Call))
    (effects McpSdk.Client.Effects) (errors McpSdk.Client.Errors)
    (McpSdk.Client.with_stdio (Std.Process.command program) (~use add))))
```

The returned [`ClientResult.Call`](libs/mcp_sdk/client-result.sexp) exposes `.content`, `.structured_content`, `.is_error`, and `.raw` JSON (decode structured output with `Std.Wire.from_value`). For Streamable HTTP, use [`McpSdk.HttpClient.with_http`](libs/mcp_sdk/http-client.sexp); all client operations work across both transports. See [libs/mcp_sdk/client-tests.sexp](libs/mcp_sdk/client-tests.sexp).

## Server Features

### Tools, Rich Content, and Caching

Pass `~tools` (`Mcp.tool`), `~rich_tools` ([`McpSdk.Tools.define`](libs/mcp_sdk/tools.sexp)), and fixed no-argument `~blocks` ([`McpSdk.BlockTools`](libs/mcp_sdk/block-tools.sexp)) to `McpSdk.server`. All three share one namespace, list in that order, and paginate with a single cursor.

- **Server identity and hints:** pass `~instructions`, `~title`, `~description`, `~website_url`, and `~icons` (stored in [`Metadata.Implementation`](libs/mcp_sdk/metadata.sexp)). Pass `(~cache (McpSdk.CachePolicy .ttl_ms 1000))` to advertise private caching across discovery, listings, and reads (default `0` ms, `"private"`; set `.scope "public"` only for responses safe to share across callers).
- **Output schemas:** if you set `~output_schema`, successful handlers must return `.structured_content`; applications validate the value against the schema. See [libs/mcp_sdk/tools-tests.sexp](libs/mcp_sdk/tools-tests.sexp) and [apps/greeter/conformance-tools.sexp](apps/greeter/conformance-tools.sexp).

<details>
<summary>Example: rich tool with mixed content blocks and annotations</summary>

```lisp
(fn card ((input Greeting) (_ctx Unit)) (returns (at (global) McpSdk.Tools.Result))
  (McpSdk.Tools.Result .content [
    (McpSdk.Prompts.text_content (++ "Hello, " (.name input)))
    (McpSdk.Prompts.embedded_text_resource (~uri "example://card") (~text (.name input)))]))

(fn cards () (returns (at (global) (McpSdk.Tools.Tool Unit)))
  (McpSdk.Tools.define (~name "card") (~description "Render a greeting")
    (~title "Greeting card") (~handle card)
    (~annotations (McpSdk.Tools.Annotations .read_only (Std.Option.Some true)))))
```

</details>

### Resources, Templates, and Prompts

Pass `~resources`, `~templates`, and `~prompts` to `McpSdk.server`. Discovery advertises only registered capabilities. See [apps/greeter/catalog.sexp](apps/greeter/catalog.sexp) and [libs/mcp_sdk/catalog-tests.sexp](libs/mcp_sdk/catalog-tests.sexp).

- **Resources** ([`resources.sexp`](libs/mcp_sdk/resources.sexp)): pair a `Resources.Definition` with a reader returning `Resources.text` or `Resources.binary` entries, or raise `:mcp.not_found` (emits `-32602` with `error.data.uri`).
- **URI templates**: use `Resources.TemplateDefinition` with a `.uri_template` such as `test://template/{id}/data`. Exact URIs match before templates; each variable matches one nonempty path segment and is decoded once into `.variables`. Unsupported RFC 6570 expressions fail registration.
- **Prompts** ([`prompts.sexp`](libs/mcp_sdk/prompts.sexp)): pair a `Prompts.Definition` with a renderer receiving a string map and returning `Prompts.Rendered` (`Prompts.user_text`, `Prompts.assistant_text`, images, audio, resource links, embedded resources).
- **Safety:** registering a URI never opens files or fetches URLs. Validate decoded template variables (which may contain `/` or `..`) and extra prompt arguments before accessing resources.

### Pagination, Completions, and Subscriptions

- **Pagination:** pass `~page_size` (default `100`). Listings preserve registration order and issue opaque cursors.
- **Completions:** pass `~completions` taking [`Completions.Query`](libs/mcp_sdk/completions.sexp) and context. The SDK validates references and argument names first, returns empty lists for static URIs, caps results at 100 (`Completions.match_prefix` ranks simple lists), and enforces a shared default limit of 60 requests/s (`~completions_per_second`).
- **Subscriptions:** pass a [`Changes.hub`](libs/mcp_sdk/changes.sexp) as `~changes` with `~tools`, `~prompts`, `~resources`, and an `~accept` URI predicate. Publish `Subscriptions.Event.*` on updates and call `Changes.close` on shutdown. Keep separate hubs for separate authorization scopes. On HTTP, run `Changes.keep_alive` alongside the listener.

### Logging, Progress, and Client Input

- **Events:** declare `McpSdk.Events.Emit` on handlers and call [`Events.progress`](libs/mcp_sdk/events.sexp) or `Events.log`. Pass `(~logging true)` to advertise logs (deprecated in `2026-07-28`, per-request only), and serve with `Stdio.serve_events` or `HttpServer.respond` (default `~max_events 256`).
- **Multi-round-trip input:** pass `~inputs` ([`input-server.sexp`](libs/mcp_sdk/input-server.sexp)) to request elicitation, sampling, or roots on `tools/call`, `resources/read`, or `prompts/get`. Return `Step.Pass`, `Step.Need` (validated via `InputServer.collect`), or `Step.Ready`. See [apps/greeter/inputs.sexp](apps/greeter/inputs.sexp) and [multi-round-trip security notes](docs/ship-mcp-design.md#multi-round-trip-requests).

## Client Features

### Session Operations

All operations work over both `Client.with_stdio` and `HttpClient.with_http`. List calls accept `~cursor` and return `.next_cursor` and `.cache`; results retain raw JSON in `.raw`.

| Operation | Result |
| --- | --- |
| `Client.discover` | Server identity, supported revisions, capabilities, cache hints |
| `Client.list_tools` | Tool definitions page, cache hints, optional `.next_cursor` |
| `Client.call_tool` | Completed `ClientResult.Call` from a record or JSON object `~arguments` |
| `Client.list_resources` / `list_resource_templates` | Direct resources or URI templates in `.items` |
| `Client.read_resource` | `.contents` items with URI, optional MIME type, `.text` or decoded `Std.Bytes` `.blob` |
| `Client.list_prompts` / `get_prompt` | Prompt definitions or rendered `.messages` |
| `Client.complete` | Ranked `.completion` suggestions (`.values`, `.total`, `.has_more`) |
| `Client.listen` | Subscription stream delivered through the `ClientStream.Deliver` effect |
| `ClientTasks.run_tool` | Completed tool result, polling automatically if scheduled as a task |

`Client.with_stdio` accepts `~name`, `~version`, `~timeout_ms` (`30000` default), and `~max_line_bytes` (`16 MiB` default), with one outstanding request at a time. Remote errors raise `:mcp.rpc` and keep the session open; timeouts attempt `notifications/cancelled` and raise `:mcp.timeout`; interrupted I/O or invalid frames require a new session.

### Notifications, Input Handlers, and Events

- **Subscriptions:** handle `ClientStream.Deliver` in `Client.listen`, returning `true` to continue or `false` to cancel (`notifications/cancelled` on stdio or closing the HTTP stream).
- **Client inputs:** pass [`InputClient.Handler`](libs/mcp_sdk/input-client.sexp) as `~inputs` and advertise only capabilities you implement (`Elicitation`, `Sampling`, `Roots`; default `.max_rounds` is `8`). Sampling and roots are deprecated in `2026-07-28` and remain opt-in.
- **Request events:** pass [`ClientEvents.Observer`](libs/mcp_sdk/client-events.sexp) as `~events` to attach per-request log levels and progress tokens and receive validated notifications.

<details>
<summary>Examples: subscriptions, input handler, and event observer in Ship</summary>

```lisp
;; Listen for resource updates until the first change arrives
(match (McpSdk.Client.listen session (McpSdk.Subscriptions.Filter .uris ["test://template/greetings/data"]))
  (_ ())
  ((effect (McpSdk.ClientStream.Deliver event _raw))
    (match event
      ((McpSdk.Subscriptions.Event.Acknowledged accepted) (> (Std.Array.len (.uris accepted)) 0))
      ((McpSdk.Subscriptions.Event.Updated uri) (do (Std.Console.Service.print uri) false))
      (_ true))))
```

```lisp
;; Share one explicit file:// root when requested by a server
(let handler (type (McpSdk.InputClient.Handler))
  (McpSdk.InputClient.Handler .support (McpSdk.Inputs.Support .roots true)
    .answer (fn ((_key String) (_input McpSdk.Inputs.Request))
      (returns (at (global) Std.Wire.Value))
      (McpSdk.Roots.result [(McpSdk.Roots.Root .uri "file:///workspace")]))))
(McpSdk.Client.with_stdio (Std.Process.command program (~args ["--inputs"])) (~inputs handler)
  (~use (fn ((session (at (local) McpSdk.Client.Session)))
    (McpSdk.Client.read_resource session (~uri "test://inputs/roots")))))
```

```lisp
;; Observe info logs and progress updates on tools/call
(let events (type (McpSdk.ClientEvents.Observer (effects Std.Console.Service)))
  (McpSdk.ClientEvents.Observer
    .select (fn ((req McpSdk.Protocol.Request))
      (if (== (.method req) "tools/call")
        (McpSdk.Events.Options .level (Std.Option.Some McpSdk.Logging.Level.Info)
          .token (Std.Option.Some (Std.Clone.clone (.id req))))
        (McpSdk.Events.Options)))
    .receive (fn ((event McpSdk.Events.Event) (_raw Std.Wire.Value))
      (match event
        ((McpSdk.Events.Event.Log msg) (Std.Console.Service.eprint (McpSdk.Logging.name (.level msg))))
        ((McpSdk.Events.Event.Progress update) (Std.Console.Service.eprint (Std.Float.literal (.progress update))))))))
```

</details>

### CLI Reference (`mcp-client`)

Run `.build/mcp-client --help` for the full flag grammar. Replace the trailing stdio server command with `--http http://127.0.0.1:8080/mcp` for Streamable HTTP. A tool returning `isError: true` exits `0`; protocol and transport errors exit nonzero.

<details>
<summary>CLI examples: resources, prompts, paging, completions, events, and client input</summary>

```sh
# Resources, URI templates, and prompts
.build/mcp-client --resources .build/greeter
.build/mcp-client --templates .build/greeter
.build/mcp-client --read test://static-text .build/greeter
.build/mcp-client --read test://static-binary .build/greeter
.build/mcp-client --read 'test://template/caf%C3%A9/data' .build/greeter
.build/mcp-client --prompts .build/greeter
.build/mcp-client --prompt test_prompt_with_arguments '{"arg1":"hello","arg2":"world"}' .build/greeter

# Paging and completions
.build/mcp-client --prompts .build/greeter --page-size 1
.build/mcp-client --complete '{"ref":{"type":"ref/prompt","name":"test_prompt_with_arguments"},"argument":{"name":"arg1","value":"par"}}' .build/greeter
.build/mcp-client --complete '{"ref":{"type":"ref/resource","uri":"test://template/{id}/data"},"argument":{"name":"id","value":"1"}}' .build/greeter

# Request-scoped logs and progress (emitted as JSON lines on stderr)
.build/mcp-client --log-level info --progress --call greet '{"name":"Ada"}' .build/greeter --events
.build/mcp-client --log-level warning --call test_logging_tool '{}' .build/greeter --events
.build/mcp-client --progress --call test_tool_with_progress '{}' .build/greeter --events

# Interactive client input (prompts printed on stderr; one JSON reply per line on stdin)
printf '%s\n' '{"action":"accept","content":{"name":"Ada"}}' | \
  .build/mcp-client --inputs --call test_input_required_result_elicitation '{}' .build/greeter --inputs
printf '%s\n' '{"roots":[{"uri":"file:///workspace","name":"Demo"}]}' | \
  .build/mcp-client --inputs --read test://inputs/roots .build/greeter --inputs
printf '%s\n' '{"role":"assistant","model":"example","content":{"type":"text","text":"Paris"}}' | \
  .build/mcp-client --inputs --call test_input_required_result_sampling '{}' .build/greeter --inputs
```

</details>

## Streamable HTTP, OAuth, and Tasks

### HTTP Transport and Header Mirroring

Run the server and client in separate terminals. The greeter binds to loopback. Use `--http 0` to pick a free port or `--sse` to stream replies.

```sh
# Terminal 1
.build/greeter --http 8080 --sse

# Terminal 2
.build/mcp-client --call add '{"a":19,"b":23}' --http http://127.0.0.1:8080/mcp
```

- **Endpoints:** construct [`HttpServer.endpoint`](libs/mcp_sdk/http-server.sexp) once with a trusted `~authority` (default path `/mcp`, `~origins` empty, `~max_body_bytes 16 MiB`). Serve JSON with `HttpServer.handle`, pure SSE with `HttpServer.stream`, or event-emitting replies with `HttpServer.respond`.
- **Loopback & deployment:** `--http PORT` and `--listen HOST:PORT` restrict plain HTTP to loopback (`127.0.0.1`, `[::1]`, `localhost`) and validate exact `Host` and `Origin`. Put remote endpoints behind TLS with an authorization policy.
- **Tool header mirroring (`x-mcp-header`):** clients index [`x-mcp-header`](libs/mcp_sdk/http-headers.sexp) annotations during `tools/list`, drop tools with invalid annotations, and mirror annotated fields into `Mcp-Param-*` headers. Servers verify headers against the body before dispatch (`-32020` on mismatch). Keep secrets out of mirrored fields.
- **Client HTTP behavior:** [`HttpClient.with_http`](libs/mcp_sdk/http-client.sexp) accepts JSON or SSE on every POST, stops as soon as the final correlated SSE event arrives, enforces `~timeout_ms` (`30000`) and `~max_response_bytes` (`16 MiB`), never follows redirects, and skips loading the system CA store on fixed plain-HTTP URLs when OAuth is disabled.

<details>
<summary>Example: live resource subscriptions over HTTP SSE</summary>

```sh
# Terminal 1
.build/greeter --http 8080

# Terminal 2: subscribe (acknowledgment counts toward --count)
.build/mcp-client --listen '{"resourceSubscriptions":["test://template/greetings/data"]}' \
  --count 2 --http http://127.0.0.1:8080/mcp

# Terminal 3: trigger an update after notifications/subscriptions/acknowledged arrives
.build/mcp-client --call greet '{"name":"Ada"}' --http http://127.0.0.1:8080/mcp
```

</details>

### OAuth 2.1 and Bearer Authorization

Authorization is opt-in and HTTP-only. On the server, pass an [`Authorization`](libs/mcp_sdk/authorization.sexp) policy as `~auth` with your canonical public URL, trusted issuers, scopes, and pure `~verify` callback. On the client, pass a fixed `~authorization` header or [`AuthClient.oauth` / `AuthClient.machine`](libs/mcp_sdk/auth-client.sexp) as `~oauth`.

Keep tokens and secrets out of command-line arguments. The client requires HTTPS except on explicit loopback addresses, pins metadata to the MCP and issuer origins, and never follows redirects.

<details>
<summary>CLI examples: protected demo endpoint, interactive PKCE, DPoP, and service grants</summary>

```bash
# Protected greeter with temporary opaque Bearer tokens (demo verifier in apps/greeter/access.sexp)
(
  set -e
  export MCP_ACCESS_TOKEN=$(openssl rand -hex 32)
  export MCP_READ_TOKEN=$(openssl rand -hex 32)
  coproc GREETER { exec .build/greeter --auth https://issuer.example/tenant --http 0 --sse; }
  trap 'kill "$GREETER_PID"' EXIT
  read -r url <&"${GREETER[0]}"
  .build/mcp-client --bearer-env MCP_READ_TOKEN --http "$url"
  .build/mcp-client --bearer-env MCP_ACCESS_TOKEN --call greet '{"name":"Ship"}' --http "$url"
)
```

```sh
# Interactive OAuth 2.1 with PKCE (paste the full redirect URL on stdin)
.build/mcp-client --oauth "$ISSUER" "$CLIENT_ID" "$REDIRECT_URI" --http "$MCP_URL"

# Only --oauth accepts --client-secret-env METHOD NAME.
# METHOD is client_secret_basic or client_secret_post.
# Both --oauth and --oauth-register REDIRECT_URI accept these flags:
#   --offline-access
#   --dpop-env NAME   (P-256 PKCS#8 PEM with uncompressed public point; requires ES256)

# Non-interactive service grant (MCP_CREDENTIALS JSON with type, client_id, and grant fields)
.build/mcp-client --oauth-grant "$ISSUER" MCP_CREDENTIALS --http "$MCP_URL"
```

Supported `--oauth-grant` types ([`oauth-grants.sexp`](libs/mcp_sdk/oauth-grants.sexp)): `client_secret_basic` (`client_secret`), `private_key_jwt` (`private_key_pem`), `workload` (`assertion`), and `enterprise` (`client_secret`, `idp_client_id`, `idp_id_token`, `idp_issuer`, `idp_token_endpoint`). See [OAuth design notes](docs/ship-mcp-design.md#oauth-and-authorization).

</details>

### Scheduled Tasks

The HTTP [Tasks extension](https://github.com/modelcontextprotocol/ext-tasks/blob/main/specification/2026-07-28/tasks.md) supports long-running tool calls with polling, interactive inputs, cancellation, SSE status subscriptions (`notifications/tasks`), and crash-safe directory storage ([`task-store.sexp`](libs/mcp_sdk/task-store.sexp): one writer per directory, up to 256 tasks, 1 MiB per snapshot, 2-minute idle input and terminal retention).

- **Client API:** [`ClientTasks`](libs/mcp_sdk/client-tasks.sexp) (`run_tool`, `call_tool`, `get`, `settle`, `update`, `cancel`) and [`TaskView`](libs/mcp_sdk/task-view.sexp) (`terminal`, `status`, `call`, `flat`). Ordinary `Client.call_tool` never declares the Tasks extension.
- **Server API:** [`Tasks.service`](libs/mcp_sdk/tasks.sexp) and `TaskStore.with_directory`; see [apps/greeter/jobs.sexp](apps/greeter/jobs.sexp) and [scheduled tool results](docs/ship-mcp-design.md#scheduled-tool-results).

<details>
<summary>CLI examples: task lifecycle, inputs, and live status subscriptions</summary>

```sh
# Terminal 1
umask 077
.build/greeter --task-store "$HOME/.local/state/ship-greeter" --http 8080

# Terminal 2 (requires jq)
url=http://127.0.0.1:8080/mcp
.build/mcp-client --task call slow_compute '{"seconds":5,"label":"ready"}' --http "$url"

# Start, poll with a deadline, cancel, and inspect
task_id=$(.build/mcp-client --task start slow_compute '{"seconds":30,"label":"later"}' --http "$url" | jq -er 'select(.taskId).taskId')
# The two-second deadline expires before the 30-second task finishes.
.build/mcp-client --wait-ms 2000 --task wait "$task_id" --http "$url"
.build/mcp-client --task cancel "$task_id" --http "$url"
.build/mcp-client --task get "$task_id" --http "$url"

# Answer a task input request
printf '%s\n' '{"action":"accept","content":{"confirm":true}}' | \
  .build/mcp-client --inputs --task call confirm_delete '{"filename":"draft.txt"}' --http "$url"

# The server sends an acknowledgment and the cancelled task's final status.
filter=$(jq -cn --arg id "$task_id" '{taskIds:[$id]}')
.build/mcp-client --listen "$filter" --count 2 --http "$url"
```

</details>

## Build Profiles

### Choose a Build Profile

| Command | Use case | Output directory | Post-GC allocation budget |
| --- | --- | --- | --- |
| `make` | Development, debugging, and profiling | `.build/` | Greater of `4 MiB` and `2×` live set |
| `make release` | Throughput with dynamic glibc linking | `.build/release/` | Greater of `512 KiB` and `2×` live set |
| `make compact` | Lower resident memory with static PIE binaries (musl) | `.build/compact/` | Greater of `160 KiB` and `1×` live set |

Use the standard build for debugging or profiling with DWARF stack traces. Release and compact strip symbols and omit the unwind tables for Ship code. Both use [whole-program optimization](scripts/release.sh) and require Clang 19, `awk`, and `sed`. Set `CLANG` to choose the compiler executable.

Release requires Linux on x86-64 or aarch64 with a compatible Ship toolchain. CI tests x86-64 only. Compact requires Linux x86-64, GCC, and `dpkg-deb`. It downloads `musl-dev` from a dated Debian snapshot into `.build/musl/`. Set `MUSL_ARCHIVE` to a saved package or `MUSL_URL` to an alternate download. Both must match `MUSL_SHA`. Include `.build/compact/musl-copyright` with any authorized distribution of compact binaries.

### Tune Garbage Collection

The live set consists of the objects that survive a collection. The budget controls how much the program allocates before the next collection. It places no ceiling on memory use. Smaller budgets can reduce resident memory at the cost of more frequent collections.

Set `RELEASE_GC_FLOOR_KIB` to a whole number of KiB (minimum 64, default 512). `make` rebuilds the requested binaries when the setting changes. Repeat the override when testing.

```sh
make release RELEASE_GC_FLOOR_KIB=4096       # Restore Ship's 4 MiB floor
make test-release RELEASE_GC_FLOOR_KIB=4096  # Test with that floor
make release                                 # Return to the 512 KiB default
```

### Serial and Multicore Transports

- **Concurrent defaults:** use `Stdio.serve` / `Stdio.serve_events` and `HttpServer.handle` / `stream` / `respond` for handlers that wait on I/O, emit events, stream SSE, or need in-flight cancellation. Concurrent stdio runs up to `~max_in_flight` (`32`) requests (`429` above limit) with cooperative `Std.Fiber.check_cancel`.
- **Opt-in serial transports:** for short, pure handlers, [`Stdio.serve_serial`](libs/mcp_sdk/stdio.sexp) batches pipelined replies and [`HttpListener.serve_serial`](libs/mcp_sdk/http-listener.sexp) tracks only active peers per wakeup (`O(active)`), sleeping between bursts by default (`~spin_us 0`; optional `~spin_us 50`, capped at `100`, helps one dedicated local caller at higher idle CPU). Both automatically fall back to concurrent serving when stateful or streaming features are enabled.
- **Stateless multicore HTTP:** stateless servers (`HttpServer.is_stateless`, such as [tests/transport/server/main.sexp](tests/transport/server/main.sexp)) accept `--listen fd:<N>` or `--listen systemd` with `--authority HOST[:PORT]`. See [stateless multicore HTTP](docs/ship-mcp-design.md#stateless-multicore-http).

### First Build and Offline Setup

Run `make deps` to fetch Ship and verify `SHIP_SHA`. As of 17 December 2026, Ship's versioned source URL returns HTTP 404 while its [rolling nightly](https://ship-lang.dev/download/) matches `SHIP_SHA`. Save `.build/ship-<SHA-256>.tar.gz` outside the checkout if you need reproducible builds after a nightly rotation:

```sh
make deps SHIP_URL=https://mirror.example/ship-source.tar.gz
make SHIP_ARCHIVE=/path/to/ship-source.tar.gz
```

Pass `SHIP=/absolute/path/to/ship` (and `SHIPC=/absolute/path/to/shipc` for optimized builds) to reuse an installed compatible toolchain; the optional `Mcp`, `JsonSchema`, and POSIX runtime files still come from the verified archive.

## Testing and Conformance

```sh
make check-static      # Ship provenance check, shell syntax, and JavaScript syntax
make test-build        # Offline tests of archive bootstrap and release.sh guards
make test-ship         # Ship interpreter and native unit tests
make test-interop      # Subprocess tests, July schemas, and official TypeScript peers
make test-transport    # Serial stdio, HTTP, and multicore transport tests
make test              # All five checks above
make test-gc-stress    # Native and transport tests under SHIP_GC=stress
make test-conformance  # Official MCP 2026-07-28 conformance (server JSON, server SSE, client)
make test-release      # Full verification on release binaries
make test-compact      # Full verification on compact binaries
```

Both optimized test targets run transport, interoperability, and conformance suites, and repeat serial stdio and HTTP tests under `SHIP_GC=stress`.

- **Interop & conformance:** require Node.js 20+ and npm (fetches checksum-verified core and Tasks schemas and locked packages in [tests/interop](tests/interop) and [tests/conformance](tests/conformance/run.mjs)). Failed runs keep reports in `.build/conformance-*`. Keep these private because OAuth traces contain temporary credentials. See [conformance notes](docs/ship-mcp-design.md#july-conformance-probes).
- **Native-only unit tests:** [tests/signing](tests/signing) (X509 signing) and [tests/timers](tests/timers) (`Std.Timer` virtual clock) run natively because Ship's interpreter denies those host calls.
- **CI:** [`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs `make test test-conformance test-gc-stress test-release test-compact` in a clean Linux x86-64 container on pushes to `main` and pull requests.

## Repository Layout

| Path | Contents |
| --- | --- |
| [`libs/mcp_sdk/`](libs/mcp_sdk) | Core SDK modules and Ship unit tests (`*-tests.sexp`, excluded from optimized builds) |
| [`apps/greeter/`](apps/greeter/main.sexp) | Example MCP server (tools, catalog, events, inputs, OAuth demo, tasks, conformance fixtures) |
| [`apps/client/`](apps/client/main.sexp) | Standalone native `mcp-client` CLI for stdio and Streamable HTTP |
| [`docs/`](docs/ship-mcp-design.md) | [Architecture and design notes](docs/ship-mcp-design.md) |
| [`scripts/`](scripts/release.sh) | Verified archive bootstrap (`bootstrap.sh`) and whole-program Linux builds (`release.sh`) |
| [`tests/`](tests/) | Interoperability tests, official conformance runner, signing/timer tests, and transport tests |

## Contributing

Keep pull requests scoped and run `make test test-conformance` (plus `make test-release test-compact` when changing build scripts, transports, or runtime-sensitive paths) before opening a PR. Bug reports should include the build profile, reproduction commands, and expected [MCP `2026-07-28`](https://modelcontextprotocol.io/specification/2026-07-28) behavior.

## Security

- **Transport boundaries:** plain HTTP listeners default to loopback only (`127.0.0.1`, `[::1]`, `localhost`) and validate exact `Host` and `Origin` headers. Deploy remote endpoints behind TLS with an authorization policy.
- **Credentials and state:** pass tokens and client secrets through environment variables rather than command arguments, keep secrets out of `x-mcp-header` fields, restrict `--task-store` directories to the service account (`umask 077`), and keep failed `.build/conformance-*` reports private because OAuth traces include temporary credentials.
- **Vulnerability reports:** report suspected OAuth, authorization, or transport vulnerabilities privately through GitHub Security Advisories instead of opening a public issue.

## License

The SDK, examples, and documentation are licensed under the [MIT License](LICENSE) (Copyright (c) 2026 Paxton Maurer).

Build from source using the verified Ship download. Permission to redistribute Ship or prebuilt binaries containing its runtime has not yet been confirmed. See [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES) for third-party notices.
