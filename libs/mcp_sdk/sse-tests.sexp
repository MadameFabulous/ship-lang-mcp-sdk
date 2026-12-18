(add
  (module SseTests
    (fn expect_err ((dec (at (global) Sse.Decoder)) (chunk Std.Bytes))
      (returns Bool) (effects) (errors)
      (match (Sse.feed dec chunk)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn feed_bytes_one_by_one
      ((dec (at (global) Sse.Decoder)) (raw Std.Bytes))
      (returns (at (global) (Std.Option Response.Incoming)))
      (effects) (errors (:mcp.protocol String))
      (do
        (let n (Std.Bytes.len raw))
        (let (mut i) 0)
        (let (mut out) (type (at (global) (Std.Option Response.Incoming))) Std.Option.None)
        (while (&& (Std.Option.is_none out) (< i n))
          (let b (Std.Bytes.Buf.new))
          (Std.Bytes.Buf.push_byte b (Std.Bytes.at raw i))
          (set out (Sse.feed dec (Std.Bytes.Buf.take b)))
          (set i (+ i 1)))
        out))

    (test "decodes success and error responses immediately even if stream stays open"
      (let id (Std.Wire.Value.Number "1"))
      (let dec (Sse.decoder id (~max_bytes 4096)))
      (#expect (== (Sse.feed dec b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n")
        Std.Option.None))
      (#expect
        (== (Sse.feed dec b"\ndata: trailing-not-even-json\n\n")
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{\"ok\":true}")))))

      (let dec2 (Sse.decoder (Std.Wire.Value.String "req-2") (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec2
              b"data: {\"jsonrpc\":\"2.0\",\"id\":\"req-2\",\"error\":{\"code\":-32601,\"message\":\"No tool\",\"data\":null}}\n\n")
          (Std.Option.Some
            (Response.Incoming.Failure
              (Response.RpcError .code -32601 .message "No tool" .data (Std.Option.Some Std.Wire.Value.Null)))))))

    (test "skips notifications across and within chunks before final response"
      (let id (Std.Wire.Value.Number "9"))
      (let dec (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec
              b"data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}\n\n")
          Std.Option.None))
      (#expect
        (== (Sse.feed dec
              b"data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"done\":true}}\n\n")
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{\"done\":true}"))))))

    (test "handles LF, CRLF, CR, mixed, and chunk-split line endings"
      (let id (Std.Wire.Value.Number "1"))
      (let expected (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{\"v\":1}"))))

      (let dec_crlf (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_crlf
              (Std.String.to_bytes "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"v\":1}}\u{d}\n\u{d}\n"))
          expected))

      (let dec_cr (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_cr
              (Std.String.to_bytes "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"v\":1}}\u{d}\u{d}"))
          expected))

      ; Split CRLF across chunks must NOT act as two line breaks.
      (let dec_split (Sse.decoder id (~max_bytes 4096)))
      (#expect (== (Sse.feed dec_split (Std.String.to_bytes "data: {\"jsonrpc\":\"2.0\",\u{d}")) Std.Option.None))
      (#expect (== (Sse.feed dec_split b"") Std.Option.None))
      (#expect (== (Sse.feed dec_split (Std.String.to_bytes "\ndata: \"id\":1,\"result\":{\"v\":1}}\u{d}")) Std.Option.None))
      (#expect (== (Sse.feed dec_split b"\n") Std.Option.None))
      (#expect (== (Sse.feed dec_split x"0d") expected))

      ; Split CR+CR across chunks dispatches on second CR.
      (let dec_crcr (Sse.decoder id (~max_bytes 4096)))
      (#expect (== (Sse.feed dec_crcr
        (Std.String.to_bytes "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"v\":1}}\u{d}"))
        Std.Option.None))
      (#expect (== (Sse.feed dec_crcr x"0d") expected))

      ; Mixed line endings fed byte-by-byte with preceding notification.
      (let dec_mixed (Sse.decoder id (~max_bytes 4096)))
      (let mixed
        (Std.String.to_bytes
          "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\u{d}\n\u{d}data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"v\":1}}\u{d}\n\n"))
      (#expect (== (feed_bytes_one_by_one dec_mixed mixed) expected)))

    (test "strips one leading UTF-8 BOM including across chunk splits"
      (let id (Std.Wire.Value.Number "1"))
      (let expected (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{}"))))

      ; Complete BOM in first chunk.
      (let b1 (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push b1 x"efbbbf")
      (Std.Bytes.Buf.push b1 b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
      (#expect (== (Sse.feed (Sse.decoder id (~max_bytes 4096)) (Std.Bytes.Buf.take b1)) expected))

      ; BOM split 1 byte per chunk with an empty chunk beforehand.
      (let dec_split (Sse.decoder id (~max_bytes 4096)))
      (#expect (== (Sse.feed dec_split b"") Std.Option.None))
      (#expect (== (Sse.feed dec_split x"ef") Std.Option.None))
      (#expect (== (Sse.feed dec_split x"bb") Std.Option.None))
      (#expect (== (Sse.feed dec_split x"bf") Std.Option.None))
      (#expect
        (== (Sse.feed dec_split b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
          expected))

      ; Double BOM: only the first BOM is stripped; second BOM makes line 1 an unknown field.
      (let dec_double (Sse.decoder id (~max_bytes 4096)))
      (let b2 (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push b2 x"efbbbfefbbbf")
      (Std.Bytes.Buf.push b2 b"data: ignored-because-of-second-bom\n\n")
      (Std.Bytes.Buf.push b2 b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
      (#expect (== (Sse.feed dec_double (Std.Bytes.Buf.take b2)) expected))

      ; Partial BOM mismatch (0xEF then non-0xBB, and 0xEF 0xBB then non-0xBF) preserves bytes.
      (let dec_nonbom1 (Sse.decoder id (~max_bytes 4096)))
      (#expect (== (Sse.feed dec_nonbom1 x"ef") Std.Option.None))
      (#expect (== (Sse.feed dec_nonbom1 x"bc810a") Std.Option.None))
      (#expect
        (== (Sse.feed dec_nonbom1 b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
          expected))

      (let dec_nonbom2 (Sse.decoder id (~max_bytes 4096)))
      (#expect (== (Sse.feed dec_nonbom2 x"efbb") Std.Option.None))
      (#expect
        (== (Sse.feed dec_nonbom2 b"\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
          expected))

      ; BOM inside a data value (not at stream start) is NOT stripped and fails JSON parsing.
      (let b3 (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push b3 b"data: ")
      (Std.Bytes.Buf.push b3 x"efbbbf")
      (Std.Bytes.Buf.push b3 b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096)) (Std.Bytes.Buf.take b3))))

    (test "handles split multi-byte UTF-8 across chunks and rejects invalid UTF-8 in data"
      (let id (Std.Wire.Value.String "req-🚀"))
      (let msg
        (Std.String.to_bytes
          "data: {\"jsonrpc\":\"2.0\",\"id\":\"req-🚀\",\"result\":{\"text\":\"Hello, 世界 🚀\"}}\n\n"))
      (let dec (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (feed_bytes_one_by_one dec msg)
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{\"text\":\"Hello, 世界 🚀\"}")))))

      ; Invalid UTF-8 bytes split across chunks inside data must fail via Response.decode.
      (let dec_bad (Sse.decoder (Std.Wire.Value.Number "1") (~max_bytes 4096)))
      (#expect (== (Sse.feed dec_bad b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"k\":\"") Std.Option.None))
      (#expect (== (Sse.feed dec_bad x"f09f") Std.Option.None))
      (#expect (expect_err dec_bad b"\"}}\n\n")))

    (test "joins multiple data fields with LF and follows SSE field value spacing rules"
      (let id (Std.Wire.Value.Number "1"))
      (let dec (Sse.decoder id (~max_bytes 4096)))
      (let multi
        (Std.String.to_bytes
          (interpolate
            "data: {\n"
            "data:  \"jsonrpc\":\"2.0\",\n"
            "data:\t\"id\":1,\n"
            "data\n"
            "data:\n"
            "data: \"result\":{\"a\":1}\n"
            "data:}\n\n")))
      (#expect
        (== (Sse.feed dec multi)
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{\"a\":1}")))))

      ; Verify LF is genuinely inserted between data lines: splitting inside a JSON string fails JSON parsing.
      (let dec_str_nl (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (expect_err dec_str_nl
          b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"s\":\"line1\ndata: line2\"}}\n\n"))

      ; Field names are exact, case-sensitive "data", and space after ':' is optional.
      (let dec_nospace (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_nospace b"data:{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{}")))))
      (let dec_case (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_case
              b"DATA: invalid\nData: invalid\ndata : invalid\n data: invalid\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{}"))))))

    (test "ignores comments, empty keepalive events, and id/retry/event/unknown fields"
      (let id (Std.Wire.Value.Number "3"))
      (let dec (Sse.decoder id (~max_bytes 4096)))
      (let buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push buf (Std.String.to_bytes ":\u{d}\n"))
      (Std.Bytes.Buf.push buf b": keepalive comment\n\n")
      (Std.Bytes.Buf.push buf (Std.String.to_bytes "\n\u{d}\n\u{d}"))
      (Std.Bytes.Buf.push buf b"id: 1\nretry: not-an-int\nevent: custom\nunknown: value\ncolonless\n\n")
      (Std.Bytes.Buf.push buf b"id: priming-1\ndata:\n\n")
      (Std.Bytes.Buf.push buf b"data: \n\n")
      (Std.Bytes.Buf.push buf b"data\n\n")
      (#expect (== (Sse.feed dec (Std.Bytes.Buf.take buf)) Std.Option.None))

      ; Comments and id/retry/event fields (including NUL in id) interleaved with valid data lines.
      (let ev (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push ev b"event: message\n")
      (Std.Bytes.Buf.push ev b"id: a")
      (Std.Bytes.Buf.push_byte ev (Std.Byte.from_int 0))
      (Std.Bytes.Buf.push ev b"b\n")
      (Std.Bytes.Buf.push ev b"retry: -999\n")
      (Std.Bytes.Buf.push ev b"data: {\"jsonrpc\":\"2.0\",\n")
      (Std.Bytes.Buf.push ev b": mid-event comment\n")
      (Std.Bytes.Buf.push ev b"data: \"id\":3,\"result\":{\"ok\":1}}\n\n")
      (#expect
        (== (Sse.feed dec (Std.Bytes.Buf.take ev))
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{\"ok\":1}")))))

      ; Non-empty whitespace-only data is NOT an empty keepalive and must fail JSON decoding.
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096)) b"data:  \n\n"))
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096)) b"data:\ndata:\n\n")))

    (test "enforces strict Response.decode checks on IDs, requests, and malformed payloads"
      (let id (Std.Wire.Value.Number "1"))
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096))
        b"data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n"))
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096))
        b"data: {\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{}}\n\n"))
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096))
        b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sampling/createMessage\",\"params\":{}}\n\n"))
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096))
        b"data: [{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}]\n\n"))
      (#expect (expect_err (Sse.decoder id (~max_bytes 4096))
        b"data: {not-json\n\n"))
      (#expect (expect_err (Sse.decoder Std.Wire.Value.Null (~max_bytes 4096)) b"")))

    (test "bounds bytes accumulated per event without falsely failing across comments or notifications"
      (let id (Std.Wire.Value.Number "1"))
      (#expect (expect_err (Sse.decoder id (~max_bytes 0)) b""))
      (#expect (expect_err (Sse.decoder id (~max_bytes -5)) b""))

      ; Unterminated single line fails immediately when exceeding max_bytes.
      (let dec_line (Sse.decoder id (~max_bytes 16)))
      (#expect (== (Sse.feed dec_line b"data: 1234567890") Std.Option.None))
      (#expect (expect_err dec_line b"x"))

      ; Huge comment line fails immediately when exceeding max_bytes.
      (let dec_comment (Sse.decoder id (~max_bytes 10)))
      (#expect (expect_err dec_comment b": 1234567890"))

      ; Multi-line data event fails before blank line when accumulated bytes exceed max_bytes.
      (let dec_multi (Sse.decoder id (~max_bytes 20)))
      (#expect (== (Sse.feed dec_multi b"data: 12345678\n") Std.Option.None))
      (#expect (expect_err dec_multi b"data: 12345678\n"))

      ; Exact max_bytes boundary: exact line fit succeeds, 1 byte smaller fails.
      (let exact_line b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
      (let line_bytes (- (Std.Bytes.len exact_line) 2))
      (#expect
        (== (Sse.feed (Sse.decoder id (~max_bytes line_bytes)) exact_line)
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{}")))))
      (#expect (expect_err (Sse.decoder id (~max_bytes (- line_bytes 1))) exact_line))

      ; Partial BOM mismatch flush respects max_bytes.
      (let dec_bom_limit (Sse.decoder id (~max_bytes 1)))
      (#expect (== (Sse.feed dec_bom_limit x"efbb") Std.Option.None))
      (#expect (expect_err dec_bom_limit b"\n"))

      ; Many short comments and notifications whose combined size exceeds max_bytes still succeed.
      (let dec_many (Sse.decoder id (~max_bytes 80)))
      (let (mut k) 0)
      (while (< k 50)
        (#expect (== (Sse.feed dec_many (Std.String.to_bytes ": keepalive\u{d}\n")) Std.Option.None))
        (set k (+ k 1)))
      (set k 0)
      (while (< k 5)
        (#expect
          (== (Sse.feed dec_many b"data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}\n\n")
            Std.Option.None))
        (set k (+ k 1)))
      (#expect
        (== (Sse.feed dec_many b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{}"))))))

    (test "ignores non-message SSE events without poisoning decoding and resets event field on blank lines"
      (let id (Std.Wire.Value.Number "1"))
      (let expected (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{\"ok\":true}"))))

      ; Non-message events carrying non-JSON, whitespace, invalid UTF-8, or even a forged JSON-RPC reply
      ; are ignored, and the following default event (no event: line) still decodes as message.
      (let dec (Sse.decoder id (~max_bytes 4096)))
      (let buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push buf b"event: endpoint\ndata: /messages?session=1\n\n")
      (Std.Bytes.Buf.push buf b"event: ping\ndata: keepalive\n\n")
      (Std.Bytes.Buf.push buf b"event: custom\ndata:   \n\n")
      (Std.Bytes.Buf.push buf b"event: custom\ndata: ")
      (Std.Bytes.Buf.push buf x"f09f")
      (Std.Bytes.Buf.push buf b"\n\n")
      (Std.Bytes.Buf.push buf b"event: custom\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"poison\":true}}\n\n")
      (Std.Bytes.Buf.push buf b"event: ")
      (Std.Bytes.Buf.push buf x"ff")
      (Std.Bytes.Buf.push buf b"\ndata: not-json\n\n")
      (#expect (== (Sse.feed dec (Std.Bytes.Buf.take buf)) Std.Option.None))
      (#expect (== (Sse.feed dec b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n") expected))

      ; Blank line with NO data still resets the event field to default "message".
      (let dec_empty_reset (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_empty_reset
              b"event: custom\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n")
          expected))

      ; data: appearing before event: custom in the same event is still ignored; subsequent event decodes.
      (let dec_after (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_after
              b"data: not-json\nevent: custom\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n")
          expected))

      ; Last event: line in an event block wins (custom -> message / empty / colonless, and message -> custom).
      (let dec_override1 (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_override1
              b"event: custom\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\nevent: message\n\n")
          expected))
      (let dec_override2 (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_override2
              b"event: custom\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\nevent:\n\n")
          expected))
      (let dec_override3 (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_override3
              b"event: custom\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\nevent: \n\n")
          expected))
      (let dec_override4 (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_override4
              b"event: custom\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\nevent\n\n")
          expected))
      (let dec_override5 (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_override5
              b"event: message\nevent: custom\ndata: not-json\n\nevent:message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n")
          expected))

      ; Comments mid-event do not reset a non-message event field.
      (let dec_comment (Sse.decoder id (~max_bytes 4096)))
      (#expect
        (== (Sse.feed dec_comment
              b"event: custom\n: comment\ndata: not-json\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n")
          expected))

      ; Event field name and value are case-sensitive and strip at most one leading ASCII space.
      (let dec_strict (Sse.decoder id (~max_bytes 4096)))
      (let strict_stream
        (Std.String.to_bytes
          (interpolate
            "event: Message\ndata: not-json\n\n"
            "event: MESSAGE\ndata: not-json\n\n"
            "event:  message\ndata: not-json\n\n"
            "event: message \ndata: not-json\n\n"
            "event:\tmessage\ndata: not-json\n\n"
            "event:  \ndata: not-json\n\n"
            "EVENT: custom\nEvent: custom\nevent : custom\n event: custom\n"
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n\n")))
      (#expect (== (Sse.feed dec_strict strict_stream) expected))

      ; Byte-by-byte split across CRLF/CR and event: lines works identically.
      (let dec_split (Sse.decoder id (~max_bytes 4096)))
      (let split_stream
        (Std.String.to_bytes
          "event: custom\u{d}\ndata: not-json\u{d}\n\u{d}event: message\u{d}data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\u{d}\n\n"))
      (#expect (== (feed_bytes_one_by_one dec_split split_stream) expected)))

    (test "non-message SSE events still enforce per-event byte limits without falsely accumulating across events"
      (let id (Std.Wire.Value.Number "1"))
      ; Oversized event: line fails immediately.
      (let dec_ev_line (Sse.decoder id (~max_bytes 12)))
      (#expect (expect_err dec_ev_line b"event: very-long-name\n"))

      ; Oversized multi-line data inside a non-message event fails before the blank line.
      (let dec_ev_data (Sse.decoder id (~max_bytes 20)))
      (#expect (== (Sse.feed dec_ev_data b"event: custom\n") Std.Option.None))
      (#expect (== (Sse.feed dec_ev_data b"data: 12345678\n") Std.Option.None))
      (#expect (expect_err dec_ev_data b"data: 12345678\n"))

      ; Many small non-message events whose combined size exceeds max_bytes still succeed.
      (let dec_many (Sse.decoder id (~max_bytes 64)))
      (let (mut k) 0)
      (while (< k 30)
        (#expect (== (Sse.feed dec_many b"event: ping\ndata: keepalive\n\n") Std.Option.None))
        (set k (+ k 1)))
      (#expect
        (== (Sse.feed dec_many b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
          (Std.Option.Some (Response.Incoming.Success (Std.Json.parse "{}"))))))

    (type FeedOutcome (variant (Ok (Std.Option Response.Incoming)) Err))

    (fn slice_bytes ((raw Std.Bytes) (from Int) (to Int))
      (returns (at (global) Std.Bytes)) (effects) (errors)
      (Std.Clone.clone
        (Std.Bytes.Slice.take
          (Std.Bytes.Slice.drop raw (~count from))
          (~count (- to from)))))

    (fn run_chunks ((id Std.Wire.Value) (chunks (Std.Array Std.Bytes)))
      (returns (at (global) FeedOutcome)) (effects) (errors)
      (do
        (let dec (Sse.decoder id (~max_bytes 4096)))
        (let n (Std.Array.len chunks))
        (let (mut i) 0)
        (let (mut out) (type (at (global) (Std.Option Response.Incoming))) Std.Option.None)
        (let (mut failed) false)
        (while (&& (Std.Bool.not failed) (&& (Std.Option.is_none out) (< i n)))
          (match (Sse.feed dec (Std.Array.at chunks i))
            ((error (:mcp.protocol _)) (set failed true))
            (res (set out res)))
          (set i (+ i 1)))
        (if failed FeedOutcome.Err (FeedOutcome.Ok out))))

    (fn split_by_pattern ((raw Std.Bytes) (pattern (Std.Array Int)))
      (returns (at (global) (Std.Array Std.Bytes))) (effects) (errors)
      (do
        (let total (Std.Bytes.len raw))
        (let pat_len (Std.Array.len pattern))
        (let out (type (Std.Array.Buf Std.Bytes)) (Std.Array.Buf.new))
        (let (mut pos) 0)
        (let (mut p) 0)
        (while (< pos total)
          (let step (Std.Array.at pattern (Std.Int.remainder p pat_len)))
          (let next (if (> (+ pos step) total) total (+ pos step)))
          (Std.Array.Buf.push out (slice_bytes raw pos next))
          (set pos next)
          (set p (+ p 1)))
        (Std.Array.Buf.take out)))

    (test "chunk-boundary invariance holds across every single byte split and deterministic multi-chunk patterns"
      (let id1 (Std.Wire.Value.Number "1"))
      (let id_utf8 (Std.Wire.Value.String "req-🚀"))
      (let bom_stream (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push bom_stream x"efbbbf")
      (Std.Bytes.Buf.push bom_stream b": lead comment\n")
      (Std.Bytes.Buf.push bom_stream b"event: custom\ndata: ignored\n\n")
      (Std.Bytes.Buf.push bom_stream (Std.String.to_bytes "data: {\"jsonrpc\":\"2.0\",\n: mid comment\ndata: \"id\":1,\"result\":{\"ok\":\"世界\"}}\n\n"))

      (let double_bom (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push double_bom x"efbbbfefbbbf")
      (Std.Bytes.Buf.push double_bom b"data: ignored-second-bom\n\n")
      (Std.Bytes.Buf.push double_bom b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"b\":2}}\n\n")

      (let bad_utf8_stream (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push bad_utf8_stream b"data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"k\":\"")
      (Std.Bytes.Buf.push bad_utf8_stream x"f09f")
      (Std.Bytes.Buf.push bad_utf8_stream b"\"}}\n\n")

      (let mid_bom_err (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push mid_bom_err b"data: ")
      (Std.Bytes.Buf.push mid_bom_err x"efbbbf")
      (Std.Bytes.Buf.push mid_bom_err b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")

      (let corpus [
        (tuple id_utf8 (Std.String.to_bytes
          "data: {\"jsonrpc\":\"2.0\",\"id\":\"req-🚀\",\"result\":{\"text\":\"Hello, 世界 🚀\"}}\n\n"))
        (tuple id1 (Std.String.to_bytes
          "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\u{d}\n\u{d}\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"v\":1}}\u{d}\n\u{d}\n"))
        (tuple id1 (Std.String.to_bytes
          "data: {\"jsonrpc\":\"2.0\",\u{d}data: \"id\":1,\"result\":{\"v\":2}}\u{d}\u{d}"))
        (tuple id1 (Std.Bytes.Buf.take bom_stream))
        (tuple id1 (Std.Bytes.Buf.take double_bom))
        (tuple id1 (Std.String.to_bytes
          ": keepalive\u{d}\nevent: message\u{d}id: 9\nretry: 500\u{d}\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"no\"}}\u{d}\n\n"))
        (tuple id1 (Std.String.to_bytes
          ": comment only\u{d}\nevent: ping\ndata: ok\u{d}\n\ndata:\n\n"))
        (tuple id1 (Std.Bytes.Buf.take bad_utf8_stream))
        (tuple id1 (Std.Bytes.Buf.take mid_bom_err))
      ])
      (let patterns [[1] [2] [3] [5] [7] [13] [0 1 0 2 0 3 0 5]])
      (for (entry corpus)
        (let (tuple id raw) entry)
        (let n (Std.Bytes.len raw))
        (let expected (run_chunks id [raw]))
        (let (mut k) 0)
        (while (<= k n)
          (#expect (== (run_chunks id [(slice_bytes raw 0 k) (slice_bytes raw k n)]) expected))
          (set k (+ k 1)))
        (for (pat patterns)
          (#expect (== (run_chunks id (split_by_pattern raw pat)) expected)))))))
