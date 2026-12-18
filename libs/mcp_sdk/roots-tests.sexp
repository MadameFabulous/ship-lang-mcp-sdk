(add
  (module RootsTests
    (fn expect_check_err ((value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Roots.check value)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn expect_result_err ((value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (do
        (let check_bad
          (match (Roots.check_result value)
            ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
            (_ false)))
        (let decode_bad
          (match (Roots.decode value)
            ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
            (_ false)))
        (&& check_bad decode_bad)))

    (test "Root wire format omits None fields, renames meta to _meta, and ignores unknown fields"
      (#expect (== Roots.method "roots/list"))
      (let minimal (Roots.Root .uri "file:///home/user/projects/myproject"))
      (#expect (== (.name minimal) Std.Option.None))
      (#expect (== (.meta minimal) Std.Option.None))
      (#expect (== (Std.Clone.clone minimal) minimal))
      (#expect
        (== (Std.Wire.to_value minimal)
          (Std.Json.parse "{\"uri\":\"file:///home/user/projects/myproject\"}")))
      (#expect (== (Std.Wire.from_value (Std.Wire.to_value minimal) .a Roots.Root) minimal))

      (let full_meta
        (Std.Map
          (=> "com.example/tag" (Std.Wire.Value.String "primary"))
          (=> "com.example/empty" Std.Wire.Value.Null)
          (=> "com.example/flags" (Std.Wire.Value.Object (Std.Map (=> "readonly" (Std.Wire.Value.Bool true)))))))
      (let full
        (Roots.Root
          .uri "file:///home/user/repos/backend"
          .name (Std.Option.Some "Backend")
          .meta (Std.Option.Some full_meta)))
      (let full_wire (Std.Wire.to_value full))
      (#expect
        (== full_wire
          (Std.Json.parse
            "{\"uri\":\"file:///home/user/repos/backend\",\"name\":\"Backend\",\"_meta\":{\"com.example/tag\":\"primary\",\"com.example/empty\":null,\"com.example/flags\":{\"readonly\":true}}}")))
      (#expect (== (Std.Wire.from_value full_wire .a Roots.Root) full))
      (#expect (== (Std.Clone.clone full) full))

      (let with_extra
        (Std.Json.parse
          "{\"uri\":\"file:///workspace\",\"name\":\"WS\",\"_meta\":{},\"extra\":123}"))
      (#expect
        (== (Std.Wire.from_value with_extra .a Roots.Root)
          (Roots.Root
            .uri "file:///workspace"
            .name (Std.Option.Some "WS")
            .meta (Std.Option.Some (Std.Map.empty))))))

    (test "check validates optional object params and _meta object"
      (for (good
        ["{}"
         "{\"_meta\":{}}"
         "{\"_meta\":{\"progressToken\":\"tok-1\",\"com.example/trace\":true}}"
         "{\"custom\":123}"])
        (#expect (== (Roots.check (Std.Json.parse good)) ())))

      (for (bad
        ["null"
         "true"
         "42"
         "\"roots/list\""
         "[]"
         "{\"_meta\":null}"
         "{\"_meta\":[]}"
         "{\"_meta\":\"bad\"}"
         "{\"_meta\":1}"
         "{\"_meta\":false}"])
        (#expect (expect_check_err (Std.Json.parse bad)))))

    (test "result encodes empty and populated root lists and round-trips through decode and check_result"
      (let empty_wire (Roots.result (Std.Array.empty)))
      (#expect (== empty_wire (Std.Json.parse "{\"roots\":[]}")))
      (#expect (== (Roots.check_result empty_wire) ()))
      (#expect (== (Roots.decode empty_wire) (Std.Array.empty)))

      (let roots
        [(Roots.Root .uri "file:///home/user/repos/frontend" .name (Std.Option.Some "Frontend"))
         (Roots.Root .uri "file:///home/user/repos/backend")
         (Roots.Root
           .uri "file://localhost/var/data/caf%C3%A9%20dir"
           .name (Std.Option.Some "")
           .meta (Std.Option.Some (Std.Map (=> "com.example/readonly" (Std.Wire.Value.Bool true)))))
         (Roots.Root
           .uri "file:///C:/Users/dev/.config/a..b"
           .meta (Std.Option.Some (Std.Map.empty)))])
      (let encoded (Roots.result roots))
      (#expect
        (== encoded
          (Std.Json.parse
            "{\"roots\":[{\"uri\":\"file:///home/user/repos/frontend\",\"name\":\"Frontend\"},{\"uri\":\"file:///home/user/repos/backend\"},{\"uri\":\"file://localhost/var/data/caf%C3%A9%20dir\",\"name\":\"\",\"_meta\":{\"com.example/readonly\":true}},{\"uri\":\"file:///C:/Users/dev/.config/a..b\",\"_meta\":{}}]}")))
      (#expect (== (Roots.check_result encoded) ()))
      (#expect (== (Roots.decode encoded) roots))

      (let with_result_meta_and_extra
        (Std.Json.parse
          "{\"roots\":[{\"uri\":\"file:///\",\"extra\":true},{\"uri\":\"file://fileserver/share/repo\",\"_meta\":{\"x\":[1,2]}}],\"_meta\":{\"trace\":\"ok\"},\"ext\":1}"))
      (#expect (== (Roots.check_result with_result_meta_and_extra) ()))
      (#expect
        (== (Roots.decode with_result_meta_and_extra)
          [(Roots.Root .uri "file:///")
           (Roots.Root
             .uri "file://fileserver/share/repo"
             .meta (Std.Option.Some (Std.Map (=> "x" (Std.Json.parse "[1,2]")))))])))

    (test "check_result and decode reject malformed results, bad field types, and invalid file:// URIs"
      (for (bad
        ["null"
         "[]"
         "\"roots\""
         "42"
         "{}"
         "{\"roots\":null}"
         "{\"roots\":{}}"
         "{\"roots\":\"file:///a\"}"
         "{\"roots\":[],\"_meta\":null}"
         "{\"roots\":[],\"_meta\":[]}"
         "{\"roots\":[],\"_meta\":\"bad\"}"
         "{\"roots\":[null]}"
         "{\"roots\":[\"file:///a\"]}"
         "{\"roots\":[{}]}"
         "{\"roots\":[{\"uri\":null}]}"
         "{\"roots\":[{\"uri\":123}]}"
         "{\"roots\":[{\"uri\":\"\"}]}"
         "{\"roots\":[{\"uri\":\"/home/user\"}]}"
         "{\"roots\":[{\"uri\":\"file:/home/user\"}]}"
         "{\"roots\":[{\"uri\":\"FILE:///home/user\"}]}"
         "{\"roots\":[{\"uri\":\"https://example.com/project\"}]}"
         "{\"roots\":[{\"uri\":\"file://\"}]}"
         "{\"roots\":[{\"uri\":\"file://localhost\"}]}"
         "{\"roots\":[{\"uri\":\"file://user@localhost/tmp\"}]}"
         "{\"roots\":[{\"uri\":\"file://@localhost/tmp\"}]}"
         "{\"roots\":[{\"uri\":\"file://localhost:8080/tmp\"}]}"
         "{\"roots\":[{\"uri\":\"file://localhost:/tmp\"}]}"
         "{\"roots\":[{\"uri\":\"file:///tmp?\"}]}"
         "{\"roots\":[{\"uri\":\"file:///tmp?v=1\"}]}"
         "{\"roots\":[{\"uri\":\"file:///tmp#\"}]}"
         "{\"roots\":[{\"uri\":\"file:///tmp#top\"}]}"
         "{\"roots\":[{\"uri\":\"file:///has space\"}]}"
         "{\"roots\":[{\"uri\":\"file:///bad%2\"}]}"
         "{\"roots\":[{\"uri\":\"file:///bad%ZZ\"}]}"
         "{\"roots\":[{\"uri\":\"file:///bad%FF\"}]}"
         "{\"roots\":[{\"uri\":\"file:///café\"}]}"
         "{\"roots\":[{\"uri\":\"file:///home/user/../etc\"}]}"
         "{\"roots\":[{\"uri\":\"file:///home/user/..\"}]}"
         "{\"roots\":[{\"uri\":\"file:///home/user/%2e%2e/etc\"}]}"
         "{\"roots\":[{\"uri\":\"file:///home/user/a%2F..%2Fb\"}]}"
         "{\"roots\":[{\"uri\":\"file:///C:/Users/..%5CWindows\"}]}"
         "{\"roots\":[{\"uri\":\"file:///home/user%00/etc\"}]}"
         "{\"roots\":[{\"uri\":\"file:///a\",\"name\":null}]}"
         "{\"roots\":[{\"uri\":\"file:///a\",\"name\":123}]}"
         "{\"roots\":[{\"uri\":\"file:///a\",\"name\":true}]}"
         "{\"roots\":[{\"uri\":\"file:///a\",\"_meta\":null}]}"
         "{\"roots\":[{\"uri\":\"file:///a\",\"_meta\":[]}]}"
         "{\"roots\":[{\"uri\":\"file:///a\",\"_meta\":\"x\"}]}"
         "{\"roots\":[{\"uri\":\"file:///ok\"},{\"uri\":\"http://bad\"}]}"])
        (#expect (expect_result_err (Std.Json.parse bad)))))))
