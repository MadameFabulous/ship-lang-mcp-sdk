(add
  (module PaginationTests
    (type Item
      (record
        (.id Int)
        (.label String)))

    (module (behavior derived (Std.Clone Item)))

    (fn empty_params () (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map.empty)))

    (fn cursor_params ((cursor String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map (=> "cursor" (Std.Wire.Value.String (Std.Clone.clone cursor))))))

    (fn b64 ((text String)) (returns (at (global) String)) (effects) (errors)
      (Std.Wire.Base64.encode (Std.String.to_bytes text)))

    (fn must_window ((method String) (params Std.Wire.Value) (count Int) (page_size Int))
      (returns (at (global) Pagination.Window)) (effects) (errors)
      (match (Pagination.window method params count page_size)
        (win win)
        ((error (:mcp.params msg)) (Std.Defect.panic msg))))

    (fn rejected ((method String) (params Std.Wire.Value) (count Int) (page_size Int))
      (returns Bool) (effects) (errors)
      (match (Pagination.window method params count page_size)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn expect_cursor ((win Pagination.Window)) (returns (at (global) String)) (effects) (errors)
      (match (.next_cursor win)
        ((Std.Option.Some c) (Std.Clone.clone c))
        (Std.Option.None (Std.Defect.panic "Expected next_cursor to be Some"))))

    (test "empty collection returns empty window without next_cursor and rejects any cursor"
      (let max_int 9223372036854775807)
      (for (page_size [1 5 max_int])
        (let win (must_window "tools/list" (empty_params) 0 page_size))
        (#expect (== (.start win) 0))
        (#expect (== (.end win) 0))
        (#expect (== (.next_cursor win) Std.Option.None))
        (let empty_strings (type (Std.Array String)) (Std.Array.empty))
        (#expect (== (Pagination.page empty_strings win) empty_strings)))
      (let from_nonempty (expect_cursor (must_window "tools/list" (empty_params) 5 2)))
      (for (tok ["" "opaque" from_nonempty (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":0,\"p\":2,\"c\":0}")])
        (#expect (rejected "tools/list" (cursor_params tok) 0 2))))

    (test "single page when page_size equals or exceeds count emits no next_cursor"
      (let items ["a" "b" "c"])
      (let max_int 9223372036854775807)
      (for (page_size [3 4 100 max_int])
        (let win (must_window "resources/list" (empty_params) 3 page_size))
        (#expect (== (.start win) 0))
        (#expect (== (.end win) 3))
        (#expect (== (.next_cursor win) Std.Option.None))
        (#expect (== (Pagination.page items win) items))))

    (test "multi-page traversal covers partial final page, exact multiples, and page_size 1"
      (let items ["a" "b" "c" "d" "e"])
      (let with_meta
        (Std.Wire.Value.Object
          (Std.Map
            (=> "_meta" (Std.Wire.Value.Object (Std.Map (=> "progressToken" (Std.Wire.Value.Number "7"))))))))
      (let w1 (must_window "tools/list" with_meta 5 2))
      (#expect (== (.start w1) 0))
      (#expect (== (.end w1) 2))
      (let c1 (expect_cursor w1))
      (#expect (== (Pagination.page items w1) ["a" "b"]))

      (let w2 (must_window "tools/list" (cursor_params c1) 5 2))
      (#expect (== (.start w2) 2))
      (#expect (== (.end w2) 4))
      (let c2 (expect_cursor w2))
      (#expect (!= c1 c2))
      (#expect (== (Pagination.page items w2) ["c" "d"]))

      (let w3 (must_window "tools/list" (cursor_params c2) 5 2))
      (#expect (== (.start w3) 4))
      (#expect (== (.end w3) 5))
      (#expect (== (.next_cursor w3) Std.Option.None))
      (#expect (== (Pagination.page items w3) ["e"]))

      ; Exact multiple produces no trailing empty page.
      (let four ["a" "b" "c" "d"])
      (let e1 (must_window "prompts/list" (empty_params) 4 2))
      (#expect (== (Pagination.page four e1) ["a" "b"]))
      (let e2 (must_window "prompts/list" (cursor_params (expect_cursor e1)) 4 2))
      (#expect (== (.start e2) 2))
      (#expect (== (.end e2) 4))
      (#expect (== (.next_cursor e2) Std.Option.None))
      (#expect (== (Pagination.page four e2) ["c" "d"]))

      ; page_size = 1 walks element by element.
      (let three [10 20 30])
      (let s1 (must_window "resources/templates/list" (empty_params) 3 1))
      (#expect (== (Pagination.page three s1) [10]))
      (let s2 (must_window "resources/templates/list" (cursor_params (expect_cursor s1)) 3 1))
      (#expect (== (Pagination.page three s2) [20]))
      (let s3 (must_window "resources/templates/list" (cursor_params (expect_cursor s2)) 3 1))
      (#expect (== (.next_cursor s3) Std.Option.None))
      (#expect (== (Pagination.page three s3) [30])))

    (test "cursors are stable opaque base64 tokens and handle special method names"
      (let m "custom/\"list\"\\🚀:v1")
      (let w1a (must_window m (empty_params) 5 2))
      (let w1b (must_window m (empty_params) 5 2))
      (let c1 (expect_cursor w1a))
      (#expect (== c1 (expect_cursor w1b)))
      (#expect (Std.Bool.not (Std.String.is_empty c1)))
      (#expect (Std.Option.is_some (Std.Wire.Base64.decode c1)))
      ; Reusing the same cursor deterministically yields the same window and next cursor.
      (let w2a (must_window m (cursor_params c1) 5 2))
      (let w2b (must_window m (cursor_params c1) 5 2))
      (#expect (== w2a w2b))
      (#expect (== (.start w2a) 2))
      (#expect (== (.end w2a) 4)))

    (test "non-object params and non-string or null cursor values are rejected"
      (for (bad_params
        [Std.Wire.Value.Null
         (Std.Wire.Value.Bool true)
         (Std.Wire.Value.Number "1")
         (Std.Wire.Value.String "cursor")
         (Std.Wire.Value.Array (Std.Array.empty))])
        (#expect (rejected "tools/list" bad_params 5 2)))
      (for (bad_cursor
        [Std.Wire.Value.Null
         (Std.Wire.Value.Bool false)
         (Std.Wire.Value.Bool true)
         (Std.Wire.Value.Number "0")
         (Std.Wire.Value.Number "2")
         (Std.Wire.Value.Array (Std.Array.empty))
         (Std.Wire.Value.Object (Std.Map.empty))])
        (let params (Std.Wire.Value.Object (Std.Map (=> "cursor" (Std.Clone.clone bad_cursor)))))
        (#expect (rejected "tools/list" params 5 2))))

    (test "malformed base64, invalid UTF-8, broken JSON, wrong types, and bad versions are rejected"
      (let bad_utf8_buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push_byte bad_utf8_buf (Std.Byte.from_int 255))
      (Std.Bytes.Buf.push_byte bad_utf8_buf (Std.Byte.from_int 254))
      (let bad_utf8 (Std.Wire.Base64.encode (Std.Bytes.Buf.take bad_utf8_buf)))
      (for (tok
        [""
         "opaque"
         "not!base64!!"
         "abc"
         "Zg="
         "Zh=="
         "Zm9v\n"
         "Zm9 "
         bad_utf8
         (b64 "")
         (b64 "{bad")
         (b64 "null")
         (b64 "[]")
         (b64 "123")
         (b64 "\"str\"")
         (b64 "{}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":2,\"p\":2,\"c\":5}x")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":2,\"p\":2}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":2,\"p\":2,\"c\":5,\"extra\":1}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":2,\"o\":2,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":\"2\",\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":2.0,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":9223372036854775808,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":-9223372036854775809,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":-9223372036854775808,\"p\":2,\"c\":5}")
         (b64 "{\"v\":0,\"m\":\"tools/list\",\"o\":2,\"p\":2,\"c\":5}")
         (b64 "{\"v\":2,\"m\":\"tools/list\",\"o\":2,\"p\":2,\"c\":5}")])
        (#expect (rejected "tools/list" (cursor_params tok) 5 2))))

    (test "noncanonical JSON and base64 encodings are rejected"
      (let valid (expect_cursor (must_window "tools/list" (empty_params) 5 2)))
      ; Verify valid cursor itself succeeds before testing noncanonical mutations.
      (#expect (== (.start (must_window "tools/list" (cursor_params valid) 5 2)) 2))
      (let padded (expect_cursor (must_window "tools/list" (empty_params) 10 2)))
      (let unpadded
        (Std.Wire.Base64.encode_url
          (match (Std.Wire.Base64.decode padded)
            ((Std.Option.Some bs) bs)
            (Std.Option.None (Std.Defect.panic "Expected valid base64")))))
      (#expect (!= unpadded padded))
      (#expect (rejected "tools/list" (cursor_params unpadded) 10 2))
      ; URL-safe base64 alphabet substitutions ('+' -> '-', '/' -> '_') must be rejected.
      (let url_method "tools/list~??")
      (let std_tok (expect_cursor (must_window url_method (empty_params) 5 2)))
      (let url_tok
        (Std.String.replace
          (Std.String.replace std_tok (~from "+") (~to "-"))
          (~from "/")
          (~to "_")))
      (#expect (!= url_tok std_tok))
      (#expect (rejected url_method (cursor_params url_tok) 5 2))
      (for (tok
        [(b64 "{\"v\": 1, \"m\": \"tools/list\", \"o\": 2, \"p\": 2, \"c\": 5}")
         (b64 " {\"v\":1,\"m\":\"tools/list\",\"o\":2,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":2,\"p\":2,\"c\":5}\n")
         (b64 "{\"m\":\"tools/list\",\"v\":1,\"o\":2,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"\\u0074ools/list\",\"o\":2,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools\\/list\",\"o\":2,\"p\":2,\"c\":5}")
         (++ " " valid)
         (++ valid " ")
         (++ valid "\n")])
        (#expect (rejected "tools/list" (cursor_params tok) 5 2))))

    (test "wrong-method, incompatible page_size/count, out-of-range, and unaligned cursors are rejected"
      (let c1 (expect_cursor (must_window "tools/list" (empty_params) 5 2)))
      ; Wrong method.
      (for (other ["resources/list" "resources/templates/list" "prompts/list" "" "tools/list "])
        (#expect (rejected other (cursor_params c1) 5 2)))
      ; Incompatible page_size.
      (for (ps [1 3 4 5 10])
        (#expect (rejected "tools/list" (cursor_params c1) 5 ps)))
      ; Incompatible count.
      (for (cnt [0 1 2 4 6 10])
        (#expect (rejected "tools/list" (cursor_params c1) cnt 2)))
      ; Forged out-of-range and unaligned offsets matching method, page_size, and count.
      (for (forged
        [(b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":0,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":-2,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":5,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":6,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":1,\"p\":2,\"c\":5}")
         (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":3,\"p\":2,\"c\":5}")])
        (#expect (rejected "tools/list" (cursor_params forged) 5 2)))
      ; Forged cursor when page_size exceeds count.
      (#expect
        (rejected "tools/list"
          (cursor_params (b64 "{\"v\":1,\"m\":\"tools/list\",\"o\":2,\"p\":10,\"c\":5}"))
          5 10)))

    (test "invalid count or non-positive page_size returns :mcp.params"
      (#expect (rejected "tools/list" (empty_params) -1 2))
      (#expect (rejected "tools/list" (empty_params) 5 0))
      (#expect (rejected "tools/list" (empty_params) 5 -1))
      (#expect (rejected "tools/list" (empty_params) 0 0)))

    (test "large counts and page sizes near INT64_MAX do not overflow"
      (let max_int 9223372036854775807)
      (let w_all (must_window "tools/list" (empty_params) max_int max_int))
      (#expect (== (.start w_all) 0))
      (#expect (== (.end w_all) max_int))
      (#expect (== (.next_cursor w_all) Std.Option.None))

      (let almost_max 9223372036854775806)
      (let w_a1 (must_window "tools/list" (empty_params) max_int almost_max))
      (#expect (== (.start w_a1) 0))
      (#expect (== (.end w_a1) almost_max))
      (let w_a2 (must_window "tools/list" (cursor_params (expect_cursor w_a1)) max_int almost_max))
      (#expect (== (.start w_a2) almost_max))
      (#expect (== (.end w_a2) max_int))
      (#expect (== (.next_cursor w_a2) Std.Option.None))

      ; 2^62 + 2^62 would overflow signed 64-bit Int if added naively.
      (let half_plus_one 4611686018427387904)
      (let w_h1 (must_window "tools/list" (empty_params) max_int half_plus_one))
      (#expect (== (.start w_h1) 0))
      (#expect (== (.end w_h1) half_plus_one))
      (let w_h2 (must_window "tools/list" (cursor_params (expect_cursor w_h1)) max_int half_plus_one))
      (#expect (== (.start w_h2) half_plus_one))
      (#expect (== (.end w_h2) max_int))
      (#expect (== (.next_cursor w_h2) Std.Option.None)))

    (test "generic page works for custom Std.Clone records and clamps out-of-bounds windows safely"
      (let records
        [(Item .id 1 .label "one")
         (Item .id 2 .label "two")
         (Item .id 3 .label "three")])
      (let w1 (must_window "tools/list" (empty_params) 3 2))
      (#expect
        (== (Pagination.page records w1)
          [(Item .id 1 .label "one")
           (Item .id 2 .label "two")]))
      (let w2 (must_window "tools/list" (cursor_params (expect_cursor w1)) 3 2))
      (#expect (== (Pagination.page records w2) [(Item .id 3 .label "three")]))

      ; Defensive clamping on manually constructed windows, including extreme bounds.
      (let empty_items (type (Std.Array Item)) (Std.Array.empty))
      (#expect (== (Std.Clone.clone w1) w1))
      (#expect
        (== (Pagination.page records (Pagination.Window .start -9223372036854775807 .end 9223372036854775807 .next_cursor Std.Option.None))
          records))
      (#expect
        (== (Pagination.page records (Pagination.Window .start -5 .end 2 .next_cursor Std.Option.None))
          [(Item .id 1 .label "one") (Item .id 2 .label "two")]))
      (#expect
        (== (Pagination.page records (Pagination.Window .start 1 .end 99 .next_cursor Std.Option.None))
          [(Item .id 2 .label "two") (Item .id 3 .label "three")]))
      (#expect
        (== (Pagination.page records (Pagination.Window .start 3 .end 1 .next_cursor Std.Option.None))
          empty_items))
      (#expect
        (== (Pagination.page records (Pagination.Window .start 10 .end 20 .next_cursor Std.Option.None))
          empty_items)))

    (test "exhaustive partition invariant across count 0..20 and page_size 1..8"
      (let (mut count) 0)
      (while (<= count 20)
        (let input_buf (type (Std.Array.Buf Int)) (Std.Array.Buf.new (~capacity count)))
        (let (mut i) 0)
        (while (< i count)
          (Std.Array.Buf.push input_buf i)
          (set i (+ i 1)))
        (let items (Std.Array.Buf.take input_buf))
        (let (mut page_size) 1)
        (while (<= page_size 8)
          (let collected (type (Std.Array.Buf Int)) (Std.Array.Buf.new (~capacity count)))
          (let (mut cursor) (type (Std.Option String)) Std.Option.None)
          (let (mut prev_cursor) (type (Std.Option String)) Std.Option.None)
          (let (mut expected_offset) 0)
          (let (mut pages) 0)
          (while true
            (let params
              (match cursor
                (Std.Option.None (empty_params))
                ((Std.Option.Some tok) (cursor_params tok))))
            (let win (must_window "tools/list" params count page_size))
            (#expect (== (.start win) expected_offset))
            (#expect (<= (.start win) (.end win)))
            (#expect (<= (.end win) count))
            (if (== count 0)
              (do
                (#expect (== (.start win) 0))
                (#expect (== (.end win) 0))
                (#expect (== (.next_cursor win) Std.Option.None)))
              (do
                (#expect (> (.end win) (.start win)))
                (#expect (<= (- (.end win) (.start win)) page_size))
                (if (< (.end win) count)
                  (do
                    (#expect (== (- (.end win) (.start win)) page_size))
                    (#expect (Std.Option.is_some (.next_cursor win))))
                  (#expect (== (.next_cursor win) Std.Option.None)))))
            (let slice (Pagination.page items win))
            (#expect (== (Std.Array.len slice) (- (.end win) (.start win))))
            (for (elem slice) (Std.Array.Buf.push collected elem))
            (set expected_offset (.end win))
            (set pages (+ pages 1))
            (match (.next_cursor win)
              ((Std.Option.Some next)
                (do
                  (#expect (Std.Bool.not (Std.String.is_empty next)))
                  (#expect (!= (Std.Option.Some next) prev_cursor))
                  (set prev_cursor (Std.Option.Some (Std.Clone.clone next)))
                  (set cursor (Std.Option.Some next))))
              (Std.Option.None break)))
          (#expect (== expected_offset count))
          (#expect (== (Std.Array.Buf.take collected) items))
          (let expected_pages (if (== count 0) 1 (/ (+ count (- page_size 1)) page_size)))
          (#expect (== pages expected_pages))
          (set page_size (+ page_size 1)))
        (set count (+ count 1))))))
