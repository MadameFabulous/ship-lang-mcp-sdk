(add
  (module HttpHeadersTests
    (fn decode_rejected ((raw String)) (returns Bool) (effects) (errors)
      (match (HttpHeaders.decode raw)
        ((error (:mcp.header msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn bindings_rejected ((schema_json String)) (returns Bool) (effects) (errors)
      (match (Std.Json.parse schema_json)
        ((error _) false)
        (schema
          (match (HttpHeaders.bindings schema)
            ((error (:mcp.header msg)) (Std.Bool.not (Std.String.is_empty msg)))
            (_ false)))))

    (fn parameters_rejected ((rules (Std.Array HttpHeaders.Binding)) (args_json String))
      (returns Bool) (effects) (errors)
      (match (Std.Json.parse args_json)
        ((error _) false)
        (args
          (match (HttpHeaders.parameters rules args)
            ((error (:mcp.header msg)) (Std.Bool.not (Std.String.is_empty msg)))
            (_ false)))))

    (type ValidateOutcome (variant Ok (Err String)))

    (fn run_validate
      ((rules (Std.Array HttpHeaders.Binding)) (args_json String)
        (headers (Std.Array Std.Http.Header)))
      (returns (at (global) ValidateOutcome)) (effects) (errors)
      (match (Std.Json.parse args_json)
        ((error _) (Std.Defect.panic (++ "Invalid test JSON: " args_json)))
        (args
          (match (HttpHeaders.validate rules args headers)
            ((error (:mcp.header msg)) (ValidateOutcome.Err msg))
            (_ ValidateOutcome.Ok)))))

    (fn run_validate_checked
      ((rules (Std.Array HttpHeaders.Binding)) (args_json String)
        (headers (Std.Array Std.Http.Header)))
      (returns (at (global) ValidateOutcome)) (effects) (errors)
      (match (Std.Json.parse args_json)
        ((error _) (Std.Defect.panic (++ "Invalid test JSON: " args_json)))
        (args
          (match (HttpHeaders.validate_checked rules args headers)
            ((error (:mcp.header msg)) (ValidateOutcome.Err msg))
            (_ ValidateOutcome.Ok)))))

    (fn validate_ok
      ((rules (Std.Array HttpHeaders.Binding)) (args_json String)
        (headers (Std.Array Std.Http.Header)))
      (returns Bool) (effects) (errors)
      (do
        (let v1 (run_validate rules args_json headers))
        (let v2 (run_validate_checked rules args_json headers))
        (&& (== v1 ValidateOutcome.Ok) (== v2 ValidateOutcome.Ok))))

    (fn validate_rejected
      ((rules (Std.Array HttpHeaders.Binding)) (args_json String)
        (headers (Std.Array Std.Http.Header)))
      (returns Bool) (effects) (errors)
      (do
        (let v1 (run_validate rules args_json headers))
        (let v2 (run_validate_checked rules args_json headers))
        (&& (== v1 v2)
          (match v1
            ((ValidateOutcome.Err msg) (Std.Bool.not (Std.String.is_empty msg)))
            (ValidateOutcome.Ok false)))))

    (fn validate_only_rejected
      ((rules (Std.Array HttpHeaders.Binding)) (args_json String)
        (headers (Std.Array Std.Http.Header)))
      (returns Bool) (effects) (errors)
      (match (run_validate rules args_json headers)
        ((ValidateOutcome.Err msg) (Std.Bool.not (Std.String.is_empty msg)))
        (ValidateOutcome.Ok false)))

    (test "encode and decode match MCP spec examples and roundtrip edge cases"
      (#expect (== (HttpHeaders.encode "us-west1") "us-west1"))
      (#expect (== (HttpHeaders.encode "Hello, 世界") "=?base64?SGVsbG8sIOS4lueVjA==?="))
      (#expect (== (HttpHeaders.encode " padded ") "=?base64?IHBhZGRlZCA=?="))
      (#expect (== (HttpHeaders.encode "line1\nline2") "=?base64?bGluZTEKbGluZTI=?="))
      (#expect (== (HttpHeaders.encode "=?base64?literal?=") "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?="))
      (#expect (== (HttpHeaders.encode "") ""))
      (#expect (== (HttpHeaders.encode "Seattle, WA") "Seattle, WA"))
      (#expect (== (HttpHeaders.encode "col1\tcol2") "col1\tcol2"))
      (#expect (== (HttpHeaders.encode "=?BASE64?Zm9v?=") "=?BASE64?Zm9v?="))
      (#expect (== (HttpHeaders.decode "=?base64??=") ""))
      (#expect (== (HttpHeaders.decode "=?BASE64?Zm9v?=") "=?BASE64?Zm9v?="))
      (let samples
        ["" "us-west1" "Seattle, WA" "col1\tcol2" "Hello, 世界" "🚀" " padded " " lead" "trail "
         "\tlead" "trail\t" " " "\t" "line1\nline2" "a\rb" "a\u{0000}b" "del\u{007f}"
         "=?base64?literal?=" "=?base64??=" "=?base64?=" "=?BASE64?Zm9v?="])
      (for (sample samples)
        (#expect (== (HttpHeaders.decode (HttpHeaders.encode sample)) sample))))

    (test "decode rejects invalid header characters, surrounding whitespace, and broken base64"
      (for (bad [" lead" "trail " "\tlead" "trail\t" " " "\t" "a\nb" "a\rb" "a\u{0000}b"
                 "a\u{007f}b" "Hello, 世界" "=?base64?=" "=?base64?not_valid!?="
                 "=?base64?Zg=?=" "=?base64?Zh==?=" "=?base64?Zm9v ?=" "=?base64?/w==?="
                 "=?base64?wKg=?="])
        (#expect (decode_rejected bad))))

    (test "bindings collects top-level, nested, and nullable primitive x-mcp-header annotations"
      (let empty_schema (Std.Json.parse "{\"type\":\"object\"}"))
      (#expect (== (HttpHeaders.bindings empty_schema) []))
      (let schema
        (Std.Json.parse
          "{\"type\":\"object\",\"dependentRequired\":{\"x-mcp-header\":[\"region\"]},\"dependencies\":{\"x-mcp-header\":[\"region\"]},\"properties\":{\"region\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"limit\":{\"type\":[\"integer\",\"null\"],\"x-mcp-header\":\"Limit\"},\"x-mcp-header\":{\"type\":\"string\",\"default\":{\"x-mcp-header\":\"ignored\"},\"examples\":[{\"x-mcp-header\":\"ignored\"}]},\"ctx\":{\"type\":\"object\",\"properties\":{\"debug\":{\"type\":\"boolean\",\"x-mcp-header\":\"Debug_Flag!#$%&'*+-.^`|~\"},\"deep\":{\"properties\":{\"tenant\":{\"type\":[\"null\",\"string\"],\"x-mcp-header\":\"Tenant-Id\"}}}}}}}"))
      (let rules (HttpHeaders.bindings schema))
      (#expect (== (Std.Array.len rules) 4))
      (#expect
        (== rules
          [(HttpHeaders.Binding .header "Mcp-Param-Debug_Flag!#$%&'*+-.^`|~" .path ["ctx" "debug"] .kind "boolean")
           (HttpHeaders.Binding .header "Mcp-Param-Tenant-Id" .path ["ctx" "deep" "tenant"] .kind "string")
           (HttpHeaders.Binding .header "Mcp-Param-Limit" .path ["limit"] .kind "integer")
           (HttpHeaders.Binding .header "Mcp-Param-Region" .path ["region"] .kind "string")])))

    (test "bindings rejects invalid names, duplicates, non-primitive types, and unreachable paths"
      (for (bad
        ["null"
         "[]"
         "{\"type\":\"object\",\"x-mcp-header\":\"Root\"}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":123}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":null}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Bad Name\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Bad:Name\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Bad\\r\\nName\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Bad/Name\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"héllo\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"b\":{\"type\":\"string\",\"x-mcp-header\":\"region\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"nested\":{\"type\":\"object\",\"properties\":{\"b\":{\"type\":\"integer\",\"x-mcp-header\":\"REGION\"}}}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"number\",\"x-mcp-header\":\"Amount\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"object\",\"x-mcp-header\":\"Obj\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"array\",\"x-mcp-header\":\"Arr\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"null\",\"x-mcp-header\":\"Nil\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"x-mcp-header\":\"NoType\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":[\"string\",\"integer\"],\"x-mcp-header\":\"Union\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":[\"number\",\"null\"],\"x-mcp-header\":\"NumNull\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":[\"null\"],\"x-mcp-header\":\"OnlyNull\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"$ref\":\"#/$defs/s\",\"x-mcp-header\":\"Ref\"}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"x-mcp-header\":\"Item\"}}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"array\",\"prefixItems\":[{\"type\":\"string\",\"x-mcp-header\":\"Pref\"}]}}}"
         "{\"type\":\"object\",\"oneOf\":[{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"One\"}}}]}"
         "{\"type\":\"object\",\"anyOf\":[{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Any\"}}}]}"
         "{\"type\":\"object\",\"allOf\":[{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"All\"}}}]}"
         "{\"type\":\"object\",\"not\":{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Not\"}}}}"
         "{\"type\":\"object\",\"if\":{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"If\"}}},\"then\":{}}"
         "{\"type\":\"object\",\"then\":{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Then\"}}}}"
         "{\"type\":\"object\",\"else\":{\"properties\":{\"a\":{\"type\":\"string\",\"x-mcp-header\":\"Else\"}}}}"
         "{\"type\":\"object\",\"$defs\":{\"sub\":{\"type\":\"string\",\"x-mcp-header\":\"Def\"}}}"
         "{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\",\"x-mcp-header\":\"Add\"}}"
         "{\"type\":\"object\",\"patternProperties\":{\"^x-\":{\"type\":\"string\",\"x-mcp-header\":\"Pat\"}}}"
         "{\"type\":\"object\",\"dependencies\":{\"a\":{\"properties\":{\"b\":{\"type\":\"string\",\"x-mcp-header\":\"Dep\"}}}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"$ref\":\"#/$defs/o\",\"properties\":{\"b\":{\"type\":\"string\",\"x-mcp-header\":\"UnderRef\"}}}}}"
         "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"properties\":{\"b\":{\"type\":\"string\",\"x-mcp-header\":\"UnderStr\"}}}}}"] )
        (#expect (bindings_rejected bad))))

    (test "parameters generates encoded headers, omits absent/null, and checks safe integers"
      (let schema
        (Std.Json.parse
          "{\"type\":\"object\",\"properties\":{\"region\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"count\":{\"type\":\"integer\",\"x-mcp-header\":\"Count\"},\"flag\":{\"type\":\"boolean\",\"x-mcp-header\":\"Flag\"},\"nested\":{\"type\":\"object\",\"properties\":{\"note\":{\"type\":\"string\",\"x-mcp-header\":\"Note\"}}}}}"))
      (let rules (HttpHeaders.bindings schema))
      (let args
        (Std.Json.parse
          "{\"region\":\"us-west1\",\"count\":42.0,\"flag\":false,\"nested\":{\"note\":\"Hello, 世界\"}}"))
      (let headers (HttpHeaders.parameters rules args))
      (#expect
        (== headers
          [(Std.Http.Header.text "Mcp-Param-Count" "42")
           (Std.Http.Header.text "Mcp-Param-Flag" "false")
           (Std.Http.Header.text "Mcp-Param-Note" "=?base64?SGVsbG8sIOS4lueVjA==?=")
           (Std.Http.Header.text "Mcp-Param-Region" "us-west1")]))
      (#expect (validate_ok rules "{\"region\":\"us-west1\",\"count\":42.0,\"flag\":false,\"nested\":{\"note\":\"Hello, 世界\"}}" headers))
      (#expect (== (HttpHeaders.parameters rules (Std.Json.parse "{\"region\":null,\"nested\":null}")) []))
      (#expect (== (HttpHeaders.parameters rules (Std.Json.parse "{}")) []))
      (let max_headers (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":9007199254740991}")))
      (#expect (== max_headers [(Std.Http.Header.text "Mcp-Param-Count" "9007199254740991")]))
      (let min_headers (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":-9007199254740991}")))
      (#expect (== min_headers [(Std.Http.Header.text "Mcp-Param-Count" "-9007199254740991")]))
      (let neg_zero_headers (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":-0.0}")))
      (#expect (== neg_zero_headers [(Std.Http.Header.text "Mcp-Param-Count" "0")]))
      (let sci_headers (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":4.2e1}")))
      (#expect (== sci_headers [(Std.Http.Header.text "Mcp-Param-Count" "42")]))
      (#expect (== (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":90071992547409910e-1}"))
        [(Std.Http.Header.text "Mcp-Param-Count" "9007199254740991")]))
      (#expect (== (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":0e999999999}"))
        [(Std.Http.Header.text "Mcp-Param-Count" "0")]))
      (#expect (== (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":100000000000000000000e-20}"))
        [(Std.Http.Header.text "Mcp-Param-Count" "1")]))
      (#expect (== (HttpHeaders.parameters rules (Std.Json.parse "{\"count\":0.00000000000000000001e20}"))
        [(Std.Http.Header.text "Mcp-Param-Count" "1")]))
      (for (bad_args
        ["{\"count\":9007199254740992}"
         "{\"count\":-9007199254740992}"
         "{\"count\":1e16}"
         "{\"count\":42.5}"
         "{\"count\":1e-1}"
         "{\"count\":\"42\"}"
         "{\"region\":42}"
         "{\"flag\":\"true\"}"])
        (#expect (parameters_rejected rules bad_args))))

    (test "validate enforces case-insensitive matching, numeric ints, base64, and ignores unrecognized headers"
      (let schema
        (Std.Json.parse
          "{\"type\":\"object\",\"properties\":{\"region\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"count\":{\"type\":\"integer\",\"x-mcp-header\":\"Count\"},\"flag\":{\"type\":\"boolean\",\"x-mcp-header\":\"Flag\"},\"nested\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\",\"x-mcp-header\":\"Text\"}}}}}"))
      (let rules (HttpHeaders.bindings schema))
      (let raw_bad_buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push_byte raw_bad_buf (Std.Byte.from_int 255))
      (let bad_bytes (Std.Bytes.Buf.take raw_bad_buf))
      (#expect
        (validate_ok rules
          "{\"region\":\"us-west1\",\"count\":42,\"flag\":true,\"nested\":{\"text\":\" padded \"}}"
          [(Std.Http.Header.text "MCP-Protocol-Version" "2026-07-28")
           (Std.Http.Header.text "Mcp-Method" "tools/call")
           (Std.Http.Header.text "Mcp-Name" "execute_sql")
           (Std.Http.Header.text "Mcp-Param-Unrecognized" "whatever")
           (Std.Http.Header.bytes "Mcp-Param-Unrecognized" bad_bytes)
           (Std.Http.Header.text "mcp-param-region" "us-west1")
           (Std.Http.Header.text "MCP-PARAM-COUNT" "42.0")
           (Std.Http.Header.text "Mcp-Param-Flag" "=?base64?dHJ1ZQ==?=")
           (Std.Http.Header.text "Mcp-Param-Text" "=?base64?IHBhZGRlZCA=?=")]))
      (#expect
        (validate_ok rules
          "{\"count\":42.0}"
          [(Std.Http.Header.text "Mcp-Param-Count" "42")]))
      (#expect
        (validate_ok rules
          "{\"count\":0}"
          [(Std.Http.Header.text "Mcp-Param-Count" "-0.0")]))
      (#expect
        (validate_ok rules
          "{\"count\":100}"
          [(Std.Http.Header.text "Mcp-Param-Count" "1e2")]))
      (#expect
        (validate_ok rules
          "{\"region\":\"\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "")]))
      (#expect
        (validate_ok rules
          "{\"region\":\"\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "=?base64??=")]))
      (#expect
        (validate_ok rules
          "{\"region\":\"=?base64?literal?=\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=")]))
      (#expect
        (validate_ok rules
          "{\"region\":null}"
          [(Std.Http.Header.text "Mcp-Param-Other" "ignored")]))
      (#expect
        (validate_rejected rules
          "{\"region\":\"us-west1\"}"
          []))
      (#expect
        (validate_rejected rules
          "{\"flag\":false}"
          []))
      (#expect
        (validate_rejected rules
          "{\"count\":0}"
          []))
      (#expect
        (validate_rejected rules
          "{\"region\":\"\"}"
          []))
      (#expect
        (validate_rejected rules
          "{\"region\":\"us-west1\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "us-west1")
           (Std.Http.Header.text "mcp-param-region" "us-west1")]))
      (#expect
        (validate_rejected rules
          "{}"
          [(Std.Http.Header.text "Mcp-Param-Region" "us-west1")]))
      (#expect
        (validate_rejected rules
          "{\"region\":null}"
          [(Std.Http.Header.text "Mcp-Param-Region" "null")]))
      (#expect
        (validate_rejected rules
          "{\"region\":\"us-west1\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "US-WEST1")]))
      (#expect
        (validate_rejected rules
          "{\"flag\":true}"
          [(Std.Http.Header.text "Mcp-Param-Flag" "True")]))
      (#expect
        (validate_rejected rules
          "{\"region\":\" padded \"}"
          [(Std.Http.Header.text "Mcp-Param-Region" " padded ")]))
      (#expect
        (validate_rejected rules
          "{\"region\":\"us-west1\"}"
          [(Std.Http.Header.bytes "Mcp-Param-Region" bad_bytes)]))
      (#expect
        (validate_rejected rules
          "{\"region\":\"us-west1\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "=?base64?bad!?=")]))
      (#expect
        (validate_rejected rules
          "{\"count\":42}"
          [(Std.Http.Header.text "Mcp-Param-Count" "42.5")]))
      (#expect
        (validate_rejected rules
          "{\"count\":9007199254740992}"
          [(Std.Http.Header.text "Mcp-Param-Count" "9007199254740992")]))
      (#expect
        (validate_rejected rules
          "{\"count\":42}"
          [(Std.Http.Header.text "Mcp-Param-Count" "9007199254740992")]))
      (#expect
        (validate_rejected rules
          "{\"region\":123}"
          [(Std.Http.Header.text "Mcp-Param-Region" "123")]))
      (#expect
        (validate_rejected rules
          "{\"count\":42}"
          [(Std.Http.Header.text "Mcp-Param-Count" "=?base64?IDQyIA==?=")]))
      (#expect
        (validate_rejected rules
          "{}"
          [(Std.Http.Header.text "Mcp-Param-Region" "a")
           (Std.Http.Header.text "mcp-param-region" "b")])))

    (test "differential invariant: validate equals validate_checked across fast/slow paths and rule validation guards public validate"
      (let schema
        (Std.Json.parse
          "{\"type\":\"object\",\"properties\":{\"region\":{\"type\":\"string\",\"x-mcp-header\":\"Region\"},\"count\":{\"type\":\"integer\",\"x-mcp-header\":\"Count\"},\"flag\":{\"type\":\"boolean\",\"x-mcp-header\":\"Flag\"}}}"))
      (let rules (HttpHeaders.bindings schema))
      (let bad_bytes (Std.Bytes.from_array [(Std.Byte.from_int 255)]))
      (let cases [
        ; Fast path & slow path valid cases
        (tuple true "{\"region\":\"us-west1\",\"count\":42,\"flag\":true}"
          [(Std.Http.Header.text "Mcp-Param-Region" "us-west1")
           (Std.Http.Header.text "Mcp-Param-Count" "42")
           (Std.Http.Header.text "Mcp-Param-Flag" "true")])
        (tuple true "{\"region\":\"\",\"count\":0,\"flag\":false}"
          [(Std.Http.Header.text "mcp-param-region" "")
           (Std.Http.Header.text "MCP-PARAM-COUNT" "0")
           (Std.Http.Header.text "Mcp-Param-Flag" "false")])
        (tuple true "{\"region\":\"Hello, 世界\",\"count\":42.0,\"flag\":true}"
          [(Std.Http.Header.text "Mcp-Param-Region" (HttpHeaders.encode "Hello, 世界"))
           (Std.Http.Header.text "Mcp-Param-Count" "42")
           (Std.Http.Header.text "Mcp-Param-Flag" "=?base64?dHJ1ZQ==?=")])
        (tuple true "{\"region\":\"=?base64?=\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" (HttpHeaders.encode "=?base64?="))])
        (tuple true "{\"region\":null}" [])
        ; Fast path traps & rejections
        (tuple false "{\"region\":\"=?base64?=\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "=?base64?=")])
        (tuple false "{\"region\":\" padded \"}"
          [(Std.Http.Header.text "Mcp-Param-Region" " padded ")])
        (tuple false "{\"region\":\"Hello, 世界\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "Hello, 世界")])
        (tuple false "{\"count\":9007199254740992}"
          [(Std.Http.Header.text "Mcp-Param-Count" "9007199254740992")])
        (tuple false "{\"region\":\"us-west1\"}"
          [(Std.Http.Header.text "Mcp-Param-Region" "us-west1")
           (Std.Http.Header.text "mcp-param-region" "us-west1")])
        (tuple false "{\"region\":\"us-west1\"}"
          [(Std.Http.Header.bytes "Mcp-Param-Region" bad_bytes)])
        (tuple false "{\"region\":\"us-west1\"}" [])
        (tuple false "{}" [(Std.Http.Header.text "Mcp-Param-Region" "us-west1")])
      ])
      (for (entry cases)
        (let (tuple should_pass args_json headers) entry)
        (let v1 (run_validate rules args_json headers))
        (let v2 (run_validate_checked rules args_json headers))
        (#expect (== v1 v2))
        (if should_pass
          (#expect (== v1 ValidateOutcome.Ok))
          (#expect (match v1 ((ValidateOutcome.Err msg) (Std.Bool.not (Std.String.is_empty msg))) (_ false)))))
      ; Public validate still rejects duplicate rules and empty binding paths.
      (let dup_rules [
        (HttpHeaders.Binding .header "Mcp-Param-Region" .path ["region"] .kind "string")
        (HttpHeaders.Binding .header "mcp-param-region" .path ["region"] .kind "string")])
      (#expect (validate_only_rejected dup_rules "{}" []))
      (let empty_path_rules [
        (HttpHeaders.Binding .header "Mcp-Param-Region" .path [] .kind "string")])
      (#expect (validate_only_rejected empty_path_rules "{}" [])))

    (test "round-trip invariant: decode(encode(s)) == s across all 0x00..0x7F bytes, UTF-8, and =?base64? prefixes"
      ; Every single 7-bit ASCII byte 0x00..0x7F standalone, leading, trailing, and interior.
      (let (mut b) 0)
      (while (< b 128)
        (let ch
          (match (Std.Bytes.to_utf8 (Std.Bytes.from_array [(Std.Byte.from_int b)]))
            ((Std.Option.Some s) s)
            (Std.Option.None (Std.Defect.panic "Expected valid ASCII byte"))))
        (for (sample [ch (++ "a" ch) (++ ch "a") (++ "a" (++ ch "b"))])
          (let enc (HttpHeaders.encode sample))
          (#expect (HttpHeaders.valid_plain_header enc))
          (#expect (== (HttpHeaders.decode enc) sample)))
        (set b (+ b 1)))
      ; UTF-8 multi-byte sequences and =?base64? prefix / sentinel boundary strings.
      (let special_samples [
        ""
        "café"
        "日本語テスト"
        "🚀🎉✨"
        "mixed\u{feff}bom"
        "a\u{0000}\u{000d}\u{000a}\u{007f}z"
        "=?base64?"
        "=?base64?="
        "=?base64??="
        "=?base64?Zm9v?="
        "=?base64?literal?="
        "=?base64?=?base64?nested?=?="
        "=?base64?unclosed"
        "=?BASE64?Zm9v?="
        "prefix=?base64?Zm9v?="
        "=?base64?Zm9v?=suffix"
        " =?base64?Zm9v?="
        "=?base64?Zm9v?= "
      ])
      (for (s special_samples)
        (let enc (HttpHeaders.encode s))
        (#expect (HttpHeaders.valid_plain_header enc))
        (#expect (== (HttpHeaders.decode enc) s))))))
