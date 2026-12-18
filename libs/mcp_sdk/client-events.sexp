(mount Std)

(add
  (module ClientEvents
    (doc "Select metadata for each exchange and deliver validated notifications during the read.")
    (type Observer (types (effects 'e))
      (record
        (.select (at (global) (fn (Protocol.Request) (at (global) Events.Options))))
        (.receive (at (global) (fn (Events.Event Std.Wire.Value) Unit (effects 'e))))))

    (effect Deliver ((event (at (global) Events.Event)) (raw (at (global) Std.Wire.Value))) (returns Unit))

    (fn metadata ((base (at (global) Std.Wire.Value)) (options Events.Options))
      (returns (at (global) Std.Wire.Value)) (effects) (errors (:mcp.client String))
      (match base
        ((Std.Wire.Value.Object fields)
          (do
            (let (mut meta) fields)
            (if (let (Std.Option.Some level) (.level options))
              (set meta (Std.Map.put meta (~key Logging.key) (~value (Std.Wire.Value.String (Logging.name level))))))
            (if (let (Std.Option.Some token) (.token options))
              (if (Progress.valid_token token)
                (set meta (Std.Map.put meta (~key Progress.key) (~value (Std.Clone.clone token))))
                (error (:mcp.client "Expected string or integer progressToken"))))
            (Std.Wire.Value.Object meta)))
        (_ (error (:mcp.client "Expected a metadata object")))))

    (fn notify ((state (at (global) Events.State)) (raw (at (global) Std.Wire.Value)))
      (returns Unit) (effects Deliver) (errors (:mcp.protocol String))
      (do
        (let options (.options state))
        (match (Std.Wire.Value.get raw "method")
          ((Std.Option.Some (Std.Wire.Value.String method)) (when (== method Logging.method))
            (if (let (Std.Option.Some minimum) (.level options))
              (do
                (let message (Logging.decode raw))
                (if (Logging.allows minimum (.level message))
                  (Deliver (Events.Event.Log message) raw)))))
          ((Std.Option.Some (Std.Wire.Value.String method)) (when (== method Progress.method))
            (if (let (Std.Option.Some token) (.token options))
              (do
                (let params (Std.Option.with_default (Std.Wire.Value.get raw "params") (~default Std.Wire.Value.Null)))
                ; Ignore late progress for a different request, including an ID of a different JSON type.
                (match (Std.Wire.Value.get params Progress.key)
                  ((Std.Option.Some other) (when (&& (Progress.valid_token other) (!= other token))) ())
                  (_
                    (do
                      (let update (Progress.decode raw token))
                      (if (Events.advance state update)
                        (Deliver (Events.Event.Progress update) raw))))))))
          (_ ()))))

    (fn decode ((state (at (global) Events.State)) (body Std.Bytes) (id Std.Wire.Value))
      (returns (at (global) (Std.Option Response.Incoming))) (effects Deliver) (errors (:mcp.protocol String))
      (decode_fields state (Response.fields body) id))

    (fn decode_fields
      ((state (at (global) Events.State)) (fields (at (global) (Std.Map String Std.Wire.Value))) (id Std.Wire.Value))
      (returns (at (global) (Std.Option Response.Incoming))) (effects Deliver) (errors (:mcp.protocol String))
      (match (Response.envelope fields id)
        (Response.Incoming.Notification
          (do (notify state (Std.Wire.Value.Object fields)) Std.Option.None))
        (reply (Std.Option.Some reply))))))
