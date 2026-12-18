(add
  (module ServerTests
    (fn who ((ctx String)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult.text ctx))

    (fn identity_tool () (returns (at (global) (Mcp.Tool String))) (effects) (errors)
      (Mcp.tool_no_args (~name "who") (~description "Return the caller") (~handle who)))

    (test "registry rejects duplicates before advertising tools"
      (let tool (identity_tool))
      (#expect
        (match (server (~name "test") (~version "1") (~tools [tool tool]))
          ((error (:mcp.registry _)) true)
          (_ false))))

    (test "block tools share the registry namespace and validate content before startup"
      (let item (BlockTools.Tool .name "card" .description "Show card" .content [(Prompts.text_content "Hi")]))
      (for (bad [(with item .name "who") (with item .name "") (with item .content [Std.Wire.Value.Null])])
        (#expect
          (match (server (~name "test") (~version "1") (~tools [(identity_tool)]) (~blocks [bad]))
            ((error (:mcp.registry _)) true)
            (_ false))))
      (let registry (server (~name "test") (~version "1") (~tools [(identity_tool)]) (~blocks [item]) (~page_size 1)))
      (let req (Protocol.Request .method "tools/call" .id (Std.Wire.Value.Number "1")
        .params (Std.Json.parse "{\"name\":\"card\"}")))
      (let result (Std.Option.with_default (Std.Wire.Value.get (dispatch registry req "who") "result") (~default Std.Wire.Value.Null)))
      (#expect (== (.content (ClientResult.call result)) (.content item)))
      (let extra (with req .params (Std.Json.parse "{\"name\":\"card\",\"arguments\":{\"x\":1}}")))
      (let bad (Std.Option.with_default (Std.Wire.Value.get (dispatch registry extra "who") "result") (~default Std.Wire.Value.Null)))
      (#expect (.is_error (ClientResult.call bad)))
      (let stale (with req .params (Std.Json.parse "{\"name\":\"card\",\"requestState\":\"stale\"}")))
      (let stale_err (Std.Option.with_default (Std.Wire.Value.get (dispatch registry stale "who") "error")
        (~default Std.Wire.Value.Null)))
      (#expect (== (Std.Wire.Value.get stale_err "code") (Std.Option.Some (Std.Wire.Value.Number "-32602")))))

    (test "registration requires an object input schema"
      (let tool
        (Mcp.tool (~name "echo") (~description "Scalar")
          (~handle (fn ((value String) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
            (Mcp.ToolResult.text value)))))
      (#expect
        (match (server (~name "test") (~version "1") (~tools [tool]))
          ((error (:mcp.registry _)) true)
          (_ false))))

    (test "a tool with omitted arguments receives the context for this call only"
      (let registry (server (~name "test") (~version "1") (~tools [(identity_tool)])))
      (let request
        (Protocol.Request
          .id (Std.Wire.Value.String "first")
          .method "tools/call"
          .params (Std.Json.parse "{\"name\":\"who\"}")))
      (let first (dispatch registry request "alice"))
      (#expect
        (== first (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"id\":\"first\",\"result\":{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/serverInfo\":{\"name\":\"test\",\"version\":\"1\"}},\"content\":[{\"type\":\"text\",\"text\":\"alice\"}],\"isError\":false}}")))
      (#expect (!= first (dispatch registry request "bob"))))

    (type CallCount (meta (derive None)) (record (.calls (mut Int) (= 0))))

    (test "invalid tool input is recoverable and never reaches the handler"
      (let counter (CallCount))
      (let counted
        (Mcp.tool_no_args (~name "counted") (~description "Count calls")
          (~handle (fn ((c CallCount)) (returns (at (global) Mcp.ToolResult))
            (do
              (set (.calls c) (+ (.calls c) 1))
              (Mcp.ToolResult.text "called"))))))
      (let result
        (invoke [counted] (Std.Json.parse "{\"name\":\"counted\",\"arguments\":{\"extra\":42}}") counter))
      (#expect (.is_error result))
      (#expect (== (.calls counter) 0))
      (let registry (server (~name "test") (~version "1") (~tools [counted])))
      (let bad_req (Protocol.Request .id (Std.Wire.Value.Number "1") .method "tools/call"
        .params (Std.Json.parse "{\"name\":\"counted\",\"arguments\":{\"extra\":42}}")))
      (let bad_reply (dispatch registry bad_req counter))
      (let bad_res (Std.Option.with_default (Std.Wire.Value.get bad_reply "result") (~default Std.Wire.Value.Null)))
      (#expect (.is_error (ClientResult.call bad_res)))
      (#expect (== (.calls counter) 0))
      (let ok_result (invoke [counted] (Std.Json.parse "{\"name\":\"counted\"}") counter))
      (#expect (Std.Bool.not (.is_error ok_result)))
      (#expect (== (.calls counter) 1)))

    (fn mixed_large_registry () (returns (at (global) (Server String)))
      (do
        (let plains (type (Std.Array.Buf (Mcp.Tool String))) (Std.Array.Buf.new (~capacity 60)))
        (let (mut i) 0)
        (while (< i 60)
          (let label (++ "plain-" (Std.Int.to_string i)))
          (Std.Array.Buf.push plains
            (Mcp.tool_no_args (~name label) (~description (++ "Plain tool " label))
              (~handle (fn ((ctx String)) (returns (at (global) Mcp.ToolResult))
                (Mcp.ToolResult.text (++ (++ ctx ":") label))))))
          (set i (+ i 1)))
        (let riches (type (Std.Array.Buf (Tools.Tool String))) (Std.Array.Buf.new (~capacity 15)))
        (set i 0)
        (while (< i 15)
          (let label (++ "rich-" (Std.Int.to_string i)))
          (Std.Array.Buf.push riches
            (Tools.define (~name label) (~description (++ "Rich tool " label))
              (~handle (fn ((_args Mcp.NoArgs) (ctx String)) (returns (at (global) Tools.Result))
                (Tools.Result .content [(Prompts.text_content (++ (++ ctx ":") label))])))))
          (set i (+ i 1)))
        (let blocks (type (Std.Array.Buf BlockTools.Tool)) (Std.Array.Buf.new (~capacity 15)))
        (set i 0)
        (while (< i 15)
          (let label (++ "block-" (Std.Int.to_string i)))
          (Std.Array.Buf.push blocks
            (BlockTools.Tool .name label .description (++ "Block tool " label)
              .content [(Prompts.text_content (++ "blk:" label))]))
          (set i (+ i 1)))
        (server (~name "large") (~version "1.0") (~page_size 25)
          (~tools (Std.Array.Buf.take plains))
          (~rich_tools (Std.Array.Buf.take riches))
          (~blocks (Std.Array.Buf.take blocks)))))

    (test "90-tool mixed registry indexes tools in O(1), paginates in registration order, and guards malformed cursors"
      (let small (server (~name "small") (~version "1") (~tools [(identity_tool)])))
      (#expect (Std.HashMap.is_empty (.tool_index small)))
      (let registry (mixed_large_registry))
      (#expect (== (Std.HashMap.len (.tool_index registry)) 90))
      (for (pair [(tuple "plain-0" "ctx:plain-0")
                  (tuple "plain-30" "ctx:plain-30")
                  (tuple "plain-59" "ctx:plain-59")
                  (tuple "rich-0" "ctx:rich-0")
                  (tuple "rich-7" "ctx:rich-7")
                  (tuple "rich-14" "ctx:rich-14")
                  (tuple "block-0" "blk:block-0")
                  (tuple "block-7" "blk:block-7")
                  (tuple "block-14" "blk:block-14")])
        (let (tuple name expected) pair)
        (let req (Protocol.Request .id (Std.Wire.Value.Number "1") .method "tools/call"
          .params (Std.Wire.Value.Object (Std.Map (=> "name" (Std.Wire.Value.String name))))))
        (let reply (dispatch registry req "ctx"))
        (let res (Std.Option.with_default (Std.Wire.Value.get reply "result") (~default Std.Wire.Value.Null)))
        (let call (ClientResult.call res))
        (#expect (Std.Bool.not (.is_error call)))
        (#expect (== (.content call) [(Prompts.text_content expected)])))
      (let missing_req (Protocol.Request .id (Std.Wire.Value.Number "2") .method "tools/call"
        .params (Std.Json.parse "{\"name\":\"does-not-exist\"}")))
      (let missing_err (Std.Option.with_default (Std.Wire.Value.get (dispatch registry missing_req "ctx") "error")
        (~default Std.Wire.Value.Null)))
      (#expect (== (Std.Wire.Value.get missing_err "code") (Std.Option.Some (Std.Wire.Value.Number "-32602"))))
      (let expected_names (type (Std.Array.Buf String)) (Std.Array.Buf.new (~capacity 90)))
      (let (mut i) 0)
      (while (< i 60) (Std.Array.Buf.push expected_names (++ "plain-" (Std.Int.to_string i))) (set i (+ i 1)))
      (set i 0)
      (while (< i 15) (Std.Array.Buf.push expected_names (++ "rich-" (Std.Int.to_string i))) (set i (+ i 1)))
      (set i 0)
      (while (< i 15) (Std.Array.Buf.push expected_names (++ "block-" (Std.Int.to_string i))) (set i (+ i 1)))
      (let all_expected (Std.Array.Buf.take expected_names))
      (let collected (type (Std.Array.Buf String)) (Std.Array.Buf.new (~capacity 90)))
      (let (mut cursor) (type (Std.Option String)) Std.Option.None)
      (let (mut page_num) 0)
      (while true
        (let params (match cursor
          (Std.Option.None (Std.Wire.Value.Object (Std.Map.empty)))
          ((Std.Option.Some token) (Std.Wire.Value.Object (Std.Map (=> "cursor" (Std.Wire.Value.String token)))))))
        (let req (Protocol.Request .id (Std.Wire.Value.Number (Std.Int.to_string page_num))
          .method "tools/list" .params params))
        (let out_reply (dispatch_output registry req "ctx"))
        (#expect (match out_reply
          ((Output.CachedCatalog _ _) (== page_num 0))
          ((Output.Catalog _) (> page_num 0))
          (_ false)))
        (let buf (output_buffer out_reply))
        (write_output registry buf out_reply)
        (let wire (Std.Json.parse (Std.String.Buf.take buf)))
        (#expect (== wire (output_value out_reply)))
        (let page (ClientResult.page (Std.Option.with_default (Std.Wire.Value.get wire "result")
          (~default Std.Wire.Value.Null))))
        (for (def (.tools page)) (Std.Array.Buf.push collected (.name def)))
        (set page_num (+ page_num 1))
        (match (.next_cursor page)
          ((Std.Option.Some next) (set cursor (Std.Option.Some next)))
          (Std.Option.None break)))
      (#expect (== page_num 4))
      (#expect (== (Std.Array.Buf.take collected) all_expected))
      (for (bad_params [Std.Wire.Value.Null (Std.Json.parse "{\"cursor\":null}") (Std.Json.parse "{\"cursor\":\"bad\"}")])
        (let req (Protocol.Request .id (Std.Wire.Value.Number "9") .method "tools/list" .params bad_params))
        (let err (Std.Option.with_default (Std.Wire.Value.get (dispatch registry req "ctx") "error")
          (~default Std.Wire.Value.Null)))
        (#expect (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32602"))))))

    (test "indexed tool dispatch and page-1 cache fall back cleanly after block mutations"
      (let registry (mixed_large_registry))
      (let trimmed (with registry .blocks
        (Std.Array.slice (.blocks registry) (~from 0) (~to (- (Std.Array.len (.blocks registry)) 1)))))
      (let call_removed (Protocol.Request .id (Std.Wire.Value.Number "1") .method "tools/call"
        .params (Std.Json.parse "{\"name\":\"block-14\"}")))
      (let removed_err (Std.Option.with_default (Std.Wire.Value.get (dispatch trimmed call_removed "ctx") "error")
        (~default Std.Wire.Value.Null)))
      (#expect (== (Std.Wire.Value.get removed_err "code") (Std.Option.Some (Std.Wire.Value.Number "-32602"))))
      (let call_kept (Protocol.Request .id (Std.Wire.Value.Number "2") .method "tools/call"
        .params (Std.Json.parse "{\"name\":\"block-0\"}")))
      (let kept_res (Std.Option.with_default (Std.Wire.Value.get (dispatch trimmed call_kept "ctx") "result")
        (~default Std.Wire.Value.Null)))
      (#expect (== (.content (ClientResult.call kept_res)) [(Prompts.text_content "blk:block-0")]))
      (let list_req (Protocol.Request .id (Std.Wire.Value.Number "3") .method "tools/list"
        .params (Std.Wire.Value.Object (Std.Map.empty))))
      (let trimmed_page_reply (dispatch_output trimmed list_req "ctx"))
      (#expect (match trimmed_page_reply ((Output.Catalog _) true) (_ false)))
      (let replaced_blocks (Std.Array.put (.blocks registry) (~at 0)
        (~item (BlockTools.Tool .name "brand-new" .description "Replaced" .content [(Prompts.text_content "new")]))))
      (let replaced (with registry .blocks replaced_blocks))
      (let call_old (Protocol.Request .id (Std.Wire.Value.Number "4") .method "tools/call"
        .params (Std.Json.parse "{\"name\":\"block-0\"}")))
      (let old_err (Std.Option.with_default (Std.Wire.Value.get (dispatch replaced call_old "ctx") "error")
        (~default Std.Wire.Value.Null)))
      (#expect (== (Std.Wire.Value.get old_err "code") (Std.Option.Some (Std.Wire.Value.Number "-32602"))))
      (let call_new (Protocol.Request .id (Std.Wire.Value.Number "5") .method "tools/call"
        .params (Std.Json.parse "{\"name\":\"brand-new\"}")))
      (let new_res (Std.Option.with_default (Std.Wire.Value.get (dispatch replaced call_new "ctx") "result")
        (~default Std.Wire.Value.Null)))
      (#expect (== (.content (ClientResult.call new_res)) [(Prompts.text_content "new")])))))
