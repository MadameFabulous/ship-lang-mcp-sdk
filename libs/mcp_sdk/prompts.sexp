(mount Std)

(add
  (module Prompts
    (doc "Native MCP prompt definitions, registry validation, lookup, and prompts/get invocation.")

    (type Argument
      (doc "Wire description of one prompt argument.")
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.name String)
        (.description (Std.Option String) (= Std.Option.None))
        (.required Bool (= false))
        (.title (Std.Option String) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Argument)))
    (module (behavior derived (Std.Wire.Encode Argument)))
    (module (behavior derived (Std.Wire.Decode Argument)))

    (type Definition
      (doc "Wire description of a prompt returned in prompts/list.")
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.name String)
        (.description (Std.Option String) (= Std.Option.None))
        (.icons (Std.Option (Std.Array Metadata.Icon)) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.meta (Std.Option (Std.Map String Std.Wire.Value)) (= Std.Option.None) (meta (Std.Wire.name "_meta") (Std.Wire.none Omit)))
        (.arguments (Std.Option (Std.Array Argument)) (= Std.Option.None))
        (.title (Std.Option String) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Definition)))
    (module (behavior derived (Std.Wire.Encode Definition)))
    (module (behavior derived (Std.Wire.Decode Definition)))

    (type Message
      (doc "One prompt message with a speaker role and MCP content block.")
      (meta (Std.Wire.unknown Ignore))
      (record
        (.role String)
        (.content Std.Wire.Value)))

    (module (behavior derived (Std.Clone Message)))
    (module (behavior derived (Std.Wire.Encode Message)))
    (module (behavior derived (Std.Wire.Decode Message)))

    (type Rendered
      (doc "Rendered prompt messages and optional description returned by prompts/get.")
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.messages (Std.Array Message))
        (.description (Std.Option String) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Rendered)))
    (module (behavior derived (Std.Wire.Encode Rendered)))
    (module (behavior derived (Std.Wire.Decode Rendered)))

    (type Prompt
      (doc "A registered prompt definition paired with its effectful render callback.")
      (types 'ctx (effects 'e))
      (record
        (.definition (at (global) Definition))
        (.render
          (at (global)
            (fn ((Std.Map String String) 'ctx) (at (global) Rendered)
              (effects 'e)
              (errors (:mcp.params String) (:mcp.internal String)))))))

    (fn prompt
      (doc "Construct a Prompt from its wire Definition and render callback.")
      (types 'ctx (effects 'e))
      ((~definition Definition)
        (~render
          (at (global)
            (fn ((Std.Map String String) 'ctx) (at (global) Rendered)
              (effects 'e)
              (errors (:mcp.params String) (:mcp.internal String))))))
      (returns (at (global) (Prompt 'ctx 'e))) (effects) (errors)
      (Prompt .definition (Std.Clone.clone definition) .render render))

    (fn message
      (doc "Construct a Message with the given role and arbitrary content block.")
      ((role String) (content Std.Wire.Value))
      (returns (at (global) Message)) (effects) (errors)
      (Message .role (Std.Clone.clone role) .content (Std.Clone.clone content)))

    (fn text_content
      (doc "Construct an MCP text content block.")
      ((text String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "type" (Std.Wire.Value.String "text"))
          (=> "text" (Std.Wire.Value.String (Std.Clone.clone text))))))

    (fn text_message
      (doc "Construct a Message containing a text content block.")
      ((role String) (text String))
      (returns (at (global) Message)) (effects) (errors)
      (Message .role (Std.Clone.clone role) .content (text_content text)))

    (fn user_text
      (doc "Construct a user-role text Message.")
      ((text String))
      (returns (at (global) Message)) (effects) (errors)
      (text_message "user" text))

    (fn assistant_text
      (doc "Construct an assistant-role text Message.")
      ((text String))
      (returns (at (global) Message)) (effects) (errors)
      (text_message "assistant" text))

    (fn image_content
      (doc "Construct an MCP image content block with base64 data and MIME type.")
      ((~data String) (~mime_type String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "type" (Std.Wire.Value.String "image"))
          (=> "data" (Std.Wire.Value.String (Std.Clone.clone data)))
          (=> "mimeType" (Std.Wire.Value.String (Std.Clone.clone mime_type))))))

    (fn image_message
      (doc "Construct a Message containing an image content block.")
      ((role String) (~data String) (~mime_type String))
      (returns (at (global) Message)) (effects) (errors)
      (Message .role (Std.Clone.clone role) .content (image_content ~data ~mime_type)))

    (fn embedded_text_resource
      (doc "Construct an MCP embedded text resource content block with optional MIME type.")
      ((~uri String) (~text String) (?mime_type String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let base
          (Std.Map
            (=> "uri" (Std.Wire.Value.String (Std.Clone.clone uri)))
            (=> "text" (Std.Wire.Value.String (Std.Clone.clone text)))))
        (let resource
          (match mime_type
            (Std.Option.None base)
            ((Std.Option.Some value)
              (Std.Map.put base (~key "mimeType") (~value (Std.Wire.Value.String (Std.Clone.clone value)))))))
        (Std.Wire.Value.Object
          (Std.Map
            (=> "type" (Std.Wire.Value.String "resource"))
            (=> "resource" (Std.Wire.Value.Object resource))))))

    (fn embedded_blob_resource
      (doc "Construct an MCP embedded base64 blob resource content block with optional MIME type.")
      ((~uri String) (~blob String) (?mime_type String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let base
          (Std.Map
            (=> "uri" (Std.Wire.Value.String (Std.Clone.clone uri)))
            (=> "blob" (Std.Wire.Value.String (Std.Clone.clone blob)))))
        (let resource
          (match mime_type
            (Std.Option.None base)
            ((Std.Option.Some value)
              (Std.Map.put base (~key "mimeType") (~value (Std.Wire.Value.String (Std.Clone.clone value)))))))
        (Std.Wire.Value.Object
          (Std.Map
            (=> "type" (Std.Wire.Value.String "resource"))
            (=> "resource" (Std.Wire.Value.Object resource))))))

    (fn embedded_text_message
      (doc "Construct a Message containing an embedded text resource with optional MIME type.")
      ((role String) (~uri String) (~text String) (?mime_type String))
      (returns (at (global) Message)) (effects) (errors)
      (Message .role (Std.Clone.clone role)
        .content (embedded_text_resource ~uri ~text (?mime_type mime_type))))

    (fn embedded_blob_message
      (doc "Construct a Message containing an embedded base64 blob resource with optional MIME type.")
      ((role String) (~uri String) (~blob String) (?mime_type String))
      (returns (at (global) Message)) (effects) (errors)
      (Message .role (Std.Clone.clone role)
        .content (embedded_blob_resource ~uri ~blob (?mime_type mime_type))))

    (fn validate
      (doc "Verify prompt definitions once at registration time.")
      (types 'ctx (effects 'e))
      ((prompts (Std.Array (Prompt 'ctx 'e))))
      (returns Unit) (effects) (errors (:mcp.registry String))
      (do
        (let (mut seen_prompts) (type (Std.Set String)) (Std.Set.empty))
        (for (p prompts)
          (let def (.definition p))
          (let name (.name def))
          (Metadata.validate "prompts" def)
          (if (Std.String.is_empty name)
            (error (:mcp.registry "Prompt names cannot be empty")))
          (if (Std.Set.contains seen_prompts name)
            (error (:mcp.registry (++ "Duplicate prompt name: " name))))
          (match (.arguments def)
            (Std.Option.None ())
            ((Std.Option.Some declared)
              (do
                (let (mut seen_args) (type (Std.Set String)) (Std.Set.empty))
                (for (arg declared)
                  (let arg_name (.name arg))
                  (if (Std.String.is_empty arg_name)
                    (error (:mcp.registry
                      (interpolate "Prompt argument names cannot be empty in prompt: " (hole name)))))
                  (if (Std.Set.contains seen_args arg_name)
                    (error (:mcp.registry
                      (interpolate "Duplicate prompt argument " (hole arg_name) " in prompt: " (hole name)))))
                  (set seen_args (Std.Set.add seen_args arg_name))))))
          (set seen_prompts (Std.Set.add seen_prompts name)))))

    (fn definitions
      (doc "Project registered prompts to their wire definitions in registration order.")
      (types 'ctx (effects 'e))
      ((prompts (Std.Array (Prompt 'ctx 'e))))
      (returns (at (global) (Std.Array Definition))) (effects) (errors)
      (Std.Array.map prompts
        (~f (fn ((p (Prompt 'ctx 'e))) (returns (at (global) Definition))
          (Std.Clone.clone (.definition p))))))

    (fn find
      (doc "Look up a prompt by exact name.")
      (types 'ctx (effects 'e))
      ((prompts (Std.Array (Prompt 'ctx 'e))) (name String))
      (returns (Std.Option (Prompt 'ctx 'e))) (effects) (errors)
      (Std.Array.find prompts (~f (fn ((item (Prompt 'ctx 'e))) (== (.name (.definition item)) name)))))

    (fn parse_arguments
      ((fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Std.Map String String))) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "arguments")
        (Std.Option.None (Std.Map.empty))
        ((Std.Option.Some (Std.Wire.Value.Object raw_args))
          (do
            (let (mut parsed) (type (at (global) (Std.Map String String))) (Std.Map.empty))
            (for (entry (Std.Map.entries raw_args))
              (match (.value entry)
                ((Std.Wire.Value.String text)
                  (set parsed
                    (Std.Map.put parsed
                      (~key (Std.Clone.clone (.key entry)))
                      (~value (Std.Clone.clone text)))))
                (_
                  (error (:mcp.params
                    (interpolate "Expected a string value for prompt argument: " (hole (.key entry))))))))
            parsed))
        (_ (error (:mcp.params "Expected an arguments object")))))

    (fn check_required
      ((definition Definition) (args (Std.Map String String)))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (.arguments definition)
        (Std.Option.None ())
        ((Std.Option.Some declared)
          (for (arg declared)
            (if (&& (.required arg) (Std.Bool.not (Std.Map.contains args (.name arg))))
              (error (:mcp.params
                (interpolate "Missing required prompt argument: " (hole (.name arg))))))))))

    (fn get
      (doc "Validate prompts/get parameters, resolve the prompt, and invoke its render callback.")
      (types 'ctx (effects 'e))
      ((prompts (Std.Array (Prompt 'ctx 'e))) (params Std.Wire.Value) (ctx 'ctx))
      (returns (at (global) Rendered)) (effects 'e) (errors (:mcp.params String) (:mcp.internal String))
      (do
        (let fields
          (match params
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a params object")))))
        (if (|| (Std.Map.contains fields "requestState")
                (Std.Map.contains fields "inputResponses"))
          (error (:mcp.params "This server cannot resume prompts/get with requestState or inputResponses")))
        (let name
          (match (Std.Map.get fields "name")
            ((Std.Option.Some (Std.Wire.Value.String key))
              (if (Std.String.is_empty key)
                (error (:mcp.params "Expected a nonempty string prompt name"))
                key))
            (_ (error (:mcp.params "Expected a string prompt name")))))
        (let target
          (match (find prompts name)
            ((Std.Option.Some found) found)
            (Std.Option.None (error (:mcp.params "Unknown prompt. Use prompts/list to see available names")))))
        (let args (parse_arguments fields))
        (check_required (.definition target) args)
        (target.render args ctx)))))
