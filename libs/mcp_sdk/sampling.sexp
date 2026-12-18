(mount Std)

(add
  (module Sampling
    (doc "MCP sampling/createMessage request/result validation, capability gating, typed views, and builders.")

    (type Role
      (variant User Assistant))

    (module (behavior derived (Std.Clone Role)))

    (type IncludeContext
      (variant None ThisServer AllServers))

    (module (behavior derived (Std.Clone IncludeContext)))

    (type ToolChoiceMode
      (variant Auto Required None))

    (module (behavior derived (Std.Clone ToolChoiceMode)))

    (type TextBlock
      (record
        (.text String)
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone TextBlock)))

    (type MediaBlock
      (record
        (.data String)
        (.mime_type String)
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone MediaBlock)))

    (type ToolUse
      (record
        (.id String)
        (.name String)
        (.input (Std.Map String Std.Wire.Value))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone ToolUse)))

    (type ToolResult
      (record
        (.tool_use_id String)
        (.content (Std.Array Std.Wire.Value))
        (.is_error Bool)
        (.structured_content (Std.Option Std.Wire.Value))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone ToolResult)))

    (type Content
      (variant
        (Text TextBlock)
        (Image MediaBlock)
        (Audio MediaBlock)
        (ToolUse ToolUse)
        (ToolResult ToolResult)))

    (module (behavior derived (Std.Clone Content)))

    (type Message
      (doc "Validated sampling message with normalized content blocks and preserved raw wire object.")
      (record
        (.role Role)
        (.content (Std.Array Content))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone Message)))

    (type ModelHint
      (record
        (.name (Std.Option String) (= Std.Option.None))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone ModelHint)))

    (type ModelPreferences
      (record
        (.hints (Std.Array ModelHint) (= (Std.Array.empty)))
        (.cost_priority (Std.Option Std.Float) (= Std.Option.None))
        (.speed_priority (Std.Option Std.Float) (= Std.Option.None))
        (.intelligence_priority (Std.Option Std.Float) (= Std.Option.None))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone ModelPreferences)))

    (type Tool
      (record
        (.name String)
        (.title (Std.Option String) (= Std.Option.None))
        (.description (Std.Option String) (= Std.Option.None))
        (.input_schema Std.Wire.Value)
        (.output_schema (Std.Option Std.Wire.Value) (= Std.Option.None))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone Tool)))

    (type ToolChoice
      (record
        (.mode ToolChoiceMode)
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone ToolChoice)))

    (type Request
      (doc "Validated sampling/createMessage params, preserving raw wire data and extension fields.")
      (record
        (.messages (Std.Array Message))
        (.max_tokens Int)
        (.model_preferences (Std.Option ModelPreferences) (= Std.Option.None))
        (.system_prompt (Std.Option String) (= Std.Option.None))
        (.include_context (Std.Option IncludeContext) (= Std.Option.None))
        (.temperature (Std.Option Std.Float) (= Std.Option.None))
        (.stop_sequences (Std.Option (Std.Array String)) (= Std.Option.None))
        (.metadata (Std.Option (Std.Map String Std.Wire.Value)) (= Std.Option.None))
        (.tools (Std.Option (Std.Array Tool)) (= Std.Option.None))
        (.tool_choice (Std.Option ToolChoice) (= Std.Option.None))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone Request)))

    (type Response
      (doc "Validated sampling/createMessage result, preserving raw wire data and extension fields.")
      (record
        (.role Role)
        (.content (Std.Array Content))
        (.model String)
        (.stop_reason (Std.Option String) (= Std.Option.None))
        (.raw Std.Wire.Value)))

    (module (behavior derived (Std.Clone Response)))

    (fn role_name ((role Role)) (returns String) (effects) (errors)
      (match role
        (Role.User "user")
        (Role.Assistant "assistant")))

    (fn context_name ((ctx IncludeContext)) (returns String) (effects) (errors)
      (match ctx
        (IncludeContext.None "none")
        (IncludeContext.ThisServer "thisServer")
        (IncludeContext.AllServers "allServers")))

    (fn tool_choice_name ((mode ToolChoiceMode)) (returns String) (effects) (errors)
      (match mode
        (ToolChoiceMode.Auto "auto")
        (ToolChoiceMode.Required "required")
        (ToolChoiceMode.None "none")))

    (fn parse_role ((fields (Std.Map String Std.Wire.Value)))
      (returns Role) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "role")
        ((Std.Option.Some (Std.Wire.Value.String "user")) Role.User)
        ((Std.Option.Some (Std.Wire.Value.String "assistant")) Role.Assistant)
        (_ (error (:mcp.params "Expected role to be \"user\" or \"assistant\"")))))

    (fn check_meta_field ((fields (Std.Map String Std.Wire.Value)) (label String))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "_meta")
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Object _))) ())
        (_ (error (:mcp.params (interpolate "Expected _meta object in " (hole label)))))))

    (fn parse_unit_float ((value Std.Wire.Value) (label String))
      (returns Std.Float) (effects) (errors (:mcp.params String))
      (match (Std.Wire.from_value value .a Std.Float)
        (n
          (if (&& (>= n 0.0) (<= n 1.0))
            n
            (error (:mcp.params (interpolate "Expected " (hole label) " between 0 and 1")))))
        ((error _) (error (:mcp.params (interpolate "Expected a finite number for " (hole label)))))))

    (fn check_annotations ((fields (Std.Map String Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "annotations")
        (Std.Option.None ())
        ((Std.Option.Some (Std.Wire.Value.Object ann))
          (do
            (match (Std.Map.get ann "audience")
              (Std.Option.None ())
              ((Std.Option.Some (Std.Wire.Value.Array items))
                (for (item items)
                  (if (Std.Bool.not (matches item (Std.Wire.Value.String (or "user" "assistant"))))
                    (error (:mcp.params "Expected annotations.audience items to be \"user\" or \"assistant\"")))))
              (_ (error (:mcp.params "Expected an array for annotations.audience"))))
            (match (Std.Map.get ann "priority")
              (Std.Option.None ())
              ((Std.Option.Some raw) (do (let _ (parse_unit_float raw "annotations.priority")) ())))
            (match (Std.Map.get ann "lastModified")
              ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
              (_ (error (:mcp.params "Expected a string for annotations.lastModified"))))))
        (_ (error (:mcp.params "Expected an object for annotations")))))

    (fn check_tool_annotations ((fields (Std.Map String Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "annotations")
        (Std.Option.None ())
        ((Std.Option.Some (Std.Wire.Value.Object ann))
          (do
            (match (Std.Map.get ann "title")
              ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
              (_ (error (:mcp.params "Expected a string for tool annotations.title"))))
            (for (flag ["readOnlyHint" "destructiveHint" "idempotentHint" "openWorldHint"])
              (match (Std.Map.get ann flag)
                ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Bool _))) ())
                (_ (error (:mcp.params (interpolate "Expected a boolean for tool annotations." (hole flag)))))))))
        (_ (error (:mcp.params "Expected an object for tool annotations")))))

    (fn check_icons ((fields (Std.Map String Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "icons")
        (Std.Option.None ())
        ((Std.Option.Some (Std.Wire.Value.Array icons))
          (for (icon icons)
            (match icon
              ((Std.Wire.Value.Object icon_fields)
                (do
                  (match (Std.Map.get icon_fields "src")
                    ((Std.Option.Some (Std.Wire.Value.String src))
                      (if (Std.Bool.not (ResourceUri.valid src))
                        (error (:mcp.params "Expected a valid URI string for icon.src"))))
                    (_ (error (:mcp.params "Expected a string for icon.src"))))
                  (match (Std.Map.get icon_fields "mimeType")
                    ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
                    (_ (error (:mcp.params "Expected a string for icon.mimeType"))))
                  (match (Std.Map.get icon_fields "sizes")
                    (Std.Option.None ())
                    ((Std.Option.Some (Std.Wire.Value.Array sizes))
                      (for (s sizes)
                        (if (Std.Bool.not (matches s (Std.Wire.Value.String _)))
                          (error (:mcp.params "Expected string entries in icon.sizes")))))
                    (_ (error (:mcp.params "Expected an array for icon.sizes"))))
                  (match (Std.Map.get icon_fields "theme")
                    ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String (or "light" "dark")))) ())
                    (_ (error (:mcp.params "Expected icon.theme to be \"light\" or \"dark\""))))))
              (_ (error (:mcp.params "Expected icon objects in icons array"))))))
        (_ (error (:mcp.params "Expected an array for icons")))))

    (fn parse_tool_use ((block Std.Wire.Value) (fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) ToolUse)) (effects) (errors (:mcp.params String))
      (do
        (check_meta_field fields "tool_use")
        (let id
          (match (Std.Map.get fields "id")
            ((Std.Option.Some (Std.Wire.Value.String key))
              (if (Std.String.is_empty key)
                (error (:mcp.params "Expected a nonempty string tool_use id"))
                (Std.Clone.clone key)))
            (_ (error (:mcp.params "Expected a string tool_use id")))))
        (let name
          (match (Std.Map.get fields "name")
            ((Std.Option.Some (Std.Wire.Value.String key))
              (if (Std.String.is_empty key)
                (error (:mcp.params "Expected a nonempty string tool_use name"))
                (Std.Clone.clone key)))
            (_ (error (:mcp.params "Expected a string tool_use name")))))
        (let input
          (match (Std.Map.get fields "input")
            ((Std.Option.Some (Std.Wire.Value.Object args)) (Std.Clone.clone args))
            (_ (error (:mcp.params "Expected an object for tool_use input")))))
        (ToolUse .id id .name name .input input .raw (Std.Clone.clone block))))

    (fn parse_tool_result ((block Std.Wire.Value) (fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) ToolResult)) (effects) (errors (:mcp.params String))
      (do
        (check_meta_field fields "tool_result")
        (let tool_use_id
          (match (Std.Map.get fields "toolUseId")
            ((Std.Option.Some (Std.Wire.Value.String key))
              (if (Std.String.is_empty key)
                (error (:mcp.params "Expected a nonempty string tool_result toolUseId"))
                (Std.Clone.clone key)))
            (_ (error (:mcp.params "Expected a string tool_result toolUseId")))))
        (let raw_items
          (match (Std.Map.get fields "content")
            ((Std.Option.Some (Std.Wire.Value.Array items)) items)
            (_ (error (:mcp.params "Expected an array for tool_result content")))))
        (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new (~capacity (Std.Array.len raw_items))))
        (for (item raw_items)
          (if (Std.Bool.not (PromptContent.valid_block item))
            (error (:mcp.params "Invalid content block inside tool_result.content")))
          (match item
            ((Std.Wire.Value.Object item_fields)
              (do
                (check_meta_field item_fields "tool_result content block")
                (check_annotations item_fields)))
            (_ ()))
          (Std.Array.Buf.push out (Std.Clone.clone item)))
        (let is_error
          (match (Std.Map.get fields "isError")
            (Std.Option.None false)
            ((Std.Option.Some (Std.Wire.Value.Bool flag)) flag)
            (_ (error (:mcp.params "Expected a boolean for tool_result isError")))))
        (let structured
          (match (Std.Map.get fields "structuredContent")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some v) (Std.Option.Some (Std.Clone.clone v)))))
        (ToolResult
          .tool_use_id tool_use_id
          .content (Std.Array.Buf.take out)
          .is_error is_error
          .structured_content structured
          .raw (Std.Clone.clone block))))

    (fn parse_content_block ((block Std.Wire.Value))
      (returns (at (global) Content)) (effects) (errors (:mcp.params String))
      (match block
        ((Std.Wire.Value.Object fields)
          (match (Std.Map.get fields "type")
            ((Std.Option.Some (Std.Wire.Value.String "text"))
              (do
                (if (Std.Bool.not (PromptContent.valid_block block))
                  (error (:mcp.params "Invalid text content block")))
                (check_meta_field fields "text content")
                (check_annotations fields)
                (match (Std.Map.get fields "text")
                  ((Std.Option.Some (Std.Wire.Value.String text))
                    (Content.Text (TextBlock .text (Std.Clone.clone text) .raw (Std.Clone.clone block))))
                  (_ (error (:mcp.params "Expected a string text field"))))))
            ((Std.Option.Some (Std.Wire.Value.String "image"))
              (do
                (if (Std.Bool.not (PromptContent.valid_block block))
                  (error (:mcp.params "Invalid image content block: expected valid mimeType and base64 data")))
                (check_meta_field fields "image content")
                (check_annotations fields)
                (match (tuple (Std.Map.get fields "data") (Std.Map.get fields "mimeType"))
                  ((tuple (Std.Option.Some (Std.Wire.Value.String data)) (Std.Option.Some (Std.Wire.Value.String mime)))
                    (Content.Image
                      (MediaBlock
                        .data (Std.Clone.clone data)
                        .mime_type (Std.Clone.clone mime)
                        .raw (Std.Clone.clone block))))
                  (_ (error (:mcp.params "Expected string data and mimeType in image content"))))))
            ((Std.Option.Some (Std.Wire.Value.String "audio"))
              (do
                (if (Std.Bool.not (PromptContent.valid_block block))
                  (error (:mcp.params "Invalid audio content block: expected valid mimeType and base64 data")))
                (check_meta_field fields "audio content")
                (check_annotations fields)
                (match (tuple (Std.Map.get fields "data") (Std.Map.get fields "mimeType"))
                  ((tuple (Std.Option.Some (Std.Wire.Value.String data)) (Std.Option.Some (Std.Wire.Value.String mime)))
                    (Content.Audio
                      (MediaBlock
                        .data (Std.Clone.clone data)
                        .mime_type (Std.Clone.clone mime)
                        .raw (Std.Clone.clone block))))
                  (_ (error (:mcp.params "Expected string data and mimeType in audio content"))))))
            ((Std.Option.Some (Std.Wire.Value.String "tool_use"))
              (Content.ToolUse (parse_tool_use block fields)))
            ((Std.Option.Some (Std.Wire.Value.String "tool_result"))
              (Content.ToolResult (parse_tool_result block fields)))
            (_ (error (:mcp.params "Expected sampling content block type to be text, image, audio, tool_use, or tool_result")))))
        (_ (error (:mcp.params "Expected a content block object")))))

    (fn parse_content ((raw Std.Wire.Value))
      (returns (at (global) (Std.Array Content))) (effects) (errors (:mcp.params String))
      (match raw
        ((Std.Wire.Value.Array blocks)
          (if (== (Std.Array.len blocks) 0)
            (error (:mcp.params "Message content array must contain at least one block"))
            (do
              (let out (type (Std.Array.Buf Content)) (Std.Array.Buf.new (~capacity (Std.Array.len blocks))))
              (for (block blocks)
                (Std.Array.Buf.push out (parse_content_block block)))
              (Std.Array.Buf.take out))))
        ((Std.Wire.Value.Object _) [(parse_content_block raw)])
        (_ (error (:mcp.params "Expected content to be a content block object or non-empty array")))))

    (fn parse_messages ((raw Std.Wire.Value))
      (returns (at (global) (Std.Array Message))) (effects) (errors (:mcp.params String))
      (match raw
        ((Std.Wire.Value.Array items)
          (if (== (Std.Array.len items) 0)
            (error (:mcp.params "Expected a non-empty messages array"))
            (do
              (let out (type (Std.Array.Buf Message)) (Std.Array.Buf.new (~capacity (Std.Array.len items))))
              (let (mut pending_ids) (type (Std.Set String)) (Std.Set.empty))
              (for (item items)
                (let fields
                  (match item
                    ((Std.Wire.Value.Object entries) entries)
                    (_ (error (:mcp.params "Expected a message object")))))
                (check_meta_field fields "message")
                (let role (parse_role fields))
                (let content_raw
                  (match (Std.Map.get fields "content")
                    ((Std.Option.Some v) v)
                    (Std.Option.None (error (:mcp.params "Missing message content")))))
                (let blocks (parse_content content_raw))
                (let (mut turn_uses) (type (Std.Set String)) (Std.Set.empty))
                (let (mut turn_results) (type (Std.Set String)) (Std.Set.empty))
                (let (mut result_count) 0)
                (for (block blocks)
                  (match block
                    ((Content.ToolUse use)
                      (do
                        (if (!= role Role.Assistant)
                          (error (:mcp.params "Only assistant messages may contain tool_use content")))
                        (if (Std.Set.contains turn_uses (.id use))
                          (error (:mcp.params (interpolate "Duplicate tool_use id in assistant message: " (hole (.id use))))))
                        (set turn_uses (Std.Set.add turn_uses (Std.Clone.clone (.id use))))))
                    ((Content.ToolResult res)
                      (do
                        (if (!= role Role.User)
                          (error (:mcp.params "Only user messages may contain tool_result content")))
                        (if (Std.Set.contains turn_results (.tool_use_id res))
                          (error (:mcp.params (interpolate "Duplicate tool_result toolUseId in user message: " (hole (.tool_use_id res))))))
                        (set turn_results (Std.Set.add turn_results (Std.Clone.clone (.tool_use_id res))))
                        (set result_count (+ result_count 1))))
                    (_ ())))
                (if (&& (> result_count 0) (!= result_count (Std.Array.len blocks)))
                  (error (:mcp.params "User messages containing tool_result content must not mix other content types")))
                (if (Std.Bool.not (Std.Set.is_empty pending_ids))
                  (do
                    (if (|| (!= role Role.User) (== result_count 0))
                      (error (:mcp.params "Assistant tool_use message must be immediately followed by a user tool_result message")))
                    (for (block blocks)
                      (match block
                        ((Content.ToolResult res)
                          (if (Std.Bool.not (Std.Set.contains pending_ids (.tool_use_id res)))
                            (error (:mcp.params (interpolate "Unexpected tool_result for unmatched toolUseId: " (hole (.tool_use_id res)))))))
                        (_ ())))
                    (if (!= (Std.Set.len turn_results) (Std.Set.len pending_ids))
                      (error (:mcp.params "Missing tool_result for one or more pending tool_use calls")))
                    (set pending_ids (Std.Set.empty)))
                  (do
                    (if (> result_count 0)
                      (error (:mcp.params "Unexpected tool_result without a preceding assistant tool_use message")))
                    (if (Std.Bool.not (Std.Set.is_empty turn_uses))
                      (set pending_ids turn_uses))))
                (Std.Array.Buf.push out (Message .role role .content blocks .raw (Std.Clone.clone item))))
              (if (Std.Bool.not (Std.Set.is_empty pending_ids))
                (error (:mcp.params "Unresolved tool_use in messages: expected following user tool_result message")))
              (Std.Array.Buf.take out))))
        (_ (error (:mcp.params "Expected a messages array")))))

    (fn parse_model_preferences ((raw Std.Wire.Value))
      (returns (at (global) ModelPreferences)) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match raw
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a modelPreferences object")))))
        (let hints
          (match (Std.Map.get fields "hints")
            (Std.Option.None (Std.Array.empty))
            ((Std.Option.Some (Std.Wire.Value.Array items))
              (do
                (let out (type (Std.Array.Buf ModelHint)) (Std.Array.Buf.new (~capacity (Std.Array.len items))))
                (for (item items)
                  (match item
                    ((Std.Wire.Value.Object hint_fields)
                      (do
                        (let name
                          (match (Std.Map.get hint_fields "name")
                            (Std.Option.None Std.Option.None)
                            ((Std.Option.Some (Std.Wire.Value.String s)) (Std.Option.Some (Std.Clone.clone s)))
                            (_ (error (:mcp.params "Expected a string name in modelPreferences hint")))))
                        (Std.Array.Buf.push out (ModelHint .name name .raw (Std.Clone.clone item)))))
                    (_ (error (:mcp.params "Expected hint objects in modelPreferences.hints")))))
                (Std.Array.Buf.take out)))
            (_ (error (:mcp.params "Expected an array for modelPreferences.hints")))))
        (let cost
          (match (Std.Map.get fields "costPriority")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some v) (Std.Option.Some (parse_unit_float v "costPriority")))))
        (let speed
          (match (Std.Map.get fields "speedPriority")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some v) (Std.Option.Some (parse_unit_float v "speedPriority")))))
        (let intelligence
          (match (Std.Map.get fields "intelligencePriority")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some v) (Std.Option.Some (parse_unit_float v "intelligencePriority")))))
        (ModelPreferences
          .hints hints
          .cost_priority cost
          .speed_priority speed
          .intelligence_priority intelligence
          .raw (Std.Clone.clone raw))))

    (fn parse_tools ((raw Std.Wire.Value))
      (returns (at (global) (Std.Array Tool))) (effects) (errors (:mcp.params String))
      (match raw
        ((Std.Wire.Value.Array items)
          (do
            (let out (type (Std.Array.Buf Tool)) (Std.Array.Buf.new (~capacity (Std.Array.len items))))
            (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
            (for (item items)
              (let fields
                (match item
                  ((Std.Wire.Value.Object entries) entries)
                  (_ (error (:mcp.params "Expected tool objects in tools array")))))
              (check_meta_field fields "tool")
              (check_tool_annotations fields)
              (check_icons fields)
              (let name
                (match (Std.Map.get fields "name")
                  ((Std.Option.Some (Std.Wire.Value.String key))
                    (if (Std.String.is_empty key)
                      (error (:mcp.params "Expected a nonempty string tool name"))
                      (Std.Clone.clone key)))
                  (_ (error (:mcp.params "Expected a string tool name")))))
              (if (Std.Set.contains seen name)
                (error (:mcp.params (interpolate "Duplicate tool name in sampling tools: " (hole name)))))
              (set seen (Std.Set.add seen (Std.Clone.clone name)))
              (let title
                (match (Std.Map.get fields "title")
                  (Std.Option.None Std.Option.None)
                  ((Std.Option.Some (Std.Wire.Value.String s)) (Std.Option.Some (Std.Clone.clone s)))
                  (_ (error (:mcp.params "Expected a string tool title")))))
              (let description
                (match (Std.Map.get fields "description")
                  (Std.Option.None Std.Option.None)
                  ((Std.Option.Some (Std.Wire.Value.String s)) (Std.Option.Some (Std.Clone.clone s)))
                  (_ (error (:mcp.params "Expected a string tool description")))))
              (let input_schema
                (match (Std.Map.get fields "inputSchema")
                  ((Std.Option.Some (Std.Wire.Value.Object schema_fields))
                    (do
                      (if (!= (Std.Map.get schema_fields "type") (Std.Option.Some (Std.Wire.Value.String "object")))
                        (error (:mcp.params (interpolate "Tool inputSchema must have type \"object\": " (hole name)))))
                      (match (Std.Map.get schema_fields "$schema")
                        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
                        (_ (error (:mcp.params "Expected a string $schema in tool inputSchema"))))
                      (Std.Wire.Value.Object (Std.Clone.clone schema_fields))))
                  (_ (error (:mcp.params (interpolate "Expected an inputSchema object for tool: " (hole name)))))))
              (let output_schema
                (match (Std.Map.get fields "outputSchema")
                  (Std.Option.None Std.Option.None)
                  ((Std.Option.Some (Std.Wire.Value.Object schema_fields))
                    (do
                      (match (Std.Map.get schema_fields "$schema")
                        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
                        (_ (error (:mcp.params "Expected a string $schema in tool outputSchema"))))
                      (Std.Option.Some (Std.Wire.Value.Object (Std.Clone.clone schema_fields)))))
                  (_ (error (:mcp.params "Expected an object for tool outputSchema")))))
              (Std.Array.Buf.push out
                (Tool
                  .name name
                  .title title
                  .description description
                  .input_schema input_schema
                  .output_schema output_schema
                  .raw (Std.Clone.clone item))))
            (Std.Array.Buf.take out)))
        (_ (error (:mcp.params "Expected an array for tools")))))

    (fn parse_tool_choice ((raw Std.Wire.Value))
      (returns (at (global) ToolChoice)) (effects) (errors (:mcp.params String))
      (match raw
        ((Std.Wire.Value.Object fields)
          (do
            (let mode
              (match (Std.Map.get fields "mode")
                (Std.Option.None ToolChoiceMode.Auto)
                ((Std.Option.Some (Std.Wire.Value.String "auto")) ToolChoiceMode.Auto)
                ((Std.Option.Some (Std.Wire.Value.String "required")) ToolChoiceMode.Required)
                ((Std.Option.Some (Std.Wire.Value.String "none")) ToolChoiceMode.None)
                (_ (error (:mcp.params "Expected toolChoice.mode to be \"auto\", \"required\", or \"none\"")))))
            (ToolChoice .mode mode .raw (Std.Clone.clone raw))))
        (_ (error (:mcp.params "Expected an object for toolChoice")))))

    (fn parse
      (doc "Validate and parse sampling/createMessage params into a typed Request, preserving raw wire data.")
      ((params Std.Wire.Value))
      (returns (at (global) Request)) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match params
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a params object")))))
        (check_meta_field fields "sampling params")
        (let messages
          (match (Std.Map.get fields "messages")
            ((Std.Option.Some raw) (parse_messages raw))
            (Std.Option.None (error (:mcp.params "Missing required messages field")))))
        (let max_tokens
          (match (Std.Map.get fields "maxTokens")
            ((Std.Option.Some raw)
              (match (Std.Wire.from_value raw .a Int)
                (n
                  (if (> n 0)
                    n
                    (error (:mcp.params "Expected a positive integer for maxTokens"))))
                ((error _) (error (:mcp.params "Expected an integer for maxTokens")))))
            (Std.Option.None (error (:mcp.params "Missing required maxTokens field")))))
        (let model_preferences
          (match (Std.Map.get fields "modelPreferences")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some raw) (Std.Option.Some (parse_model_preferences raw)))))
        (let system_prompt
          (match (Std.Map.get fields "systemPrompt")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String s)) (Std.Option.Some (Std.Clone.clone s)))
            (_ (error (:mcp.params "Expected a string for systemPrompt")))))
        (let include_context
          (match (Std.Map.get fields "includeContext")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String "none")) (Std.Option.Some IncludeContext.None))
            ((Std.Option.Some (Std.Wire.Value.String "thisServer")) (Std.Option.Some IncludeContext.ThisServer))
            ((Std.Option.Some (Std.Wire.Value.String "allServers")) (Std.Option.Some IncludeContext.AllServers))
            (_ (error (:mcp.params "Expected includeContext to be \"none\", \"thisServer\", or \"allServers\"")))))
        (let temperature
          (match (Std.Map.get fields "temperature")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some raw)
              (match (Std.Wire.from_value raw .a Std.Float)
                (n (Std.Option.Some n))
                ((error _) (error (:mcp.params "Expected a finite number for temperature")))))))
        (let stop_sequences
          (match (Std.Map.get fields "stopSequences")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.Array items))
              (do
                (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new (~capacity (Std.Array.len items))))
                (for (item items)
                  (match item
                    ((Std.Wire.Value.String s) (Std.Array.Buf.push out (Std.Clone.clone s)))
                    (_ (error (:mcp.params "Expected string entries in stopSequences")))))
                (Std.Option.Some (Std.Array.Buf.take out))))
            (_ (error (:mcp.params "Expected an array of strings for stopSequences")))))
        (let metadata
          (match (Std.Map.get fields "metadata")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.Object obj)) (Std.Option.Some (Std.Clone.clone obj)))
            (_ (error (:mcp.params "Expected an object for metadata")))))
        (let tools
          (match (Std.Map.get fields "tools")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some raw) (Std.Option.Some (parse_tools raw)))))
        (let tool_choice
          (match (Std.Map.get fields "toolChoice")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some raw) (Std.Option.Some (parse_tool_choice raw)))))
        (let tool_count
          (match tools
            (Std.Option.None 0)
            ((Std.Option.Some defs) (Std.Array.len defs))))
        (match tool_choice
          ((Std.Option.Some choice)
            (if (&& (== (.mode choice) ToolChoiceMode.Required) (== tool_count 0))
              (error (:mcp.params "toolChoice mode \"required\" requires at least one tool"))))
          (Std.Option.None ()))
        (Request
          .messages messages
          .max_tokens max_tokens
          .model_preferences model_preferences
          .system_prompt system_prompt
          .include_context include_context
          .temperature temperature
          .stop_sequences stop_sequences
          .metadata metadata
          .tools tools
          .tool_choice tool_choice
          .raw (Std.Clone.clone params))))

    (fn check
      (doc "Validate sampling/createMessage params object.")
      ((params Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.params String))
      (do
        (let _ (parse params))
        ()))

    (fn parse_result
      (doc "Validate sampling/createMessage result against valid params and return a typed Response.")
      ((params Std.Wire.Value) (result Std.Wire.Value))
      (returns (at (global) Response)) (effects) (errors (:mcp.params String))
      (do
        (let req (parse params))
        (let fields
          (match result
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a sampling result object")))))
        (check_meta_field fields "sampling result")
        (let role (parse_role fields))
        (let model
          (match (Std.Map.get fields "model")
            ((Std.Option.Some (Std.Wire.Value.String s))
              (if (Std.String.is_empty s)
                (error (:mcp.params "Expected a nonempty string model in sampling result"))
                (Std.Clone.clone s)))
            (_ (error (:mcp.params "Expected a string model in sampling result")))))
        (let stop_reason
          (match (Std.Map.get fields "stopReason")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String s))
              (if (Std.String.is_empty s)
                (error (:mcp.params "Expected a nonempty string stopReason in sampling result"))
                (Std.Option.Some (Std.Clone.clone s))))
            (_ (error (:mcp.params "Expected a string stopReason in sampling result")))))
        (let content_raw
          (match (Std.Map.get fields "content")
            ((Std.Option.Some v) v)
            (Std.Option.None (error (:mcp.params "Missing required content in sampling result")))))
        (let blocks (parse_content content_raw))
        (let (mut declared_tools) (type (Std.Set String)) (Std.Set.empty))
        (match (.tools req)
          (Std.Option.None ())
          ((Std.Option.Some defs)
            (for (def defs)
              (set declared_tools (Std.Set.add declared_tools (Std.Clone.clone (.name def)))))))
        (let choice_mode
          (match (.tool_choice req)
            (Std.Option.None ToolChoiceMode.Auto)
            ((Std.Option.Some choice) (.mode choice))))
        (let (mut seen_ids) (type (Std.Set String)) (Std.Set.empty))
        (let (mut tool_use_count) 0)
        (for (block blocks)
          (match block
            ((Content.ToolResult _)
              (error (:mcp.params "Sampling result cannot contain tool_result content")))
            ((Content.ToolUse use)
              (do
                (if (!= role Role.Assistant)
                  (error (:mcp.params "Sampling result with tool_use must have role \"assistant\"")))
                (if (Std.Set.is_empty declared_tools)
                  (error (:mcp.params "Sampling result contains tool_use but request provided no tools")))
                (if (== choice_mode ToolChoiceMode.None)
                  (error (:mcp.params "Sampling result contains tool_use when toolChoice mode is \"none\"")))
                (if (Std.Bool.not (Std.Set.contains declared_tools (.name use)))
                  (error (:mcp.params (interpolate "Sampling result requested undeclared tool: " (hole (.name use))))))
                (if (Std.Set.contains seen_ids (.id use))
                  (error (:mcp.params (interpolate "Duplicate tool_use id in sampling result: " (hole (.id use))))))
                (set seen_ids (Std.Set.add seen_ids (Std.Clone.clone (.id use))))
                (set tool_use_count (+ tool_use_count 1))))
            (_ ())))
        (if (&& (== choice_mode ToolChoiceMode.Required) (== tool_use_count 0))
          (error (:mcp.params "toolChoice mode \"required\" requires at least one tool_use in sampling result")))
        (if (&& (== stop_reason (Std.Option.Some "toolUse")) (== tool_use_count 0))
          (error (:mcp.params "stopReason \"toolUse\" requires at least one tool_use in sampling result")))
        (Response
          .role role
          .content blocks
          .model model
          .stop_reason stop_reason
          .raw (Std.Clone.clone result))))

    (fn check_result
      (doc "Validate sampling/createMessage result against valid params.")
      ((params Std.Wire.Value) (result Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.params String))
      (do
        (let _ (parse_result params result))
        ()))

    (fn block_uses_tools ((block Std.Wire.Value)) (returns Bool) (effects) (errors)
      (matches (Std.Wire.Value.get block "type")
        (Std.Option.Some (Std.Wire.Value.String (or "tool_use" "tool_result")))))

    (fn message_uses_tools ((msg Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Std.Wire.Value.get msg "content")
        ((Std.Option.Some (Std.Wire.Value.Array blocks))
          (Std.Array.any blocks (~f block_uses_tools)))
        ((Std.Option.Some block) (block_uses_tools block))
        (Std.Option.None false)))

    (fn uses_tools
      (doc "Return true when params use tools, toolChoice, or tool blocks (for gating sampling.tools).")
      ((params Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match params
        ((Std.Wire.Value.Object fields)
          (if (|| (Std.Map.contains fields "tools") (Std.Map.contains fields "toolChoice"))
            true
            (match (Std.Map.get fields "messages")
              ((Std.Option.Some (Std.Wire.Value.Array messages))
                (Std.Array.any messages (~f message_uses_tools)))
              (_ false))))
        (_ false)))

    (fn uses_context
      (doc "Return true when params request deprecated non-none includeContext (for gating sampling.context).")
      ((params Std.Wire.Value)) (returns Bool) (effects) (errors)
      (matches (Std.Wire.Value.get params "includeContext")
        (Std.Option.Some (Std.Wire.Value.String (or "thisServer" "allServers")))))

    (fn text_block
      (doc "Build a text content block.")
      ((text String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "type" (Std.Wire.Value.String "text"))
          (=> "text" (Std.Wire.Value.String (Std.Clone.clone text))))))

    (fn image_block
      (doc "Build an image content block with base64 data and MIME type.")
      ((~data String) (~mime_type String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "type" (Std.Wire.Value.String "image"))
          (=> "data" (Std.Wire.Value.String (Std.Clone.clone data)))
          (=> "mimeType" (Std.Wire.Value.String (Std.Clone.clone mime_type))))))

    (fn audio_block
      (doc "Build an audio content block with base64 data and MIME type.")
      ((~data String) (~mime_type String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "type" (Std.Wire.Value.String "audio"))
          (=> "data" (Std.Wire.Value.String (Std.Clone.clone data)))
          (=> "mimeType" (Std.Wire.Value.String (Std.Clone.clone mime_type))))))

    (fn tool_use_block
      (doc "Build a tool_use content block.")
      ((~id String) (~name String) (~input (Std.Map String Std.Wire.Value)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "type" (Std.Wire.Value.String "tool_use"))
          (=> "id" (Std.Wire.Value.String (Std.Clone.clone id)))
          (=> "name" (Std.Wire.Value.String (Std.Clone.clone name)))
          (=> "input" (Std.Wire.Value.Object (Std.Clone.clone input))))))

    (fn tool_result_block
      (doc "Build a tool_result content block.")
      ((~tool_use_id String) (~content (Std.Array Std.Wire.Value))
        (?is_error Bool) (?structured_content Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut fields)
          (Std.Map
            (=> "type" (Std.Wire.Value.String "tool_result"))
            (=> "toolUseId" (Std.Wire.Value.String (Std.Clone.clone tool_use_id)))
            (=> "content" (Std.Wire.Value.Array (Std.Clone.clone content)))))
        (match is_error
          (Std.Option.None ())
          ((Std.Option.Some flag)
            (set fields (Std.Map.put fields (~key "isError") (~value (Std.Wire.Value.Bool flag))))))
        (match structured_content
          (Std.Option.None ())
          ((Std.Option.Some value)
            (set fields (Std.Map.put fields (~key "structuredContent") (~value (Std.Clone.clone value))))))
        (Std.Wire.Value.Object fields)))

    (fn message
      (doc "Build a sampling message with a single content block.")
      ((role Role) (content Std.Wire.Value)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "role" (Std.Wire.Value.String (role_name role)))
          (=> "content" (Std.Clone.clone content)))))

    (fn message_blocks
      (doc "Build a sampling message with an array of content blocks.")
      ((role Role) (blocks (Std.Array Std.Wire.Value))) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "role" (Std.Wire.Value.String (role_name role)))
          (=> "content" (Std.Wire.Value.Array (Std.Clone.clone blocks))))))

    (fn model_preferences
      (doc "Build a modelPreferences wire object from optional hint names and 0..1 priorities.")
      ((?hints (Std.Array String)) (?cost Std.Float) (?speed Std.Float) (?intelligence Std.Float))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut fields) (type (at (global) (Std.Map String Std.Wire.Value))) (Std.Map.empty))
        (match hints
          (Std.Option.None ())
          ((Std.Option.Some names)
            (do
              (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new (~capacity (Std.Array.len names))))
              (for (name names)
                (Std.Array.Buf.push out
                  (Std.Wire.Value.Object (Std.Map (=> "name" (Std.Wire.Value.String (Std.Clone.clone name)))))))
              (set fields (Std.Map.put fields (~key "hints") (~value (Std.Wire.Value.Array (Std.Array.Buf.take out))))))))
        (match cost
          (Std.Option.None ())
          ((Std.Option.Some v)
            (set fields (Std.Map.put fields (~key "costPriority") (~value (Std.Wire.Value.Number (Std.Float.literal v)))))))
        (match speed
          (Std.Option.None ())
          ((Std.Option.Some v)
            (set fields (Std.Map.put fields (~key "speedPriority") (~value (Std.Wire.Value.Number (Std.Float.literal v)))))))
        (match intelligence
          (Std.Option.None ())
          ((Std.Option.Some v)
            (set fields (Std.Map.put fields (~key "intelligencePriority") (~value (Std.Wire.Value.Number (Std.Float.literal v)))))))
        (Std.Wire.Value.Object fields)))

    (fn tool
      (doc "Build a sampling Tool definition wire object.")
      ((~name String) (~input_schema Std.Wire.Value)
        (?description String) (?title String) (?output_schema Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut fields)
          (Std.Map
            (=> "name" (Std.Wire.Value.String (Std.Clone.clone name)))
            (=> "inputSchema" (Std.Clone.clone input_schema))))
        (match description
          (Std.Option.None ())
          ((Std.Option.Some s)
            (set fields (Std.Map.put fields (~key "description") (~value (Std.Wire.Value.String (Std.Clone.clone s)))))))
        (match title
          (Std.Option.None ())
          ((Std.Option.Some s)
            (set fields (Std.Map.put fields (~key "title") (~value (Std.Wire.Value.String (Std.Clone.clone s)))))))
        (match output_schema
          (Std.Option.None ())
          ((Std.Option.Some s)
            (set fields (Std.Map.put fields (~key "outputSchema") (~value (Std.Clone.clone s))))))
        (Std.Wire.Value.Object fields)))

    (fn tool_choice
      (doc "Build a toolChoice wire object.")
      ((mode ToolChoiceMode)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map (=> "mode" (Std.Wire.Value.String (tool_choice_name mode))))))

    (fn request
      (doc "Build a sampling/createMessage params object.")
      ((~messages (Std.Array Std.Wire.Value)) (~max_tokens Int)
        (?model_preferences Std.Wire.Value)
        (?system_prompt String)
        (?include_context IncludeContext)
        (?temperature Std.Float)
        (?stop_sequences (Std.Array String))
        (?metadata (Std.Map String Std.Wire.Value))
        (?tools (Std.Array Std.Wire.Value))
        (?tool_choice Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut fields)
          (Std.Map
            (=> "messages" (Std.Wire.Value.Array (Std.Clone.clone messages)))
            (=> "maxTokens" (Std.Wire.Value.Number (Std.Int.to_string max_tokens)))))
        (match model_preferences
          (Std.Option.None ())
          ((Std.Option.Some prefs)
            (set fields (Std.Map.put fields (~key "modelPreferences") (~value (Std.Clone.clone prefs))))))
        (match system_prompt
          (Std.Option.None ())
          ((Std.Option.Some s)
            (set fields (Std.Map.put fields (~key "systemPrompt") (~value (Std.Wire.Value.String (Std.Clone.clone s)))))))
        (match include_context
          (Std.Option.None ())
          ((Std.Option.Some ctx)
            (set fields (Std.Map.put fields (~key "includeContext") (~value (Std.Wire.Value.String (context_name ctx)))))))
        (match temperature
          (Std.Option.None ())
          ((Std.Option.Some t)
            (set fields (Std.Map.put fields (~key "temperature") (~value (Std.Wire.Value.Number (Std.Float.literal t)))))))
        (match stop_sequences
          (Std.Option.None ())
          ((Std.Option.Some seqs)
            (do
              (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new (~capacity (Std.Array.len seqs))))
              (for (seq seqs)
                (Std.Array.Buf.push out (Std.Wire.Value.String (Std.Clone.clone seq))))
              (set fields (Std.Map.put fields (~key "stopSequences") (~value (Std.Wire.Value.Array (Std.Array.Buf.take out))))))))
        (match metadata
          (Std.Option.None ())
          ((Std.Option.Some meta)
            (set fields (Std.Map.put fields (~key "metadata") (~value (Std.Wire.Value.Object (Std.Clone.clone meta)))))))
        (match tools
          (Std.Option.None ())
          ((Std.Option.Some defs)
            (set fields (Std.Map.put fields (~key "tools") (~value (Std.Wire.Value.Array (Std.Clone.clone defs)))))))
        (match tool_choice
          (Std.Option.None ())
          ((Std.Option.Some choice)
            (set fields (Std.Map.put fields (~key "toolChoice") (~value (Std.Clone.clone choice))))))
        (Std.Wire.Value.Object fields)))

    (fn text
      (doc "Build a single-turn text sampling/createMessage params object.")
      ((prompt String) (max_tokens Int)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (request
        (~messages [(message Role.User (text_block prompt))])
        (~max_tokens max_tokens)))

    (fn result
      (doc "Build a sampling/createMessage result object.")
      ((~model String) (~content Std.Wire.Value)
        (?role Role (= Role.Assistant))
        (?stop_reason String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut fields)
          (Std.Map
            (=> "role" (Std.Wire.Value.String (role_name role)))
            (=> "content" (Std.Clone.clone content))
            (=> "model" (Std.Wire.Value.String (Std.Clone.clone model)))))
        (match stop_reason
          (Std.Option.None ())
          ((Std.Option.Some reason)
            (set fields (Std.Map.put fields (~key "stopReason") (~value (Std.Wire.Value.String (Std.Clone.clone reason)))))))
        (Std.Wire.Value.Object fields)))

    (fn reply
      (doc "Build a single text assistant sampling/createMessage result object.")
      ((model String) (text String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (result
        (~model model)
        (~content (text_block text))
        (~role Role.Assistant)
        (~stop_reason "endTurn")))

    (fn tool_calls
      (doc "Build an assistant sampling/createMessage result requesting one or more tool calls.")
      ((~model String) (~calls (Std.Array Std.Wire.Value)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (result
        (~model model)
        (~content (Std.Wire.Value.Array (Std.Clone.clone calls)))
        (~role Role.Assistant)
        (~stop_reason "toolUse")))

    (fn first_text
      (doc "Extract the first text block from a validated Response, if present.")
      ((response Response)) (returns (at (global) (Std.Option String))) (effects) (errors)
      (Std.Array.find_map (.content response)
        (~f (fn ((block Content)) (returns (at (global) (Std.Option String)))
          (match block
            ((Content.Text t) (Std.Option.Some (Std.Clone.clone (.text t))))
            (_ Std.Option.None))))))

    (fn tool_uses
      (doc "Extract all tool_use blocks from a validated Response.")
      ((response Response)) (returns (at (global) (Std.Array ToolUse))) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf ToolUse)) (Std.Array.Buf.new))
        (for (block (.content response))
          (match block
            ((Content.ToolUse use) (Std.Array.Buf.push out (Std.Clone.clone use)))
            (_ ())))
        (Std.Array.Buf.take out)))))
