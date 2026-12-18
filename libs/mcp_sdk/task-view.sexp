(mount Std)

(add
  (module TaskView
    (doc "Typed views of July task results. Keep the original object for metadata and extensions.")
    (type State
      (doc "Only the fields a status allows are reachable. A completed result stays raw because any request type may create a task.")
      (variant Working (InputRequired Inputs.Round) (Completed Std.Wire.Value) (Failed Response.RpcError) Cancelled))

    (type Task
      (record
        (.id String)
        (.state State)
        (.message (Std.Option String))
        (.created_at String)
        (.updated_at String)
        (.ttl_ms (Std.Option Int))
        (.poll_ms (Std.Option Int))
        (.raw Std.Wire.Value)))

    (type Created
      (doc "The seed of a task. Fetch its inputs, result or error with ClientTasks.get.")
      (record
        (.id String)
        (.status String)
        (.message (Std.Option String) (= Std.Option.None))
        (.created_at String (= ""))
        (.updated_at String (= ""))
        (.ttl_ms (Std.Option Int))
        (.poll_ms (Std.Option Int))
        (.raw Std.Wire.Value)))

    (fn body
      (doc "Require the discriminator the Tasks extension mandates, then drop the result envelope.")
      ((raw Std.Wire.Value) (kind String))
      (returns (at (global) Inputs.Fields)) (effects) (errors (:mcp.protocol String))
      (match raw
        ((Std.Wire.Value.Object fields)
          (do
            (if (!= (Std.Map.get fields "resultType") (Std.Option.Some (Std.Wire.Value.String kind)))
              (error (:mcp.protocol (++ "Expected resultType " kind))))
            (match (Std.Map.get fields "_meta")
              ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Object _))) ())
              (_ (error (:mcp.protocol "Expected an object in result._meta"))))
            (Std.Clone.clone (Std.Map.remove (Std.Map.remove fields "_meta") "resultType"))))
        (_ (error (:mcp.protocol "Expected a result object")))))

    (fn text ((fields Inputs.Fields) (key String)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Map.get fields key)
        ((Std.Option.Some (Std.Wire.Value.String value)) (Std.Clone.clone value))
        (_ "")))

    (fn message ((fields Inputs.Fields)) (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (Std.Map.get fields "statusMessage")
        ((Std.Option.Some (Std.Wire.Value.String note)) (Std.Option.Some (Std.Clone.clone note)))
        (_ Std.Option.None)))

    (fn millis ((fields Inputs.Fields) (key String)) (returns (at (global) (Std.Option Int))) (effects) (errors)
      (match (Std.Map.get fields key)
        ((Std.Option.Some value)
          (match (Std.Wire.from_value value .a Int)
            (n (Std.Option.Some n))
            ((error _) Std.Option.None)))
        (Std.Option.None Std.Option.None)))

    (fn decode ((fields (at (global) Inputs.Fields)) (raw (at (global) Std.Wire.Value)))
      (returns (at (global) Task)) (effects) (errors (:mcp.protocol String))
      (do
        (TaskStatus.validate_fields fields)
        (let state
          (match (tuple (text fields "status") (Std.Map.get fields "inputRequests")
              (Std.Map.get fields "result") (Std.Map.get fields "error"))
            ((tuple "input_required" (Std.Option.Some (Std.Wire.Value.Object entries)) _ _)
              (match (Inputs.requests_from_fields (Std.Clone.clone entries))
                ((error (:mcp.params msg)) (error (:mcp.protocol msg)))
                (requests (State.InputRequired (Inputs.Round .requests requests)))))
            ((tuple "completed" _ (Std.Option.Some result) _) (State.Completed (Std.Clone.clone result)))
            ((tuple "failed" _ _ (Std.Option.Some err)) (State.Failed (Response.decode_error (Std.Clone.clone err))))
            ((tuple "cancelled" _ _ _) State.Cancelled)
            (_ State.Working)))
        (Task .id (text fields "taskId") .state state
          .message (message fields)
          .created_at (text fields "createdAt") .updated_at (text fields "lastUpdatedAt")
          .ttl_ms (millis fields "ttlMs") .poll_ms (millis fields "pollIntervalMs") .raw raw)))

    (fn created
      (doc "Decode a tools/call result with resultType task.")
      ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Created)) (effects) (errors (:mcp.protocol String))
      (do
        (let fields (body raw "task"))
        (let status (TaskStatus.validate_summary fields))
        (Created .id (text fields "taskId") .status status .message (message fields)
          .created_at (text fields "createdAt") .updated_at (text fields "lastUpdatedAt")
          .ttl_ms (millis fields "ttlMs") .poll_ms (millis fields "pollIntervalMs") .raw raw)))

    (fn detail
      (doc "Decode a tasks/get result.")
      ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Task)) (effects) (errors (:mcp.protocol String))
      (decode (body raw "complete") raw))

    (fn flat
      (doc "Decode the snapshot of a Subscriptions.Event.Task.")
      ((task (at (global) Std.Wire.Value)))
      (returns (at (global) Task)) (effects) (errors (:mcp.protocol String))
      (match task
        ((Std.Wire.Value.Object fields) (decode (Std.Clone.clone fields) task))
        (_ (error (:mcp.protocol "Expected DetailedTask object")))))

    (fn acknowledged
      (doc "Check a tasks/update or tasks/cancel result. The acknowledgment is eventually consistent.")
      ((raw Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.protocol String))
      (do (let _ (body raw "complete")) ()))

    (fn status ((task Task)) (returns (at (global) String)) (effects) (errors)
      (match (.state task)
        (State.Working "working")
        ((State.InputRequired _) "input_required")
        ((State.Completed _) "completed")
        ((State.Failed _) "failed")
        (State.Cancelled "cancelled")))

    (fn terminal ((task Task)) (returns Bool) (effects) (errors)
      (matches (.state task) (or (State.Completed _) (State.Failed _) State.Cancelled)))

    (fn call
      (doc "The tool result of a completed tools/call task. A tool failure is a result with is_error set.")
      ((task Task)) (returns (at (global) ClientResult.Call)) (effects) (errors (:mcp.protocol String))
      (match (.state task)
        ((State.Completed result)
          (match (ClientResult.call (Std.Clone.clone result))
            ((error (:mcp.input_required _)) (error (:mcp.protocol "A completed task cannot request input")))
            (value value)))
        (_ (error (:mcp.protocol "Task has no completed result")))))))
