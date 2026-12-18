(mount Std)

(add
  (module Pagination
    (doc "Stateless MCP list pagination with stable canonical base64 cursors and generic page slicing.")

    (let cursor_version 1)

    (type Cursor
      (doc "Internal cursor payload encoded as canonical compact JSON inside RFC 4648 base64.")
      (meta (Std.Wire.unknown Reject))
      (record
        (.v Int)
        (.m String)
        (.o Int)
        (.p Int)
        (.c Int)))

    (module (behavior derived (Std.Wire.Encode Cursor)))
    (module (behavior derived (Std.Wire.Decode Cursor)))

    (type Window
      (doc "Half-open page slice [start, end) and optional opaque cursor for the next page.")
      (record
        (.start Int)
        (.end Int)
        (.next_cursor (Std.Option String))))

    (module (behavior derived (Std.Clone Window)))

    (fn encode_cursor ((method String) (offset Int) (page_size Int) (count Int))
      (returns (at (global) String)) (effects) (errors)
      (do
        (let payload
          (Cursor
            .v cursor_version
            .m (Std.Clone.clone method)
            .o offset
            .p page_size
            .c count))
        (match (Std.Json.encode payload)
          ((error _) (Std.Defect.panic "Pagination cursor encoding failed"))
          (json (Std.Wire.Base64.encode (Std.String.to_bytes json))))))

    (fn decode_cursor ((token String) (method String) (count Int) (page_size Int))
      (returns Int) (effects) (errors (:mcp.params String))
      (do
        (let raw
          (match (Std.Wire.Base64.decode token)
            ((Std.Option.Some bytes) bytes)
            (Std.Option.None (error (:mcp.params "Invalid cursor")))))
        ; Reuse the request parser and value reader so a cursor does not
        ; pull a second JSON decoder into every server.
        (let value
          (match (Std.Json.parse_bytes raw)
            ((error _) (error (:mcp.params "Invalid cursor")))
            (v v)))
        (let parsed
          (match (Std.Wire.from_value value .a Cursor)
            ((error _) (error (:mcp.params "Invalid cursor")))
            (cursor cursor)))
        (if (!= (.v parsed) cursor_version)
          (error (:mcp.params "Unsupported cursor version")))
        (if (!= (.m parsed) method)
          (error (:mcp.params "Cursor does not match method")))
        (if (|| (!= (.p parsed) page_size) (!= (.c parsed) count))
          (error (:mcp.params "Cursor is not compatible with current listing")))
        (let offset (.o parsed))
        (if (|| (<= offset 0) (>= offset count))
          (error (:mcp.params "Cursor offset is out of range")))
        (if (!= (Std.Int.remainder offset page_size) 0)
          (error (:mcp.params "Cursor offset is not aligned to page size")))
        (if (!= (encode_cursor method offset page_size count) token)
          (error (:mcp.params "Noncanonical cursor")))
        offset))

    (fn window
      (doc "Compute the half-open [start, end) page window and optional next cursor for a list request.")
      ((method String) (params Std.Wire.Value) (count Int) (page_size Int))
      (returns (at (global) Window)) (effects) (errors (:mcp.params String))
      (do
        (if (< count 0)
          (error (:mcp.params "Expected a non-negative item count")))
        (if (<= page_size 0)
          (error (:mcp.params "Expected a positive page size")))
        (let fields
          (match params
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected a params object")))))
        (let start
          (match (Std.Map.get fields "cursor")
            (Std.Option.None 0)
            ((Std.Option.Some (Std.Wire.Value.String token))
              (decode_cursor token method count page_size))
            ((Std.Option.Some _)
              (error (:mcp.params "Expected a string cursor")))))
        (let remaining (- count start))
        (let end
          (if (< page_size remaining)
            (+ start page_size)
            count))
        (let next_cursor
          (if (< end count)
            (Std.Option.Some (encode_cursor method end page_size count))
            Std.Option.None))
        (Window .start start .end end .next_cursor next_cursor)))

    (fn page
      (doc "Slice items to the half-open page window [start, end), cloning items into a global array.")
      (types ('a (Std.Clone (= Owned 'a))))
      ((items (Std.Array 'a)) (window Window))
      (returns (at (global) (Std.Array 'a))) (effects) (errors)
      (do
        (let len (Std.Array.len items))
        (let from
          (if (< (.start window) 0)
            0
            (if (> (.start window) len) len (.start window))))
        (let to
          (if (< (.end window) from)
            from
            (if (> (.end window) len) len (.end window))))
        (let out (type (Std.Array.Buf 'a)) (Std.Array.Buf.new (~capacity (- to from))))
        (let (mut i) from)
        (while (< i to)
          (Std.Array.Buf.push out (Std.Clone.clone (Std.Array.at items i)))
          (set i (+ i 1)))
        (Std.Array.Buf.take out)))))
