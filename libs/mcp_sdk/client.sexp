(add
  (module Client
    (type Effects (effects ClientPipe.Effects))
    (type Errors
      (tags ClientPipe.Errors :mcp.cancelled (:mcp.client String) (:mcp.protocol String)
        (:mcp.rpc Response.RpcError) (:mcp.input_required Std.Wire.Value)))

    (type Watch (Std.Option ClientStream.State))

    (type LazyArgs (meta (escape Never) (derive None))
      (variant
        None
        (Value (at (global) Std.Wire.Value))
        (Thunk (at (local) (fn () (at (global) Std.Wire.Value) (errors (:mcp.client String)))))))

    (type ExchangeMeta (meta (escape Never) (derive None))
      (record
        (.id (at (global) Std.Wire.Value))
        (.method (at (global) String))
        (.target_name (at (global) (Std.Option String)) (= Std.Option.None))
        (.has_cursor Bool (= false))
        (.event_options (at (global) (Std.Option Events.Options)) (= Std.Option.None))
        (.arguments (at (local) LazyArgs) (= LazyArgs.None))))

    (type Encoder (meta (derive None))
      (record
        (.buf (mut (at (global) Std.String.Buf)))
        (.trailing_lf Bool (= false))))

    (type Connection
      (doc "A scoped exchange function carries the effects of its transport.")
      (types (effects 'e)) (meta (escape Never) (derive None))
      (record
        (.exchange (at (global) (fn ((at (local) ExchangeMeta) (at (global) Std.Bytes) (at (global) Watch))
          (at (global) (tuple Response.Incoming (Std.Option Response.RawSpan)))
          (effects ClientStream.Deliver ClientEvents.Deliver 'e) (errors Errors))))
        (.events (at (global) (Std.Option (ClientEvents.Observer 'e))))
        (.metadata (at (global) Std.Wire.Value))
        (.encoded_meta (at (global) String))
        (.encoded_task_meta (mut (at (global) (Std.Option String))) (= Std.Option.None))
        (.encoder (at (global) Encoder))
        (.last_result_json (mut (at (global) (Std.Option Response.RawSpan))) (= Std.Option.None))
        (.inputs (at (global) (Std.Option (InputClient.Handler 'e))))
        (.next_id (mut Int) (= 1))))

    (fn new_encoder ((trailing_lf Bool)) (returns (at (global) Encoder)) (effects) (errors)
      (Encoder .buf (Std.String.Buf.new (~capacity 512)) .trailing_lf trailing_lf))

    (type Session (Connection (effects Effects)))

    (fn metadata ((name String) (version String) (?support Inputs.Support (= (Inputs.Support)))) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> Protocol.version_key (Std.Wire.Value.String Protocol.version))
          (=> Protocol.capabilities_key (Inputs.capabilities support))
          (=> "io.modelcontextprotocol/clientInfo"
            (Std.Wire.Value.Object
              (Std.Map
                (=> "name" (Std.Wire.Value.String (Std.Clone.clone name)))
                (=> "version" (Std.Wire.Value.String (Std.Clone.clone version)))))))))

    (fn encode_meta ((meta Std.Wire.Value)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Json.encode meta)
        (text text)
        ((error _) "{}")))

    (fn take_last_result_json (types (effects 'e)) ((session (at (local) (Connection 'e))))
      (returns (at (global) (Std.Option Response.RawSpan))) (effects) (errors)
      (do
        (let span (.last_result_json session))
        (set (.last_result_json session) Std.Option.None)
        span))

    (fn with_stdio
      (doc "Run a callback with one server process. Its pipes and lifetime are scoped to the callback.")
      (types 'a (effects 'e) (effects 'i) (provides 'p) (errors 'x))
      ((command Std.Process.Command)
        (?inputs (at (global) (InputClient.Handler 'i)))
        (?events (at (global) (ClientEvents.Observer 'i)))
        (~use (at (local) (fn ((at (local) (Connection (effects Effects 'i)))) 'a (effects 'e) (provides 'p) (errors 'x))))
        (?name String (= "ship-mcp-client")) (?version String (= "0.1.0"))
        (?timeout_ms Int (= 30000)) (?max_line_bytes Int (= 16777216)))
      (returns 'a) (effects Effects 'e) (provides 'p) (errors (:mcp.client String) (:mcp.transport String) 'x)
      (do
        (if (|| (<= timeout_ms 0) (<= max_line_bytes 0))
          (error (:mcp.client "timeout_ms and max_line_bytes must be positive")))
        (if (== (.stderr command) Std.Process.Stdio.Pipe)
          (error (:mcp.client "Choose inherited or null stderr for the server")))
        (let child
          (match (Std.Process.spawn
              (Std.Process.with_stdio command (~stdin Std.Process.Stdio.Pipe) (~stdout Std.Process.Stdio.Pipe)))
            (proc proc)
            ((error (:not_found _)) (error (:mcp.transport (++ "Server not found: " (.program command)))))
            ((error (:permission_denied _)) (error (:mcp.transport (++ "Cannot execute " (.program command)))))
            ((error (:io_error msg)) (error (:mcp.transport msg)))))
        (let _guard (ClientPipe.Guard .child child))
        (let pipe (ClientPipe.Pipe .child child .deadline_ns 0))
        (let meta (metadata name version (~support (InputClient.support inputs))))
        (let session (type (Connection (effects Effects 'i)))
          (Connection
            .metadata meta
            .encoded_meta (encode_meta meta)
            .encoder (new_encoder true)
            .events (match events
              (Std.Option.None Std.Option.None)
              ((Std.Option.Some observer) (Std.Option.Some (ClientEvents.Observer .select (.select observer)
                .receive (fn ((event Events.Event) (raw Std.Wire.Value)) (observer.receive event raw))))))
            .inputs (match inputs
              (Std.Option.None Std.Option.None)
              ((Std.Option.Some h) (Std.Option.Some (InputClient.Handler .support (.support h)
                .max_rounds (.max_rounds h) .answer (fn ((k String) (req Inputs.Request)) (h.answer k req))))))
            .exchange (fn ((ex (at (local) ExchangeMeta)) (bytes (at (global) Std.Bytes)) (watch (at (global) Watch)))
              (stdio pipe ex bytes timeout_ms max_line_bytes watch))))
        (match (use session)
          (value (do (ClientPipe.shutdown child) value))
          ((error err) (do (ClientPipe.shutdown child) (error err))))))

    (fn stdio
      ((pipe (at (global) ClientPipe.Pipe)) (meta (at (local) ExchangeMeta)) (body (at (global) Std.Bytes))
        (timeout_ms Int) (max_line_bytes Int) (watch (at (global) Watch)))
      (returns (at (global) (tuple Response.Incoming (Std.Option Response.RawSpan))))
      (effects Effects ClientStream.Deliver ClientEvents.Deliver) (errors Errors)
      (do
        (if (Std.Bool.not (.ready pipe))
          (error (:mcp.client "Connection busy or interrupted. Start a new session")))
        (set (.ready pipe) false)
        (set (.deadline_ns pipe) (ClientPipe.after_ms timeout_ms))
        (let blen (Std.Bytes.len body))
        (let wire
          (if (&& (> blen 0) (== (Std.Byte.to_int (Std.Bytes.raw_at body (- blen 1))) 10))
            body
            (Std.Bytes.concat body b"\n")))
        (ClientPipe.send pipe wire (~checked true))
        (let id (.id meta))
        (let events
          (match (.event_options meta)
            ((Std.Option.Some opts) (Std.Option.Some (Events.State .options opts)))
            (Std.Option.None Std.Option.None)))
        (let (mut stale) 0)
        (let (mut reply) (type (at (global) (Std.Option Response.Incoming))) Std.Option.None)
        (let (mut result_span) (type (at (global) (Std.Option Response.RawSpan))) Std.Option.None)
        (let fast_decode (&& (Std.Option.is_none watch) (Std.Option.is_none events)))
        (while (Std.Option.is_none reply)
          (let line
            (match (ClientPipe.read_line pipe max_line_bytes)
              ((error :mcp.timeout) (do (cancel (.child pipe) id) (error :mcp.timeout)))
              (raw raw)))
          (if (&& fast_decode (Std.Bool.not (ClientPipe.has_cancelled pipe)))
            (match (Response.decode_with_span line id)
              ((tuple Response.Incoming.Notification _) ())
              ((tuple incoming span)
                (do
                  (set reply (Std.Option.Some incoming))
                  (set result_span span))))
            (do
              (let (tuple fields span) (Response.fields_with_span line))
              (let skipped
                (if (ClientPipe.has_cancelled pipe)
                  (match (ClientStream.classify_stale fields id (.cancelled pipe))
                    (ClientStream.Stale.None false)
                    (ClientStream.Stale.Notification true)
                    ((ClientStream.Stale.Terminal cid)
                      (do (ClientPipe.forget_cancelled pipe cid) true)))
                  false))
              (if skipped
                (do
                  (set stale (+ stale 1))
                  (if (> stale ClientPipe.max_stale_frames)
                    (error (:mcp.protocol "Too many stale messages from cancelled subscription"))))
                (match watch
                  (Std.Option.None
                    (match events
                      ((Std.Option.Some ev_state)
                        (match (ClientEvents.decode_fields ev_state fields id)
                          ((Std.Option.Some incoming)
                            (do
                              (set reply (Std.Option.Some incoming))
                              (if (matches incoming (Response.Incoming.Success _))
                                (set result_span span))))
                          (Std.Option.None ())))
                      (Std.Option.None
                        (match (Response.envelope fields id)
                          (Response.Incoming.Notification ())
                          (incoming
                            (do
                              (set reply (Std.Option.Some incoming))
                              (if (matches incoming (Response.Incoming.Success _))
                                (set result_span span))))))))
                  ((Std.Option.Some state)
                    (do
                      (let before (.events state))
                      (set reply (ClientStream.decode_fields state fields id (~stdio true)))
                      (if (matches reply (Std.Option.Some (Response.Incoming.Success _)))
                        (set result_span span))
                      (if (> (.events state) before)
                        (set (.deadline_ns pipe) (ClientPipe.after_ms timeout_ms))
                        (if (Std.Option.is_none reply)
                          (do
                            (set stale (+ stale 1))
                            (if (> stale ClientPipe.max_stale_frames)
                              (error (:mcp.protocol "Too many stale messages from cancelled subscription"))))))
                      (if (.cancelled state)
                        (do (set (.ready pipe) true) (error :mcp.cancelled)))
                      (if (matches reply (Std.Option.Some Response.Incoming.Notification))
                        (do
                          (ClientPipe.send pipe (cancellation id))
                          (ClientPipe.remember_cancelled pipe id))))))))))
        (set (.ready pipe) true)
        (tuple (Std.Option.with_default reply (~default Response.Incoming.Notification)) result_span)))

    (fn cancellation ((id Std.Wire.Value)) (returns (at (global) Std.Bytes)) (effects) (errors Errors)
      (match (Std.Json.encode (Std.JsonRpc.notify "notifications/cancelled" (Std.Wire.Value.Object (Std.Map (=> "requestId" id)))))
        (text (Std.String.to_bytes (++ text "\n")))
        ((error _) (error (:mcp.client "Cannot encode cancellation")))))

    (fn cancel ((child Std.Process.Child) (id Std.Wire.Value))
      (returns Unit) (effects Std.Process.Service) (errors)
      ; Do not block past the deadline if the server has stopped reading.
      (match (Std.Process.try_write_stdin child (cancellation id))
        (_ ())
        ((error _) ())))

    (fn task_metadata ((meta (at (global) Std.Wire.Value))) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match meta
        ((Std.Wire.Value.Object fields)
          (do
            (let caps (Std.Option.with_default (Inputs.object meta Protocol.capabilities_key) (~default (Std.Map.empty))))
            (let existing (Std.Option.with_default (Inputs.object (Std.Wire.Value.Object caps) "extensions")
              (~default (Std.Map.empty))))
            (let extended (Std.Map.put caps (~key "extensions") (~value (Tasks.capabilities ~existing))))
            (Std.Wire.Value.Object (Std.Map.put fields (~key Protocol.capabilities_key) (~value (Std.Wire.Value.Object extended))))))
        (_ meta)))

    (fn task_meta_json (types (effects 'e)) ((session (at (local) (Connection 'e))))
      (returns (at (global) String)) (effects) (errors)
      (match (.encoded_task_meta session)
        ((Std.Option.Some cached) cached)
        (Std.Option.None
          (do
            (let encoded (encode_meta (task_metadata (.metadata session))))
            (set (.encoded_task_meta session) (Std.Option.Some encoded))
            encoded))))

    (fn reset_encode_buf ((enc (at (global) Encoder)))
      (returns Unit) (effects) (errors)
      (do
        (let buf (.buf enc))
        (if (> (Std.String.Buf.byte_len buf) 65536)
          (set (.buf enc) (Std.String.Buf.new (~capacity 512)))
          (Std.String.Buf.clear buf))))

    (fn finish_encode_buf ((enc (at (global) Encoder)))
      (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (.buf enc))
        (if (.trailing_lf enc) (Std.String.Buf.push_str buf "\n"))
        (let bytes (Std.String.to_bytes (Std.String.Buf.freeze buf)))
        (reset_encode_buf enc)
        bytes))

    (fn encode_envelope
      ((enc (at (global) Encoder)) (id_num Int) (method String)
        (params (Std.Map String Std.Wire.Value)) (meta_json String))
      (returns (at (global) Std.Bytes)) (effects) (errors (:mcp.client String))
      (do
        (let buf (.buf enc))
        (Std.String.Buf.clear buf)
        (Std.String.Buf.push_str buf "{\"jsonrpc\":\"2.0\",\"id\":")
        (Std.String.Buf.push_int buf id_num)
        (Std.String.Buf.push_str buf ",\"method\":")
        (Std.Json.Writer.push_quoted buf method)
        (Std.String.Buf.push_str buf ",\"params\":{")
        (let w (Std.Json.Writer.of_builder buf 0))
        (for (entry (Std.Map.entries params))
          (let key (.key entry))
          (if (!= key "_meta")
            (do
              (Std.Json.Writer.push_quoted buf key)
              (Std.String.Buf.push_str buf ":")
              (match (Std.Wire.Encode.encode (.value entry) w)
                (_ ())
                ((error _) (do (reset_encode_buf enc) (error (:mcp.client "Cannot encode request as JSON")))))
              (Std.String.Buf.push_str buf ","))))
        (Std.String.Buf.push_str buf "\"_meta\":")
        (Std.String.Buf.push_str buf meta_json)
        (Std.String.Buf.push_str buf "}}")
        (finish_encode_buf enc)))

    (fn encode_simple
      ((enc (at (global) Encoder)) (id_num Int) (method String)
        (field_key String) (field_val (Std.Option String)) (meta_json String))
      (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (.buf enc))
        (Std.String.Buf.clear buf)
        (Std.String.Buf.push_str buf "{\"jsonrpc\":\"2.0\",\"id\":")
        (Std.String.Buf.push_int buf id_num)
        (Std.String.Buf.push_str buf ",\"method\":")
        (Std.Json.Writer.push_quoted buf method)
        (Std.String.Buf.push_str buf ",\"params\":{")
        (if (let (Std.Option.Some v) field_val)
          (do
            (Std.String.Buf.push_str buf field_key)
            (Std.Json.Writer.push_quoted buf v)
            (Std.String.Buf.push_str buf ",")))
        (Std.String.Buf.push_str buf "\"_meta\":")
        (Std.String.Buf.push_str buf meta_json)
        (Std.String.Buf.push_str buf "}}")
        (finish_encode_buf enc)))

    (fn encode_call_tool
      (types ('a Std.Wire.Encode))
      ((enc (at (global) Encoder)) (id_num Int) (name String) (arguments 'a) (meta_json String))
      (returns (at (global) Std.Bytes)) (effects) (errors (:mcp.client String))
      (do
        (let buf (.buf enc))
        (Std.String.Buf.clear buf)
        (Std.String.Buf.push_str buf "{\"jsonrpc\":\"2.0\",\"id\":")
        (Std.String.Buf.push_int buf id_num)
        (Std.String.Buf.push_str buf ",\"method\":\"tools/call\",\"params\":{\"name\":")
        (Std.Json.Writer.push_quoted buf name)
        (Std.String.Buf.push_str buf ",\"arguments\":")
        (let arg_start (Std.String.Buf.byte_len buf))
        (let w (Std.Json.Writer.of_builder buf 0))
        (match (Std.Wire.Encode.encode arguments w)
          (_ ())
          ((error _) (do (reset_encode_buf enc) (error (:mcp.client "Cannot encode tool arguments")))))
        (let arg_end (Std.String.Buf.byte_len buf))
        (Std.String.Buf.push_str buf ",\"_meta\":")
        (Std.String.Buf.push_str buf meta_json)
        (Std.String.Buf.push_str buf "}}")
        (let bytes (finish_encode_buf enc))
        (if (Std.Bool.not (&& (> arg_end arg_start) (== (Std.Byte.to_int (Std.Bytes.raw_at bytes arg_start)) 123)))
          (error (:mcp.client "Tool arguments must encode to an object")))
        bytes))

    (fn params_target_name ((method String) (params (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match method
        ((or "tools/call" "prompts/get")
          (match (Std.Map.get params "name")
            ((Std.Option.Some (Std.Wire.Value.String text)) (Std.Option.Some (Std.Clone.clone text)))
            (_ Std.Option.None)))
        (m (when (Tasks.verb m))
          (match (Std.Map.get params "taskId")
            ((Std.Option.Some (Std.Wire.Value.String text)) (Std.Option.Some (Std.Clone.clone text)))
            (_ Std.Option.None)))
        ("resources/read"
          (match (Std.Map.get params "uri")
            ((Std.Option.Some (Std.Wire.Value.String text)) (Std.Option.Some (Std.Clone.clone text)))
            (_ Std.Option.None)))
        (_ Std.Option.None)))

    (fn exchange
      (doc "Encode the same per-request metadata and JSON-RPC envelope for every transport.")
      (types (effects 'e))
      ((session (at (local) (Connection 'e))) (method String) (params (Std.Map String Std.Wire.Value))
        (watch (at (global) Watch)) (tasks Bool))
      (returns (at (global) Response.Incoming)) (effects ClientStream.Deliver 'e) (errors Errors)
      (do
        (let id_num (.next_id session))
        (let id (Std.Wire.Value.Number (Std.Int.to_string id_num)))
        ; Capabilities are per request. Declaring tasks lets the server answer this request with one.
        (let use_tasks
          (|| tasks (match watch
            ((Std.Option.Some stream) (Std.Bool.not (Std.Array.is_empty (.task_ids (.requested stream)))))
            (Std.Option.None false))))
        (let (tuple meta_json event_options)
          (match (tuple (.events session) watch)
            ((tuple (Std.Option.Some observer) Std.Option.None)
              (do
                (let base (if use_tasks (task_metadata (.metadata session)) (.metadata session)))
                (let opts (observer.select (Protocol.Request .id id .method method .params (Std.Wire.Value.Object params))))
                (let meta (ClientEvents.metadata base opts))
                (let json
                  (match (Std.Json.encode meta)
                    (text text)
                    ((error _) (error (:mcp.client "Cannot encode request as JSON")))))
                (tuple json (Std.Option.Some opts))))
            (_ (tuple (if use_tasks (task_meta_json session) (.encoded_meta session)) Std.Option.None))))
        (let bytes (encode_envelope (.encoder session) id_num method params meta_json))
        (let args
          (if (== method "tools/call")
            (LazyArgs.Value
              (Std.Option.with_default (Std.Map.get params "arguments")
                (~default (Std.Wire.Value.Object (Std.Map.empty)))))
            LazyArgs.None))
        (let ex
          (ExchangeMeta
            .id id
            .method (Std.Clone.clone method)
            .target_name (params_target_name method params)
            .has_cursor (Std.Map.contains params "cursor")
            .event_options event_options
            .arguments args))
        (set (.next_id session) (+ id_num 1))
        (set (.last_result_json session) Std.Option.None)
        (let (tuple reply span)
          (match (session.exchange ex bytes watch)
            (pair pair)
            ((effect (ClientEvents.Deliver event raw))
              (if (let (Std.Option.Some observer) (.events session))
                (observer.receive event raw)))))
        (set (.last_result_json session) span)
        reply))

    (fn send_direct (types (effects 'e))
      ((session (at (local) (Connection 'e))) (meta (at (local) ExchangeMeta)) (bytes (at (global) Std.Bytes)))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Errors)
      (do
        (set (.next_id session) (+ (.next_id session) 1))
        (set (.last_result_json session) Std.Option.None)
        (let (tuple reply span)
          (match (session.exchange meta bytes Std.Option.None)
            (pair pair)
            ((effect (ClientStream.Deliver _ _) k) (resume k false))
            ((effect (ClientEvents.Deliver event raw))
              (if (let (Std.Option.Some observer) (.events session))
                (observer.receive event raw)))))
        (set (.last_result_json session) span)
        (match reply
          ((Response.Incoming.Failure err) (error (:mcp.rpc err)))
          ((Response.Incoming.Success result) result)
          (Response.Incoming.Notification (error (:mcp.protocol "Expected a response"))))))

    (fn once (types (effects 'e))
      ((session (at (local) (Connection 'e))) (method String) (params (Std.Map String Std.Wire.Value))
        (?tasks Bool (= false)))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Errors)
      (match (exchange session method params Std.Option.None tasks)
          ((effect (ClientStream.Deliver _ _) k) (resume k false))
          ((Response.Incoming.Failure err) (error (:mcp.rpc err)))
          ((Response.Incoming.Success result) result)
          (Response.Incoming.Notification (error (:mcp.protocol "Expected a response")))))

    (fn request (types (effects 'e))
      ((session (at (local) (Connection 'e))) (method String) (params (Std.Map String Std.Wire.Value))
        (?tasks Bool (= false)))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Errors)
      (do
        (let (mut raw) (once session method params ~tasks))
        (if (let (Std.Option.Some handler) (.inputs session))
          (do
            (let (mut remaining) (.max_rounds handler))
            (while (== (Std.Wire.Value.get raw "resultType") (Std.Option.Some (Std.Wire.Value.String "input_required")))
              (if (Std.Bool.not (Inputs.eligible method))
                (error (:mcp.protocol "This method cannot request client input")))
              (if (<= remaining 0) (error (:mcp.client "Exceeded input round limit")))
              (set remaining (- remaining 1))
              (set raw (once session method (InputClient.retry handler params raw) ~tasks)))))
        raw))

    (fn listen
      (doc "Handle ClientStream.Deliver for each acknowledgment or update. Return false to cancel.")
      (types (effects 'e))
      ((session (at (local) (Connection 'e))) (filter Subscriptions.Filter))
      (returns Unit) (effects ClientStream.Deliver 'e) (errors Errors)
      (do
        (let requested
          (match (Subscriptions.parse (Subscriptions.params filter))
            ((error (:mcp.params msg)) (error (:mcp.client msg)))
            (checked checked)))
        (let watch (Std.Option.Some (ClientStream.State .requested requested)))
        (let params (Std.Map (=> "notifications" (Subscriptions.filter_value requested))))
        (match (exchange session Subscriptions.listen_method params watch false)
          ((Response.Incoming.Failure err) (error (:mcp.rpc err)))
          (_ ()))))

    (fn complete (types (effects 'e))
      ((session (at (local) (Connection 'e))) (query Completions.Query))
      (returns (at (global) ClientResult.Completion)) (effects 'e) (errors Errors)
      (do
        (let params (Completions.params query))
        (match (Completions.parse params)
          ((error (:mcp.params msg)) (error (:mcp.client msg)))
          (_ ()))
        (match params
          ((Std.Wire.Value.Object fields) (ClientResult.completion (request session "completion/complete" fields)))
          (_ (error (:mcp.client "Invalid completion parameters"))))))

    (fn supports_revision ((err Response.RpcError)) (returns Bool) (effects) (errors)
      (match (.data err)
        ((Std.Option.Some data) (when (== (.code err) -32022))
          (&& (== (Std.Wire.Value.get data "requested") (Std.Option.Some (Std.Wire.Value.String Protocol.version)))
            (match (Std.Wire.Value.get data "supported")
              ((Std.Option.Some (Std.Wire.Value.Array versions))
                (Std.Array.any versions (~f (fn ((v Std.Wire.Value)) (== v (Std.Wire.Value.String Protocol.version))))))
              (_ false))))
        (_ false)))

    (fn discover_once (types (effects 'e)) ((session (at (local) (Connection 'e))))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Errors)
      (if (&& (Std.Option.is_none (.events session)) (Std.Option.is_none (.inputs session)))
        (do
          (let id_num (.next_id session))
          (let bytes (encode_simple (.encoder session) id_num "server/discover" "" Std.Option.None (.encoded_meta session)))
          (let ex (ExchangeMeta .id (Std.Wire.Value.Number (Std.Int.to_string id_num)) .method "server/discover"))
          (send_direct session ex bytes))
        (request session "server/discover" (Std.Map.empty))))

    (fn discover
      (doc "Retry read-only discovery once if the rejecting peer explicitly offers our revision.")
      (types (effects 'e)) ((session (at (local) (Connection 'e))))
      (returns (at (global) ClientResult.Discovery)) (effects 'e) (errors Errors)
      (ClientResult.discovery
        (match (discover_once session)
          ((error (:mcp.rpc err))
            (if (supports_revision err)
              (discover_once session)
              (error (:mcp.rpc err))))
          (result result))))

    (fn list_page (types (effects 'e))
      ((session (at (local) (Connection 'e))) (method String) (cursor (Std.Option String)))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Errors)
      (if (&& (Std.Option.is_none (.events session)) (Std.Option.is_none (.inputs session)))
        (do
          (let id_num (.next_id session))
          (let bytes (encode_simple (.encoder session) id_num method "\"cursor\":" cursor (.encoded_meta session)))
          (let ex
            (ExchangeMeta
              .id (Std.Wire.Value.Number (Std.Int.to_string id_num))
              .method (Std.Clone.clone method)
              .has_cursor (Std.Option.is_some cursor)))
          (send_direct session ex bytes))
        (request session method
          (match cursor
            (Std.Option.None (Std.Map.empty))
            ((Std.Option.Some value) (Std.Map (=> "cursor" (Std.Wire.Value.String value))))))))

    (fn list_tools (types (effects 'e)) ((session (at (local) (Connection 'e))) (?cursor String))
      (returns (at (global) ClientResult.Page)) (effects 'e) (errors Errors)
      (ClientResult.page (list_page session "tools/list" cursor)))

    (fn list_resources (types (effects 'e)) ((session (at (local) (Connection 'e))) (?cursor String))
      (returns (at (global) ClientResult.ResourcePage)) (effects 'e) (errors Errors)
      (ClientResult.listing (list_page session "resources/list" cursor) "resources" .a Resources.Definition))

    (fn list_resource_templates (types (effects 'e)) ((session (at (local) (Connection 'e))) (?cursor String))
      (returns (at (global) ClientResult.TemplatePage)) (effects 'e) (errors Errors)
      (ClientResult.listing (list_page session "resources/templates/list" cursor)
        "resourceTemplates" .a Resources.TemplateDefinition))

    (fn read_resource (types (effects 'e)) ((session (at (local) (Connection 'e))) (~uri String))
      (returns (at (global) ClientResult.Read)) (effects 'e) (errors Errors)
      (do
        (if (Std.Bool.not (ResourceUri.valid uri)) (error (:mcp.client "Expected an absolute resource URI with spaces and non-ASCII characters percent-encoded")))
        (if (&& (Std.Option.is_none (.events session)) (Std.Option.is_none (.inputs session)))
          (do
            (let id_num (.next_id session))
            (let bytes (encode_simple (.encoder session) id_num "resources/read" "\"uri\":" (Std.Option.Some uri) (.encoded_meta session)))
            (let ex
              (ExchangeMeta
                .id (Std.Wire.Value.Number (Std.Int.to_string id_num))
                .method "resources/read"
                .target_name (Std.Option.Some (Std.Clone.clone uri))))
            (ClientResult.read (send_direct session ex bytes)))
          (ClientResult.read (request session "resources/read" (Std.Map (=> "uri" (Std.Wire.Value.String uri))))))))

    (fn list_prompts (types (effects 'e)) ((session (at (local) (Connection 'e))) (?cursor String))
      (returns (at (global) ClientResult.PromptPage)) (effects 'e) (errors Errors)
      (ClientResult.listing (list_page session "prompts/list" cursor) "prompts" .a Prompts.Definition))

    (fn get_prompt (types (effects 'e))
      ((session (at (local) (Connection 'e))) (~name String) (?arguments (Std.Map String String) (= (Std.Map.empty))))
      (returns (at (global) ClientResult.Prompt)) (effects 'e) (errors Errors)
      (do
        (let args
          (match (Std.Wire.to_value arguments)
            (value value)
            ((error _) (error (:mcp.client "Cannot encode prompt arguments")))))
        (ClientResult.prompt
          (request session "prompts/get"
            (Std.Map (=> "name" (Std.Wire.Value.String name)) (=> "arguments" args))))))

    (fn call_arguments (types ('a Std.Wire.Encode)) ((arguments 'a))
      (returns (at (global) Std.Wire.Value)) (effects) (errors (:mcp.client String))
      (match (Std.Wire.to_value arguments)
        ((Std.Wire.Value.Object fields) (Std.Wire.Value.Object fields))
        (_ (error (:mcp.client "Tool arguments must encode to an object")))
        ((error _) (error (:mcp.client "Cannot encode tool arguments")))))

    (fn call_params (types ('a Std.Wire.Encode)) ((name String) (arguments 'a))
      (returns (at (global) (Std.Map String Std.Wire.Value))) (effects) (errors (:mcp.client String))
      (Std.Map (=> "name" (Std.Wire.Value.String (Std.Clone.clone name))) (=> "arguments" (call_arguments arguments))))

    (fn call_tool
      (doc "Encode any record or JSON object. Tool failures are results with is_error set.")
      (types ('a Std.Wire.Encode) (effects 'e))
      ((session (at (local) (Connection 'e))) (~name String) (~arguments 'a))
      (returns (at (global) ClientResult.Call)) (effects 'e) (errors Errors)
      (if (Std.Option.is_some (.events session))
        (ClientResult.call (request session "tools/call" (call_params name arguments)))
        (do
          (let id_num (.next_id session))
          (let bytes (encode_call_tool (.encoder session) id_num name arguments (.encoded_meta session)))
          (let ex
            (ExchangeMeta
              .id (Std.Wire.Value.Number (Std.Int.to_string id_num))
              .method "tools/call"
              .target_name (Std.Option.Some (Std.Clone.clone name))
              .arguments (LazyArgs.Thunk (fn () (call_arguments arguments)))))
          (let (mut raw) (send_direct session ex bytes))
          (if (let (Std.Option.Some handler) (.inputs session))
            (if (== (Std.Wire.Value.get raw "resultType") (Std.Option.Some (Std.Wire.Value.String "input_required")))
              (do
                (let params (call_params name arguments))
                (let (mut remaining) (.max_rounds handler))
                (while (== (Std.Wire.Value.get raw "resultType") (Std.Option.Some (Std.Wire.Value.String "input_required")))
                  (if (Std.Bool.not (Inputs.eligible "tools/call"))
                    (error (:mcp.protocol "This method cannot request client input")))
                  (if (<= remaining 0) (error (:mcp.client "Exceeded input round limit")))
                  (set remaining (- remaining 1))
                  (set raw (once session "tools/call" (InputClient.retry handler params raw) (~tasks false)))))))
          (ClientResult.call raw))))))
