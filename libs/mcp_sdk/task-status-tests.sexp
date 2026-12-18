(add
  (module TaskStatusTests
    (fn validate_rejected ((raw Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (TaskStatus.validate raw)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn must_validate ((raw Std.Wire.Value)) (returns Unit) (effects) (errors)
      (match (TaskStatus.validate raw)
        ((error (:mcp.protocol msg)) (Std.Defect.panic msg))
        (_ ())))

    (test "TaskStatus predicates and extractors validate opaque taskId and July statuses"
      (#expect (TaskStatus.valid_id "786512e2-9e0d-44bd-8f29-789f320fe840"))
      (#expect (TaskStatus.valid_id "1.hmac_token-abc/🚀"))
      (#expect (Std.Bool.not (TaskStatus.valid_id "")))

      (for (s ["working" "input_required" "completed" "failed" "cancelled"])
        (#expect (TaskStatus.valid_status s)))
      (for (bad ["" "pending" "WORKING" "canceled" "done"])
        (#expect (Std.Bool.not (TaskStatus.valid_status bad))))

      (#expect (Std.Bool.not (TaskStatus.is_terminal "working")))
      (#expect (Std.Bool.not (TaskStatus.is_terminal "input_required")))
      (#expect (TaskStatus.is_terminal "completed"))
      (#expect (TaskStatus.is_terminal "failed"))
      (#expect (TaskStatus.is_terminal "cancelled"))

      (#expect
        (== (TaskStatus.task_id (Std.Json.parse "{\"taskId\":\"t-1\",\"status\":\"working\"}"))
          (Std.Option.Some "t-1")))
      (#expect
        (== (TaskStatus.task_id (Std.Json.parse "{\"taskId\":\"\"}"))
          Std.Option.None))
      (#expect
        (== (TaskStatus.task_id (Std.Json.parse "{\"taskId\":123}"))
          Std.Option.None))
      (#expect (== (TaskStatus.task_id Std.Wire.Value.Null) Std.Option.None))

      (#expect
        (== (TaskStatus.status (Std.Json.parse "{\"status\":\"input_required\"}"))
          (Std.Option.Some "input_required")))
      (#expect
        (== (TaskStatus.status (Std.Json.parse "{\"status\":\"unknown\"}"))
          Std.Option.None)))

    (test "validate accepts all five July 2026 DetailedTask variants, optional fields, and extensions"
      (let valid_tasks
        ["{\"taskId\":\"t-work\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":null}"
         "{\"taskId\":\"t-work-full\",\"status\":\"working\",\"statusMessage\":\"Step 1 of 3\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00.123Z\",\"ttlMs\":0,\"pollIntervalMs\":0,\"vendor/trace\":\"abc\",\"extra\":{\"nested\":true}}"
         "{\"taskId\":\"t-max\",\"status\":\"working\",\"statusMessage\":\"\",\"createdAt\":\"2026-07-28T10:30:00+02:00\",\"lastUpdatedAt\":\"2026-07-28T10:31:00-05:00\",\"ttlMs\":9007199254740991,\"pollIntervalMs\":9007199254740991}"
         "{\"taskId\":\"t-input-form\",\"status\":\"input_required\",\"statusMessage\":\"Waiting for name\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":3600000,\"pollIntervalMs\":5000,\"inputRequests\":{\"name\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"form\",\"message\":\"Please enter your name.\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}}}}}"
         "{\"taskId\":\"t-input-mixed\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"roots\":{\"method\":\"roots/list\"},\"roots_meta\":{\"method\":\"roots/list\",\"params\":{\"_meta\":{\"vendor/k\":\"v\"}}},\"consent\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"url\",\"message\":\"Approve access\",\"url\":\"https://example.org/consent\"}},\"sample\":{\"method\":\"sampling/createMessage\",\"params\":{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"Summarize\"}}],\"maxTokens\":40}}},\"vendor/stage\":\"blocked\"}"
         "{\"taskId\":\"t-done\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:50:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":5000,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Hello, Luca!\"}],\"isError\":false}}"
         "{\"taskId\":\"t-done-tool-err\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:50:00Z\",\"ttlMs\":null,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Invalid input\"}],\"isError\":true,\"_meta\":{\"vendor/inner\":1},\"resultType\":\"complete\"},\"vendor/done\":true}"
         "{\"taskId\":\"t-done-empty\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:50:00Z\",\"ttlMs\":1000,\"result\":{}}"
         "{\"taskId\":\"t-fail\",\"status\":\"failed\",\"statusMessage\":\"API rate limit exceeded\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:40:00Z\",\"ttlMs\":3600000,\"error\":{\"code\":-32603,\"message\":\"API rate limit exceeded\"}}"
         "{\"taskId\":\"t-fail-data\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:40:00Z\",\"ttlMs\":null,\"error\":{\"code\":0,\"message\":\"\",\"data\":null,\"vendor/err\":1}}"
         "{\"taskId\":\"t-cancel\",\"status\":\"cancelled\",\"statusMessage\":\"User cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:35:00Z\",\"ttlMs\":60000,\"vendor/cancelledBy\":\"client\"}"])
      (for (json valid_tasks)
        (must_validate (Std.Json.parse json))))

    (test "validate rejects top-level _meta or resultType and invalid base Task fields"
      (for (bad_json
        ["null" "true" "42" "\"task\"" "[]" "{}"
         "{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"resultType\":\"complete\",\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"resultType\":\"task\",\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":123,\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"pending\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":1,\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"bad-date\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":123,\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":null,\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\"}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":-1}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":1.5}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":1.0}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":1e2}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":9007199254740992}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":\"60000\"}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"statusMessage\":null}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"statusMessage\":123}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":null}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":-1}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":1.5}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":9007199254740992}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":\"5000\"}"])
        (#expect (validate_rejected (Std.Json.parse bad_json)))))

    (test "validate enforces status-specific payloads and rejects cross-status payload fields"
      (for (bad_json
        ["{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":{}}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":-1,\"message\":\"x\"}}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}}"
         "{\"taskId\":\"t1\",\"status\":\"cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":{}}"
         "{\"taskId\":\"t1\",\"status\":\"cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":-1,\"message\":\"x\"}}"
         "{\"taskId\":\"t1\",\"status\":\"cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}}"
         "{\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":null}"
         "{\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":[]}"
         "{\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":\"ok\"}"
         "{\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":{},\"error\":{\"code\":-1,\"message\":\"x\"}}"
         "{\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":{},\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":null}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":-32603}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"message\":\"boom\"}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":1.5,\"message\":\"boom\"}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":\"-32603\",\"message\":\"boom\"}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":-32603,\"message\":42}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":-32603,\"message\":\"boom\"},\"result\":{}}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":-32603,\"message\":\"boom\"},\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":null}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":[]}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"\":{\"method\":\"roots/list\"}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":null}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"jsonrpc\":\"2.0\",\"method\":\"roots/list\"}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"id\":1,\"method\":\"roots/list\"}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"tools/call\",\"params\":{}}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"roots/list\",\"params\":null}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"form\",\"message\":\"Missing schema\"}}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"sampling/createMessage\",\"params\":{}}}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}},\"result\":{}}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}},\"error\":{\"code\":-1,\"message\":\"x\"}}"])
        (#expect (validate_rejected (Std.Json.parse bad_json)))))

    (test "TaskStatus and TaskView reject forbidden requestState in snapshots, notifications, and creation"
      (for (bad_snapshot
        ["{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"requestState\":\"tok\"}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"requestState\":\"\"}"
         "{\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"requestState\":null}"
         "{\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{\"r\":{\"method\":\"roots/list\"}},\"requestState\":\"tok\"}"
         "{\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":{},\"requestState\":\"tok\"}"
         "{\"taskId\":\"t1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":-32603,\"message\":\"boom\"},\"requestState\":\"tok\"}"
         "{\"taskId\":\"t1\",\"status\":\"cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"requestState\":\"tok\"}"])
        (let raw (Std.Json.parse bad_snapshot))
        (#expect (validate_rejected (Std.Clone.clone raw)))
        (#expect
          (match (TaskView.flat (Std.Clone.clone raw))
            ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
            (_ false)))
        (match raw
          ((Std.Wire.Value.Object fields)
            (do
              (#expect
                (match (TaskStatus.decode_notification_params (Std.Clone.clone fields))
                  ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
                  (_ false)))
              (let detail_raw (Std.Wire.Value.Object
                (Std.Map.put (Std.Clone.clone fields) (~key "resultType") (~value (Std.Wire.Value.String "complete")))))
              (#expect
                (match (TaskView.detail detail_raw)
                  ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
                  (_ false)))))
          (_ (#expect false))))

      (for (bad_created
        ["{\"resultType\":\"task\",\"taskId\":\"t1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"requestState\":\"tok\"}"
         "{\"resultType\":\"task\",\"taskId\":\"t1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"requestState\":\"\"}"
         "{\"resultType\":\"task\",\"taskId\":\"t1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"requestState\":null}"])
        (#expect
          (match (TaskView.created (Std.Json.parse bad_created))
            ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
            (_ false)))))))
