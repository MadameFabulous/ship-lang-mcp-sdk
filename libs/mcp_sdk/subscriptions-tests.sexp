(add
  (module SubscriptionsTests
    (fn parse_rejected ((raw Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Subscriptions.parse raw)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn decode_rejected ((raw Std.Wire.Value) (expected Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (match (Subscriptions.decode raw expected)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn must_parse ((raw Std.Wire.Value))
      (returns (at (global) Subscriptions.Filter)) (effects) (errors)
      (match (Subscriptions.parse raw)
        (filter filter)
        ((error (:mcp.params msg)) (Std.Defect.panic msg))))

    (fn must_decode ((raw Std.Wire.Value) (expected Std.Wire.Value))
      (returns (at (global) Subscriptions.Event)) (effects) (errors)
      (match (Subscriptions.decode raw expected)
        (event event)
        ((error (:mcp.protocol msg)) (Std.Defect.panic msg))))

    (fn wire_roundtrip ((value Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.encode value)
        (encoded
          (match (Std.Json.parse encoded)
            (parsed parsed)
            ((error _) (Std.Defect.panic "Failed to parse encoded JSON"))))
        ((error _) (Std.Defect.panic "Failed to encode JSON"))))

    (test "Filter defaults and params omit false flags, empty arrays, and _meta"
      (let empty (Subscriptions.Filter))
      (#expect (Std.Bool.not (.tools empty)))
      (#expect (Std.Bool.not (.resources empty)))
      (#expect (Std.Bool.not (.prompts empty)))
      (#expect (== (Std.Array.len (.uris empty)) 0))
      (#expect (== (Std.Array.len (.task_ids empty)) 0))
      (let empty_params (Subscriptions.params empty))
      (#expect (== empty_params (Std.Json.parse "{\"notifications\":{}}")))
      (#expect (== (Std.Wire.Value.get empty_params "_meta") Std.Option.None))

      (#expect
        (== (Subscriptions.params (Subscriptions.Filter .tools true))
          (Std.Json.parse "{\"notifications\":{\"toolsListChanged\":true}}")))
      (#expect
        (== (Subscriptions.params (Subscriptions.Filter .resources true))
          (Std.Json.parse "{\"notifications\":{\"resourcesListChanged\":true}}")))
      (#expect
        (== (Subscriptions.params (Subscriptions.Filter .prompts true))
          (Std.Json.parse "{\"notifications\":{\"promptsListChanged\":true}}")))
      (#expect
        (== (Subscriptions.params (Subscriptions.Filter .uris ["file:///project/config.json" "urn:example:item"]))
          (Std.Json.parse "{\"notifications\":{\"resourceSubscriptions\":[\"file:///project/config.json\",\"urn:example:item\"]}}")))
      (#expect
        (== (Subscriptions.params
              (Subscriptions.Filter .tools true .resources true .prompts true
                .uris ["file:///a" "file:///b" "file:///a"]))
          (Std.Json.parse
            "{\"notifications\":{\"toolsListChanged\":true,\"resourcesListChanged\":true,\"promptsListChanged\":true,\"resourceSubscriptions\":[\"file:///a\",\"file:///b\"]}}")))
      (#expect
        (== (Subscriptions.params
              (Subscriptions.Filter .task_ids ["task-2" "task-1" "task-2" "task-3"]))
          (Std.Json.parse
            "{\"notifications\":{\"taskIds\":[\"task-2\",\"task-1\",\"task-3\"]}}")))
      (#expect
        (== (Subscriptions.params
              (Subscriptions.Filter .tools true .uris ["file:///a"]
                .task_ids ["786512e2-9e0d-44bd-8f29-789f320fe840" "opaque/id:🚀" "786512e2-9e0d-44bd-8f29-789f320fe840"]))
          (Std.Json.parse
            "{\"notifications\":{\"toolsListChanged\":true,\"resourceSubscriptions\":[\"file:///a\"],\"taskIds\":[\"786512e2-9e0d-44bd-8f29-789f320fe840\",\"opaque/id:🚀\"]}}"))))

    (test "parse reads params.notifications, ignores _meta and extensions, and deduplicates URIs"
      (let spec_params
        (Std.Json.parse
          "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}},\"notifications\":{\"toolsListChanged\":true,\"resourceSubscriptions\":[\"file:///project/config.json\"]}}"))
      (#expect
        (== (must_parse spec_params)
          (Subscriptions.Filter .tools true .uris ["file:///project/config.json"])))

      (let explicit_false
        (Std.Json.parse
          "{\"notifications\":{\"toolsListChanged\":false,\"resourcesListChanged\":false,\"promptsListChanged\":false,\"resourceSubscriptions\":[],\"futureExtension\":true},\"extra\":1}"))
      (let parsed_empty (must_parse explicit_false))
      (#expect (== parsed_empty (Subscriptions.Filter)))
      (#expect (== (Subscriptions.params parsed_empty) (Std.Json.parse "{\"notifications\":{}}")))

      (let with_dups
        (Std.Json.parse
          "{\"notifications\":{\"promptsListChanged\":true,\"resourceSubscriptions\":[\"https://example.com/a\",\"urn:isbn:0451450523\",\"https://example.com/a\",\"custom+v1://[2001:db8::1]:8443/caf%C3%A9?k=v#top\"]}}"))
      (let parsed_dups (must_parse with_dups))
      (#expect
        (== parsed_dups
          (Subscriptions.Filter .prompts true
            .uris ["https://example.com/a" "urn:isbn:0451450523" "custom+v1://[2001:db8::1]:8443/caf%C3%A9?k=v#top"])))
      (#expect (== (must_parse (Subscriptions.params parsed_dups)) parsed_dups)))

    (test "parse rejects missing or malformed notifications and invalid resource URIs"
      (for (bad_json
        ["null" "true" "42" "\"str\"" "[]"
         "{}"
         "{\"_meta\":{}}"
         "{\"notifications\":null}"
         "{\"notifications\":true}"
         "{\"notifications\":42}"
         "{\"notifications\":\"bad\"}"
         "{\"notifications\":[]}"
         "{\"notifications\":{\"toolsListChanged\":null}}"
         "{\"notifications\":{\"toolsListChanged\":1}}"
         "{\"notifications\":{\"toolsListChanged\":\"true\"}}"
         "{\"notifications\":{\"toolsListChanged\":[]}}"
         "{\"notifications\":{\"resourcesListChanged\":\"false\"}}"
         "{\"notifications\":{\"resourcesListChanged\":{}}}"
         "{\"notifications\":{\"promptsListChanged\":0}}"
         "{\"notifications\":{\"promptsListChanged\":null}}"
         "{\"notifications\":{\"resourceSubscriptions\":null}}"
         "{\"notifications\":{\"resourceSubscriptions\":\"file:///a\"}}"
         "{\"notifications\":{\"resourceSubscriptions\":true}}"
         "{\"notifications\":{\"resourceSubscriptions\":{}}}"
         "{\"notifications\":{\"resourceSubscriptions\":[null]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[1]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[true]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[[]]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[{}]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"\"]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"relative/path\"]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"/leading/slash\"]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"//protocol-relative/a\"]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"file:///has space\"]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"test://host/{id}\"]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"test://host/bad%ZZ\"]}}"
         "{\"notifications\":{\"resourceSubscriptions\":[\"file:///ok\",\"bad/relative\"]}}"])
        (#expect (parse_rejected (Std.Json.parse bad_json)))))

    (test "allows enforces exact URI matching, list flags, and Acknowledged subset rules"
      (let empty (Subscriptions.Filter))
      (#expect (Subscriptions.allows empty (Subscriptions.Event.Acknowledged empty)))
      (#expect (Std.Bool.not (Subscriptions.allows empty Subscriptions.Event.ToolsChanged)))
      (#expect (Std.Bool.not (Subscriptions.allows empty Subscriptions.Event.ResourcesChanged)))
      (#expect (Std.Bool.not (Subscriptions.allows empty Subscriptions.Event.PromptsChanged)))
      (#expect (Std.Bool.not (Subscriptions.allows empty (Subscriptions.Event.Updated "file:///a"))))
      (#expect (Std.Bool.not (Subscriptions.allows empty (Subscriptions.Event.Acknowledged (Subscriptions.Filter .tools true)))))
      (#expect (Std.Bool.not (Subscriptions.allows empty (Subscriptions.Event.Acknowledged (Subscriptions.Filter .uris ["file:///a"])))))

      (let full
        (Subscriptions.Filter
          .tools true
          .resources false
          .prompts true
          .uris ["file:///project/config.json" "test://docs/readme"]))
      (#expect (Subscriptions.allows full Subscriptions.Event.ToolsChanged))
      (#expect (Std.Bool.not (Subscriptions.allows full Subscriptions.Event.ResourcesChanged)))
      (#expect (Subscriptions.allows full Subscriptions.Event.PromptsChanged))
      (#expect (Subscriptions.allows full (Subscriptions.Event.Updated "file:///project/config.json")))
      (#expect (Subscriptions.allows full (Subscriptions.Event.Updated "test://docs/readme")))
      (#expect (Std.Bool.not (Subscriptions.allows full (Subscriptions.Event.Updated "file:///project/config.json/sub"))))
      (#expect (Std.Bool.not (Subscriptions.allows full (Subscriptions.Event.Updated "file:///project"))))
      (#expect (Std.Bool.not (Subscriptions.allows full (Subscriptions.Event.Updated "file:///project/config.json?v=1"))))
      (#expect (Std.Bool.not (Subscriptions.allows full (Subscriptions.Event.Updated "file:///project/config.json#top"))))
      (#expect (Std.Bool.not (Subscriptions.allows full (Subscriptions.Event.Updated "file:///other"))))

      (#expect (Subscriptions.allows full (Subscriptions.Event.Acknowledged empty)))
      (#expect (Subscriptions.allows full (Subscriptions.Event.Acknowledged full)))
      (#expect (Subscriptions.allows full (Subscriptions.Event.Acknowledged (Subscriptions.Filter .tools true))))
      (#expect
        (Subscriptions.allows full
          (Subscriptions.Event.Acknowledged
            (Subscriptions.Filter .prompts true .uris ["test://docs/readme" "file:///project/config.json"]))))
      (#expect
        (Std.Bool.not
          (Subscriptions.allows full
            (Subscriptions.Event.Acknowledged (Subscriptions.Filter .resources true)))))
      (#expect
        (Std.Bool.not
          (Subscriptions.allows full
            (Subscriptions.Event.Acknowledged (Subscriptions.Filter .tools true .uris ["file:///project/config.json" "file:///extra"])))))
      (#expect
        (Std.Bool.not
          (Subscriptions.allows full
            (Subscriptions.Event.Acknowledged (Subscriptions.Filter .uris ["file:///project/config.json/child"])))))

      (let only_resources (Subscriptions.Filter .resources true))
      (#expect (Subscriptions.allows only_resources Subscriptions.Event.ResourcesChanged))
      (#expect (Std.Bool.not (Subscriptions.allows only_resources Subscriptions.Event.ToolsChanged)))
      (#expect (Std.Bool.not (Subscriptions.allows only_resources Subscriptions.Event.PromptsChanged))))

    (test "notification builds exact JSON-RPC envelopes and round-trips through decode across ID types"
      (let events
        [(Subscriptions.Event.Acknowledged (Subscriptions.Filter))
         (Subscriptions.Event.Acknowledged
           (Subscriptions.Filter .tools true .uris ["file:///project/config.json"]))
         (Subscriptions.Event.Acknowledged
           (Subscriptions.Filter .tools true .resources true .prompts true .uris ["urn:a" "urn:b"]))
         Subscriptions.Event.ToolsChanged
         Subscriptions.Event.ResourcesChanged
         Subscriptions.Event.PromptsChanged
         (Subscriptions.Event.Updated "file:///project/config.json")])
      (for (id_json ["0" "1" "-42" "9007199254740993" "\"\"" "\"1\"" "\"sub-🚀\""])
        (let id (Std.Json.parse id_json))
        (for (event events)
          (let wire (Subscriptions.notification id event))
          (#expect (== (Std.Wire.Value.get wire "id") Std.Option.None))
          (#expect (== (Std.Wire.Value.get wire "jsonrpc") (Std.Option.Some (Std.Wire.Value.String "2.0"))))
          (let reparsed (wire_roundtrip wire))
          (#expect (== (must_decode reparsed id) event))))

      (#expect
        (== (Subscriptions.notification (Std.Wire.Value.Number "1")
              (Subscriptions.Event.Acknowledged
                (Subscriptions.Filter .tools true .uris ["file:///project/config.json"])))
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"toolsListChanged\":true,\"resourceSubscriptions\":[\"file:///project/config.json\"]}}}")))
      (#expect
        (== (Subscriptions.notification (Std.Wire.Value.Number "1") Subscriptions.Event.ToolsChanged)
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}")))
      (#expect
        (== (Subscriptions.notification (Std.Wire.Value.Number "1") Subscriptions.Event.ResourcesChanged)
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}")))
      (#expect
        (== (Subscriptions.notification (Std.Wire.Value.Number "1") Subscriptions.Event.PromptsChanged)
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/prompts/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}")))
      (#expect
        (== (Subscriptions.notification (Std.Wire.Value.Number "1")
              (Subscriptions.Event.Updated "file:///project/config.json"))
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"uri\":\"file:///project/config.json\"}}"))))

    (test "decode allows extra _meta extension fields and explicit false flags in acknowledged"
      (let id (Std.Wire.Value.String "sub-9"))
      (let with_extra_meta
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\"sub-9\",\"custom/trace\":\"abc\"}}}"))
      (#expect (== (must_decode with_extra_meta id) Subscriptions.Event.ToolsChanged))

      (let ack_false
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\"sub-9\"},\"notifications\":{\"toolsListChanged\":false,\"resourceSubscriptions\":[\"file:///x\",\"file:///x\"]}}}"))
      (#expect
        (== (must_decode ack_false id)
          (Subscriptions.Event.Acknowledged (Subscriptions.Filter .uris ["file:///x"])))))

    (test "decode enforces strict typed subscriptionId correlation"
      (let int_note (Subscriptions.notification (Std.Wire.Value.Number "1") Subscriptions.Event.ToolsChanged))
      (let str_note (Subscriptions.notification (Std.Wire.Value.String "1") Subscriptions.Event.ToolsChanged))
      (#expect
        (match (Subscriptions.decode int_note (Std.Wire.Value.String "1"))
          ((error (:mcp.protocol msg)) (== msg "Mismatched subscriptionId: expected \"1\", got 1"))
          (_ false)))
      (#expect
        (match (Subscriptions.decode str_note (Std.Wire.Value.Number "1"))
          ((error (:mcp.protocol msg)) (== msg "Mismatched subscriptionId: expected 1, got \"1\""))
          (_ false)))
      (#expect (decode_rejected int_note (Std.Wire.Value.Number "2")))
      (#expect (decode_rejected str_note (Std.Wire.Value.String "2")))
      (#expect
        (decode_rejected
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":-0}}}")
          (Std.Wire.Value.Number "0")))

      (for (bad_id ["null" "true" "1.5" "1.0" "1e2" "[]" "{}"])
        (let raw
          (Std.Json.parse
            (interpolate
              "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":"
              (hole bad_id) "}}}")))
        (#expect (decode_rejected raw (Std.Wire.Value.Number "1"))))

      (for (bad_expected
        [Std.Wire.Value.Null (Std.Wire.Value.Bool true)
         (Std.Wire.Value.Number "1.5") (Std.Wire.Value.Number "1.0")
         (Std.Wire.Value.Number "1e2") (Std.Wire.Value.Number "01")
         (Std.Wire.Value.Array (Std.Array.empty))
         (Std.Wire.Value.Object (Std.Map.empty))])
        (#expect (decode_rejected int_note bad_expected))))

    (test "decode rejects malformed envelopes, unknown methods, and invalid payloads"
      (let id (Std.Wire.Value.Number "1"))
      (for (bad_json
        ["null" "true" "42" "\"msg\"" "[]"
         "{}"
         "{\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"1.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":2.0,\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}},\"result\":{}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}},\"error\":{\"code\":-1,\"message\":\"x\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":123,\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":null}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":[]}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":null}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":[]}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"requestId\":1}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/unknown\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"subscriptions/listen\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":null}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"toolsListChanged\":\"yes\"}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"resourceSubscriptions\":[\"not-a-uri\"]}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"uri\":null}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"uri\":123}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"uri\":\"\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"uri\":\"relative/path\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"uri\":\"file:///bad space\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"uri\":\"test://host/{id}\"}}"])
        (#expect (decode_rejected (Std.Json.parse bad_json) id))))

    (test "finish builds final completion response envelope with matching subscriptionId"
      (for (id_json ["0" "1" "-42" "9007199254740993" "\"\"" "\"sub-1\"" "\"sub-🚀\""])
        (let id (Std.Json.parse id_json))
        (let expected
          (Std.Json.parse
            (interpolate
              "{\"jsonrpc\":\"2.0\",\"id\":" (hole id_json)
              ",\"result\":{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":"
              (hole id_json) "}}}")))
        (let reply (Subscriptions.finish id))
        (#expect (== reply expected))
        (#expect (== (wire_roundtrip reply) expected))))

    (test "parse handles taskIds with opaque nonempty strings, dedup order, empty array, and mixed filters"
      (let task_only
        (Std.Json.parse
          "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}},\"notifications\":{\"taskIds\":[\"task-b\",\"786512e2-9e0d-44bd-8f29-789f320fe840\",\"task-b\",\"1.sig_abc-XYZ/🚀\",\"task-a\"]}}"))
      (let parsed_tasks (must_parse task_only))
      (#expect
        (== parsed_tasks
          (Subscriptions.Filter .task_ids ["task-b" "786512e2-9e0d-44bd-8f29-789f320fe840" "1.sig_abc-XYZ/🚀" "task-a"])))
      (#expect (== (must_parse (Subscriptions.params parsed_tasks)) parsed_tasks))

      (let mixed
        (Std.Json.parse
          "{\"notifications\":{\"toolsListChanged\":true,\"resourcesListChanged\":false,\"promptsListChanged\":true,\"resourceSubscriptions\":[\"file:///a\"],\"taskIds\":[\"t-1\",\"t-2\",\"t-1\"],\"futureExt\":42}}"))
      (let parsed_mixed (must_parse mixed))
      (#expect
        (== parsed_mixed
          (Subscriptions.Filter .tools true .prompts true .uris ["file:///a"] .task_ids ["t-1" "t-2"])))
      (#expect (== (must_parse (Subscriptions.params parsed_mixed)) parsed_mixed))

      (let empty_tasks (must_parse (Std.Json.parse "{\"notifications\":{\"taskIds\":[]}}")))
      (#expect (== empty_tasks (Subscriptions.Filter)))
      (#expect (== (Subscriptions.params empty_tasks) (Std.Json.parse "{\"notifications\":{}}")))

      (for (bad_json
        ["{\"notifications\":{\"taskIds\":null}}"
         "{\"notifications\":{\"taskIds\":\"t-1\"}}"
         "{\"notifications\":{\"taskIds\":true}}"
         "{\"notifications\":{\"taskIds\":42}}"
         "{\"notifications\":{\"taskIds\":{}}}"
         "{\"notifications\":{\"taskIds\":[null]}}"
         "{\"notifications\":{\"taskIds\":[1]}}"
         "{\"notifications\":{\"taskIds\":[true]}}"
         "{\"notifications\":{\"taskIds\":[[]]}}"
         "{\"notifications\":{\"taskIds\":[{}]}}"
         "{\"notifications\":{\"taskIds\":[\"\"]}}"
         "{\"notifications\":{\"taskIds\":[\"ok\",\"\"]}}"])
        (#expect (parse_rejected (Std.Json.parse bad_json)))))

    (test "allows enforces exact taskId matching, subset acks, and prevents unsolicited task IDs"
      (let t1
        (Std.Json.parse
          "{\"taskId\":\"task-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"))
      (let t2
        (Std.Json.parse
          "{\"taskId\":\"task-2\",\"status\":\"cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":null}"))
      (let t1_prefix
        (Std.Json.parse
          "{\"taskId\":\"task-1/sub\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"))
      (let t_empty
        (Std.Json.parse
          "{\"taskId\":\"\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}"))

      (let empty (Subscriptions.Filter))
      (#expect (Std.Bool.not (Subscriptions.allows empty (Subscriptions.Event.Task t1))))
      (#expect (Std.Bool.not (Subscriptions.allows empty (Subscriptions.Event.Acknowledged (Subscriptions.Filter .task_ids ["task-1"])))))

      (let tools_only (Subscriptions.Filter .tools true))
      (#expect (Std.Bool.not (Subscriptions.allows tools_only (Subscriptions.Event.Task t1))))
      (#expect (Std.Bool.not (Subscriptions.allows tools_only (Subscriptions.Event.Acknowledged (Subscriptions.Filter .tools true .task_ids ["task-1"])))))

      (let mixed (Subscriptions.Filter .tools true .uris ["file:///a"] .task_ids ["task-1" "task-2"]))
      (#expect (Subscriptions.allows mixed Subscriptions.Event.ToolsChanged))
      (#expect (Subscriptions.allows mixed (Subscriptions.Event.Updated "file:///a")))
      (#expect (Subscriptions.allows mixed (Subscriptions.Event.Task t1)))
      (#expect (Subscriptions.allows mixed (Subscriptions.Event.Task t2)))
      (#expect (Std.Bool.not (Subscriptions.allows mixed (Subscriptions.Event.Task t1_prefix))))
      (#expect (Std.Bool.not (Subscriptions.allows mixed (Subscriptions.Event.Task t_empty))))
      (#expect (Std.Bool.not (Subscriptions.allows mixed (Subscriptions.Event.Task (Std.Json.parse "{}")))))
      (#expect (Std.Bool.not (Subscriptions.allows mixed (Subscriptions.Event.Task Std.Wire.Value.Null))))
      (#expect (Std.Bool.not (Subscriptions.allows (Subscriptions.Filter .task_ids [""]) (Subscriptions.Event.Task t_empty))))

      (#expect (Subscriptions.allows mixed (Subscriptions.Event.Acknowledged empty)))
      (#expect (Subscriptions.allows mixed (Subscriptions.Event.Acknowledged (Subscriptions.Filter .task_ids ["task-2"]))))
      (#expect (Subscriptions.allows mixed (Subscriptions.Event.Acknowledged (Subscriptions.Filter .tools true .task_ids ["task-2" "task-1"]))))
      (#expect
        (Std.Bool.not
          (Subscriptions.allows mixed
            (Subscriptions.Event.Acknowledged (Subscriptions.Filter .task_ids ["task-1" "task-unsolicited"])))))
      (#expect
        (Std.Bool.not
          (Subscriptions.allows mixed
            (Subscriptions.Event.Acknowledged (Subscriptions.Filter .task_ids [""]))))))

    (test "Event.Task emits notifications/tasks with flat DetailedTask and round-trips across statuses and ID types"
      (let tasks
        [(Std.Json.parse
           "{\"taskId\":\"t-work\",\"status\":\"working\",\"statusMessage\":\"Running\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":5000,\"vendor/ext\":\"keep\"}")
         (Std.Json.parse
           "{\"taskId\":\"t-input\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":3600000,\"inputRequests\":{\"ask\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"form\",\"message\":\"Enter name\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}}},\"roots\":{\"method\":\"roots/list\"}}}")
         (Std.Json.parse
           "{\"taskId\":\"t-done\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:50:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":5000,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Operation completed successfully.\"}],\"isError\":false}}")
         (Std.Json.parse
           "{\"taskId\":\"t-fail\",\"status\":\"failed\",\"statusMessage\":\"Upstream failure\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:40:00Z\",\"ttlMs\":null,\"error\":{\"code\":-32603,\"message\":\"API rate limit exceeded\",\"data\":{\"retryAfter\":5}}}")
         (Std.Json.parse
           "{\"taskId\":\"t-cancel\",\"status\":\"cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:35:00Z\",\"ttlMs\":0}")])

      (for (id_json ["0" "1" "-42" "9007199254740993" "\"\"" "\"1\"" "\"sub-🚀\""])
        (let id (Std.Json.parse id_json))
        (for (task tasks)
          (let event (Subscriptions.Event.Task task))
          (let wire (Subscriptions.notification id event))
          (#expect (== (Std.Wire.Value.get wire "method") (Std.Option.Some (Std.Wire.Value.String "notifications/tasks"))))
          (#expect (== (Std.Wire.Value.get wire "id") Std.Option.None))
          (let reparsed (wire_roundtrip wire))
          (let decoded (must_decode reparsed id))
          (#expect (== decoded event))
          (match decoded
            ((Subscriptions.Event.Task payload)
              (do
                (#expect (== (Std.Wire.Value.get payload "_meta") Std.Option.None))
                (#expect (== (Std.Wire.Value.get payload "resultType") Std.Option.None))))
            (_ (Std.Defect.panic "Expected Subscriptions.Event.Task")))))

      (let id (Std.Wire.Value.Number "7"))
      (let exact_task (Std.Array.at tasks 2))
      (#expect
        (== (Subscriptions.notification id (Subscriptions.Event.Task exact_task))
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":7},\"taskId\":\"t-done\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:50:00Z\",\"ttlMs\":60000,\"pollIntervalMs\":5000,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Operation completed successfully.\"}],\"isError\":false}}}")))

      (let dirty_task
        (Std.Json.parse
          "{\"_meta\":{\"stale\":true},\"resultType\":\"complete\",\"taskId\":\"t-clean\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":1000}"))
      (let clean_wire (Subscriptions.notification id (Subscriptions.Event.Task dirty_task)))
      (#expect
        (== (must_decode (wire_roundtrip clean_wire) id)
          (Subscriptions.Event.Task
            (Std.Json.parse
              "{\"taskId\":\"t-clean\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":1000}"))))

      (let ack_with_tasks
        (Subscriptions.Event.Acknowledged
          (Subscriptions.Filter .tools true .task_ids ["t-1" "t-2"])))
      (#expect
        (== (Subscriptions.notification id ack_with_tasks)
          (Std.Json.parse
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":7},\"notifications\":{\"toolsListChanged\":true,\"taskIds\":[\"t-1\",\"t-2\"]}}}")))
      (#expect (== (must_decode (wire_roundtrip (Subscriptions.notification id ack_with_tasks)) id) ack_with_tasks)))

    (test "decode strips extra _meta on notifications/tasks, enforces strict ID correlation, and rejects invalid task notifications"
      (let id (Std.Wire.Value.String "sub-task"))
      (let with_extra_meta
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\"sub-task\",\"vendor/trace\":\"xyz\"},\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":null,\"vendor/custom\":99}}"))
      (#expect
        (== (must_decode with_extra_meta id)
          (Subscriptions.Event.Task
            (Std.Json.parse
              "{\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":null,\"vendor/custom\":99}"))))

      (let int_task_note
        (Std.Json.parse
          "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}}"))
      (#expect (decode_rejected int_task_note (Std.Wire.Value.String "1")))
      (#expect (decode_rejected int_task_note (Std.Wire.Value.Number "2")))

      (let num_id (Std.Wire.Value.Number "1"))
      (for (bad_json
        ["{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks/status\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"level\":\"info\",\"data\":\"hi\"}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"resultType\":\"complete\",\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"resultType\":\"task\",\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"\",\"status\":\"working\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"t-1\",\"status\":\"completed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"t-1\",\"status\":\"failed\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"error\":{\"code\":1.5,\"message\":\"bad\"}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"t-1\",\"status\":\"input_required\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"inputRequests\":{}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tasks\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"taskId\":\"t-1\",\"status\":\"cancelled\",\"createdAt\":\"2026-07-28T10:30:00Z\",\"lastUpdatedAt\":\"2026-07-28T10:31:00Z\",\"ttlMs\":60000,\"result\":{}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"taskIds\":[\"\"]}}}"
         "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"taskIds\":\"t-1\"}}}"])
        (#expect (decode_rejected (Std.Json.parse bad_json) num_id))))))
