(mount Std)

(add
  (module Logging
    (doc "Native MCP 2026-07-28 logging level and notifications/message codec.")

    (let key "io.modelcontextprotocol/logLevel")
    (let method "notifications/message")

    (type Level
      (doc "RFC 5424 syslog severity levels ordered from lowest (Debug) to highest (Emergency).")
      (variant
        Debug
        Info
        Notice
        Warning
        Error
        Critical
        Alert
        Emergency))

    (module (behavior derived (Std.Clone Level)))

    (type Message
      (doc "Structured log message payload carried by notifications/message.")
      (record
        (.level Level)
        (.data Std.Wire.Value)
        (.logger (Std.Option String) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Message)))

    (fn rank ((level Level)) (returns Int) (effects) (errors)
      (match level
        (Level.Debug 0)
        (Level.Info 1)
        (Level.Notice 2)
        (Level.Warning 3)
        (Level.Error 4)
        (Level.Critical 5)
        (Level.Alert 6)
        (Level.Emergency 7)))

    (fn parse
      (doc "Strictly parse an RFC 5424 MCP log level name.")
      ((name String)) (returns (Std.Option Level)) (effects) (errors)
      (match name
        ("debug" (Std.Option.Some Level.Debug))
        ("info" (Std.Option.Some Level.Info))
        ("notice" (Std.Option.Some Level.Notice))
        ("warning" (Std.Option.Some Level.Warning))
        ("error" (Std.Option.Some Level.Error))
        ("critical" (Std.Option.Some Level.Critical))
        ("alert" (Std.Option.Some Level.Alert))
        ("emergency" (Std.Option.Some Level.Emergency))
        (_ Std.Option.None)))

    (fn name
      (doc "Return the canonical lowercase MCP wire name for a log level.")
      ((level Level)) (returns (at (global) String)) (effects) (errors)
      (match level
        (Level.Debug "debug")
        (Level.Info "info")
        (Level.Notice "notice")
        (Level.Warning "warning")
        (Level.Error "error")
        (Level.Critical "critical")
        (Level.Alert "alert")
        (Level.Emergency "emergency")))

    (fn allows
      (doc "Return true when level is at or above minimum severity.")
      ((minimum Level) (level Level)) (returns Bool) (effects) (errors)
      (>= (rank level) (rank minimum)))

    (fn notification
      (doc "Encode a Message as a full JSON-RPC 2.0 notifications/message notification.")
      ((message Message)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let base
          (Std.Map
            (=> "level" (Std.Wire.Value.String (name (.level message))))
            (=> "data" (Std.Clone.clone (.data message)))))
        (let params
          (match (.logger message)
            (Std.Option.None base)
            ((Std.Option.Some logger)
              (Std.Map.put base (~key "logger") (~value (Std.Wire.Value.String (Std.Clone.clone logger)))))))
        (Std.Wire.Value.Object
          (Std.Map
            (=> "jsonrpc" (Std.Wire.Value.String Std.JsonRpc.version))
            (=> "method" (Std.Wire.Value.String method))
            (=> "params" (Std.Wire.Value.Object params))))))

    (fn decode
      (doc "Strictly validate and decode a full JSON-RPC 2.0 notifications/message notification.")
      ((raw Std.Wire.Value)) (returns (at (global) Message)) (effects) (errors (:mcp.protocol String))
      (do
        (let params_fields (Response.request_notification raw method))
        (let level
          (match (Std.Map.get params_fields "level")
            ((Std.Option.Some (Std.Wire.Value.String raw_level))
              (match (parse raw_level)
                ((Std.Option.Some parsed) parsed)
                (Std.Option.None (error (:mcp.protocol (++ "Invalid log level: " raw_level))))))
            (Std.Option.None (error (:mcp.protocol "Missing params.level")))
            (_ (error (:mcp.protocol "Expected string params.level")))))
        (let data
          (match (Std.Map.get params_fields "data")
            ((Std.Option.Some value) (Std.Clone.clone value))
            (Std.Option.None (error (:mcp.protocol "Missing params.data")))))
        (let logger
          (match (Std.Map.get params_fields "logger")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String label))
              (Std.Option.Some (Std.Clone.clone label)))
            (_ (error (:mcp.protocol "Expected string params.logger")))))
        (Message .level level .data data .logger logger)))))
