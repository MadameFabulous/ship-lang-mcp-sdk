(mount Std)
(mount JsonSchema)
(mount Mcp)
(mount McpSdk)

(add
  (module Jobs
    (doc "Local examples of scheduled tool results. Confirmation only records an answer and never deletes files.")
    (type Compute (meta (JsonSchema.Schema true)) (record (.seconds Int) (.label String)))
    (type File (meta (JsonSchema.Schema true)) (record (.filename String)))

    (fn unavailable ((_ctx Catalog.State)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult.error_text "This tool requires the tasks extension"))

    (fn tools () (returns (at (global) (Std.Array (Mcp.Tool Catalog.State (effects McpSdk.Events.Emit)))))
      [
        (Mcp.tool (~name "slow_compute") (~description "Return a label after a delay of up to 60 seconds")
          (~handle (fn ((input Compute) (_ctx Catalog.State))
            (if (== (.seconds input) 0) (Mcp.ToolResult.text (.label input))
              (Mcp.ToolResult.error_text "Use zero seconds for synchronous execution")))))
        (Mcp.tool_no_args (~name "failing_job") (~description "Return a tool error after a delay") (~handle unavailable))
        (Mcp.tool_no_args (~name "protocol_error_job") (~description "Demonstrate a failed task") (~handle unavailable))
        (Mcp.tool (~name "confirm_delete") (~description "Simulate a file deletion confirmation")
          (~handle (fn ((_input File) (ctx Catalog.State)) (unavailable ctx))))
        (Mcp.tool_no_args (~name "multi_input") (~description "Collect two independent confirmations") (~handle unavailable))
        (Mcp.tool_no_args (~name "test_tool_with_task") (~description "Ask for a name before scheduling a greeting") (~handle unavailable))
      ])

    (fn report ((answers McpSdk.Inputs.Fields)) (returns (at (global) Mcp.ToolResult))
      (errors (:mcp.internal String))
      (match (Std.Json.encode (Std.Wire.Value.Object answers))
        ((error _) (error (:mcp.internal "Could not serialize answers")))
        (text (Mcp.ToolResult.text text))))

    ; Use the same finish function on first scheduling and recovery. Keep only the inputs the job needs.
    (fn restore ((tool String) (state Std.Wire.Value))
      (returns (at (global) (Std.Option McpSdk.Tasks.Job)))
      (match (tuple tool state)
        ((tuple "slow_compute" (Std.Wire.Value.String label))
          (do
            (let reply (Std.Clone.clone label))
            (Std.Option.Some (McpSdk.Tasks.Job .finish (fn ((_answers McpSdk.Inputs.Fields)) (Mcp.ToolResult.text reply))))))
        ((tuple "test_tool_with_task" (Std.Wire.Value.Object answers))
          (do
            (let saved (Std.Clone.clone answers))
            (Std.Option.Some (McpSdk.Tasks.Job .finish (fn ((_pending McpSdk.Inputs.Fields)) (report saved))))))
        ((tuple (or "confirm_delete" "multi_input") Std.Wire.Value.Null) (Std.Option.Some (McpSdk.Tasks.Job .finish report)))
        ((tuple "failing_job" Std.Wire.Value.Null)
          (Std.Option.Some (McpSdk.Tasks.Job .finish (fn ((_answers McpSdk.Inputs.Fields)) (Mcp.ToolResult.error_text "Job rejected")))))
        ((tuple "protocol_error_job" Std.Wire.Value.Null)
          (Std.Option.Some (McpSdk.Tasks.Job .finish
            (fn ((_answers McpSdk.Inputs.Fields)) (returns (at (global) Mcp.ToolResult))
              (error (:mcp.internal "Job failed"))))))
        (_ Std.Option.None)))

    (fn schedule ((tool String) (?delay Int (= 0)) (?state (at (global) Std.Wire.Value) (= Std.Wire.Value.Null))
        (?inputs (at (global) McpSdk.Inputs.Round) (= (McpSdk.Inputs.Round))))
      (returns (at (global) McpSdk.Tasks.Plan)) (errors (:mcp.internal String))
      (match (restore tool state)
        (Std.Option.None (error (:mcp.internal "Invalid task state")))
        ((Std.Option.Some job) (McpSdk.Tasks.Plan.Schedule (with job .delay_ms delay .state state .inputs inputs)))))

    (fn confirmation ((message String)) (returns (at (global) McpSdk.Inputs.Request))
      (McpSdk.Inputs.Request.Elicit (McpSdk.Elicitation.form message
        (McpSdk.Elicitation.schema (Std.Map
          (=> "confirm" (JsonSchema.Builder.primitive "boolean"))
          (=> "name" (JsonSchema.Builder.primitive "string"))) (~required ["confirm"])))))

    (fn prepare ((req McpSdk.Protocol.Request)) (returns (at (global) McpSdk.Tasks.Plan))
      (errors (:mcp.params String) (:mcp.internal String))
      (do
        (let params (.params req))
        (let greeting (== (Std.Wire.Value.get params "name") (Std.Option.Some (Std.Wire.Value.String "test_tool_with_task"))))
        (let call (McpSdk.call_params params (~resumable greeting)))
        (let args (.args call))
        (match (.name call)
          ("slow_compute"
            (match (Std.Wire.from_value args .a Compute)
              ((error _) (error (:mcp.params "Expected seconds and label")))
              (input
                (if (|| (< (.seconds input) 0) (> (.seconds input) 60))
                  (error (:mcp.params "Expected seconds in 0..60"))
                  (schedule (.name call) (~delay (* 1000 (.seconds input)))
                    (~state (Std.Wire.Value.String (.label input))))))))
          ("confirm_delete"
            (match (Std.Wire.from_value args .a File)
              ((error _) (error (:mcp.params "Expected a filename")))
              (input (schedule (.name call) (~inputs (Examples.one "approval" (Examples.field
                  (interpolate "Simulate deleting " (hole (.filename input)) "?") "confirm" "boolean")))))))
          (_ (when (!= args (Std.Wire.Value.Object (Std.Map.empty)))) (error (:mcp.params "Expected no arguments")))
          ("multi_input" (schedule (.name call) (~inputs (McpSdk.Inputs.Round .requests (Std.Map
              (=> "first" (confirmation "Confirm first step?"))
              (=> "second" (confirmation "Confirm second step?")))))))
          ((or "failing_job" "protocol_error_job") (schedule (.name call) (~delay 1000)))
          ("test_tool_with_task"
            (do
              (let round (Examples.one "user" (Examples.ask_name)))
              (match (McpSdk.InputServer.collect req round)
                (Std.Option.None (McpSdk.Tasks.Plan.Ask round))
                ((Std.Option.Some answers)
                  (schedule (.name call) (~delay 100) (~state (Std.Wire.Value.Object answers)))))))
          (_ McpSdk.Tasks.Plan.Immediate))))

    (fn support () (returns (at (global) (Std.Map String McpSdk.Tasks.Support)))
      (do
        (let (mut support) (type (Std.Map String McpSdk.Tasks.Support)) (Std.Map.empty))
        (for (tool (tools))
          (set support (Std.Map.put support (~key (.name tool))
            (~value (if (== (.name tool) "slow_compute") McpSdk.Tasks.Support.Optional McpSdk.Tasks.Support.Required)))))
        support))))
