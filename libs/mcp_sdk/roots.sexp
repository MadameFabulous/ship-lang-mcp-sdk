(mount Std)

(add
  (module Roots
    (doc "Native MCP 2026-07-28 roots/list request/result codec and validation helpers.")

    (let method "roots/list")

    (type Root
      (doc "A filesystem root directory or file exposed by a client.")
      (meta (Std.Wire.unknown Ignore) (Std.Wire.none Omit))
      (record
        (.uri String)
        (.name (Std.Option String) (= Std.Option.None) (meta (Std.Wire.none Omit)))
        (.meta (Std.Option (Std.Map String Std.Wire.Value)) (= Std.Option.None)
          (meta (Std.Wire.name "_meta") (Std.Wire.none Omit)))))

    (module (behavior derived (Std.Clone Root)))
    (module (behavior derived (Std.Wire.Encode Root)))
    (module (behavior derived (Std.Wire.Decode Root)))

    (fn has_nul_byte ((text String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len text))
        (let (mut i) 0)
        (let (mut found) false)
        (while (&& (Std.Bool.not found) (< i len))
          (if (== (Std.Byte.to_int (Std.String.byte_at text i)) 0)
            (set found true))
          (set i (+ i 1)))
        found))

    (fn has_parent_segment ((decoded_path String)) (returns Bool) (effects) (errors)
      (Std.Array.any (Std.String.split decoded_path (~on "/"))
        (~f (fn ((seg String))
          (Std.Array.any (Std.String.split seg (~on "\\"))
            (~f (fn ((part String)) (== part ".."))))))))

    (fn valid_uri
      (doc "Validate a strict RFC 3986 file:// root URI with an absolute path and no userinfo, port, query, fragment, NUL byte, or parent-traversal segment.")
      ((uri String)) (returns Bool) (effects) (errors)
      (if (Std.Bool.not (Std.String.starts_with uri (~prefix "file://")))
        false
        (match (Std.Url.Uri.parse uri)
          ((error _) false)
          (parsed
            (if (|| (Std.Option.is_some (Std.Url.Uri.userinfo parsed))
                  (|| (Std.Option.is_some (Std.Url.Uri.port_str parsed))
                    (|| (Std.Option.is_some (Std.Url.Uri.query parsed))
                        (Std.Option.is_some (Std.Url.Uri.fragment parsed)))))
              false
              (do
                (let path (Std.Url.Uri.path parsed))
                (if (Std.Bool.not (Std.String.starts_with path (~prefix "/")))
                  false
                  (match (Std.Url.percent_decode path)
                    ((error _) false)
                    (decoded
                      (&& (Std.Bool.not (has_nul_byte decoded))
                          (Std.Bool.not (has_parent_segment decoded))))))))))))

    (fn check_optional_meta ((fields (Std.Map String Std.Wire.Value)) (err_msg String))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "_meta")
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Object _))) ())
        (_ (error (:mcp.params (Std.Clone.clone err_msg))))))

    (fn check
      (doc "Validate optional roots/list request params (pass {} when absent).")
      ((params Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.params String))
      (match params
        ((Std.Wire.Value.Object fields)
          (check_optional_meta fields "Expected params._meta object"))
        (_ (error (:mcp.params "Expected a params object")))))

    (fn decode_root ((item Std.Wire.Value))
      (returns (at (global) Root)) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match item
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a root object")))))
        (let uri
          (match (Std.Map.get fields "uri")
            ((Std.Option.Some (Std.Wire.Value.String raw_uri))
              (if (valid_uri raw_uri)
                (Std.Clone.clone raw_uri)
                (error (:mcp.params (++ "Invalid root URI: " raw_uri)))))
            (_ (error (:mcp.params "Expected a string root uri")))))
        (let name
          (match (Std.Map.get fields "name")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String label))
              (Std.Option.Some (Std.Clone.clone label)))
            (_ (error (:mcp.params "Expected a string root name")))))
        (let meta
          (match (Std.Map.get fields "_meta")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.Object meta_fields))
              (Std.Option.Some (Std.Clone.clone meta_fields)))
            (_ (error (:mcp.params "Expected an object for root _meta")))))
        (Root .uri uri .name name .meta meta)))

    (fn decode
      (doc "Strictly validate and decode a roots/list result object into an array of Root values.")
      ((raw Std.Wire.Value)) (returns (at (global) (Std.Array Root))) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match raw
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a roots/list result object")))))
        (check_optional_meta fields "Expected result._meta object")
        (let raw_roots
          (match (Std.Map.get fields "roots")
            (Std.Option.None (error (:mcp.params "Missing roots array")))
            ((Std.Option.Some (Std.Wire.Value.Array items)) items)
            (_ (error (:mcp.params "Expected an array for roots")))))
        (let out (type (Std.Array.Buf Root)) (Std.Array.Buf.new (~capacity (Std.Array.len raw_roots))))
        (for (item raw_roots)
          (Std.Array.Buf.push out (decode_root item)))
        (Std.Array.Buf.take out)))

    (fn check_result
      (doc "Strictly validate a roots/list result object.")
      ((result Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.params String))
      (do
        (let _ (decode result))
        ()))

    (fn encode_root ((item Root)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let base (Std.Map (=> "uri" (Std.Wire.Value.String (Std.Clone.clone (.uri item))))))
        (let with_name
          (match (.name item)
            (Std.Option.None base)
            ((Std.Option.Some label)
              (Std.Map.put base (~key "name") (~value (Std.Wire.Value.String (Std.Clone.clone label)))))))
        (let with_meta
          (match (.meta item)
            (Std.Option.None with_name)
            ((Std.Option.Some meta_fields)
              (Std.Map.put with_name (~key "_meta")
                (~value (Std.Wire.Value.Object (Std.Clone.clone meta_fields)))))))
        (Std.Wire.Value.Object with_meta)))

    (fn result
      (doc "Encode an array of Root records into a roots/list result object.")
      ((roots (Std.Array Root))) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new (~capacity (Std.Array.len roots))))
        (for (item roots)
          (Std.Array.Buf.push out (encode_root item)))
        (Std.Wire.Value.Object
          (Std.Map (=> "roots" (Std.Wire.Value.Array (Std.Array.Buf.take out)))))))))
