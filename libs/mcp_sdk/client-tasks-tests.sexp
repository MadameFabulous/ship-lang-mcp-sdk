(mount Std)

(add
  (module ClientTasksTests
    (type Args (record (.n Int)))

    (type CallLog
      (meta (derive None))
      (record (.keys (mut (at (global) (Std.Array String))) (= (Std.Array.empty)))))

    (fn parse ((text String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.parse text)
        (value value)
        ((error _) (Std.Defect.panic (++ "Invalid test JSON: " text)))))

    (fn script_of ((lines (Std.Array String))) (returns (at (global) Std.Process.Script)) (effects) (errors)
      (do
        (let buf (Std.String.Buf.new))
        (for (line lines)
          (Std.String.Buf.push buf line)
          (Std.String.Buf.push buf "\n"))
        (Std.Process.Script.of_entries
          [(Std.Process.Script.entry (Std.String.to_bytes (Std.String.Buf.take buf)) b"" 0)])))

    (fn ok_line ((id Int) (result_json String)) (returns (at (global) String)) (effects) (errors)
      (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole (Std.Int.to_string id)) ",\"result\":" (hole result_json) "}"))

    (fn err_line ((id Int) (code Int) (message String) (?data String))
      (returns (at (global) String)) (effects) (errors)
      (do
        (let tail
          (match data
            (Std.Option.None "")
            ((Std.Option.Some raw) (++ ",\"data\":" raw))))
        (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole (Std.Int.to_string id))
          ",\"error\":{\"code\":" (hole (Std.Int.to_string code))
          ",\"message\":\"" (hole message) "\"" (hole tail) "}}")))

    (fn task_json ((kind String) (id String) (status String) (extra String))
      (returns (at (global) String)) (effects) (errors)
      (interpolate "{\"resultType\":\"" (hole kind) "\",\"taskId\":\"" (hole id)
        "\",\"status\":\"" (hole status)
        "\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000"
        (hole extra) "}"))

    (fn sent_requests ((script Std.Process.Script))
      (returns (at (global) (Std.Array Std.Wire.Value))) (effects) (errors)
      (do
        (let child (Std.Array.at (Std.Process.Script.spawned script) 0))
        (if (Std.Bool.not (.closed child)) (Std.Defect.panic "Expected child process to be closed"))
        (let text (Std.Option.with_default (Std.Bytes.to_utf8 (.stdin child)) (~default "")))
        (let parts (Std.String.split text (~on "\n")))
        (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
        (for (part parts)
          (if (Std.Bool.not (Std.String.is_empty part))
            (Std.Array.Buf.push out (parse part))))
        (Std.Array.Buf.take out)))

    (fn req_method ((req Std.Wire.Value)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Wire.Value.get req "method")
        ((Std.Option.Some (Std.Wire.Value.String m)) (Std.Clone.clone m))
        (_ "")))

    (fn req_id ((req Std.Wire.Value)) (returns Int) (effects) (errors)
      (match (Std.Wire.Value.get req "id")
        ((Std.Option.Some value)
          (match (Std.Wire.from_value value .a Int)
            (n n)
            ((error _) -1)))
        (_ -1)))

    (fn req_params ((req Std.Wire.Value)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Option.with_default (Std.Wire.Value.get req "params") (~default Std.Wire.Value.Null)))

    (fn has_tasks_capability ((req Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Std.Wire.Value.get (req_params req) "_meta")
        ((Std.Option.Some meta)
          (match (Std.Wire.Value.get meta Protocol.capabilities_key)
            ((Std.Option.Some caps)
              (match (Std.Wire.Value.get caps "extensions")
                ((Std.Option.Some exts)
                  (== (Std.Wire.Value.get exts Tasks.extension)
                    (Std.Option.Some (Std.Wire.Value.Object (Std.Map.empty)))))
                (_ false)))
            (_ false)))
        (_ false)))

    (test "ClientTasks.call_tool distinguishes Done from Started, declares capability per request, and keeps IDs increasing"
      (let script (script_of [
        (ok_line 1 "{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\"plain\"}]}")
        (ok_line 2 "{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}],\"isError\":false}")
        (ok_line 3 (task_json "task" "task-42" "working" ",\"pollIntervalMs\":200"))
        (ok_line 4 (task_json "complete" "task-42" "working" ",\"statusMessage\":\"running\""))
        (ok_line 5 "{\"resultType\":\"complete\"}")
        (ok_line 6 "{\"resultType\":\"complete\"}")
      ]))
      (let clock (Std.Timer.Virtual.new))
      (let ok
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (do
                (let plain (Client.call_tool session (~name "echo") (~arguments (Args .n 1))))
                (let done_ok
                  (match (ClientTasks.call_tool session (~name "fast") (~arguments (Args .n 2)))
                    ((ClientTasks.Outcome.Done res)
                      (&& (Std.Bool.not (.is_error res)) (== (Std.Array.len (.content res)) 1)))
                    (_ false)))
                (let started_ok
                  (match (ClientTasks.call_tool session (~name "slow") (~arguments (Args .n 3)))
                    ((ClientTasks.Outcome.Started seed)
                      (&& (== (.id seed) "task-42")
                        (&& (== (.status seed) "working")
                            (== (.poll_ms seed) (Std.Option.Some 200)))))
                    (_ false)))
                (let got (ClientTasks.get session (~id "task-42")))
                (let upd_ack (ClientTasks.update session (~id "task-42")
                  (~responses (Std.Map (=> "ws" (Roots.result []))))))
                (let can_ack (ClientTasks.cancel session (~id "task-42")))
                (&& (== (Std.Array.len (.content plain)) 1)
                  (&& done_ok
                    (&& started_ok
                      (&& (== (.id got) "task-42")
                        (&& (== (.state got) TaskView.State.Working)
                          (&& (== upd_ack (parse "{\"resultType\":\"complete\"}"))
                              (== can_ack (parse "{\"resultType\":\"complete\"}"))))))))))))))
      (#expect ok)
      (let sent (sent_requests script))
      (#expect (== (Std.Array.len sent) 6))
      (let (mut i) 0)
      (while (< i 6)
        (#expect (== (req_id (Std.Array.at sent i)) (+ i 1)))
        (set i (+ i 1)))
      (#expect (== (req_method (Std.Array.at sent 0)) "tools/call"))
      (#expect (Std.Bool.not (has_tasks_capability (Std.Array.at sent 0))))
      (let (mut j) 1)
      (while (< j 6)
        (#expect (has_tasks_capability (Std.Array.at sent j)))
        (set j (+ j 1)))
      (#expect (== (req_method (Std.Array.at sent 1)) "tools/call"))
      (#expect (== (req_method (Std.Array.at sent 2)) "tools/call"))
      (#expect (== (req_method (Std.Array.at sent 3)) "tasks/get"))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 3)) "taskId")
        (Std.Option.Some (Std.Wire.Value.String "task-42"))))
      (#expect (== (req_method (Std.Array.at sent 4)) "tasks/update"))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 4)) "taskId")
        (Std.Option.Some (Std.Wire.Value.String "task-42"))))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 4)) "inputResponses")
        (Std.Option.Some (parse "{\"ws\":{\"roots\":[]}}"))))
      (#expect (== (req_method (Std.Array.at sent 5)) "tasks/cancel"))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 5)) "taskId")
        (Std.Option.Some (Std.Wire.Value.String "task-42"))))
      (for (req sent)
        (#expect (!= (req_method req) "notifications/cancelled"))))

    (test "ClientTasks.call_tool resolves ordinary input_required rounds before returning Started"
      (let script (script_of [
        (ok_line 1 "{\"resultType\":\"input_required\",\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}},\"requestState\":\"pre-task\"}")
        (ok_line 2 (task_json "task" "t-after-input" "working" ""))
      ]))
      (let handler (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((_key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (Roots.result [(Roots.Root .uri "file:///work")]))))
      (let clock (Std.Timer.Virtual.new))
      (let started_id
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~inputs handler)
            (~use (fn ((session (at (local) Client.Session)))
              (match (ClientTasks.call_tool session (~name "build") (~arguments (Args .n 7)))
                ((ClientTasks.Outcome.Started seed) (.id seed))
                (_ "")))))))
      (#expect (== started_id "t-after-input"))
      (let sent (sent_requests script))
      (#expect (== (Std.Array.len sent) 2))
      (#expect (has_tasks_capability (Std.Array.at sent 0)))
      (#expect (has_tasks_capability (Std.Array.at sent 1)))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 1)) "requestState")
        (Std.Option.Some (Std.Wire.Value.String "pre-task"))))
      (#expect (== (Std.Wire.Value.get (req_params (Std.Array.at sent 1)) "inputResponses")
        (Std.Option.Some (parse "{\"ws\":{\"roots\":[{\"uri\":\"file:///work\"}]}}")))))

    (test "ClientTasks.interval applies the floor, the default and a ceiling the nanosecond clock can hold"
      (#expect (== (ClientTasks.interval (Std.Option.Some 250)) 250))
      (#expect (== (ClientTasks.interval (Std.Option.Some 0)) 50))
      (#expect (== (ClientTasks.interval Std.Option.None) 1000))
      (#expect (== (ClientTasks.interval (Std.Option.Some 5) (~min_poll_ms 1)) 5))
      (#expect (== (ClientTasks.interval Std.Option.None (~default_poll_ms 20) (~min_poll_ms 1)) 20))
      (#expect (== (ClientTasks.interval (Std.Option.Some 9007199254740991)) 2147483647))
      (#expect (== (ClientTasks.interval (Std.Option.Some 10) (~min_poll_ms 2147483648)) 2147483647)))

    (test "ClientTasks.initial_delay returns 0 for terminal and input_required creation and honors poll settings for working"
      (for (status ["input_required" "completed" "failed" "cancelled"])
        (let created (TaskView.created (parse (task_json "task" "t-imm" status ",\"pollIntervalMs\":10000"))))
        (#expect (== (ClientTasks.initial_delay created) 0))
        (#expect (== (ClientTasks.initial_delay created (~min_poll_ms 25) (~default_poll_ms 200)) 0)))
      (let work_low (TaskView.created (parse (task_json "task" "t-low" "working" ",\"pollIntervalMs\":5"))))
      (#expect (== (ClientTasks.initial_delay work_low) 50))
      (#expect (== (ClientTasks.initial_delay work_low (~min_poll_ms 10) (~default_poll_ms 200)) 10))
      (let work_none (TaskView.created (parse (task_json "task" "t-none" "working" ""))))
      (#expect (== (ClientTasks.initial_delay work_none) 1000))
      (#expect (== (ClientTasks.initial_delay work_none (~min_poll_ms 10) (~default_poll_ms 200)) 200)))

    (test "ClientTasks.call_tool and get reject forbidden requestState in task creation and snapshots"
      (let script (script_of [
        (ok_line 1 (task_json "task" "t-bad-create" "working" ",\"requestState\":\"tok\""))
        (ok_line 2 (task_json "complete" "t-bad-get" "input_required"
          ",\"inputRequests\":{\"ws\":{\"method\":\"roots/list\"}},\"requestState\":\"tok\""))
      ]))
      (let clock (Std.Timer.Virtual.new))
      (let ok
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server")
            (~use (fn ((session (at (local) Client.Session)))
              (do
                (let bad_create
                  (match (ClientTasks.call_tool session (~name "go") (~arguments (Args .n 1)))
                    ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
                    (_ false)))
                (let bad_get
                  (match (ClientTasks.get session (~id "t-bad-get"))
                    ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
                    (_ false)))
                (&& bad_create bad_get)))))))
      (#expect ok)
      (#expect (== (Std.Array.len (sent_requests script)) 2)))))
