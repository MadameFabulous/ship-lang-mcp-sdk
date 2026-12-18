(add
  (module StdioTests
    (fn run_memory
      ((srv (at (global) (Server Unit (effects)))) (input String) (max_bytes Int))
      (returns (at (global) (tuple Bool String))) (effects) (errors)
      (do
        (let clock (Std.Timer.Virtual.new))
        (provide ((console Std.Console.Captured Std.Console.Service)
            ((Std.Console.Stdin.Memory (Std.String.to_bytes input)) Std.Console.Stdin.Service)
            ((Std.Timer.Virtual.Clock clock))
            ((Std.Timer.Virtual.VirtualReactor clock)))
          (let too_long
            (match (Stdio.serve_serial srv () (~max_line_bytes max_bytes))
              (_ false)
              ((error :line_too_long) true)
              ((error _) (Std.Defect.panic "Unexpected serial transport error"))))
          (let out
            (match (Std.Bytes.to_utf8 (console.bytes))
              ((Std.Option.Some text) text)
              (Std.Option.None "")))
          (tuple too_long out))))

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

    (test "serve_serial enforces max_line_bytes and flushes earlier replies before failing"
      (let srv (server (~name "serial-test") (~version "1")))
      (let valid "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}")
      (let len (Std.String.byte_len valid))
      (let (tuple err_exact out_exact) (run_memory srv (++ valid "\n") len))
      (#expect (Std.Bool.not err_exact))
      (#expect (expect_discover_ok out_exact "serial-test"))
      (let (tuple err_crlf _) (run_memory srv (++ valid "\r\n") len))
      (#expect err_crlf)
      (let (tuple err_after out_after) (run_memory srv (++ (++ valid "\n") (++ valid "x\n")) len))
      (#expect err_after)
      (#expect (expect_discover_ok out_after "serial-test"))
      (let (tuple err_eof out_eof) (run_memory srv (++ valid "\r") (+ len 1)))
      (#expect (Std.Bool.not err_eof))
      (#expect (expect_discover_ok out_eof "serial-test"))
      (let (tuple err_empty out_empty) (run_memory srv "" 0))
      (#expect (Std.Bool.not err_empty))
      (#expect (== out_empty "")))

    (test "Stdio.TaskKey separates integer and string IDs in HashMap.Buf without JSON encoding"
      (let k_num (Stdio.task_key (Std.Wire.Value.Number "1")))
      (let k_str (Stdio.task_key (Std.Wire.Value.String "1")))
      (#expect (!= k_num k_str))
      (let table (type (Std.HashMap.Buf Stdio.TaskKey String)) (Std.HashMap.Buf.with_capacity 4))
      (Std.HashMap.Buf.put table (~key k_num) (~value "number"))
      (Std.HashMap.Buf.put table (~key k_str) (~value "string"))
      (#expect (== (Std.HashMap.Buf.len table) 2))
      (#expect (== (Std.HashMap.Buf.get table k_num) (Std.Option.Some "number")))
      (#expect (== (Std.HashMap.Buf.get table k_str) (Std.Option.Some "string")))
      (#expect (== (Std.HashMap.Buf.remove table k_num) (Std.Option.Some "number")))
      (#expect (Std.Bool.not (Std.HashMap.Buf.contains table k_num)))
      (#expect (Std.HashMap.Buf.contains table k_str)))

    (test "Stdio.take_line_and_next strips CRLF, handles empty lines, and scans next delimiter"
      (let buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push buf (Std.String.to_bytes "first\r\n\nsecond\n"))
      (let total (Std.Bytes.Buf.len buf))
      (let end0 (Stdio.find_nl buf total 0))
      (#expect (== end0 6))
      (let (tuple raw0 end1) (Stdio.take_line_and_next buf total 0 end0))
      (#expect (== (Std.Bytes.to_utf8 raw0) (Std.Option.Some "first")))
      (#expect (== end1 7))
      (let (tuple raw1 end2) (Stdio.take_line_and_next buf total 7 end1))
      (#expect (== (Std.Bytes.len raw1) 0))
      (#expect (== end2 14))
      (let (tuple raw2 end3) (Stdio.take_line_and_next buf total 8 end2))
      (#expect (== (Std.Bytes.to_utf8 raw2) (Std.Option.Some "second")))
      (#expect (== end3 -1)))

    (test "Stdio.OutBox rolls back partial :wire.encode output while flushing earlier complete frames"
      (provide ((console Std.Console.Captured Std.Console.Service))
        (let outbox (Stdio.OutBox .buf (Std.String.Buf.new (~capacity 256)) .flush_immediate false))
        (let ok_val (Std.Wire.Value.Object (Std.Map (=> "id" (Std.Wire.Value.Number "1")))))
        (let bad_val (Std.Wire.Value.Object (Std.Map
          (=> "id" (Std.Wire.Value.Number "2"))
          (=> "bad" (Std.Wire.Value.Number "not-a-number")))))
        (Stdio.send_value outbox ok_val false)
        (#expect (== (Std.Bytes.len (console.bytes)) 0))
        (let failed
          (match (Stdio.send_value outbox bad_val false)
            (_ false)
            ((error (:wire.encode _)) true)))
        (#expect failed)
        (#expect (Std.String.Buf.is_empty (.buf outbox)))
        (Stdio.flush_outbox outbox)
        (let out (match (Std.Bytes.to_utf8 (console.bytes))
          ((Std.Option.Some text) text)
          (Std.Option.None "")))
        (#expect (== out "{\"id\":1}\n"))))))
