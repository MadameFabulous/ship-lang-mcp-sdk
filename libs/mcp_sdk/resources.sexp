(mount Std)

(add
  (module Resources
    (type Definition
      (meta (Std.Wire.unknown Ignore))
      (record
        (.name String)
        (.icons (Std.Option (Std.Array Metadata.Icon)) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.meta (Std.Option (Std.Map String Std.Wire.Value)) (= Std.Option.None) (meta (Std.Wire.name "_meta") (Std.Wire.none Omit)))
        (.annotations (Std.Option Metadata.Annotations) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.uri String)
        (.title (Std.Option String) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.description (Std.Option String) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.mime_type (Std.Option String) (= Std.Option.None) (meta (Std.Wire.name "mimeType") (Std.Wire.none Omit)))
        (.size (Std.Option Int) (= Std.Option.None) (meta (Std.Wire.none Omit)))))

    (type TemplateDefinition
      (meta (Std.Wire.unknown Ignore))
      (record
        (.name String)
        (.icons (Std.Option (Std.Array Metadata.Icon)) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.meta (Std.Option (Std.Map String Std.Wire.Value)) (= Std.Option.None) (meta (Std.Wire.name "_meta") (Std.Wire.none Omit)))
        (.annotations (Std.Option Metadata.Annotations) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.uri_template String (meta (Std.Wire.name "uriTemplate")))
        (.title (Std.Option String) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.description (Std.Option String) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.mime_type (Std.Option String) (= Std.Option.None) (meta (Std.Wire.name "mimeType") (Std.Wire.none Omit)))))

    (type Content
      (doc "Exactly one of text and blob. Ship's JSON codec encodes the bytes as Base64.")
      (meta (Std.Wire.unknown Ignore))
      (record
        (.uri String)
        (.mime_type (Std.Option String) (= Std.Option.None) (meta (Std.Wire.name "mimeType") (Std.Wire.none Omit)))
        (.text (Std.Option String) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.meta (Std.Option (Std.Map String Std.Wire.Value)) (= Std.Option.None) (meta (Std.Wire.name "_meta") (Std.Wire.none Omit)))
        (.blob (Std.Option Std.Bytes) (= Std.Option.None) (meta (Std.Wire.none Omit)))))

    (fn text ((uri String) (value String) (?mime_type String))
      (returns (at (global) Content)) (effects) (errors)
      (Content .uri (Std.Clone.clone uri) .mime_type (Std.Clone.clone mime_type)
        .text (Std.Option.Some (Std.Clone.clone value))))

    (fn binary ((uri String) (value Std.Bytes) (?mime_type String))
      (returns (at (global) Content)) (effects) (errors)
      (Content .uri (Std.Clone.clone uri) .mime_type (Std.Clone.clone mime_type)
        .blob (Std.Option.Some (Std.Clone.clone value))))

    (fn valid_mime ((value String)) (returns Bool) (effects) (errors)
      (match (Std.MediaType.of (Std.String.trim (Std.Array.at (Std.String.split value (~on ";")) 0)))
        ((error _) false)
        (_ true)))

    (fn valid_content ((item Content)) (returns Bool) (effects) (errors)
      (&& (ResourceUri.valid (.uri item))
        (&& (!= (Std.Option.is_some (.text item)) (Std.Option.is_some (.blob item)))
          (match (.mime_type item)
            (Std.Option.None true)
            ((Std.Option.Some value) (valid_mime value))))))

    (type Location (record (.uri String) (.variables (Std.Map String String))))
    (type Errors (tags (:mcp.params String) (:mcp.internal String) :mcp.not_found))
    (type Reader (types 'ctx (effects 'e))
      (fn (Location 'ctx) (Std.Array Content) (effects 'e) (errors Errors)))

    (type Resource (types 'ctx (effects 'e))
      (record (.definition (at (global) Definition)) (.read (at (global) (Reader 'ctx 'e)))))

    (type Template (types 'ctx (effects 'e))
      (record (.definition (at (global) TemplateDefinition)) (.read (at (global) (Reader 'ctx 'e)))))

    (type Route (types 'ctx (effects 'e))
      (record (.pattern ResourceUri.Template) (.template (Template 'ctx 'e))))

    (type Registry (types 'ctx (effects 'e))
      (record
        (.resources (at (global) (Std.Array (Resource 'ctx 'e))))
        (.routes (at (global) (Std.Array (Route 'ctx 'e))))))

    (fn registry (types 'ctx (effects 'e))
      ((resources (at (global) (Std.Array (Resource 'ctx 'e))))
        (templates (at (global) (Std.Array (Template 'ctx 'e)))))
      (returns (at (global) (Registry 'ctx 'e))) (effects) (errors (:mcp.registry String))
      (do
        (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
        (for (resource resources)
          (let def (.definition resource))
          (let uri (.uri def))
          (if (Std.String.is_empty (.name def)) (error (:mcp.registry "Resource names cannot be empty")))
          (Metadata.validate "resources" def)
          (if (Std.Set.contains seen uri) (error (:mcp.registry (++ "Duplicate resource URI: " uri))))
          (set seen (Std.Set.add seen uri)))
        (let routes (type (Std.Array.Buf (Route 'ctx 'e))) (Std.Array.Buf.new))
        (for (template templates)
          (let def (.definition template))
          (let pattern (.uri_template def))
          (Metadata.validate "resourceTemplates" def)
          (if (Std.String.is_empty (.name def)) (error (:mcp.registry "Resource template names cannot be empty")))
          (if (Std.Set.contains seen pattern) (error (:mcp.registry (++ "Duplicate resource template: " pattern))))
          (set seen (Std.Set.add seen pattern))
          (Std.Array.Buf.push routes (Route .pattern (ResourceUri.compile pattern) .template template)))
        (Registry .resources resources .routes (Std.Array.Buf.take routes))))

    (fn definitions (types 'ctx (effects 'e)) ((reg (Registry 'ctx 'e)))
      (returns (at (global) (Std.Array Definition))) (effects) (errors)
      (Std.Array.map (.resources reg)
        (~f (fn ((item (Resource 'ctx 'e))) (returns (at (global) Definition)) (.definition item)))))

    (fn template_definitions (types 'ctx (effects 'e)) ((reg (Registry 'ctx 'e)))
      (returns (at (global) (Std.Array TemplateDefinition))) (effects) (errors)
      (Std.Array.map (.routes reg)
        (~f (fn ((item (Route 'ctx 'e))) (returns (at (global) TemplateDefinition)) (.definition (.template item))))))

    (fn find (types 'ctx (effects 'e))
      ((reg (Registry 'ctx 'e)) (uri String))
      (returns (Std.Option (Resource 'ctx 'e))) (effects) (errors)
      (Std.Array.find (.resources reg)
        (~f (fn ((item (Resource 'ctx 'e))) (== (.uri (.definition item)) uri)))))

    (fn read
      (doc "Exact registrations take precedence. Templates are tried in registration order.")
      (types 'ctx (effects 'e))
      ((reg (Registry 'ctx 'e)) (uri String) (ctx 'ctx))
      (returns (at (global) (Std.Array Content))) (effects 'e) (errors Errors)
      (do
        (let parsed
          (match (Std.Url.Uri.parse uri)
            (value value)
            ((error _) (error (:mcp.params "Expected an absolute resource URI")))))
        (let location (Location .uri uri .variables (Std.Map.empty)))
        (let contents
          (match (find reg uri)
            ((Std.Option.Some item) (item.read location ctx))
            (Std.Option.None
              (do
                (let bound (Std.Array.find_map (.routes reg)
                  (~f (fn ((route (Route 'ctx 'e)))
                    (match (ResourceUri.bind_uri (.pattern route) parsed)
                      (Std.Option.None Std.Option.None)
                      ((Std.Option.Some vars) (Std.Option.Some (tuple (.template route) vars))))))))
                (match bound
                  (Std.Option.None (error :mcp.not_found))
                  ((Std.Option.Some (tuple template vars))
                    (template.read (with location .variables vars) ctx)))))))
        (for (item contents)
          (if (Std.Bool.not (valid_content item))
            (error (:mcp.internal "Resource handler returned invalid content"))))
        contents))))
