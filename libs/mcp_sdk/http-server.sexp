(add
  (module HttpServer
    (type Bind (types 'ctx) (fn ('ctx Authorization.Principal) (at (global) 'ctx)))
    (type Endpoint (types 'ctx (effects 'e) (effects 'p))
      (record
        (.tasks (at (global) (Std.Option (Tasks.Service 'p))))
        (.auth (at (global) (Std.Option Authorization.Policy)))
        (.bind (at (global) (Std.Option (Bind 'ctx))))
        (.server (Server 'ctx 'e))
        (.authority String)
        (.authority_bytes Std.Bytes)
        (.origins (Std.Array String))
        (.origin_bytes (Std.Array Std.Bytes))
        (.path String)
        (.max_body_bytes Int)
        (.rules (Std.Map String (Std.Array HttpHeaders.Binding)))
        (.json_headers (at (global) (Std.Array Std.Http.Header))
          (= [(Std.Http.Header.text "content-type" HttpMetadata.json)]))))

    (fn endpoint
      (doc "Pin Host independently of the incoming request. Origins are exact, opt-in matches.")
      (types 'ctx (effects 'e) (effects 'p))
      ((server (at (global) (Server 'ctx 'e))) (~authority String)
        (?origins (Std.Array String) (= (Std.Array.empty))) (?path String (= "/mcp"))
        (?tasks (at (global) (Tasks.Service 'p)))
        (?auth (at (global) Authorization.Policy)) (?bind (at (global) (Bind 'ctx)))
        (?max_body_bytes Int (= 16777216)))
      (returns (at (global) (Endpoint 'ctx 'e 'p))) (effects) (errors (:mcp.header String))
      (do
        (if (|| (Std.String.is_empty authority) (Std.Bool.not (Std.String.starts_with path (~prefix "/"))))
          (error (:mcp.header "Specify a Host authority and an absolute MCP endpoint path")))
        (if (<= max_body_bytes 0) (error (:mcp.header "max_body_bytes must be positive")))
        (if (&& (Std.Option.is_some bind) (Std.Option.is_none auth))
          (error (:mcp.header "A principal binding requires an authorization policy")))
        (if (let (Std.Option.Some policy) auth)
          (match (Std.Url.Web.parse (.resource policy))
            ((error _) (error (:mcp.header "Invalid resource URL")))
            (url
              (if (|| (!= path (Std.Url.Web.path url))
                      (Std.Bool.not (Std.String.eq_ignore_ascii_case authority (Std.Url.Web.authority url))))
                (error (:mcp.header "Authorization resource must match the endpoint authority and path"))))))
        (let (mut rules) (type (Std.Map String (Std.Array HttpHeaders.Binding))) (Std.Map.empty))
        (for (tool (.tools server))
          (let bindings (HttpHeaders.bindings (.input_schema tool)))
          (if (> (Std.Array.len bindings) 0)
            (set rules (Std.Map.put rules (~key (.name tool)) (~value bindings)))))
        (for (tool (.rich_tools server))
          (let def (.definition tool))
          (let bindings (HttpHeaders.bindings (.input_schema def)))
          (if (> (Std.Array.len bindings) 0)
            (set rules (Std.Map.put rules (~key (.name def)) (~value bindings)))))
        (let exposed (match tasks
          (Std.Option.None server)
          ((Std.Option.Some service)
            (do
              (for (item (Std.Map.entries (.tools service)))
                (if (Std.Option.is_none (Mcp.find_tool (.tools server) (.key item)))
                  (error (:mcp.header "Register each scheduled tool in the server registry"))))
              (if (let (Std.Option.Some hub) (.changes server)) (set (.changes service) hub))
              (refresh_discovery
                (with server .changes (Std.Option.Some (.changes service)) .capabilities (Std.Map.put (.capabilities server)
                  (~key "extensions") (~value (Tasks.capabilities)))))))))
        (let origin_bytes_buf (type (Std.Array.Buf Std.Bytes)) (Std.Array.Buf.new))
        (for (origin origins)
          (Std.Array.Buf.push origin_bytes_buf (Std.String.to_bytes origin)))
        (Endpoint .server exposed .tasks tasks .auth auth .bind bind
          .authority (Std.Clone.clone authority)
          .authority_bytes (Std.String.to_bytes authority)
          .origins (Std.Clone.clone origins)
          .origin_bytes (Std.Array.Buf.take origin_bytes_buf)
          .path (Std.Clone.clone path) .max_body_bytes max_body_bytes .rules rules)))

    (fn is_stateless
      (doc "Return true only when the endpoint has neither a change hub nor a task service.")
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (Endpoint 'ctx 'e 'p)))
      (returns Bool) (effects) (errors)
      (&& (Std.Option.is_none (.changes (.server ep)))
          (Std.Option.is_none (.tasks ep))))

    (fn bytes_in ((items (Std.Array Std.Bytes)) (needle Std.Bytes)) (returns Bool) (effects) (errors)
      (do
        (let total (Std.Array.len items))
        (let (mut i) 0)
        (let (mut found) false)
        (while (&& (Std.Bool.not found) (< i total))
          (if (== (Std.Array.at items i) needle) (set found true))
          (set i (+ i 1)))
        found))

    (fn allowed
      ((headers (Std.Array Std.Http.Header)) (idx HttpMetadata.HeaderIndex)
        (authority_bytes Std.Bytes) (origin_bytes (Std.Array Std.Bytes)))
      (returns Bool) (effects) (errors)
      (do
        (let host (.host idx))
        (&& (>= host 0)
          (&& (HttpMetadata.bytes_eq_bytes_ascii_ci (.value (Std.Array.at headers host)) authority_bytes)
            (match (.origin idx)
              (-1 true)
              (-2 false)
              (index
                (do
                  (let raw (.value (Std.Array.at headers index)))
                  (&& (Std.Bool.not (HttpMetadata.bytes_eq_string raw "null"))
                    (bytes_in origin_bytes raw)))))))))

    (fn accepts_both ((headers (Std.Array Std.Http.Header)) (accept_idx Int)) (returns Bool) (effects) (errors)
      (match accept_idx
        (-1 false)
        (i (when (&& (>= i 0) (== (.value (Std.Array.at headers i)) b"application/json, text/event-stream"))) true)
        (_ (accept_ranges headers accept_idx))))

    (fn scan_accept_value ((raw Std.Bytes)) (returns (tuple Bool Bool)) (effects) (errors)
      (do
        (let (mut json) false)
        (let (mut sse) false)
        (if (let (Std.Option.Some line) (Std.Bytes.to_utf8 raw))
          (for (range (Std.String.split line (~on ",")))
            (let (mut enabled) true)
            (for (part (Std.String.split range (~on ";")))
              (if (let (Std.Option.Some kv) (Std.String.split_once part (~on "=")))
                (if (&& (Std.String.eq_ignore_ascii_case (Std.String.trim (.before kv)) "q")
                        (matches (Std.String.trim (.after kv)) (or "0" "0." "0.0" "0.00" "0.000")))
                  (set enabled false))))
            (if enabled
              (match (HttpMetadata.media_type range)
                ("application/json" (set json true))
                ("text/event-stream" (set sse true))
                (_ ())))))
        (tuple json sse)))

    (fn accept_ranges ((headers (Std.Array Std.Http.Header)) (accept_idx Int)) (returns Bool) (effects) (errors)
      (if (>= accept_idx 0)
        (do
          (let (tuple json sse) (scan_accept_value (.value (Std.Array.at headers accept_idx))))
          (&& json sse))
        (do
          (let (mut json) false)
          (let (mut sse) false)
          (let total (Std.Array.len headers))
          (let (mut i) 0)
          (while (&& (< i total) (Std.Bool.not (&& json sse)))
            (let item (Std.Array.at headers i))
            (let hname (.name item))
            (if (&& (== (Std.String.byte_len hname) 6) (HttpMetadata.eq_ascii_ci hname "Accept"))
              (do
                (let (tuple has_json has_sse) (scan_accept_value (.value item)))
                (if has_json (set json true))
                (if has_sse (set sse true))))
            (set i (+ i 1)))
          (&& json sse))))

    (fn check_headers
      ((headers (Std.Array Std.Http.Header)) (idx HttpMetadata.HeaderIndex) (req Protocol.Request)
        (rules (Std.Map String (Std.Array HttpHeaders.Binding))))
      (returns Unit) (effects) (errors (:mcp.header String) (:mcp.params String))
      (do
        (let version_idx (.version idx))
        (if (< version_idx 0) (error (:mcp.header (++ "Expected one " HttpMetadata.version))))
        (let version_raw (.value (Std.Array.at headers version_idx)))
        (let method_idx (.method idx))
        (if (< method_idx 0) (error (:mcp.header (++ "Expected one " HttpMetadata.method))))
        (let method_raw (.value (Std.Array.at headers method_idx)))
        (if (Std.Bool.not (HttpMetadata.bytes_eq_string method_raw (.method req)))
          (if (Std.Option.is_none (Std.Bytes.to_utf8 method_raw))
            (error (:mcp.header (++ "Expected one " HttpMetadata.method)))
            (error (:mcp.header "Mcp-Method does not match method"))))
        (let (mut version_checked) false)
        (if (let (Std.Option.Some meta) (Std.Wire.Value.get (.params req) "_meta"))
          (if (let (Std.Option.Some (Std.Wire.Value.String requested)) (Std.Wire.Value.get meta Protocol.version_key))
            (do
              (set version_checked true)
              (if (Std.Bool.not (HttpMetadata.bytes_eq_string version_raw requested))
                (if (Std.Option.is_none (Std.Bytes.to_utf8 version_raw))
                  (error (:mcp.header (++ "Expected one " HttpMetadata.version)))
                  (error (:mcp.header "MCP-Protocol-Version does not match protocolVersion")))))))
        (if (Std.Bool.not version_checked)
          (if (Std.Option.is_none (Std.Bytes.to_utf8 version_raw))
            (error (:mcp.header (++ "Expected one " HttpMetadata.version)))))
        (match (HttpMetadata.request_name_field (.method req))
          (Std.Option.None
            (if (!= (.name idx) -1)
              (error (:mcp.header "Unexpected Mcp-Name for this method"))))
          ((Std.Option.Some field)
            (match (Std.Wire.Value.get (.params req) field)
              ((Std.Option.Some (Std.Wire.Value.String name))
                (do
                  (let name_idx (.name idx))
                  (if (< name_idx 0) (error (:mcp.header (++ "Expected one " HttpMetadata.name))))
                  (let name_raw (.value (Std.Array.at headers name_idx)))
                  ; Avoid decoding/allocating a matching plain non-sentinel name. Sentinels must always be decoded.
                  (if (Std.Bool.not (&& (HttpMetadata.bytes_eq_string name_raw name)
                        (&& (HttpHeaders.valid_plain_header name) (Std.Bool.not (HttpHeaders.is_sentinel name)))))
                    (match (Std.Bytes.to_utf8 name_raw)
                      (Std.Option.None (error (:mcp.header (++ "Expected one " HttpMetadata.name))))
                      ((Std.Option.Some mirrored)
                        (if (!= (HttpHeaders.decode mirrored) name)
                          (error (:mcp.header "Mcp-Name does not match the request"))))))
                  (if (== (.method req) "tools/call")
                    (if (let (Std.Option.Some bindings) (Std.Map.get rules name))
                      (match (Std.Wire.Value.get (.params req) "arguments")
                        ((Std.Option.Some args) (HttpHeaders.validate_checked bindings args headers))
                        (Std.Option.None
                          (HttpHeaders.validate_checked bindings (Std.Wire.Value.Object (Std.Map.empty)) headers)))))))
              (_ (error (:mcp.params (++ "Expected a string in " field)))))))))

    (fn json (types ('a Std.Wire.Encode)) ((status Int) (value 'a))
      (returns (at (global) Std.Http.Response)) (effects) (errors)
      (match (Std.Http.Response.json status value)
        (resp resp)
        ((error _) (Std.Http.Response.empty 500))))

    (fn output_response (types 'ctx (effects 'e) (effects 'p))
      ((ep (at (global) (Endpoint 'ctx 'e 'p))) (reply Output))
      (returns (at (global) Std.Http.Response)) (effects) (errors)
      (do
        (let buf (output_buffer reply))
        (match (write_output (.server ep) buf reply)
          ((error _) (Std.Http.Response.empty 500))
          (_ (Std.Http.Response .status 200 .headers (.json_headers ep)
               .body (Std.String.to_bytes (Std.String.Buf.take buf)))))))

    (fn failure ((id Std.Wire.Value) (status Int) (code Int) (msg String))
      (returns (at (global) Std.Http.Response)) (effects) (errors)
      (match (Std.JsonRpc.err id code msg)
        (reply (json status reply))
        ((error _) (Std.Http.Response.empty 500))))

    (type Decision (variant (Run Protocol.Request (Std.Option Authorization.Principal)) (Reply Std.Http.Response)))

    (fn prepare
      (doc "Apply transport checks before any MCP dispatch. Protected POSTs require the current Unix time.")
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (Endpoint 'ctx 'e 'p)) (http Std.Http.Request) (?now Int))
      (returns (at (global) Decision)) (effects) (errors)
      (do
        (let headers (.headers http))
        (let idx (HttpMetadata.scan_headers headers))
        (let path (.path (.url http)))
        (let query (.query (.url http)))
        (if (Std.Bool.not (allowed headers idx (.authority_bytes ep) (.origin_bytes ep)))
          (Decision.Reply (Std.Http.Response.empty 403))
          (if (&& (!= query "") (Std.Bool.not (Authorization.safe_query query)))
            (Decision.Reply (Std.Http.Response.empty 400))
            (match (.auth ep)
              ((Std.Option.Some policy)
                (if (&& (== (.method http) Std.Http.Method.Get) (== path (.metadata_path policy)))
                  (Decision.Reply (Authorization.metadata policy))
                  (if (!= path (.path ep))
                    (Decision.Reply (Std.Http.Response.not_found))
                    (if (== (.method http) Std.Http.Method.Post)
                      (match now
                        (Std.Option.None (Decision.Reply (Std.Http.Response.empty 500)))
                        ((Std.Option.Some timestamp)
                          (match (Authorization.authenticate policy headers timestamp)
                            ((Authorization.Decision.Deny reply) (Decision.Reply reply))
                            ((Authorization.Decision.Grant principal)
                              (match (prepare_message ep http idx)
                                ((Decision.Run req _)
                                  (match (Authorization.denied policy principal req)
                                    ((Std.Option.Some reply) (Decision.Reply reply))
                                    (_ (Decision.Run req (Std.Option.Some principal)))))
                                (other other))))))
                      (Decision.Reply (Std.Http.Response.method_not_allowed "POST"))))))
              (Std.Option.None
                (if (!= path (.path ep))
                  (Decision.Reply (Std.Http.Response.not_found))
                  (if (== (.method http) Std.Http.Method.Post)
                    (prepare_message ep http idx)
                    (Decision.Reply (Std.Http.Response.method_not_allowed "POST"))))))))))

    (fn prepare_message
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (Endpoint 'ctx 'e 'p)) (http Std.Http.Request) (idx HttpMetadata.HeaderIndex))
      (returns (at (global) Decision)) (effects) (errors)
      (do
        (let headers (.headers http))
        (match (.method http)
          (_ (when (> (Std.Bytes.len (.body http)) (.max_body_bytes ep)))
            (Decision.Reply (Std.Http.Response.empty 413)))
          (_ (when (!= (HttpMetadata.content_type_at headers (.content_type idx)) HttpMetadata.json))
            (Decision.Reply (Std.Http.Response.empty 415)))
          (_ (when (Std.Bool.not (accepts_both headers (.accept idx))))
            (Decision.Reply (Std.Http.Response.empty 406)))
          (_ (message headers idx (Protocol.parse (.body http)) (.rules ep) (.capabilities (.server ep)))))))

    (fn validated
      ((req (at (global) Protocol.Request)) (caps Capabilities) (?invalid_target String))
      (returns (at (global) Decision)) (effects) (errors)
      (match (Protocol.validate req)
        ((Protocol.Incoming.Reject reply)
          (do
            (let legacy (&& (== (.method req) "initialize") (Std.Option.is_none (Std.Wire.Value.get (.params req) "_meta"))))
            (Decision.Reply (json (if legacy 404 400) reply))))
        (_ (when (&& (== (method caps (.method req)) Method.Unknown)
                     (Std.Bool.not (&& (Tasks.verb (.method req)) (Tasks.enabled caps)))))
          (Decision.Reply (failure (.id req) 404 Std.JsonRpc.method_not_found "Method not found")))
        (_ (match invalid_target
          ((Std.Option.Some msg) (Decision.Reply (failure (.id req) 400 Std.JsonRpc.invalid_params msg)))
          (Std.Option.None (Decision.Run req Std.Option.None))))))

    (fn message
      ((headers (Std.Array Std.Http.Header)) (idx HttpMetadata.HeaderIndex) (incoming (at (global) Protocol.Incoming))
        (rules (Std.Map String (Std.Array HttpHeaders.Binding))) (caps Capabilities))
      (returns (at (global) Decision)) (effects) (errors)
      (match incoming
        ((Protocol.Incoming.Reject reply) (Decision.Reply (json 400 reply)))
        ((Protocol.Incoming.Call req)
          (match (check_headers headers idx req rules)
            ((error (:mcp.header msg)) (Decision.Reply (failure (.id req) 400 -32020 msg)))
            ; A missing body field cannot be compared. Version errors still take precedence.
            ((error (:mcp.params msg)) (validated req caps (~invalid_target msg)))
            (_ (validated req caps))))
        (_ (Decision.Reply (Std.Http.Response.empty 202)))))

    (fn head () (returns (at (global) Std.Http.ResponseHead)) (effects) (errors)
      (Std.Http.ResponseHead .status 200 .keepalive Std.Option.None
        .headers [
          (Std.Http.Header.text "Content-Type" HttpMetadata.events)
          (Std.Http.Header.text "Cache-Control" "no-store")
          (Std.Http.Header.text "X-Accel-Buffering" "no")]))

    (fn listen (types (effects 'p))
      ((hub (at (global) Changes.Hub)) (req (at (global) Protocol.Request))
        (tasks (at (global) (Std.Option (Tasks.Service 'p)))) (who (at (global) Tasks.Owner)))
      (returns (at (local) Std.Http.Reply)) (effects) (errors)
      (match (Subscriptions.parse (.params req))
        ((error (:mcp.params msg))
          (Std.Http.Reply.fixed (failure (.id req) 400 Std.JsonRpc.invalid_params msg)))
        (requested (when (&& (Std.Option.is_some tasks)
                         (&& (Std.Bool.not (Std.Array.is_empty (.task_ids requested)))
                             (Std.Bool.not (Tasks.declared (.params req))))))
          (Std.Http.Reply.fixed (json 400 (Tasks.missing req))))
        (requested
          (do
            (let base (Changes.agree hub requested))
            (Std.Http.Reply.stream (head)
              (Std.Http.ChunkStream.of
                (fn ()
                  (do
                    ; Take the snapshot and register on the same scheduler turn, before yielding the ACK.
                    (let (tuple filter initial) (match tasks
                      (Std.Option.None (tuple base (Std.Array.empty)))
                      ((Std.Option.Some service) (Tasks.subscribe service who requested base))))
                    (Changes.serve hub (.id req) filter (~owner who) ~initial
                      (~send (fn ((value Std.Wire.Value))
                        (match (Std.Json.encode value)
                          (data (emit data))
                          ((error _) ()))))
                      (~idle (fn () (Std.Yield.Emit b": keep-alive\n\n"))))))
                (fn () ())))))))

    (type Routed (meta (derive None))
      (variant (Run (at (global) Protocol.Request) (at (global) (Std.Option Authorization.Principal)))
        (Reply (at (local) Std.Http.Reply))))

    (fn route
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (at (global) (Endpoint 'ctx 'e 'p))) (http Std.Http.Request) (?sse Bool (= false)))
      (returns (at (local) Routed)) (effects Std.Time.Clock.Service 'p) (errors)
      (match (if (Std.Option.is_some (.auth ep))
          (prepare ep http (~now (Std.Time.Instant.unix_seconds (Std.Time.Clock.now))))
          (prepare ep http))
        ((Decision.Reply reply) (Routed.Reply (Std.Http.Reply.fixed reply)))
        ((Decision.Run req identity)
          (if (== (.method req) "subscriptions/listen")
            (match (.changes (.server ep))
              ((Std.Option.Some hub) (Routed.Reply (listen hub req (.tasks ep) (Tasks.owner identity))))
              (Std.Option.None (route_non_listen ep req identity sse)))
            (if (&& (== (.method req) "completion/complete")
                    (Std.Bool.not (admit (.limit (.server ep)) (Std.Time.Clock.Service.monotonic_nanos))))
              (Routed.Reply (Std.Http.Reply.fixed (failure (.id req) 429 429 "Completion rate limit exceeded")))
              (route_non_listen ep req identity sse))))))

    (fn route_non_listen
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (at (global) (Endpoint 'ctx 'e 'p))) (req (at (global) Protocol.Request))
        (identity (at (global) (Std.Option Authorization.Principal))) (sse Bool))
      (returns (at (local) Routed)) (effects Std.Time.Clock.Service 'p) (errors)
      (match (.tasks ep)
        (Std.Option.None (Routed.Run req identity))
        ((Std.Option.Some service)
          (match (Tasks.dispatch service identity req)
            ((error (:mcp.params msg)) (Routed.Reply (Std.Http.Reply.fixed (failure (.id req) 400 Std.JsonRpc.invalid_params msg))))
            ((error _) (Routed.Reply (Std.Http.Reply.fixed (failure (.id req) 500 Std.JsonRpc.internal_error "Task dispatch failed"))))
            (Std.Option.None (Routed.Run req identity))
            ((Std.Option.Some reply) (Routed.Reply (input_reply reply sse)))))))

    (fn input_reply ((reply Std.Wire.Value) (sse Bool))
      (returns (at (local) Std.Http.Reply)) (effects) (errors)
      (match (Std.Wire.Value.get reply "error")
        ((Std.Option.Some err)
          (Std.Http.Reply.fixed (json
            (if (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32603"))) 500 400)
            reply)))
        (_ (when sse)
          (match (Std.Json.encode reply)
            (data (Std.Http.Reply.stream (head)
              (Std.Http.ChunkStream.of (fn () (emit data)) (fn () ()))))
            ((error _) (Std.Http.Reply.fixed (Std.Http.Response.empty 500)))))
        (_ (Std.Http.Reply.fixed (json 200 reply)))))

    (fn request_context
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (Endpoint 'ctx 'e 'p)) (ctx 'ctx) (identity (Std.Option Authorization.Principal)))
      (returns (at ((placed ctx)) 'ctx)) (effects) (errors)
      (match (.bind ep)
        ((Std.Option.Some attach)
          (match identity
            ((Std.Option.Some principal) (attach ctx principal))
            (Std.Option.None ctx)))
        (Std.Option.None ctx)))

    (let serial_max_retain 65536)

    (type SerialReply (meta (derive None))
      (variant (Json (at (global) Output)) (Reply (at (local) Std.Http.Reply))))

    (fn handle
      (doc "Handle a single POST, including tools that use application-defined effects.")
      (types 'ctx (effects 'e))
      ((ep (at (global) (Endpoint 'ctx 'e))) (ctx 'ctx) (http Std.Http.Request))
      (returns (at (local) Std.Http.Reply)) (effects Std.Time.Clock.Service 'e) (errors)
      (handle_route ep ctx (route ep http)))

    (fn handle_stored
      (doc "JSON dispatch for endpoints backed by TaskStore.with_directory.")
      (types 'ctx (effects 'e))
      ((ep (at (global) (Endpoint 'ctx 'e (effects Std.Files.Write.Service)))) (ctx 'ctx) (http Std.Http.Request))
      (returns (at (local) Std.Http.Reply)) (effects Std.Time.Clock.Service Std.Files.Write.Service 'e) (errors)
      (handle_route ep ctx (route ep http)))

    (fn handle_serial
      (doc "Handle a single POST for the serial HTTP listener, returning JSON Output for direct framing.")
      (types 'ctx (effects 'e))
      ((ep (at (global) (Endpoint 'ctx 'e))) (ctx 'ctx) (http Std.Http.Request))
      (returns (at (local) SerialReply)) (effects Std.Time.Clock.Service 'e) (errors)
      (handle_route_serial ep ctx (route ep http)))

    (fn handle_route_serial
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (at (global) (Endpoint 'ctx 'e 'p))) (ctx 'ctx) (routed (at (local) Routed)))
      (returns (at (local) SerialReply)) (effects Std.Time.Clock.Service 'e) (errors)
      (match routed
        ((Routed.Reply reply) (SerialReply.Reply reply))
        ((Routed.Run req identity)
          (match (prepare_inputs (.server ep) req (request_context ep ctx identity))
            ((Prepared.Reply reply) (SerialReply.Reply (input_reply reply false)))
            ((Prepared.Run call current)
              (match (output_ready (.server ep) call current)
                (result (SerialReply.Json result))
                ((error _) (SerialReply.Reply (Std.Http.Reply.fixed
                  (failure (.id req) 500 Std.JsonRpc.internal_error "Could not encode result"))))))))))

    (fn handle_route
      (types 'ctx (effects 'e) (effects 'p))
      ((ep (at (global) (Endpoint 'ctx 'e 'p))) (ctx 'ctx) (routed (at (local) Routed)))
      (returns (at (local) Std.Http.Reply)) (effects Std.Time.Clock.Service 'e) (errors)
      (match (handle_route_serial ep ctx routed)
        ((SerialReply.Json result) (Std.Http.Reply.fixed (output_response ep result)))
        ((SerialReply.Reply reply) reply)))

    (fn emit ((data String)) (returns Unit) (effects (Std.Yield.Emit Std.Bytes)) (errors)
      (Std.Yield.Emit (Std.String.to_bytes (Std.Http.Sse.Frame.format (Std.Http.Sse.Frame.event "message" data)))))

    (fn emit_sse_value (types ('a Std.Wire.Encode)) ((value 'a))
      (returns Unit) (effects (Std.Yield.Emit Std.Bytes)) (errors (:wire.encode Std.Wire.EncodeError))
      (do
        ; Compact JSON (indent = 0) escapes all CR/LF bytes, so one SSE data line is always safe.
        (let buf (Std.String.Buf.new (~capacity 256)))
        (Std.String.Buf.push_str buf "event: message\ndata: ")
        (Std.Wire.Encode.encode value (Std.Json.Writer.of_builder buf 0))
        (Std.String.Buf.push_str buf "\n\n")
        (Std.Yield.Emit (Std.String.to_bytes (Std.String.Buf.take buf)))))

    (fn emit_sse_output (types 'ctx (effects 'e)) ((server (Server 'ctx 'e)) (reply Output))
      (returns Unit) (effects (Std.Yield.Emit Std.Bytes)) (errors (:wire.encode Std.Wire.EncodeError))
      (do
        ; Compact JSON (indent = 0) escapes all CR/LF bytes, so one SSE data line is always safe.
        (let buf (output_buffer reply))
        (Std.String.Buf.push_str buf "event: message\ndata: ")
        (write_output server buf reply)
        (Std.String.Buf.push_str buf "\n\n")
        (Std.Yield.Emit (Std.String.to_bytes (Std.String.Buf.take buf)))))

    (fn emit_sse_error ((id Std.Wire.Value))
      (returns Unit) (effects (Std.Yield.Emit Std.Bytes)) (errors)
      (match (emit_sse_value (Std.JsonRpc.err id Std.JsonRpc.internal_error "Could not encode result"))
        (_ ())
        ((error _) ())))

    (let sse_head (head))

    (fn stream_result
      (types 'ctx (effects 'e))
      ((server (at (global) (Server 'ctx 'e))) (state (at (global) Events.State)) (id (at (global) Std.Wire.Value))
        (~produce (at (global) (fn () (at (global) Output)
          (effects Events.Emit) (errors (:wire.encode Std.Wire.EncodeError))))))
      (returns (at (local) Std.Http.Reply)) (effects) (errors)
      (Std.Http.Reply.stream sse_head
        (Std.Http.ChunkStream.of
          (fn ()
            (do
              (Std.Yield.Emit b": mcp\n\n")
              (match (do
                  (let reply (produce))
                  (emit_sse_output server reply))
                ((effect (Events.Emit event))
                  (if (let (Std.Option.Some frame) (Events.notification state event))
                    (emit_sse_value frame)))
                (_ ())
                ((error _) (emit_sse_error id)))))
          (fn () ()))))

    (fn stream
      (doc "Start an SSE stream before dispatching a pure tool. Ship stops draining after a failed write.")
      (types 'ctx (effects 'p))
      ((ep (at (global) (Endpoint 'ctx (effects) 'p))) (ctx (at (global) 'ctx)) (http Std.Http.Request))
      (returns (at (local) Std.Http.Reply)) (effects Std.Time.Clock.Service 'p) (errors)
      (match (route ep http (~sse true))
        ((Routed.Reply reply) reply)
        ((Routed.Run req identity)
          (match (prepare_inputs (.server ep) req (request_context ep ctx identity))
            ((Prepared.Reply reply) (input_reply reply true))
            ((Prepared.Run call current)
              (stream_result (.server ep) (Events.State .options (Events.Options)) (.id req)
                (~produce (fn () (output_ready (.server ep) call current)))))))))

    (fn respond
      (doc "Stream a request with log or progress metadata. Use JSON otherwise unless SSE is forced.")
      (types 'ctx (effects 'p))
      ((ep (at (global) (Endpoint 'ctx (effects Events.Emit) 'p))) (ctx (at (global) 'ctx))
        (http Std.Http.Request) (?sse Bool (= false)))
      (returns (at (local) Std.Http.Reply)) (effects Std.Time.Clock.Service 'p) (errors)
      (match (route ep http ~sse)
        ((Routed.Reply reply) reply)
        ((Routed.Run req identity)
          (do
            (let server (.server ep))
            (let state (Events.start req (Std.Map.contains (.capabilities server) "logging")
              (~limit (.max_events server))))
            (let streaming (|| sse (Events.enabled (.options state))))
            ; Input validation runs before headers are committed. Only the resumed handler can emit.
            (match (prepare_inputs server req (request_context ep ctx identity))
              ((effect (Events.Emit _)) ())
              ((Prepared.Reply reply) (input_reply reply streaming))
              ((Prepared.Run call current)
                (if streaming
                  (stream_result server state (.id req) (~produce (fn () (output_ready server call current))))
                  (Std.Http.Reply.fixed
                    (match (output_ready server call current)
                      ((effect (Events.Emit _)) ())
                      (result (output_response ep result))
                      ((error _) (failure (.id req) 500 Std.JsonRpc.internal_error "Could not encode result")))))))))))))
