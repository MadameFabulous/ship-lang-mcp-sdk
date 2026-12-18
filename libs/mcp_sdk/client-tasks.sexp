(mount Std)

(add
  (module ClientTasks
    (doc "July Tasks extension client. Only these requests declare the extension, so an ordinary call never becomes a task.")
    (type Outcome
      (doc "The server alone decides whether a call becomes a task.")
      (variant (Done ClientResult.Call) (Started TaskView.Created)))

    (fn supported ((discovery ClientResult.Discovery)) (returns Bool) (effects) (errors)
      (Tasks.enabled (.capabilities discovery)))

    ; About 24.8 days. Larger values would overflow the nanosecond clock and wake at once.
    (let max_ms 2147483647)

    (fn valid_positive_ms ((ms Int)) (returns Bool) (effects) (errors)
      (&& (> ms 0) (<= ms max_ms)))

    (fn check_poll ((min_poll_ms Int) (default_poll_ms Int))
      (returns Unit) (effects) (errors (:mcp.client String))
      (if (|| (Std.Bool.not (valid_positive_ms min_poll_ms)) (Std.Bool.not (valid_positive_ms default_poll_ms)))
        (error (:mcp.client "min_poll_ms and default_poll_ms must be between 1 and 2147483647"))))

    (fn deadline_of ((timeout_ms (Std.Option Int)))
      (returns (Std.Option Int)) (effects Std.Time.Clock.Service) (errors (:mcp.client String))
      (match timeout_ms
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some ms) (when (valid_positive_ms ms)) (Std.Option.Some (ClientPipe.after_ms ms)))
        (_ (error (:mcp.client "timeout_ms must be between 1 and 2147483647")))))

    (fn interval
      (doc "The server's suggested pause before the next poll, with a floor so a zero cannot make the client spin.")
      ((poll_ms (Std.Option Int)) (?min_poll_ms Int (= 50)) (?default_poll_ms Int (= 1000)))
      (returns Int) (effects) (errors)
      (do
        (let suggested (Std.Option.with_default poll_ms (~default default_poll_ms)))
        (let floored (if (< suggested min_poll_ms) min_poll_ms suggested))
        (if (> floored max_ms) max_ms floored)))

    (fn initial_delay
      (doc "Fetch immediately when a created task is already terminal or waiting for input; otherwise honor the poll interval.")
      ((created TaskView.Created) (?min_poll_ms Int (= 50)) (?default_poll_ms Int (= 1000)))
      (returns Int) (effects) (errors)
      (if (|| (TaskStatus.is_terminal (.status created)) (== (.status created) "input_required"))
        0
        (interval (.poll_ms created) ~min_poll_ms ~default_poll_ms)))

    (fn call_tool
      (doc "Ordinary input rounds finish before the server may answer with a task.")
      (types ('a Std.Wire.Encode) (effects 'e))
      ((session (at (local) (Client.Connection 'e))) (~name String) (~arguments 'a))
      (returns (at (global) Outcome)) (effects 'e) (errors Client.Errors)
      (do
        (let raw (Client.request session "tools/call" (Client.call_params name arguments) (~tasks true)))
        (if (== (Std.Wire.Value.get raw "resultType") (Std.Option.Some (Std.Wire.Value.String "task")))
          (Outcome.Started (TaskView.created raw))
          (Outcome.Done (ClientResult.call raw)))))

    (fn verb (types (effects 'e))
      ((session (at (local) (Client.Connection 'e))) (method String) (id String) (extra Inputs.Fields))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Client.Errors)
      (do
        (if (Std.Bool.not (TaskStatus.valid_id id)) (error (:mcp.client "Expected a non-empty task ID")))
        (Client.once session method
          (Std.Map.put extra (~key "taskId") (~value (Std.Wire.Value.String (Std.Clone.clone id)))) (~tasks true))))

    (fn get (types (effects 'e)) ((session (at (local) (Client.Connection 'e))) (~id String))
      (returns (at (global) TaskView.Task)) (effects 'e) (errors Client.Errors)
      (do
        (let task (TaskView.detail (verb session "tasks/get" id (Std.Map.empty))))
        (if (!= (.id task) id) (error (:mcp.protocol "Task snapshot has a different taskId")))
        task))

    (fn acknowledged ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors (:mcp.protocol String))
      (do (TaskView.acknowledged raw) raw))

    (fn update
      (doc "Answer outstanding inputRequests by key. The server ignores keys it is not waiting for.")
      (types (effects 'e))
      ((session (at (local) (Client.Connection 'e))) (~id String) (~responses Inputs.Fields))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Client.Errors)
      (acknowledged (verb session "tasks/update" id
        (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Clone.clone responses)))))))

    (fn cancel
      (doc "Signal intent only. The task may still reach another terminal status.")
      (types (effects 'e)) ((session (at (local) (Client.Connection 'e))) (~id String))
      (returns (at (global) Std.Wire.Value)) (effects 'e) (errors Client.Errors)
      (acknowledged (verb session "tasks/cancel" id (Std.Map.empty))))

    (fn outstanding ((round Inputs.Round) (answered (Std.Set String)))
      (returns (at (global) Inputs.Round)) (effects) (errors)
      (do
        (let (mut requests) (type (Std.Map String Inputs.Request)) (Std.Map.empty))
        (for (entry (Std.Map.entries (.requests round)))
          (if (Std.Bool.not (Std.Set.contains answered (.key entry)))
            (set requests (Std.Map.put requests (~key (Std.Clone.clone (.key entry))) (~value (Std.Clone.clone (.value entry)))))))
        (Inputs.Round .requests requests)))

    (fn settle_until
      (doc "Poll at the server's pace until a terminal status or monotonic nanosecond deadline. Each input key is answered once, because acknowledgments are eventually consistent. With a deadline, the last poll happens at or after it and may return an unfinished task.")
      (types (effects 'e))
      ((session (at (local) (Client.Connection 'e))) (~id String) (deadline (Std.Option Int))
        (?delay_ms Int (= 0)) (?min_poll_ms Int (= 50)) (?default_poll_ms Int (= 1000)))
      (returns (at (global) TaskView.Task)) (effects Std.Reactor.Service Std.Time.Clock.Service 'e) (errors Client.Errors)
      (do
        (if (Std.Bool.not (TaskStatus.valid_id id))
          (error (:mcp.client "Expected a non-empty task ID")))
        (if (|| (< delay_ms 0) (> delay_ms max_ms))
          (error (:mcp.client "delay_ms must be between 0 and 2147483647")))
        (check_poll min_poll_ms default_poll_ms)
        (let (mut answered) (type (Std.Set String)) (Std.Set.empty))
        (let (mut rounds) 0)
        (let (mut pause) delay_ms)
        (let (mut latest) (type (at (global) (Std.Option TaskView.Task))) Std.Option.None)
        (while (Std.Option.is_none latest)
          (let wake (ClientPipe.after_ms pause))
          (let last (match deadline
            ((Std.Option.Some limit) (<= limit wake))
            (Std.Option.None false)))
          (Std.Timer.sleep_until_ns (if last (Std.Option.with_default deadline (~default wake)) wake))
          (let task (get session ~id))
          (if (|| last (TaskView.terminal task))
            (set latest (Std.Option.Some task))
            (do
              (if (let (TaskView.State.InputRequired round) (.state task))
                (do
                  (let fresh (outstanding round answered))
                  (if (Std.Bool.not (Std.Map.is_empty (.requests fresh)))
                    (match (.inputs session)
                      (Std.Option.None (error (:mcp.input_required (.raw task))))
                      ((Std.Option.Some handler)
                        (do
                          (if (>= rounds (.max_rounds handler)) (error (:mcp.client "Exceeded input round limit")))
                          (set rounds (+ rounds 1))
                          (let replies (InputClient.answers handler fresh))
                          (for (entry (Std.Map.entries replies))
                            (set answered (Std.Set.add answered (Std.Clone.clone (.key entry)))))
                          (let _ (update session ~id (~responses replies)))))))))
              (set pause (interval (.poll_ms task) ~min_poll_ms ~default_poll_ms)))))
        (match latest
          ((Std.Option.Some task) task)
          (Std.Option.None (error (:mcp.protocol "Task polling ended without a snapshot"))))))

    (fn settle
      (doc "Poll at the server's pace until a terminal status. Each input key is answered once, because acknowledgments are eventually consistent. With timeout_ms, the last poll happens at the deadline and may return an unfinished task.")
      (types (effects 'e))
      ((session (at (local) (Client.Connection 'e))) (~id String)
        (?delay_ms Int (= 0)) (?timeout_ms Int) (?min_poll_ms Int (= 50)) (?default_poll_ms Int (= 1000)))
      (returns (at (global) TaskView.Task)) (effects Std.Reactor.Service Std.Time.Clock.Service 'e) (errors Client.Errors)
      (do
        (if (Std.Bool.not (TaskStatus.valid_id id))
          (error (:mcp.client "Expected a non-empty task ID")))
        (if (|| (< delay_ms 0) (> delay_ms max_ms))
          (error (:mcp.client "delay_ms must be between 0 and 2147483647")))
        (check_poll min_poll_ms default_poll_ms)
        (let deadline (deadline_of timeout_ms))
        (settle_until session ~id deadline ~delay_ms ~min_poll_ms ~default_poll_ms)))

    (fn run_tool
      (doc "Call a tool and return its result whether or not the server made it a task. A failed task is the JSON-RPC error of the call. Use call_tool and settle to keep the task ID across a timeout.")
      (types ('a Std.Wire.Encode) (effects 'e))
      ((session (at (local) (Client.Connection 'e))) (~name String) (~arguments 'a)
        (?timeout_ms Int) (?min_poll_ms Int (= 50)) (?default_poll_ms Int (= 1000)))
      (returns (at (global) ClientResult.Call)) (effects Std.Reactor.Service Std.Time.Clock.Service 'e) (errors Client.Errors)
      (do
        (check_poll min_poll_ms default_poll_ms)
        (let deadline (deadline_of timeout_ms))
        (match (call_tool session ~name ~arguments)
          ((Outcome.Done result) result)
          ((Outcome.Started created)
            (do
              (let delay_ms (initial_delay created ~min_poll_ms ~default_poll_ms))
              (let task (settle_until session (~id (.id created)) deadline ~delay_ms ~min_poll_ms ~default_poll_ms))
              (match (.state task)
                ((TaskView.State.Completed _) (TaskView.call task))
                ((TaskView.State.Failed err) (error (:mcp.rpc err)))
                (TaskView.State.Cancelled (error :mcp.cancelled))
                (_ (error :mcp.timeout))))))))))
