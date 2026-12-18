(add
  (module HttpServerTests
    (type GreetInput (meta (JsonSchema.Schema true)) (record (.name String)))

    (fn greet ((input GreetInput) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult.text (++ "Hello, " (.name input))))

    (fn sample_server () (returns (at (global) (Server Unit))) (effects) (errors (:mcp.registry String))
      (server (~name "http-server-tests") (~version "1.0.0")
        (~tools [
          (Mcp.tool (~name "greet") (~description "Greet") (~handle greet))
          (Mcp.tool (~name "水") (~description "Unicode tool") (~handle greet))])))

    (fn post_req ((headers (Std.Array Std.Http.Header)) (body Std.Bytes) (?path String (= "/mcp")) (?query String (= "")))
      (returns (at (global) Std.Http.Request)) (effects) (errors)
      (Std.Http.Request.for_path Std.Http.Method.Post path query headers body))

    (fn reply_status ((decision HttpServer.Decision)) (returns Int) (effects) (errors)
      (match decision
        ((HttpServer.Decision.Reply resp) (.status resp))
        ((HttpServer.Decision.Run _ _) 0)))

    (fn reply_error_code ((decision HttpServer.Decision)) (returns (Std.Option Int)) (effects) (errors)
      (match decision
        ((HttpServer.Decision.Reply resp)
          (match (Std.Json.parse_bytes (.body resp))
            ((error _) Std.Option.None)
            ((Std.Wire.Value.Object fields)
              (match (Std.Map.get fields "error")
                ((Std.Option.Some (Std.Wire.Value.Object err))
                  (match (Std.Map.get err "code")
                    ((Std.Option.Some (Std.Wire.Value.Number num)) (Std.String.to_int num))
                    (_ Std.Option.None)))
                (_ Std.Option.None)))
            (_ Std.Option.None)))
        (_ Std.Option.None)))

    (fn call_body ((tool String) (?version String (= Protocol.version))) (returns (at (global) Std.Bytes)) (effects) (errors)
      (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"" (hole tool)
        "\",\"arguments\":{\"name\":\"world\"},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))

    (fn list_body () (returns (at (global) Std.Bytes)) (effects) (errors)
      (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))

    (test "Host, Origin, and query checks enforce case-insensitive Host, exact opt-in Origin, and safe query"
      (let ep (HttpServer.endpoint (sample_server) (~authority "localhost:8080") (~origins ["https://app.example"])))
      (let body (list_body))
      (let base [
        (Std.Http.Header.text "content-type" "application/json")
        (Std.Http.Header.text "accept" "application/json, text/event-stream")
        (Std.Http.Header.text "mcp-protocol-version" Protocol.version)
        (Std.Http.Header.text "mcp-method" "tools/list")])
      ; Case-insensitive Host and matching Origin succeed.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "HOST" "LOCALHOST:8080")
                                     (Std.Http.Header.text "Origin" "https://app.example")] base) body))) 0))
      ; Duplicate Host, missing Host, Origin null, unlisted Origin, duplicate Origin -> 403.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "localhost:8080")
                                     (Std.Http.Header.text "host" "localhost:8080")] base) body))) 403))
      (#expect (== (reply_status (HttpServer.prepare ep (post_req base body))) 403))
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "localhost:8080")
                                     (Std.Http.Header.text "Origin" "null")] base) body))) 403))
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "localhost:8080")
                                     (Std.Http.Header.text "Origin" "https://evil.example")] base) body))) 403))
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "localhost:8080")
                                     (Std.Http.Header.text "Origin" "https://app.example")
                                     (Std.Http.Header.text "origin" "https://app.example")] base) body))) 403))
      ; Query with access_token -> 400; benign query -> ok.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "localhost:8080")] base) body
          (~query "Access_Token=secret")))) 400))
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "localhost:8080")] base) body
          (~query "foo=bar")))) 0)))

    (test "HttpServer.is_stateless rejects Changes.Hub and Tasks.Service while allowing pure and stateless-auth endpoints"
      (let pure_ep (HttpServer.endpoint (sample_server) (~authority "127.0.0.1:8080")))
      (#expect (HttpServer.is_stateless pure_ep))
      (let policy (Authorization.policy (~resource "https://mcp.example/mcp")
        (~issuers ["https://auth.example"])
        (~verify (fn ((_token String)) (returns (at (global) (Std.Option Authorization.Principal))) Std.Option.None))))
      (let auth_ep (HttpServer.endpoint (sample_server) (~authority "mcp.example") (~auth policy)))
      (#expect (HttpServer.is_stateless auth_ep))
      (let hub (Changes.hub (~tools true)))
      (let changes_srv (server (~name "with-changes") (~version "1.0.0") (~changes hub)
        (~tools [(Mcp.tool (~name "greet") (~description "Greet") (~handle greet))])))
      (let changes_ep (HttpServer.endpoint changes_srv (~authority "127.0.0.1:8080")))
      (#expect (Std.Bool.not (HttpServer.is_stateless changes_ep)))
      (provide (((Std.Crypto.Random.Fixed b"01234567890123456789012345678901") Std.Crypto.Random.Service))
        (let task_svc (Tasks.service (Std.Map (=> "greet" Tasks.Support.Optional))
          (fn ((_req Protocol.Request)) (returns (at (global) Tasks.Plan)) Tasks.Plan.Immediate)))
        (let tasks_ep (HttpServer.endpoint (sample_server) (~authority "127.0.0.1:8080") (~tasks task_svc)))
        (#expect (Std.Bool.not (HttpServer.is_stateless tasks_ep)))))

    (test "explicit authority under inherited fd:<N> pins Host and Origin instead of wildcard 0.0.0.0:<port>"
      (let target (HttpListen.prepare "fd:3" (Std.Option.Some "127.0.0.1:8443")))
      (let authority (HttpListen.resolve_authority target "0.0.0.0:8443"))
      (#expect (== authority "127.0.0.1:8443"))
      (let ep (HttpServer.endpoint (sample_server) ~authority (~origins ["http://127.0.0.1:8443"])))
      (#expect (HttpServer.is_stateless ep))
      (let base [
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/list")])
      ; Explicit authority and matching Origin succeed.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "127.0.0.1:8443")
                                     (Std.Http.Header.text "Origin" "http://127.0.0.1:8443")] base) (list_body)))) 0))
      ; Wildcard 0.0.0.0:<port> reported by rt.tcp.adopt.fd is rejected with 403.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "0.0.0.0:8443")] base) (list_body)))) 403))
      ; Foreign Origin is rejected with 403.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append [(Std.Http.Header.text "Host" "127.0.0.1:8443")
                                     (Std.Http.Header.text "Origin" "http://0.0.0.0:8443")] base) (list_body)))) 403)))

    (test "Content-Type and Accept accept parameterized, split, and reordered headers while rejecting invalid ones"
      (let ep (HttpServer.endpoint (sample_server) (~authority "localhost")))
      (let body (list_body))
      (let core [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/list")])
      ; Parameterized Content-Type + split Accept headers succeed.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append core [
          (Std.Http.Header.text "Content-Type" "APPLICATION/JSON ; charset=utf-8")
          (Std.Http.Header.text "Accept" "text/event-stream; q=0.9")
          (Std.Http.Header.text "accept" "application/json")]) body))) 0))
      ; Duplicate Content-Type -> 415.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append core [
          (Std.Http.Header.text "Content-Type" "application/json")
          (Std.Http.Header.text "content-type" "application/json")
          (Std.Http.Header.text "Accept" "application/json, text/event-stream")]) body))) 415))
      ; Disabled Accept range (q=0.000) -> 406.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append core [
          (Std.Http.Header.text "Content-Type" "application/json")
          (Std.Http.Header.text "Accept" "application/json, text/event-stream; q=0.000")]) body))) 406))
      ; Split mixed-case Accept headers succeed even when duplicated across lines.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append core [
          (Std.Http.Header.text "Content-Type" "application/json")
          (Std.Http.Header.text "ACCEPT" "TEXT/EVENT-STREAM; Q=0.8")
          (Std.Http.Header.text "aCcEpT" "APPLICATION/JSON; charset=utf-8")]) body))) 0))
      ; Split mixed-case Accept with one range disabled (Q=0.0) -> 406.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append core [
          (Std.Http.Header.text "Content-Type" "application/json")
          (Std.Http.Header.text "ACCEPT" "text/event-stream; Q=0.0")
          (Std.Http.Header.text "accept" "application/json")]) body))) 406))
      ; Single non-canonical Accept succeeds; missing Accept -> 406.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append core [
          (Std.Http.Header.text "Content-Type" "application/json")
          (Std.Http.Header.text "Accept" "text/event-stream, application/json")]) body))) 0))
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append core [
          (Std.Http.Header.text "Content-Type" "application/json")]) body))) 406)))

    (test "duplicate MCP headers and invalid UTF-8 version or method headers fail with -32020"
      (let ep (HttpServer.endpoint (sample_server) (~authority "localhost")))
      (let bad_utf8 (Std.Bytes.from_array [(Std.Byte.from_int 255)]))
      (let base [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")])
      ; Duplicate MCP-Protocol-Version -> 400 / -32020.
      (let dup_version (HttpServer.prepare ep
        (post_req (Std.Array.append base [
          (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
          (Std.Http.Header.text "mcp-protocol-version" Protocol.version)
          (Std.Http.Header.text "Mcp-Method" "tools/list")]) (list_body))))
      (#expect (== (reply_status dup_version) 400))
      (#expect (== (reply_error_code dup_version) (Std.Option.Some -32020)))
      ; Duplicate Mcp-Method -> 400 / -32020.
      (let dup_method (HttpServer.prepare ep
        (post_req (Std.Array.append base [
          (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
          (Std.Http.Header.text "Mcp-Method" "tools/list")
          (Std.Http.Header.text "mcp-method" "tools/list")]) (list_body))))
      (#expect (== (reply_status dup_method) 400))
      (#expect (== (reply_error_code dup_method) (Std.Option.Some -32020)))
      ; Duplicate Mcp-Name on tools/call -> 400 / -32020.
      (let dup_name (HttpServer.prepare ep
        (post_req (Std.Array.append base [
          (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
          (Std.Http.Header.text "Mcp-Method" "tools/call")
          (Std.Http.Header.text "Mcp-Name" "greet")
          (Std.Http.Header.text "mcp-name" "greet")]) (call_body "greet"))))
      (#expect (== (reply_status dup_name) 400))
      (#expect (== (reply_error_code dup_name) (Std.Option.Some -32020)))
      ; Duplicate unexpected Mcp-Name on tools/list -> 400 / -32020.
      (let dup_extra_name (HttpServer.prepare ep
        (post_req (Std.Array.append base [
          (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
          (Std.Http.Header.text "Mcp-Method" "tools/list")
          (Std.Http.Header.text "Mcp-Name" "greet")
          (Std.Http.Header.text "mcp-name" "greet")]) (list_body))))
      (#expect (== (reply_status dup_extra_name) 400))
      (#expect (== (reply_error_code dup_extra_name) (Std.Option.Some -32020)))
      ; Invalid UTF-8 Mcp-Method -> 400 / -32020.
      (let bad_method (HttpServer.prepare ep
        (post_req (Std.Array.append base [
          (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
          (Std.Http.Header.bytes "Mcp-Method" bad_utf8)]) (list_body))))
      (#expect (== (reply_status bad_method) 400))
      (#expect (== (reply_error_code bad_method) (Std.Option.Some -32020)))
      ; Invalid UTF-8 MCP-Protocol-Version on legacy initialize (no _meta) -> 400 / -32020.
      (let legacy_init (Std.String.to_bytes
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"old\",\"version\":\"1.0\"}}}"))
      (let bad_legacy_ver (HttpServer.prepare ep
        (post_req (Std.Array.append base [
          (Std.Http.Header.bytes "MCP-Protocol-Version" bad_utf8)
          (Std.Http.Header.text "Mcp-Method" "initialize")]) legacy_init)))
      (#expect (== (reply_status bad_legacy_ver) 400))
      (#expect (== (reply_error_code bad_legacy_ver) (Std.Option.Some -32020)))
      ; Valid UTF-8 MCP-Protocol-Version on legacy initialize still yields 404.
      (let ok_legacy_ver (HttpServer.prepare ep
        (post_req (Std.Array.append base [
          (Std.Http.Header.text "MCP-Protocol-Version" "2025-11-25")
          (Std.Http.Header.text "Mcp-Method" "initialize")]) legacy_init)))
      (#expect (== (reply_status ok_legacy_ver) 404)))

    (test "x-mcp-header endpoint validation handles fast and slow paths and rejects invalid headers"
      (let tool (Mcp.tool (~name "greet") (~description "Annotated greet") (~handle greet)))
      (let schema (Std.Json.parse
        "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"x-mcp-header\":\"Name\"},\"count\":{\"type\":\"integer\",\"x-mcp-header\":\"Count\"},\"flag\":{\"type\":\"boolean\",\"x-mcp-header\":\"Flag\"}}}"))
      (let srv (server (~name "annotated-server") (~version "1.0.0") (~tools [(with tool .input_schema schema)])))
      (let ep (HttpServer.endpoint srv (~authority "localhost")))
      (let bad_utf8 (Std.Bytes.from_array [(Std.Byte.from_int 255)]))
      (let common [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/call")
        (Std.Http.Header.text "Mcp-Name" "greet")])
      ; Fast path: exact plain ASCII string, exact safe integer, exact boolean.
      (let fast_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"greet\",\"arguments\":{\"name\":\"world\",\"count\":42,\"flag\":true},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append common [
          (Std.Http.Header.text "Mcp-Param-Name" "world")
          (Std.Http.Header.text "Mcp-Param-Count" "42")
          (Std.Http.Header.text "Mcp-Param-Flag" "true")]) fast_body))) 0))
      ; Slow path: base64 Unicode string, alternate integer format (42.0 vs 42), base64 boolean.
      (let slow_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"greet\",\"arguments\":{\"name\":\"水\",\"count\":42.0,\"flag\":true},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.append common [
          (Std.Http.Header.text "mcp-param-name" (HttpHeaders.encode "水"))
          (Std.Http.Header.text "MCP-PARAM-COUNT" "42")
          (Std.Http.Header.text "Mcp-Param-Flag" "=?base64?dHJ1ZQ==?=")]) slow_body))) 0))
      ; Malformed 10-byte sentinel in x-mcp-header rejected with -32020 even when argument matches literally.
      (let sentinel_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"greet\",\"arguments\":{\"name\":\"=?base64?=\"},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
      (let bad_sentinel (HttpServer.prepare ep
        (post_req (Std.Array.push common (Std.Http.Header.text "Mcp-Param-Name" "=?base64?=")) sentinel_body)))
      (#expect (== (reply_status bad_sentinel) 400))
      (#expect (== (reply_error_code bad_sentinel) (Std.Option.Some -32020)))
      ; Duplicate or invalid UTF-8 Mcp-Param-* rejected with -32020.
      (let dup_param (HttpServer.prepare ep
        (post_req (Std.Array.append common [
          (Std.Http.Header.text "Mcp-Param-Name" "world")
          (Std.Http.Header.text "mcp-param-name" "world")
          (Std.Http.Header.text "Mcp-Param-Count" "42")
          (Std.Http.Header.text "Mcp-Param-Flag" "true")]) fast_body)))
      (#expect (== (reply_status dup_param) 400))
      (#expect (== (reply_error_code dup_param) (Std.Option.Some -32020)))
      (let bad_param (HttpServer.prepare ep
        (post_req (Std.Array.append common [
          (Std.Http.Header.bytes "Mcp-Param-Name" bad_utf8)
          (Std.Http.Header.text "Mcp-Param-Count" "42")
          (Std.Http.Header.text "Mcp-Param-Flag" "true")]) fast_body)))
      (#expect (== (reply_status bad_param) 400))
      (#expect (== (reply_error_code bad_param) (Std.Option.Some -32020)))
      ; Omitted arguments object passes when no Mcp-Param-* headers are sent and rejects unexpected ones.
      (let no_args_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\",\"params\":{\"name\":\"greet\",\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
      (#expect (== (reply_status (HttpServer.prepare ep (post_req common no_args_body))) 0))
      (let extra_param (HttpServer.prepare ep
        (post_req (Std.Array.push common (Std.Http.Header.text "Mcp-Param-Name" "world")) no_args_body)))
      (#expect (== (reply_status extra_param) 400))
      (#expect (== (reply_error_code extra_param) (Std.Option.Some -32020))))

    (test "Mcp-Name validates plain ASCII, base64 sentinels, malformed sentinels, invalid UTF-8, and unexpected headers"
      (let ep (HttpServer.endpoint (sample_server) (~authority "localhost")))
      (let bad_utf8 (Std.Bytes.from_array [(Std.Byte.from_int 255)]))
      (let common [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/call")])
      ; Plain ASCII tool name passes fast path.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.push common (Std.Http.Header.text "Mcp-Name" "greet")) (call_body "greet")))) 0))
      ; Base64-encoded Unicode tool name passes slow path.
      (#expect (== (reply_status (HttpServer.prepare ep
        (post_req (Std.Array.push common (Std.Http.Header.text "Mcp-Name" (HttpHeaders.encode "水"))) (call_body "水")))) 0))
      ; Malformed 10-byte sentinel (=?base64?=) rejected as -32020 even if tool name matched literally.
      (let bad_sentinel (HttpServer.prepare ep
        (post_req (Std.Array.push common (Std.Http.Header.text "Mcp-Name" "=?base64?=")) (call_body "=?base64?="))))
      (#expect (== (reply_status bad_sentinel) 400))
      (#expect (== (reply_error_code bad_sentinel) (Std.Option.Some -32020)))
      ; Invalid UTF-8 Mcp-Name rejected as -32020.
      (let bad_name (HttpServer.prepare ep
        (post_req (Std.Array.push common (Std.Http.Header.bytes "Mcp-Name" bad_utf8)) (call_body "greet"))))
      (#expect (== (reply_status bad_name) 400))
      (#expect (== (reply_error_code bad_name) (Std.Option.Some -32020)))
      ; Unexpected Mcp-Name (even invalid UTF-8) on tools/list rejected as -32020.
      (let extra_name (HttpServer.prepare ep
        (post_req [
          (Std.Http.Header.text "Host" "localhost")
          (Std.Http.Header.text "Content-Type" "application/json")
          (Std.Http.Header.text "Accept" "application/json, text/event-stream")
          (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
          (Std.Http.Header.text "Mcp-Method" "tools/list")
          (Std.Http.Header.bytes "Mcp-Name" bad_utf8)] (list_body))))
      (#expect (== (reply_status extra_name) 400))
      (#expect (== (reply_error_code extra_name) (Std.Option.Some -32020)))
      ; A missing name in tools/call is a parameter error.
      (let missing_name_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
      (let missing_name (HttpServer.prepare ep (post_req common missing_name_body)))
      (#expect (== (reply_status missing_name) 400))
      (#expect (== (reply_error_code missing_name) (Std.Option.Some Std.JsonRpc.invalid_params))))

    (test "handle_serial defers small and large successful replies and preserves rejections and notifications"
      (let ep (HttpServer.endpoint (sample_server) (~authority "localhost")))
      (let call_headers [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/call")
        (Std.Http.Header.text "Mcp-Name" "greet")])
      (let list_headers [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/list")])
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)))
        (match (HttpServer.handle_serial ep () (post_req call_headers (call_body "greet")))
          ((HttpServer.SerialReply.Json result)
            (do
              (let buf (output_buffer result))
              (write_output (.server ep) buf result)
              (let serial_json (Std.Json.parse (Std.String.Buf.take buf)))
              (match (HttpServer.handle ep () (post_req call_headers (call_body "greet")))
                ((Std.Http.Reply.Fixed resp) (#expect (== serial_json (Std.Json.parse_bytes (.body resp)))))
                (_ (#expect false)))))
          (_ (#expect false)))
        ; Large (>64 KiB) replies stay deferred so HttpListener can frame them directly into (.tx h).
        (let large_body (call_greet_body (Std.Wire.Value.Number "90") (Std.String.repeat "L" (~count 70000))))
        (match (HttpServer.handle_serial ep () (post_req call_headers large_body))
          ((HttpServer.SerialReply.Json (Output.Text _)) (#expect true))
          (_ (#expect false)))
        (match (HttpServer.handle_serial ep () (post_req list_headers (list_body)))
          ((HttpServer.SerialReply.Json (Output.CachedCatalog _ _)) (#expect true))
          (_ (#expect false)))
        ; Rejected Host returns 403.
        (match (HttpServer.handle_serial ep () (post_req [
            (Std.Http.Header.text "Host" "other.example")
            (Std.Http.Header.text "Content-Type" "application/json")
            (Std.Http.Header.text "Accept" "application/json, text/event-stream")] (list_body)))
          ((HttpServer.SerialReply.Reply (Std.Http.Reply.Fixed resp)) (#expect (== (.status resp) 403)))
          (_ (#expect false)))
        ; Notification returns 202.
        (let notif (Std.String.to_bytes "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}"))
        (match (HttpServer.handle_serial ep () (post_req [
            (Std.Http.Header.text "Host" "localhost")
            (Std.Http.Header.text "Content-Type" "application/json")
            (Std.Http.Header.text "Accept" "application/json, text/event-stream")
            (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
            (Std.Http.Header.text "Mcp-Method" "notifications/cancelled")] notif))
          ((HttpServer.SerialReply.Reply (Std.Http.Reply.Fixed resp)) (#expect (== (.status resp) 202)))
          (_ (#expect false)))))

    (test "handle returns application/json and intact small and large JSON payloads"
      (let ep (HttpServer.endpoint (sample_server) (~authority "localhost")))
      (let headers [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/call")
        (Std.Http.Header.text "Mcp-Name" "greet")])
      (let big (Std.String.repeat "a" (~count 5000)))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)))
        (for (name ["world" big])
          (let body (Std.String.to_bytes (interpolate
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"greet\",\"arguments\":{\"name\":\""
            (hole name) "\"},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
            (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
          (match (HttpServer.handle ep () (post_req headers body))
            ((Std.Http.Reply.Fixed resp)
              (do
                (#expect (== (.status resp) 200))
                (#expect (== (HttpMetadata.content_type (.headers resp)) HttpMetadata.json))
                (let wire (Std.Json.parse_bytes (.body resp)))
                (let request (match (Protocol.decode body)
                  ((Protocol.Incoming.Call req) req)
                  (_ (Std.Defect.panic "Expected a valid tool call"))))
                (#expect (== wire (dispatch (.server ep) request ())))))
            (_ (#expect false))))))

    (fn sse_data_json ((chunk Std.Bytes)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Bytes.to_utf8 chunk)
        (Std.Option.None (Std.Defect.panic "Expected UTF-8 SSE chunk"))
        ((Std.Option.Some text)
          (match (Std.String.strip_prefix text (~prefix "event: message\ndata: "))
            (Std.Option.None (Std.Defect.panic (++ "Unexpected SSE prefix: " text)))
            ((Std.Option.Some rest)
              (match (Std.String.strip_suffix rest (~suffix "\n\n"))
                (Std.Option.None (Std.Defect.panic (++ "Unexpected SSE suffix: " text)))
                ((Std.Option.Some payload)
                  (if (|| (Std.String.contains payload (~needle "\n")) (Std.String.contains payload (~needle "\r")))
                    (Std.Defect.panic (++ "Unescaped newline in SSE data payload: " payload))
                    payload))))))))

    (fn emit_greet ((input GreetInput) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
      (effects Events.Emit)
      (do
        (Events.progress 0.0 (~total 1.0) (~message "step-0"))
        (Events.log Logging.Level.Info (Std.Wire.Value.String "line1\r\nline2") (~logger "sse-test"))
        (Events.progress 1.0 (~total 1.0) (~message "step-1"))
        (Mcp.ToolResult.text (++ "Hello, " (.name input)))))

    (fn broken_encode ((_input Mcp.NoArgs) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult
        .content [(Mcp.Content.Text .text "partial-before-error")]
        .structured_content (Std.Option.Some (Std.Wire.Value.Number "not-a-number"))
        .is_error false))

    (fn call_greet_body ((id Std.Wire.Value) (name String))
      (returns (at (global) Std.Bytes)) (effects) (errors (:wire.encode Std.Wire.EncodeError))
      (Std.String.to_bytes (Std.Json.encode (Std.Wire.Value.Object (Std.Map
        (=> "jsonrpc" (Std.Wire.Value.String "2.0"))
        (=> "id" id)
        (=> "method" (Std.Wire.Value.String "tools/call"))
        (=> "params" (Std.Wire.Value.Object (Std.Map
          (=> "name" (Std.Wire.Value.String "greet"))
          (=> "arguments" (Std.Wire.Value.Object (Std.Map (=> "name" (Std.Wire.Value.String name)))))
          (=> "_meta" (Std.Wire.Value.Object (Std.Map
            (=> Protocol.version_key (Std.Wire.Value.String Protocol.version))
            (=> Protocol.capabilities_key (Std.Wire.Value.Object (Std.Map.empty))))))))))))))

    (test "SSE stream matches write_output parity across discovery, catalog, embedded CRLF, Unicode, and 5 KiB+ payloads"
      (let ep (HttpServer.endpoint (sample_server) (~authority "localhost")))
      (let base [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)])
      (let discover_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
      (let discover_req (post_req (Std.Array.push base (Std.Http.Header.text "Mcp-Method" "server/discover")) discover_body))
      (let list_req (post_req (Std.Array.push base (Std.Http.Header.text "Mcp-Method" "tools/list")) (list_body)))
      (let call_headers (Std.Array.append base [
        (Std.Http.Header.text "Mcp-Method" "tools/call")
        (Std.Http.Header.text "Mcp-Name" "greet")]))
      (let tricky "line1\r\nline2\nline3\r\"quoted\"\\slash\u{1}水⚓🦀")
      (let big (++ (Std.String.repeat "a" (~count 5200)) "\r\n水⚓"))
      (let tricky_body (call_greet_body (Std.Wire.Value.String "str-id") tricky))
      (let big_body (call_greet_body (Std.Wire.Value.Number "99") big))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)))
        (for (item [
          (tuple discover_req discover_body)
          (tuple list_req (list_body))
          (tuple (post_req call_headers tricky_body) tricky_body)
          (tuple (post_req call_headers big_body) big_body)])
          (let (tuple req raw_body) item)
          (match (HttpServer.stream ep () req)
            ((Std.Http.Reply.Stream .head head .chunks chunks)
              (do
                (#expect (== (.status head) 200))
                (#expect (== (HttpMetadata.content_type (.headers head)) HttpMetadata.events))
                (let parts (Std.Http.ChunkStream.collect chunks))
                (#expect (== (Std.Array.len parts) 2))
                (#expect (== (Std.Array.at parts 0) b": mcp\n\n"))
                (let payload (sse_data_json (Std.Array.at parts 1)))
                (let wire (Std.Json.parse payload))
                (let decoded (match (Protocol.decode raw_body)
                  ((Protocol.Incoming.Call parsed) parsed)
                  (_ (Std.Defect.panic "Expected valid request"))))
                (#expect (== wire (dispatch (.server ep) decoded ())))))
            (_ (#expect false))))))

    (test "SSE respond orders Events.Emit before final reply and falls back to -32603 on encoding failure"
      (let srv (server (~name "sse-events") (~version "1.0.0") (~logging true)
        (~tools [
          (Mcp.tool (~name "greet") (~description "Emit and greet") (~handle emit_greet))
          (Mcp.tool (~name "broken") (~description "Unencodable output") (~handle broken_encode))])))
      (let ep (HttpServer.endpoint srv (~authority "localhost")))
      (let base [
        (Std.Http.Header.text "Host" "localhost")
        (Std.Http.Header.text "Content-Type" "application/json")
        (Std.Http.Header.text "Accept" "application/json, text/event-stream")
        (Std.Http.Header.text "MCP-Protocol-Version" Protocol.version)
        (Std.Http.Header.text "Mcp-Method" "tools/call")])
      (let ev_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"tools/call\",\"params\":{\"name\":\"greet\",\"arguments\":{\"name\":\"Ship\"},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":\"t1\",\"io.modelcontextprotocol/logLevel\":\"info\"}}}")))
      (let bad_body (Std.String.to_bytes (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/call\",\"params\":{\"name\":\"broken\",\"arguments\":{},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)))
        (match (HttpServer.respond ep () (post_req (Std.Array.push base (Std.Http.Header.text "Mcp-Name" "greet")) ev_body))
          ((Std.Http.Reply.Stream .head _ .chunks chunks)
            (do
              (let parts (Std.Http.ChunkStream.collect chunks))
              (#expect (== (Std.Array.len parts) 5))
              (#expect (== (Std.Array.at parts 0) b": mcp\n\n"))
              (#expect (== (Std.Wire.Value.get (Std.Json.parse (sse_data_json (Std.Array.at parts 1))) "method")
                (Std.Option.Some (Std.Wire.Value.String "notifications/progress"))))
              (#expect (== (Std.Wire.Value.get (Std.Json.parse (sse_data_json (Std.Array.at parts 2))) "method")
                (Std.Option.Some (Std.Wire.Value.String "notifications/message"))))
              (#expect (== (Std.Wire.Value.get (Std.Json.parse (sse_data_json (Std.Array.at parts 3))) "method")
                (Std.Option.Some (Std.Wire.Value.String "notifications/progress"))))
              (#expect (== (Std.Wire.Value.get (Std.Json.parse (sse_data_json (Std.Array.at parts 4))) "id")
                (Std.Option.Some (Std.Wire.Value.Number "42"))))))
          (_ (#expect false)))
        (match (HttpServer.respond ep () (post_req (Std.Array.push base (Std.Http.Header.text "Mcp-Name" "broken")) bad_body) (~sse true))
          ((Std.Http.Reply.Stream .head _ .chunks chunks)
            (do
              (let parts (Std.Http.ChunkStream.collect chunks))
              (#expect (== (Std.Array.len parts) 2))
              (#expect (== (Std.Array.at parts 0) b": mcp\n\n"))
              (let err_frame (Std.Json.parse (sse_data_json (Std.Array.at parts 1))))
              (#expect (== (Std.Wire.Value.get err_frame "id") (Std.Option.Some (Std.Wire.Value.Number "77"))))
              (match (Std.Wire.Value.get err_frame "error")
                ((Std.Option.Some err)
                  (#expect (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32603")))))
                (Std.Option.None (#expect false)))))
          (_ (#expect false)))))))
