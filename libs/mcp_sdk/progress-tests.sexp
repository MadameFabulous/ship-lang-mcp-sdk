(add
  (module ProgressTests
    (fn decode_rejected ((raw Std.Wire.Value) (expected Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (match (Progress.decode raw expected)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn must_decode ((raw Std.Wire.Value) (expected Std.Wire.Value))
      (returns (at (global) Progress.Update)) (effects) (errors)
      (match (Progress.decode raw expected)
        (update update)
        ((error (:mcp.protocol msg)) (Std.Defect.panic msg))))

    (fn wire_roundtrip ((value Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.encode value)
        (encoded
          (match (Std.Json.parse encoded)
            (parsed parsed)
            ((error _) (Std.Defect.panic "Failed to parse encoded JSON"))))
        ((error _) (Std.Defect.panic "Failed to encode JSON"))))

    (test "constants and Update defaults, fields, and cloning"
      (#expect (== Progress.key "progressToken"))
      (#expect (== Progress.method "notifications/progress"))

      (let minimal (Progress.Update .progress 12.5))
      (#expect (== (.progress minimal) 12.5))
      (#expect (== (.total minimal) Std.Option.None))
      (#expect (== (.message minimal) Std.Option.None))
      (#expect (== (Std.Clone.clone minimal) minimal))

      (let full
        (Progress.Update
          .progress 50.0
          .total (Std.Option.Some 100.0)
          .message (Std.Option.Some "Reticulating splines...")))
      (#expect (== (.progress full) 50.0))
      (#expect (== (.total full) (Std.Option.Some 100.0)))
      (#expect (== (.message full) (Std.Option.Some "Reticulating splines...")))
      (#expect (== (Std.Clone.clone full) full))

      (let empty_msg (Progress.Update .progress 0.0 .message (Std.Option.Some "")))
      (#expect (== (.message empty_msg) (Std.Option.Some ""))))

    (test "valid_token accepts opaque strings and JSON integers including zero and empty string"
      (for (good
        [(Std.Wire.Value.String "")
         (Std.Wire.Value.String "abc123")
         (Std.Wire.Value.String "0")
         (Std.Wire.Value.String "1")
         (Std.Wire.Value.String "tok-🚀")
         (Std.Wire.Value.Number "0")
         (Std.Wire.Value.Number "-0")
         (Std.Wire.Value.Number "1")
         (Std.Wire.Value.Number "-42")
         (Std.Wire.Value.Number "9007199254740993")
         (Std.Wire.Value.Number "999999999999999999999999999999")])
        (#expect (Progress.valid_token good)))

      (for (bad
        [Std.Wire.Value.Null
         (Std.Wire.Value.Bool true)
         (Std.Wire.Value.Bool false)
         (Std.Wire.Value.Number "1.5")
         (Std.Wire.Value.Number "1.0")
         (Std.Wire.Value.Number "0.0")
         (Std.Wire.Value.Number "-0.0")
         (Std.Wire.Value.Number "1e2")
         (Std.Wire.Value.Number "1e0")
         (Std.Wire.Value.Number "1e-1")
         (Std.Wire.Value.Number "01")
         (Std.Wire.Value.Number "-01")
         (Std.Wire.Value.Number "+1")
         (Std.Wire.Value.Number "")
         (Std.Wire.Value.Number "abc")
         (Std.Wire.Value.Number "NaN")
         (Std.Wire.Value.Number "Infinity")
         (Std.Wire.Value.Number "1e400")
         (Std.Wire.Value.Array (Std.Array.empty))
         (Std.Wire.Value.Object (Std.Map.empty))])
        (#expect (Std.Bool.not (Progress.valid_token bad)))))

    (test "valid checks finite progress, finite optional total, and strict increase without extra constraints"
      (let nan (/ 0.0 0.0))
      (let pos_inf (/ 1.0 0.0))
      (let neg_inf (/ -1.0 0.0))
      (let neg_zero (- 0.0))

      (#expect (Progress.valid Std.Option.None (Progress.Update .progress 0.0)))
      (#expect (Progress.valid Std.Option.None (Progress.Update .progress neg_zero)))
      (#expect (Progress.valid Std.Option.None (Progress.Update .progress -10.5)))
      (#expect (Progress.valid Std.Option.None (Progress.Update .progress 150.0 .total (Std.Option.Some 100.0))))
      (#expect (Progress.valid Std.Option.None (Progress.Update .progress 0.0 .total (Std.Option.Some 0.0))))
      (#expect (Progress.valid Std.Option.None (Progress.Update .progress -5.0 .total (Std.Option.Some -10.0))))
      (#expect (Progress.valid Std.Option.None (Progress.Update .progress 0.25 .total (Std.Option.Some 1.0) .message (Std.Option.Some ""))))

      (#expect (Progress.valid (Std.Option.Some -10.0) (Progress.Update .progress -5.5)))
      (#expect (Progress.valid (Std.Option.Some -1.0) (Progress.Update .progress 0.0)))
      (#expect (Progress.valid (Std.Option.Some neg_zero) (Progress.Update .progress 0.0001)))
      (#expect (Progress.valid (Std.Option.Some 0.2) (Progress.Update .progress 0.6 .total (Std.Option.Some 1.0))))
      (#expect (Progress.valid (Std.Option.Some 100.0) (Progress.Update .progress 125.0 .total (Std.Option.Some 100.0))))

      (#expect (Std.Bool.not (Progress.valid (Std.Option.Some 0.0) (Progress.Update .progress 0.0))))
      (#expect (Std.Bool.not (Progress.valid (Std.Option.Some neg_zero) (Progress.Update .progress 0.0))))
      (#expect (Std.Bool.not (Progress.valid (Std.Option.Some 0.0) (Progress.Update .progress neg_zero))))
      (#expect (Std.Bool.not (Progress.valid (Std.Option.Some 50.0) (Progress.Update .progress 50.0))))
      (#expect (Std.Bool.not (Progress.valid (Std.Option.Some 50.0) (Progress.Update .progress 49.9))))
      (#expect (Std.Bool.not (Progress.valid (Std.Option.Some -1.0) (Progress.Update .progress -2.0))))

      (for (bad_num [nan pos_inf neg_inf])
        (#expect (Std.Bool.not (Progress.valid Std.Option.None (Progress.Update .progress bad_num))))
        (#expect (Std.Bool.not (Progress.valid (Std.Option.Some 0.0) (Progress.Update .progress bad_num))))
        (#expect (Std.Bool.not (Progress.valid Std.Option.None (Progress.Update .progress 1.0 .total (Std.Option.Some bad_num)))))
        (#expect (Std.Bool.not (Progress.valid (Std.Option.Some 0.0) (Progress.Update .progress 1.0 .total (Std.Option.Some bad_num)))))
        (#expect (Std.Bool.not (Progress.valid (Std.Option.Some bad_num) (Progress.Update .progress 1.0))))))

    (test "notification encodes full JSON-RPC 2.0 envelopes and round-trips through JSON and decode"
      (let updates
        [(Progress.Update .progress 0.0)
         (Progress.Update .progress 0.2 .total (Std.Option.Some 1.0))
         (Progress.Update .progress 50.0 .message (Std.Option.Some ""))
         (Progress.Update .progress 50.0 .total (Std.Option.Some 100.0) .message (Std.Option.Some "Reticulating splines..."))
         (Progress.Update .progress -2.5 .total (Std.Option.Some -10.0) .message (Std.Option.Some "negative ok"))
         (Progress.Update .progress 120.25 .total (Std.Option.Some 100.0))])

      (for (tok_json ["0" "1" "-42" "9007199254740993" "\"\"" "\"abc123\"" "\"1\"" "\"tok-🚀\""])
        (let token (Std.Json.parse tok_json))
        (for (update updates)
          (let wire (Progress.notification token update))
          (#expect (== (Std.Wire.Value.get wire "jsonrpc") (Std.Option.Some (Std.Wire.Value.String "2.0"))))
          (#expect (== (Std.Wire.Value.get wire "method") (Std.Option.Some (Std.Wire.Value.String "notifications/progress"))))
          (#expect (== (Std.Wire.Value.get wire "id") Std.Option.None))
          (let params (Std.Option.with_default (Std.Wire.Value.get wire "params") (~default Std.Wire.Value.Null)))
          (#expect (== (Std.Wire.Value.get params "_meta") Std.Option.None))
          (#expect (== (Std.Option.is_some (Std.Wire.Value.get params "total")) (Std.Option.is_some (.total update))))
          (#expect (== (Std.Option.is_some (Std.Wire.Value.get params "message")) (Std.Option.is_some (.message update))))
          (let reparsed (wire_roundtrip wire))
          (#expect (== (must_decode reparsed token) update))))

      (#expect
        (== (Progress.notification (Std.Wire.Value.String "abc123")
              (Progress.Update
                .progress 0.5
                .total (Std.Option.Some 1.5)
                .message (Std.Option.Some "Halfway")))
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"abc123\",\"progress\":0.5,\"total\":1.5,\"message\":\"Halfway\"}}")))

      (#expect
        (== (Progress.notification (Std.Wire.Value.Number "0")
              (Progress.Update .progress 0.25))
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":0,\"progress\":0.25}}"))))

    (test "decode accepts integer or fractional numbers, optional message, optional _meta without subscriptionId, and extra params"
      (let spec_example
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"abc123\",\"progress\":50,\"total\":100,\"message\":\"Reticulating splines...\"}}"))
      (#expect
        (== (must_decode spec_example (Std.Wire.Value.String "abc123"))
          (Progress.Update
            .progress 50.0
            .total (Std.Option.Some 100.0)
            .message (Std.Option.Some "Reticulating splines..."))))

      (let with_meta_and_sci
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":{\"com.example/trace\":\"ok\",\"count\":3},\"progressToken\":0,\"progress\":1e2,\"total\":2.5e2,\"message\":\"\",\"extra\":true}}"))
      (#expect
        (== (must_decode with_meta_and_sci (Std.Wire.Value.Number "0"))
          (Progress.Update
            .progress 100.0
            .total (Std.Option.Some 250.0)
            .message (Std.Option.Some ""))))

      (let minimal_empty_meta
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":{},\"progressToken\":\"\",\"progress\":-3}}"))
      (#expect
        (== (must_decode minimal_empty_meta (Std.Wire.Value.String ""))
          (Progress.Update .progress -3.0))))

    (test "decode enforces strict typed progressToken correlation"
      (let int_note (Progress.notification (Std.Wire.Value.Number "1") (Progress.Update .progress 1.0)))
      (let str_note (Progress.notification (Std.Wire.Value.String "1") (Progress.Update .progress 1.0)))
      (#expect
        (match (Progress.decode int_note (Std.Wire.Value.String "1"))
          ((error (:mcp.protocol msg)) (== msg "Mismatched progressToken: expected \"1\", got 1"))
          (_ false)))
      (#expect
        (match (Progress.decode str_note (Std.Wire.Value.Number "1"))
          ((error (:mcp.protocol msg)) (== msg "Mismatched progressToken: expected 1, got \"1\""))
          (_ false)))
      (#expect (decode_rejected int_note (Std.Wire.Value.Number "2")))
      (#expect (decode_rejected str_note (Std.Wire.Value.String "2")))
      (#expect
        (decode_rejected
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":-0,\"progress\":1}}")
          (Std.Wire.Value.Number "0")))

      (for (bad_tok ["null" "true" "1.5" "1.0" "1e2" "[]" "{}"])
        (let raw
          (Std.Json.parse
            (interpolate
              "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":"
              (hole bad_tok) ",\"progress\":1}}")))
        (#expect (decode_rejected raw (Std.Wire.Value.Number "1"))))

      (for (bad_expected
        [Std.Wire.Value.Null
         (Std.Wire.Value.Bool true)
         (Std.Wire.Value.Number "1.5")
         (Std.Wire.Value.Number "1.0")
         (Std.Wire.Value.Number "1e2")
         (Std.Wire.Value.Number "01")
         (Std.Wire.Value.Array (Std.Array.empty))
         (Std.Wire.Value.Object (Std.Map.empty))])
        (#expect (decode_rejected int_note bad_expected))))

    (test "decode rejects malformed envelopes, subscriptionId in _meta, and invalid payload fields"
      (let tok (Std.Wire.Value.String "p1"))
      (for (bad_json
        ["null" "true" "42" "\"msg\"" "[]"
         "{}"
         "{\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"1.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":2.0,\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1},\"result\":{}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1},\"error\":{\"code\":-1,\"message\":\"x\"}}"
         "{\"jsonrpc\":\"2.0\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":123,\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":null}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":[]}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":\"bad\"}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":null}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":true}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":\"1\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":[]}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":{}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1e400}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":-1e400}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":null}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":false}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":\"10\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":[]}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":{}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":1e400}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"total\":-1e400}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"message\":null}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"message\":123}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"message\":true}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"message\":[]}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"p1\",\"progress\":1,\"message\":{}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":null,\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":[],\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":\"bad\",\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":1,\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":true,\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\"sub-1\"},\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":null},\"progressToken\":\"p1\",\"progress\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1,\"com.example/trace\":\"ok\"},\"progressToken\":\"p1\",\"progress\":1}}"])
        (#expect (decode_rejected (Std.Json.parse bad_json) tok)))

      (for (bad_raw_num ["NaN" "Infinity" "-Infinity" "01" "+1" "" "abc"])
        (let bad_progress
          (Std.Wire.Value.Object
            (Std.Map
              (=> "jsonrpc" (Std.Wire.Value.String "2.0"))
              (=> "method" (Std.Wire.Value.String "notifications/progress"))
              (=> "params"
                (Std.Wire.Value.Object
                  (Std.Map
                    (=> "progressToken" (Std.Wire.Value.String "p1"))
                    (=> "progress" (Std.Wire.Value.Number (Std.Clone.clone bad_raw_num)))))))))
        (#expect (decode_rejected bad_progress tok))

        (let bad_total
          (Std.Wire.Value.Object
            (Std.Map
              (=> "jsonrpc" (Std.Wire.Value.String "2.0"))
              (=> "method" (Std.Wire.Value.String "notifications/progress"))
              (=> "params"
                (Std.Wire.Value.Object
                  (Std.Map
                    (=> "progressToken" (Std.Wire.Value.String "p1"))
                    (=> "progress" (Std.Wire.Value.Number "1"))
                    (=> "total" (Std.Wire.Value.Number (Std.Clone.clone bad_raw_num)))))))))
        (#expect (decode_rejected bad_total tok))))))
