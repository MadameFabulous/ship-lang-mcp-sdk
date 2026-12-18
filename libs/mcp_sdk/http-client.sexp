(add
  (module HttpClient
    (type Effects (effects Std.Http.Client.Service Std.Time.Clock.Service))
    (type Session (Client.Connection (effects Effects)))
    (type ToolRule
      (record
        (.bindings (at (global) (Std.Array HttpHeaders.Binding)))
        (.name_header (at (global) Std.Http.Header))
        (.static_call_headers (at (global) (Std.Option (Std.Array Std.Http.Header))))))
    (type Rules (Std.Map String (Std.Option ToolRule)))
    (type Challenge (record (.status Int) (.headers (Std.Array Std.Http.Header))))

    (let hdr_content_type (Std.Http.Header.text "Content-Type" HttpMetadata.json))
    (let hdr_accept (Std.Http.Header.text "Accept" HttpMetadata.accept))
    (let hdr_version (Std.Http.Header.text HttpMetadata.version Protocol.version))
    (let hdr_method_discover (Std.Http.Header.text HttpMetadata.method "server/discover"))
    (let hdr_method_list_tools (Std.Http.Header.text HttpMetadata.method "tools/list"))
    (let hdr_method_call_tool (Std.Http.Header.text HttpMetadata.method "tools/call"))

    (type State (meta (derive None))
      (record
        (.url Std.Url.Web)
        (.authorization (Std.Option String))
        (.auth_header (at (global) (Std.Option Std.Http.Header)) (= Std.Option.None))
        (.has_oauth Bool (= false))
        (.send_options (at (global) Std.Http.SendOptions))
        (.base_headers (at (global) (Std.Array Std.Http.Header)))
        (.discover_headers (at (global) (Std.Option (Std.Array Std.Http.Header))) (= Std.Option.None))
        (.list_tools_headers (at (global) (Std.Option (Std.Array Std.Http.Header))) (= Std.Option.None))
        (.nonce (mut (at (global) (Std.Option String))) (= Std.Option.None))
        (.grant (mut (at (global) (Std.Option AuthClient.Grant))) (= Std.Option.None))
        (.grant_auth_header (mut (at (global) (Std.Option Std.Http.Header))) (= Std.Option.None))
        (.timeout_ms Int)
        (.max_response_bytes Int)
        (.rules (mut (at (global) Rules)))))

    (fn build_static_headers
      ((base (at (global) (Std.Array Std.Http.Header))) (method_hdr (at (global) Std.Http.Header))
        (auth_hdr (at (global) (Std.Option Std.Http.Header))) (name_hdr (at (global) (Std.Option Std.Http.Header))))
      (returns (at (global) (Std.Array Std.Http.Header))) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf Std.Http.Header)) (Std.Array.Buf.new (~capacity 6)))
        (for (h base) (Std.Array.Buf.push out h))
        (Std.Array.Buf.push out method_hdr)
        (if (let (Std.Option.Some ah) auth_hdr) (Std.Array.Buf.push out ah))
        (if (let (Std.Option.Some nh) name_hdr) (Std.Array.Buf.push out nh))
        (Std.Array.Buf.take out)))

    (fn method_header ((method String))
      (returns (at (global) Std.Http.Header)) (effects) (errors (:mcp.header String))
      (match method
        ("tools/call" hdr_method_call_tool)
        ("server/discover" hdr_method_discover)
        ("tools/list" hdr_method_list_tools)
        (_
          (if (Std.Bool.not (HttpHeaders.valid_plain_header method))
            (error (:mcp.header "Invalid Mcp-Method"))
            (Std.Http.Header.text HttpMetadata.method method)))))

    (fn with_http
      (doc "Use one endpoint and a local tool index. The caller supplies the HTTP service.")
      (types 'a (effects 'e) (effects 'i) (provides 'p) (errors 'x))
      ((endpoint String)
        (?oauth (at (global) (AuthClient.Provider 'i)))
        (?inputs (at (global) (InputClient.Handler 'i)))
        (?events (at (global) (ClientEvents.Observer 'i)))
        (~use (at (local) (fn ((at (local) (Client.Connection (effects Effects 'i)))) 'a (effects 'e) (provides 'p) (errors 'x))))
        (?name String (= "ship-mcp-client")) (?version String (= "0.1.0"))
        (?timeout_ms Int (= 30000)) (?max_response_bytes Int (= 16777216)) (?authorization String))
      (returns 'a) (effects 'e) (provides 'p) (errors (:mcp.client String) 'x)
      (do
        (if (|| (<= timeout_ms 0) (<= max_response_bytes 0))
          (error (:mcp.client "timeout_ms and max_response_bytes must be positive")))
        (let url
          (match (Std.Url.Web.parse endpoint)
            (value value)
            ((error (:invalid_url msg)) (error (:mcp.client (++ "Invalid MCP URL: " msg))))))
        (if (Std.Option.is_some (.fragment url))
          (error (:mcp.client "Remove the fragment from the MCP endpoint URL")))
        (if (Std.Bool.not (Authorization.safe_query (Std.Url.Web.query url)))
          (error (:mcp.client "MCP URLs must omit access_token and use valid query encoding")))
        (if (let (Std.Option.Some handler) oauth)
          (do
            (if (Std.Option.is_some authorization)
              (error (:mcp.client "Choose one HTTP authorization mechanism")))
            (if (!= endpoint (.endpoint handler))
              (error (:mcp.client "OAuth provider is bound to a different MCP endpoint")))))
        (if (&& (|| (Std.Option.is_some authorization) (Std.Option.is_some oauth))
                (Std.Bool.not (AuthDiscovery.safe_url endpoint true)))
          (error (:mcp.client "Authorization requires HTTPS or an explicit local loopback endpoint")))
        (if (let (Std.Option.Some auth) authorization)
          (if (|| (Std.String.is_empty auth) (Std.Bool.not (HttpHeaders.valid_plain_header auth)))
            (error (:mcp.client "Invalid Authorization header"))))
        (let auth_hdr
          (match authorization
            ((Std.Option.Some auth) (Std.Option.Some (Std.Http.Header.text "Authorization" auth)))
            (Std.Option.None Std.Option.None)))
        (let has_oauth (Std.Option.is_some oauth))
        (let timeout (Std.Time.Duration.millis timeout_ms))
        (let send_options (Std.Http.SendOptions .connect_timeout timeout .write_timeout timeout .read_timeout timeout
          .redirects Std.Http.RedirectPolicy.None .auto_gzip false))
        (let base_headers [hdr_content_type hdr_accept hdr_version])
        (let discover_headers
          (if has_oauth
            Std.Option.None
            (Std.Option.Some (build_static_headers base_headers hdr_method_discover auth_hdr Std.Option.None))))
        (let list_tools_headers
          (if has_oauth
            Std.Option.None
            (Std.Option.Some (build_static_headers base_headers hdr_method_list_tools auth_hdr Std.Option.None))))
        (let state
          (State
            .url url
            .authorization (Std.Clone.clone authorization)
            .auth_header auth_hdr
            .has_oauth has_oauth
            .send_options send_options
            .base_headers base_headers
            .discover_headers discover_headers
            .list_tools_headers list_tools_headers
            .timeout_ms timeout_ms
            .max_response_bytes max_response_bytes
            .rules (Std.Map.empty)))
        (let meta (Client.metadata name version (~support (InputClient.support inputs))))
        (let session (type (Client.Connection (effects Effects 'i)))
          (Client.Connection
            .metadata meta
            .encoded_meta (Client.encode_meta meta)
            .encoder (Client.new_encoder false)
            .events (match events
              (Std.Option.None Std.Option.None)
              ((Std.Option.Some observer) (Std.Option.Some (ClientEvents.Observer .select (.select observer)
                .receive (fn ((event Events.Event) (raw Std.Wire.Value)) (observer.receive event raw))))))
            .inputs (match inputs
              (Std.Option.None Std.Option.None)
              ((Std.Option.Some h) (Std.Option.Some (InputClient.Handler .support (.support h)
                .max_rounds (.max_rounds h) .answer (fn ((k String) (req Inputs.Request)) (h.answer k req))))))
            .exchange (fn ((ex (at (local) Client.ExchangeMeta)) (body (at (global) Std.Bytes)) (watch (at (global) Client.Watch)))
              (exchange state oauth ex body watch))))
        (use session)))

    (fn index_page
      (doc "Retain extensions on allowed tools. A rejected definition also blocks calls by name.")
      ((state (at (global) State)) (has_cursor Bool) (result (at (global) Std.Wire.Value)))
      (returns (at (global) (tuple Std.Wire.Value Bool))) (effects) (errors (:mcp.protocol String))
      (do
        (let (mut rules) (type Rules)
          (if has_cursor (.rules state) (Std.Map.empty)))
        (let visible (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
        (let tools (ClientResult.field result "tools" .a (Std.Array Std.Wire.Value)))
        (for (tool tools)
          (let name (ClientResult.field tool "name" .a String))
          (let schema (ClientResult.field tool "inputSchema" .a Std.Wire.Value))
          (if (Std.Map.contains rules name)
            (error (:mcp.protocol (++ "Duplicate tool name: " name))))
          (let entry
            (match (HttpHeaders.bindings schema)
              ((error (:mcp.header _)) Std.Option.None)
              (bindings
                (do
                  (Std.Array.Buf.push visible tool)
                  (let name_hdr (Std.Http.Header.text HttpMetadata.name (HttpHeaders.encode name)))
                  (let static_hdrs
                    (if (&& (Std.Bool.not (.has_oauth state)) (Std.Array.is_empty bindings))
                      (Std.Option.Some
                        (build_static_headers (.base_headers state) hdr_method_call_tool (.auth_header state) (Std.Option.Some name_hdr)))
                      Std.Option.None))
                  (Std.Option.Some (ToolRule .bindings bindings .name_header name_hdr .static_call_headers static_hdrs))))))
          (set rules (Std.Map.put rules (~key name) (~value entry))))
        (set (.rules state) rules)
        (let filtered (< (Std.Array.Buf.len visible) (Std.Array.len tools)))
        (match result
          ((Std.Wire.Value.Object fields)
            (if filtered
              (tuple
                (Std.Wire.Value.Object
                  (Std.Map.put fields (~key "tools") (~value (Std.Wire.Value.Array (Std.Array.Buf.take visible)))))
                true)
              (tuple result false)))
          (_ (error (:mcp.protocol "Expected tools/list result object"))))))

    (fn eval_arguments ((args (at (local) Client.LazyArgs)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors (:mcp.client String))
      (match args
        (Client.LazyArgs.None (Std.Wire.Value.Object (Std.Map.empty)))
        ((Client.LazyArgs.Value value) value)
        ((Client.LazyArgs.Thunk make) (make))))

    (fn require_target_name ((method String) (target_name (Std.Option String)))
      (returns (at (global) (Std.Option String))) (effects) (errors (:mcp.header String))
      (match method
        ((or "tools/call" "prompts/get")
          (match target_name
            ((Std.Option.Some name) (Std.Option.Some (Std.Clone.clone name)))
            (Std.Option.None (error (:mcp.header "Expected a string in name")))))
        (m (when (Tasks.verb m))
          (match target_name
            ((Std.Option.Some id) (Std.Option.Some (Std.Clone.clone id)))
            (Std.Option.None (error (:mcp.header "Expected a string in taskId")))))
        ("resources/read"
          (match target_name
            ((Std.Option.Some uri) (Std.Option.Some (Std.Clone.clone uri)))
            (Std.Option.None (error (:mcp.header "Expected a string in uri")))))
        (_ Std.Option.None)))

    (fn cached_headers ((state State) (meta (at (local) Client.ExchangeMeta)))
      (returns (at (global) (Std.Option (Std.Array Std.Http.Header)))) (effects) (errors (:mcp.client String))
      (if (.has_oauth state)
        Std.Option.None
        (match (.method meta)
          ("tools/call"
            (match (.target_name meta)
              ((Std.Option.Some name)
                (match (Std.Map.get (.rules state) name)
                  ((Std.Option.Some Std.Option.None)
                    (error (:mcp.client (++ "Invalid x-mcp-header annotations on " name))))
                  ((Std.Option.Some (Std.Option.Some rule)) (.static_call_headers rule))
                  (_ Std.Option.None)))
              (Std.Option.None Std.Option.None)))
          ("server/discover" (.discover_headers state))
          ("tools/list" (.list_tools_headers state))
          (_ Std.Option.None))))

    (fn build_headers
      (types (effects 'e))
      ((state State) (oauth (Std.Option (AuthClient.Provider 'e))) (meta (at (local) Client.ExchangeMeta)))
      (returns (at (global) (Std.Array Std.Http.Header))) (effects Std.Time.Clock.Service 'e) (errors (:mcp.client String))
      (match (cached_headers state meta)
        ((Std.Option.Some hdrs) hdrs)
        (Std.Option.None
          (do
            (let method (.method meta))
            (let method_hdr
              (match (method_header method)
                (h h)
                ((error (:mcp.header msg)) (error (:mcp.client msg)))))
            (let out (type (Std.Array.Buf Std.Http.Header)) (Std.Array.Buf.new (~capacity 8)))
            (Std.Array.Buf.push out hdr_content_type)
            (Std.Array.Buf.push out hdr_accept)
            (Std.Array.Buf.push out hdr_version)
            (Std.Array.Buf.push out method_hdr)
            (if (let (Std.Option.Some auth_hdr) (.auth_header state))
              (Std.Array.Buf.push out auth_hdr))
            (let checked_name
              (match (require_target_name method (.target_name meta))
                (n n)
                ((error (:mcp.header msg)) (error (:mcp.client msg)))))
            (if (let (Std.Option.Some name) checked_name)
              (if (== method "tools/call")
                (match (Std.Map.get (.rules state) name)
                  (Std.Option.None
                    (Std.Array.Buf.push out (Std.Http.Header.text HttpMetadata.name (HttpHeaders.encode name))))
                  ((Std.Option.Some Std.Option.None)
                    (error (:mcp.client (++ "Invalid x-mcp-header annotations on " name))))
                  ((Std.Option.Some (Std.Option.Some rule))
                    (do
                      (Std.Array.Buf.push out (.name_header rule))
                      (if (Std.Bool.not (Std.Array.is_empty (.bindings rule)))
                        (do
                          (let args (eval_arguments (.arguments meta)))
                          (let extra
                            (match (HttpHeaders.parameters (.bindings rule) args)
                              (hs hs)
                              ((error (:mcp.header msg)) (error (:mcp.client msg)))))
                          (for (hdr extra)
                            (Std.Array.Buf.push out hdr)))))))
                (Std.Array.Buf.push out (Std.Http.Header.text HttpMetadata.name (HttpHeaders.encode name)))))
            (match (tuple oauth (.grant state))
              ((tuple (Std.Option.Some handler) (Std.Option.Some grant))
                (do
                  (let access (.access (.tokens grant)))
                  (match (.grant_auth_header state)
                    ((Std.Option.Some cached_auth) (Std.Array.Buf.push out cached_auth))
                    (Std.Option.None
                      (match (.proof handler)
                        (Std.Option.None
                          (Std.Array.Buf.push out (Std.Http.Header.text "Authorization" (++ "Bearer " access))))
                        ((Std.Option.Some _)
                          (Std.Array.Buf.push out (Std.Http.Header.text "Authorization" (++ "DPoP " access)))))))
                  (if (let (Std.Option.Some sign) (.proof handler))
                    (do
                      (let proof
                        (match (sign access (.nonce state))
                          (p p)
                          ((error (:mcp.auth msg)) (error (:mcp.client msg)))))
                      (Std.Array.Buf.push out (Std.Http.Header.text "DPoP" proof))))))
              (_ ()))
            (Std.Array.Buf.take out)))))

    (fn nonce_challenge (types (effects 'e))
      ((state State) (oauth (Std.Option (AuthClient.Provider 'e))) (challenge Challenge))
      (returns (at (global) (Std.Option String))) (effects) (errors (:mcp.auth String))
      (match oauth
        ((Std.Option.Some handler)
          (when (&& (== (.status challenge) 401) (&& (Std.Option.is_some (.grant state)) (Std.Option.is_some (.proof handler)))))
          (match (AuthHeaders.challenge (.headers challenge) (~scheme "DPoP"))
            ((Std.Option.Some params) (when (== (.error params) (Std.Option.Some "use_dpop_nonce")))
              (Std.Option.Some (OAuthHttp.nonce (.headers challenge))))
            (_ Std.Option.None)))
        (_ Std.Option.None)))

    (fn renew
      (types (effects 'e))
      ((state (at (global) State)) (oauth (at (global) (Std.Option (AuthClient.Provider 'e))))
        (status Int) (fields (Std.Array Std.Http.Header)))
      (returns Unit) (effects Effects 'e) (errors (:mcp.client String) (:mcp.transport String))
      (match oauth
        (Std.Option.None (error (:mcp.transport (interpolate "HTTP " (hole status) " authorization failed"))))
        ((Std.Option.Some handler)
          (do
            (let prior (.grant state))
            (set (.grant state) Std.Option.None)
            (set (.grant_auth_header state) Std.Option.None)
            (match (handler.respond prior status fields)
              ((error (:mcp.auth msg)) (error (:mcp.client msg)))
              (grant
                (do
                  (let access (.access (.tokens grant)))
                  (if (AuthHeaders.valid_token access)
                    (do
                      (let prefix (if (Std.Option.is_some (.proof handler)) "DPoP " "Bearer "))
                      (set (.grant_auth_header state)
                        (Std.Option.Some (Std.Http.Header.text "Authorization" (++ prefix access))))
                      (set (.grant state) (Std.Option.Some grant)))
                    (error (:mcp.client "Invalid OAuth access token"))))))))))

    (fn exchange
      (doc "Retry only a rejected HTTP request, at most once per challenge type. Never replay an interrupted operation.")
      (types (effects 'e))
      ((state (at (global) State)) (oauth (at (global) (Std.Option (AuthClient.Provider 'e))))
        (meta (at (local) Client.ExchangeMeta)) (body (at (global) Std.Bytes)) (watch (at (global) Client.Watch)))
      (returns (at (global) (tuple Response.Incoming (Std.Option Response.RawSpan))))
      (effects Effects ClientStream.Deliver ClientEvents.Deliver 'e)
      (errors Client.Errors)
      (do
        (let (mut retried_nonce) false)
        (let (mut authorized) false)
        (let (mut upgraded) false)
        (if (let (Std.Option.Some grant) (.grant state))
          (if (AuthClient.expired grant)
            (do (renew state oauth 401 []) (set authorized true))))
        (let (mut reply) (type (at (global) (Std.Option (tuple Response.Incoming (Std.Option Response.RawSpan))))) Std.Option.None)
        (while (Std.Option.is_none reply)
          (let signed (build_headers state oauth meta))
          (let post (Std.Http.Request.make Std.Http.Method.Post (.url state) signed body))
          (match (receive post state meta watch)
            ((error (:mcp.challenge challenge))
              (do
                (let status (.status challenge))
                (match (nonce_challenge state oauth challenge)
                  ((error (:mcp.auth msg)) (error (:mcp.client msg)))
                  ((Std.Option.Some nonce)
                    (do
                      (if retried_nonce (error (:mcp.transport "Repeated DPoP nonce challenge")))
                      (set retried_nonce true)
                      (set (.nonce state) (Std.Option.Some nonce))))
                  (Std.Option.None
                    (do
                      (if (if (== status 401) authorized upgraded)
                        (do
                          (set (.grant state) Std.Option.None)
                          (set (.grant_auth_header state) Std.Option.None)
                          (error (:mcp.transport (interpolate "Repeated HTTP " (hole status) " authorization challenge")))))
                      (if (== status 401) (set authorized true) (set upgraded true))
                      (renew state oauth status (.headers challenge)))))))
            ((error (:http err))
              (if (matches (.kind err) Std.Http.ClientError.Kind.Timeout)
                (error :mcp.timeout)
                (error (:mcp.transport (.message err)))))
            ((tuple (Response.Incoming.Success result) span)
              (if (== (.method meta) "tools/list")
                (do
                  (let (tuple indexed filtered) (index_page state (.has_cursor meta) result))
                  (set reply (Std.Option.Some (tuple (Response.Incoming.Success indexed)
                    (if filtered Std.Option.None span)))))
                (set reply (Std.Option.Some (tuple (Response.Incoming.Success result) span)))))
            (other (set reply (Std.Option.Some other)))))
        (Std.Option.with_default reply (~default (tuple Response.Incoming.Notification Std.Option.None)))))

    (fn json_body
      (doc "Keep the first chunk intact. Allocate a buffer only if the response spans multiple chunks.")
      ((handle Int) (deadline Int) (limit Int))
      (returns (at (global) Std.Bytes)) (effects Effects) (errors :mcp.timeout (:mcp.protocol String) (:http Std.Http.ClientError))
      (do
        (if (>= (Std.Time.Clock.Service.monotonic_nanos) deadline) (error :mcp.timeout))
        (let (mut first) (Std.Bytes.empty))
        (let (mut rest) (type (Std.Option Std.Bytes.Buf)) Std.Option.None)
        (let (mut remaining) limit)
        (let (mut done) false)
        (while (Std.Bool.not done)
          (match (Std.Http.Client.Service.next_chunk handle)
            (Std.Http.StreamFrame.Done (set done true))
            ((Std.Http.StreamFrame.Chunk chunk)
              (do
                (if (>= (Std.Time.Clock.Service.monotonic_nanos) deadline) (error :mcp.timeout))
                (set remaining (- remaining (Std.Bytes.len chunk)))
                (if (< remaining 0) (error (:mcp.protocol "HTTP reply exceeds max_response_bytes")))
                (match rest
                  ((Std.Option.Some buf) (Std.Bytes.Buf.push buf chunk))
                  (Std.Option.None (when (Std.Bytes.is_empty first)) (set first chunk))
                  (Std.Option.None
                    (do
                      (let buf (Std.Bytes.Buf.new (~capacity (- limit remaining))))
                      (Std.Bytes.Buf.push buf first)
                      (Std.Bytes.Buf.push buf chunk)
                      (set rest (Std.Option.Some buf)))))))))
        (match rest
          ((Std.Option.Some buf) (Std.Bytes.Buf.take buf))
          (Std.Option.None first))))

    (fn unexpected ((status Int)) (returns (at (global) String)) (effects) (errors)
      (interpolate "Unexpected HTTP " (hole status) " response"))

    (fn receive
      (doc "Dropping the stream closes an unfinished response, including on timeout and early SSE completion.")
      ((post Std.Http.Request) (state State) (meta (at (local) Client.ExchangeMeta)) (watch (at (global) Client.Watch)))
      (returns (at (global) (tuple Response.Incoming (Std.Option Response.RawSpan))))
      (effects Effects ClientStream.Deliver ClientEvents.Deliver)
      (errors Client.Errors (:http Std.Http.ClientError) (:mcp.challenge Challenge))
      (do
        (let timeout_ms (.timeout_ms state))
        (let limit (.max_response_bytes state))
        (let (mut deadline) (ClientPipe.after_ms timeout_ms))
        (let stream (Std.Http.open post (~options (.send_options state))))
        (let status (.status stream))
        (if (matches status (or 401 403))
          (error (:mcp.challenge (Challenge .status status .headers (.headers stream)))))
        (let media (HttpMetadata.content_type (.headers stream)))
        (let id (.id meta))
        (if (== media HttpMetadata.json)
          (do
            (let payload (json_body (.handle stream) deadline limit))
            (match (Response.decode_with_span payload id)
              ((error err) (if (== status 200) (error err) (error (:mcp.transport (unexpected status)))))
              ((tuple (Response.Incoming.Failure err) _) (tuple (Response.Incoming.Failure err) Std.Option.None))
              (_ (when (Std.Option.is_some watch)) (error (:mcp.protocol "Expected an SSE subscription stream")))
              ((tuple value span) (if (== status 200) (tuple value span) (error (:mcp.transport (unexpected status)))))))
          (do
            (if (|| (!= status 200) (!= media HttpMetadata.events))
              (error (:mcp.transport (unexpected status))))
            (let events
              (Events.State .options (Std.Option.with_default (.event_options meta) (~default (Events.Options)))))
            (let decoder (Sse.decoder id (~max_bytes limit)))
            (let (mut remaining) limit)
            (let (mut reply) (type (Std.Option Response.Incoming)) Std.Option.None)
            (if (>= (Std.Time.Clock.Service.monotonic_nanos) deadline) (error :mcp.timeout))
            (while (Std.Option.is_none reply)
              (let frame (Std.Http.Client.Service.next_chunk (.handle stream)))
              (if (>= (Std.Time.Clock.Service.monotonic_nanos) deadline) (error :mcp.timeout))
              (match frame
                ((Std.Http.StreamFrame.Chunk chunk)
                  (match watch
                    ((Std.Option.Some sub_state)
                      (do
                        (set reply (Sse.feed_with decoder chunk
                          (~consume (fn ((payload Std.Bytes)) (ClientStream.decode sub_state payload id)))))
                        ; After the acknowledgment, use an idle timeout and a per-event byte limit.
                        (if (Std.Option.is_some (.agreed sub_state))
                          (set deadline (ClientPipe.after_ms timeout_ms)))))
                    (Std.Option.None
                      (do
                        (set remaining (- remaining (Std.Bytes.len chunk)))
                        (if (< remaining 0) (error (:mcp.protocol "HTTP reply exceeds max_response_bytes")))
                        (set reply (Sse.feed_with decoder chunk
                          (~consume (fn ((payload Std.Bytes)) (ClientEvents.decode events payload id)))))))))
                (Std.Http.StreamFrame.Done
                  (error (:mcp.protocol "SSE stream ended before a final response")))))
            (tuple (Std.Option.with_default reply (~default Response.Incoming.Notification)) Std.Option.None)))))))
