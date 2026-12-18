(add
  (module ResourceUriTests
    (fn compile_rejected ((pattern String)) (returns Bool) (effects) (errors)
      (match (ResourceUri.compile pattern)
        ((error (:mcp.registry msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn must_compile ((pattern String))
      (returns (at (global) ResourceUri.Template)) (effects) (errors)
      (match (ResourceUri.compile pattern)
        (tpl tpl)
        ((error (:mcp.registry msg)) (Std.Defect.panic msg))))

    (test "valid accepts absolute RFC 3986 URIs across standard and custom schemes"
      (for (uri
        ["test://static-text"
         "test://template/42/data"
         "file:///tmp/readme.md"
         "file://localhost/tmp/readme.md"
         "file:/tmp/readme.md"
         "urn:isbn:0451450523"
         "urn:example:animal:ferret:nose"
         "custom+v1.0-beta://user:pw@host.example:8080/a%20b/c%2Fd?k=v&x=1#sec"
         "http://[2001:db8::1]:8443/items/caf%C3%A9"
         "data:text/plain;base64,SGVsbG8="
         "foo:bar"
         "foo:"])
        (#expect (ResourceUri.valid uri))))

    (test "valid rejects relative references, bad schemes, invalid chars, and broken escapes"
      (for (bad
        [""
         "relative/path"
         "/leading/slash"
         "//protocol-relative/path"
         "://missing-scheme"
         ":missing-scheme"
         "1bad://host/path"
         "bad_scheme://host/path"
         "test://host/has space"
         "test://host/{id}"
         "test://host/café"
         "test://host/bad%2"
         "test://host/bad%ZZ"
         "test://host/?q=%2"
         "test://host/#%GG"
         "test://bad%2g@host/"
         "test://a@b@host/"
         "test://host:abc/"
         "test://[::1/path"
         "test://host/a#b#c"])
        (#expect (Std.Bool.not (ResourceUri.valid bad)))))

    (test "compile and bind match simple single-segment and nested path variables with percent decoding"
      (let tpl (must_compile "test://template/{id}/data"))
      (#expect
        (== (ResourceUri.bind tpl "test://template/42/data")
            (Std.Option.Some (Std.Map (=> "id" "42")))))
      (#expect
        (== (ResourceUri.bind tpl "test://template/hello%20world/data")
            (Std.Option.Some (Std.Map (=> "id" "hello world")))))
      (#expect
        (== (ResourceUri.bind tpl "test://template/caf%C3%A9/data")
            (Std.Option.Some (Std.Map (=> "id" "café")))))
      (#expect
        (== (ResourceUri.bind tpl "test://template/%F0%9F%9A%80/data")
            (Std.Option.Some (Std.Map (=> "id" "🚀")))))
      (#expect
        (== (ResourceUri.bind tpl "test://template/a+b/data")
            (Std.Option.Some (Std.Map (=> "id" "a+b")))))
      (#expect
        (== (ResourceUri.bind tpl "test://template/100%25/data")
            (Std.Option.Some (Std.Map (=> "id" "100%")))))
      (#expect
        (== (ResourceUri.bind tpl "test://template/a%2Fb/data")
            (Std.Option.Some (Std.Map (=> "id" "a/b")))))

      (let nested (must_compile "test://template/{org}/{repo}/files/{item_id}"))
      (#expect
        (== (ResourceUri.bind nested "test://template/acme/mcp%20sdk/files/doc.md")
            (Std.Option.Some
              (Std.Map
                (=> "org" "acme")
                (=> "repo" "mcp sdk")
                (=> "item_id" "doc.md")))))

      (let file_tpl (must_compile "file:///workspace/{project}/{name}"))
      (#expect
        (== (ResourceUri.bind file_tpl "file:///workspace/ship/README.md")
            (Std.Option.Some
              (Std.Map
                (=> "project" "ship")
                (=> "name" "README.md")))))
      (#expect (== (ResourceUri.bind file_tpl "file:/workspace/ship/README.md") Std.Option.None))
      (#expect (== (ResourceUri.bind file_tpl "file://localhost/workspace/ship/README.md") Std.Option.None)))

    (test "bind supports custom schemes, rootless paths, IPv6 authorities, dotted varnames, and literal templates"
      (let rootless (must_compile "custom:items/{id}/data"))
      (#expect
        (== (ResourceUri.bind rootless "custom:items/abc/data")
            (Std.Option.Some (Std.Map (=> "id" "abc")))))
      (#expect (== (ResourceUri.bind rootless "custom:/items/abc/data") Std.Option.None))

      (let single_rootless (must_compile "custom:{id}"))
      (#expect
        (== (ResourceUri.bind single_rootless "custom:hello%20there")
            (Std.Option.Some (Std.Map (=> "id" "hello there")))))
      (#expect (== (ResourceUri.bind single_rootless "custom:") Std.Option.None))
      (#expect (== (ResourceUri.bind single_rootless "custom:a/b") Std.Option.None))

      (let trailing (must_compile "test://template/{id}/"))
      (#expect
        (== (ResourceUri.bind trailing "test://template/7/")
            (Std.Option.Some (Std.Map (=> "id" "7")))))
      (#expect (== (ResourceUri.bind trailing "test://template/7") Std.Option.None))
      (#expect (== (ResourceUri.bind trailing "test://template//") Std.Option.None))

      (let dotted (must_compile "custom+v1://[2001:db8::1]:8080/{user.id}/{a%20b}?v=1#top"))
      (#expect
        (== (ResourceUri.bind dotted "custom+v1://[2001:db8::1]:8080/alice/item?v=1#top")
            (Std.Option.Some (Std.Map (=> "user.id" "alice") (=> "a%20b" "item")))))
      (#expect (== (ResourceUri.bind dotted "custom+v1://[2001:db8::1]:8080/alice/item?v=2#top") Std.Option.None))
      (#expect (== (ResourceUri.bind dotted "custom+v1://[2001:db8::1]:8080/alice/item?v=1") Std.Option.None))

      (let literal (must_compile "test://static/only"))
      (#expect (== (ResourceUri.bind literal "test://static/only") (Std.Option.Some (Std.Map.empty))))
      (#expect (== (ResourceUri.bind literal "test://static/other") Std.Option.None)))

    (test "bind prevents slash crossing, empty segments, component mismatches, and invalid URIs or UTF-8"
      (let tpl (must_compile "test://template/{id}/data"))
      (for (non_match
        ["test://template/a/b/data"
         "test://template//data"
         "test://template/42"
         "test://template/42/data/extra"
         "test://template/42/other"
         "other://template/42/data"
         "TEST://template/42/data"
         "test://other/42/data"
         "test://template:80/42/data"
         "test://user@template/42/data"
         "test://template/42/data?k=v"
         "test://template/42/data#frag"
         "test://template/%FF/data"
         "test://template/%C3%28/data"
         "test://template/bad%2/data"
         "test://template/has space/data"
         "/template/42/data"
         ""])
        (#expect (== (ResourceUri.bind tpl non_match) Std.Option.None)))

      (let end_var (must_compile "test://template/{id}"))
      (#expect (== (ResourceUri.bind end_var "test://template/") Std.Option.None))
      (#expect (== (ResourceUri.bind end_var "test://template") Std.Option.None))
      (#expect (== (ResourceUri.bind end_var "test://template/a/b") Std.Option.None)))

    (test "compile rejects malformed and unsupported URI templates explicitly"
      (for (bad
        [""
         "template/{id}"
         "/template/{id}"
         "//host/{id}"
         "1bad://host/{id}"
         "bad_scheme://host/{id}"
         "{scheme}://host/data"
         "test://{host}/data"
         "test://user:{pass}@host/data"
         "test://host:{port}/data"
         "test://template/{id}?k={val}"
         "test://template/{id}#{frag}"
         "test://template/{}/data"
         "test://template/{id/data"
         "test://template/id}/data"
         "test://template/{{id}}/data"
         "test://template/{id}}/data"
         "test://template/{+path}"
         "test://template/{#frag}"
         "test://template/{.ext}"
         "test://template/{/id}"
         "test://template/{;id}"
         "test://template/{?id}"
         "test://template/{&id}"
         "test://template/{=id}"
         "test://template/{,id}"
         "test://template/{!id}"
         "test://template/{@id}"
         "test://template/{|id}"
         "test://template/items{?page}"
         "test://template/{a,b}"
         "test://template/{id*}"
         "test://template/{id:3}"
         "test://template/{a-b}"
         "test://template/{a b}"
         "test://template/{.id}"
         "test://template/{id.}"
         "test://template/{a..b}"
         "test://template/{%2}"
         "test://template/{%ZZ}"
         "test://template/{a/b}"
         "test://template/{café}"
         "test://template/prefix-{id}/data"
         "test://template/{id}.json"
         "test://template/{a}{b}"
         "urn:example:{id}"
         "test://template/{id}/{id}"
         "test://template/{id}/mid/{id}"
         "test://template/has space/{id}"
         "test://template/bad%ZZ/{id}"
         "test://template/bad%2/{id}"
         "test://bad host/{id}"
         "test://template/café/{id}"
         "test://template/{id}?k=%ZZ"])
        (#expect (compile_rejected bad))))

    (fn hex_digit ((n Int) (upper Bool)) (returns String) (effects) (errors)
      (match n
        (0 "0") (1 "1") (2 "2") (3 "3") (4 "4")
        (5 "5") (6 "6") (7 "7") (8 "8") (9 "9")
        (10 (if upper "A" "a")) (11 (if upper "B" "b")) (12 (if upper "C" "c"))
        (13 (if upper "D" "d")) (14 (if upper "E" "e")) (_ (if upper "F" "f"))))

    (fn is_unreserved ((b Int)) (returns Bool) (effects) (errors)
      (|| (&& (>= b 65) (<= b 90))
        (|| (&& (>= b 97) (<= b 122))
          (|| (&& (>= b 48) (<= b 57))
            (matches b (or 45 46 95 126))))))

    (fn percent_encode ((raw String) (upper Bool)) (returns (at (global) String)) (effects) (errors)
      (do
        (let bytes (Std.String.to_bytes raw))
        (let n (Std.Bytes.len bytes))
        (let out (Std.String.Buf.new (~capacity (* n 3))))
        (let (mut i) 0)
        (while (< i n)
          (let b (Std.Byte.to_int (Std.Bytes.at bytes i)))
          (if (is_unreserved b)
            (Std.String.Buf.push_str out
              (match (Std.Bytes.to_utf8 (Std.Bytes.from_array [(Std.Byte.from_int b)]))
                ((Std.Option.Some ch) ch)
                (Std.Option.None (Std.Defect.panic "Expected ASCII unreserved byte"))))
            (do
              (Std.String.Buf.push_str out "%")
              (Std.String.Buf.push_str out (hex_digit (/ b 16) upper))
              (Std.String.Buf.push_str out (hex_digit (Std.Int.remainder b 16) upper))))
          (set i (+ i 1)))
        (Std.String.Buf.take out)))

    (test "URI template round-trip preserves reserved characters, percent literals, and Unicode across case"
      (let values [
        "%"
        "/"
        "+"
        "?"
        "#"
        " "
        "hello world"
        "a/b/c"
        "100% + 50%?"
        "#frag?q=1&k=v"
        "a\tb\nc\rd"
        "x:y@z[1]=2;3,4!$'()*&"
        "%20"
        "%2F"
        "a%252Fb"
        "café"
        "日本語"
        "🚀🎉"
        "Ελληνικά"
        "mixed/🚀?100%#ok+space "
        "alpha_1-2.3~Z"
      ])
      (let single (must_compile "test://docs/{id}/raw"))
      (let multi (must_compile "https://api.example.com:8443/v1/{org.id}/{repo}/files/{name}?v=1#top"))
      (let rootless (must_compile "custom:{kind}/{item}"))
      (for (upper [true false])
        (for (v values)
          (let enc (percent_encode v upper))
          (let u1 (interpolate "test://docs/" (hole enc) "/raw"))
          (#expect (ResourceUri.valid u1))
          (#expect (== (ResourceUri.bind single u1) (Std.Option.Some (Std.Map (=> "id" (Std.Clone.clone v)))))))
        (let count (Std.Array.len values))
        (let (mut i) 0)
        (while (< i count)
          (let v1 (Std.Array.at values i))
          (let v2 (Std.Array.at values (Std.Int.remainder (+ i 7) count)))
          (let v3 (Std.Array.at values (Std.Int.remainder (+ i 13) count)))
          (let u2 (interpolate "https://api.example.com:8443/v1/"
            (hole (percent_encode v1 upper)) "/"
            (hole (percent_encode v2 upper)) "/files/"
            (hole (percent_encode v3 upper)) "?v=1#top"))
          (#expect (ResourceUri.valid u2))
          (#expect (== (ResourceUri.bind multi u2)
            (Std.Option.Some (Std.Map
              (=> "org.id" (Std.Clone.clone v1))
              (=> "repo" (Std.Clone.clone v2))
              (=> "name" (Std.Clone.clone v3))))))
          (let u3 (interpolate "custom:" (hole (percent_encode v1 upper)) "/" (hole (percent_encode v2 upper))))
          (#expect (ResourceUri.valid u3))
          (#expect (== (ResourceUri.bind rootless u3)
            (Std.Option.Some (Std.Map
              (=> "kind" (Std.Clone.clone v1))
              (=> "item" (Std.Clone.clone v2))))))
          (set i (+ i 1)))))))
