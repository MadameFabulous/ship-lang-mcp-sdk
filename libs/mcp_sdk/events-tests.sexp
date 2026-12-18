(add
  (module EventTests
    (fn request () (returns (at (global) Protocol.Request))
      (CatalogTests.req "tools/call" (Std.Wire.Value.Object (Std.Map
        (=> "_meta" (Std.Wire.Value.Object (Std.Map
          (=> Logging.key (Std.Wire.Value.String "notice"))
          (=> Progress.key (Std.Wire.Value.String "")))))))))

    (fn update ((value Std.Float)) (returns (at (global) Events.Event))
      (Events.Event.Progress (Progress.Update .progress value)))

    (fn log ((level Logging.Level)) (returns (at (global) Events.Event))
      (Events.Event.Log (Logging.Message .level (Std.Clone.clone level) .data Std.Wire.Value.Null)))

    (test "the emission budget counts only delivered events and is scoped to one request"
      (let state (Events.start (request) true (~limit 3)))
      (#expect (Std.Option.is_none (Events.notification state (log Logging.Level.Info))))
      (#expect (== (Events.notification state (log Logging.Level.Notice))
        (Std.Option.Some (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"notice\",\"data\":null}}"))))
      (#expect (== (Events.notification state (update 0.25))
        (Std.Option.Some (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"\",\"progress\":0.25}}"))))
      (#expect (Std.Option.is_none (Events.notification state (update 0.25))))
      (#expect (Std.Option.is_none (Events.notification state (update 0.2))))
      (#expect (== (Events.notification state (update 0.5))
        (Std.Option.Some (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"\",\"progress\":0.5}}"))))
      (#expect (Std.Option.is_none (Events.notification state (log Logging.Level.Emergency))))
      (#expect (Std.Option.is_none (Events.notification state (update 1.0))))
      (let fresh (Events.start (request) false))
      (#expect (Std.Option.is_none (Events.notification fresh (log Logging.Level.Error))))
      (#expect (== (Events.notification fresh (update 0.0))
        (Std.Option.Some (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"\",\"progress\":0.0}}")))))

    (test "server registration rejects negative event budgets and keeps logging opt-in"
      (#expect (match (server (~tools [(ServerTests.identity_tool)]) (~name "a") (~version "1") (~max_events -1))
        ((error (:mcp.registry _)) true) (_ false)))
      (let plain (server (~tools [(ServerTests.identity_tool)]) (~name "a") (~version "1")))
      (#expect (Std.Bool.not (Std.Map.contains (.capabilities plain) "logging")))
      (let active (server (~tools [(ServerTests.identity_tool)]) (~name "b") (~version "1") (~logging true) (~max_events 10)))
      (#expect (Std.Map.contains (.capabilities active) "logging"))
      (#expect (== (.max_events active) 10)))

    (test "a typed client observer can select events for a single operation on a reused pipe"
      (let script (Std.Process.Script.of_entries [(Std.Process.Script.entry
        b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"job\",\"progress\":0.5}}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"warning\",\"data\":false}}\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\",\"content\":[]}}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"error\",\"data\":true}}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultType\":\"complete\",\"content\":[]}}\n"
        b"" 0)]))
      (let seen (type (at (global) (Std.Array.Buf Events.Event))) (Std.Array.Buf.new))
      (let observer (type (ClientEvents.Observer))
        (ClientEvents.Observer
          .select (fn ((req Protocol.Request))
            (if (== (Std.Wire.Value.get (.params req) "name") (Std.Option.Some (Std.Wire.Value.String "observed")))
              (Events.Options .level (Std.Option.Some Logging.Level.Warning) .token (Std.Option.Some (Std.Wire.Value.String "job")))
              (Events.Options)))
          .receive (fn ((event Events.Event) (_raw Std.Wire.Value))
            (Std.Array.Buf.push seen (Std.Clone.clone event)))))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
          ((Std.Process.Memory script) Std.Process.Service))
        (Client.with_stdio (Std.Process.command "test-server") (~events observer)
          (~use (fn ((session (at (local) Client.Session)))
            (for (name ["observed" "quiet"])
              (let _ (Client.call_tool session ~name (~arguments (Std.Wire.Value.Object (Std.Map.empty))))))))))
      (#expect (== (Std.Array.Buf.take seen) [(update 0.5)
        (Events.Event.Log (Logging.Message .level Logging.Level.Warning .data (Std.Wire.Value.Bool false)))]))
      (let child (Std.Array.at (Std.Process.Script.spawned script) 0))
      (let lines (Std.String.split (Std.Option.with_default (Std.Bytes.to_utf8 (.stdin child)) (~default "")) (~on "\n")))
      (let fields (Std.Array.Buf.new))
      (for (i [0 1])
        (let msg (Std.Json.parse (Std.Array.at lines i)))
        (let params (ClientResult.field msg "params" .a Std.Wire.Value))
        (Std.Array.Buf.push fields (ClientResult.field params "_meta" .a Std.Wire.Value)))
      (let sent (Std.Array.Buf.take fields))
      (#expect (== (Std.Wire.Value.get (Std.Array.at sent 0) Progress.key) (Std.Option.Some (Std.Wire.Value.String "job"))))
      (#expect (== (Std.Wire.Value.get (Std.Array.at sent 0) Logging.key) (Std.Option.Some (Std.Wire.Value.String "warning"))))
      (#expect (Std.Option.is_none (Std.Wire.Value.get (Std.Array.at sent 1) Progress.key)))
      (#expect (Std.Option.is_none (Std.Wire.Value.get (Std.Array.at sent 1) Logging.key))))))
