(add
  (module HttpTests
    (type Input (meta (JsonSchema.Schema true)) (record (.tenant String)))
    (fn echo ((input Input) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult.text (.tenant input)))

    (fn registry ((annotation String)) (returns (at (global) (Server Unit)))
      (effects) (errors (:mcp.registry String) (:wire.decode (Std.Wire.DecodeError (at_least))))
      (do
        (let tool (Mcp.tool (~name "echo") (~description "Return the tenant") (~handle echo)))
        (let schema (Std.Json.parse
          (interpolate "{\"type\":\"object\",\"properties\":{\"tenant\":{\"type\":\"string\",\"x-mcp-header\":\""
            (hole annotation) "\"}}}")))
        (server (~name "test") (~version "1") (~tools [(with tool .input_schema schema)]))))

    (module (struct) Handler (<: Std.Http.Handler.Service)
      (type t (record (.ep (at (global) (HttpServer.Endpoint Unit))) (.stream Bool)))
      (fn init ((ep (at (global) (HttpServer.Endpoint Unit))) (stream Bool)) (returns t)
        (t .ep ep .stream stream))
      (fn handle ((self (at (local) t)) (request (at (global) Std.Http.Request)))
        (returns (at (local) Std.Http.Reply)) (effects) (errors)
        (do
          ; Loopback bypasses the live client's HTTP/1 Host insertion.
          (let headers (Std.Array.push (.headers request) (Std.Http.Header.text "Host" "localhost")))
          (let req (with request .headers headers))
          (if (!= (HttpMetadata.single headers "Authorization") (Std.Option.Some "Bearer fixture"))
            (Std.Http.Reply.fixed (Std.Http.Response.empty 401))
            (provide (((Std.Timer.Virtual.Clock (Std.Timer.Virtual.new))))
              (if (.stream self) (HttpServer.stream (.ep self) () req) (HttpServer.handle (.ep self) () req))))))
      (fn drop ((_self (at (local) t)) (_exit Std.Provided)) (returns Unit) (effects) (errors) ()))

    (fn exercise ((session (at (local) HttpClient.Session))) (returns Bool) (effects HttpClient.Effects)
      (do
        (let args (Input .tenant "水\n"))
        ; Before listing, the client cannot know which parameters need mirroring.
        (let rejected
          (match (Client.call_tool session (~name "echo") (~arguments args))
            ((error (:mcp.rpc err)) (== (.code err) -32020))
            (_ false)))
        (let _ (Client.list_tools session))
        (let result (Client.call_tool session (~name "echo") (~arguments args)))
        (&& rejected (== (.content result) [(Std.Json.parse "{\"type\":\"text\",\"text\":\"水\\n\"}")]))))

    (test "DPoP nonce challenges require an unambiguous header and use the selected scheme"
      (let fields [(Std.Http.Header.text "WWW-Authenticate"
        "Bearer scope=\"read\", DPoP error=\"use_dpop_nonce\"") (Std.Http.Header.text "DPoP-Nonce" "proof-1")])
      (#expect (== (OAuthHttp.nonce fields) "proof-1"))
      (#expect (match (AuthHeaders.challenge fields (~scheme "DPoP"))
        ((Std.Option.Some selected) (== (.error selected) (Std.Option.Some "use_dpop_nonce"))) (_ false)))
      (#expect (match (OAuthHttp.nonce (Std.Array.append fields fields))
        ((error (:mcp.auth _)) true) (_ false))))

    (test "HTTP discovery is optional and a listed annotated tool works with JSON and SSE"
      (let ep (HttpServer.endpoint (registry "Tenant") (~authority "localhost")))
      (for (stream [false true])
        (let clock (Std.Timer.Virtual.new))
        (provide (((Std.Timer.Virtual.Clock clock)) ((Handler ep stream) Std.Http.Handler.Service)
                  (Std.Http.Client.Loopback Std.Http.Client.Service))
          (#expect (HttpClient.with_http "http://localhost/mcp" (~authorization "Bearer fixture") (~use exercise))))))

    (test "HTTP rejects invalid tool bindings at startup and oversized bodies before dispatch"
      (#expect
        (match (HttpServer.endpoint (registry "not a token") (~authority "localhost"))
          ((error (:mcp.header _)) true)
          (_ false)))
      (let ep (HttpServer.endpoint (registry "Tenant") (~authority "localhost") (~max_body_bytes 2)))
      (let req (Std.Http.Request.for_path Std.Http.Method.Post "/mcp" ""
        [(Std.Http.Header.text "Host" "localhost")] b"abc"))
      (#expect
        (match (HttpServer.prepare ep req)
          ((HttpServer.Decision.Reply resp) (== (.status resp) 413))
          (_ false))))

    (fn complete_twice ((session (at (local) HttpClient.Session))) (returns Bool) (effects HttpClient.Effects)
      (do
        (let input (Completions.Query .reference (Completions.Reference.Resource "test://data/{id}")
          .name "id" .value "s"))
        (let first (Client.complete session input))
        (&& (== (.values (.completion first)) ["ship"])
          (match (Client.complete session input)
            ((error (:mcp.rpc err)) (== (.code err) 429))
            (_ false)))))

    (test "HTTP completion limits apply to JSON and SSE before invoking the provider again"
      (for (stream [false true])
        (let registry (server (~name "test") (~version "1") (~completions_per_second 1)
          (~templates [(Resources.Template
            .definition (Resources.TemplateDefinition .name "data" .uri_template "test://data/{id}")
            .read (fn ((loc Resources.Location) (_ctx Unit))
              (returns (at (global) (Std.Array Resources.Content))) [(Resources.text (.uri loc) "data")]))])
          (~completions (fn ((q Completions.Query) (_ctx Unit)) (returns (at (global) Completions.Suggestions))
            (Completions.match_prefix ["ship" "boat"] (.value q))))))
        (let ep (HttpServer.endpoint registry (~authority "localhost")))
        (let clock (Std.Timer.Virtual.new))
        (provide (((Std.Timer.Virtual.Clock clock)) ((Handler ep stream) Std.Http.Handler.Service)
                  (Std.Http.Client.Loopback Std.Http.Client.Service))
          (#expect (HttpClient.with_http "http://localhost/mcp" (~authorization "Bearer fixture") (~use complete_twice))))))

    (module (struct) SplitJson (<: Std.Http.Handler.Service)
      (type t (record (.chunks (at (global) (Std.Array Std.Bytes)))))
      (fn init () (returns t) (t .chunks [b"" b"[1" b",2" b"]"]))
      (fn handle ((self (at (local) t)) (_request (at (global) Std.Http.Request)))
        (returns (at (local) Std.Http.Reply)) (effects) (errors)
        (do
          (let chunks (.chunks self))
          (Std.Http.Reply.stream (Std.Http.ResponseHead .status 200 .keepalive Std.Option.None
            .headers [(Std.Http.Header.text "Content-Type" HttpMetadata.json)])
            (Std.Http.ChunkStream.of (fn () (for (chunk chunks) (Std.Yield.Emit chunk))) (fn () ())))))
      (fn drop ((_self (at (local) t)) (_exit Std.Provided)) (returns Unit) (effects) (errors) ()))

    (test "HTTP JSON reads account for every chunk and check the deadline before consuming data"
      (provide (((Std.Timer.Virtual.Clock (Std.Timer.Virtual.new))) (SplitJson Std.Http.Handler.Service)
                (Std.Http.Client.Loopback Std.Http.Client.Service))
        (let req (Std.Http.Request.for_path Std.Http.Method.Post "/mcp" "" [] b""))
        (let stream (Std.Http.open req))
        (let now (Std.Time.Clock.Service.monotonic_nanos))
        (#expect (match (HttpClient.json_body (.handle stream) now 5)
          ((error :mcp.timeout) true) (_ false)))
        (#expect (== (Std.Bytes.to_utf8 (HttpClient.json_body (.handle stream) (+ now 1) 5))
          (Std.Option.Some "[1,2]")))
        (let over (Std.Http.open req))
        (#expect (match (HttpClient.json_body (.handle over) (+ now 1) 4)
          ((error (:mcp.protocol msg)) (== msg "HTTP reply exceeds max_response_bytes")) (_ false)))))

    (fn limited ((session (at (local) HttpClient.Session))) (returns Bool) (effects HttpClient.Effects)
      (match (Client.discover session)
        ((error (:mcp.protocol msg)) (== msg "HTTP reply exceeds max_response_bytes"))
        (_ false)))

    (test "HTTP response limits apply to JSON and streamed bytes"
      (let ep (HttpServer.endpoint (registry "Tenant") (~authority "localhost")))
      (for (stream [false true])
        (let clock (Std.Timer.Virtual.new))
        (provide (((Std.Timer.Virtual.Clock clock)) ((Handler ep stream) Std.Http.Handler.Service)
                  (Std.Http.Client.Loopback Std.Http.Client.Service))
          (#expect (HttpClient.with_http "http://localhost/mcp" (~authorization "Bearer fixture")
            (~max_response_bytes 16) (~use limited))))))

    (module (struct) MockListHandler (<: Std.Http.Handler.Service)
      (type t
        (record
          (.list_calls (mut Int))
          (.seen_headers (mut (at (global) (Std.Array (Std.Array Std.Http.Header)))))))
      (fn init () (returns t) (t .list_calls 0 .seen_headers (Std.Array.empty)))
      (fn handle ((self (at (local) t)) (request (at (global) Std.Http.Request)))
        (returns (at (local) Std.Http.Reply)) (effects) (errors)
        (do
          (set (.seen_headers self) (Std.Array.push (.seen_headers self) (.headers request)))
          (let body_val (match (Std.Json.parse_bytes (.body request)) (v v) ((error _) Std.Wire.Value.Null)))
          (let id (Std.Option.with_default (Std.Wire.Value.get body_val "id") (~default (Std.Wire.Value.Number "1"))))
          (let method (match (Std.Wire.Value.get body_val "method")
            ((Std.Option.Some (Std.Wire.Value.String m)) m) (_ "")))
          (let params (Std.Option.with_default (Std.Wire.Value.get body_val "params") (~default Std.Wire.Value.Null)))
          (let has_cursor (Std.Option.is_some (Std.Wire.Value.get params "cursor")))
          (let result_json
            (if (== method "tools/list")
              (do
                (let n (.list_calls self))
                (set (.list_calls self) (+ n 1))
                (if (== n 0)
                  ; Page 1: valid plain tool alpha, valid annotated tool beta, and invalid tool bad
                  "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"nextCursor\":\"p2\",\"tools\":[{\"name\":\"alpha\",\"inputSchema\":{\"type\":\"object\"}},{\"name\":\"beta\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"tenant\":{\"type\":\"string\",\"x-mcp-header\":\"Tenant\"}}}},{\"name\":\"bad\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\",\"x-mcp-header\":\"not valid\"}}}}]}"
                  (if has_cursor
                    ; Page 2: valid plain tool gamma (no invalid tools -> span preserved!)
                    "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"gamma\",\"inputSchema\":{\"type\":\"object\"}}]}"
                    ; Cursorless reset: only alpha remains
                    "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"alpha\",\"inputSchema\":{\"type\":\"object\"}}]}")))
              "{\"resultType\":\"complete\",\"content\":[]}"))
          (let id_str (match (Std.Json.encode id) (s s) ((error _) "1")))
          (let reply_bytes (Std.String.to_bytes (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole id_str) ",\"result\":" (hole result_json) "}")))
          (Std.Http.Reply.fixed
            (Std.Http.Response .status 200
              .headers [(Std.Http.Header.text "Content-Type" HttpMetadata.json)]
              .body reply_bytes))))
      (fn drop ((_self (at (local) t)) (_exit Std.Provided)) (returns Unit) (effects) (errors) ()))

    (fn exercise_cached_headers ((session (at (local) HttpClient.Session))) (returns Bool) (effects HttpClient.Effects)
      (do
        ; Page 1 filters out invalid tool "bad" -> last_result_json must be cleared to None.
        (let p1 (Client.list_tools session))
        (let span1 (Client.take_last_result_json session))
        ; Page 2 has no filtered tools -> last_result_json must be Some.
        (let p2 (Client.list_tools session (~cursor "p2")))
        (let span2 (Client.take_last_result_json session))
        ; Call alpha (cached static headers), gamma (from page 2), beta (annotated), and bad (rejected before send).
        (let _ (Client.call_tool session (~name "alpha") (~arguments (Input .tenant "t1"))))
        (let span_alpha (Client.take_last_result_json session))
        (let _ (Client.call_tool session (~name "gamma") (~arguments (Input .tenant "t2"))))
        (let _ (Client.call_tool session (~name "beta") (~arguments (Input .tenant "acme"))))
        (let bad_rejected
          (match (Client.call_tool session (~name "bad") (~arguments (Input .tenant "x")))
            ((error (:mcp.client _)) true)
            (_ false)))
        ; Cursorless tools/list resets cached rules -> beta is no longer annotated, bad is no longer blocked.
        (let p3 (Client.list_tools session))
        (let span3 (Client.take_last_result_json session))
        (let _ (Client.call_tool session (~name "beta") (~arguments (Input .tenant "after-reset"))))
        (&& (== (Std.Array.len (.tools p1)) 2)
          (&& (Std.Option.is_none span1)
            (&& (== (Std.Array.len (.tools p2)) 1)
              (&& (Std.Option.is_some span2)
                (&& (Std.Option.is_some span_alpha)
                  (&& bad_rejected
                    (&& (== (Std.Array.len (.tools p3)) 1)
                      (Std.Option.is_some span3))))))))))

    (test "HTTP caches headers across pagination, clears span on filtered list, and resets rules on cursorless list"
      (let handler (MockListHandler))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)) (handler Std.Http.Handler.Service)
                (Std.Http.Client.Loopback Std.Http.Client.Service))
        (#expect (HttpClient.with_http "http://localhost/mcp" (~authorization "Bearer fixture")
          (~use exercise_cached_headers))))
      ; Requests sent: list p1, list p2, call alpha, call gamma, call beta, list reset, call beta (bad was rejected before send)
      (let seen (.seen_headers handler))
      (#expect (== (Std.Array.len seen) 7))
      ; call alpha (index 2)
      (#expect (== (HttpMetadata.single (Std.Array.at seen 2) HttpMetadata.method) (Std.Option.Some "tools/call")))
      (#expect (== (HttpMetadata.single (Std.Array.at seen 2) HttpMetadata.name) (Std.Option.Some "alpha")))
      (#expect (== (HttpMetadata.single (Std.Array.at seen 2) "Authorization") (Std.Option.Some "Bearer fixture")))
      (#expect (Std.Option.is_none (HttpMetadata.single (Std.Array.at seen 2) "Mcp-Param-Tenant")))
      ; call gamma (index 3)
      (#expect (== (HttpMetadata.single (Std.Array.at seen 3) HttpMetadata.name) (Std.Option.Some "gamma")))
      ; call beta before reset (index 4) mirrors Mcp-Param-Tenant
      (#expect (== (HttpMetadata.single (Std.Array.at seen 4) HttpMetadata.name) (Std.Option.Some "beta")))
      (#expect (== (HttpMetadata.single (Std.Array.at seen 4) "Mcp-Param-Tenant") (Std.Option.Some "acme")))
      ; call beta after cursorless reset (index 6) omits Mcp-Param-Tenant
      (#expect (== (HttpMetadata.single (Std.Array.at seen 6) HttpMetadata.name) (Std.Option.Some "beta")))
      (#expect (Std.Option.is_none (HttpMetadata.single (Std.Array.at seen 6) "Mcp-Param-Tenant"))))))
