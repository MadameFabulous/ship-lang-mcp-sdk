(mount Std)
(mount JsonSchema)
(mount Mcp)
(mount McpSdk)

(add
  (module ConformanceSchema
    (doc "Conformance sample tools for SEP-2243 custom header validation and JSON Schema 2020-12 preservation.")

    (let draft_2020_12 "https://json-schema.org/draft/2020-12/schema")

    (fn with_entry ((schema Std.Wire.Value) (key String) (value Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match schema
        ((Std.Wire.Value.Object entries)
          (Std.Wire.Value.Object
            (Std.Map.put (Std.Clone.clone entries) (~key (Std.Clone.clone key)) (~value value))))
        (_ (Std.Clone.clone schema))))

    (fn require_fields ((fields (Std.Array String)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "required"
            (Std.Wire.Value.Array
              (Std.Array.map fields
                (~f (fn ((field String)) (returns (at (global) Std.Wire.Value))
                  (Std.Wire.Value.String (Std.Clone.clone field))))))))))

    (type HeaderRegion
      (doc "String parameter annotated with x-mcp-header for Mcp-Param-Region mirroring.")
      (new String))

    (module (behavior canonical (JsonSchema.Schema HeaderRegion))
      (fn json_schema () (returns (at (global) Std.Wire.Value)) (effects) (errors)
        (with_entry
          (JsonSchema.Builder.with_description
            (JsonSchema.Builder.primitive "string")
            (Std.Option.Some "Target region mirrored in Mcp-Param-Region"))
          "x-mcp-header"
          (Std.Wire.Value.String "Region"))))

    (type CustomHeaderInput
      (doc "Input exercising SEP-2243 Mcp-Param-* custom header validation.")
      (meta (JsonSchema.Schema true))
      (record
        (.region HeaderRegion)
        (.note (Std.Option String) (= Std.Option.None)
          (meta (JsonSchema.Schema.description "Optional unmirrored note")))))

    (fn handle_custom_header ((input CustomHeaderInput) (_ctx Catalog.State))
      (returns (at (global) Mcp.ToolResult)) (effects McpSdk.Events.Emit) (errors)
      (do
        (let region (match (.region input) ((HeaderRegion value) value)))
        (match (.note input)
          ((Std.Option.Some note)
            (Mcp.ToolResult.text (interpolate "region=" (hole region) ", note=" (hole note))))
          (Std.Option.None
            (Mcp.ToolResult.text (interpolate "region=" (hole region)))))))

    (type ContactMethod
      (meta (Std.Wire.case Snake) (JsonSchema.Schema true))
      (variant Phone Email))

    (type Address
      (meta (Std.Wire.unknown Ignore))
      (record
        (.street (Std.Option String) (= Std.Option.None))
        (.city (Std.Option String) (= Std.Option.None))))

    (type ContactInput
      (doc "Input matching the MCP JSON Schema 2020-12 conformance fixture (SEP-1613, SEP-2106).")
      (record
        (.name (Std.Option String) (= Std.Option.None))
        (.address (Std.Option Address) (= Std.Option.None))
        (.contact_method (Std.Option ContactMethod) (= Std.Option.None)
          (meta (Std.Wire.name "contactMethod")))
        (.phone (Std.Option String) (= Std.Option.None))
        (.email (Std.Option String) (= Std.Option.None))))

    (module (behavior canonical (JsonSchema.Schema ContactInput))
      (fn json_schema () (returns (at (global) Std.Wire.Value)) (effects) (errors)
        (do
          (let address_def
            (with_entry
              (JsonSchema.Builder.object_schema
                [
                  (Std.Entry .key "street" .value (JsonSchema.of .a String))
                  (Std.Entry .key "city" .value (JsonSchema.of .a String))
                ]
                (Std.Array.empty)
                false
                Std.Option.None)
              "$anchor"
              (Std.Wire.Value.String "addressDef")))
          (let base
            (JsonSchema.Builder.object_schema
              [
                (Std.Entry .key "name" .value (JsonSchema.of .a String))
                (Std.Entry .key "address"
                  .value (Std.Wire.Value.Object (Std.Map (=> "$ref" (Std.Wire.Value.String "#/$defs/address")))))
                (Std.Entry .key "contactMethod" .value (JsonSchema.of .a ContactMethod))
                (Std.Entry .key "phone" .value (JsonSchema.of .a String))
                (Std.Entry .key "email" .value (JsonSchema.of .a String))
              ]
              (Std.Array.empty)
              true
              Std.Option.None))
          (let all_of
            (Std.Wire.Value.Array
              [
                (Std.Wire.Value.Object
                  (Std.Map
                    (=> "anyOf"
                      (Std.Wire.Value.Array [(require_fields ["phone"]) (require_fields ["email"])]))))
              ]))
          (let if_clause
            (Std.Wire.Value.Object
              (Std.Map
                (=> "properties"
                  (Std.Wire.Value.Object
                    (Std.Map
                      (=> "contactMethod"
                        (Std.Wire.Value.Object (Std.Map (=> "const" (Std.Wire.Value.String "phone"))))))))
                (=> "required" (Std.Wire.Value.Array [(Std.Wire.Value.String "contactMethod")])))))
          (let s1 (with_entry base "$schema" (Std.Wire.Value.String draft_2020_12)))
          (let s2 (with_entry s1 "$defs" (Std.Wire.Value.Object (Std.Map (=> "address" address_def)))))
          (let s3 (with_entry s2 "allOf" all_of))
          (let s4 (with_entry s3 "if" if_clause))
          (let s5 (with_entry s4 "then" (require_fields ["phone"])))
          (with_entry s5 "else" (require_fields ["email"])))))

    (fn handle_contact ((input ContactInput) (_ctx Catalog.State))
      (returns (at (global) Mcp.ToolResult)) (effects McpSdk.Events.Emit) (errors)
      (match (.contact_method input)
        ((Std.Option.Some ContactMethod.Phone)
          (match (.phone input)
            ((Std.Option.Some phone)
              (Mcp.ToolResult.text
                (interpolate "Contact via phone: " (hole phone)
                  (hole (match (.name input)
                    ((Std.Option.Some name) (++ " (" (++ name ")")))
                    (Std.Option.None ""))))))
            (Std.Option.None
              (Mcp.ToolResult.error_text "contactMethod 'phone' requires 'phone'"))))
        (_
          (match (.email input)
            ((Std.Option.Some email)
              (Mcp.ToolResult.text
                (interpolate "Contact via email: " (hole email)
                  (hole (match (.name input)
                    ((Std.Option.Some name) (++ " (" (++ name ")")))
                    (Std.Option.None ""))))))
            (Std.Option.None
              (Mcp.ToolResult.error_text "Field 'email' is required unless contactMethod is 'phone'"))))))

    (fn tools () (returns (at (global) (Std.Array (Mcp.Tool Catalog.State (effects McpSdk.Events.Emit)))))
      [
        (Mcp.tool
          (~name "test_custom_header_tool")
          (~description "Echo a region parameter validated via Mcp-Param-Region")
          (~handle handle_custom_header))
        (Mcp.tool
          (~name "json_schema_2020_12_tool")
          (~description "Tool with JSON Schema 2020-12 features")
          (~handle handle_contact))
      ])))
