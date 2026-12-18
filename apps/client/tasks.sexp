(mount Std)
(mount McpSdk)

(add
  (module TaskCommand
    (doc "One --task verb per invocation. The task ID on stdout lets a later invocation resume.")
    (let verbs "Expected --task call TOOL JSON, start TOOL JSON, get ID, wait ID, update ID JSON or cancel ID")
    (type Verb
      (variant (Call String Std.Wire.Value) (Start String Std.Wire.Value) (Get String) (Wait String)
        (Update String McpSdk.Inputs.Fields) (Cancel String)))

    (fn object ((json String) (what String)) (returns (at (global) McpSdk.Inputs.Fields)) (effects) (errors (:mcp.client String))
      (match (Std.Json.parse json)
        ((Std.Wire.Value.Object fields) fields)
        (_ (error (:mcp.client (++ "Expected a JSON object of " what))))
        ((error _) (error (:mcp.client (++ "Invalid JSON for " what))))))

    (fn parse
      (doc "Read the verb and its operands after --task. Return the index of the server target.")
      ((args (at (global) (Std.Array String))) (index Int))
      (returns (at (global) (tuple Verb Int))) (effects) (errors (:mcp.client String))
      (do
        (let n (Std.Array.len args))
        (if (< (- n index) 3) (error (:mcp.client verbs)))
        (let name (Std.Array.at args (+ index 1)))
        (let first (Std.Array.at args (+ index 2)))
        (match name
          ((or "get" "wait" "cancel")
            (tuple (match name ("get" (Verb.Get first)) ("wait" (Verb.Wait first)) (_ (Verb.Cancel first))) (+ index 3)))
          ((or "call" "start" "update")
            (do
              (if (< (- n index) 4) (error (:mcp.client verbs)))
              (let fields (object (Std.Array.at args (+ index 3)) (if (== name "update") "input responses" "arguments")))
              (tuple
                (match name
                  ("update" (Verb.Update first fields))
                  ("call" (Verb.Call first (Std.Wire.Value.Object fields)))
                  (_ (Verb.Start first (Std.Wire.Value.Object fields))))
                (+ index 4))))
          (_ (error (:mcp.client verbs))))))

    (fn waits ((verb Verb)) (returns Bool) (effects) (errors)
      (matches verb (or (Verb.Call _ _) (Verb.Wait _))))

    (fn show ((raw Std.Wire.Value))
      (returns Unit) (effects Std.Console.Service) (errors (:mcp.client String))
      (match (Std.Json.encode raw)
        ; A waiting caller needs the task ID before the result exists.
        (text (do (Std.Console.Service.print text) (Std.Console.Service.flush)))
        ((error _) (error (:mcp.client "Cannot print JSON result")))))

    (fn index_tools
      (doc "Learn header annotations before calling by name, as --call does.")
      (types (effects 'e)) ((session (at (local) (McpSdk.Client.Connection 'e))))
      (returns Unit) (effects 'e) (errors McpSdk.Client.Errors)
      (do
        (let (mut cursor) (.next_cursor (McpSdk.Client.list_tools session)))
        (let (mut pages) 1)
        (while (Std.Option.is_some cursor)
          (if (>= pages 100) (error (:mcp.client "Stopped after 100 list pages")))
          (set pages (+ pages 1))
          (set cursor (.next_cursor (McpSdk.Client.list_tools session (?cursor cursor)))))))

    (fn settle
      (doc "Print the last snapshot, then fail unless the task completed.")
      (types (effects 'e))
      ((session (at (local) (McpSdk.Client.Connection 'e))) (id String) (delay_ms Int)
        (deadline (Std.Option Int)) (wait_ms (Std.Option Int)) (tool Bool))
      (returns Unit) (effects Std.Console.Service Std.Reactor.Service Std.Time.Clock.Service 'e) (errors McpSdk.Client.Errors)
      (match (McpSdk.ClientTasks.settle_until session ~id deadline ~delay_ms)
        ((error (:mcp.input_required raw))
          (do
            (show raw)
            (error (:mcp.client "The task requested input. Use --inputs to review each request and supply a JSON answer, or answer with --task update"))))
        (task
          (do
            (show (.raw task))
            (match (.state task)
              ((McpSdk.TaskView.State.Completed _)
                (if tool (do (let _ (McpSdk.TaskView.call task)) ())))
              ((McpSdk.TaskView.State.Failed err)
                (error (:mcp.client (interpolate "Task failed: MCP error " (hole (.code err)) ": " (hole (.message err))))))
              (McpSdk.TaskView.State.Cancelled (error (:mcp.client "Task was cancelled")))
              (_
                (error (:mcp.client (interpolate "Task is still " (hole (McpSdk.TaskView.status task)) " after "
                  (hole (Std.Option.with_default wait_ms (~default 0))) " ms. Resume with --task wait " (hole (.id task)))))))))))

    (fn run (types (effects 'e))
      ((session (at (local) (McpSdk.Client.Connection 'e))) (discovery McpSdk.ClientResult.Discovery)
        (verb Verb) (wait_ms (Std.Option Int)))
      (returns Unit) (effects Std.Console.Service Std.Reactor.Service Std.Time.Clock.Service 'e) (errors McpSdk.Client.Errors)
      (match verb
        ((or (Verb.Call name args) (Verb.Start name args))
          (do
            (if (Std.Bool.not (Std.Map.contains (.capabilities discovery) "tools"))
              (error (:mcp.client "Server does not advertise tools")))
            (let _ (McpSdk.ClientTasks.deadline_of wait_ms))
            (index_tools session)
            (let deadline (McpSdk.ClientTasks.deadline_of wait_ms))
            (match (McpSdk.ClientTasks.call_tool session ~name (~arguments args))
              ((McpSdk.ClientTasks.Outcome.Done result) (show (.raw result)))
              ((McpSdk.ClientTasks.Outcome.Started created)
                (do
                  (show (.raw created))
                  (if (matches verb (Verb.Call _ _))
                    (settle session (.id created) (McpSdk.ClientTasks.initial_delay created) deadline wait_ms true)))))))
        (other
          (do
            (if (Std.Bool.not (McpSdk.ClientTasks.supported discovery))
              (error (:mcp.client (++ "Server does not advertise " McpSdk.Tasks.extension))))
            (match other
              ((Verb.Get id) (show (.raw (McpSdk.ClientTasks.get session ~id))))
              ((Verb.Wait id) (settle session id 0 (McpSdk.ClientTasks.deadline_of wait_ms) wait_ms false))
              ((Verb.Update id responses)
                (show (McpSdk.ClientTasks.update session ~id ~responses)))
              (_
                (if (let (Verb.Cancel id) other)
                  (show (McpSdk.ClientTasks.cancel session ~id)))))))))))
