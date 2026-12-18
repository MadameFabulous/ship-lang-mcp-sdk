(add
  (module ProtocolTests
    (fn rejected
      ((raw Std.Bytes) (code String) (?id Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (match (Protocol.decode raw)
        ((Protocol.Incoming.Reject reply)
          (&& (== (Std.Wire.Value.get reply "id") id)
            (match (Std.Wire.Value.get reply "error")
              ((Std.Option.Some err)
                (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number code))))
              (_ false))))
        (_ false)))

    (test "decode preserves exact IDs and extension fields without clientInfo"
      (let params
        "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":7},\"custom\":true}")
      (for (id ["0" "-42" "9007199254740993" "\"req-🚀\""])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole id) ",\"method\":\"custom/op\",\"params\":" (hole params) "}"))
        (#expect
          (== (Protocol.decode (Std.String.to_bytes raw))
            (Protocol.Incoming.Call
              (Protocol.Request .id (Std.Json.parse id) .method "custom/op" .params (Std.Json.parse params)))))))

    (test "invalid UTF-8, incomplete JSON, trailing data and duplicate keys are parse errors"
      (let buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int 255))
      (#expect (rejected (Std.Bytes.Buf.take buf) "-32700"))
      (for (raw [b"" b"  " b"{bad" b"{} trailing" b"{\"id\":1,\"id\":2}"])
        (#expect (rejected raw "-32700"))))

    (test "invalid envelopes preserve only usable request IDs"
      (for (raw [b"[]" b"[{}]" b"true" b"null" b"42" b"{}"])
        (#expect (rejected raw "-32600")))
      (for (id ["null" "true" "1.5" "1.0" "1e2" "[]" "{}"])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":" (hole id) ",\"method\":\"tools/list\"}"))
        (#expect (rejected (Std.String.to_bytes raw) "-32600")))
      (for (raw [b"{\"id\":1,\"method\":\"ping\"}"
                 b"{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"\"}"
                 b"{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":true}"
                 b"{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"params\":123}"])
        (#expect (rejected raw "-32600" (~id (Std.Wire.Value.Number "1"))))))

    (test "cancellation is a notification and only accepts string or integer IDs"
      (#expect (== (Protocol.decode b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\"}")
        Protocol.Incoming.Ignore))
      (#expect (== (Protocol.decode b"{\"jsonrpc\":\"2.0\",\"method\":\"note\",\"params\":[]}")
        Protocol.Incoming.Ignore))
      (for (id ["0" "42" "\"\"" "\"abc\"" "1.5" "1e2" "true" "null"])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":" (hole id) "}}"))
        (let incoming (Protocol.decode (Std.String.to_bytes raw)))
        (if (matches id (or "0" "42" "\"\"" "\"abc\""))
          (#expect (== incoming (Protocol.Incoming.Cancel (Std.Json.parse id))))
          (#expect (== incoming Protocol.Incoming.Ignore)))))

    (test "metadata and version rejection happen before method dispatch"
      (let id (Std.Wire.Value.Number "1"))
      (for (params ["{}" "[]" "{\"_meta\":null}" "{\"_meta\":{}}"
                    "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"\"}}"
                    "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":true}}"])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":" (hole params) "}"))
        (#expect (rejected (Std.String.to_bytes raw) "-32602" ~id)))
      (#expect
        (rejected b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2025-11-25\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"
          "-32022" ~id)))

    (test "legacy initialization gets a method error even when params are omitted"
      (let id (Std.Wire.Value.Number "1"))
      (#expect (rejected b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}"
        "-32601" ~id)))

    (test "Client->Server round-trip decodes client-encoded envelopes, tool calls, simple requests, and cancellations"
      (let base_meta (Client.metadata "roundtrip-client" "2.0.0"))
      (let base_meta_json (Client.encode_meta base_meta))
      (let task_meta (Client.task_metadata base_meta))
      (let task_meta_json (Client.encode_meta task_meta))
      (let ev_meta (ClientEvents.metadata base_meta
        (Events.Options .level (Std.Option.Some Logging.Level.Warning) .token (Std.Option.Some (Std.Wire.Value.String "tok-🚀")))))
      (let ev_meta_json (Client.encode_meta ev_meta))
      (for (trailing_lf [false true])
        (let enc (Client.new_encoder trailing_lf))
        ; 1. Client.encode_simple: server/discover (no field), tools/list (cursor with escapes), resources/read (URI)
        (let discover_bytes (Client.encode_simple enc 1 "server/discover" "" Std.Option.None base_meta_json))
        (#expect
          (== (Protocol.decode discover_bytes)
            (Protocol.Incoming.Call (Protocol.Request
              .id (Std.Wire.Value.Number "1")
              .method "server/discover"
              .params (Std.Wire.Value.Object (Std.Map (=> "_meta" (Std.Clone.clone base_meta))))))))

        (let weird_cursor "cur\"\\/\n\t\r🚀")
        (let list_bytes (Client.encode_simple enc 2 "tools/list" "\"cursor\":" (Std.Option.Some weird_cursor) base_meta_json))
        (#expect
          (== (Protocol.decode list_bytes)
            (Protocol.Incoming.Call (Protocol.Request
              .id (Std.Wire.Value.Number "2")
              .method "tools/list"
              .params (Std.Wire.Value.Object (Std.Map
                (=> "cursor" (Std.Wire.Value.String weird_cursor))
                (=> "_meta" (Std.Clone.clone base_meta))))))))

        (let read_bytes (Client.encode_simple enc 3 "resources/read" "\"uri\":" (Std.Option.Some "test://a/b%20c") base_meta_json))
        (#expect
          (== (Protocol.decode read_bytes)
            (Protocol.Incoming.Call (Protocol.Request
              .id (Std.Wire.Value.Number "3")
              .method "resources/read"
              .params (Std.Wire.Value.Object (Std.Map
                (=> "uri" (Std.Wire.Value.String "test://a/b%20c"))
                (=> "_meta" (Std.Clone.clone base_meta))))))))

        ; 2. Client.encode_call_tool: tool name & arguments with escapes, control chars, Unicode, nested values
        (let tool_name "ns/echo\"\\🚀\n\t")
        (let tool_args (Std.Wire.Value.Object (Std.Map
          (=> "text" (Std.Wire.Value.String "line1\nline2\t\"quoted\"\\slash\u{0000}\u{001f}世界🚀"))
          (=> "nested" (Std.Wire.Value.Array [
            (Std.Wire.Value.Number "42")
            (Std.Wire.Value.Bool true)
            Std.Wire.Value.Null])))))
        (let call_bytes (Client.encode_call_tool enc 4 tool_name tool_args ev_meta_json))
        (#expect
          (== (Protocol.decode call_bytes)
            (Protocol.Incoming.Call (Protocol.Request
              .id (Std.Wire.Value.Number "4")
              .method "tools/call"
              .params (Std.Wire.Value.Object (Std.Map
                (=> "name" (Std.Wire.Value.String tool_name))
                (=> "arguments" tool_args)
                (=> "_meta" (Std.Clone.clone ev_meta))))))))

        ; 3. Client.encode_envelope: strips caller-supplied _meta so wire JSON has no duplicate _meta key
        (let env_params (Std.Map
          (=> "taskId" (Std.Wire.Value.String "t-1/2\"\\"))
          (=> "_meta" (Std.Wire.Value.String "stale-caller-meta"))))
        (let env_bytes (Client.encode_envelope enc 5 "tasks/get" env_params task_meta_json))
        (#expect
          (== (Protocol.decode env_bytes)
            (Protocol.Incoming.Call (Protocol.Request
              .id (Std.Wire.Value.Number "5")
              .method "tasks/get"
              .params (Std.Wire.Value.Object (Std.Map
                (=> "taskId" (Std.Wire.Value.String "t-1/2\"\\"))
                (=> "_meta" (Std.Clone.clone task_meta)))))))))

      ; 4. Client.cancellation round-trips through Protocol.decode across integer and string IDs
      (for (cid [(Std.Wire.Value.Number "0")
                 (Std.Wire.Value.Number "-7")
                 (Std.Wire.Value.Number "9007199254740993")
                 (Std.Wire.Value.String "")
                 (Std.Wire.Value.String "req-\"\\🚀\n")])
        (#expect (== (Protocol.decode (Client.cancellation (Std.Clone.clone cid)))
          (Protocol.Incoming.Cancel cid)))))

    (test "JSON escape, control character, and _meta boundary matrix"
      (let id (Std.Wire.Value.Number "1"))
      ; Valid JSON escapes including surrogate pair and unicode-escaped _meta key decode cleanly.
      (let escaped_raw
        (Std.String.to_bytes
          "{\"jsonrpc\":\"2.0\",\"id\":\"req-\\uD83D\\uDE80\",\"method\":\"custom\\/op\\n\\t\",\"params\":{\"\\u005fmeta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":0,\"io.modelcontextprotocol/logLevel\":\"debug\",\"vendor/ext\":123},\"val\":\"\\u0000\\u001f\\\"\\\\\"}}"))
      (#expect
        (== (Protocol.decode escaped_raw)
          (Protocol.Incoming.Call (Protocol.Request
            .id (Std.Wire.Value.String "req-🚀")
            .method "custom/op\n\t"
            .params (Std.Wire.Value.Object (Std.Map
              (=> "_meta" (Std.Wire.Value.Object (Std.Map
                (=> "io.modelcontextprotocol/protocolVersion" (Std.Wire.Value.String "2026-07-28"))
                (=> "io.modelcontextprotocol/clientCapabilities" (Std.Wire.Value.Object (Std.Map.empty)))
                (=> "progressToken" (Std.Wire.Value.Number "0"))
                (=> "io.modelcontextprotocol/logLevel" (Std.Wire.Value.String "debug"))
                (=> "vendor/ext" (Std.Wire.Value.Number "123")))))
              (=> "val" (Std.Wire.Value.String "\u{0000}\u{001f}\"\\"))))))))

      ; Unescaped ASCII control bytes 0x00..0x1F inside a JSON string must fail as -32700 parse error.
      (let (mut ctrl) 0)
      (while (< ctrl 32)
        (let buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push buf b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"x\":\"")
        (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int ctrl))
        (Std.Bytes.Buf.push buf b"\",\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")
        (#expect (rejected (Std.Bytes.Buf.take buf) "-32700"))
        (set ctrl (+ ctrl 1)))

      ; _meta event option boundary rejections (-32602).
      (for (bad_meta [
        "{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/logLevel\":\"trace\"}"
        "{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/logLevel\":1}"
        "{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":null}"
        "{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":1.5}"
        "{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":true}"
        "{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":[]}"
      ])
        (let raw (interpolate "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":" (hole bad_meta) "}}"))
        (#expect (rejected (Std.String.to_bytes raw) "-32602" ~id)))

      ; Unsupported protocolVersion error carries structured data with requested & supported versions.
      (match (Protocol.decode
          b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2025-11-25\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")
        ((Protocol.Incoming.Reject reply)
          (do
            (#expect (== (Std.Wire.Value.get reply "id") (Std.Option.Some id)))
            (let err (Std.Option.with_default (Std.Wire.Value.get reply "error") (~default Std.Wire.Value.Null)))
            (#expect (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32022"))))
            (#expect (== (Std.Wire.Value.get err "data")
              (Std.Option.Some (Std.Json.parse "{\"requested\":\"2025-11-25\",\"supported\":[\"2026-07-28\"]}"))))))
        (_ (#expect false))))))
