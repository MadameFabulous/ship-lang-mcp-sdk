(mount Std)

(add
  (module Completions
    (doc "Native MCP completion/complete request/response codec, validation, provider type, and prefix-matching helper.")

    (let max_values 100)

    (type Reference
      (doc "Completion target referring to a prompt by name or a resource/template by URI.")
      (variant
        (Prompt String)
        (Resource String)))

    (module (behavior derived (Std.Clone Reference)))

    (type Query
      (doc "Validated completion/complete parameters without _meta.")
      (record
        (.reference Reference)
        (.name String)
        (.value String)
        (.arguments (Std.Map String String) (= (Std.Map.empty)))))

    (module (behavior derived (Std.Clone Query)))

    (type Suggestions
      (doc "Completion suggestions returned inside the MCP completion object.")
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.values (Std.Array String))
        (.total (Std.Option Int) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.has_more (Std.Option Bool) (= Std.Option.None)
          (meta (Std.Wire.name "hasMore") (Std.Wire.none Omit)))))

    (module (behavior derived (Std.Clone Suggestions)))
    (module (behavior derived (Std.Wire.Encode Suggestions)))
    (module (behavior derived (Std.Wire.Decode Suggestions)))

    (type Provider
      (doc "Effectful completion provider for a validated Query and application context.")
      (types 'ctx (effects 'e))
      (fn (Query 'ctx) (at (global) Suggestions)
        (effects 'e)
        (errors (:mcp.params String) (:mcp.internal String))))

    (fn parse_reference ((fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) Reference)) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "ref")
        ((Std.Option.Some (Std.Wire.Value.Object ref_fields))
          (match (Std.Map.get ref_fields "type")
            ((Std.Option.Some (Std.Wire.Value.String "ref/prompt"))
              (do
                (match (Std.Map.get ref_fields "title")
                  ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
                  (_ (error (:mcp.params "Expected a string title in prompt reference"))))
                (match (Std.Map.get ref_fields "name")
                  ((Std.Option.Some (Std.Wire.Value.String name))
                    (if (Std.String.is_empty name)
                      (error (:mcp.params "Expected a nonempty prompt reference name"))
                      (Reference.Prompt (Std.Clone.clone name))))
                  (_ (error (:mcp.params "Expected a string prompt reference name"))))))
            ((Std.Option.Some (Std.Wire.Value.String "ref/resource"))
              (match (Std.Map.get ref_fields "uri")
                ((Std.Option.Some (Std.Wire.Value.String uri))
                  (if (Std.String.is_empty uri)
                    (error (:mcp.params "Expected a nonempty resource reference URI"))
                    (Reference.Resource (Std.Clone.clone uri))))
                (_ (error (:mcp.params "Expected a string resource reference URI")))))
            (_ (error (:mcp.params "Expected ref.type to be \"ref/prompt\" or \"ref/resource\"")))))
        (_ (error (:mcp.params "Expected a ref object")))))

    (fn parse_argument ((fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) (tuple String String))) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "argument")
        ((Std.Option.Some (Std.Wire.Value.Object arg_fields))
          (do
            (let name
              (match (Std.Map.get arg_fields "name")
                ((Std.Option.Some (Std.Wire.Value.String key))
                  (if (Std.String.is_empty key)
                    (error (:mcp.params "Expected a nonempty argument name"))
                    (Std.Clone.clone key)))
                (_ (error (:mcp.params "Expected a string argument name")))))
            (let value
              (match (Std.Map.get arg_fields "value")
                ((Std.Option.Some (Std.Wire.Value.String text)) (Std.Clone.clone text))
                (_ (error (:mcp.params "Expected a string argument value")))))
            (tuple name value)))
        (_ (error (:mcp.params "Expected an argument object")))))

    (fn parse_context ((fields (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Std.Map String String))) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "context")
        (Std.Option.None (Std.Map.empty))
        ((Std.Option.Some (Std.Wire.Value.Object ctx_fields))
          (match (Std.Map.get ctx_fields "arguments")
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
                        (interpolate "Expected a string value for context argument: " (hole (.key entry))))))))
                parsed))
            (_ (error (:mcp.params "Expected a context.arguments object")))))
        (_ (error (:mcp.params "Expected a context object")))))

    (fn parse
      (doc "Validate and parse completion/complete request parameters into a Query.")
      ((params Std.Wire.Value))
      (returns (at (global) Query)) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match params
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a params object")))))
        (let reference (parse_reference fields))
        (let (tuple name value) (parse_argument fields))
        (let arguments (parse_context fields))
        (Query .reference reference .name name .value value .arguments arguments)))

    (fn params
      (doc "Encode a Query into completion/complete request parameters without _meta.")
      ((query Query))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let ref_value
          (match (.reference query)
            ((Reference.Prompt name)
              (Std.Wire.Value.Object
                (Std.Map
                  (=> "type" (Std.Wire.Value.String "ref/prompt"))
                  (=> "name" (Std.Wire.Value.String (Std.Clone.clone name))))))
            ((Reference.Resource uri)
              (Std.Wire.Value.Object
                (Std.Map
                  (=> "type" (Std.Wire.Value.String "ref/resource"))
                  (=> "uri" (Std.Wire.Value.String (Std.Clone.clone uri))))))))
        (let arg_value
          (Std.Wire.Value.Object
            (Std.Map
              (=> "name" (Std.Wire.Value.String (Std.Clone.clone (.name query))))
              (=> "value" (Std.Wire.Value.String (Std.Clone.clone (.value query)))))))
        (let base
          (Std.Map
            (=> "ref" ref_value)
            (=> "argument" arg_value)))
        (if (Std.Map.is_empty (.arguments query))
          (Std.Wire.Value.Object base)
          (do
            (let (mut ctx_args) (type (at (global) (Std.Map String Std.Wire.Value))) (Std.Map.empty))
            (for (entry (Std.Map.entries (.arguments query)))
              (set ctx_args
                (Std.Map.put ctx_args
                  (~key (Std.Clone.clone (.key entry)))
                  (~value (Std.Wire.Value.String (Std.Clone.clone (.value entry)))))))
            (let ctx_value
              (Std.Wire.Value.Object
                (Std.Map (=> "arguments" (Std.Wire.Value.Object ctx_args)))))
            (Std.Wire.Value.Object (Std.Map.put base (~key "context") (~value ctx_value)))))))

    (fn valid
      (doc "Verify completion suggestions satisfy MCP bounds and total/hasMore invariants.")
      ((suggestions Suggestions))
      (returns Bool) (effects) (errors)
      (do
        (let count (Std.Array.len (.values suggestions)))
        (if (> count max_values)
          false
          (match (.total suggestions)
            (Std.Option.None true)
            ((Std.Option.Some total)
              (if (< total count)
                false
                (match (.has_more suggestions)
                  (Std.Option.None true)
                  ((Std.Option.Some more) (== more (> total count))))))))))

    (fn decode
      (doc "Strictly decode and validate the completion subobject from a completion/complete result.")
      ((value Std.Wire.Value))
      (returns (at (global) Suggestions)) (effects) (errors (:mcp.protocol String))
      (do
        (let fields
          (match value
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.protocol "Expected a completion object")))))
        (let raw_values
          (match (Std.Map.get fields "values")
            (Std.Option.None (error (:mcp.protocol "Missing completion values")))
            ((Std.Option.Some (Std.Wire.Value.Array items)) items)
            (_ (error (:mcp.protocol "Expected an array for completion values")))))
        (let count (Std.Array.len raw_values))
        (if (> count max_values)
          (error (:mcp.protocol "Completion values cannot exceed 100 items")))
        (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new (~capacity count)))
        (for (item raw_values)
          (match item
            ((Std.Wire.Value.String text) (Std.Array.Buf.push out (Std.Clone.clone text)))
            (_ (error (:mcp.protocol "Expected string items in completion values")))))
        (let values (Std.Array.Buf.take out))
        (let total
          (match (Std.Map.get fields "total")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some raw_total)
              (match (Std.Wire.from_value raw_total .a Int)
                (n (Std.Option.Some n))
                ((error _) (error (:mcp.protocol "Expected an integer for completion total")))))))
        (let has_more
          (match (Std.Map.get fields "hasMore")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.Bool flag)) (Std.Option.Some flag))
            (_ (error (:mcp.protocol "Expected a boolean for completion hasMore")))))
        (let suggestions (Suggestions .values values .total total .has_more has_more))
        (if (Std.Bool.not (valid suggestions))
          (error (:mcp.protocol "Invalid completion total or hasMore metadata")))
        suggestions))

    (fn match_prefix
      (doc "Filter candidate strings by exact prefix in input order, capped to 0..=100 items with total and hasMore.")
      ((candidates (Std.Array String)) (prefix String) (?limit Int (= max_values)))
      (returns (at (global) Suggestions)) (effects) (errors)
      (do
        (let cap
          (if (< limit 0)
            0
            (if (> limit max_values) max_values limit)))
        (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new))
        (let (mut total_matches) 0)
        (for (candidate candidates)
          (if (Std.String.starts_with candidate (~prefix prefix))
            (do
              (set total_matches (+ total_matches 1))
              (if (< (Std.Array.Buf.len out) cap)
                (Std.Array.Buf.push out (Std.Clone.clone candidate))))))
        (let values (Std.Array.Buf.take out))
        (Suggestions
          .values values
          .total (Std.Option.Some total_matches)
          .has_more (Std.Option.Some (> total_matches (Std.Array.len values))))))

    (fn complete
      (doc "Invoke a completion provider with a validated Query and reject invalid Suggestions as :mcp.internal.")
      (types 'ctx (effects 'e))
      ((handler (Provider 'ctx 'e)) (query Query) (ctx 'ctx))
      (returns (at (global) Suggestions)) (effects 'e)
      (errors (:mcp.params String) (:mcp.internal String))
      (do
        (let suggestions (handler query ctx))
        (if (Std.Bool.not (valid suggestions))
          (error (:mcp.internal "Completion provider returned invalid suggestions")))
        suggestions))))
