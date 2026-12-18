(mount Std)
(mount Mcp)
(mount McpSdk)

(add
  (module ConformanceChanges
    (doc "Toggle optional catalog entries so subscribers can observe a real change on their next list request.")
    (fn tools () (returns (at (global) (Std.Array (Mcp.Tool Catalog.State (effects McpSdk.Events.Emit)))))
      [(Mcp.tool_no_args (~name "test_trigger_tool_change") (~description "Toggle the optional example tool")
        (~handle (fn ((ctx Catalog.State))
          (do
            (set (.extra_tool ctx) (Std.Bool.not (.extra_tool ctx)))
            (McpSdk.Changes.publish (.changes ctx) McpSdk.Subscriptions.Event.ToolsChanged)
            (Mcp.ToolResult.text "Tool catalog changed")))))
       (Mcp.tool_no_args (~name "test_trigger_prompt_change") (~description "Toggle the optional example prompt")
        (~handle (fn ((ctx Catalog.State))
          (do
            (set (.extra_prompt ctx) (Std.Bool.not (.extra_prompt ctx)))
            (McpSdk.Changes.publish (.changes ctx) McpSdk.Subscriptions.Event.PromptsChanged)
            (Mcp.ToolResult.text "Prompt catalog changed")))))])

    (fn tool () (returns (at (global) McpSdk.BlockTools.Tool))
      (McpSdk.BlockTools.Tool .name "optional_tool" .description "A tool added by the change example"
        .content [(McpSdk.Prompts.text_content "Hello from the optional tool")]))

    (fn prompt () (returns (at (global) (McpSdk.Prompts.Prompt Catalog.State (effects McpSdk.Events.Emit))))
      (McpSdk.Prompts.prompt (~definition (McpSdk.Prompts.Definition .name "optional_prompt"
          .description (Std.Option.Some "A prompt added by the change example")))
        (~render (fn ((_args (Std.Map String String)) (_ctx Catalog.State))
          (McpSdk.Prompts.Rendered .messages [(McpSdk.Prompts.user_text "Describe a recent change.")])))))

    (fn visible (types 'a) ((items (at (global) (Std.Array 'a))) (show_last Bool))
      (returns (at (global) (Std.Array 'a)))
      (if show_last items (Std.Array.slice items (~from 0) (~to (- (Std.Array.len items) 1)))))

    ; Register and validate the entire catalog at startup. Each POST sees one immutable subset.
    (type Endpoint (McpSdk.HttpServer.Endpoint Catalog.State (effects McpSdk.Events.Emit) (effects Std.Files.Write.Service)))
    (fn view ((ep (at (global) Endpoint)) (ctx Catalog.State)) (returns (at (global) Endpoint))
      (do
        (let registry (.server ep))
        (with ep .server (with registry
          .blocks (visible (.blocks registry) (.extra_tool ctx))
          .prompts (visible (.prompts registry) (.extra_prompt ctx))))))))
