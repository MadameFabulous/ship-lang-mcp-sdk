(add
  (module HttpMetadata
    (doc "Header fields shared by the July HTTP client and server.")
    (let version "MCP-Protocol-Version")
    (let method "Mcp-Method")
    (let name "Mcp-Name")
    (let json "application/json")
    (let events "text/event-stream")
    (let accept "application/json, text/event-stream")

    (fn eq_ascii_ci ((a String) (b String)) (returns Bool) (effects) (errors)
      (|| (== a b) (Std.String.eq_ignore_ascii_case a b)))

    (fn bytes_eq_bytes_ascii_ci ((raw Std.Bytes) (expected Std.Bytes)) (returns Bool) (effects) (errors)
      (if (== (Std.Bytes.raw_len raw) (Std.Bytes.raw_len expected))
        (do
          (let left (Std.Bytes.raw_slice raw))
          (let right (Std.Bytes.raw_slice expected))
          (|| (Std.Bytes.raw_equal left right)
              (Std.Http.Http1.slice_eq_slice_ci left right)))
        false))

    (fn bytes_eq_ascii_ci ((raw Std.Bytes) (text String)) (returns Bool) (effects) (errors)
      (if (== (Std.Bytes.raw_len raw) (Std.String.byte_len text))
        (do
          (let left (Std.Bytes.raw_slice raw))
          (let right (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text)))
          (|| (Std.Bytes.raw_equal left right)
              (Std.Http.Http1.slice_eq_slice_ci left right)))
        false))

    (fn slice_eq_exact ((a Std.Bytes.Slice) (b Std.Bytes.Slice) (len Int)) (returns Bool) (effects) (errors)
      (do
        (let (mut i) 0)
        (let (mut eq) true)
        (while (&& eq (< i len))
          (if (!= (Std.Bytes.Slice.raw_at a i) (Std.Bytes.Slice.raw_at b i))
            (set eq false))
          (set i (+ i 1)))
        eq))

    (fn bytes_eq_string ((raw Std.Bytes) (text String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.Bytes.raw_len raw))
        (if (== len (Std.String.byte_len text))
          (do
            (let left (Std.Bytes.raw_slice raw))
            (let right (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text)))
            (|| (Std.Bytes.raw_equal left right)
                (slice_eq_exact left right len)))
          false)))

    (type HeaderIndex
      (doc "Single-pass indices of MCP HTTP headers (-1 absent, -2 duplicate).")
      (record
        (.host Int)
        (.origin Int)
        (.content_type Int)
        (.accept Int)
        (.version Int)
        (.method Int)
        (.name Int)))

    (fn scan_headers
      (doc "Scan request headers once, recording unique index, -1 for absent, or -2 for duplicate.")
      ((headers (Std.Array Std.Http.Header)))
      (returns HeaderIndex) (effects) (errors)
      (do
        (let total (Std.Array.len headers))
        (let (mut i) 0)
        (let (mut host_idx) -1)
        (let (mut origin_idx) -1)
        (let (mut content_type_idx) -1)
        (let (mut accept_idx) -1)
        (let (mut version_idx) -1)
        (let (mut method_idx) -1)
        (let (mut name_idx) -1)
        (while (< i total)
          (let hname (.name (Std.Array.at headers i)))
          (match (Std.String.byte_len hname)
            (4
              (if (eq_ascii_ci hname "Host")
                (set host_idx (if (== host_idx -1) i -2))))
            (6
              (if (eq_ascii_ci hname "Accept")
                (set accept_idx (if (== accept_idx -1) i -2))
                (if (eq_ascii_ci hname "Origin")
                  (set origin_idx (if (== origin_idx -1) i -2)))))
            (8
              (if (eq_ascii_ci hname name)
                (set name_idx (if (== name_idx -1) i -2))))
            (10
              (if (eq_ascii_ci hname method)
                (set method_idx (if (== method_idx -1) i -2))))
            (12
              (if (eq_ascii_ci hname "Content-Type")
                (set content_type_idx (if (== content_type_idx -1) i -2))))
            (20
              (if (eq_ascii_ci hname version)
                (set version_idx (if (== version_idx -1) i -2))))
            (_ ()))
          (set i (+ i 1)))
        (HeaderIndex
          .host host_idx
          .origin origin_idx
          .content_type content_type_idx
          .accept accept_idx
          .version version_idx
          .method method_idx
          .name name_idx)))

    (fn single_index
      (doc "Index of a unique header, -1 for absent or -2 for duplicate.")
      ((headers (Std.Array Std.Http.Header)) (key String))
      (returns Int) (effects) (errors)
      (do
        (let len (Std.String.byte_len key))
        (let total (Std.Array.len headers))
        (let (mut i) 0)
        (let (mut found) -1)
        (while (&& (< i total) (!= found -2))
          (let item (Std.Array.at headers i))
          (let hname (.name item))
          (if (&& (== (Std.String.byte_len hname) len) (eq_ascii_ci hname key))
            (set found (if (== found -1) i -2)))
          (set i (+ i 1)))
        found))

    (fn single ((headers (Std.Array Std.Http.Header)) (key String))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (do
        (let idx (single_index headers key))
        (if (>= idx 0)
          (Std.Bytes.to_utf8 (.value (Std.Array.at headers idx)))
          Std.Option.None)))

    (fn media_type ((value String)) (returns (at (global) String)) (effects) (errors)
      (match value
        ("application/json" json)
        ("text/event-stream" events)
        (_ (match (Std.String.Slice.split_once value (~on ";"))
          ((Std.Option.Some pair) (Std.String.lowercase (Std.String.Slice.trim (.before pair))))
          (Std.Option.None (Std.String.lowercase (Std.String.Slice.trim value)))))))

    (fn content_type_at ((headers (Std.Array Std.Http.Header)) (idx Int))
      (returns (at (global) String)) (effects) (errors)
      (if (< idx 0)
        ""
        (do
          (let raw (.value (Std.Array.at headers idx)))
          (if (== raw b"application/json")
            json
            (if (== raw b"text/event-stream")
              events
              (match (Std.Bytes.to_utf8 raw)
                ((Std.Option.Some value) (media_type value))
                (Std.Option.None "")))))))

    (fn content_type ((headers (Std.Array Std.Http.Header)))
      (returns (at (global) String)) (effects) (errors)
      (content_type_at headers (single_index headers "Content-Type")))

    (fn string_field ((obj Std.Wire.Value) (key String))
      (returns (at (global) String)) (effects) (errors (:mcp.header String))
      (match (Std.Wire.Value.get obj key)
        ((Std.Option.Some (Std.Wire.Value.String text)) (Std.Clone.clone text))
        (_ (error (:mcp.header (++ "Expected a string in " key))))))

    (fn request_name_field ((req_method String))
      (returns (Std.Option String)) (effects) (errors)
      (match req_method
        ((or "tools/call" "prompts/get") (Std.Option.Some "name"))
        (m (when (Tasks.verb m)) (Std.Option.Some "taskId"))
        ("resources/read" (Std.Option.Some "uri"))
        (_ Std.Option.None)))

    (fn request_name ((req Protocol.Request))
      (returns (at (global) (Std.Option String))) (effects) (errors (:mcp.header String))
      (match (request_name_field (.method req))
        ((Std.Option.Some field) (Std.Option.Some (string_field (.params req) field)))
        (Std.Option.None Std.Option.None)))

    (fn arguments ((req Protocol.Request)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Wire.Value.get (.params req) "arguments")
        ((Std.Option.Some args) (Std.Clone.clone args))
        (Std.Option.None (Std.Wire.Value.Object (Std.Map.empty)))))))
