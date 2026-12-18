(add
  (module ClientTests
    (type Input (record (.a Int) (.b Int)))
    (type Sum (record (.sum Int)))

    (fn calls ((session (at (local) Client.Session))) (returns Bool) (effects Client.Effects)
      (do
        (let input (Input .a 19 .b 23))
        (let first
          (match (Client.call_tool session (~name "missing") (~arguments input))
            ((error (:mcp.rpc err))
              (&& (== (.code err) -32602)
                (== (.data err) (Std.Option.Some (Std.Json.parse "{\"why\":42}")))))
            (_ false)))
        (let second (Client.call_tool session (~name "add") (~arguments input)))
        (match (.structured_content second)
          ((Std.Option.Some raw)
            (&& first (&& (Std.Bool.not (.is_error second))
              (== (Std.Wire.from_value raw .a Sum) (Sum .sum 42)))))
          (_ false))))

    (fn run_calls () (returns Bool) (effects Client.Effects)
      (Client.with_stdio (Std.Process.command "test-server") (~use calls)))

    (test "a typed call can be first and the same client can recover from a remote error"
      (let script
        (Std.Process.Script.of_entries [
          (Std.Process.Script.entry
            b"{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"Unknown tool\",\"data\":{\"why\":42}}}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultType\":\"complete\",\"content\":[],\"structuredContent\":{\"sum\":42}}}\n"
            b"" 0)]))
      (let clock (Std.Timer.Virtual.new))
      (let value
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (run_calls)))
      (#expect value)
      (let child (Std.Array.at (Std.Process.Script.spawned script) 0))
      (#expect (.closed child)))

    (fn watch ((session (at (local) Client.Session))) (returns Bool) (effects Client.Effects)
      (match (Client.listen session (Subscriptions.Filter .tools true))
        ((effect (ClientStream.Deliver _ _)) true)
        ((error :mcp.cancelled) true)
        (_ false)))

    (test "server cancellation ends a matching subscription without echoing a cancellation"
      (let script (Std.Process.Script.of_entries [(Std.Process.Script.entry
        b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"toolsListChanged\":true}}}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}\n"
        b"" 0)]))
      (let clock (Std.Timer.Virtual.new))
      (let cancelled
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~use watch))))
      (#expect cancelled)
      (let child (Std.Array.at (Std.Process.Script.spawned script) 0))
      (#expect (.closed child))
      (let sent (Std.Json.parse_bytes (.stdin child)))
      (#expect (== (Std.Wire.Value.get sent "method") (Std.Option.Some (Std.Wire.Value.String "subscriptions/listen")))))

    (test "a frame at the byte limit succeeds and an oversized following frame fails"
      (let script (Std.Process.Script.of_entries [(Std.Process.Script.entry b"123\n1234\n" b"" 0)]))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
          ((Std.Process.Memory script) Std.Process.Service))
        (let child (Std.Process.spawn (Std.Process.command "test-server")))
        (let _guard (ClientPipe.Guard .child child))
        (let pipe (ClientPipe.Pipe .child child .deadline_ns 1000))
        (#expect (== (Std.Bytes.to_utf8 (ClientPipe.read_line pipe 3)) (Std.Option.Some "123")))
        (#expect
          (match (ClientPipe.read_line pipe 3)
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (test "discovery requires the requested revision, complete cache hints, and decodes optional instructions"
      (let raw (Std.Json.parse
        "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{},\"cacheScope\":\"private\",\"ttlMs\":0}"))
      (let discovery (ClientResult.discovery raw))
      (#expect (== (.raw discovery) raw))
      (#expect (== (.server_info discovery) Std.Option.None))
      (#expect (== (.instructions discovery) Std.Option.None))
      (let identified (Std.Json.parse
        "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{},\"instructions\":\"Use tools carefully.\",\"cacheScope\":\"private\",\"ttlMs\":0,\"_meta\":{\"io.modelcontextprotocol/serverInfo\":{\"name\":\"demo\",\"version\":\"1\",\"title\":\"Demo\"}}}"))
      (let decoded_id (ClientResult.discovery identified))
      (#expect (== (.server_info decoded_id)
        (Std.Option.Some (ClientResult.Implementation .name "demo" .version "1" .title (Std.Option.Some "Demo")))))
      (#expect (== (.instructions decoded_id) (Std.Option.Some "Use tools carefully.")))
      (#expect (== (.raw decoded_id) identified))
      (let empty_inst (Std.Json.parse
        "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{},\"instructions\":\"\",\"cacheScope\":\"private\",\"ttlMs\":0}"))
      (#expect (== (.instructions (ClientResult.discovery empty_inst)) (Std.Option.Some "")))
      (let manual_discovery
        (ClientResult.Discovery
          .server_info Std.Option.None
          .supported_versions ["2026-07-28"]
          .capabilities (Std.Map.empty)
          .cache (ClientResult.Cache .ttl_ms 0 .scope "private")
          .raw raw))
      (#expect (== (.instructions manual_discovery) Std.Option.None))
      (let manual_tool (ClientResult.Tool .name "min" .input_schema (Std.Json.parse "{\"type\":\"object\"}")))
      (#expect (== (.title manual_tool) Std.Option.None))
      (#expect (== (.annotations manual_tool) Std.Option.None))
      (#expect (== (.icons manual_tool) Std.Option.None))
      (#expect (== (.meta manual_tool) Std.Option.None))
      (for (text [
          "{\"resultType\":\"complete\",\"supportedVersions\":[\"2025-11-25\"],\"capabilities\":{},\"cacheScope\":\"private\",\"ttlMs\":0}"
          "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{}}"
          "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{},\"cacheScope\":\"public\",\"ttlMs\":-1}"
          "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"tools\":true},\"cacheScope\":\"private\",\"ttlMs\":0}"
          "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{},\"instructions\":null,\"cacheScope\":\"private\",\"ttlMs\":0}"
          "{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{},\"instructions\":42,\"cacheScope\":\"private\",\"ttlMs\":0}"
        ])
        (#expect
          (match (ClientResult.discovery (Std.Json.parse text))
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (test "tool pages preserve opaque empty cursors, decode July tool metadata, and keep raw extensions"
      (let raw (Std.Json.parse
        "{\"resultType\":\"complete\",\"ttlMs\":1,\"cacheScope\":\"public\",\"nextCursor\":\"\",\"tools\":[{\"name\":\"go\",\"title\":\"Go\",\"inputSchema\":{\"type\":\"object\"}},{\"name\":\"search\",\"title\":\"Search\",\"description\":\"Find items\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}},\"outputSchema\":{\"type\":\"object\"},\"annotations\":{\"title\":\"Search Tool\",\"readOnlyHint\":true,\"destructiveHint\":false,\"idempotentHint\":true,\"openWorldHint\":false,\"xHint\":1},\"icons\":[{\"src\":\"https://example.com/icon.png\",\"mimeType\":\"image/png\",\"sizes\":[\"48x48\",\"any\"],\"theme\":\"dark\",\"extraIcon\":true},{\"src\":\"data:image/svg+xml;base64,PHN2Zz4=\"}],\"_meta\":{\"vendor/tier\":\"pro\",\"nested\":{\"a\":1}},\"x_extension\":true}]}"))
      (let page (ClientResult.page raw))
      (#expect (== (.raw page) raw))
      (#expect (== (.next_cursor page) (Std.Option.Some "")))
      (let first (Std.Array.at (.tools page) 0))
      (#expect (== (.name first) "go"))
      (#expect (== (.title first) (Std.Option.Some "Go")))
      (#expect (== (.description first) Std.Option.None))
      (#expect (== (.annotations first) Std.Option.None))
      (#expect (== (.icons first) Std.Option.None))
      (#expect (== (.meta first) Std.Option.None))
      (let second (Std.Array.at (.tools page) 1))
      (#expect (== (.name second) "search"))
      (#expect (== (.title second) (Std.Option.Some "Search")))
      (#expect (== (.description second) (Std.Option.Some "Find items")))
      (#expect (== (.output_schema second) (Std.Option.Some (Std.Json.parse "{\"type\":\"object\"}"))))
      (#expect (== (.annotations second)
        (Std.Option.Some
          (Tools.Annotations
            .title (Std.Option.Some "Search Tool")
            .read_only (Std.Option.Some true)
            .destructive (Std.Option.Some false)
            .idempotent (Std.Option.Some true)
            .open_world (Std.Option.Some false)))))
      (#expect (== (.icons second)
        (Std.Option.Some [
          (Tools.Icon
            .src "https://example.com/icon.png"
            .mime_type (Std.Option.Some "image/png")
            .sizes (Std.Option.Some ["48x48" "any"])
            .theme (Std.Option.Some "dark"))
          (Tools.Icon .src "data:image/svg+xml;base64,PHN2Zz4=")
        ])))
      (#expect (== (.meta second)
        (Std.Option.Some
          (Std.Map
            (=> "vendor/tier" (Std.Wire.Value.String "pro"))
            (=> "nested" (Std.Json.parse "{\"a\":1}"))))))
      (for (bad [
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"title\":null,\"inputSchema\":{\"type\":\"object\"}}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"outputSchema\":\"bad\"}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":null}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"readOnlyHint\":\"yes\"}}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"title\":123}}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"icons\":null}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"icons\":[{\"src\":\"relative/path.png\"}]}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"icons\":[{\"src\":\"https://example.com/i.png\",\"theme\":\"blue\"}]}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"icons\":[{\"src\":\"https://example.com/i.png\",\"mimeType\":\"bad\"}]}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"icons\":[{\"src\":\"https://example.com/i.png\",\"sizes\":[48]}]}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"_meta\":null}]}"
          "{\"resultType\":\"complete\",\"ttlMs\":0,\"cacheScope\":\"private\",\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"_meta\":[]}]}"
        ])
        (#expect
          (match (ClientResult.page (Std.Json.parse bad))
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (test "call results validate standard content types, preserve extension blocks and raw fields, and reject malformed blocks"
      (let raw (Std.Json.parse "{\"resultType\":\"complete\",\"content\":[],\"structuredContent\":null}"))
      (let more (Std.Json.parse "{\"resultType\":\"input_required\",\"requestState\":\"opaque\"}"))
      (#expect
        (match (ClientResult.call more)
          ((error (:mcp.input_required state)) (== state more))
          (_ false)))
      (#expect (== (.structured_content (ClientResult.call raw)) (Std.Option.Some Std.Wire.Value.Null)))
      (let implicit (Std.Json.parse "{\"content\":[]}"))
      (#expect (== (.raw (ClientResult.call implicit)) implicit))
      (let rich (Std.Json.parse
        "{\"resultType\":\"complete\",\"_meta\":{\"vendor/trace\":\"t1\"},\"x_result\":true,\"content\":[{\"type\":\"text\",\"text\":\"ok\",\"annotations\":{\"audience\":[\"user\"],\"priority\":0.5},\"_meta\":{\"k\":1},\"x_text\":true},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"YWJj\",\"x_img\":1},{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"YWJj\"},{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"mimeType\":\"text/plain\",\"size\":12,\"icons\":[{\"src\":\"https://example.com/i.png\",\"theme\":\"light\"}],\"x_link\":2},{\"type\":\"resource\",\"resource\":{\"uri\":\"test://doc\",\"text\":\"hello\",\"x_inner\":3}},{\"type\":\"resource\",\"resource\":{\"uri\":\"test://bin\",\"blob\":\"YWJj\",\"mimeType\":\"application/octet-stream\"}},{\"type\":\"x-future/widget\",\"payload\":{\"a\":1},\"_meta\":{\"v\":2}}]}"))
      (let decoded_rich (ClientResult.call rich))
      (#expect (== (.raw decoded_rich) rich))
      (#expect (== (Std.Array.len (.content decoded_rich)) 7))
      (#expect (== (Std.Wire.Value.get (Std.Array.at (.content decoded_rich) 0) "x_text")
        (Std.Option.Some (Std.Wire.Value.Bool true))))
      (#expect (== (Std.Wire.Value.get (Std.Array.at (.content decoded_rich) 6) "type")
        (Std.Option.Some (Std.Wire.Value.String "x-future/widget"))))
      (for (text [
          "{\"resultType\":null,\"content\":[]}"
          "{\"resultType\":\"unknown\",\"content\":[]}"
          "{\"resultType\":\"complete\"}"
          "{\"resultType\":\"complete\",\"_meta\":123,\"content\":[]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\"}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"priority\":2}}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"image\",\"mimeType\":\"image/png\"}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"image\",\"mimeType\":\"bad\",\"data\":\"YWJj\"}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"!\"}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"resource_link\",\"uri\":\"relative\",\"name\":\"a\"}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"resource_link\",\"uri\":\"file:///a\",\"name\":\"a\",\"mimeType\":\"bad\"}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"test://a\",\"text\":\"x\",\"mimeType\":\"bad\"}}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"test://a\",\"text\":\"x\",\"mimeType\":null}}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"test://a\",\"text\":\"x\",\"blob\":\"YWJj\"}}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"test://a\"}}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"\"}]}"
          "{\"resultType\":\"complete\",\"content\":[{\"type\":\"x-future/widget\",\"_meta\":\"bad\"}]}"
          "{\"resultType\":\"complete\",\"content\":[null]}"
          "{\"resultType\":\"complete\",\"content\":[],\"isError\":0}"
        ])
        (#expect
          (match (ClientResult.call (Std.Json.parse text))
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (test "prompt results accept embedded resources with optional mimeType and reject invalid mimeType"
      (let raw (Std.Json.parse
        "{\"resultType\":\"complete\",\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"test://doc\",\"text\":\"hello\"}}},{\"role\":\"assistant\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"test://bin\",\"blob\":\"YWJj\",\"mimeType\":\"application/octet-stream\"}}}]}"))
      (let parsed (ClientResult.prompt raw))
      (#expect (== (.raw parsed) raw))
      (#expect (== (Std.Array.len (.messages parsed)) 2))
      (for (bad [
          "{\"resultType\":\"complete\",\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"test://doc\",\"text\":\"hello\",\"mimeType\":\"bad\"}}}]}"
          "{\"resultType\":\"complete\",\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"test://doc\",\"text\":\"hello\",\"mimeType\":null}}}]}"
          "{\"resultType\":\"complete\",\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"x-future/widget\"}}]}"
        ])
        (#expect
          (match (ClientResult.prompt (Std.Json.parse bad))
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (type BadFloat (record (.x Std.Float)))

    (fn direct_encoding_session ((session (at (local) Client.Session))) (returns Bool) (effects Client.Effects)
      (do
        ; Direct discover
        (let disc (Client.discover session))
        (let span_disc (Client.take_last_result_json session))
        (let span_disc_cleared (Client.take_last_result_json session))
        ; Direct list_tools cursorless and with cursor
        (let p1 (Client.list_tools session))
        (let span_p1 (Client.take_last_result_json session))
        (let p2 (Client.list_tools session (~cursor "c1")))
        ; Direct read_resource
        (let rd (Client.read_resource session (~uri "test://doc")))
        ; Non-object and non-encodable call_tool rejections must not advance next_id or corrupt encode_buf
        (let id_before (.next_id session))
        (let bad_arr
          (match (Client.call_tool session (~name "add") (~arguments [1 2]))
            ((error (:mcp.client msg)) (== msg "Tool arguments must encode to an object"))
            (_ false)))
        (let bad_scalar
          (match (Client.call_tool session (~name "add") (~arguments 42))
            ((error (:mcp.client msg)) (== msg "Tool arguments must encode to an object"))
            (_ false)))
        (let bad_nan
          (match (Client.call_tool session (~name "add") (~arguments (BadFloat .x (/ 0.0 0.0))))
            ((error (:mcp.client msg)) (== msg "Cannot encode tool arguments"))
            (_ false)))
        (let id_unchanged (== (.next_id session) id_before))
        ; Subsequent valid call_tool succeeds with clean encode_buf and captures single-line span
        (let ok_call (Client.call_tool session (~name "add") (~arguments (Input .a 2 .b 3))))
        (let span_call (Client.take_last_result_json session))
        ; Map-based exchange overwrites any caller _meta key without duplicating it
        (let overwritten
          (Client.once session "custom/op"
            (Std.Map (=> "_meta" (Std.Wire.Value.String "stale")) (=> "k" (Std.Wire.Value.String "v")))))
        (&& (== (.supported_versions disc) [Protocol.version])
          (&& (Std.Option.is_some span_disc)
            (&& (Std.Option.is_none span_disc_cleared)
              (&& (Std.Option.is_some span_p1)
                (&& (== (.next_cursor p1) (Std.Option.Some "c1"))
                  (&& (Std.Array.is_empty (.tools p2))
                    (&& (== (Std.Array.len (.contents rd)) 1)
                      (&& bad_arr
                        (&& bad_scalar
                          (&& bad_nan
                            (&& id_unchanged
                              (&& (Std.Option.is_some span_call)
                                (&& (== (.content ok_call) [])
                                  (== overwritten (Std.Json.parse "{\"ok\":true}")))))))))))))))))

    (test "direct request encoding preserves wire parity, rejects invalid arguments cleanly, and captures spans"
      (let replies
        (Std.String.to_bytes
          (interpolate
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"tools\":{},\"resources\":{}},\"cacheScope\":\"private\",\"ttlMs\":0}}\n"
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultType\":\"complete\",\"tools\":[],\"nextCursor\":\"c1\",\"cacheScope\":\"private\",\"ttlMs\":0}}\n"
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"resultType\":\"complete\",\"tools\":[],\"cacheScope\":\"private\",\"ttlMs\":0}}\n"
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"resultType\":\"complete\",\"contents\":[{\"uri\":\"test://doc\",\"text\":\"hi\"}],\"cacheScope\":\"private\",\"ttlMs\":0}}\n"
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"resultType\":\"complete\",\"content\":[]}}\n"
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"ok\":true}}\n")))
      (let script (Std.Process.Script.of_entries [(Std.Process.Script.entry replies b"" 0)]))
      (let clock (Std.Timer.Virtual.new))
      (let ok
        (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
            ((Std.Process.Memory script) Std.Process.Service))
          (Client.with_stdio (Std.Process.command "test-server") (~use direct_encoding_session))))
      (#expect ok)
      (let child (Std.Array.at (Std.Process.Script.spawned script) 0))
      (let text (Std.Option.with_default (Std.Bytes.to_utf8 (.stdin child)) (~default "")))
      (let lines (Std.String.split text (~on "\n")))
      ; 6 JSON-RPC lines plus trailing empty element after final LF
      (#expect (== (Std.Array.len lines) 7))
      (let m0 (Std.Json.parse (Std.Array.at lines 0)))
      (let m1 (Std.Json.parse (Std.Array.at lines 1)))
      (let m2 (Std.Json.parse (Std.Array.at lines 2)))
      (let m3 (Std.Json.parse (Std.Array.at lines 3)))
      (let m4 (Std.Json.parse (Std.Array.at lines 4)))
      (let m5 (Std.Json.parse (Std.Array.at lines 5)))
      (#expect (== (Std.Wire.Value.get m0 "method") (Std.Option.Some (Std.Wire.Value.String "server/discover"))))
      (#expect (== (Std.Wire.Value.get m1 "method") (Std.Option.Some (Std.Wire.Value.String "tools/list"))))
      (#expect (== (Std.Wire.Value.get (Std.Option.with_default (Std.Wire.Value.get m2 "params") (~default Std.Wire.Value.Null)) "cursor")
        (Std.Option.Some (Std.Wire.Value.String "c1"))))
      (#expect (== (Std.Wire.Value.get (Std.Option.with_default (Std.Wire.Value.get m3 "params") (~default Std.Wire.Value.Null)) "uri")
        (Std.Option.Some (Std.Wire.Value.String "test://doc"))))
      (let call_params_val (Std.Option.with_default (Std.Wire.Value.get m4 "params") (~default Std.Wire.Value.Null)))
      (#expect (== (Std.Wire.Value.get call_params_val "name") (Std.Option.Some (Std.Wire.Value.String "add"))))
      (#expect (== (Std.Wire.Value.get call_params_val "arguments") (Std.Option.Some (Std.Json.parse "{\"a\":2,\"b\":3}"))))
      ; Verify _meta was overwritten cleanly on m5 (must parse without duplicate key error and be object)
      (let m5_params (Std.Option.with_default (Std.Wire.Value.get m5 "params") (~default Std.Wire.Value.Null)))
      (#expect (matches (Std.Wire.Value.get m5_params "_meta") (Std.Option.Some (Std.Wire.Value.Object _))))
      (#expect (== (Std.Wire.Value.get m5_params "k") (Std.Option.Some (Std.Wire.Value.String "v")))))

    (test "ClientPipe.read_line handles fast single-chunk and multi-chunk lines with exact max_line_bytes"
      ; Build a 10000-byte line (> 8192 chunk size) followed by a short line in the same stream.
      (let big_buf (Std.Bytes.Buf.new (~capacity 10010)))
      (let (mut i) 0)
      (while (< i 10000)
        (Std.Bytes.Buf.push_byte big_buf (Std.Byte.from_int 97))
        (set i (+ i 1)))
      (Std.Bytes.Buf.push big_buf b"\nshort\n\n")
      (let stream_bytes (Std.Bytes.Buf.take big_buf))
      (let script (Std.Process.Script.of_entries [
        (Std.Process.Script.entry stream_bytes b"" 0)
        (Std.Process.Script.entry stream_bytes b"" 0)]))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
          ((Std.Process.Memory script) Std.Process.Service))
        ; Exact limit succeeds on multi-chunk line and preserves following fast-path lines (including empty line).
        (let c1 (Std.Process.spawn (Std.Process.command "test-server")))
        (let _g1 (ClientPipe.Guard .child c1))
        (let p1 (ClientPipe.Pipe .child c1 .deadline_ns 1000))
        (let line1 (ClientPipe.read_line p1 10000))
        (#expect (== (Std.Bytes.len line1) 10000))
        (#expect (== (Std.Bytes.to_utf8 (ClientPipe.read_line p1 10000)) (Std.Option.Some "short")))
        (#expect (== (Std.Bytes.to_utf8 (ClientPipe.read_line p1 10000)) (Std.Option.Some "")))
        ; Limit - 1 fails on multi-chunk line.
        (let c2 (Std.Process.spawn (Std.Process.command "test-server")))
        (let _g2 (ClientPipe.Guard .child c2))
        (let p2 (ClientPipe.Pipe .child c2 .deadline_ns 1000))
        (#expect
          (match (ClientPipe.read_line p2 9999)
            ((error (:mcp.protocol _)) true)
            (_ false)))))))
