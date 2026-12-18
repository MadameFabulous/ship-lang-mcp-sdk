(add
  (module LoggingTests
    (fn decode_rejected ((raw Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Logging.decode raw)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn must_decode ((raw Std.Wire.Value))
      (returns (at (global) Logging.Message)) (effects) (errors)
      (match (Logging.decode raw)
        (msg msg)
        ((error (:mcp.protocol detail)) (Std.Defect.panic detail))))

    (fn wire_roundtrip ((value Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.encode value)
        (encoded
          (match (Std.Json.parse encoded)
            (parsed parsed)
            ((error _) (Std.Defect.panic "Failed to parse encoded JSON"))))
        ((error _) (Std.Defect.panic "Failed to encode JSON"))))

    (test "constants, strict parse, and canonical level names form an exact bijection"
      (#expect (== Logging.key "io.modelcontextprotocol/logLevel"))
      (#expect (== Logging.method "notifications/message"))

      (let levels
        [Logging.Level.Debug
         Logging.Level.Info
         Logging.Level.Notice
         Logging.Level.Warning
         Logging.Level.Error
         Logging.Level.Critical
         Logging.Level.Alert
         Logging.Level.Emergency])
      (let names
        ["debug"
         "info"
         "notice"
         "warning"
         "error"
         "critical"
         "alert"
         "emergency"])
      (let (mut i) 0)
      (while (< i (Std.Array.len levels))
        (let level (Std.Array.at levels i))
        (let expected_name (Std.Array.at names i))
        (#expect (== (Std.Clone.clone level) level))
        (#expect (== (Logging.name level) expected_name))
        (#expect (== (Logging.parse expected_name) (Std.Option.Some level)))
        (set i (+ i 1)))

      (for (bad
        [""
         "DEBUG"
         "Info"
         "Notice"
         "WARNING"
         "Error"
         "CRITICAL"
         "Alert"
         "EMERGENCY"
         " debug"
         "debug "
         "info\n"
         "\tnotice"
         "warn"
         "err"
         "crit"
         "emerg"
         "fatal"
         "trace"
         "verbose"
         "off"
         "all"
         "0"
         "7"
         "info!"])
        (#expect (== (Logging.parse bad) Std.Option.None))))

    (test "allows enforces full RFC 5424 severity ordering from Debug through Emergency"
      (let ordered
        [Logging.Level.Debug
         Logging.Level.Info
         Logging.Level.Notice
         Logging.Level.Warning
         Logging.Level.Error
         Logging.Level.Critical
         Logging.Level.Alert
         Logging.Level.Emergency])
      (let count (Std.Array.len ordered))
      (let (mut min_i) 0)
      (while (< min_i count)
        (let minimum (Std.Array.at ordered min_i))
        (let (mut lvl_i) 0)
        (while (< lvl_i count)
          (let level (Std.Array.at ordered lvl_i))
          (#expect (== (Logging.allows minimum level) (>= lvl_i min_i)))
          (set lvl_i (+ lvl_i 1)))
        (set min_i (+ min_i 1))))

    (test "Message defaults and notification wire format round-trip across levels, logger, and all JSON data types"
      (let minimal (Logging.Message .level Logging.Level.Info .data (Std.Wire.Value.String "started")))
      (#expect (== (.logger minimal) Std.Option.None))
      (#expect (== (Std.Clone.clone minimal) minimal))

      (let minimal_wire (Logging.notification minimal))
      (#expect
        (== minimal_wire
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"started\"}}")))
      (#expect (== (Std.Wire.Value.get minimal_wire "id") Std.Option.None))
      (#expect (== (must_decode (wire_roundtrip minimal_wire)) minimal))

      (let spec_data
        (Std.Json.parse
          "{\"error\":\"Connection failed\",\"details\":{\"host\":\"localhost\",\"port\":5432}}"))
      (let spec_msg
        (Logging.Message
          .level Logging.Level.Error
          .data spec_data
          .logger (Std.Option.Some "database")))
      (let spec_wire (Logging.notification spec_msg))
      (#expect
        (== spec_wire
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"error\",\"logger\":\"database\",\"data\":{\"error\":\"Connection failed\",\"details\":{\"host\":\"localhost\",\"port\":5432}}}}")))
      (#expect (== (must_decode (wire_roundtrip spec_wire)) spec_msg))

      (let empty_logger
        (Logging.Message
          .level Logging.Level.Debug
          .data Std.Wire.Value.Null
          .logger (Std.Option.Some "")))
      (let empty_logger_wire (Logging.notification empty_logger))
      (#expect
        (== empty_logger_wire
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"debug\",\"logger\":\"\",\"data\":null}}")))
      (#expect (== (must_decode (wire_roundtrip empty_logger_wire)) empty_logger))

      (let payloads
        ["null"
         "true"
         "false"
         "0"
         "-42"
         "9007199254740993"
         "3.14"
         "\"\""
         "\"hello 🚀\""
         "[]"
         "[1,null,\"x\",{\"ok\":true}]"
         "{}"
         "{\"nested\":{\"items\":[false,null]}}"])
      (let levels
        [Logging.Level.Debug
         Logging.Level.Info
         Logging.Level.Notice
         Logging.Level.Warning
         Logging.Level.Error
         Logging.Level.Critical
         Logging.Level.Alert
         Logging.Level.Emergency])
      (for (level levels)
        (for (data_json payloads)
          (let data (Std.Json.parse data_json))
          (let without_logger (Logging.Message .level level .data data))
          (#expect (== (must_decode (wire_roundtrip (Logging.notification without_logger))) without_logger))
          (let with_logger
            (Logging.Message .level level .data data .logger (Std.Option.Some "svc/worker-🚀")))
          (#expect (== (must_decode (wire_roundtrip (Logging.notification with_logger))) with_logger)))))

    (test "decode allows optional params._meta without subscriptionId and ignores unknown fields"
      (let with_empty_meta
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":{},\"level\":\"notice\",\"data\":null}}"))
      (#expect
        (== (must_decode with_empty_meta)
          (Logging.Message .level Logging.Level.Notice .data Std.Wire.Value.Null)))

      (let with_meta_and_extras
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"topExtra\":true,\"params\":{\"_meta\":{\"com.example/trace\":\"abc\",\"progressToken\":7,\"vendor/empty\":null},\"level\":\"critical\",\"logger\":\"auth\",\"data\":{\"code\":503},\"timestamp\":\"2026-07-28T00:00:00Z\",\"io.modelcontextprotocol/subscriptionId\":1}}"))
      (#expect
        (== (must_decode with_meta_and_extras)
          (Logging.Message
            .level Logging.Level.Critical
            .data (Std.Json.parse "{\"code\":503}")
            .logger (Std.Option.Some "auth")))))

    (test "decode rejects malformed envelopes, subscriptionId metadata, and invalid params"
      (for (bad_json
        ["null" "true" "42" "\"msg\"" "[]"
         "{}"
         "{\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"1.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":2.0,\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":null,\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"},\"result\":{}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"},\"result\":null}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"},\"error\":{\"code\":-1,\"message\":\"x\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\"},\"error\":null}"
         "{\"jsonrpc\":\"2.0\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":null,\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":123,\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"logging/setLevel\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message \",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"NOTIFICATIONS/MESSAGE\",\"params\":{\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\"}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":null}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":[]}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":\"bad\"}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":1}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":true}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":null,\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":[],\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":\"bad\",\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":1,\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":false,\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\"sub-1\"},\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":null,\"com.example/trace\":\"ok\"},\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":null,\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":1,\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":true,\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":[],\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":{},\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"INFO\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"warn\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info \",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"logger\":\"db\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\",\"logger\":null}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\",\"logger\":123}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\",\"logger\":true}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\",\"logger\":[]}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"hi\",\"logger\":{}}}"])
        (#expect (decode_rejected (Std.Json.parse bad_json)))))))
