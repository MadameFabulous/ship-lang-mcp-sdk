(mount Std)

(add
  (module TaskViewTests
    (fn parse ((text String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.parse text)
        (value value)
        ((error _) (Std.Defect.panic (++ "Invalid test JSON: " text)))))

    (fn put_field ((raw Std.Wire.Value) (key String) (value Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match raw
        ((Std.Wire.Value.Object fields)
          (Std.Wire.Value.Object
            (Std.Map.put (Std.Clone.clone fields) (~key (Std.Clone.clone key)) (~value (Std.Clone.clone value)))))
        (_ (Std.Defect.panic "Expected object in put_field"))))

    (fn detail_wrap ((flat Std.Wire.Value)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (put_field flat "resultType" (Std.Wire.Value.String "complete")))

    (fn created_wrap ((flat Std.Wire.Value)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (put_field flat "resultType" (Std.Wire.Value.String "task")))

    (fn base_json ((id String) (status String) (extra String))
      (returns (at (global) String)) (effects) (errors)
      (interpolate "{\"taskId\":\"" (hole id) "\",\"status\":\"" (hole status)
        "\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000"
        (hole extra) "}"))

    (fn created_rejected ((raw Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (TaskView.created raw)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn detail_rejected ((raw Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (TaskView.detail raw)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn flat_rejected ((raw Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (TaskView.flat raw)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn ack_rejected ((raw Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (TaskView.acknowledged raw)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn call_rejected ((task TaskView.Task)) (returns Bool) (effects) (errors)
      (match (TaskView.call task)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn must_detail ((raw Std.Wire.Value)) (returns (at (global) TaskView.Task)) (effects) (errors)
      (match (TaskView.detail (Std.Clone.clone raw))
        (task task)
        ((error (:mcp.protocol msg)) (Std.Defect.panic msg))))

    (fn must_flat ((raw Std.Wire.Value)) (returns (at (global) TaskView.Task)) (effects) (errors)
      (match (TaskView.flat (Std.Clone.clone raw))
        (task task)
        ((error (:mcp.protocol msg)) (Std.Defect.panic msg))))

    (fn must_created ((raw Std.Wire.Value)) (returns (at (global) TaskView.Created)) (effects) (errors)
      (match (TaskView.created (Std.Clone.clone raw))
        (seed seed)
        ((error (:mcp.protocol msg)) (Std.Defect.panic msg))))

    (test "TaskView.detail and flat decode all five statuses, optional fields, and result _meta"
      (let working_min
        (parse "{\"taskId\":\"t-work-min\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":null}"))
      (let w_flat (must_flat working_min))
      (let w_detail_raw (put_field (detail_wrap working_min) "_meta" (parse "{\"vendor/trace\":\"abc\"}")))
      (let w_detail (must_detail w_detail_raw))
      (for (task [w_flat w_detail])
        (#expect (== (.id task) "t-work-min"))
        (#expect (== (.state task) TaskView.State.Working))
        (#expect (== (.message task) Std.Option.None))
        (#expect (== (.created_at task) "2026-07-28T10:30:00Z"))
        (#expect (== (.updated_at task) "2026-07-28T10:31:00Z"))
        (#expect (== (.ttl_ms task) Std.Option.None))
        (#expect (== (.poll_ms task) Std.Option.None))
        (#expect (== (TaskView.status task) "working"))
        (#expect (Std.Bool.not (TaskView.terminal task))))
      (#expect (== (.raw w_flat) working_min))
      (#expect (== (.raw w_detail) w_detail_raw))

      (let working_full
        (parse (base_json "t-work-full" "working" ",\"statusMessage\":\"Step 2 of 3\",\"pollIntervalMs\":2500")))
      (for (task [(must_flat working_full) (must_detail (detail_wrap working_full))])
        (#expect (== (.message task) (Std.Option.Some "Step 2 of 3")))
        (#expect (== (.ttl_ms task) (Std.Option.Some 60000)))
        (#expect (== (.poll_ms task) (Std.Option.Some 2500))))

      (let input_flat
        (parse (base_json "t-input" "input_required"
          ",\"statusMessage\":\"Need workspace\",\"pollIntervalMs\":500,\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"},\"ok\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"url\",\"message\":\"Approve\",\"url\":\"https://example.org/ok\"}}}")))
      (for (task [(must_flat input_flat) (must_detail (detail_wrap input_flat))])
        (#expect (== (TaskView.status task) "input_required"))
        (#expect (Std.Bool.not (TaskView.terminal task)))
        (#expect (== (.message task) (Std.Option.Some "Need workspace")))
        (#expect
          (match (.state task)
            ((TaskView.State.InputRequired round)
              (&& (== (.state round) Std.Option.None)
                (&& (== (Std.Map.len (.requests round)) 2)
                  (&& (Std.Map.contains (.requests round) "ws")
                      (Std.Map.contains (.requests round) "ok")))))
            (_ false))))

      (let completed_flat
        (parse (base_json "t-done" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}],\"isError\":false}")))
      (let expected_res (parse "{\"content\":[{\"type\":\"text\",\"text\":\"done\"}],\"isError\":false}"))
      (for (task [(must_flat completed_flat) (must_detail (detail_wrap completed_flat))])
        (#expect (== (TaskView.status task) "completed"))
        (#expect (TaskView.terminal task))
        (#expect (== (.state task) (TaskView.State.Completed expected_res))))

      (let failed_flat
        (parse (base_json "t-fail" "failed"
          ",\"statusMessage\":\"Upstream failed\",\"error\":{\"code\":-32603,\"message\":\"Boom\",\"data\":{\"retry\":false}}")))
      (let expected_err (Response.RpcError .code -32603 .message "Boom"
        .data (Std.Option.Some (parse "{\"retry\":false}"))))
      (for (task [(must_flat failed_flat) (must_detail (detail_wrap failed_flat))])
        (#expect (== (TaskView.status task) "failed"))
        (#expect (TaskView.terminal task))
        (#expect (== (.state task) (TaskView.State.Failed expected_err))))

      (let failed_null_data
        (parse (base_json "t-fail-null" "failed"
          ",\"error\":{\"code\":-32000,\"message\":\"Err\",\"data\":null}")))
      (#expect
        (== (.state (must_flat failed_null_data))
          (TaskView.State.Failed (Response.RpcError .code -32000 .message "Err"
            .data (Std.Option.Some Std.Wire.Value.Null)))))

      (let cancelled_flat
        (parse (base_json "t-cancel" "cancelled" ",\"statusMessage\":\"Stopped\"")))
      (for (task [(must_flat cancelled_flat) (must_detail (detail_wrap cancelled_flat))])
        (#expect (== (TaskView.status task) "cancelled"))
        (#expect (TaskView.terminal task))
        (#expect (== (.state task) TaskView.State.Cancelled))
        (#expect (== (.message task) (Std.Option.Some "Stopped")))))

    (test "TaskView.created decodes all five statuses without status-specific payloads"
      (for (status ["working" "input_required" "completed" "failed" "cancelled"])
        (let raw (created_wrap (parse (base_json (++ "t-" status) status ""))))
        (let seed (must_created raw))
        (#expect (== (.id seed) (++ "t-" status)))
        (#expect (== (.status seed) status))
        (#expect (== (.ttl_ms seed) (Std.Option.Some 60000)))
        (#expect (== (.poll_ms seed) Std.Option.None))
        (#expect (== (.raw seed) raw)))

      (let full_raw
        (parse "{\"resultType\":\"task\",\"_meta\":{\"vendor/seed\":true},\"taskId\":\"t-null-ttl\",\"status\":\"working\",\"statusMessage\":\"Queued\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:30:00Z\",\"ttlMs\":null,\"pollIntervalMs\":750}"))
      (let full (must_created full_raw))
      (#expect (== (.id full) "t-null-ttl"))
      (#expect (== (.message full) (Std.Option.Some "Queued")))
      (#expect (== (.created_at full) "2026-07-28T10:30:00Z"))
      (#expect (== (.updated_at full) "2026-07-28T10:30:00Z"))
      (#expect (== (.status full) "working"))
      (#expect (== (.ttl_ms full) Std.Option.None))
      (#expect (== (.poll_ms full) (Std.Option.Some 750)))
      (#expect (== (.raw full) full_raw)))

    (test "TaskView.acknowledged accepts complete acknowledgements and rejects invalid shapes"
      (for (valid [
          "{\"resultType\":\"complete\"}"
          "{\"resultType\":\"complete\",\"_meta\":{\"vendor/ok\":1}}"
        ])
        (#expect
          (match (TaskView.acknowledged (parse valid))
            ((error _) false)
            (_ true))))
      (for (invalid [
          "null" "[]" "\"complete\"" "{}"
          "{\"resultType\":\"task\"}"
          "{\"resultType\":\"input_required\"}"
          "{\"resultType\":null}"
          "{\"resultType\":1}"
          "{\"resultType\":\"complete\",\"_meta\":null}"
          "{\"resultType\":\"complete\",\"_meta\":[]}"
          "{\"resultType\":\"complete\",\"_meta\":\"bad\"}"
        ])
        (#expect (ack_rejected (parse invalid)))))

    (test "TaskView rejects wrong or missing resultType and invalid base fields across decoders"
      (let valid_working (parse (base_json "t-1" "working" "")))
      (for (bad_created [
          valid_working
          (put_field valid_working "resultType" (Std.Wire.Value.String "complete"))
          (put_field valid_working "resultType" (Std.Wire.Value.String "input_required"))
          (put_field valid_working "resultType" Std.Wire.Value.Null)
          (put_field (created_wrap valid_working) "_meta" (parse "123"))
          (parse "null")
          (parse "[]")
        ])
        (#expect (created_rejected bad_created)))

      (for (bad_detail [
          valid_working
          (put_field valid_working "resultType" (Std.Wire.Value.String "task"))
          (put_field valid_working "resultType" (Std.Wire.Value.String "input_required"))
          (put_field valid_working "resultType" Std.Wire.Value.Null)
          (put_field (detail_wrap valid_working) "_meta" (parse "null"))
          (put_field (detail_wrap valid_working) "_meta" (parse "[]"))
          (parse "null")
          (parse "[]")
        ])
        (#expect (detail_rejected bad_detail)))

      (for (bad_flat [
          (detail_wrap valid_working)
          (created_wrap valid_working)
          (put_field valid_working "_meta" (parse "{}"))
          (parse "null")
          (parse "[]")
        ])
        (#expect (flat_rejected bad_flat)))

      (for (bad_base [
          "{\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":123,\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"status\":\"pending\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"status\":\"WORKING\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\"}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":-1}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":1.5}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":1.0}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":\"60000\"}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":-1}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":2.5}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":null}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"bad-date\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"not-rfc3339\",\"ttlMs\":60000}"
          "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"statusMessage\":123}"
        ])
        (let item (parse bad_base))
        (#expect (flat_rejected item))
        (#expect (detail_rejected (detail_wrap item)))
        (#expect (created_rejected (created_wrap item)))))

    (test "TaskView rejects invalid status-specific payloads in detail and flat"
      (for (bad_detail [
          (base_json "t1" "completed" "")
          (base_json "t1" "completed" ",\"result\":null")
          (base_json "t1" "completed" ",\"result\":[]")
          (base_json "t1" "completed" ",\"result\":\"ok\"")
          (base_json "t1" "completed" ",\"result\":{},\"error\":{\"code\":-1,\"message\":\"x\"}")
          (base_json "t1" "completed" ",\"result\":{},\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}")
          (base_json "t1" "failed" "")
          (base_json "t1" "failed" ",\"error\":null")
          (base_json "t1" "failed" ",\"error\":{}")
          (base_json "t1" "failed" ",\"error\":{\"code\":-32603}")
          (base_json "t1" "failed" ",\"error\":{\"message\":\"boom\"}")
          (base_json "t1" "failed" ",\"error\":{\"code\":1.5,\"message\":\"boom\"}")
          (base_json "t1" "failed" ",\"error\":{\"code\":\"-32603\",\"message\":\"boom\"}")
          (base_json "t1" "failed" ",\"error\":{\"code\":-32603,\"message\":42}")
          (base_json "t1" "failed" ",\"error\":{\"code\":-32603,\"message\":\"boom\"},\"result\":{}")
          (base_json "t1" "failed" ",\"error\":{\"code\":-32603,\"message\":\"boom\"},\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}")
          (base_json "t1" "working" ",\"result\":{}")
          (base_json "t1" "working" ",\"error\":{\"code\":-1,\"message\":\"x\"}")
          (base_json "t1" "working" ",\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}")
          (base_json "t1" "cancelled" ",\"result\":{}")
          (base_json "t1" "cancelled" ",\"error\":{\"code\":-1,\"message\":\"x\"}")
          (base_json "t1" "cancelled" ",\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}")
          (base_json "t1" "input_required" "")
          (base_json "t1" "input_required" ",\"inputRequests\":null")
          (base_json "t1" "input_required" ",\"inputRequests\":[]")
          (base_json "t1" "input_required" ",\"inputRequests\":{}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"\":{\"method\":\"roots/list\"}}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"id\":1,\"method\":\"roots/list\"}}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"jsonrpc\":\"2.0\",\"method\":\"roots/list\"}}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"method\":\"tools/call\",\"params\":{}}}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"method\":\"roots/list\",\"params\":null}}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"form\",\"message\":\"No schema\"}}}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"method\":\"sampling/createMessage\",\"params\":{}}}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}},\"result\":{}")
          (base_json "t1" "input_required" ",\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}},\"error\":{\"code\":-1,\"message\":\"x\"}")
        ])
        (let item (parse bad_detail))
        (#expect (flat_rejected item))
        (#expect (detail_rejected (detail_wrap item)))))

    (test "TaskView.call extracts tool results including isError and rejects non-completed or malformed results"
      (let ok_task
        (must_flat (parse (base_json "t-ok" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"42\"}],\"structuredContent\":{\"sum\":42},\"isError\":false}"))))
      (let ok_call (TaskView.call ok_task))
      (#expect (Std.Bool.not (.is_error ok_call)))
      (#expect (== (Std.Array.len (.content ok_call)) 1))
      (#expect (== (.structured_content ok_call) (Std.Option.Some (parse "{\"sum\":42}"))))

      (let err_task
        (must_flat (parse (base_json "t-tool-err" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Invalid input\"}],\"isError\":true}"))))
      (let err_call (TaskView.call err_task))
      (#expect (.is_error err_call))
      (#expect (== (Std.Array.len (.content err_call)) 1))

      (for (non_completed [
          (base_json "t-w" "working" "")
          (base_json "t-i" "input_required" ",\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}")
          (base_json "t-f" "failed" ",\"error\":{\"code\":-32603,\"message\":\"boom\"}")
          (base_json "t-c" "cancelled" "")
        ])
        (#expect (call_rejected (must_flat (parse non_completed)))))

      (for (bad_result [
          "{}"
          "{\"content\":[{\"type\":\"text\"}]}"
          "{\"content\":[],\"isError\":0}"
          "{\"resultType\":\"input_required\",\"requestState\":\"opaque\"}"
          "{\"resultType\":\"task\",\"content\":[]}"
        ])
        (let task (must_flat (parse (base_json "t-bad-res" "completed" (++ ",\"result\":" bad_result)))))
        (#expect (call_rejected task))))))
