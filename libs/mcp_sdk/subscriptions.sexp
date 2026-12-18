(mount Std)

(add
  (module Subscriptions
    (doc "Native MCP 2026-07-28 subscriptions/listen filter, notification, and completion codec.")

    (let subscription_id_key "io.modelcontextprotocol/subscriptionId")
    (let listen_method "subscriptions/listen")
    (let acknowledged_method "notifications/subscriptions/acknowledged")
    (let tools_changed_method "notifications/tools/list_changed")
    (let resources_changed_method "notifications/resources/list_changed")
    (let prompts_changed_method "notifications/prompts/list_changed")
    (let updated_method "notifications/resources/updated")
    (let task_method "notifications/tasks")

    (type Filter
      (doc "Opt-in notification filter for a subscriptions/listen stream.")
      (record
        (.tools Bool (= false))
        (.resources Bool (= false))
        (.prompts Bool (= false))
        (.uris (Std.Array String) (= (Std.Array.empty)))
        (.task_ids (Std.Array String) (= (Std.Array.empty)))))

    (type Event
      (doc "Subscription stream notifications correlated to one subscriptions/listen request.")
      (variant
        (Acknowledged Filter)
        ToolsChanged
        ResourcesChanged
        PromptsChanged
        (Updated String)
        (Task Std.Wire.Value)))

    (fn format_id ((id Std.Wire.Value)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Json.encode id)
        (text text)
        ((error _) "<invalid-id>")))

    (fn has_uri ((uris (Std.Array String)) (target String))
      (returns Bool) (effects) (errors)
      (Std.Array.any uris (~f (fn ((uri String)) (== uri target)))))

    (fn has_task_id ((task_ids (Std.Array String)) (target String))
      (returns Bool) (effects) (errors)
      (&& (TaskStatus.valid_id target)
        (Std.Array.any task_ids (~f (fn ((task_id String)) (== task_id target))))))

    (fn parse_bool_flag ((fields (Std.Map String Std.Wire.Value)) (key String))
      (returns Bool) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields key)
        (Std.Option.None false)
        ((Std.Option.Some (Std.Wire.Value.Bool flag)) flag)
        (_ (error (:mcp.params (++ "Expected boolean " key))))))

    (fn parse_uris ((fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Std.Array String))) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "resourceSubscriptions")
        (Std.Option.None (Std.Array.empty))
        ((Std.Option.Some (Std.Wire.Value.Array items))
          (do
            (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new))
            (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
            (for (item items)
              (match item
                ((Std.Wire.Value.String uri)
                  (if (Std.Bool.not (ResourceUri.valid uri))
                    (error (:mcp.params (++ "Invalid resource URI: " uri)))
                    (if (Std.Bool.not (Std.Set.contains seen uri))
                      (do
                        (set seen (Std.Set.add seen (Std.Clone.clone uri)))
                        (Std.Array.Buf.push out (Std.Clone.clone uri))))))
                (_ (error (:mcp.params "Expected string URIs in resourceSubscriptions")))))
            (Std.Array.Buf.take out)))
        (_ (error (:mcp.params "Expected array for resourceSubscriptions")))))

    (fn parse_task_ids ((fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Std.Array String))) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "taskIds")
        (Std.Option.None (Std.Array.empty))
        ((Std.Option.Some (Std.Wire.Value.Array items))
          (do
            (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new))
            (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
            (for (item items)
              (match item
                ((Std.Wire.Value.String task_id)
                  (if (Std.Bool.not (TaskStatus.valid_id task_id))
                    (error (:mcp.params "Invalid taskId: expected non-empty string"))
                    (if (Std.Bool.not (Std.Set.contains seen task_id))
                      (do
                        (set seen (Std.Set.add seen (Std.Clone.clone task_id)))
                        (Std.Array.Buf.push out (Std.Clone.clone task_id))))))
                (_ (error (:mcp.params "Expected string task IDs in taskIds")))))
            (Std.Array.Buf.take out)))
        (_ (error (:mcp.params "Expected array for taskIds")))))

    (fn parse_filter ((raw Std.Wire.Value))
      (returns (at (global) Filter)) (effects) (errors (:mcp.params String))
      (match raw
        ((Std.Wire.Value.Object fields)
          (Filter
            .tools (parse_bool_flag fields "toolsListChanged")
            .resources (parse_bool_flag fields "resourcesListChanged")
            .prompts (parse_bool_flag fields "promptsListChanged")
            .uris (parse_uris fields)
            .task_ids (parse_task_ids fields)))
        (_ (error (:mcp.params "Expected notifications object")))))

    (fn filter_value ((filter Filter))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut fields) (type (Std.Map String Std.Wire.Value)) (Std.Map.empty))
        (if (.tools filter)
          (set fields (Std.Map.put fields (~key "toolsListChanged") (~value (Std.Wire.Value.Bool true)))))
        (if (.resources filter)
          (set fields (Std.Map.put fields (~key "resourcesListChanged") (~value (Std.Wire.Value.Bool true)))))
        (if (.prompts filter)
          (set fields (Std.Map.put fields (~key "promptsListChanged") (~value (Std.Wire.Value.Bool true)))))
        (if (> (Std.Array.len (.uris filter)) 0)
          (do
            (let encoded (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
            (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
            (for (uri (.uris filter))
              (if (Std.Bool.not (Std.Set.contains seen uri))
                (do
                  (set seen (Std.Set.add seen (Std.Clone.clone uri)))
                  (Std.Array.Buf.push encoded (Std.Wire.Value.String (Std.Clone.clone uri))))))
            (set fields
              (Std.Map.put fields (~key "resourceSubscriptions")
                (~value (Std.Wire.Value.Array (Std.Array.Buf.take encoded)))))))
        (if (> (Std.Array.len (.task_ids filter)) 0)
          (do
            (let encoded (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
            (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
            (for (task_id (.task_ids filter))
              (if (Std.Bool.not (Std.Set.contains seen task_id))
                (do
                  (set seen (Std.Set.add seen (Std.Clone.clone task_id)))
                  (Std.Array.Buf.push encoded (Std.Wire.Value.String (Std.Clone.clone task_id))))))
            (set fields
              (Std.Map.put fields (~key "taskIds")
                (~value (Std.Wire.Value.Array (Std.Array.Buf.take encoded)))))))
        (Std.Wire.Value.Object fields)))

    (fn parse
      (doc "Parse and validate params.notifications from a subscriptions/listen request.")
      ((params Std.Wire.Value))
      (returns (at (global) Filter)) (effects) (errors (:mcp.params String))
      (match params
        ((Std.Wire.Value.Object fields)
          (match (Std.Map.get fields "notifications")
            ((Std.Option.Some raw) (parse_filter raw))
            (Std.Option.None (error (:mcp.params "Missing params.notifications")))))
        (_ (error (:mcp.params "Expected params object")))))

    (fn params
      (doc "Encode a subscriptions/listen params object with notifications and without _meta.")
      ((filter Filter))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map (=> "notifications" (filter_value filter)))))

    (fn allows
      (doc "Check whether filter permits event: exact URI/taskId match, list flags, and subset check for Acknowledged.")
      ((filter Filter) (event Event))
      (returns Bool) (effects) (errors)
      (match event
        ((Event.Acknowledged ack)
          (&& (|| (Std.Bool.not (.tools ack)) (.tools filter))
            (&& (|| (Std.Bool.not (.resources ack)) (.resources filter))
              (&& (|| (Std.Bool.not (.prompts ack)) (.prompts filter))
                (&& (Std.Array.all (.uris ack) (~f (fn ((uri String)) (has_uri (.uris filter) uri))))
                    (Std.Array.all (.task_ids ack) (~f (fn ((tid String)) (has_task_id (.task_ids filter) tid)))))))))
        (Event.ToolsChanged (.tools filter))
        (Event.ResourcesChanged (.resources filter))
        (Event.PromptsChanged (.prompts filter))
        ((Event.Updated uri) (has_uri (.uris filter) uri))
        ((Event.Task task)
          (match (TaskStatus.task_id task)
            ((Std.Option.Some tid) (has_task_id (.task_ids filter) tid))
            (Std.Option.None false)))))

    (fn meta_with_id ((id Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map (=> subscription_id_key (Std.Clone.clone id)))))

    (fn build_notification ((method String) (params_fields (at (global) (Std.Map String Std.Wire.Value))))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "jsonrpc" (Std.Wire.Value.String Std.JsonRpc.version))
          (=> "method" (Std.Wire.Value.String (Std.Clone.clone method)))
          (=> "params" (Std.Wire.Value.Object params_fields)))))

    (fn notification
      (doc "Encode a full JSON-RPC 2.0 subscription notification carrying subscriptionId in params._meta.")
      ((id Std.Wire.Value) (event Event))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let base (Std.Map (=> "_meta" (meta_with_id id))))
        (match event
          ((Event.Acknowledged filter)
            (build_notification acknowledged_method
              (Std.Map.put base (~key "notifications") (~value (filter_value filter)))))
          (Event.ToolsChanged
            (build_notification tools_changed_method base))
          (Event.ResourcesChanged
            (build_notification resources_changed_method base))
          (Event.PromptsChanged
            (build_notification prompts_changed_method base))
          ((Event.Updated uri)
            (build_notification updated_method
              (Std.Map.put base (~key "uri") (~value (Std.Wire.Value.String (Std.Clone.clone uri))))))
          ((Event.Task task)
            (do
              (let task_fields
                (match task
                  ((Std.Wire.Value.Object entries)
                    (Std.Map.remove (Std.Map.remove (Std.Clone.clone entries) "_meta") "resultType"))
                  (_ (Std.Map.empty))))
              (build_notification task_method
                (Std.Map.put task_fields (~key "_meta") (~value (meta_with_id id)))))))))

    (fn check_subscription_id ((params_fields (Std.Map String Std.Wire.Value)) (expected Std.Wire.Value))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Map.get params_fields "_meta")
        (Std.Option.None (error (:mcp.protocol "Missing params._meta")))
        ((Std.Option.Some (Std.Wire.Value.Object meta_fields))
          (match (Std.Map.get meta_fields subscription_id_key)
            (Std.Option.None
              (error (:mcp.protocol (++ "Missing " (++ subscription_id_key " in params._meta")))))
            ((Std.Option.Some actual)
              (if (Std.Bool.not (Protocol.valid_id actual))
                (error (:mcp.protocol "Invalid subscriptionId: expected string or integer"))
                (if (!= actual expected)
                  (error (:mcp.protocol
                    (interpolate "Mismatched subscriptionId: expected " (hole (format_id expected))
                      ", got " (hole (format_id actual))))))))))
        (_ (error (:mcp.protocol "Expected params._meta object")))))

    (fn decode_payload ((method String) (params_fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) Event)) (effects) (errors (:mcp.protocol String))
      (if (== method acknowledged_method)
        (match (Std.Map.get params_fields "notifications")
          ((Std.Option.Some raw)
            (match (parse_filter raw)
              (filter (Event.Acknowledged filter))
              ((error (:mcp.params detail)) (error (:mcp.protocol detail)))))
          (Std.Option.None (error (:mcp.protocol "Missing params.notifications"))))
        (if (== method tools_changed_method)
          Event.ToolsChanged
          (if (== method resources_changed_method)
            Event.ResourcesChanged
            (if (== method prompts_changed_method)
              Event.PromptsChanged
              (if (== method updated_method)
                (match (Std.Map.get params_fields "uri")
                  ((Std.Option.Some (Std.Wire.Value.String uri))
                    (if (ResourceUri.valid uri)
                      (Event.Updated (Std.Clone.clone uri))
                      (error (:mcp.protocol (++ "Invalid resource URI: " uri)))))
                  (_ (error (:mcp.protocol "Expected string uri in resources/updated params"))))
                (if (== method task_method)
                  (Event.Task (TaskStatus.decode_notification_params params_fields))
                  (error (:mcp.protocol (++ "Unknown subscription notification method: " method))))))))))

    (fn decode
      (doc "Validate and decode a full JSON-RPC 2.0 subscription notification correlated to expected.")
      ((raw Std.Wire.Value) (expected Std.Wire.Value))
      (returns (at (global) Event)) (effects) (errors (:mcp.protocol String))
      (do
        (if (Std.Bool.not (Protocol.valid_id expected))
          (error (:mcp.protocol "Expected subscription id must be a string or integer")))
        (let fields
          (match raw
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.protocol "Expected JSON-RPC notification object")))))
        (if (!= (Std.Map.get fields "jsonrpc") (Std.Option.Some (Std.Wire.Value.String Std.JsonRpc.version)))
          (error (:mcp.protocol "Expected jsonrpc \"2.0\"")))
        (if (Std.Map.contains fields "id")
          (error (:mcp.protocol "Expected notification without id")))
        (if (|| (Std.Map.contains fields "result") (Std.Map.contains fields "error"))
          (error (:mcp.protocol "Notification cannot contain result or error")))
        (let method
          (match (Std.Map.get fields "method")
            ((Std.Option.Some (Std.Wire.Value.String name))
              (if (Std.String.is_empty name)
                (error (:mcp.protocol "Expected non-empty notification method"))
                name))
            (_ (error (:mcp.protocol "Expected string notification method")))))
        (let params_fields
          (match (Std.Map.get fields "params")
            ((Std.Option.Some (Std.Wire.Value.Object entries)) entries)
            (_ (error (:mcp.protocol "Expected object notification params")))))
        (check_subscription_id params_fields expected)
        (decode_payload method params_fields)))

    (fn finish
      (doc "Encode the final JSON-RPC 2.0 completion response for a subscriptions/listen request.")
      ((id Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "jsonrpc" (Std.Wire.Value.String Std.JsonRpc.version))
          (=> "id" (Std.Clone.clone id))
          (=> "result"
            (Std.Wire.Value.Object
              (Std.Map
                (=> "resultType" (Std.Wire.Value.String "complete"))
                (=> "_meta" (meta_with_id id))))))))))
