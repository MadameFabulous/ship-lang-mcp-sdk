(mount Std)

(add
  (module ResourceUri
    (type Segment
      (variant
        (Literal String)
        (Variable String)))

    (type Template
      (doc "Literal URI components surround a path with simple RFC 6570 variables.")
      (record
        (.prefix String)
        (.segments (Std.Array Segment))
        (.suffix String)))

    (fn byte_at ((text String) (pos Int)) (returns Int) (effects) (errors)
      (Std.Byte.to_int (Std.String.byte_at text pos)))

    (fn slice_string ((text String) (from Int) (to Int))
      (returns (at (global) String)) (effects) (errors)
      (if (>= from to)
        ""
        (do
          (let out (Std.String.Buf.new (~capacity (- to from))))
          (Std.String.Buf.push out
            (Std.String.Slice.take_bytes
              (Std.String.Slice.drop_bytes text (~count from))
              (~count (- to from))))
          (Std.String.Buf.take out))))

    (fn is_hex ((b Int)) (returns Bool) (effects) (errors)
      (|| (&& (>= b 48) (<= b 57))
        (|| (&& (>= b 65) (<= b 70))
            (&& (>= b 97) (<= b 102)))))

    (fn is_varchar_unencoded ((b Int)) (returns Bool) (effects) (errors)
      (|| (&& (>= b 65) (<= b 90))
        (|| (&& (>= b 97) (<= b 122))
          (|| (&& (>= b 48) (<= b 57))
              (== b 95)))))

    (fn has_braces ((value String)) (returns Bool) (effects) (errors)
      (|| (Std.String.contains value (~needle "{")) (Std.String.contains value (~needle "}"))))

    (fn valid_varname ((name String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len name))
        (if (== len 0)
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (let (mut prev_dot) false)
            (while (&& ok (< i len))
              (let b (byte_at name i))
              (if (== b 46)
                (if (|| (== i 0) (|| prev_dot (== (+ i 1) len)))
                  (set ok false)
                  (do
                    (set prev_dot true)
                    (set i (+ i 1))))
                (if (== b 37)
                  (if (&& (< (+ i 2) len)
                        (&& (is_hex (byte_at name (+ i 1)))
                            (is_hex (byte_at name (+ i 2)))))
                    (do
                      (set prev_dot false)
                      (set i (+ i 3)))
                    (set ok false))
                  (if (is_varchar_unencoded b)
                    (do
                      (set prev_dot false)
                      (set i (+ i 1)))
                    (set ok false)))))
            (&& ok (Std.Bool.not prev_dot))))))

    (fn parse_segment ((seg String))
      (returns (at (global) Segment)) (effects) (errors (:mcp.registry String))
      (if (has_braces seg)
        (do
          (let len (Std.String.byte_len seg))
          (if (|| (< len 3) (|| (!= (byte_at seg 0) 123) (!= (byte_at seg (- len 1)) 125)))
            (error (:mcp.registry (++ "Expected a full {variable} path segment: " seg))))
          (let name (slice_string seg 1 (- len 1)))
          (if (Std.Bool.not (valid_varname name))
            (error (:mcp.registry (++ "Expected a simple RFC 6570 variable name: " seg))))
          (Segment.Variable name))
        (Segment.Literal (Std.Clone.clone seg))))

    (fn valid
      (doc "Validate an absolute RFC 3986 URI.")
      ((uri String)) (returns Bool) (effects) (errors)
      (match (Std.Url.Uri.parse uri)
        ((error (:invalid_uri _)) false)
        (_ true)))

    (fn compile
      (doc "Validate and compile an absolute RFC 6570 URI template with full-segment simple path variables.")
      ((pattern String))
      (returns (at (global) Template)) (effects) (errors (:mcp.registry String))
      (do
        ; Substitution keeps byte offsets intact. Let Ship locate the path and
        ; validate the surrounding URI, then parse the original path segments.
        (let probe (Std.String.replace (Std.String.replace pattern (~from "{") (~to "x")) (~from "}") (~to "x")))
        (let uri
          (match (Std.Url.Uri.parse probe)
            ((error (:invalid_uri msg)) (error (:mcp.registry (++ "Invalid URI template: " msg))))
            (parsed parsed)))
        (let prefix (slice_string pattern 0 (.path_start uri)))
        (let suffix (slice_string pattern (.path_end uri) (Std.String.byte_len pattern)))
        (if (|| (has_braces prefix) (has_braces suffix))
          (error (:mcp.registry "Template variables are only supported in path segments")))
        (let path (slice_string pattern (.path_start uri) (.path_end uri)))
        (let segments (type (Std.Array.Buf Segment)) (Std.Array.Buf.new))
        (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
        (for (part (Std.String.split path (~on "/")))
          (let segment (parse_segment part))
          (if (let (Segment.Variable name) segment)
            (do
              (if (Std.Set.contains seen name) (error (:mcp.registry (++ "Duplicate template variable: " name))))
              (set seen (Std.Set.add seen name))))
          (Std.Array.Buf.push segments segment))
        (Template .prefix prefix .segments (Std.Array.Buf.take segments) .suffix suffix)))

    (fn bind
      (doc "Match an absolute RFC 3986 URI against a compiled template and decode bound path variables.")
      ((compiled Template) (uri String))
      (returns (at (global) (Std.Option (Std.Map String String)))) (effects) (errors)
      (match (Std.Url.Uri.parse uri)
        ((error _) Std.Option.None)
        (parsed (bind_uri compiled parsed))))

    (fn bind_uri ((compiled Template) (uri Std.Url.Uri))
      (returns (at (global) (Std.Option (Std.Map String String)))) (effects) (errors)
      (do
        (let raw (Std.Url.Uri.to_string uri))
        (let prefix (slice_string raw 0 (.path_start uri)))
        (let suffix (slice_string raw (.path_end uri) (Std.String.byte_len raw)))
        (let actual (Std.String.split (Std.Url.Uri.path uri) (~on "/")))
        (let expected (.segments compiled))
        (let count (Std.Array.len expected))
        (let (mut ok) (&& (== prefix (.prefix compiled))
          (&& (== suffix (.suffix compiled)) (== (Std.Array.len actual) count))))
        (let (mut vars) (type (Std.Map String String)) (Std.Map.empty))
        (let (mut i) 0)
        (while (&& ok (< i count))
          (let part (Std.Array.at actual i))
          (match (Std.Array.at expected i)
            ((Segment.Literal lit) (set ok (== part lit)))
            ((Segment.Variable name)
              (if (Std.String.is_empty part)
                (set ok false)
                (match (Std.Url.percent_decode part)
                  ((error :bad_encoding) (set ok false))
                  (decoded (set vars (Std.Map.put vars (~key (Std.Clone.clone name)) (~value decoded))))))))
          (set i (+ i 1)))
        (if ok (Std.Option.Some vars) Std.Option.None)))))
