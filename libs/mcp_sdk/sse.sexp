(mount Std)

(add
  (module Sse
    (type Decoder (meta (derive None))
      (record
        (.expected Std.Wire.Value)
        (.max_bytes Int)
        (.bom (mut Int) (= 0))
        (.skip_lf (mut Bool) (= false))
        (.has_data (mut Bool) (= false))
        (.is_message (mut Bool) (= true))
        (.line (at (global) Std.Bytes.Buf))
        (.data (at (global) Std.Bytes.Buf))))

    (fn decoder
      (doc "Create a streaming SSE reply decoder for one expected JSON-RPC request ID.")
      ((expected Std.Wire.Value) (~max_bytes Int))
      (returns (at (global) Decoder)) (effects) (errors)
      (Decoder
        .expected (Std.Clone.clone expected)
        .max_bytes max_bytes
        .line (Std.Bytes.Buf.new)
        .data (Std.Bytes.Buf.new)))

    (fn push_line ((state (at (global) Decoder)) (slice Std.Bytes.Slice))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (do
        (let n (Std.Bytes.len slice))
        (if (> n 0)
          (do
            (let used (+ (Std.Bytes.Buf.len (.data state)) (Std.Bytes.Buf.len (.line state))))
            (if (> n (- (.max_bytes state) used))
              (error (:mcp.protocol "SSE event exceeds max_bytes")))
            (Std.Bytes.Buf.push (.line state) slice)))))

    (fn push_line_byte ((state (at (global) Decoder)) (byte Std.Byte))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (do
        (let used (+ (Std.Bytes.Buf.len (.data state)) (Std.Bytes.Buf.len (.line state))))
        (if (>= used (.max_bytes state))
          (error (:mcp.protocol "SSE event exceeds max_bytes")))
        (Std.Bytes.Buf.push_byte (.line state) byte)))

    (fn consume_bom ((state (at (global) Decoder)) (chunk Std.Bytes))
      (returns Int) (effects) (errors (:mcp.protocol String))
      (do
        (let len (Std.Bytes.len chunk))
        (let (mut pos) 0)
        (while (&& (< (.bom state) 3) (< pos len))
          (let b (Std.Byte.to_int (Std.Bytes.at chunk pos)))
          (let stage (.bom state))
          (if (&& (== stage 0) (== b 239))
            (do (set (.bom state) 1) (set pos (+ pos 1)))
            (if (&& (== stage 1) (== b 187))
              (do (set (.bom state) 2) (set pos (+ pos 1)))
              (if (&& (== stage 2) (== b 191))
                (do (set (.bom state) 3) (set pos (+ pos 1)))
                (do
                  (set (.bom state) 3)
                  (if (>= stage 1) (push_line_byte state (Std.Byte.from_int 239)))
                  (if (>= stage 2) (push_line_byte state (Std.Byte.from_int 187))))))))
        pos))

    (fn append_data ((state (at (global) Decoder)) (value Std.Bytes.Slice))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (do
        (let sep (if (.has_data state) 1 0))
        (let need (+ sep (Std.Bytes.len value)))
        (if (> need (- (.max_bytes state) (Std.Bytes.Buf.len (.data state))))
          (error (:mcp.protocol "SSE event exceeds max_bytes")))
        (if (.has_data state)
          (Std.Bytes.Buf.push_byte (.data state) (Std.Byte.from_int 10)))
        (set (.has_data state) true)
        (Std.Bytes.Buf.push (.data state) value)))

    ; Compare byte-by-byte so slices from Slice.take/drop match byte literals in both native and interpreted Ship.
    (fn bytes_eq ((a Std.Bytes.Slice) (b Std.Bytes)) (returns Bool) (effects) (errors)
      (do
        (let n (Std.Bytes.len a))
        (if (!= n (Std.Bytes.len b))
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (while (&& ok (< i n))
              (if (!= (Std.Byte.to_int (Std.Bytes.at a i)) (Std.Byte.to_int (Std.Bytes.at b i)))
                (set ok false))
              (set i (+ i 1)))
            ok))))

    (fn set_event_type ((state (at (global) Decoder)) (value Std.Bytes.Slice))
      (returns Unit) (effects) (errors)
      (set (.is_message state)
        (|| (== (Std.Bytes.len value) 0) (bytes_eq value b"message"))))

    (fn finish_line ((state (at (global) Decoder)))
      (returns (at (global) (Std.Option Std.Bytes)))
      (effects) (errors (:mcp.protocol String))
      (do
        (let raw_line (Std.Bytes.Buf.take (.line state)))
        (if (== (Std.Bytes.len raw_line) 0)
          (do
            (let payload (Std.Bytes.Buf.take (.data state)))
            (let out
              (if (|| (Std.Bool.not (.is_message state)) (Std.Bytes.is_empty payload))
                Std.Option.None
                (Std.Option.Some payload)))
            (set (.has_data state) false)
            (set (.is_message state) true)
            out)
          (do
            (if (!= (Std.Byte.to_int (Std.Bytes.at raw_line 0)) 58)
              (do
                (let slice (Std.Bytes.slice raw_line))
                (let colon (Std.Bytes.Slice.find_byte slice (Std.Byte.from_int 58) 0))
                (if (< colon 0)
                  (if (bytes_eq slice b"data")
                    (append_data state (Std.Bytes.slice b""))
                    (if (bytes_eq slice b"event")
                      (set (.is_message state) true)))
                  (do
                    (let field (Std.Bytes.Slice.take slice (~count colon)))
                    (let after (Std.Bytes.Slice.drop slice (~count (+ colon 1))))
                    (let value
                      (if (&& (> (Std.Bytes.len after) 0)
                              (== (Std.Byte.to_int (Std.Bytes.at after 0)) 32))
                        (Std.Bytes.Slice.drop after (~count 1))
                        after))
                    (if (bytes_eq field b"data")
                      (append_data state value)
                      (if (bytes_eq field b"event")
                        (set_event_type state value)))))))
            Std.Option.None))))

    (fn next_eol ((slice Std.Bytes.Slice)) (returns Int) (effects) (errors)
      (do
        (let lf (Std.Bytes.Slice.find_byte slice (Std.Byte.from_int 10) 0))
        (let cr (Std.Bytes.Slice.find_byte slice (Std.Byte.from_int 13) 0))
        (if (< lf 0) cr
          (if (< cr 0) lf
            (if (< lf cr) lf cr)))))

    (fn feed_with
      (doc "Deliver complete data events until the consumer signals a terminal message.")
      (types (effects 'e))
      ((state (at (global) Decoder)) (chunk Std.Bytes)
        (~consume (fn (Std.Bytes) (at (global) (Std.Option Response.Incoming)) (effects 'e) (errors (:mcp.protocol String)))))
      (returns (at (global) (Std.Option Response.Incoming)))
      (effects 'e) (errors (:mcp.protocol String))
      (do
        (if (<= (.max_bytes state) 0)
          (error (:mcp.protocol "SSE max_bytes must be positive")))
        (if (Std.Bool.not (Protocol.valid_id (.expected state)))
          (error (:mcp.protocol "Expected request id must be a string or integer")))
        (let len (Std.Bytes.len chunk))
        (let (mut pos) (consume_bom state chunk))
        (let (mut result) (type (at (global) (Std.Option Response.Incoming))) Std.Option.None)
        (while (&& (Std.Option.is_none result) (< pos len))
          (if (&& (.skip_lf state) (== (Std.Byte.to_int (Std.Bytes.at chunk pos)) 10))
            (do
              (set (.skip_lf state) false)
              (set pos (+ pos 1)))
            (do
              (set (.skip_lf state) false)
              (let tail (Std.Bytes.Slice.drop chunk (~count pos)))
              (let eol (next_eol tail))
              (if (< eol 0)
                (do
                  (push_line state tail)
                  (set pos len))
                (do
                  (push_line state (Std.Bytes.Slice.take tail (~count eol)))
                  (let delim (Std.Byte.to_int (Std.Bytes.at tail eol)))
                  (set (.skip_lf state) (== delim 13))
                  (set pos (+ pos (+ eol 1)))
                  (if (let (Std.Option.Some payload) (finish_line state))
                    (set result (consume payload))))))))
        result))

    (fn feed ((state (at (global) Decoder)) (chunk Std.Bytes))
      (returns (at (global) (Std.Option Response.Incoming))) (effects) (errors (:mcp.protocol String))
      (feed_with state chunk
        (~consume (fn ((payload Std.Bytes))
          (match (Response.decode payload (.expected state))
            (Response.Incoming.Notification Std.Option.None)
            (reply (Std.Option.Some reply)))))))))
