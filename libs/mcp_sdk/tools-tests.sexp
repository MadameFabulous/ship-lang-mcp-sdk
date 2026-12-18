(mount JsonSchema)
(mount Mcp)

(add
  (module ToolsTests
    (type Input (meta (JsonSchema.Schema true)) (record (.name String)))

    (test "text_parts produces one text block for empty, Unicode and large inputs"
      (#expect (== (Tools.text_parts []) (Mcp.ToolResult.text "")))
      (#expect (== (Tools.text_parts ["" "λ" "" "🚀" "\n"]) (Mcp.ToolResult.text "λ🚀\n")))
      (let body (Std.String.repeat "0123456789abcdef" (~count 1024)))
      (#expect (== (Tools.text_parts ["[" body "]"]) (Mcp.ToolResult.text (++ (++ "[" body) "]")))))

    (fn render ((args Input) (ctx String)) (returns (at (global) Tools.Result)) (effects) (errors)
      (do
        (let text (++ ctx (.name args)))
        (Tools.Result
          .content [(Prompts.text_content text) (Prompts.image_content (~data "aGk=") (~mime_type "image/png"))]
          .structured_content (Std.Option.Some (Std.Wire.Value.String text)))))

    (fn card () (returns (at (global) (Tools.Tool String))) (effects) (errors)
      (Tools.define (~name "card") (~description "Render a card") (~title "Greeting")
        (~annotations (Tools.Annotations .read_only (Std.Option.Some true)))
        (~icons [(Tools.Icon .src "https://example.org/card.png" .theme (Std.Option.Some "dark"))])
        (~output_schema (Std.Wire.Value.Object (Std.Map (=> "type" (Std.Wire.Value.String "string")))))
        (~meta (Std.Map (=> "example.org/k" (Std.Wire.Value.Bool true))))
        (~handle render)))

    (fn result ((registry (Server String)) (method String) (params Std.Wire.Value))
      (returns (at (global) Std.Wire.Value))
      (do
        (let req (Protocol.Request .id (Std.Wire.Value.String "a\n\"b") .method method .params params))
        (let wire (dispatch registry req "Hi "))
        (let out (Std.String.Buf.new))
        (write_output registry out (dispatch_output registry req "Hi "))
        (let encoded (Std.String.Buf.take out))
        (if (!= (Std.Json.parse encoded) wire) (Std.Defect.panic "JSON and wire outputs differ"))
        (Std.Option.with_default (Std.Wire.Value.get wire "result") (~default Std.Wire.Value.Null))))

    (fn sample ((input Input) (_ctx String)) (returns (at (global) Mcp.ToolResult))
      (if (== (.name input) "empty")
        (Mcp.ToolResult .content [])
        (Mcp.ToolResult
          .content [(Mcp.Content.Text .text (Std.Clone.clone (.name input)))
            (Mcp.Content.Text .text "\"\\\n\r\tλ🚀")]
          .structured_content (Std.Option.Some (Std.Wire.Value.Object
            (Std.Map (=> "\"key" (Std.Wire.Value.String (Std.Clone.clone (.name input))))))))))

    (test "transport encoding preserves dynamic text, structured results, errors and registry identity"
      (let plain (Mcp.tool (~name "plain") (~description "Plain") (~handle sample)))
      (let registry (server (~name "server\"\n") (~version "λ") (~description "line\n2") (~tools [plain])))
      (for (raw ["{\"name\":\"plain\",\"arguments\":{\"name\":\"empty\"}}"
                 "{\"name\":\"plain\",\"arguments\":{\"name\":\"a\\n\\\"\\\\\\u0000x\"}}"
                 "{\"name\":\"plain\",\"arguments\":{\"name\":42}}"
                 "{\"name\":\"other\"}"])
        (let params (Std.Json.parse raw))
        (for (id [(Std.Wire.Value.Number "-123") (Std.Wire.Value.String "123") (Std.Wire.Value.String "x\n\"")])
          (let req (Protocol.Request .id id .method "tools/call" .params params))
          (let reply (dispatch_output registry req ""))
          (let out (Std.String.Buf.new))
          (write_output registry out reply)
          (let encoded (Std.String.Buf.take out))
          (#expect (== (Std.Json.parse encoded) (output_value reply)))
          (let other (with registry .info (Metadata.Implementation .name "other" .version "1")))
          (let other_reply (dispatch_output other req ""))
          (let buf (Std.String.Buf.new))
          (write_output other buf other_reply)
          (#expect (== (Std.Json.parse (Std.String.Buf.take buf)) (output_value other_reply)))
          (#expect (== (Std.Array.len (Std.String.split encoded (~on "\n"))) 1)))))

    (test "mixed tool pages preserve July metadata, dynamic content and typed decoding"
      (let regular (Mcp.tool_no_args (~name "plain") (~description "Plain text")
        (~handle (fn ((ctx String)) (Mcp.ToolResult.text ctx)))))
      (let block (BlockTools.Tool .name "fixed" .description "Fixed" .content [(Prompts.text_content "hi")]))
      (let registry (server (~name "cards") (~version "1") (~instructions "Use card")
        (~cache (CachePolicy .ttl_ms 1000)) (~page_size 2) (~tools [regular]) (~rich_tools [(card)]) (~blocks [block])))
      (let empty (Std.Json.parse "{}"))
      (let discovery (result registry "server/discover" empty))
      (#expect (== (Std.Wire.Value.get discovery "instructions") (Std.Option.Some (Std.Wire.Value.String "Use card"))))
      (let page (ClientResult.page (result registry "tools/list" empty)))
      (#expect (== (.ttl_ms (.cache (ClientResult.discovery discovery))) 1000))
      (#expect (== (.cache page) (ClientResult.Cache .scope "private" .ttl_ms 1000)))
      (#expect (== (.name (Std.Array.at (.tools page) 0)) "plain"))
      (#expect (== (.name (Std.Array.at (.tools page) 1)) "card"))
      (#expect (== (.output_schema (Std.Array.at (.tools page) 1))
        (Std.Option.Some (Std.Json.parse "{\"type\":\"string\"}"))))
      (let defs (ClientResult.field (.raw page) "tools" .a (Std.Array Std.Wire.Value)))
      (let def (Std.Array.at defs 1))
      (#expect (== (Std.Wire.Value.get def "title") (Std.Option.Some (Std.Wire.Value.String "Greeting"))))
      (#expect (== (Std.Wire.Value.get def "annotations") (Std.Option.Some (Std.Json.parse "{\"readOnlyHint\":true}"))))
      (#expect (== (Std.Wire.Value.get def "_meta") (Std.Option.Some (Std.Json.parse "{\"example.org/k\":true}"))))
      (#expect (== (Std.Wire.Value.get def "icons")
        (Std.Option.Some (Std.Json.parse "[{\"src\":\"https://example.org/card.png\",\"theme\":\"dark\"}]"))))
      (let next (Std.Option.with_default (.next_cursor page) (~default "")))
      (let last (ClientResult.page (result registry "tools/list"
        (Std.Wire.Value.Object (Std.Map (=> "cursor" (Std.Wire.Value.String next)))))))
      (#expect (== (.name (Std.Array.at (.tools last) 0)) "fixed"))
      (let call (ClientResult.call (result registry "tools/call"
        (Std.Json.parse "{\"name\":\"card\",\"arguments\":{\"name\":\"Zoë\"}}"))))
      (#expect (== (.structured_content call) (Std.Option.Some (Std.Wire.Value.String "Hi Zoë"))))
      (#expect (== (Std.Array.len (.content call)) 2))
      (#expect (.is_error (ClientResult.call (result registry "tools/call"
        (Std.Json.parse "{\"name\":\"card\",\"arguments\":{\"name\":1}}"))))))

    (test "duplicate names, malformed definitions and invalid dynamic results fail closed"
      (for (policy [(CachePolicy .ttl_ms -1) (CachePolicy .scope "invalid")])
        (#expect (match (server (~name "cards") (~version "1") (~cache policy) (~rich_tools [(card)]))
          ((error (:mcp.registry _)) true) (_ false))))
      (let tool (card))
      (let def (.definition tool))
      (for (bad [(with def .name "") (with def .output_schema (Std.Option.Some Std.Wire.Value.Null))
                 (with def .icons (Std.Option.Some [(Tools.Icon .src "icon" .theme (Std.Option.Some "other"))]))])
        (#expect (match (server (~name "cards") (~version "1") (~rich_tools [(with tool .definition bad)]))
          ((error (:mcp.registry _)) true) (_ false))))
      (#expect (match (server (~name "cards") (~version "1") (~rich_tools [tool tool]))
        ((error (:mcp.registry _)) true) (_ false)))
      (let broken (with tool .invoke (fn ((_args Std.Wire.Value) (_ctx String))
        (Tools.Result .content [Std.Wire.Value.Null] .structured_content (Std.Option.Some Std.Wire.Value.Null)))))
      (let missing (with tool .invoke (fn ((_args Std.Wire.Value) (_ctx String))
        (Tools.Result .content (Std.Array.empty)))))
      (for (bad [broken missing])
        (let registry (server (~name "cards") (~version "1") (~rich_tools [bad])))
        (let req (Protocol.Request .id (Std.Wire.Value.Number "1") .method "tools/call"
          .params (Std.Json.parse "{\"name\":\"card\"}")))
        (let err (ClientResult.field (dispatch registry req "") "error" .a Std.Wire.Value))
        (#expect (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32603"))))))

    (fn assert_reply_parity ((registry (Server String)) (req Protocol.Request)) (returns (at (global) Std.Wire.Value))
      (do
        (let reply (dispatch_output registry req ""))
        (let buf (output_buffer reply))
        (write_output registry buf reply)
        (let encoded (Std.String.Buf.take buf))
        (if (!= (Std.Array.len (Std.String.split encoded (~on "\n"))) 1)
          (Std.Defect.panic "Encoded reply spans multiple lines"))
        (let parsed (Std.Json.parse encoded))
        (let wire (output_value reply))
        (if (!= parsed wire) (Std.Defect.panic "write_output and output_value differ"))
        (if (!= wire (dispatch registry req "")) (Std.Defect.panic "output_value and dispatch differ"))
        (if (!= (Std.Json.parse (Std.Json.encode reply)) wire) (Std.Defect.panic "Std.Json.encode and output_value differ"))
        wire))

    (test "pre-encoded server/discover and tools/list match wire encoding across IDs and SSE"
      (let plain (Mcp.tool (~name "plain") (~description "Plain\"\nλ") (~handle sample)))
      (let block (BlockTools.Tool .name "fixed" .description "Fixed" .content [(Prompts.text_content "hi")]))
      (let registry (server (~name "server\"\n") (~version "λ") (~description "line\n2")
        (~instructions "Read \"carefully\"\nfirst") (~cache (CachePolicy .ttl_ms 5000 .scope "public"))
        (~page_size 2) (~tools [plain]) (~rich_tools [(card)]) (~blocks [block])))
      (let empty (Std.Json.parse "{}"))
      (let first_page (ClientResult.page (result registry "tools/list" empty)))
      (let page2_params (Std.Wire.Value.Object
        (Std.Map (=> "cursor" (Std.Wire.Value.String (Std.Option.with_default (.next_cursor first_page) (~default "")))))))
      (for (id [(Std.Wire.Value.Number "-123") (Std.Wire.Value.String "123") (Std.Wire.Value.String "x\n\"")])
        (let disc_req (Protocol.Request .id id .method "server/discover" .params empty))
        (#expect (match (dispatch_output registry disc_req "") ((Output.CachedDiscovery _ _) true) (_ false)))
        (let _ (assert_reply_parity registry disc_req))
        (let list1_req (Protocol.Request .id id .method "tools/list" .params empty))
        (#expect (match (dispatch_output registry list1_req "") ((Output.CachedCatalog _ _) true) (_ false)))
        (let _ (assert_reply_parity registry list1_req))
        (let list2_req (Protocol.Request .id id .method "tools/list" .params page2_params))
        (#expect (match (dispatch_output registry list2_req "") ((Output.Catalog _) true) (_ false)))
        (let _ (assert_reply_parity registry list2_req))))

    (test "mutating server metadata, capabilities, cache, instructions, page_size or blocks invalidates static replies"
      (let plain (Mcp.tool (~name "plain") (~description "Plain") (~handle sample)))
      (let block (BlockTools.Tool .name "fixed" .description "Fixed" .content [(Prompts.text_content "hi")]))
      (let registry (server (~name "orig") (~version "1") (~instructions "initial")
        (~cache (CachePolicy .ttl_ms 100 .scope "private")) (~page_size 10)
        (~tools [plain]) (~rich_tools [(card)]) (~blocks [block])))
      (let empty (Std.Json.parse "{}"))
      (let disc_req (Protocol.Request .id (Std.Wire.Value.String "d1") .method "server/discover" .params empty))
      (let list_req (Protocol.Request .id (Std.Wire.Value.String "l1") .method "tools/list" .params empty))

      ; 1. Mutate .info
      (let m_info (with registry .info (Metadata.Implementation .name "renamed" .version "2")))
      (#expect (match (dispatch_output m_info disc_req "") ((Output.Discovery _) true) (_ false)))
      (#expect (match (dispatch_output m_info list_req "") ((Output.Catalog _) true) (_ false)))
      (let d_info (assert_reply_parity m_info disc_req))
      (let l_info (assert_reply_parity m_info list_req))
      (#expect (== (.server_info (ClientResult.discovery
        (Std.Option.with_default (Std.Wire.Value.get d_info "result") (~default Std.Wire.Value.Null))))
        (Std.Option.Some (Metadata.Implementation .name "renamed" .version "2"))))
      (let l_meta (Std.Option.with_default (Std.Wire.Value.get
        (Std.Option.with_default (Std.Wire.Value.get l_info "result") (~default Std.Wire.Value.Null))
        "_meta") (~default Std.Wire.Value.Null)))
      (let l_sinfo (Std.Option.with_default (Std.Wire.Value.get l_meta "io.modelcontextprotocol/serverInfo")
        (~default Std.Wire.Value.Null)))
      (#expect (== (Std.Wire.Value.get l_sinfo "name") (Std.Option.Some (Std.Wire.Value.String "renamed"))))

      ; 2. Mutate .capabilities
      (let m_caps (with registry .capabilities
        (Std.Map.put (.capabilities registry) (~key "logging") (~value (Std.Wire.Value.Object (Std.Map.empty))))))
      (#expect (match (dispatch_output m_caps disc_req "") ((Output.Discovery _) true) (_ false)))
      (let d_caps (assert_reply_parity m_caps disc_req))
      (let caps_val (Std.Option.with_default (Std.Wire.Value.get
        (Std.Option.with_default (Std.Wire.Value.get d_caps "result") (~default Std.Wire.Value.Null))
        "capabilities") (~default Std.Wire.Value.Null)))
      (#expect (Std.Option.is_some (Std.Wire.Value.get caps_val "logging")))

      ; 3. Mutate .cache
      (let m_cache (with registry .cache (CachePolicy .ttl_ms 9999 .scope "public")))
      (#expect (match (dispatch_output m_cache disc_req "") ((Output.Discovery _) true) (_ false)))
      (#expect (match (dispatch_output m_cache list_req "") ((Output.Catalog _) true) (_ false)))
      (let d_cache (assert_reply_parity m_cache disc_req))
      (let l_cache (assert_reply_parity m_cache list_req))
      (#expect (== (.cache (ClientResult.discovery
        (Std.Option.with_default (Std.Wire.Value.get d_cache "result") (~default Std.Wire.Value.Null))))
        (ClientResult.Cache .scope "public" .ttl_ms 9999)))
      (#expect (== (.cache (ClientResult.page
        (Std.Option.with_default (Std.Wire.Value.get l_cache "result") (~default Std.Wire.Value.Null))))
        (ClientResult.Cache .scope "public" .ttl_ms 9999)))

      ; 4. Mutate .instructions
      (let m_inst (with registry .instructions (Std.Option.Some "updated")))
      (#expect (match (dispatch_output m_inst disc_req "") ((Output.Discovery _) true) (_ false)))
      (let d_inst (assert_reply_parity m_inst disc_req))
      (#expect (== (.instructions (ClientResult.discovery
        (Std.Option.with_default (Std.Wire.Value.get d_inst "result") (~default Std.Wire.Value.Null))))
        (Std.Option.Some "updated")))

      ; 5. Mutate .blocks (ConformanceChanges.view pattern)
      (let m_blocks (with registry .blocks (Std.Array.empty)))
      (#expect (match (dispatch_output m_blocks list_req "") ((Output.Catalog _) true) (_ false)))
      (let l_blocks (assert_reply_parity m_blocks list_req))
      (#expect (== (Std.Array.len (.tools (ClientResult.page
        (Std.Option.with_default (Std.Wire.Value.get l_blocks "result") (~default Std.Wire.Value.Null))))) 2))

      ; 6. Mutate .page_size
      (let m_page (with registry .page_size 1))
      (#expect (match (dispatch_output m_page list_req "") ((Output.Catalog _) true) (_ false)))
      (let l_page (assert_reply_parity m_page list_req))
      (let paged (ClientResult.page
        (Std.Option.with_default (Std.Wire.Value.get l_page "result") (~default Std.Wire.Value.Null))))
      (#expect (== (Std.Array.len (.tools paged)) 1))
      (#expect (Std.Option.is_some (.next_cursor paged)))

      ; 7. HttpServer.endpoint refreshes discovery cache when adding task extensions
      (let svc (type (Tasks.Service (effects))) (Tasks.Service .key (Std.Bytes.empty) .tools (Std.Map.empty)
        .prepare (fn ((_req Protocol.Request)) Tasks.Plan.Immediate)))
      (let ep (HttpServer.endpoint registry (~authority "localhost") (~tasks svc)))
      (#expect (match (dispatch_output (.server ep) disc_req "") ((Output.CachedDiscovery _ _) true) (_ false)))
      (let d_tasks (assert_reply_parity (.server ep) disc_req))
      (let task_caps (Std.Option.with_default (Std.Wire.Value.get
        (Std.Option.with_default (Std.Wire.Value.get d_tasks "result") (~default Std.Wire.Value.Null))
        "capabilities") (~default Std.Wire.Value.Null)))
      (#expect (Std.Option.is_some (Std.Wire.Value.get task_caps "extensions"))))))
