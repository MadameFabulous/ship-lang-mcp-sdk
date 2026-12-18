(mount Std)

(add
  (module HttpHeaders
    (let param_prefix "Mcp-Param-")
    (let b64_prefix "=?base64?")
    (let b64_suffix "?=")
    (let safe_int_max 9007199254740991)
    (let exp_cap 1000000000)

    (type Binding
      (doc "Statically reachable x-mcp-header parameter binding.")
      (record (.header String) (.path (Std.Array String)) (.kind String)))

    (fn is_tchar ((b Int)) (returns Bool) (effects) (errors)
      (|| (&& (>= b 97) (<= b 122))
        (|| (&& (>= b 65) (<= b 90))
          (|| (&& (>= b 48) (<= b 57))
            (matches b (or 33 35 36 37 38 39 42 43 45 46 94 95 96 124 126))))))

    (fn valid_header_token ((name String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len name))
        (if (== len 0)
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (while (&& ok (< i len))
              (if (Std.Bool.not (is_tchar (Std.Byte.to_int (Std.String.byte_at name i))))
                (set ok false))
              (set i (+ i 1)))
            ok))))

    (fn is_sentinel ((value String)) (returns Bool) (effects) (errors)
      (&& (Std.String.starts_with value (~prefix b64_prefix))
          (Std.String.ends_with value (~suffix b64_suffix))))

    (fn valid_plain_header ((value String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len value))
        (if (== len 0)
          true
          (do
            (let first (Std.Byte.to_int (Std.String.byte_at value 0)))
            (let last (Std.Byte.to_int (Std.String.byte_at value (- len 1))))
            (if (|| (< first 33) (|| (> first 126) (|| (< last 33) (> last 126))))
              false
              (do
                (let (mut i) 0)
                (let (mut ok) true)
                (while (&& ok (< i len))
                  (let b (Std.Byte.to_int (Std.String.byte_at value i)))
                  (if (Std.Bool.not (|| (== b 9) (&& (>= b 32) (<= b 126))))
                    (set ok false))
                  (set i (+ i 1)))
                ok))))))

    (fn encode
      (doc "Encode a mirrored header value as plain ASCII or the MCP Base64 sentinel.")
      ((value String)) (returns (at (global) String)) (effects) (errors)
      (if (&& (valid_plain_header value) (Std.Bool.not (is_sentinel value)))
        (Std.Clone.clone value)
        (interpolate (hole b64_prefix) (hole (Std.Wire.Base64.encode (Std.String.to_bytes value))) (hole b64_suffix))))

    (fn decode
      (doc "Validate and decode a plain ASCII or MCP Base64 sentinel header value.")
      ((value String)) (returns (at (global) String)) (effects) (errors (:mcp.header String))
      (if (Std.Bool.not (valid_plain_header value))
        (error (:mcp.header "Header value contains invalid characters or surrounding whitespace"))
        (if (Std.Bool.not (is_sentinel value))
          (Std.Clone.clone value)
          (do
            (let len (Std.String.byte_len value))
            (if (< len 11)
              (error (:mcp.header "Malformed base64 header sentinel"))
              (do
                (let payload
                  (Std.String.Slice.take_bytes
                    (Std.String.Slice.drop_bytes value (~count 9))
                    (~count (- len 11))))
                (match (Std.Wire.Base64.decode payload)
                  (Std.Option.None (error (:mcp.header "Invalid base64 payload in header value")))
                  ((Std.Option.Some raw)
                    (match (Std.Bytes.to_utf8 raw)
                      ((Std.Option.Some text) text)
                      (Std.Option.None (error (:mcp.header "Base64 header payload is not valid UTF-8"))))))))))))

    (fn byte_or_neg ((text String) (len Int) (pos Int)) (returns Int) (effects) (errors)
      (if (< pos len) (Std.Byte.to_int (Std.String.byte_at text pos)) -1))

    (fn is_digit ((b Int)) (returns Bool) (effects) (errors)
      (&& (>= b 48) (<= b 57)))

    (fn parse_safe_int ((text String)) (returns (Std.Option Int)) (effects) (errors)
      (do
        (let len (Std.String.byte_len text))
        (if (== len 0)
          Std.Option.None
          (do
            (let (mut pos) 0)
            (let (mut ok) true)
            (let negative (== (byte_or_neg text len pos) 45))
            (if negative (set pos (+ pos 1)))
            (let (mut started) false)
            (let (mut val) 0)
            (let (mut zeros) 0)
            (let (mut frac_len) 0)
            (let (mut overflow) false)
            (let push_digit
              (fn ((d Int)) (returns Unit)
                (if (== d 0)
                  (if started (set zeros (+ zeros 1)))
                  (if started
                    (if (> zeros 16)
                      (set overflow true)
                      (do
                        (while (&& (Std.Bool.not overflow) (> zeros 0))
                          (if (> val (/ safe_int_max 10))
                            (set overflow true)
                            (set val (* val 10)))
                          (set zeros (- zeros 1)))
                        (if (Std.Bool.not overflow)
                          (if (> val (/ (- safe_int_max d) 10))
                            (set overflow true)
                            (set val (+ (* val 10) d))))))
                    (do (set val d) (set started true))))))
            (let first (byte_or_neg text len pos))
            (if (== first 48)
              (do
                (set pos (+ pos 1))
                (if (is_digit (byte_or_neg text len pos)) (set ok false)))
              (if (&& (>= first 49) (<= first 57))
                (while (is_digit (byte_or_neg text len pos))
                  (push_digit (- (byte_or_neg text len pos) 48))
                  (set pos (+ pos 1)))
                (set ok false)))
            (if (&& ok (== (byte_or_neg text len pos) 46))
              (do
                (set pos (+ pos 1))
                (if (Std.Bool.not (is_digit (byte_or_neg text len pos)))
                  (set ok false)
                  (while (is_digit (byte_or_neg text len pos))
                    (push_digit (- (byte_or_neg text len pos) 48))
                    (set frac_len (+ frac_len 1))
                    (set pos (+ pos 1))))))
            (let (mut exp) 0)
            (let mark (byte_or_neg text len pos))
            (if (&& ok (|| (== mark 101) (== mark 69)))
              (do
                (set pos (+ pos 1))
                (let (mut exp_neg) false)
                (let sign (byte_or_neg text len pos))
                (if (== sign 45)
                  (do (set exp_neg true) (set pos (+ pos 1)))
                  (if (== sign 43) (set pos (+ pos 1))))
                (if (Std.Bool.not (is_digit (byte_or_neg text len pos)))
                  (set ok false)
                  (do
                    (let (mut exp_mag) 0)
                    (while (is_digit (byte_or_neg text len pos))
                      (if (< exp_mag exp_cap)
                        (do
                          (set exp_mag (+ (* exp_mag 10) (- (byte_or_neg text len pos) 48)))
                          (if (> exp_mag exp_cap) (set exp_mag exp_cap))))
                      (set pos (+ pos 1)))
                    (set exp (if exp_neg (- 0 exp_mag) exp_mag))))))
            (if (|| (Std.Bool.not ok) (!= pos len))
              Std.Option.None
              (if (Std.Bool.not started)
                (Std.Option.Some 0)
                (if overflow
                  Std.Option.None
                  (do
                    (let scale (+ (- exp frac_len) zeros))
                    (if (|| (< scale 0) (> scale 16))
                      Std.Option.None
                      (do
                        (let (mut rem) scale)
                        (while (&& (Std.Bool.not overflow) (> rem 0))
                          (if (> val (/ safe_int_max 10))
                            (set overflow true)
                            (set val (* val 10)))
                          (set rem (- rem 1)))
                        (if overflow
                          Std.Option.None
                          (Std.Option.Some (if negative (- 0 val) val)))))))))))))

    (fn is_primitive_kind ((name String)) (returns Bool) (effects) (errors)
      (matches name (or "string" "integer" "boolean")))

    (fn primitive_kind ((entries (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (Std.Map.get entries "type")
        ((Std.Option.Some (Std.Wire.Value.String s))
          (if (is_primitive_kind s) (Std.Option.Some (Std.Clone.clone s)) Std.Option.None))
        ((Std.Option.Some (Std.Wire.Value.Array items))
          (do
            (let (mut found) (type (Std.Option String)) Std.Option.None)
            (let (mut has_null) false)
            (let (mut ok) true)
            (for (item items)
              (match item
                ((Std.Wire.Value.String "null")
                  (if has_null (set ok false) (set has_null true)))
                ((Std.Wire.Value.String s)
                  (if (&& (is_primitive_kind s) (Std.Option.is_none found))
                    (set found (Std.Option.Some (Std.Clone.clone s)))
                    (set ok false)))
                (_ (set ok false))))
            (if ok found Std.Option.None)))
        (_ Std.Option.None)))

    (fn is_object_container ((entries (Std.Map String Std.Wire.Value)))
      (returns Bool) (effects) (errors)
      (match (Std.Map.get entries "type")
        (Std.Option.None true)
        ((Std.Option.Some (Std.Wire.Value.String "object")) true)
        ((Std.Option.Some (Std.Wire.Value.Array items))
          (do
            (let (mut has_obj) false)
            (let (mut has_null) false)
            (let (mut ok) true)
            (for (item items)
              (match item
                ((Std.Wire.Value.String "object")
                  (if has_obj (set ok false) (set has_obj true)))
                ((Std.Wire.Value.String "null")
                  (if has_null (set ok false) (set has_null true)))
                (_ (set ok false))))
            (&& ok has_obj)))
        (_ false)))

    (fn walk_unreachable
      ((node Std.Wire.Value) (path (at (global) (Std.Array String)))
        (seen (Std.Map.Buf String Bool)) (out (Std.Array.Buf Binding)))
      (returns Unit) (effects) (errors (:mcp.header String))
      (match node
        ((Std.Wire.Value.Object _) (walk_schema node path false seen out))
        ((Std.Wire.Value.Array items)
          (for (item items) (walk_unreachable item path seen out)))
        (_ ())))

    (fn walk_schema
      ((node Std.Wire.Value) (path (at (global) (Std.Array String))) (reachable Bool)
        (seen (Std.Map.Buf String Bool)) (out (Std.Array.Buf Binding)))
      (returns Unit) (effects) (errors (:mcp.header String))
      (match node
        ((Std.Wire.Value.Object entries)
          (do
            (match (Std.Map.get entries "x-mcp-header")
              (Std.Option.None ())
              ((Std.Option.Some ann)
                (do
                  (if (|| (Std.Bool.not reachable) (Std.Array.is_empty path))
                    (error (:mcp.header "x-mcp-header is only valid on statically reachable properties")))
                  (if (Std.Map.contains entries "$ref")
                    (error (:mcp.header "x-mcp-header cannot be combined with $ref")))
                  (let raw_name
                    (match ann
                      ((Std.Wire.Value.String s) s)
                      (_ (error (:mcp.header "x-mcp-header must be a string")))))
                  (if (Std.Bool.not (valid_header_token raw_name))
                    (error (:mcp.header (++ "Invalid x-mcp-header token: " raw_name))))
                  (let lower (Std.String.ascii_lowercase raw_name))
                  (if (Std.Map.Buf.contains seen lower)
                    (error (:mcp.header (++ "Duplicate x-mcp-header: " raw_name))))
                  (let kind
                    (match (primitive_kind entries)
                      ((Std.Option.Some k) k)
                      (Std.Option.None
                        (error (:mcp.header (++ "x-mcp-header requires string, integer, or boolean type: " raw_name))))))
                  (Std.Map.Buf.put seen (~key lower) (~value true))
                  (Std.Array.Buf.push out
                    (Binding
                      .header (++ param_prefix raw_name)
                      .path (Std.Clone.clone path)
                      .kind kind)))))
            (let props_reachable
              (&& reachable
                (&& (is_object_container entries) (Std.Bool.not (Std.Map.contains entries "$ref")))))
            (for (entry (Std.Map.entries entries))
              (match (.key entry)
                ((or "x-mcp-header" "default" "const" "enum" "examples" "dependentRequired") ())
                ("properties"
                  (match (.value entry)
                    ((Std.Wire.Value.Object props)
                      (for (prop (Std.Map.entries props))
                        (walk_schema
                          (.value prop)
                          (Std.Array.push (Std.Clone.clone path) (Std.Clone.clone (.key prop)))
                          props_reachable seen out)))
                    (other (walk_unreachable other path seen out))))
                ((or "patternProperties" "dependentSchemas" "dependencies" "$defs" "definitions")
                  (match (.value entry)
                    ((Std.Wire.Value.Object sub)
                      (for (item (Std.Map.entries sub))
                        (walk_schema (.value item) path false seen out)))
                    (other (walk_unreachable other path seen out))))
                (_ (walk_unreachable (.value entry) path seen out))))))
        (_ ())))

    (fn bindings
      (doc "Collect statically reachable x-mcp-header bindings from an inputSchema, rejecting invalid annotations.")
      ((schema Std.Wire.Value))
      (returns (at (global) (Std.Array Binding))) (effects) (errors (:mcp.header String))
      (match schema
        ((Std.Wire.Value.Object _)
          (do
            (let seen (type (Std.Map.Buf String Bool)) (Std.Map.Buf.new))
            (let out (type (Std.Array.Buf Binding)) (Std.Array.Buf.new))
            (walk_schema schema (Std.Array.empty) true seen out)
            (Std.Array.Buf.take out)))
        (_ (error (:mcp.header "Expected object inputSchema")))))

    (fn lookup_path ((value Std.Wire.Value) (path (Std.Array String)))
      (returns (at ((parts value)) (Std.Option Std.Wire.Value))) (effects) (errors)
      (do
        (let (mut current) (Std.Option.Some value))
        (for (segment path)
          (if (let (Std.Option.Some parent) current)
            (set current (Std.Wire.Value.get parent segment))))
        current))

    (fn encode_parameter ((rule Binding) (value Std.Wire.Value))
      (returns (at (global) String)) (effects) (errors (:mcp.header String))
      (match (.kind rule)
        ("string"
          (match value
            ((Std.Wire.Value.String s) (encode s))
            (_ (error (:mcp.header (++ "Expected string value for " (.header rule)))))))
        ("integer"
          (match value
            ((Std.Wire.Value.Number n)
              (match (parse_safe_int n)
                ((Std.Option.Some i) (Std.Int.to_string i))
                (Std.Option.None (error (:mcp.header (++ "Expected safe integer value for " (.header rule)))))))
            (_ (error (:mcp.header (++ "Expected integer value for " (.header rule)))))))
        ("boolean"
          (match value
            ((Std.Wire.Value.Bool b) (if b "true" "false"))
            (_ (error (:mcp.header (++ "Expected boolean value for " (.header rule)))))))
        (_ (error (:mcp.header (++ "Unsupported binding kind for " (.header rule)))))))

    (fn parameters
      (doc "Generate mirrored Mcp-Param-* headers for present non-null parameter values.")
      ((rules (Std.Array Binding)) (args Std.Wire.Value))
      (returns (at (global) (Std.Array Std.Http.Header))) (effects) (errors (:mcp.header String))
      (do
        (let out (type (Std.Array.Buf Std.Http.Header)) (Std.Array.Buf.new))
        (for (rule rules)
          (if (Std.Array.is_empty (.path rule))
            (error (:mcp.header (++ "Empty binding path for " (.header rule)))))
          (match (lookup_path args (.path rule))
            (Std.Option.None ())
            ((Std.Option.Some Std.Wire.Value.Null) ())
            ((Std.Option.Some value)
              (Std.Array.Buf.push out (Std.Http.Header.text (.header rule) (encode_parameter rule value))))))
        (Std.Array.Buf.take out)))

    (fn check_value ((rule Binding) (body Std.Wire.Value) (decoded String))
      (returns Unit) (effects) (errors (:mcp.header String))
      (match (.kind rule)
        ("string"
          (match body
            ((Std.Wire.Value.String expected)
              (if (!= decoded expected)
                (error (:mcp.header (++ "Header value mismatch for " (.header rule))))))
            (_ (error (:mcp.header (++ "Expected string argument for " (.header rule)))))))
        ("integer"
          (match body
            ((Std.Wire.Value.Number raw_body)
              (match (parse_safe_int raw_body)
                (Std.Option.None
                  (error (:mcp.header (++ "Argument is not a safe integer for " (.header rule)))))
                ((Std.Option.Some expected)
                  (match (parse_safe_int decoded)
                    (Std.Option.None
                      (error (:mcp.header (++ "Header is not a safe integer for " (.header rule)))))
                    ((Std.Option.Some actual)
                      (if (!= actual expected)
                        (error (:mcp.header (++ "Header value mismatch for " (.header rule))))))))))
            (_ (error (:mcp.header (++ "Expected integer argument for " (.header rule)))))))
        ("boolean"
          (match body
            ((Std.Wire.Value.Bool expected)
              (if (!= decoded (if expected "true" "false"))
                (error (:mcp.header (++ "Header value mismatch for " (.header rule))))))
            (_ (error (:mcp.header (++ "Expected boolean argument for " (.header rule)))))))
        (_ (error (:mcp.header (++ "Unsupported binding kind for " (.header rule)))))))

    (fn check_raw_value ((rule Binding) (body Std.Wire.Value) (raw Std.Bytes))
      (returns Unit) (effects) (errors (:mcp.header String))
      (do
        ; Fast path: exact matching plain values avoid UTF-8 conversion and sentinel decoding.
        (let fast_ok
          (match (tuple (.kind rule) body)
            ((tuple "string" (Std.Wire.Value.String expected))
              (&& (HttpMetadata.bytes_eq_string raw expected)
                  (&& (valid_plain_header expected) (Std.Bool.not (is_sentinel expected)))))
            ((tuple "boolean" (Std.Wire.Value.Bool expected))
              (HttpMetadata.bytes_eq_string raw (if expected "true" "false")))
            ((tuple "integer" (Std.Wire.Value.Number raw_body))
              (&& (HttpMetadata.bytes_eq_string raw raw_body)
                  (Std.Option.is_some (parse_safe_int raw_body))))
            (_ false)))
        (if (Std.Bool.not fast_ok)
          (match (Std.Bytes.to_utf8 raw)
            (Std.Option.None
              (error (:mcp.header (++ "Header contains non-UTF-8 bytes: " (.header rule)))))
            ((Std.Option.Some text)
              (check_value rule body (decode text)))))))

    (fn validate_rule ((rule Binding) (args Std.Wire.Value) (headers (Std.Array Std.Http.Header)))
      (returns Unit) (effects) (errors (:mcp.header String))
      (do
        (let idx (HttpMetadata.single_index headers (.header rule)))
        (if (== idx -2)
          (error (:mcp.header (++ "Duplicate header: " (.header rule)))))
        (match (lookup_path args (.path rule))
          ((or Std.Option.None (Std.Option.Some Std.Wire.Value.Null))
            (if (>= idx 0)
              (error (:mcp.header (++ "Unexpected header for absent or null parameter: " (.header rule))))))
          ((Std.Option.Some body)
            (if (< idx 0)
              (error (:mcp.header (++ "Missing required header: " (.header rule))))
              (check_raw_value rule body (.value (Std.Array.at headers idx))))))))

    (fn validate_checked
      (doc "Validate pre-checked x-mcp-header rules against tool arguments without re-checking rule uniqueness.")
      ((rules (Std.Array Binding)) (args Std.Wire.Value) (headers (Std.Array Std.Http.Header)))
      (returns Unit) (effects) (errors (:mcp.header String))
      (for (rule rules)
        (validate_rule rule args headers)))

    (fn validate
      (doc "Validate recognized Mcp-Param-* headers against tool arguments, ignoring unrecognized headers.")
      ((rules (Std.Array Binding)) (args Std.Wire.Value) (headers (Std.Array Std.Http.Header)))
      (returns Unit) (effects) (errors (:mcp.header String))
      (do
        (let seen (type (Std.Map.Buf String Bool)) (Std.Map.Buf.new))
        (for (rule rules)
          (if (Std.Array.is_empty (.path rule))
            (error (:mcp.header (++ "Empty binding path for " (.header rule)))))
          (let lower (Std.String.ascii_lowercase (.header rule)))
          (if (Std.Map.Buf.contains seen lower)
            (error (:mcp.header (++ "Duplicate header rule: " (.header rule)))))
          (Std.Map.Buf.put seen (~key lower) (~value true))
          (validate_rule rule args headers))))))
