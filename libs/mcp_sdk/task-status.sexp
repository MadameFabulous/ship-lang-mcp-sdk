(mount Std)

(add
  (module TaskStatus
    (doc "Native MCP 2026-07-28 SEP-2663 DetailedTask wire validation and helpers.")

    (let safe_int_max 9007199254740991)

    (fn valid_id
      (doc "Return true when id is a valid opaque non-empty taskId.")
      ((id String)) (returns Bool) (effects) (errors)
      (Std.Bool.not (Std.String.is_empty id)))

    (fn valid_status
      (doc "Return true when status is one of the five July 2026 TaskStatus values.")
      ((status String)) (returns Bool) (effects) (errors)
      (matches status (or "working" "input_required" "completed" "failed" "cancelled")))

    (fn is_terminal
      (doc "Return true when status is completed, failed, or cancelled.")
      ((status String)) (returns Bool) (effects) (errors)
      (matches status (or "completed" "failed" "cancelled")))

    (fn task_id
      (doc "Extract a validated non-empty taskId from a DetailedTask wire object.")
      ((task Std.Wire.Value)) (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (Std.Wire.Value.get task "taskId")
        ((Std.Option.Some (Std.Wire.Value.String id))
          (if (valid_id id)
            (Std.Option.Some (Std.Clone.clone id))
            Std.Option.None))
        (_ Std.Option.None)))

    (fn status
      (doc "Extract a validated TaskStatus string from a DetailedTask wire object.")
      ((task Std.Wire.Value)) (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (Std.Wire.Value.get task "status")
        ((Std.Option.Some (Std.Wire.Value.String value))
          (if (valid_status value)
            (Std.Option.Some (Std.Clone.clone value))
            Std.Option.None))
        (_ Std.Option.None)))

    (fn check_non_empty_string ((fields (Std.Map String Std.Wire.Value)) (key String))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get fields key)
        ((Std.Option.Some (Std.Wire.Value.String text))
          (if (Std.String.is_empty text)
            (error (:mcp.protocol (++ "Expected non-empty string for " key)))))
        (Std.Option.None (error (:mcp.protocol (++ "Missing required task field " key))))
        (_ (error (:mcp.protocol (++ "Expected string for " key))))))

    (fn check_optional_string ((fields (Std.Map String Std.Wire.Value)) (key String))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get fields key)
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
        (_ (error (:mcp.protocol (++ "Expected string for " key))))))

    (fn check_non_neg_safe_int ((value Std.Wire.Value) (key String))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Wire.from_value value .a Int)
        (n
          (if (|| (< n 0) (> n safe_int_max))
            (error (:mcp.protocol (++ "Expected non-negative safe integer for " key)))))
        ((error _)
          (error (:mcp.protocol (++ "Expected integer for " key))))))

    (fn check_ttl_ms ((fields (Std.Map String Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get fields "ttlMs")
        (Std.Option.None (error (:mcp.protocol "Missing required task field ttlMs")))
        ((Std.Option.Some Std.Wire.Value.Null) ())
        ((Std.Option.Some value) (check_non_neg_safe_int value "ttlMs"))))

    (fn check_poll_interval_ms ((fields (Std.Map String Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get fields "pollIntervalMs")
        (Std.Option.None ())
        ((Std.Option.Some value) (check_non_neg_safe_int value "pollIntervalMs"))))

    (fn check_absent ((fields (Std.Map String Std.Wire.Value)) (key String) (state String))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (if (Std.Map.contains fields key)
        (error (:mcp.protocol
          (interpolate "Task with status \"" (hole state) "\" cannot contain " (hole key))))))

    (fn validate_input_requests ((raw Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.protocol String))
      (match raw
        ((Std.Wire.Value.Object entries)
          (do
            (if (Std.Map.contains entries "") (error (:mcp.protocol "Expected a nonempty input key")))
            (match (Inputs.check_round (Inputs.Round .requests (Inputs.requests_from_fields (Std.Clone.clone entries))))
              ((error (:mcp.params msg)) (error (:mcp.protocol msg)))
              (_ ()))))
        (_ (error (:mcp.protocol "Expected object for inputRequests")))))

    (fn check_time ((fields Inputs.Fields) (key String)) (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get fields key)
        ((Std.Option.Some (Std.Wire.Value.String value))
          (match (Std.Time.Instant.parse_rfc3339 value)
            ((error _) (error (:mcp.protocol (++ "Invalid timestamp in " key))))
            (_ ())))
        (_ (error (:mcp.protocol (++ "Expected timestamp in " key))))))

    (fn validate_summary
      (doc "Check the fields every task shape shares and return its status. A CreateTaskResult needs nothing more.")
      ((fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) String)) (effects) (errors (:mcp.protocol String))
      (do
        (if (Std.Map.contains fields "_meta")
          (error (:mcp.protocol "DetailedTask cannot contain top-level _meta")))
        (if (Std.Map.contains fields "resultType")
          (error (:mcp.protocol "DetailedTask cannot contain top-level resultType")))
        (if (Std.Map.contains fields "requestState")
          (error (:mcp.protocol "Task cannot contain requestState")))
        (check_non_empty_string fields "taskId")
        (check_time fields "createdAt")
        (check_time fields "lastUpdatedAt")
        (check_ttl_ms fields)
        (check_optional_string fields "statusMessage")
        (check_poll_interval_ms fields)
        (match (Std.Map.get fields "status")
          ((Std.Option.Some (Std.Wire.Value.String value))
            (if (valid_status value) (Std.Clone.clone value)
              (error (:mcp.protocol (++ "Invalid task status: " value)))))
          (Std.Option.None (error (:mcp.protocol "Missing required task field status")))
          (_ (error (:mcp.protocol "Expected string for status"))))))

    (fn validate_fields ((fields (Std.Map String Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (do
        (let state (validate_summary fields))
        (match state
          ((or "working" "cancelled")
            (do
              (check_absent fields "inputRequests" state)
              (check_absent fields "result" state)
              (check_absent fields "error" state)))
          ("input_required"
            (do
              (check_absent fields "result" state)
              (check_absent fields "error" state)
              (match (Std.Map.get fields "inputRequests")
                ((Std.Option.Some reqs) (validate_input_requests reqs))
                (Std.Option.None
                  (error (:mcp.protocol "Missing required inputRequests for input_required task"))))))
          ("completed"
            (do
              (check_absent fields "inputRequests" state)
              (check_absent fields "error" state)
              (match (Std.Map.get fields "result")
                ((Std.Option.Some (Std.Wire.Value.Object _)) ())
                (Std.Option.None
                  (error (:mcp.protocol "Missing required result object for completed task")))
                (_ (error (:mcp.protocol "Expected object for completed task result"))))))
          ("failed"
            (do
              (check_absent fields "inputRequests" state)
              (check_absent fields "result" state)
              (match (Std.Map.get fields "error")
                ((Std.Option.Some err_val)
                  (do
                    (let _ (Response.decode_error (Std.Clone.clone err_val)))
                    ()))
                (Std.Option.None
                  (error (:mcp.protocol "Missing required error object for failed task"))))))
          (_ (error (:mcp.protocol (++ "Invalid task status: " state)))))))

    (fn validate
      (doc "Validate a flat DetailedTask wire object without top-level _meta or resultType.")
      ((task Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.protocol String))
      (match task
        ((Std.Wire.Value.Object fields) (validate_fields fields))
        (_ (error (:mcp.protocol "Expected DetailedTask object")))))

    (fn decode_notification_params
      (doc "Strip params._meta, reject top-level resultType, validate DetailedTask, and return the flat task object.")
      ((params_fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors (:mcp.protocol String))
      (do
        (if (Std.Map.contains params_fields "resultType")
          (error (:mcp.protocol "Task notification params cannot contain resultType")))
        (let flat (Std.Map.remove params_fields "_meta"))
        (validate_fields flat)
        (Std.Clone.clone (Std.Wire.Value.Object flat))))))
