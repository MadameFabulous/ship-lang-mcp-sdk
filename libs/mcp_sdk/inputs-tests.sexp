(add
  (module InputsTests
    (fn sample () (returns (at (global) Inputs.Request))
      (Inputs.Request.Sample (Sampling.text "Summarize this example" 40)))

    (fn consent () (returns (at (global) Inputs.Request))
      (Inputs.Request.Elicit (Elicitation.url "Review the request" "https://example.org/consent")))

    (test "one round can require distinct sampling, elicitation and roots capabilities"
      (let round (Inputs.Round .requests (Std.Map
        (=> "review" (sample)) (=> "workspaces" (Inputs.roots)) (=> "consent" (consent)))
        .state (Std.Option.Some "")))
      (let raw (Inputs.encode round))
      (#expect (== (Inputs.parse raw) round))
      (#expect (match (Inputs.parse (Std.Json.parse "{\"resultType\":\"complete\",\"requestState\":\"x\"}"))
        ((error (:mcp.params _)) true) (_ false)))
      (let need (Inputs.required round))
      (#expect (== need (Inputs.Support .sampling true .roots true .url true)))
      (let client (Inputs.Support .tools true .form true .url true .roots true))
      (let declared (Inputs.declared (Std.Wire.Value.Object (Std.Map
        (=> "_meta" (Client.metadata "test" "1" (~support client)))))))
      (#expect (Inputs.allows declared need))
      (#expect (Std.Bool.not (Inputs.allows (with declared .url false) need)))
      (#expect (Std.Bool.not (Inputs.allows need (with need .tools true))))
      (#expect (Std.Bool.not (Inputs.allows declared (with need .context true)))))

    (test "missing nested capabilities yield a structured error before invoking the application"
      (let round (Inputs.Round .requests (Std.Map (=> "approval" (consent)))))
      (let req (CatalogTests.req "tools/call" (Std.Json.parse
        "{\"_meta\":{\"io.modelcontextprotocol/clientCapabilities\":{\"elicitation\":{}}}}")))
      (let err (ClientResult.field (InputServer.response req round) "error" .a Std.Wire.Value))
      (#expect (== (ClientResult.field err "code" .a Int) -32021))
      (#expect (== (ClientResult.field err "data" .a Std.Wire.Value)
        (Std.Json.parse "{\"requiredCapabilities\":{\"elicitation\":{\"url\":{}}}}"))))

    (test "retry replaces stale inputs and preserves an empty state without invoking an answer handler"
      (let original (Std.Map (=> "name" (Std.Wire.Value.String "test"))
        (=> "requestState" (Std.Wire.Value.String "previous"))
        (=> "inputResponses" (Std.Wire.Value.Object (Std.Map.empty)))))
      (let handler (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((_key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (error (:mcp.client "Unexpected callback")))))
      (let retry (InputClient.retry handler original (Inputs.encode (Inputs.Round .state (Std.Option.Some "")))))
      (#expect (== (Std.Wire.Value.Object retry) (Std.Json.parse "{\"name\":\"test\",\"requestState\":\"\"}")))
      (let batch (Inputs.Round .requests (Std.Map (=> "a" (Inputs.roots)) (=> "z" (sample)))))
      (#expect (match (InputClient.retry handler original (Inputs.encode batch))
        ((error (:mcp.protocol _)) true) (_ false))))

    (test "only the expected answers reach the resumed handler and invalid state fails closed"
      (let round (Inputs.Round .requests (Std.Map (=> "work" (Inputs.roots))) .state (Std.Option.Some "valid")))
      (let req (CatalogTests.req "resources/read" (Std.Json.parse
        "{\"_meta\":{\"io.modelcontextprotocol/clientCapabilities\":{\"roots\":{}}},\"requestState\":\"valid\",\"inputResponses\":{\"work\":{\"roots\":[]},\"extra\":{\"action\":\"decline\"}}}")))
      (#expect (== (InputServer.collect req round) (Std.Option.Some (Std.Map (=> "work" (Roots.result []))))))
      (for (expected [Std.Option.None (Std.Option.Some "different")])
        (#expect (match (InputServer.collect req (with round .state expected))
          ((error (:mcp.params _)) true) (_ false)))))

    (test "the native client can fulfill an input then make a fresh unrelated request in one session"
      (let script (Std.Process.Script.of_entries [(Std.Process.Script.entry
        b"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"input_required\",\"inputRequests\":{\"ask\":{\"method\":\"roots/list\"}},\"requestState\":\"opaque\"}}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultType\":\"complete\",\"content\":[]}}\n{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"resultType\":\"complete\",\"content\":[]}}\n"
        b"" 0)]))
      (let handler (type (InputClient.Handler))
        (InputClient.Handler .support (Inputs.Support .roots true)
          .answer (fn ((_key String) (_input Inputs.Request)) (returns (at (global) Std.Wire.Value))
            (Roots.result [(Roots.Root .uri "file:///workspace")]))))
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)) ((Std.Timer.Virtual.VirtualReactor clock))
          ((Std.Process.Memory script) Std.Process.Service))
        (Client.with_stdio (Std.Process.command "test-server") (~inputs handler)
          (~use (fn ((session (at (local) Client.Session)))
            (do
              (for (name ["first" "second"])
                (let _ (Client.call_tool session ~name (~arguments (Std.Wire.Value.Object (Std.Map.empty))))))
              ())))))
      (let child (Std.Array.at (Std.Process.Script.spawned script) 0))
      (let sent (Std.String.split (Std.Option.with_default (Std.Bytes.to_utf8 (.stdin child)) (~default "")) (~on "\n")))
      (#expect (== (Std.Array.len sent) 4))
      (let retry (ClientResult.field (Std.Json.parse (Std.Array.at sent 1)) "params" .a Std.Wire.Value))
      (#expect (== (Inputs.state retry) (Std.Option.Some "opaque")))
      (#expect (== (Std.Wire.Value.get retry "inputResponses")
        (Std.Option.Some (Std.Json.parse "{\"ask\":{\"roots\":[{\"uri\":\"file:///workspace\"}]}}"))))
      (let next (ClientResult.field (Std.Json.parse (Std.Array.at sent 2)) "params" .a Std.Wire.Value))
      (#expect (== (Inputs.state next) Std.Option.None))
      (#expect (Std.Option.is_none (Std.Wire.Value.get next "inputResponses"))))))
