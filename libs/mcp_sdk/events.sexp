(mount Std)

(add
  (module Events
    (doc "Log and progress notifications live only for one request and its response stream.")
    (type Options
      (record
        (.level (Std.Option Logging.Level) (= Std.Option.None))
        (.token (Std.Option Std.Wire.Value) (= Std.Option.None))))

    (type Event (variant (Log Logging.Message) (Progress Progress.Update)))
    (effect Emit ((event (at (global) Event))) (returns Unit))

    (fn log ((level Logging.Level) (data Std.Wire.Value) (?logger String))
      (returns Unit) (effects Emit) (errors)
      (Emit (Event.Log (Logging.Message .level (Std.Clone.clone level)
        .data (Std.Clone.clone data) .logger (Std.Clone.clone logger)))))

    (fn progress ((value Std.Float) (?total Std.Float) (?message String))
      (returns Unit) (effects Emit) (errors)
      (Emit (Event.Progress (Progress.Update .progress value .total total .message (Std.Clone.clone message)))))

    (fn parse ((meta (Std.Map String Std.Wire.Value)))
      (returns (at (global) Options)) (effects) (errors (:mcp.params String))
      (do
        (let level
          (match (Std.Map.get meta Logging.key)
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String value))
              (match (Logging.parse value)
                (Std.Option.None (error (:mcp.params "Unknown io.modelcontextprotocol/logLevel")))
                (known (Std.Clone.clone known))))
            (_ (error (:mcp.params "Expected io.modelcontextprotocol/logLevel string")))))
        (let token (Std.Map.get meta Progress.key))
        (if (let (Std.Option.Some value) token)
          (if (Std.Bool.not (Progress.valid_token value))
            (error (:mcp.params "Expected string or integer progressToken"))))
        (Options .level level .token (Std.Clone.clone token))))

    (fn enabled ((options Options)) (returns Bool) (effects) (errors)
      (|| (Std.Option.is_some (.level options)) (Std.Option.is_some (.token options))))

    (let default_limit 256)

    (type State (meta (derive None))
      (record
        (.options (at (global) Options))
        (.previous (mut (Std.Option Std.Float)) (= Std.Option.None))
        (.remaining (mut Int) (= default_limit))))

    (fn start ((request Protocol.Request) (logging Bool) (?limit Int (= default_limit)))
      (returns (at (global) State)) (effects) (errors)
      (do
        (let options
          (match (Std.Wire.Value.get (.params request) "_meta")
            ((Std.Option.Some (Std.Wire.Value.Object meta))
              (match (parse meta)
                ((error _) (Options))
                (opts opts)))
            (_ (Options))))
        (State .remaining limit .options (if logging options (with options .level Std.Option.None)))))

    (fn advance ((state (at (global) State)) (update Progress.Update)) (returns Bool) (effects) (errors)
      (if (Progress.valid (.previous state) update)
        (do (set (.previous state) (Std.Option.Some (.progress update))) true)
        false))

    (fn notification
      (doc "Filter at the emission site, before writing anything to the transport.")
      ((state (at (global) State)) (event Event))
      (returns (at (global) (Std.Option Std.Wire.Value))) (effects) (errors)
      (if (<= (.remaining state) 0) Std.Option.None
        (do
          (let options (.options state))
          (let frame
            (match event
              ((Event.Log message)
                (match (.level options)
                  ((Std.Option.Some minimum) (when (Logging.allows minimum (.level message)))
                    (Std.Option.Some (Logging.notification message)))
                  (_ Std.Option.None)))
              ((Event.Progress update)
                (match (.token options)
                  ((Std.Option.Some token) (when (advance state update))
                    (Std.Option.Some (Progress.notification token update)))
                  (_ Std.Option.None)))))
          (if (Std.Option.is_some frame) (set (.remaining state) (- (.remaining state) 1)))
          frame)))))
