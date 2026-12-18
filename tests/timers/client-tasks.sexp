(mount Std)
(mount McpSdk)
(open McpSdk)
(open McpSdk.ClientTasksTests)

(add
  (module ClientTaskTimerTests
    (doc "Polling sleeps on Std.Timer, whose fiber checks Ship's interpreter denies. Run these natively.")

    (test "ClientTasks.get rejects mismatched taskId and propagates JSON-RPC errors"
      (let script (script_of [
        (ok_line 1 (task_json "complete" "wrong-id" "working" ""))
        (err_line 2 -32602 "Task not found" (~data "{\"taskId\":\"missing\"}"))
        (err_line 3 -32602 "Task has expired")
      ]))
      (let clock (Std.Timer.Virtual.new))
      (let ok
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (do
                (let mismatch
                  (match (ClientTasks.get session (~id "wanted-id"))
                    ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
                    (_ false)))
                (let get_rpc
                  (match (ClientTasks.get session (~id "missing"))
                    ((error (:mcp.rpc err))
                      (&& (== (.code err) -32602)
                        (&& (== (.message err) "Task not found")
                            (== (.data err) (Std.Option.Some (parse "{\"taskId\":\"missing\"}"))))))
                    (_ false)))
                (let wait_rpc
                  (match (ClientTasks.settle session (~id "expired"))
                    ((error (:mcp.rpc err))
                      (&& (== (.code err) -32602) (== (.message err) "Task has expired")))
                    (_ false)))
                (&& mismatch (&& get_rpc wait_rpc))))))))
      (#expect ok)
      (let sent (sent_requests script))
      (#expect (== (Std.Array.len sent) 3)))

    (test "ClientTasks.settle advances the virtual clock by delay, advertised, floored, and default intervals"
      (let script (script_of [
        (ok_line 1 (task_json "complete" "t-poll" "working" ",\"pollIntervalMs\":250"))
        (ok_line 2 (task_json "complete" "t-poll" "working" ",\"pollIntervalMs\":10"))
        (ok_line 3 (task_json "complete" "t-poll" "working" ""))
        (ok_line 4 (task_json "complete" "t-poll" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"finished\"}],\"isError\":false}"))
      ]))
      (let clock (Std.Timer.Virtual.new))
      (let task
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (ClientTasks.settle session (~id "t-poll") (~delay_ms 150)))))))
      (#expect (== (.id task) "t-poll"))
      (#expect (== (TaskView.status task) "completed"))
      (let call_res (TaskView.call task))
      (#expect (Std.Bool.not (.is_error call_res)))
      (#expect (== (Std.Array.len (.content call_res)) 1))
      ; 150ms delay + 250ms advertised + 50ms floor (raised from 10ms) + 1000ms default = 1450ms
      (#expect (>= (Std.Timer.Virtual.now_nanos clock) (* 1450 1000000)))
      (let sent (sent_requests script))
      (#expect (== (Std.Array.len sent) 4))
      (for (req sent)
        (#expect (== (req_method req) "tasks/get"))
        (#expect (has_tasks_capability req))))

    (test "ClientTasks.settle answers two keys in one tasks/update and skips already answered keys on later snapshots"
      (let first_inputs
        ",\"pollIntervalMs\":100,\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"},\"consent\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"url\",\"message\":\"Approve\",\"url\":\"https://example.org/ok\"}}}")
      (let repeat_only
        ",\"pollIntervalMs\":100,\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}}")
      (let repeat_plus_new
        ",\"pollIntervalMs\":100,\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"},\"confirm\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"url\",\"message\":\"Confirm\",\"url\":\"https://example.org/confirm\"}}}")
      (let script (script_of [
        (ok_line 1 (task_json "complete" "t-in" "input_required" first_inputs))
        (ok_line 2 "{\"resultType\":\"complete\"}")
        (ok_line 3 (task_json "complete" "t-in" "input_required" repeat_only))
        (ok_line 4 (task_json "complete" "t-in" "input_required" repeat_plus_new))
        (ok_line 5 "{\"resultType\":\"complete\"}")
        (ok_line 6 (task_json "complete" "t-in" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"isError\":false}"))
      ]))
      (let log (CallLog))
      (let handler (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true .url true)
          .answer (fn ((key String) (input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (do
              (set (.keys log) (Std.Array.push (.keys log) (Std.Clone.clone key)))
              (match input
                ((Inputs.Request.ListRoots _) (Roots.result [(Roots.Root .uri "file:///repo")]))
                ((Inputs.Request.Elicit _) (Elicitation.accept_url))
                (_ (error (:mcp.client "Unexpected input request"))))))))
      (let clock (Std.Timer.Virtual.new))
      (let task
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~inputs handler)
            (~use (fn ((session (at (local) Client.Session)))
              (ClientTasks.settle session (~id "t-in")))))))
      (#expect (== (TaskView.status task) "completed"))
      (#expect (== (Std.Array.len (.keys log)) 3))
      (for (expected_key ["ws" "consent" "confirm"])
        (#expect (Std.Array.any (.keys log) (~f (fn ((k String)) (== k expected_key))))))
      (let sent (sent_requests script))
      (#expect (== (Std.Array.len sent) 6))
      (#expect (== (req_method (Std.Array.at sent 0)) "tasks/get"))
      (#expect (== (req_method (Std.Array.at sent 1)) "tasks/update"))
      (#expect (== (req_method (Std.Array.at sent 2)) "tasks/get"))
      (#expect (== (req_method (Std.Array.at sent 3)) "tasks/get"))
      (#expect (== (req_method (Std.Array.at sent 4)) "tasks/update"))
      (#expect (== (req_method (Std.Array.at sent 5)) "tasks/get"))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 1)) "inputResponses")
        (Std.Option.Some (parse "{\"ws\":{\"roots\":[{\"uri\":\"file:///repo\"}]},\"consent\":{\"action\":\"accept\"}}"))))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 4)) "inputResponses")
        (Std.Option.Some (parse "{\"confirm\":{\"action\":\"accept\"}}")))))

    (test "ClientTasks.settle rejects input_required when handler is missing, undeclared, or returns an invalid answer"
      (let raw_no_handler
        (task_json "complete" "t-no-h" "input_required"
          ",\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}}"))
      (let script_no_handler (script_of [(ok_line 1 raw_no_handler)]))
      (let clock1 (Std.Timer.Virtual.new))
      (let missing_ok
        (provide (((Std.Timer.Virtual.Clock clock1)) ((Std.Timer.Virtual.VirtualReactor clock1))
            ((Std.Process.Memory script_no_handler) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (match (ClientTasks.settle session (~id "t-no-h"))
                ((error (:mcp.input_required snap)) (== snap (parse raw_no_handler)))
                (_ false)))))))
      (#expect missing_ok)
      (#expect (== (Std.Array.len (sent_requests script_no_handler)) 1))

      (let raw_undeclared
        (task_json "complete" "t-cap" "input_required"
          ",\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"},\"consent\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"url\",\"message\":\"Approve\",\"url\":\"https://example.org/ok\"}}}"))
      (let script_undeclared (script_of [(ok_line 1 raw_undeclared)]))
      (let cap_log (CallLog))
      (let roots_only (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (do
              (set (.keys cap_log) (Std.Array.push (.keys cap_log) (Std.Clone.clone key)))
              (Roots.result [])))))
      (let clock2 (Std.Timer.Virtual.new))
      (let undeclared_ok
        (provide (((Std.Timer.Virtual.Clock clock2)) ((Std.Timer.Virtual.VirtualReactor clock2))
            ((Std.Process.Memory script_undeclared) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~inputs roots_only)
            (~use (fn ((session (at (local) Client.Session)))
              (match (ClientTasks.settle session (~id "t-cap"))
                ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
                (_ false)))))))
      (#expect undeclared_ok)
      (#expect (== (Std.Array.len (.keys cap_log)) 0))
      (#expect (== (Std.Array.len (sent_requests script_undeclared)) 1))

      (let raw_bad_answer
        (task_json "complete" "t-bad" "input_required"
          ",\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}}"))
      (let script_bad_answer (script_of [(ok_line 1 raw_bad_answer)]))
      (let bad_handler (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((_key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (parse "{\"roots\":[{\"uri\":\"https://not-a-file-uri\"}]}"))))
      (let clock3 (Std.Timer.Virtual.new))
      (let bad_answer_ok
        (provide (((Std.Timer.Virtual.Clock clock3)) ((Std.Timer.Virtual.VirtualReactor clock3))
            ((Std.Process.Memory script_bad_answer) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~inputs bad_handler)
            (~use (fn ((session (at (local) Client.Session)))
              (match (ClientTasks.settle session (~id "t-bad"))
                ((error (:mcp.client msg)) (Std.Bool.not (Std.String.is_empty msg)))
                (_ false)))))))
      (#expect bad_answer_ok)
      (#expect (== (Std.Array.len (sent_requests script_bad_answer)) 1)))

    (test "ClientTasks.settle with timeout_ms returns a non-terminal snapshot without sleeping past the deadline"
      (let script (script_of [
        (ok_line 1 (task_json "complete" "t-timeout" "working" ",\"statusMessage\":\"step 1\",\"pollIntervalMs\":200"))
        (ok_line 2 (task_json "complete" "t-timeout" "working" ",\"statusMessage\":\"step 2\",\"pollIntervalMs\":500"))
        (ok_line 3 (task_json "complete" "t-timeout" "working" ",\"statusMessage\":\"at deadline\",\"pollIntervalMs\":500"))
      ]))
      (let clock (Std.Timer.Virtual.new))
      (let task
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (ClientTasks.settle session (~id "t-timeout") (~timeout_ms 350)))))))
      (#expect (== (.id task) "t-timeout"))
      (#expect (Std.Bool.not (TaskView.terminal task)))
      (#expect (== (.state task) TaskView.State.Working))
      (#expect (== (.message task) (Std.Option.Some "at deadline")))
      (#expect (<= (Std.Timer.Virtual.now_nanos clock) (* 350 1000000)))
      (#expect (== (Std.Array.len (sent_requests script)) 3)))

    (test "ClientTasks.supported and run_tool handle capability discovery and terminal task states"
      (let with_tasks (ClientResult.discovery (parse
        "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}},\"cacheScope\":\"private\",\"ttlMs\":0}")))
      (let without_tasks (ClientResult.discovery (parse
        "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{},\"cacheScope\":\"private\",\"ttlMs\":0}")))
      (#expect (ClientTasks.supported with_tasks))
      (#expect (Std.Bool.not (ClientTasks.supported without_tasks)))

      (let script (script_of [
        (ok_line 1 (task_json "task" "t-run-ok" "completed" ""))
        (ok_line 2 (task_json "complete" "t-run-ok" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ready\"}],\"isError\":false}"))
        (ok_line 3 (task_json "task" "t-run-fail" "working" ",\"pollIntervalMs\":50"))
        (ok_line 4 (task_json "complete" "t-run-fail" "failed"
          ",\"error\":{\"code\":-32603,\"message\":\"worker failed\"}"))
        (ok_line 5 (task_json "task" "t-run-cancel" "working" ",\"pollIntervalMs\":50"))
        (ok_line 6 (task_json "complete" "t-run-cancel" "cancelled" ""))
      ]))
      (let clock (Std.Timer.Virtual.new))
      (let ok
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (do
                (let done_call (ClientTasks.run_tool session (~name "go") (~arguments (Args .n 1))))
                (let failed_ok
                  (match (ClientTasks.run_tool session (~name "fail") (~arguments (Args .n 2)))
                    ((error (:mcp.rpc err))
                      (&& (== (.code err) -32603) (== (.message err) "worker failed")))
                    (_ false)))
                (let cancelled_ok
                  (match (ClientTasks.run_tool session (~name "stop") (~arguments (Args .n 3)))
                    ((error :mcp.cancelled) true)
                    (_ false)))
                (&& (== (Std.Array.len (.content done_call)) 1)
                  (&& failed_ok cancelled_ok))))))))
      (#expect ok)
      (#expect (== (Std.Array.len (sent_requests script)) 6)))

    (test "ClientTasks.settle rejects delays and deadlines the clock cannot hold before sending anything"
      (let script (script_of []))
      (let clock (Std.Timer.Virtual.new))
      (let ok
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (do
                (let (mut rejected) 0)
                (for (ms [0 -1 2147483648])
                  (match (ClientTasks.settle session (~id "t") (~timeout_ms ms))
                    ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                    (_ ()))
                  (match (ClientTasks.settle session (~id "t") (~min_poll_ms ms))
                    ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                    (_ ()))
                  (match (ClientTasks.settle session (~id "t") (~default_poll_ms ms))
                    ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                    (_ ())))
                (match (ClientTasks.settle session (~id "t") (~delay_ms 2147483648))
                  ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                  (_ ()))
                (match (ClientTasks.settle session (~id "") (~delay_ms 500))
                  ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                  (_ ()))
                (== rejected 11)))))))
      (#expect ok)
      (#expect (== (Std.Timer.Virtual.now_nanos clock) 0))
      (#expect (Std.Array.is_empty (sent_requests script))))

    (test "ClientTasks.run_tool validates timeout and poll settings before sending anything"
      (let script (script_of []))
      (let clock (Std.Timer.Virtual.new))
      (let ok
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (do
                (let (mut rejected) 0)
                (for (ms [0 -1 2147483648])
                  (match (ClientTasks.run_tool session (~name "go") (~arguments (Args .n 1)) (~timeout_ms ms))
                    ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                    (_ ()))
                  (match (ClientTasks.run_tool session (~name "go") (~arguments (Args .n 1)) (~min_poll_ms ms))
                    ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                    (_ ()))
                  (match (ClientTasks.run_tool session (~name "go") (~arguments (Args .n 1)) (~default_poll_ms ms))
                    ((error (:mcp.client _)) (set rejected (+ rejected 1)))
                    (_ ())))
                (== rejected 9)))))))
      (#expect ok)
      (#expect (== (Std.Timer.Virtual.now_nanos clock) 0))
      (#expect (Std.Array.is_empty (sent_requests script))))

    (test "ClientTasks.run_tool counts creation time against timeout_ms"
      ; Case 1: creation spends 200ms during a pre-task input round; timeout_ms=350 allows only 150ms more
      (let script1 (script_of [
        (ok_line 1 "{\"resultType\":\"input_required\",\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}},\"requestState\":\"pre\"}")
        (ok_line 2 (task_json "task" "t-create-budget" "working" ",\"pollIntervalMs\":500"))
        (ok_line 3 (task_json "complete" "t-create-budget" "working" ",\"pollIntervalMs\":500"))
      ]))
      (let clock1 (Std.Timer.Virtual.new))
      (let slow_handler1 (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((_key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (do
              (set (.now_ns clock1) (+ (.now_ns clock1) (* 200 1000000)))
              (Roots.result [])))))
      (let timed_out1
        (provide (((Std.Timer.Virtual.Clock clock1)) ((Std.Timer.Virtual.VirtualReactor clock1))
            ((Std.Process.Memory script1) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~inputs slow_handler1)
            (~use (fn ((session (at (local) Client.Session)))
              (match (ClientTasks.run_tool session (~name "slow") (~arguments (Args .n 1)) (~timeout_ms 350))
                ((error :mcp.timeout) true)
                (_ false)))))))
      (#expect timed_out1)
      (#expect (== (Std.Timer.Virtual.now_nanos clock1) (* 350 1000000)))
      (#expect (== (Std.Array.len (sent_requests script1)) 3))

      ; Case 2: creation spends 200ms with timeout_ms=150; final poll happens with 0 additional sleep
      (let script2 (script_of [
        (ok_line 1 "{\"resultType\":\"input_required\",\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}},\"requestState\":\"pre\"}")
        (ok_line 2 (task_json "task" "t-create-over" "working" ",\"pollIntervalMs\":500"))
        (ok_line 3 (task_json "complete" "t-create-over" "working" ",\"pollIntervalMs\":500"))
      ]))
      (let clock2 (Std.Timer.Virtual.new))
      (let slow_handler2 (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((_key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (do
              (set (.now_ns clock2) (+ (.now_ns clock2) (* 200 1000000)))
              (Roots.result [])))))
      (let timed_out2
        (provide (((Std.Timer.Virtual.Clock clock2)) ((Std.Timer.Virtual.VirtualReactor clock2))
            ((Std.Process.Memory script2) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~inputs slow_handler2)
            (~use (fn ((session (at (local) Client.Session)))
              (match (ClientTasks.run_tool session (~name "slow") (~arguments (Args .n 2)) (~timeout_ms 150))
                ((error :mcp.timeout) true)
                (_ false)))))))
      (#expect timed_out2)
      (#expect (== (Std.Timer.Virtual.now_nanos clock2) (* 200 1000000)))
      (#expect (== (Std.Array.len (sent_requests script2)) 3)))

    (test "ClientTasks.run_tool passes min_poll_ms and default_poll_ms consistently to initial and subsequent polls"
      (let script (script_of [
        (ok_line 1 (task_json "task" "t-poll-cfg" "working" ",\"pollIntervalMs\":5"))
        (ok_line 2 (task_json "complete" "t-poll-cfg" "working" ""))
        (ok_line 3 (task_json "complete" "t-poll-cfg" "working" ",\"pollIntervalMs\":0"))
        (ok_line 4 (task_json "complete" "t-poll-cfg" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}],\"isError\":false}"))
      ]))
      (let clock (Std.Timer.Virtual.new))
      (let res
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (ClientTasks.run_tool session (~name "poll") (~arguments (Args .n 1))
                (~min_poll_ms 10) (~default_poll_ms 120)))))))
      (#expect (== (Std.Array.len (.content res)) 1))
      ; 10ms (from 5 floored to 10) + 120ms (absent -> default 120) + 10ms (0 floored to 10) = 140ms
      (#expect (== (Std.Timer.Virtual.now_nanos clock) (* 140 1000000)))
      (#expect (== (Std.Array.len (sent_requests script)) 4)))

    (test "ClientTasks.run_tool fetches immediately when creation is already input_required"
      ; With handler: fetches tasks/get at t=0 (ignoring pollIntervalMs=10000), answers, completes after 50ms
      (let script_with_handler (script_of [
        (ok_line 1 (task_json "task" "t-imm-in" "input_required" ",\"pollIntervalMs\":10000"))
        (ok_line 2 (task_json "complete" "t-imm-in" "input_required"
          ",\"pollIntervalMs\":50,\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}}"))
        (ok_line 3 "{\"resultType\":\"complete\"}")
        (ok_line 4 (task_json "complete" "t-imm-in" "completed"
          ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"answered\"}],\"isError\":false}"))
      ]))
      (let handler (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((_key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (Roots.result [(Roots.Root .uri "file:///repo")]))))
      (let clock1 (Std.Timer.Virtual.new))
      (let res
        (provide (((Std.Timer.Virtual.Clock clock1)) ((Std.Timer.Virtual.VirtualReactor clock1))
            ((Std.Process.Memory script_with_handler) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~inputs handler)
            (~use (fn ((session (at (local) Client.Session)))
              (ClientTasks.run_tool session (~name "ask") (~arguments (Args .n 1))))))))
      (#expect (== (Std.Array.len (.content res)) 1))
      (#expect (== (Std.Timer.Virtual.now_nanos clock1) (* 50 1000000)))
      (#expect (== (Std.Array.len (sent_requests script_with_handler)) 4))

      ; Without handler: fetches tasks/get at t=0 and surfaces :mcp.input_required immediately
      (let raw_input
        (task_json "complete" "t-imm-no-h" "input_required"
          ",\"pollIntervalMs\":10000,\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}}"))
      (let script_no_handler (script_of [
        (ok_line 1 (task_json "task" "t-imm-no-h" "input_required" ",\"pollIntervalMs\":10000"))
        (ok_line 2 raw_input)
      ]))
      (let clock2 (Std.Timer.Virtual.new))
      (let surfaced
        (provide (((Std.Timer.Virtual.Clock clock2)) ((Std.Timer.Virtual.VirtualReactor clock2))
            ((Std.Process.Memory script_no_handler) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (match (ClientTasks.run_tool session (~name "ask") (~arguments (Args .n 2)))
                ((error (:mcp.input_required snap)) (== snap (parse raw_input)))
                (_ false)))))))
      (#expect surfaced)
      (#expect (== (Std.Timer.Virtual.now_nanos clock2) 0))
      (#expect (== (Std.Array.len (sent_requests script_no_handler)) 2)))))
