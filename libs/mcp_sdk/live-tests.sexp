(add
  (module LiveTests
    (test "change capabilities are opt-in, including a temporarily empty catalog"
      (let hub (Changes.hub (~tools true) (~resources true) (~prompts true)))
      (let registry (server (~name "live") (~version "1") (~changes hub) (~tools [(ServerTests.identity_tool)])))
      (let caps (.capabilities registry))
      (#expect (== (method caps "subscriptions/listen") Method.Listen))
      (#expect (== (method caps "completion/complete") Method.Unknown))
      (for (key ["tools" "resources" "prompts"])
        (#expect (== (Std.Map.get caps key)
          (Std.Option.Some (Std.Json.parse "{\"listChanged\":true}")))))
      (#expect (== (method (Std.Map.empty) "subscriptions/listen") Method.Unknown)))

    (fn publish_to_two ((hub (at (global) Changes.Hub))) (returns Bool) (effects) (errors)
      (do
        (let requested (Subscriptions.Filter .tools true .resources true .prompts true .uris ["test://a" "test://b"]))
        (let first (Changes.register hub (Changes.agree hub requested)))
        (let second (Changes.register hub (Subscriptions.Filter .resources true)))
        (Changes.publish hub Subscriptions.Event.ToolsChanged)
        (Changes.publish hub Subscriptions.Event.ResourcesChanged)
        (Changes.publish hub (Subscriptions.Event.Updated "test://b"))
        (Changes.publish hub Subscriptions.Event.PromptsChanged)
        (Changes.publish hub (Subscriptions.Event.Updated "test://a"))
        (Changes.close hub)
        (Changes.publish hub Subscriptions.Event.ToolsChanged)
        (&& (== (Changes.drain (.listener first))
              [Subscriptions.Event.ToolsChanged Subscriptions.Event.ResourcesChanged
               Subscriptions.Event.PromptsChanged (Subscriptions.Event.Updated "test://a")])
          (&& (== (Changes.drain (.listener second)) [Subscriptions.Event.ResourcesChanged])
              (.closed (.listener first))))))

    (test "filters isolate listeners, preserve event order and release registrations on exit"
      (let hub (Changes.hub (~tools true) (~resources true) (~prompts true)
        (~accept (fn ((uri String)) (== uri "test://a")))))
      (#expect (publish_to_two hub))
      (#expect (Std.Map.is_empty (.listeners hub))))

    (test "overflow closes only the slow subscription and bounds pending messages"
      (let hub (Changes.hub (~tools true) (~prompts true)))
      (let slow (Changes.register hub (Subscriptions.Filter .tools true)))
      (let other (Changes.register hub (Subscriptions.Filter .prompts true)))
      (let (mut n) 0)
      (while (< n 70)
        (Changes.publish hub Subscriptions.Event.ToolsChanged)
        (set n (+ n 1)))
      (#expect (.overflow (.listener slow)))
      (#expect (== (Std.Array.len (Changes.drain (.listener slow))) 64))
      (#expect (Std.Bool.not (.closed (.listener other)))))

    (test "completion request budget resets with the next monotonic second"
      (let budget (CompletionLimit .maximum 2))
      (#expect (admit budget 1))
      (#expect (admit budget 2))
      (#expect (Std.Bool.not (admit budget 999999999)))
      (#expect (admit budget 1000000000))
      (#expect (match (server (~name "bad") (~version "1") (~tools [(ServerTests.identity_tool)]) (~page_size 0))
        ((error (:mcp.registry _)) true) (_ false))))

    (test "completion handlers are scoped to the registered template and private errors stay local"
      (let registry (server (~name "live") (~version "1") (~templates [(CatalogTests.template)])
        (~completions (fn ((q Completions.Query) (ctx String))
          (returns (at (global) Completions.Suggestions)) (errors (:mcp.internal String))
          (if (== (.value q) "fail")
            (error (:mcp.internal "private"))
            (Completions.match_prefix [ctx] (.value q)))))))
      (let q (Completions.Query .reference (Completions.Reference.Resource "test://data/{id}") .name "id" .value "sh"))
      (let got (suggest registry (Completions.params q) "ship"))
      (#expect (== (.values got) ["ship"]))
      (let bad (Completions.params (with q .value "fail")))
      (let response (dispatch registry (CatalogTests.req "completion/complete" bad) "secret"))
      (#expect (== response (Std.Json.parse
        "{\"id\":1,\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"Completion failed\"}}"))))

    (test "subscriptions reject early, duplicate and unacknowledged events"
      (let requested (Subscriptions.Filter .tools true .resources true))
      (let state (ClientStream.State .requested requested))
      (let ack (Subscriptions.Event.Acknowledged (Subscriptions.Filter .tools true)))
      (#expect (match (ClientStream.accept state Subscriptions.Event.ToolsChanged)
        ((error (:mcp.protocol _)) true) (_ false)))
      (ClientStream.accept state ack)
      (ClientStream.accept state Subscriptions.Event.ToolsChanged)
      (for (bad [ack Subscriptions.Event.ResourcesChanged])
        (#expect (match (ClientStream.accept state bad)
          ((error (:mcp.protocol _)) true) (_ false)))))))
