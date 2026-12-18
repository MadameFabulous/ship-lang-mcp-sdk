(mount Std)

(add
  (module ClientResult
    (doc "Typed views of final results. Keep the original object for metadata and extensions.")
    (type Cache
      (record
        (.ttl_ms Int (meta (Std.Wire.name "ttlMs")))
        (.scope String (meta (Std.Wire.name "cacheScope")))))

    (type Implementation Metadata.Implementation)

    (type Discovery
      (record
        (.server_info (Std.Option Implementation))
        (.supported_versions (Std.Array String))
        (.capabilities (Std.Map String Std.Wire.Value))
        (.instructions (Std.Option String) (= Std.Option.None))
        (.cache Cache)
        (.raw Std.Wire.Value)))

    (type Tool Tools.Definition)

    (type Page
      (record
        (.tools (Std.Array Tool))
        (.next_cursor (Std.Option String))
        (.cache Cache)
        (.raw Std.Wire.Value)))

    (type Listing (types 'a)
      (record
        (.items (Std.Array 'a))
        (.next_cursor (Std.Option String))
        (.cache Cache)
        (.raw Std.Wire.Value)))

    (type ResourcePage (Listing Resources.Definition))
    (type TemplatePage (Listing Resources.TemplateDefinition))
    (type PromptPage (Listing Prompts.Definition))

    (type Read
      (record (.contents (Std.Array Resources.Content)) (.cache Cache) (.raw Std.Wire.Value)))

    (type Prompt
      (record
        (.messages (Std.Array Prompts.Message))
        (.description (Std.Option String))
        (.raw Std.Wire.Value)))

    (type Completion
      (record (.completion Completions.Suggestions) (.raw Std.Wire.Value)))

    (fn completion ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Completion)) (effects) (errors (:mcp.protocol String))
      (do
        (complete raw)
        (Completion .completion (Completions.decode (field raw "completion" .a Std.Wire.Value)) .raw raw)))

    (type Call
      (record
        (.content (Std.Array Std.Wire.Value))
        (.structured_content (Std.Option Std.Wire.Value))
        (.is_error Bool)
        (.raw Std.Wire.Value)))

    (fn complete ((raw Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.protocol String))
      (match (Std.Wire.Value.get raw "resultType")
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String "complete"))) ())
        (_ (error (:mcp.protocol "Expected resultType complete")))))

    (fn field (types ('a Std.Wire.Decode)) ((raw Std.Wire.Value) (key String))
      (returns (at (global) 'a)) (effects) (errors (:mcp.protocol String))
      (match (Std.Wire.Value.get raw key)
        (Std.Option.None (error (:mcp.protocol (++ "Missing result field " key))))
        ((Std.Option.Some value)
          (match (Std.Wire.from_value value .a 'a)
            (decoded decoded)
            ((error (:wire.decode err))
              (error (:mcp.protocol
                (interpolate "Invalid " (hole key) ": " (hole (Std.Wire.DecodeError.to_string err))))))))))

    (fn cache ((raw Std.Wire.Value))
      (returns (at (global) Cache)) (effects) (errors (:mcp.protocol String))
      (do
        (complete raw)
        (let hints
          (match (Std.Wire.from_open_object raw .a Cache)
            (value value)
            ((error _) (error (:mcp.protocol "Expected ttlMs and cacheScope")))))
        (if (|| (< (.ttl_ms hints) 0) (Std.Bool.not (matches (.scope hints) (or "public" "private"))))
          (error (:mcp.protocol "Invalid ttlMs or cacheScope")))
        hints))

    (fn discovery ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Discovery)) (effects) (errors (:mcp.protocol String))
      (do
        (let hints (cache raw))
        (let versions (field raw "supportedVersions" .a (Std.Array String)))
        (if (Std.Bool.not (Std.Array.any versions (~f (fn ((v String)) (== v Protocol.version)))))
          (error (:mcp.protocol (++ "Server does not advertise MCP " Protocol.version))))
        (let caps (field raw "capabilities" .a (Std.Map String Std.Wire.Value)))
        (for (key ["logging" "extensions" "experimental" "completions"])
          (match (Std.Map.get caps key)
            (Std.Option.None ())
            ((Std.Option.Some (Std.Wire.Value.Object entries))
              (if (matches key (or "extensions" "experimental"))
                (for (entry (Std.Map.entries entries))
                  (if (Std.Bool.not (matches (.value entry) (Std.Wire.Value.Object _)))
                    (error (:mcp.protocol (++ "Expected capability objects in " key)))))))
            (_ (error (:mcp.protocol (++ "Expected capability object for " key))))))
        (for (key ["tools" "resources" "prompts"])
          (match (Std.Map.get caps key)
            (Std.Option.None ())
            ((Std.Option.Some (Std.Wire.Value.Object flags))
              (for (flag ["listChanged" "subscribe"])
                (match (Std.Map.get flags flag)
                  ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Bool _))) ())
                  (_ (error (:mcp.protocol (interpolate "Invalid " (hole key) " capability flag " (hole flag))))))))
            (_ (error (:mcp.protocol (++ "Expected capability object for " key))))))
        (let instructions
          (match (Std.Wire.Value.get raw "instructions")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String text)) (Std.Option.Some text))
            (_ (error (:mcp.protocol "Expected a string instructions")))))
        (let info
          (match (Std.Wire.Value.get raw "_meta")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.Object fields))
              (match (Std.Map.get fields "io.modelcontextprotocol/serverInfo")
                (Std.Option.None Std.Option.None)
                ((Std.Option.Some value)
                  (if (Metadata.valid "serverInfo" value)
                    (match (Std.Wire.from_value value .a Implementation)
                      (identity (Std.Option.Some identity))
                      ((error _) (error (:mcp.protocol "Expected name and version in serverInfo"))))
                    (error (:mcp.protocol "Invalid serverInfo metadata"))))))
            (_ (error (:mcp.protocol "Expected an object in result._meta")))))
        (Discovery
          .server_info info
          .supported_versions versions
          .capabilities caps
          .instructions instructions
          .cache hints
          .raw raw)))

    (fn listing (types ('a Std.Wire.Decode)) ((raw (at (global) Std.Wire.Value)) (key String))
      (returns (at (global) (Listing 'a))) (effects) (errors (:mcp.protocol String))
      (do
        (let hints (cache raw))
        (if (matches key (or "resources" "resourceTemplates" "prompts"))
          (if (let (Std.Option.Some (Std.Wire.Value.Array entries)) (Std.Wire.Value.get raw key))
            (for (entry entries)
              (if (Std.Bool.not (Metadata.valid key entry))
                (error (:mcp.protocol (++ "Invalid metadata in " key)))))))
        (let items (field raw key .a (Std.Array 'a)))
        (let next
          (match (Std.Wire.Value.get raw "nextCursor")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String s)) (Std.Option.Some s))
            (_ (error (:mcp.protocol "Expected a string nextCursor")))))
        (Listing .items items .next_cursor next .cache hints .raw raw)))

    (fn require_non_null ((fields Std.Wire.Value) (keys (Std.Array String)))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (for (key keys)
        (if (== (Std.Wire.Value.get fields key) (Std.Option.Some Std.Wire.Value.Null))
          (error (:mcp.protocol (++ "Unexpected null in tool field " key))))))

    (fn decode_tool ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Tool)) (effects) (errors (:mcp.protocol String))
      (do
        ; Wire.Decode accepts null for Option. The protocol only allows these fields to be absent.
        (require_non_null raw ["title" "description" "outputSchema" "annotations" "icons" "_meta"])
        (if (let (Std.Option.Some hints) (Std.Wire.Value.get raw "annotations"))
          (require_non_null hints ["title" "readOnlyHint" "destructiveHint" "idempotentHint" "openWorldHint"]))
        (if (let (Std.Option.Some (Std.Wire.Value.Array icons)) (Std.Wire.Value.get raw "icons"))
          (for (icon icons) (require_non_null icon ["theme" "mimeType" "sizes"])))
        (let tool (match (Std.Wire.from_value raw .a Tools.Definition)
          ((error _) (error (:mcp.protocol "Invalid tool definition")))
          (decoded decoded)))
        (match (Tools.validate tool)
          ((error (:mcp.registry msg)) (error (:mcp.protocol msg)))
          (_ tool))))

    (fn page ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Page)) (effects) (errors (:mcp.protocol String))
      (do
        (let result (listing raw "tools" .a Std.Wire.Value))
        (let out (type (Std.Array.Buf Tool)) (Std.Array.Buf.new (~capacity (Std.Array.len (.items result)))))
        (for (item (.items result)) (Std.Array.Buf.push out (decode_tool item)))
        (Page .tools (Std.Array.Buf.take out) .next_cursor (.next_cursor result) .cache (.cache result) .raw raw)))

    (fn final_result ((raw (at (global) Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.protocol String) (:mcp.input_required Std.Wire.Value))
      (if (== (Std.Wire.Value.get raw "resultType") (Std.Option.Some (Std.Wire.Value.String "input_required")))
        (error (:mcp.input_required raw))
        (complete raw)))

    (fn read ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Read)) (effects) (errors (:mcp.protocol String) (:mcp.input_required Std.Wire.Value))
      (do
        (final_result raw)
        (let contents (field raw "contents" .a (Std.Array Resources.Content)))
        (if (Std.Bool.not (Std.Array.all contents (~f Resources.valid_content)))
          (error (:mcp.protocol "Expected a valid resource URI and exactly one text or blob payload")))
        (Read .contents contents .cache (cache raw) .raw raw)))

    (fn prompt ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Prompt)) (effects) (errors (:mcp.protocol String) (:mcp.input_required Std.Wire.Value))
      (do
        (final_result raw)
        (let rendered
          (match (Std.Wire.from_value raw .a Prompts.Rendered)
            (parsed parsed)
            ((error _) (error (:mcp.protocol "Expected prompt messages and optional description")))))
        (if (Std.Bool.not (PromptContent.valid (.messages rendered)))
          (error (:mcp.protocol "Invalid prompt message role or content")))
        (Prompt .messages (.messages rendered) .description (.description rendered) .raw raw)))

    (fn call ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Call)) (effects) (errors (:mcp.protocol String) (:mcp.input_required Std.Wire.Value))
      (do
        (final_result raw)
        (match (Std.Wire.Value.get raw "_meta")
          ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Object _))) ())
          (_ (error (:mcp.protocol "Expected an object in result._meta"))))
        (let content
          (match (Std.Wire.Value.get raw "content")
            ((Std.Option.Some (Std.Wire.Value.Array items)) items)
            (_ (field raw "content" .a (Std.Array Std.Wire.Value)))))
        (for (block content)
          (if (Std.Bool.not (PromptContent.valid_tool_block block))
            (error (:mcp.protocol "Invalid tool content block"))))
        (let failed
          (match (Std.Wire.Value.get raw "isError")
            (Std.Option.None false)
            ((Std.Option.Some (Std.Wire.Value.Bool flag)) flag)
            (_ (error (:mcp.protocol "Expected a boolean isError")))))
        (Call .content content .structured_content (Std.Wire.Value.get raw "structuredContent")
          .is_error failed .raw raw)))))
