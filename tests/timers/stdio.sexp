(mount Std)
(mount Mcp)
(mount JsonSchema)
(mount McpSdk)
(open McpSdk)

(add
  (module StdioConcurrentTests
    (doc "Concurrent Stdio.serve and Stdio.serve_events run inside Std.Fiber.Scope, which Ship runs natively.")

    (type EchoInput (meta (JsonSchema.Schema true)) (record (.text String)))

    (fn echo ((input EchoInput) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult.text (.text input)))

    (fn echo_events ((input EchoInput) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
      (effects Events.Emit)
      (do
        (Events.progress 0.0 (~total 1.0) (~message "start"))
        (Events.log Logging.Level.Info (Std.Wire.Value.String "mid") (~logger "stdio-test"))
        (Events.progress 1.0 (~total 1.0) (~message "done"))
        (Mcp.ToolResult.text (.text input))))

    (fn bad_encode ((_input Mcp.NoArgs) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult
        .content [(Mcp.Content.Text .text "partial")]
        .structured_content (Std.Option.Some (Std.Wire.Value.Number "not-a-number"))
        .is_error false))

    (fn run_concurrent
      ((srv (at (global) (Server Unit (effects)))) (input String) (max_in_flight Int) (max_bytes Int))
      (returns (at (global) (tuple String String))) (effects) (errors)
      (do
        (let clock (Std.Timer.Virtual.new))
        (provide ((console Std.Console.Captured Std.Console.Service)
            ((Std.Console.Stdin.Memory (Std.String.to_bytes input)) Std.Console.Stdin.Service)
            ((Std.Timer.Virtual.Clock clock))
            ((Std.Timer.Virtual.VirtualReactor clock)))
          (let status
            (match (Stdio.serve srv () ~max_in_flight (~max_line_bytes max_bytes))
              (_ "ok")
              ((error :line_too_long) "line_too_long")
              ((error (:wire.encode _)) "wire_encode")
              ((error _) "io")))
          (let out
            (match (Std.Bytes.to_utf8 (console.bytes))
              ((Std.Option.Some text) text)
              (Std.Option.None "")))
          (tuple status out))))

    (fn run_events
      ((srv (at (global) (Server Unit (effects Events.Emit)))) (input String) (max_in_flight Int) (max_bytes Int))
      (returns (at (global) (tuple String String))) (effects) (errors)
      (do
        (let clock (Std.Timer.Virtual.new))
        (provide ((console Std.Console.Captured Std.Console.Service)
            ((Std.Console.Stdin.Memory (Std.String.to_bytes input)) Std.Console.Stdin.Service)
            ((Std.Timer.Virtual.Clock clock))
            ((Std.Timer.Virtual.VirtualReactor clock)))
          (let status
            (match (Stdio.serve_events srv () ~max_in_flight (~max_line_bytes max_bytes))
              (_ "ok")
              ((error :line_too_long) "line_too_long")
              ((error (:wire.encode _)) "wire_encode")
              ((error _) "io")))
          (let out
            (match (Std.Bytes.to_utf8 (console.bytes))
              ((Std.Option.Some text) text)
              (Std.Option.None "")))
          (tuple status out))))

    (fn discover_line ((id_json String)) (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":" (hole id_json)
        ",\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"))

    (fn call_echo_line ((id_json String) (text String) (?extra_meta String (= "")))
      (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":" (hole id_json)
        ",\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"" (hole text)
        "\"},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"" (hole Protocol.version)
        "\",\"io.modelcontextprotocol/clientCapabilities\":{}" (hole extra_meta) "}}}"))

    (fn cancel_line ((id_json String)) (returns (at (global) String)) (effects) (errors)
      (interpolate
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":"
        (hole id_json) "}}"))

    (fn parse_lines ((text String)) (returns (at (global) (Std.Array Std.Wire.Value))) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
        (for (line (Std.String.lines text))
          (if (Std.Bool.not (Std.String.is_empty line))
            (match (Std.Json.parse line)
              ((error _) (Std.Defect.panic (++ "Invalid JSON output line: " line)))
              (val (Std.Array.Buf.push out val)))))
        (Std.Array.Buf.take out)))

    (fn expect_discover_ok ((out String) (expected_name String)) (returns Bool) (effects) (errors)
      (do
        (let frames (parse_lines out))
        (if (!= (Std.Array.len frames) 1)
          false
          (do
            (let frame (Std.Array.at frames 0))
            (if (|| (!= (Std.Wire.Value.get frame "jsonrpc") (Std.Option.Some (Std.Wire.Value.String "2.0")))
                  (|| (!= (Std.Wire.Value.get frame "id") (Std.Option.Some (Std.Wire.Value.Number "1")))
                      (Std.Option.is_some (Std.Wire.Value.get frame "error"))))
              false
              (match (Std.Wire.Value.get frame "result")
                (Std.Option.None false)
                ((Std.Option.Some result)
                  (match (ClientResult.discovery result)
                    ((error _) false)
                    (disc
                      (match (.server_info disc)
                        ((Std.Option.Some info) (&& (== (.name info) expected_name) (== (.version info) "1")))
                        (Std.Option.None false)))))))))))

    (fn frame_call_text ((frame Std.Wire.Value)) (returns (at (global) (Std.Option String))) (effects) (errors)
      (if (|| (!= (Std.Wire.Value.get frame "jsonrpc") (Std.Option.Some (Std.Wire.Value.String "2.0")))
              (Std.Option.is_some (Std.Wire.Value.get frame "error")))
        Std.Option.None
        (match (Std.Wire.Value.get frame "result")
          (Std.Option.None Std.Option.None)
          ((Std.Option.Some result)
            (match (ClientResult.call result)
              ((error _) Std.Option.None)
              (call
                (if (|| (.is_error call) (!= (Std.Array.len (.content call)) 1))
                  Std.Option.None
                  (match (Std.Wire.Value.get (Std.Array.at (.content call) 0) "text")
                    ((Std.Option.Some (Std.Wire.Value.String text)) (Std.Option.Some text))
                    (_ Std.Option.None)))))))))

    (test "Stdio.serve enforces max_line_bytes, EOF without LF, and flush-before-error under Memory stdin"
      (let srv (server (~name "concurrent-test") (~version "1")))
      (let valid (discover_line "1"))
      (let len (Std.String.byte_len valid))
      (let (tuple st_exact out_exact) (run_concurrent srv (++ valid "\n") 4 len))
      (#expect (== st_exact "ok"))
      (#expect (expect_discover_ok out_exact "concurrent-test"))
      (let (tuple st_crlf _) (run_concurrent srv (++ valid "\r\n") 4 len))
      (#expect (== st_crlf "line_too_long"))
      (let (tuple st_after out_after) (run_concurrent srv (++ (++ valid "\n") (++ valid "x\n")) 4 len))
      (#expect (== st_after "line_too_long"))
      (#expect (expect_discover_ok out_after "concurrent-test"))
      (let (tuple st_eof out_eof) (run_concurrent srv (++ valid "\r") 4 (+ len 1)))
      (#expect (== st_eof "ok"))
      (#expect (expect_discover_ok out_eof "concurrent-test"))
      (let (tuple st_empty out_empty) (run_concurrent srv "" 4 0))
      (#expect (== st_empty "ok"))
      (#expect (== out_empty "")))

    (test "Stdio.serve separates 1 vs \"1\", rejects duplicate IDs, handles cancel+reuse, and drains > max_in_flight sync batches"
      (let srv (server (~name "batch-test") (~version "1")
        (~tools [(Mcp.tool (~name "echo") (~description "Echo") (~handle echo))])))
      ; 1 and "1" are distinct TaskKeys; duplicate 7 in the same burst gets -32600 while first 7 succeeds.
      (let burst (Std.String.join [
        (call_echo_line "1" "num-one")
        (call_echo_line "\"1\"" "str-one")
        (call_echo_line "7" "first-seven")
        (call_echo_line "7" "dup-seven")
        ""] (~sep "\n")))
      (let (tuple st out) (run_concurrent srv burst 8 16777216))
      (#expect (== st "ok"))
      (let frames (parse_lines out))
      (#expect (== (Std.Array.len frames) 4))
      (let (mut saw_num) false)
      (let (mut saw_str) false)
      (let (mut saw_seven_ok) false)
      (let (mut saw_seven_dup) false)
      (for (frame frames)
        (let id (Std.Wire.Value.get frame "id"))
        (if (== id (Std.Option.Some (Std.Wire.Value.Number "1")))
          (if (== (frame_call_text frame) (Std.Option.Some "num-one")) (set saw_num true)))
        (if (== id (Std.Option.Some (Std.Wire.Value.String "1")))
          (if (== (frame_call_text frame) (Std.Option.Some "str-one")) (set saw_str true)))
        (if (== id (Std.Option.Some (Std.Wire.Value.Number "7")))
          (match (Std.Wire.Value.get frame "error")
            ((Std.Option.Some err)
              (if (&& (Std.Option.is_none (Std.Wire.Value.get frame "result"))
                      (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32600"))))
                (set saw_seven_dup true)))
            (Std.Option.None
              (if (== (frame_call_text frame) (Std.Option.Some "first-seven")) (set saw_seven_ok true))))))
      (#expect saw_num)
      (#expect saw_str)
      (#expect saw_seven_ok)
      (#expect saw_seven_dup)
      ; Cancel and immediate reuse of the same ID in one pipelined batch suppresses the first and answers the second.
      (let cancel_reuse (Std.String.join [
        (call_echo_line "9" "cancelled-first")
        (cancel_line "9")
        (call_echo_line "9" "reused-second")
        ""] (~sep "\n")))
      (let (tuple st_cr out_cr) (run_concurrent srv cancel_reuse 4 16777216))
      (#expect (== st_cr "ok"))
      (let frames_cr (parse_lines out_cr))
      (#expect (== (Std.Array.len frames_cr) 1))
      (let cr_frame (Std.Array.at frames_cr 0))
      (#expect (== (Std.Wire.Value.get cr_frame "id") (Std.Option.Some (Std.Wire.Value.Number "9"))))
      (#expect (== (frame_call_text cr_frame) (Std.Option.Some "reused-second")))
      ; 5 pipelined synchronous calls with max_in_flight = 2 all succeed via yield-before-429.
      (let five (Std.String.join [
        (call_echo_line "10" "a")
        (call_echo_line "11" "b")
        (call_echo_line "12" "c")
        (call_echo_line "13" "d")
        (call_echo_line "14" "e")
        ""] (~sep "\n")))
      (let (tuple st5 out5) (run_concurrent srv five 2 16777216))
      (#expect (== st5 "ok"))
      (let frames5 (parse_lines out5))
      (#expect (== (Std.Array.len frames5) 5))
      (let seen5 (type (Std.Map.Buf String String)) (Std.Map.Buf.new))
      (for (frame frames5)
        (#expect (Std.Option.is_none (Std.Wire.Value.get frame "error")))
        (match (tuple (Std.Wire.Value.get frame "id") (frame_call_text frame))
          ((tuple (Std.Option.Some (Std.Wire.Value.Number id_str)) (Std.Option.Some text))
            (Std.Map.Buf.put seen5 (~key id_str) (~value text)))
          (_ (#expect false))))
      (let results5 (Std.Map.Buf.take seen5))
      (#expect (== (Std.Map.get results5 "10") (Std.Option.Some "a")))
      (#expect (== (Std.Map.get results5 "11") (Std.Option.Some "b")))
      (#expect (== (Std.Map.get results5 "12") (Std.Option.Some "c")))
      (#expect (== (Std.Map.get results5 "13") (Std.Option.Some "d")))
      (#expect (== (Std.Map.get results5 "14") (Std.Option.Some "e"))))

    (test "Stdio.serve preserves earlier replies without partial corruption on :wire.encode failure"
      (let srv (server (~name "encode-err-test") (~version "1")
        (~tools [
          (Mcp.tool (~name "echo") (~description "Echo") (~handle echo))
          (Mcp.tool (~name "bad") (~description "Bad encode") (~handle bad_encode))])))
      (let bad_call (interpolate
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"bad\",\"arguments\":{},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
        (hole Protocol.version) "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"))
      (let input (++ (call_echo_line "1" "good") (++ "\n" (++ bad_call "\n"))))
      (let (tuple st out) (run_concurrent srv input 4 16777216))
      (#expect (== st "wire_encode"))
      (let frames (parse_lines out))
      (#expect (== (Std.Array.len frames) 1))
      (let good_frame (Std.Array.at frames 0))
      (#expect (== (Std.Wire.Value.get good_frame "id") (Std.Option.Some (Std.Wire.Value.Number "1"))))
      (#expect (== (frame_call_text good_frame) (Std.Option.Some "good"))))

    (test "Stdio.serve_events flushes progress and log notifications before the final reply with no bleed"
      (let srv (server (~name "events-stdio-test") (~version "1") (~logging true)
        (~tools [(Mcp.tool (~name "echo") (~description "Echo with events") (~handle echo_events))])))
      (let with_events (call_echo_line "1" "hi"
        (~extra_meta ",\"progressToken\":\"p1\",\"io.modelcontextprotocol/logLevel\":\"info\"")))
      (let quiet (call_echo_line "2" "quiet"))
      (let (tuple st out) (run_events srv (++ with_events (++ "\n" (++ quiet "\n"))) 4 16777216))
      (#expect (== st "ok"))
      (let frames (parse_lines out))
      (#expect (== (Std.Array.len frames) 5))
      (#expect (== (Progress.decode (Std.Array.at frames 0) (Std.Wire.Value.String "p1"))
        (Progress.Update .progress 0.0 .total (Std.Option.Some 1.0) .message (Std.Option.Some "start"))))
      (#expect (== (Logging.decode (Std.Array.at frames 1))
        (Logging.Message .level Logging.Level.Info .data (Std.Wire.Value.String "mid") .logger (Std.Option.Some "stdio-test"))))
      (#expect (== (Progress.decode (Std.Array.at frames 2) (Std.Wire.Value.String "p1"))
        (Progress.Update .progress 1.0 .total (Std.Option.Some 1.0) .message (Std.Option.Some "done"))))
      (#expect (== (Std.Wire.Value.get (Std.Array.at frames 3) "id")
        (Std.Option.Some (Std.Wire.Value.Number "1"))))
      (#expect (== (frame_call_text (Std.Array.at frames 3)) (Std.Option.Some "hi")))
      (#expect (== (Std.Wire.Value.get (Std.Array.at frames 4) "id")
        (Std.Option.Some (Std.Wire.Value.Number "2"))))
      (#expect (== (frame_call_text (Std.Array.at frames 4)) (Std.Option.Some "quiet"))))))
