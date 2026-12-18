(mount Mcp)
(mount JsonSchema)

(add
  (module Tools
    (doc "Typed tools with dynamic content blocks and July tool metadata.")

    (fn text_parts
      (doc "Build a single text result from fragments without formatting or copying the completed string.")
      ((parts (Std.Array String))) (returns (at (global) Mcp.ToolResult)) (effects) (errors)
      (do
        (let (mut size) 0)
        (for (part parts) (set size (+ size (Std.String.byte_len part))))
        (let buf (Std.String.Buf.new (~capacity size)))
        (for (part parts) (Std.String.Buf.push_str buf part))
        (Mcp.ToolResult .content [(Mcp.Content.Text .text (Std.String.Buf.take buf))])))

    (type Annotations
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.title (Std.Option String) (= Std.Option.None))
        (.read_only (Std.Option Bool) (= Std.Option.None) (meta (Std.Wire.name "readOnlyHint")))
        (.destructive (Std.Option Bool) (= Std.Option.None) (meta (Std.Wire.name "destructiveHint")))
        (.idempotent (Std.Option Bool) (= Std.Option.None) (meta (Std.Wire.name "idempotentHint")))
        (.open_world (Std.Option Bool) (= Std.Option.None) (meta (Std.Wire.name "openWorldHint")))))
    (module (behavior derived (Std.Clone Annotations)))

    (type Icon Metadata.Icon)

    (type Definition
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.name String)
        (.description (Std.Option String) (= Std.Option.None))
        (.input_schema Std.Wire.Value (meta (Std.Wire.name "inputSchema")))
        (.output_schema (Std.Option Std.Wire.Value) (= Std.Option.None) (meta (Std.Wire.name "outputSchema")))
        (.title (Std.Option String) (= Std.Option.None))
        (.annotations (Std.Option Annotations) (= Std.Option.None))
        (.icons (Std.Option (Std.Array Icon)) (= Std.Option.None))
        (.meta (Std.Option (Std.Map String Std.Wire.Value)) (= Std.Option.None) (meta (Std.Wire.name "_meta")))))

    (type Result
      (record
        (.content (Std.Array Std.Wire.Value))
        (.structured_content (Std.Option Std.Wire.Value) (= Std.Option.None))
        (.is_error Bool (= false))))

    (type Tool
      (types 'ctx (effects 'e))
      (record
        (.definition (at (global) Definition))
        (.invoke (at (global) (fn (Std.Wire.Value 'ctx) (at (global) Result) (effects 'e))))))

    (fn define
      (types ('input Std.Wire.Decode JsonSchema.Schema) 'ctx (effects 'e))
      ((~name String) (~description String)
        (~handle (at (global) (fn ('input 'ctx) (at (global) Result) (effects 'e))))
        (?title String) (?output_schema Std.Wire.Value) (?annotations Annotations)
        (?icons (Std.Array Icon)) (?meta (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Tool 'ctx 'e))) (effects) (errors)
      (Tool
        .definition (Definition .name (Std.Clone.clone name) .description (Std.Option.Some (Std.Clone.clone description))
          .input_schema (Mcp.schema_of .a 'input) .output_schema (Std.Clone.clone output_schema)
          .title (Std.Clone.clone title) .annotations (Std.Clone.clone annotations)
          .icons (Std.Clone.clone icons) .meta (Std.Clone.clone meta))
        .invoke (fn ((raw Std.Wire.Value) (ctx 'ctx)) (returns (at (global) Result))
          (match (Std.Wire.from_value raw)
            (args (handle args ctx))
            ((error (:wire.decode err))
              (Result .content [(Prompts.text_content (Std.Wire.DecodeError.to_string err))] .is_error true))))))

    (fn validate ((definition Definition)) (returns Unit) (effects) (errors (:mcp.registry String))
      (do
        (if (!= (Std.Wire.Value.get (.input_schema definition) "type")
                (Std.Option.Some (Std.Wire.Value.String "object")))
          (error (:mcp.registry "Tool input must have an object schema")))
        (if (let (Std.Option.Some schema) (.output_schema definition))
          (match schema
            ((Std.Wire.Value.Object fields) (when (PromptContent.valid_optional_string fields "$schema")) ())
            (_ (error (:mcp.registry "Tool output schema must be a JSON Schema object")))))
        (if (let (Std.Option.Some icons) (.icons definition))
          (for (icon icons)
            (if (Std.Bool.not (match (Std.Wire.to_value icon)
                  ((error _) false)
                  (raw (PromptContent.valid_icon raw))))
              (error (:mcp.registry "Invalid tool icon")))))))))
