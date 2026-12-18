(mount Std)

(add
  (module Progress
    (doc "Native MCP 2026-07-28 notifications/progress codec and validation helpers.")

    (let key "progressToken")
    (let method "notifications/progress")

    (type Update
      (doc "MCP progress notification payload carrying current progress, optional total, and optional message.")
      (record
        (.progress Std.Float)
        (.total (Std.Option Std.Float) (= Std.Option.None))
        (.message (Std.Option String) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Update)))

    (fn format_token ((token Std.Wire.Value)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Json.encode token)
        (text text)
        ((error _) "<invalid-token>")))

    (fn number_value ((value Std.Float)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Number (Std.Float.literal value)))

    (fn parse_finite_number ((value Std.Wire.Value) (label String))
      (returns Std.Float) (effects) (errors (:mcp.protocol String))
      (match value
        ((Std.Wire.Value.Number _)
          (match (Std.Wire.from_value value .a Std.Float)
            (n
              (if (Std.Float.is_finite n)
                n
                (error (:mcp.protocol (interpolate "Expected a finite number for " (hole label))))))
            ((error _)
              (error (:mcp.protocol (interpolate "Expected a finite number for " (hole label)))))))
        (_ (error (:mcp.protocol (interpolate "Expected a number for " (hole label)))))))

    (fn valid_token
      (doc "Check whether token is a valid MCP ProgressToken (opaque string or JSON integer).")
      ((token Std.Wire.Value)) (returns Bool) (effects) (errors)
      (Protocol.valid_id token))

    (fn valid
      (doc "Validate finite progress, optional finite total, and strict increase over previous progress.")
      ((previous (Std.Option Std.Float)) (update Update)) (returns Bool) (effects) (errors)
      (do
        (let progress (.progress update))
        (let total_ok
          (match (.total update)
            (Std.Option.None true)
            ((Std.Option.Some total) (Std.Float.is_finite total))))
        (let order_ok
          (match previous
            (Std.Option.None true)
            ((Std.Option.Some prev)
              (&& (Std.Float.is_finite prev)
                  (Std.Float.numeric_greater progress prev)))))
        (&& (Std.Float.is_finite progress) (&& total_ok order_ok))))

    (fn notification
      (doc "Encode a full JSON-RPC 2.0 notifications/progress envelope for a valid token and update.")
      ((token Std.Wire.Value) (update Update))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let base
          (Std.Map
            (=> key (Std.Clone.clone token))
            (=> "progress" (number_value (.progress update)))))
        (let with_total
          (match (.total update)
            (Std.Option.None base)
            ((Std.Option.Some total)
              (Std.Map.put base (~key "total") (~value (number_value total))))))
        (let params
          (match (.message update)
            (Std.Option.None with_total)
            ((Std.Option.Some text)
              (Std.Map.put with_total (~key "message")
                (~value (Std.Wire.Value.String (Std.Clone.clone text)))))))
        (Std.Wire.Value.Object
          (Std.Map
            (=> "jsonrpc" (Std.Wire.Value.String Std.JsonRpc.version))
            (=> "method" (Std.Wire.Value.String method))
            (=> "params" (Std.Wire.Value.Object params))))))

    (fn check_token ((params_fields (Std.Map String Std.Wire.Value)) (expected Std.Wire.Value))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get params_fields key)
        (Std.Option.None (error (:mcp.protocol "Missing params.progressToken")))
        ((Std.Option.Some actual)
          (if (Std.Bool.not (valid_token actual))
            (error (:mcp.protocol "Invalid progressToken: expected string or integer"))
            (if (!= actual expected)
              (error (:mcp.protocol
                (interpolate "Mismatched progressToken: expected " (hole (format_token expected))
                  ", got " (hole (format_token actual))))))))))

    (fn decode
      (doc "Strictly validate and decode a full JSON-RPC 2.0 notifications/progress envelope correlated to expected.")
      ((raw Std.Wire.Value) (expected Std.Wire.Value))
      (returns (at (global) Update)) (effects) (errors (:mcp.protocol String))
      (do
        (if (Std.Bool.not (valid_token expected))
          (error (:mcp.protocol "Expected progress token must be a string or integer")))
        (let params_fields (Response.request_notification raw method))
        (check_token params_fields expected)
        (let progress
          (match (Std.Map.get params_fields "progress")
            (Std.Option.None (error (:mcp.protocol "Missing params.progress")))
            ((Std.Option.Some value) (parse_finite_number value "params.progress"))))
        (let total
          (match (Std.Map.get params_fields "total")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some value) (Std.Option.Some (parse_finite_number value "params.total")))))
        (let message
          (match (Std.Map.get params_fields "message")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String text))
              (Std.Option.Some (Std.Clone.clone text)))
            (_ (error (:mcp.protocol "Expected string params.message")))))
        (Update .progress progress .total total .message message)))))
