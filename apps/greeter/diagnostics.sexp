(mount Std)
(mount Mcp)
(mount McpSdk)

(add
  (module Diagnostics
    (fn logs ((_ctx Catalog.State)) (returns (at (global) Mcp.ToolResult)) (effects McpSdk.Events.Emit)
      (do
        (for (level [McpSdk.Logging.Level.Info McpSdk.Logging.Level.Warning McpSdk.Logging.Level.Error])
          (McpSdk.Events.log level
            (Std.Wire.Value.Object (Std.Map (=> "example" (Std.Wire.Value.String (McpSdk.Logging.name level)))))
            (~logger "greeter")))
        (Mcp.ToolResult.text "Logging example completed")))

    (fn report ((_ctx Catalog.State)) (returns (at (global) Mcp.ToolResult)) (effects McpSdk.Events.Emit)
      (do
        (McpSdk.Events.progress 0.0 (~total 100.0) (~message "Starting"))
        (McpSdk.Events.progress 50.0 (~total 100.0) (~message "Halfway"))
        (McpSdk.Events.progress 100.0 (~total 100.0) (~message "Finished"))
        (Mcp.ToolResult.text "Progress example completed")))

    (fn tools () (returns (at (global) (Std.Array (Mcp.Tool Catalog.State (effects McpSdk.Events.Emit)))))
      [(Mcp.tool_no_args (~name "test_logging_tool") (~description "Emit info, warning and error examples") (~handle logs))
       (Mcp.tool_no_args (~name "test_tool_with_progress") (~description "Report three progress updates") (~handle report))])))
