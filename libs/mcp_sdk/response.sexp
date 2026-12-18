(mount Std)

(add
  (module Response
    (type RpcError
      (doc "JSON-RPC 2.0 error object, preserving optional data including explicit null.")
      (record (.code Int) (.message String) (.data (Std.Option Std.Wire.Value))))

    (type RawSpan
      (doc "Zero-copy byte slice of a single-line JSON result object within a decoded response payload.")
      (record (.bytes (at (global) Std.Bytes)) (.start Int) (.end Int)))

    (type Incoming
      (variant (Success Std.Wire.Value) (Failure RpcError) Notification))

    (fn format_id ((id Std.Wire.Value)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Json.encode id)
        (text text)
        ((error _) "<invalid-id>")))

    (fn check_id ((id_opt (Std.Option Std.Wire.Value)) (expected Std.Wire.Value))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match id_opt
        (Std.Option.None (error (:mcp.protocol "Missing response id")))
        ((Std.Option.Some id)
          (if (Std.Bool.not (Protocol.valid_id id))
            (error (:mcp.protocol "Invalid response id: expected string or integer"))
            (if (!= id expected)
              (error (:mcp.protocol
                (interpolate "Mismatched response id: expected " (hole (format_id expected))
                  ", got " (hole (format_id id))))))))))

    (fn decode_error ((value (at (global) Std.Wire.Value)))
      (returns (at (global) RpcError)) (effects) (errors (:mcp.protocol String))
      (match (Std.Wire.from_open_object value .a Std.JsonRpc.ErrorObject)
        (err (RpcError .code (.code err) .message (.message err) .data (Std.Wire.Value.get value "data")))
        ((error _) (error (:mcp.protocol "Expected an error with integer code and string message")))))

    (fn decode_notification ((fields (at (global) (Std.Map String Std.Wire.Value))))
      (returns (at (global) Incoming)) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get fields "method")
        ((Std.Option.Some (Std.Wire.Value.String method))
          (if (Std.String.is_empty method)
            (error (:mcp.protocol "Expected non-empty notification method"))
            (match (Std.Map.get fields "params")
              (Std.Option.None Incoming.Notification)
              ((Std.Option.Some (Std.Wire.Value.Object _)) Incoming.Notification)
              (_ (error (:mcp.protocol "Expected JSON object in notification params"))))))
        (_ (error (:mcp.protocol "Expected string notification method")))))

    (fn envelope
      ((fields (at (global) (Std.Map String Std.Wire.Value))) (expected Std.Wire.Value))
      (returns (at (global) Incoming)) (effects) (errors (:mcp.protocol String))
      (do
        (if (!= (Std.Map.get fields "jsonrpc") (Std.Option.Some (Std.Wire.Value.String Std.JsonRpc.version)))
          (error (:mcp.protocol "Expected jsonrpc \"2.0\"")))
        (let id (Std.Map.get fields "id"))
        (let result (Std.Map.get fields "result"))
        (let err (Std.Map.get fields "error"))
        (if (Std.Map.contains fields "method")
          (do
            (if (Std.Option.is_some id)
              (error (:mcp.protocol "Unexpected JSON-RPC server request")))
            (if (|| (Std.Option.is_some result) (Std.Option.is_some err))
              (error (:mcp.protocol "Notification cannot contain result or error")))
            (decode_notification fields))
          (do
            (check_id id expected)
            (if (Std.Map.contains fields "params")
              (error (:mcp.protocol "Unexpected params in response")))
            (match (tuple result err)
              ((tuple (Std.Option.Some (Std.Wire.Value.Object value)) Std.Option.None)
                (Incoming.Success (Std.Wire.Value.Object value)))
              ((tuple Std.Option.None (Std.Option.Some failure))
                (Incoming.Failure (decode_error failure)))
              (_ (error (:mcp.protocol "Expected exactly one result object or error"))))))))

    (fn request_notification
      (doc "Shared envelope rules for log and progress messages on an ordinary request.")
      ((raw Std.Wire.Value) (method String))
      (returns (Std.Map String Std.Wire.Value)) (effects) (errors (:mcp.protocol String))
      (do
        (if (!= (Std.Wire.Value.get raw "jsonrpc") (Std.Option.Some (Std.Wire.Value.String Std.JsonRpc.version)))
          (error (:mcp.protocol "Expected JSON-RPC 2.0 notification")))
        (for (key ["id" "result" "error"])
          (if (Std.Option.is_some (Std.Wire.Value.get raw key))
            (error (:mcp.protocol (++ "Unexpected notification field " key)))))
        (if (!= (Std.Wire.Value.get raw "method") (Std.Option.Some (Std.Wire.Value.String method)))
          (error (:mcp.protocol (++ "Expected notification method " method))))
        (let params
          (match (Std.Wire.Value.get raw "params")
            ((Std.Option.Some (Std.Wire.Value.Object fields)) fields)
            (_ (error (:mcp.protocol "Expected object notification params")))))
        (match (Std.Map.get params "_meta")
          (Std.Option.None ())
          ((Std.Option.Some (Std.Wire.Value.Object meta))
            (if (Std.Map.contains meta Subscriptions.subscription_id_key)
              (error (:mcp.protocol "Request notification cannot carry a subscription ID"))))
          (_ (error (:mcp.protocol "Expected params._meta object"))))
        params))

    (fn slice_eq ((sl (at (local) Std.Bytes.Slice)) (target Std.Bytes)) (returns Bool) (effects) (errors)
      (do
        (let n (Std.Bytes.len target))
        (let (mut i) 0)
        (let (mut ok) (== (Std.Bytes.Slice.raw_len sl) n))
        (while (&& ok (< i n))
          (if (!= (Std.Byte.to_int (Std.Bytes.Slice.raw_at sl i)) (Std.Byte.to_int (Std.Bytes.raw_at target i)))
            (set ok false))
          (set i (+ i 1)))
        ok))

    (fn classify_key ((r (at (local) Std.Json.Reader))) (returns Int) (effects) (errors)
      (if (.string_escaped r)
        (match (Std.Json.Reader.string_text r)
          ("jsonrpc" 0)
          ("id" 1)
          ("result" 2)
          ("error" 3)
          ("method" 4)
          ("params" 5)
          (_ -1))
        (do
          (let sl (Std.Json.Reader.string_slice r))
          (match (- (.string_end r) (.string_start r))
            (2 (if (slice_eq sl b"id") 1 -1))
            (5 (if (slice_eq sl b"error") 3 -1))
            (6
              (if (slice_eq sl b"result") 2
                (if (slice_eq sl b"method") 4
                  (if (slice_eq sl b"params") 5 -1))))
            (7 (if (slice_eq sl b"jsonrpc") 0 -1))
            (_ -1)))))

    (fn single_line_span ((raw (at (global) Std.Bytes)) (val_start Int) (val_end Int))
      (returns (at (global) (Std.Option RawSpan))) (effects) (errors)
      (do
        (let seg
          (Std.Bytes.Slice.take
            (Std.Bytes.Slice.drop raw (~count val_start))
            (~count (- val_end val_start))))
        (if (&& (< (Std.Bytes.Slice.find_byte seg (Std.Byte.from_int 10) 0) 0)
                (< (Std.Bytes.Slice.find_byte seg (Std.Byte.from_int 13) 0) 0))
          (Std.Option.Some (RawSpan .bytes raw .start val_start .end val_end))
          Std.Option.None)))

    (fn parse_root_with_span ((raw (at (global) Std.Bytes)))
      (returns (at (global) (tuple (Std.Map String Std.Wire.Value) (Std.Option RawSpan))))
      (effects) (errors (:mcp.protocol String) (:wire.decode (Std.Wire.DecodeError (at_least))))
      (do
        (let r (Std.Json.Reader.of_bytes raw))
        (let code (Std.Json.Reader.next_byte r))
        (if (== code 123)
          (do
            (Std.Json.Reader.enter_frame r false)
            (let (mut fields) (type (at (global) (Std.Map String Std.Wire.Value))) (Std.Map.empty))
            (let (mut span) (type (at (global) (Std.Option RawSpan))) Std.Option.None)
            (if (== (Std.Json.Reader.next_byte r) 125)
              (do
                (set (.offset r) (+ (.offset r) 1))
                (Std.Json.Reader.leave_frame r))
              (do
                (let (mut more) true)
                (while more
                  (let _ (Std.Json.Reader.scan_key r))
                  (let key (Std.Json.Reader.string_text r))
                  (if (Std.Map.contains fields key)
                    (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                  (let _ (Std.Json.Reader.next_byte r))
                  (let val_start (.offset r))
                  (let val (Std.Json.Reader.parse_value r))
                  (let val_end (.offset r))
                  (if (&& (== key "result") (matches val (Std.Wire.Value.Object _)))
                    (set span (single_line_span raw val_start val_end)))
                  (set fields (Std.Map.put fields (~key key) (~value val)))
                  (let sep (Std.Json.Reader.next_byte r))
                  (if (== sep 44)
                    (set (.offset r) (+ (.offset r) 1))
                    (if (== sep 125)
                      (do
                        (set (.offset r) (+ (.offset r) 1))
                        (Std.Json.Reader.leave_frame r)
                        (set more false))
                      (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))))))
            (Std.Json.Reader.finish r)
            (tuple fields span))
          (do
            (let val (Std.Json.Reader.parse_value r))
            (Std.Json.Reader.finish r)
            (match val
              ((Std.Wire.Value.Array _)
                (error (:mcp.protocol "JSON-RPC batches are not supported; expected a single object")))
              (_ (error (:mcp.protocol "Expected a single JSON-RPC object"))))))))

    (fn fields_with_span ((raw (at (global) Std.Bytes)))
      (returns (at (global) (tuple (Std.Map String Std.Wire.Value) (Std.Option RawSpan))))
      (effects) (errors (:mcp.protocol String))
      (match (parse_root_with_span raw)
        (parsed parsed)
        ((error (:wire.decode _)) (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))))

    (fn fields ((raw Std.Bytes))
      (returns (at (global) (Std.Map String Std.Wire.Value))) (effects) (errors (:mcp.protocol String))
      (match (Std.Json.parse_bytes raw)
        ((error _) (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
        ((Std.Wire.Value.Object obj) obj)
        ((Std.Wire.Value.Array _)
          (error (:mcp.protocol "JSON-RPC batches are not supported; expected a single object")))
        (_ (error (:mcp.protocol "Expected a single JSON-RPC object")))))

    (fn parse_decode_with_span ((raw (at (global) Std.Bytes)) (expected Std.Wire.Value))
      (returns (at (global) (tuple Incoming (Std.Option RawSpan))))
      (effects) (errors (:mcp.protocol String) (:wire.decode (Std.Wire.DecodeError (at_least))))
      (do
        (let r (Std.Json.Reader.of_bytes raw))
        (let code (Std.Json.Reader.next_byte r))
        (if (== code 123)
          (do
            (Std.Json.Reader.enter_frame r false)
            (let (mut seen_jsonrpc) false)
            (let (mut jsonrpc_ok) false)
            (let (mut seen_id) false)
            (let (mut id_opt) (type (at (global) (Std.Option Std.Wire.Value))) Std.Option.None)
            (let (mut seen_result) false)
            (let (mut result_opt) (type (at (global) (Std.Option Std.Wire.Value))) Std.Option.None)
            (let (mut span) (type (at (global) (Std.Option RawSpan))) Std.Option.None)
            (let (mut seen_error) false)
            (let (mut err_opt) (type (at (global) (Std.Option Std.Wire.Value))) Std.Option.None)
            (let (mut seen_method) false)
            (let (mut method_opt) (type (at (global) (Std.Option Std.Wire.Value))) Std.Option.None)
            (let (mut seen_params) false)
            (let (mut params_opt) (type (at (global) (Std.Option Std.Wire.Value))) Std.Option.None)
            (let (mut extras) (type (at (global) (Std.Option (Std.Set String)))) Std.Option.None)
            (if (== (Std.Json.Reader.next_byte r) 125)
              (do
                (set (.offset r) (+ (.offset r) 1))
                (Std.Json.Reader.leave_frame r))
              (do
                (let (mut more) true)
                (while more
                  (let _ (Std.Json.Reader.scan_key r))
                  (let kind (classify_key r))
                  (match kind
                    (0
                      (do
                        (if seen_jsonrpc (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                        (set seen_jsonrpc true)
                        (if (== (Std.Json.Reader.next_byte r) 34)
                          (do
                            (let _ (Std.Json.Reader.scan_string_open r))
                            (set jsonrpc_ok
                              (if (.string_escaped r)
                                (== (Std.Json.Reader.string_text r) Std.JsonRpc.version)
                                (slice_eq (Std.Json.Reader.string_slice r) b"2.0"))))
                          (do (let _ (Std.Json.Reader.parse_value r)) ()))))
                    (1
                      (do
                        (if seen_id (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                        (set seen_id true)
                        (set id_opt (Std.Option.Some (Std.Json.Reader.parse_value r)))))
                    (2
                      (do
                        (if seen_result (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                        (set seen_result true)
                        (let _ (Std.Json.Reader.next_byte r))
                        (let val_start (.offset r))
                        (let val (Std.Json.Reader.parse_value r))
                        (let val_end (.offset r))
                        (if (matches val (Std.Wire.Value.Object _))
                          (set span (single_line_span raw val_start val_end)))
                        (set result_opt (Std.Option.Some val))))
                    (3
                      (do
                        (if seen_error (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                        (set seen_error true)
                        (set err_opt (Std.Option.Some (Std.Json.Reader.parse_value r)))))
                    (4
                      (do
                        (if seen_method (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                        (set seen_method true)
                        (set method_opt (Std.Option.Some (Std.Json.Reader.parse_value r)))))
                    (5
                      (do
                        (if seen_params (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                        (set seen_params true)
                        (set params_opt (Std.Option.Some (Std.Json.Reader.parse_value r)))))
                    (_
                      (do
                        (let key (Std.Json.Reader.string_text r))
                        (let seen_set (Std.Option.with_default extras (~default (Std.Set.empty))))
                        (if (Std.Set.contains seen_set key)
                          (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))
                        (set extras (Std.Option.Some (Std.Set.add seen_set key)))
                        (let _ (Std.Json.Reader.parse_value r))
                        ())))
                  (let sep (Std.Json.Reader.next_byte r))
                  (if (== sep 44)
                    (set (.offset r) (+ (.offset r) 1))
                    (if (== sep 125)
                      (do
                        (set (.offset r) (+ (.offset r) 1))
                        (Std.Json.Reader.leave_frame r)
                        (set more false))
                      (error (:mcp.protocol "Invalid UTF-8 or JSON payload")))))))
            (Std.Json.Reader.finish r)
            (if (Std.Bool.not jsonrpc_ok)
              (error (:mcp.protocol "Expected jsonrpc \"2.0\"")))
            (if seen_method
              (do
                (if seen_id (error (:mcp.protocol "Unexpected JSON-RPC server request")))
                (if (|| seen_result seen_error)
                  (error (:mcp.protocol "Notification cannot contain result or error")))
                (match method_opt
                  ((Std.Option.Some (Std.Wire.Value.String method))
                    (if (Std.String.is_empty method)
                      (error (:mcp.protocol "Expected non-empty notification method"))
                      (match params_opt
                        (Std.Option.None (tuple Incoming.Notification Std.Option.None))
                        ((Std.Option.Some (Std.Wire.Value.Object _)) (tuple Incoming.Notification Std.Option.None))
                        (_ (error (:mcp.protocol "Expected JSON object in notification params"))))))
                  (_ (error (:mcp.protocol "Expected string notification method")))))
              (do
                (check_id id_opt expected)
                (if seen_params (error (:mcp.protocol "Unexpected params in response")))
                (match (tuple result_opt err_opt)
                  ((tuple (Std.Option.Some (Std.Wire.Value.Object value)) Std.Option.None)
                    (tuple (Incoming.Success (Std.Wire.Value.Object value)) span))
                  ((tuple Std.Option.None (Std.Option.Some failure))
                    (tuple (Incoming.Failure (decode_error failure)) Std.Option.None))
                  (_ (error (:mcp.protocol "Expected exactly one result object or error")))))))
          (do
            (let val (Std.Json.Reader.parse_value r))
            (Std.Json.Reader.finish r)
            (match val
              ((Std.Wire.Value.Array _)
                (error (:mcp.protocol "JSON-RPC batches are not supported; expected a single object")))
              (_ (error (:mcp.protocol "Expected a single JSON-RPC object"))))))))

    (fn decode_with_span
      (doc "Decode one JSON-RPC 2.0 response or notification and return any single-line raw result span.")
      ((raw (at (global) Std.Bytes)) (expected Std.Wire.Value))
      (returns (at (global) (tuple Incoming (Std.Option RawSpan)))) (effects) (errors (:mcp.protocol String))
      (if (Std.Bool.not (Protocol.valid_id expected))
        (error (:mcp.protocol "Expected request id must be a string or integer"))
        (match (parse_decode_with_span raw expected)
          (decoded decoded)
          ((error (:wire.decode _)) (error (:mcp.protocol "Invalid UTF-8 or JSON payload"))))))

    (fn decode
      (doc "Decode one JSON-RPC 2.0 response or notification for an expected request ID.")
      ((raw Std.Bytes) (expected Std.Wire.Value))
      (returns (at (global) Incoming)) (effects) (errors (:mcp.protocol String))
      (if (Std.Bool.not (Protocol.valid_id expected))
        (error (:mcp.protocol "Expected request id must be a string or integer"))
        (envelope (fields raw) expected)))))
