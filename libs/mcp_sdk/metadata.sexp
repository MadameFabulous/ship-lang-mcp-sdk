(mount Std)

(add
  (module Metadata
    (doc "July server identity and presentation fields shared across the catalog.")
    (type Icon
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.src String)
        (.mime_type (Std.Option String) (= Std.Option.None) (meta (Std.Wire.name "mimeType")))
        (.sizes (Std.Option (Std.Array String)) (= Std.Option.None))
        (.theme (Std.Option String) (= Std.Option.None))))
    (module (behavior derived (Std.Clone Icon)))

    (type Implementation
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.name String)
        (.version String)
        (.title (Std.Option String) (= Std.Option.None))
        (.description (Std.Option String) (= Std.Option.None))
        (.website_url (Std.Option String) (= Std.Option.None) (meta (Std.Wire.name "websiteUrl")))
        (.icons (Std.Option (Std.Array Icon)) (= Std.Option.None))))
    (module (behavior derived (Std.Clone Implementation)))

    (type Annotations
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.audience (Std.Option (Std.Array String)) (= Std.Option.None))
        (.priority (Std.Option Std.Float) (= Std.Option.None))
        (.last_modified (Std.Option String) (= Std.Option.None) (meta (Std.Wire.name "lastModified")))))
    (module (behavior derived (Std.Clone Annotations)))

    ; Validate the original wire fields before Decode can turn an explicit null into None.
    (fn valid ((kind String) (value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match value
        ((Std.Wire.Value.Object fields)
          (if (== kind "resources")
            (&& (PromptContent.valid_optional_meta fields)
              (&& (PromptContent.valid_annotations fields) (PromptContent.valid_resource_link fields)))
            (&& (&& (PromptContent.valid_optional_string fields "title")
                    (PromptContent.valid_optional_string fields "description"))
              (&& (PromptContent.valid_icons fields)
                (match kind
                  ("serverInfo"
                    (match (Std.Map.get fields "websiteUrl")
                      (Std.Option.None true)
                      ((Std.Option.Some (Std.Wire.Value.String url)) (ResourceUri.valid url))
                      (_ false)))
                  ("resourceTemplates"
                    (&& (PromptContent.valid_optional_meta fields)
                      (&& (PromptContent.valid_annotations fields) (PromptContent.valid_optional_mime fields))))
                  ("prompts" (PromptContent.valid_optional_meta fields))
                  (_ false))))))
        (_ false)))

    (fn validate (types ('a Std.Wire.Encode)) ((kind String) (entry 'a))
      (returns Unit) (effects) (errors (:mcp.registry String))
      (if (Std.Bool.not (match (Std.Wire.to_value entry)
            ((error _) false)
            (raw (valid kind raw))))
        (error (:mcp.registry (++ "Invalid metadata in " kind)))))))
