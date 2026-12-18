(add
  (module ResponseTests
    (fn rejected ((raw Std.Bytes) (expected Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (match (Response.decode raw expected)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (test "success responses correlate exact IDs and preserve result objects"
      (let payload "{\"resultType\":\"complete\",\"tools\":[],\"_meta\":{\"x\":1}}")
      (for (id ["0" "-42" "9007199254740993" "\"\"" "\"1\"" "\"req-🚀\""])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole id) ",\"result\":" (hole payload) "}"))
        (#expect
          (== (Response.decode (Std.String.to_bytes raw) (Std.Json.parse id))
            (Response.Incoming.Success (Std.Json.parse payload)))))
      (#expect
        (== (Response.decode b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" (Std.Wire.Value.Number "1"))
          (Response.Incoming.Success (Std.Json.parse "{}")))))

    (test "error responses preserve code, message, and optional data including explicit null"
      (let id (Std.Wire.Value.Number "7"))
      (#expect
        (== (Response.decode b"{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"Not found\"}}" id)
          (Response.Incoming.Failure
            (Response.RpcError .code -32601 .message "Not found" .data Std.Option.None))))
      (#expect
        (== (Response.decode b"{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"\",\"data\":null}}" id)
          (Response.Incoming.Failure
            (Response.RpcError .code -32602 .message "" .data (Std.Option.Some Std.Wire.Value.Null)))))
      (#expect
        (== (Response.decode
              b"{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"error\":{\"code\":-32022,\"message\":\"Unsupported\",\"data\":{\"supported\":[\"2026-07-28\"]}}}"
              (Std.Wire.Value.String "req-1"))
          (Response.Incoming.Failure
            (Response.RpcError
              .code -32022
              .message "Unsupported"
              .data (Std.Option.Some (Std.Json.parse "{\"supported\":[\"2026-07-28\"]}"))))))
      (for (code ["0" "9223372036854775807" "-9223372036854775807"])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":" (hole code) ",\"message\":\"edge\"}}"))
        (#expect
          (match (Response.decode (Std.String.to_bytes raw) id)
            ((Response.Incoming.Failure err) (== (Std.Int.to_string (.code err)) code))
            (_ false)))))

    (test "valid notifications are decoded separately including progress and unknown methods"
      (let expected (Std.Wire.Value.Number "1"))
      (for (raw [b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":2}}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"custom/event\",\"params\":{}}"])
        (#expect (== (Response.decode raw expected) Response.Incoming.Notification))))

    (test "ID correlation distinguishes integers from strings and rejects missing or invalid IDs"
      (#expect
        (match (Response.decode b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" (Std.Wire.Value.String "1"))
          ((error (:mcp.protocol msg)) (== msg "Mismatched response id: expected \"1\", got 1"))
          (_ false)))
      (#expect
        (match (Response.decode b"{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{}}" (Std.Wire.Value.Number "1"))
          ((error (:mcp.protocol msg)) (== msg "Mismatched response id: expected 1, got \"1\""))
          (_ false)))
      (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"id\":-0,\"result\":{}}" (Std.Wire.Value.Number "0")))
      (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}" (Std.Wire.Value.Number "1")))
      (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32600,\"message\":\"bad\"}}"
        (Std.Wire.Value.Number "1")))
      (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"result\":{}}" (Std.Wire.Value.Number "1")))
      (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32700,\"message\":\"parse\"}}"
        (Std.Wire.Value.Number "1")))
      (for (id ["null" "true" "1.5" "1.0" "1e2" "[]" "{}"])
        (let ok_raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole id) ",\"result\":{}}"))
        (let err_raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole id) ",\"error\":{\"code\":-32600,\"message\":\"bad\"}}"))
        (#expect (rejected (Std.String.to_bytes ok_raw) (Std.Wire.Value.Number "1")))
        (#expect (rejected (Std.String.to_bytes err_raw) (Std.Wire.Value.Number "1"))))
      (for (bad_expected [Std.Wire.Value.Null (Std.Wire.Value.Bool true)
                          (Std.Wire.Value.Number "1.5") (Std.Wire.Value.Number "1.0")
                          (Std.Wire.Value.Number "1e2") (Std.Wire.Value.Number "01")])
        (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" bad_expected))
        (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}" bad_expected))))

    (test "invalid UTF-8, invalid JSON, duplicate keys, scalars, and batches are rejected"
      (let expected (Std.Wire.Value.Number "1"))
      (let bad_utf8 (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push_byte bad_utf8 (Std.Byte.from_int 255))
      (#expect (rejected (Std.Bytes.Buf.take bad_utf8) expected))
      (let bad_str (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push bad_str b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"k\":\"")
      (Std.Bytes.Buf.push_byte bad_str (Std.Byte.from_int 255))
      (Std.Bytes.Buf.push bad_str b"\"}}")
      (#expect (rejected (Std.Bytes.Buf.take bad_str) expected))
      (for (raw [b"" b"   " b"{bad" b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}} trailing"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":1,\"result\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1,\"code\":-2,\"message\":\"dup\"}}"
                 b"[]" b"[{}]" b"[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}]"
                 b"null" b"true" b"42" b"\"hello\""])
        (#expect (rejected raw expected))))

    (test "server requests, bad versions, malformed notifications, and ambiguous envelopes are rejected"
      (let expected (Std.Wire.Value.Number "1"))
      (for (raw [b"{\"id\":1,\"result\":{}}"
                 b"{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}"
                 b"{\"jsonrpc\":2.0,\"id\":1,\"result\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sampling/createMessage\",\"params\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":\"s1\",\"method\":\"ping\"}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"notifications/progress\",\"params\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"\"}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":123}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":null}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":[]}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":\"bad\"}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{\"code\":-32600,\"message\":\"both\"}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":null}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null,\"error\":{\"code\":-32600,\"message\":\"both\"}}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\",\"result\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\",\"error\":{\"code\":-1,\"message\":\"x\"}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"result\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"params\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1,\"message\":\"x\"},\"params\":{}}"
                 b"{}"
                 b"{\"jsonrpc\":\"2.0\"}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"params\":{}}"])
        (#expect (rejected raw expected))))

    (test "non-object MCP results and malformed errors are rejected"
      (let expected (Std.Wire.Value.Number "1"))
      (for (result ["null" "true" "42" "\"ok\"" "[]"])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":" (hole result) "}"))
        (#expect (rejected (Std.String.to_bytes raw) expected)))
      (for (err ["null" "true" "42" "\"boom\"" "[]"
                 "{}"
                 "{\"code\":-32600}"
                 "{\"message\":\"missing code\"}"
                 "{\"code\":\"-32600\",\"message\":\"str code\"}"
                 "{\"code\":null,\"message\":\"null code\"}"
                 "{\"code\":true,\"message\":\"bool code\"}"
                 "{\"code\":1.5,\"message\":\"float code\"}"
                 "{\"code\":1.0,\"message\":\"dot zero code\"}"
                 "{\"code\":1e2,\"message\":\"exp code\"}"
                 "{\"code\":9223372036854775808,\"message\":\"overflow\"}"
                 "{\"code\":-9223372036854775808,\"message\":\"min overflow\"}"
                 "{\"code\":999999999999999999999999,\"message\":\"huge\"}"
                 "{\"code\":-32600,\"message\":null}"
                 "{\"code\":-32600,\"message\":123}"
                 "{\"code\":-32600,\"message\":[]}"
                 "{\"code\":-32600,\"message\":{}}"])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":" (hole err) "}"))
        (#expect (rejected (Std.String.to_bytes raw) expected))))

    (test "decode_with_span captures single-line result spans and falls back on multi-line results or non-successes"
      (let id (Std.Wire.Value.Number "1"))
      ; Single-line result inside outer pretty-printed envelope captures exact single-line slice.
      (let raw b"{\n  \"jsonrpc\": \"2.0\",\n  \"id\": 1,\n  \"result\": {\"text\":\"a\\nb\",\"n\":1}\n}")
      (let (tuple incoming span_opt) (Response.decode_with_span raw id))
      (#expect (== incoming (Response.Incoming.Success (Std.Json.parse "{\"text\":\"a\\nb\",\"n\":1}"))))
      (#expect
        (match span_opt
          ((Std.Option.Some span)
            (==
              (Std.Bytes.to_utf8
                (Std.Clone.clone
                  (Std.Bytes.Slice.take
                    (Std.Bytes.Slice.drop (.bytes span) (~count (.start span)))
                    (~count (- (.end span) (.start span))))))
              (Std.Option.Some "{\"text\":\"a\\nb\",\"n\":1}")))
          (Std.Option.None false)))
      ; Multi-line result with LF or CR returns None span while decoding identically.
      (let cr_buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push cr_buf b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{")
      (Std.Bytes.Buf.push_byte cr_buf (Std.Byte.from_int 13))
      (Std.Bytes.Buf.push cr_buf b"\"ok\":true}}")
      (for (pretty [b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\n  \"ok\":true\n}}"
                    (Std.Bytes.Buf.take cr_buf)])
        (let (tuple res sp) (Response.decode_with_span pretty id))
        (#expect (== res (Response.Incoming.Success (Std.Json.parse "{\"ok\":true}"))))
        (#expect (Std.Option.is_none sp)))
      ; Failures and notifications return None span.
      (let (tuple err_in err_sp)
        (Response.decode_with_span b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"nope\"}}" id))
      (#expect (matches err_in (Response.Incoming.Failure _)))
      (#expect (Std.Option.is_none err_sp))
      (let (tuple notif_in notif_sp)
        (Response.decode_with_span b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}" id))
      (#expect (== notif_in Response.Incoming.Notification))
      (#expect (Std.Option.is_none notif_sp))
      ; fields_with_span enforces identical duplicate-key, batch, UTF-8, and trailing-garbage rejection.
      (let bad_utf8 (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push_byte bad_utf8 (Std.Byte.from_int 255))
      (for (bad [(Std.Bytes.Buf.take bad_utf8)
                 b"" b"   " b"{bad" b"{\"a\":1,}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}} trailing"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":1,\"result\":{}}"
                 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"a\":1,\"a\":2}}"
                 b"[]" b"[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}]"
                 b"null" b"42" b"\"hello\""])
        (#expect
          (match (Response.fields_with_span bad)
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (type DecodeOutcome (variant (Ok Response.Incoming) Err))

    (fn span_matches_result ((span Response.RawSpan) (expected Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (do
        (let total (Std.Bytes.len (.bytes span)))
        (if (|| (< (.start span) 0) (|| (> (.start span) (.end span)) (> (.end span) total)))
          false
          (do
            (let slice
              (Std.Clone.clone
                (Std.Bytes.Slice.take
                  (Std.Bytes.Slice.drop (.bytes span) (~count (.start span)))
                  (~count (- (.end span) (.start span))))))
            (let slen (Std.Bytes.len slice))
            (let (mut has_nl) false)
            (let (mut i) 0)
            (while (&& (Std.Bool.not has_nl) (< i slen))
              (let b (Std.Byte.to_int (Std.Bytes.at slice i)))
              (if (|| (== b 10) (== b 13)) (set has_nl true))
              (set i (+ i 1)))
            (if has_nl
              false
              (match (Std.Json.parse_bytes slice)
                (parsed (== parsed expected))
                ((error _) false)))))))

    (fn check_differential ((raw Std.Bytes) (id Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (do
        (let direct
          (match (Response.decode raw id)
            (incoming (DecodeOutcome.Ok incoming))
            ((error (:mcp.protocol _)) DecodeOutcome.Err)))
        (let (tuple with_span span_opt)
          (match (Response.decode_with_span raw id)
            ((tuple incoming span) (tuple (DecodeOutcome.Ok incoming) span))
            ((error (:mcp.protocol _)) (tuple DecodeOutcome.Err Std.Option.None))))
        (if (!= direct with_span)
          false
          (match span_opt
            (Std.Option.None true)
            ((Std.Option.Some span)
              (match direct
                ((DecodeOutcome.Ok (Response.Incoming.Success res)) (span_matches_result span res))
                (_ false)))))))

    (test "differential invariant: decode equals fst(decode_with_span) and every Some span parses to result"
      (let id1 (Std.Wire.Value.Number "1"))
      (let bad_utf8 (Std.Bytes.from_array [(Std.Byte.from_int 255)]))
      (let bad_str (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push bad_str b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"k\":\"")
      (Std.Bytes.Buf.push_byte bad_str (Std.Byte.from_int 255))
      (Std.Bytes.Buf.push bad_str b"\"}}")
      (let cr_result (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push cr_result b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{")
      (Std.Bytes.Buf.push_byte cr_result (Std.Byte.from_int 13))
      (Std.Bytes.Buf.push cr_result b"\"ok\":true}}")
      (let corpus [
        ; Valid successes (single-line, pretty outer, multi-line result, reordered keys, escapes, Unicode)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" id1)
        (tuple (Std.String.to_bytes "{\"result\":{\"text\":\"a\\nb\",\"arr\":[1,true,null,{\"nested\":\"🚀\"}]},\"id\":1,\"jsonrpc\":\"2.0\"}") id1)
        (tuple b"{\n  \"jsonrpc\": \"2.0\",\n  \"id\": 1,\n  \"result\": {\"text\":\"a\\nb\",\"n\":1}\n}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\n  \"ok\":true\n}}" id1)
        (tuple (Std.Bytes.Buf.take cr_result) id1)
        (tuple (Std.String.to_bytes "{\"jsonrpc\":\"2.0\",\"id\":\"req-🚀\",\"result\":{\"s\":\"café\",\"q\":\"\\\"\\\\\"}}")
          (Std.Wire.Value.String "req-🚀"))
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":9007199254740993,\"result\":{\"tools\":[]}}"
          (Std.Wire.Value.Number "9007199254740993"))
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":-42,\"result\":{\"x\":0}}" (Std.Wire.Value.Number "-42"))
        ; Valid errors
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Not found\"}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"\",\"data\":null}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":\"e\",\"error\":{\"code\":9223372036854775807,\"message\":\"m\",\"data\":{\"k\":1}}}"
          (Std.Wire.Value.String "e"))
        ; Valid notifications
        (tuple b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}" id1)
        ; Invalid inputs: encoding, JSON syntax, duplicates, types, envelopes, IDs, results, errors
        (tuple bad_utf8 id1)
        (tuple (Std.Bytes.Buf.take bad_str) id1)
        (tuple b"" id1)
        (tuple b"   " id1)
        (tuple b"{bad" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}} trailing" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":1,\"result\":{}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"a\":1,\"a\":2}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1,\"code\":-2,\"message\":\"dup\"}}" id1)
        (tuple b"[]" id1)
        (tuple b"[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}]" id1)
        (tuple b"null" id1)
        (tuple b"42" id1)
        (tuple b"{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" (Std.Wire.Value.String "1"))
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":-0,\"result\":{}}" (Std.Wire.Value.Number "0"))
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" (Std.Wire.Value.Number "1.0"))
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{\"code\":-1,\"message\":\"both\"}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"params\":{}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":1.5,\"message\":\"bad\"}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":9223372036854775808,\"message\":\"ovf\"}}" id1)
        (tuple b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":[]}" id1)
      ])
      (for (pair corpus)
        (let (tuple raw id) pair)
        (#expect (check_differential raw id))))))
