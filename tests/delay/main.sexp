(mount Std)
(mount Mcp)
(mount McpSdk)
(mount JsonSchema)

(add
  (type Delay (meta (JsonSchema.Schema true)) (record (.ms Int)))

  (fn wait_ms ((input Delay) (_ctx (at (global) McpSdk.Changes.Hub)))
    (returns (at (global) Mcp.ToolResult)) (effects Std.Reactor.Service Std.Time.Clock.Service McpSdk.Events.Emit)
    (do
      (McpSdk.Events.progress 0.0)
      (Std.Timer.sleep (Std.Time.Duration.millis (.ms input)))
      (McpSdk.Events.log McpSdk.Logging.Level.Info (Std.Wire.Value.String "Timer completed"))
      (McpSdk.Events.progress 1.0)
      (Mcp.ToolResult.text (Std.Int.to_string (.ms input)))))

  (type Burst (meta (JsonSchema.Schema true)) (record (.overflow Bool)))

  (fn burst ((input Burst) (hub (at (global) McpSdk.Changes.Hub)))
    (returns (at (global) Mcp.ToolResult)) (effects Std.Reactor.Service Std.Time.Clock.Service)
    (do
      ; Publish without yielding so a listener must drain its queue after close.
      (let (mut remaining) (if (.overflow input) 65 2))
      (while (> remaining 0)
        (McpSdk.Changes.publish hub McpSdk.Subscriptions.Event.ToolsChanged)
        (set remaining (- remaining 1)))
      (McpSdk.Changes.close hub)
      (Mcp.ToolResult.text "closed")))

  (fn (program) delay ((_args (Std.Array String)))
    (returns Std.Exit)
    (effects Std.Console.Service Std.Console.Stdin.Service Std.Reactor.Service Std.Time.Clock.Service)
    (do
      (let changes (McpSdk.Changes.hub (~tools true)))
      (match (McpSdk.server (~name "delay") (~version "1") ~changes (~logging true)
          (~tools [(Mcp.tool (~name "delay") (~description "Wait for a timer") (~handle wait_ms))
                   (Mcp.tool (~name "burst") (~description "Publish updates and close") (~handle burst))]))
        ((error _) (Std.Exit.Failure 1))
        (registry
          (match (McpSdk.Stdio.serve_events registry changes (~max_in_flight 2) (~max_line_bytes 2048))
            (_ Std.Exit.Success)
            ((error _) (Std.Exit.Failure 1))))))))
