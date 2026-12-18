(mount Std)

(add
  (module PromptContent
    (doc "Shared MCP content block validation for prompt messages, tool results, and local renderers.")

    (fn is_standard_type ((kind String)) (returns Bool) (effects) (errors)
      (matches kind (or "text" "image" "audio" "resource_link" "resource")))

    (fn valid_optional_meta ((fields (Std.Map String Std.Wire.Value))) (returns Bool) (effects) (errors)
      (match (Std.Map.get fields "_meta")
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Object _))) true)
        (_ false)))

    (fn valid_optional_string ((fields (Std.Map String Std.Wire.Value)) (key String))
      (returns Bool) (effects) (errors)
      (match (Std.Map.get fields key)
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) true)
        (_ false)))

    (fn valid_optional_mime ((fields (Std.Map String Std.Wire.Value))) (returns Bool) (effects) (errors)
      (match (Std.Map.get fields "mimeType")
        (Std.Option.None true)
        ((Std.Option.Some (Std.Wire.Value.String mime)) (Resources.valid_mime mime))
        (_ false)))

    (fn valid_priority ((value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match value
        ((Std.Wire.Value.Number _)
          (match (Std.Wire.from_value value .a Std.Float)
            ((error _) false)
            (n (&& (>= n 0.0) (<= n 1.0)))))
        (_ false)))

    (fn valid_annotations ((fields (Std.Map String Std.Wire.Value))) (returns Bool) (effects) (errors)
      (match (Std.Map.get fields "annotations")
        (Std.Option.None true)
        ((Std.Option.Some (Std.Wire.Value.Object ann))
          (do
            (let audience_ok
              (match (Std.Map.get ann "audience")
                (Std.Option.None true)
                ((Std.Option.Some (Std.Wire.Value.Array items))
                  (Std.Array.all items
                    (~f (fn ((item Std.Wire.Value))
                      (matches item (Std.Wire.Value.String (or "user" "assistant")))))))
                (_ false)))
            (let priority_ok
              (match (Std.Map.get ann "priority")
                (Std.Option.None true)
                ((Std.Option.Some raw) (valid_priority raw))))
            (&& audience_ok (&& priority_ok (valid_optional_string ann "lastModified")))))
        (_ false)))

    (fn valid_icon ((icon Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match icon
        ((Std.Wire.Value.Object fields)
          (do
            (let src_ok
              (match (Std.Map.get fields "src")
                ((Std.Option.Some (Std.Wire.Value.String src)) (ResourceUri.valid src))
                (_ false)))
            (let sizes_ok
              (match (Std.Map.get fields "sizes")
                (Std.Option.None true)
                ((Std.Option.Some (Std.Wire.Value.Array items))
                  (Std.Array.all items (~f (fn ((item Std.Wire.Value)) (matches item (Std.Wire.Value.String _))))))
                (_ false)))
            (let theme_ok
              (match (Std.Map.get fields "theme")
                ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String (or "light" "dark")))) true)
                (_ false)))
            (&& src_ok (&& (valid_optional_mime fields) (&& sizes_ok theme_ok)))))
        (_ false)))

    (fn valid_icons ((fields (Std.Map String Std.Wire.Value))) (returns Bool) (effects) (errors)
      (match (Std.Map.get fields "icons")
        (Std.Option.None true)
        ((Std.Option.Some (Std.Wire.Value.Array icons))
          (Std.Array.all icons (~f valid_icon)))
        (_ false)))

    (fn valid_resource_link ((fields (Std.Map String Std.Wire.Value))) (returns Bool) (effects) (errors)
      (do
        (let uri_ok
          (match (Std.Map.get fields "uri")
            ((Std.Option.Some (Std.Wire.Value.String uri)) (ResourceUri.valid uri))
            (_ false)))
        (let name_ok (matches (Std.Map.get fields "name") (Std.Option.Some (Std.Wire.Value.String _))))
        (let size_ok
          (match (Std.Map.get fields "size")
            (Std.Option.None true)
            ((Std.Option.Some raw_size)
              (match (Std.Wire.from_value raw_size .a Int)
                ((error _) false)
                (n (>= n 0))))))
        (&& uri_ok
          (&& name_ok
            (&& (valid_optional_string fields "title")
              (&& (valid_optional_string fields "description")
                (&& (valid_optional_mime fields)
                  (&& size_ok (valid_icons fields)))))))))

    (fn valid_embedded_resource ((fields (Std.Map String Std.Wire.Value))) (returns Bool) (effects) (errors)
      (match (Std.Map.get fields "resource")
        ((Std.Option.Some (Std.Wire.Value.Object res))
          (do
            (let uri_ok
              (match (Std.Map.get res "uri")
                ((Std.Option.Some (Std.Wire.Value.String uri)) (ResourceUri.valid uri))
                (_ false)))
            (let payload_ok
              (match (tuple (Std.Map.get res "text") (Std.Map.get res "blob"))
                ((tuple (Std.Option.Some (Std.Wire.Value.String _)) Std.Option.None) true)
                ((tuple Std.Option.None (Std.Option.Some (Std.Wire.Value.String data)))
                  (Std.Option.is_some (Std.Wire.Base64.decode data)))
                (_ false)))
            (&& uri_ok
              (&& payload_ok
                (&& (valid_optional_mime res) (valid_optional_meta res))))))
        (_ false)))

    (fn valid_block ((block Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match block
        ((Std.Wire.Value.Object fields)
          (if (&& (valid_optional_meta fields) (valid_annotations fields))
            (match (Std.Map.get fields "type")
              ((Std.Option.Some (Std.Wire.Value.String "text"))
                (matches (Std.Map.get fields "text") (Std.Option.Some (Std.Wire.Value.String _))))
              ((Std.Option.Some (Std.Wire.Value.String (or "image" "audio")))
                (match (tuple (Std.Map.get fields "mimeType") (Std.Map.get fields "data"))
                  ((tuple (Std.Option.Some (Std.Wire.Value.String mime)) (Std.Option.Some (Std.Wire.Value.String data)))
                    (&& (Resources.valid_mime mime) (Std.Option.is_some (Std.Wire.Base64.decode data))))
                  (_ false)))
              ((Std.Option.Some (Std.Wire.Value.String "resource_link"))
                (valid_resource_link fields))
              ((Std.Option.Some (Std.Wire.Value.String "resource"))
                (valid_embedded_resource fields))
              (_ false))
            false))
        (_ false)))

    (fn valid_tool_block
      (doc "Validate standard tool content blocks strictly while allowing forward-compatible unknown block types.")
      ((block Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match block
        ((Std.Wire.Value.Object fields)
          (match (Std.Map.get fields "type")
            ((Std.Option.Some (Std.Wire.Value.String kind))
              (if (Std.String.is_empty kind)
                false
                (if (is_standard_type kind)
                  (valid_block block)
                  (valid_optional_meta fields))))
            (_ false)))
        (_ false)))

    (fn valid ((messages (Std.Array Prompts.Message))) (returns Bool) (effects) (errors)
      (Std.Array.all messages (~f (fn ((msg Prompts.Message))
        (&& (matches (.role msg) (or "user" "assistant")) (valid_block (.content msg)))))))))
