(mount Std)

(add
  (module ClientStreamTests
    (type Empty (record))

    (fn ack_json ((id Int)) (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":"
        (hole id)
        "},\"notifications\":{\"toolsListChanged\":true}}}"))

    (fn tools_changed_json ((id Int)) (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":"
        (hole id) "}}}"))

    (fn finish_json ((id Int)) (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":" (hole id)
        ",\"result\":{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":"
        (hole id) "}}}"))

    (fn cancelled_json ((id Int)) (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":"
        (hole id) "},\"requestId\":" (hole id) ",\"reason\":\"queue full\"}}"))

    (fn tool_ok_json ((id Int) (text String)) (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":" (hole id)
        ",\"result\":{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\""
        (hole text) "\"}]}}"))

    (fn lines_bytes ((lines (Std.Array String))) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (Std.Bytes.Buf.new))
        (for (line lines)
          (Std.Bytes.Buf.push buf (Std.String.to_bytes line))
          (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int 10)))
        (Std.Bytes.Buf.take buf)))

    (fn parse_stdin_lines ((raw Std.Bytes)) (returns (at (global) (Std.Array Std.Wire.Value))) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
        (let text (match (Std.Bytes.to_utf8 raw)
          ((Std.Option.Some s) s)
          (Std.Option.None (Std.Defect.panic "Invalid UTF-8 in stdin"))))
        (for (line (Std.String.split text (~on "\n")))
          (if (Std.Bool.not (Std.String.is_empty line))
            (match (Std.Json.parse line)
              (v (Std.Array.Buf.push out v))
              ((error _) (Std.Defect.panic (++ "Malformed JSON stdin line: " line))))))
        (Std.Array.Buf.take out)))

    (fn listen_count ((session (at (local) Client.Session)) (limit Int))
      (returns Int) (effects Client.Effects) (errors Client.Errors)
      (do
        (let (mut seen) 0)
        (match (Client.listen session (Subscriptions.Filter .tools true))
          ((effect (ClientStream.Deliver _ _) k)
            (do
              (set seen (+ seen 1))
              (resume k (< seen limit))))
          (_ seen))))

    (fn listen_all ((session (at (local) Client.Session)))
      (returns Int) (effects Client.Effects) (errors Client.Errors)
      (do
        (let (mut seen) 0)
        (match (Client.listen session (Subscriptions.Filter .tools true))
          ((effect (ClientStream.Deliver _ _) k)
            (do
              (set seen (+ seen 1))
              (resume k true)))
          (_ seen))))

    (fn run_bool
      ((stdout_lines (Std.Array String))
        (~use (at (local) (fn ((at (local) Client.Session)) Bool (effects Client.Effects) (errors Client.Errors)))))
      (returns (at (global) (tuple Bool (Std.Array Std.Wire.Value)))) (effects) (errors Client.Errors)
      (do
        (let script
          (Std.Process.Script.of_entries [
            (Std.Process.Script.entry (lines_bytes stdout_lines) b"" 0)]))
        (let clock (Std.Timer.Virtual.new))
        (let out
          (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
              ((Std.Process.Memory script) Std.Process.Service))
            (Client.with_stdio (Std.Process.command "test-server") (~use use))))
        (let child (Std.Array.at (Std.Process.Script.spawned script) 0))
        (tuple out (parse_stdin_lines (.stdin child)))))

    (fn text_content ((text String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "type" (Std.Wire.Value.String "text"))
          (=> "text" (Std.Wire.Value.String (Std.Clone.clone text))))))

    (fn cancel_then_call ((expected_text String))
      (returns (at (global) (fn ((at (local) Client.Session)) Bool (effects Client.Effects) (errors Client.Errors))))
      (effects) (errors)
      (fn ((session (at (local) Client.Session)))
        (do
          (let seen (listen_count session 1))
          (let call (Client.call_tool session (~name "ping") (~arguments (Empty))))
          (&& (== seen 1) (== (.content call) [(text_content expected_text)])))))

    (fn cancel_then_listen ((session (at (local) Client.Session)))
      (returns Bool) (effects Client.Effects) (errors Client.Errors)
      (do
        (let first (listen_count session 1))
        (let second (listen_all session))
        (&& (== first 1) (== second 2))))

    (fn cancel_twice_then_call ((session (at (local) Client.Session)))
      (returns Bool) (effects Client.Effects) (errors Client.Errors)
      (do
        (let a (listen_count session 1))
        (let b (listen_count session 1))
        (let call (Client.call_tool session (~name "ping") (~arguments (Empty))))
        (&& (&& (== a 1) (== b 1))
            (== (.content call) [(text_content "third")]))))

    (fn finish_then_call ((session (at (local) Client.Session)))
      (returns Bool) (effects Client.Effects) (errors Client.Errors)
      (do
        (let _ (listen_all session))
        (let _ (Client.call_tool session (~name "ping") (~arguments (Empty))))
        true))

    (fn expect_protocol_error
      ((stdout_lines (Std.Array String))
        (~use (at (local) (fn ((at (local) Client.Session)) Bool (effects Client.Effects) (errors Client.Errors)))))
      (returns Bool) (effects) (errors)
      (match (run_bool stdout_lines ~use)
        ((error (:mcp.protocol _)) true)
        ((error _) false)
        (_ false)))

    (test "HTTP subscription streams reject server-sent notifications/cancelled while stdio handles it"
      (let id (Std.Wire.Value.Number "1"))
      (let cancel_bytes (Std.String.to_bytes (cancelled_json 1)))
      (let http_state (ClientStream.State .requested (Subscriptions.Filter .tools true)))
      (#expect
        (match (ClientStream.decode http_state cancel_bytes id (~stdio false))
          ((effect (ClientStream.Deliver _ _) k) (resume k true))
          ((error (:mcp.protocol _)) true)
          (_ false)))
      (#expect (Std.Bool.not (.cancelled http_state)))

      ; Stdio accepts matching notifications/cancelled (even pre-ack) and marks cancelled.
      (let stdio_state (ClientStream.State .requested (Subscriptions.Filter .tools true)))
      (#expect
        (match (ClientStream.decode stdio_state cancel_bytes id (~stdio true))
          ((effect (ClientStream.Deliver _ _) k) (resume k true))
          ((Std.Option.Some Response.Incoming.Notification) (.cancelled stdio_state))
          (_ false)))

      ; Stdio ignores valid notifications/cancelled for other IDs (including wrong JSON type) without incrementing events.
      (let other_state (ClientStream.State .requested (Subscriptions.Filter .tools true)))
      (let wrong_type b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"1\"}}")
      (let other_id b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":99}}")
      (for (frame [wrong_type other_id])
        (#expect
          (match (ClientStream.decode other_state frame id (~stdio true))
            ((effect (ClientStream.Deliver _ _) k) (resume k true))
            (Std.Option.None (&& (Std.Bool.not (.cancelled other_state)) (== (.events other_state) 0)))
            (_ false))))

      ; Malformed notifications/cancelled is rejected on stdio.
      (for (bad [
          b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}"
          b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}"
          b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":null}}"
          b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1,\"reason\":42}}"
          b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1,\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":2}}}"
        ])
        (#expect
          (match (ClientStream.decode other_state bad id (~stdio true))
            ((effect (ClientStream.Deliver _ _) k) (resume k true))
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (test "Sse.feed_with with ClientStream.decode ignores non-message events and resets event field"
      (let id (Std.Wire.Value.Number "1"))
      (let state (ClientStream.State .requested (Subscriptions.Filter .tools true)))
      (let dec (Sse.decoder id (~max_bytes 4096)))
      (let (mut delivered) 0)
      (let raw
        (Std.String.to_bytes
          (interpolate
            "event: endpoint\ndata: /legacy\n\n"
            "event: custom\n\n"
            "data: " (hole (ack_json 1)) "\n\n"
            "event: ping\ndata: not-json\n\n"
            "data: " (hole (tools_changed_json 1)) "\n\n"
            "event: custom\ndata: " (hole (finish_json 1)) "\n\n"
            "data: " (hole (finish_json 1)) "\n\n")))
      (let res
        (match (Sse.feed_with dec raw (~consume (fn ((payload Std.Bytes)) (ClientStream.decode state payload id))))
          ((effect (ClientStream.Deliver _ _) k)
            (do
              (set delivered (+ delivered 1))
              (resume k true)))
          (done done)))
      (#expect (== delivered 2))
      (#expect (== res (Std.Option.Some (Response.Incoming.Success (Std.Json.parse
        "{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}"))))))

    (test "ClientPipe bounds remembered cancelled IDs in FIFO order and forgets exact IDs"
      (let script (Std.Process.Script.of_entries [(Std.Process.Script.entry b"" b"" 0)]))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
          ((Std.Process.Memory script) Std.Process.Service))
        (let child (Std.Process.spawn (Std.Process.command "test-server")))
        (let _guard (ClientPipe.Guard .child child))
        (let pipe (ClientPipe.Pipe .child child .deadline_ns 1000))
        (let (mut i) 1)
        (while (<= i (+ ClientPipe.max_cancelled_ids 5))
          (ClientPipe.remember_cancelled pipe (Std.Wire.Value.Number (Std.Int.to_string i)))
          (set i (+ i 1)))
        (#expect (== (Std.Array.len (.cancelled pipe)) ClientPipe.max_cancelled_ids))
        ; Oldest 5 entries (1..5) were evicted; entry 6 and newest are retained.
        (#expect (Std.Bool.not (ClientPipe.is_cancelled pipe (Std.Wire.Value.Number "1"))))
        (#expect (Std.Bool.not (ClientPipe.is_cancelled pipe (Std.Wire.Value.Number "5"))))
        (#expect (ClientPipe.is_cancelled pipe (Std.Wire.Value.Number "6")))
        (#expect (ClientPipe.is_cancelled pipe (Std.Wire.Value.Number (Std.Int.to_string (+ ClientPipe.max_cancelled_ids 5)))))
        ; Exact JSON type preserved: string "6" does not match integer 6.
        (#expect (Std.Bool.not (ClientPipe.is_cancelled pipe (Std.Wire.Value.String "6"))))
        ; Forget removes exact ID only.
        (ClientPipe.forget_cancelled pipe (Std.Wire.Value.Number "6"))
        (#expect (Std.Bool.not (ClientPipe.is_cancelled pipe (Std.Wire.Value.Number "6"))))
        (#expect (ClientPipe.is_cancelled pipe (Std.Wire.Value.Number "7")))))

    (test "stdio client recovers from queued late notifications and final reply after subscription cancel"
      ; Subscription 1 is cancelled on ack; server already queued a late update and late graceful completion for id 1
      ; before replying to tool call id 2.
      (let (tuple ok sent)
        (run_bool
          [(ack_json 1) (tools_changed_json 1) (finish_json 1) (tool_ok_json 2 "after-finish")]
          (~use (cancel_then_call "after-finish"))))
      (#expect ok)
      (#expect (== (Std.Array.len sent) 3))
      (#expect (== (Std.Wire.Value.get (Std.Array.at sent 0) "method")
        (Std.Option.Some (Std.Wire.Value.String "subscriptions/listen"))))
      (#expect (== (Std.Wire.Value.get (Std.Array.at sent 1) "method")
        (Std.Option.Some (Std.Wire.Value.String "notifications/cancelled"))))
      (#expect (== (Std.Wire.Value.get (Std.Array.at sent 2) "method")
        (Std.Option.Some (Std.Wire.Value.String "tools/call"))))

      ; Late RPC error response for cancelled subscription 1 is also skipped cleanly before tool call 2.
      (let (tuple err_ok _)
        (run_bool
          [
            (ack_json 1)
            (tools_changed_json 1)
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"closing\"}}"
            (tool_ok_json 2 "after-error")
          ]
          (~use (cancel_then_call "after-error"))))
      (#expect err_ok))

    (test "stdio second subscription tolerates late notifications and cancellation from prior cancelled subscription"
      ; Cancel sub 1 on ack; sub 2 receives late update(1) before ack(2), late update(1) after ack(2),
      ; and late notifications/cancelled(1) before update(2) and graceful finish(2).
      (let (tuple sub_ok _)
        (run_bool
          [
            (ack_json 1)
            (tools_changed_json 1)
            (ack_json 2)
            (tools_changed_json 1)
            (cancelled_json 1)
            (tools_changed_json 2)
            (finish_json 2)
          ]
          (~use cancel_then_listen)))
      (#expect sub_ok)

      ; Two sequentially cancelled subscriptions (1 and 2) with interleaved late frames before tool call 3.
      (let (tuple multi_ok _)
        (run_bool
          [
            (ack_json 1)
            (ack_json 2)
            (tools_changed_json 1)
            (tools_changed_json 2)
            (finish_json 1)
            (finish_json 2)
            (tool_ok_json 3 "third")
          ]
          (~use cancel_twice_then_call)))
      (#expect multi_ok))

    (test "stdio cancel correlation still rejects unrelated RPC IDs, wrong types, duplicates, and non-cancelled IDs"
      ; 1. Unrelated response ID (99) is rejected even when subscription 1 is cancelled.
      (#expect
        (expect_protocol_error
          [(ack_json 1) (tool_ok_json 99 "wrong-id") (tool_ok_json 2 "ok")]
          (~use (cancel_then_call "ok"))))

      ; 2. Wrong JSON ID type ("1" instead of integer 1) is rejected.
      (#expect
        (expect_protocol_error
          [
            (ack_json 1)
            "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\"1\"}}}"
            (tool_ok_json 2 "ok")
          ]
          (~use (cancel_then_call "ok"))))

      ; 3. Duplicate final reply for cancelled subscription 1 is rejected (first reply removes id 1).
      (#expect
        (expect_protocol_error
          [(ack_json 1) (finish_json 1) (finish_json 1) (tool_ok_json 2 "ok")]
          (~use (cancel_then_call "ok"))))

      ; 4. Late notification for 1 arriving AFTER final reply for 1 is rejected during sub 2.
      (#expect
        (expect_protocol_error
          [(ack_json 1) (finish_json 1) (tools_changed_json 1) (ack_json 2) (finish_json 2)]
          (~use cancel_then_listen)))

      ; 5. Gracefully finished (non-cancelled) subscription 1 ID reappearing later is rejected.
      (#expect
        (expect_protocol_error
          [(ack_json 1) (finish_json 1) (finish_json 1) (tool_ok_json 2 "ok")]
          (~use finish_then_call)))

      ; 6. Unrelated subscription notification ID (99) is rejected during sub 2.
      (#expect
        (expect_protocol_error
          [(ack_json 1) (tools_changed_json 99) (ack_json 2) (finish_json 2)]
          (~use cancel_then_listen))))

    (test "stdio bounds stale messages from a cancelled subscription"
      (let frames (type (Std.Array.Buf String)) (Std.Array.Buf.new))
      (Std.Array.Buf.push frames (ack_json 1))
      (let (mut i) 0)
      (while (<= i ClientPipe.max_stale_frames)
        (Std.Array.Buf.push frames (tools_changed_json 1))
        (set i (+ i 1)))
      (Std.Array.Buf.push frames (tool_ok_json 2 "unreachable"))
      (#expect
        (match (run_bool (Std.Array.Buf.take frames) (~use (cancel_then_call "unreachable")))
          ((error (:mcp.protocol msg)) (== msg "Too many stale messages from cancelled subscription"))
          ((error _) false)
          (_ false))))))
