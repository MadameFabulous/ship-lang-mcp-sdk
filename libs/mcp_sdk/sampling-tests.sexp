(add
  (module SamplingTests
    (fn expect_params_err ((value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Sampling.check value)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn expect_result_err ((params Std.Wire.Value) (result Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Sampling.check_result params result)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn weather_tool () (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Sampling.tool
        (~name "get_weather")
        (~description "Get current weather for a city")
        (~input_schema
          (Std.Wire.Value.Object
            (Std.Map
              (=> "type" (Std.Wire.Value.String "object"))
              (=> "properties"
                (Std.Wire.Value.Object
                  (Std.Map
                    (=> "city"
                      (Std.Wire.Value.Object
                        (Std.Map (=> "type" (Std.Wire.Value.String "string"))))))))
              (=> "required" (Std.Wire.Value.Array [(Std.Wire.Value.String "city")])))))))

    (test "text and reply build valid params and result objects without _meta"
      (let params (Sampling.text "What is the capital of France?" 100))
      (#expect
        (== params
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"What is the capital of France?\"}}],\"maxTokens\":100}")))
      (#expect (== (Sampling.check params) ()))
      (#expect (Std.Bool.not (Sampling.uses_tools params)))
      (#expect (Std.Bool.not (Sampling.uses_context params)))
      (#expect (Std.Bool.not (Sampling.uses_tools Std.Wire.Value.Null)))
      (#expect (Std.Bool.not (Sampling.uses_context Std.Wire.Value.Null)))

      (let res (Sampling.reply "claude-3-sonnet-20240307" "Paris."))
      (#expect
        (== res
          (Std.Json.parse
            "{\"role\":\"assistant\",\"content\":{\"type\":\"text\",\"text\":\"Paris.\"},\"model\":\"claude-3-sonnet-20240307\",\"stopReason\":\"endTurn\"}")))
      (#expect (== (Sampling.check_result params res) ()))

      (let parsed_req (Sampling.parse params))
      (#expect (== (.max_tokens parsed_req) 100))
      (#expect (== (Std.Array.len (.messages parsed_req)) 1))
      (#expect (== (.raw parsed_req) params))

      (let parsed_res (Sampling.parse_result params res))
      (#expect (== (.role parsed_res) Sampling.Role.Assistant))
      (#expect (== (.model parsed_res) "claude-3-sonnet-20240307"))
      (#expect (== (.stop_reason parsed_res) (Std.Option.Some "endTurn")))
      (#expect (== (Sampling.first_text parsed_res) (Std.Option.Some "Paris.")))
      (#expect (== (Std.Array.len (Sampling.tool_uses parsed_res)) 0))
      (#expect (== (.raw parsed_res) res)))

    (test "text, image, and audio content blocks validate in requests and results"
      (let multimodal
        (Sampling.request
          (~messages [
            (Sampling.message_blocks Sampling.Role.User [
              (Sampling.text_block "Describe the picture and clip")
              (Sampling.image_block (~data "AQID") (~mime_type "image/png"))
              (Sampling.audio_block (~data "AAECAw==") (~mime_type "audio/wav"))
            ])
          ])
          (~max_tokens 256)))
      (#expect (== (Sampling.check multimodal) ()))
      (let parsed (Sampling.parse multimodal))
      (let blocks (.content (Std.Array.at (.messages parsed) 0)))
      (#expect (== (Std.Array.len blocks) 3))
      (#expect
        (match (Std.Array.at blocks 1)
          ((Sampling.Content.Image img) (&& (== (.mime_type img) "image/png") (== (.data img) "AQID")))
          (_ false)))
      (#expect
        (match (Std.Array.at blocks 2)
          ((Sampling.Content.Audio aud) (&& (== (.mime_type aud) "audio/wav") (== (.data aud) "AAECAw==")))
          (_ false)))

      (let audio_res
        (Sampling.result
          (~model "audio-model")
          (~content (Sampling.audio_block (~data "AQID") (~mime_type "audio/mpeg")))))
      (#expect (== (Sampling.check_result multimodal audio_res) ()))
      (#expect (== (Sampling.first_text (Sampling.parse_result multimodal audio_res)) Std.Option.None))

      (let annotated
        (Std.Json.parse
          "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"audience\":[\"user\",\"assistant\"],\"priority\":0.75,\"lastModified\":\"2026-07-28T00:00:00Z\"}}}],\"maxTokens\":32}"))
      (#expect (== (Sampling.check annotated) ()))

      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"image\",\"data\":\"not-base64!!!\",\"mimeType\":\"image/png\"}}],\"maxTokens\":32}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"audio\",\"data\":\"AQID\",\"mimeType\":\"not-a-mime\"}}],\"maxTokens\":32}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a\"}}],\"maxTokens\":32}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":[]}],\"maxTokens\":32}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"priority\":1.5}}}],\"maxTokens\":32}"))))

    (test "modelPreferences, sampling parameters, and capability gating helpers"
      (let full
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "Summarize"))])
          (~max_tokens 512)
          (~model_preferences
            (Sampling.model_preferences
              (~hints ["claude-3-sonnet" "claude"])
              (~cost 0.3)
              (~speed 0.5)
              (~intelligence 0.8)))
          (~system_prompt "Be concise.")
          (~include_context Sampling.IncludeContext.ThisServer)
          (~temperature 0.1)
          (~stop_sequences ["DONE" "END"])
          (~metadata (Std.Map (=> "providerFlag" (Std.Wire.Value.Bool true))))))
      (#expect (== (Sampling.check full) ()))
      (#expect (Std.Bool.not (Sampling.uses_tools full)))
      (#expect (Sampling.uses_context full))

      (let parsed (Sampling.parse full))
      (#expect (== (.system_prompt parsed) (Std.Option.Some "Be concise.")))
      (#expect (== (.include_context parsed) (Std.Option.Some Sampling.IncludeContext.ThisServer)))
      (#expect (== (.temperature parsed) (Std.Option.Some 0.1)))
      (#expect (== (.stop_sequences parsed) (Std.Option.Some ["DONE" "END"])))
      (#expect
        (match (.model_preferences parsed)
          ((Std.Option.Some prefs)
            (&& (== (Std.Array.len (.hints prefs)) 2)
              (&& (== (.name (Std.Array.at (.hints prefs) 0)) (Std.Option.Some "claude-3-sonnet"))
                (&& (== (.cost_priority prefs) (Std.Option.Some 0.3))
                  (&& (== (.speed_priority prefs) (Std.Option.Some 0.5))
                      (== (.intelligence_priority prefs) (Std.Option.Some 0.8)))))))
          (Std.Option.None false)))

      (let ctx_none
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "hi"))])
          (~max_tokens 10)
          (~include_context Sampling.IncludeContext.None)))
      (#expect (== (Sampling.check ctx_none) ()))
      (#expect (Std.Bool.not (Sampling.uses_context ctx_none)))

      (let ctx_all
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "hi"))])
          (~max_tokens 10)
          (~include_context Sampling.IncludeContext.AllServers)))
      (#expect (== (Sampling.check ctx_all) ()))
      (#expect (Sampling.uses_context ctx_all))

      (let boundary_prefs
        (Std.Json.parse
          "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":1,\"modelPreferences\":{\"hints\":[{\"provider\":\"acme\"}],\"costPriority\":0,\"speedPriority\":1,\"intelligencePriority\":0.0}}"))
      (#expect (== (Sampling.check boundary_prefs) ()))

      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[],\"maxTokens\":10}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":0}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":10.5}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":10,\"modelPreferences\":{\"costPriority\":-0.1}}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":10,\"modelPreferences\":{\"speedPriority\":1.1}}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":10,\"temperature\":1e400}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":10,\"includeContext\":\"other\"}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":10,\"stopSequences\":[1]}")))
      (#expect (expect_params_err (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}],\"maxTokens\":10,\"metadata\":[]}"))))

    (test "multi-turn balanced tool history, tool_result content blocks, and uses_tools gating"
      (let history_params
        (Sampling.request
          (~messages [
            (Sampling.message Sampling.Role.User (Sampling.text_block "Weather in Paris and London?"))
            (Sampling.message_blocks Sampling.Role.Assistant [
              (Sampling.text_block "Checking both cities.")
              (Sampling.tool_use_block (~id "call_1") (~name "get_weather")
                (~input (Std.Map (=> "city" (Std.Wire.Value.String "Paris")))))
              (Sampling.tool_use_block (~id "call_2") (~name "get_weather")
                (~input (Std.Map (=> "city" (Std.Wire.Value.String "London")))))
            ])
            (Sampling.message_blocks Sampling.Role.User [
              (Sampling.tool_result_block
                (~tool_use_id "call_2")
                (~content [(Sampling.text_block "15C rainy")])
                (~structured_content (Std.Json.parse "{\"tempC\":15}")))
              (Sampling.tool_result_block
                (~tool_use_id "call_1")
                (~content [
                  (Sampling.text_block "18C cloudy")
                  (Std.Json.parse "{\"type\":\"resource_link\",\"uri\":\"file:///paris.json\",\"name\":\"paris\"}")
                  (Std.Json.parse "{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///paris.txt\",\"mimeType\":\"text/plain\",\"text\":\"cloudy\"}}")
                ])
                (~is_error false))
            ])
            (Sampling.message Sampling.Role.Assistant
              (Sampling.tool_use_block (~id "call_3") (~name "get_weather")
                (~input (Std.Map (=> "city" (Std.Wire.Value.String "Rome"))))))
            (Sampling.message Sampling.Role.User
              (Sampling.tool_result_block (~tool_use_id "call_3") (~content [(Sampling.text_block "22C sunny")])))
          ])
          (~max_tokens 500)
          (~tools [(weather_tool)])
          (~tool_choice (Sampling.tool_choice Sampling.ToolChoiceMode.Auto))))
      (#expect (== (Sampling.check history_params) ()))
      (#expect (Sampling.uses_tools history_params))

      (let single_tool_result_without_tools_field
        (Sampling.request
          (~messages [
            (Sampling.message Sampling.Role.User (Sampling.text_block "Check Paris"))
            (Sampling.message Sampling.Role.Assistant
              (Sampling.tool_use_block (~id "call_1") (~name "get_weather")
                (~input (Std.Map (=> "city" (Std.Wire.Value.String "Paris"))))))
            (Sampling.message Sampling.Role.User
              (Sampling.tool_result_block (~tool_use_id "call_1") (~content [])))
          ])
          (~max_tokens 200)))
      (#expect (== (Sampling.check single_tool_result_without_tools_field) ()))
      (#expect (Sampling.uses_tools single_tool_result_without_tools_field))

      (let empty_tools
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "hi"))])
          (~max_tokens 50)
          (~tools [])))
      (#expect (== (Sampling.check empty_tools) ()))
      (#expect (Sampling.uses_tools empty_tools))

      (let choice_only
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "hi"))])
          (~max_tokens 50)
          (~tool_choice (Sampling.tool_choice Sampling.ToolChoiceMode.None))))
      (#expect (== (Sampling.check choice_only) ()))
      (#expect (Sampling.uses_tools choice_only)))

    (test "unbalanced tool histories and invalid tool definitions are rejected"
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Here:\"},{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[]}]}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"assistant\",\"content\":{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[]}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[]}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}},{\"role\":\"assistant\",\"content\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}},{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}},{\"type\":\"tool_use\",\"id\":\"c2\",\"name\":\"f\",\"input\":{}}]},{\"role\":\"user\",\"content\":{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[]}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}},{\"role\":\"assistant\",\"content\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}}},{\"role\":\"user\",\"content\":{\"type\":\"tool_result\",\"toolUseId\":\"c_other\",\"content\":[]}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}},{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}},{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}}]},{\"role\":\"user\",\"content\":{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[]}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}},{\"role\":\"assistant\",\"content\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}}},{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"skip\"}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}},{\"role\":\"assistant\",\"content\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}}},{\"role\":\"user\",\"content\":{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[{\"type\":\"tool_use\",\"id\":\"nested\",\"name\":\"f\",\"input\":{}}]}}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}}],\"maxTokens\":50,\"toolChoice\":{\"mode\":\"required\"}}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}}],\"maxTokens\":50,\"tools\":[],\"toolChoice\":{\"mode\":\"required\"}}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}}],\"maxTokens\":50,\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"string\"}}]}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}},{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"f\",\"input\":{}},{\"type\":\"tool_use\",\"id\":\"c2\",\"name\":\"f\",\"input\":{}}]},{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[]},{\"type\":\"tool_result\",\"toolUseId\":\"c1\",\"content\":[]}]}],\"maxTokens\":50}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}}],\"maxTokens\":50,\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"},\"icons\":[{\"src\":\"not a uri\"}]}]}")))
      (#expect
        (expect_params_err
          (Std.Json.parse
            "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"go\"}}],\"maxTokens\":50,\"tools\":[{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"}},{\"name\":\"t\",\"inputSchema\":{\"type\":\"object\"}}]}"))))

    (test "check_result enforces toolChoice modes, declared tool names, and stopReason invariants"
      (let auto_params
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "Weather in Paris?"))])
          (~max_tokens 200)
          (~tools [(weather_tool)])
          (~tool_choice (Sampling.tool_choice Sampling.ToolChoiceMode.Auto))))
      (let req_params
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "Weather in Paris?"))])
          (~max_tokens 200)
          (~tools [(weather_tool)])
          (~tool_choice (Sampling.tool_choice Sampling.ToolChoiceMode.Required))))
      (let none_params
        (Sampling.request
          (~messages [(Sampling.message Sampling.Role.User (Sampling.text_block "Final answer"))])
          (~max_tokens 200)
          (~tools [(weather_tool)])
          (~tool_choice (Sampling.tool_choice Sampling.ToolChoiceMode.None))))
      (let plain_params (Sampling.text "Hello" 100))

      (let call_res
        (Sampling.tool_calls
          (~model "claude-3-sonnet")
          (~calls [
            (Sampling.tool_use_block (~id "c1") (~name "get_weather")
              (~input (Std.Map (=> "city" (Std.Wire.Value.String "Paris")))))
            (Sampling.tool_use_block (~id "c2") (~name "get_weather")
              (~input (Std.Map (=> "city" (Std.Wire.Value.String "London")))))
          ])))
      (let text_res (Sampling.reply "claude-3-sonnet" "Sunny."))

      (#expect (== (Sampling.check_result auto_params call_res) ()))
      (#expect (== (Sampling.check_result auto_params text_res) ()))
      (#expect (== (Sampling.check_result req_params call_res) ()))
      (#expect (== (Sampling.check_result none_params text_res) ()))

      (let single_call_res
        (Sampling.result
          (~model "claude-3-sonnet")
          (~content
            (Sampling.tool_use_block (~id "c1") (~name "get_weather")
              (~input (Std.Map (=> "city" (Std.Wire.Value.String "Paris"))))))
          (~stop_reason "toolUse")))
      (#expect (== (Sampling.check_result req_params single_call_res) ()))

      (let mixed_text_and_call
        (Sampling.result
          (~model "claude-3-sonnet")
          (~content
            (Std.Wire.Value.Array [
              (Sampling.text_block "Looking up weather.")
              (Sampling.tool_use_block (~id "c1") (~name "get_weather")
                (~input (Std.Map (=> "city" (Std.Wire.Value.String "Paris")))))
            ]))
          (~stop_reason "toolUse")))
      (#expect (== (Sampling.check_result req_params mixed_text_and_call) ()))
      (#expect (expect_result_err (Std.Json.parse "{\"messages\":[],\"maxTokens\":10}") text_res))

      (let parsed_calls (Sampling.parse_result req_params call_res))
      (let uses (Sampling.tool_uses parsed_calls))
      (#expect (== (Std.Array.len uses) 2))
      (#expect (== (.id (Std.Array.at uses 0)) "c1"))
      (#expect (== (.name (Std.Array.at uses 1)) "get_weather"))

      (#expect (expect_result_err req_params text_res))
      (#expect (expect_result_err none_params call_res))
      (#expect (expect_result_err plain_params call_res))

      (let unknown_tool_res
        (Sampling.tool_calls
          (~model "m")
          (~calls [(Sampling.tool_use_block (~id "c1") (~name "other_tool") (~input (Std.Map.empty)))])))
      (#expect (expect_result_err auto_params unknown_tool_res))

      (let dup_id_res
        (Sampling.tool_calls
          (~model "m")
          (~calls [
            (Sampling.tool_use_block (~id "c1") (~name "get_weather") (~input (Std.Map.empty)))
            (Sampling.tool_use_block (~id "c1") (~name "get_weather") (~input (Std.Map.empty)))
          ])))
      (#expect (expect_result_err auto_params dup_id_res))

      (let bad_stop_reason
        (Sampling.result (~model "m") (~content (Sampling.text_block "hi")) (~stop_reason "toolUse")))
      (#expect (expect_result_err auto_params bad_stop_reason))

      (let custom_stop_reason
        (Sampling.result (~model "m") (~content (Sampling.text_block "hi")) (~stop_reason "content_filter")))
      (#expect (== (Sampling.check_result plain_params custom_stop_reason) ()))

      (let result_with_tool_result
        (Sampling.result
          (~model "m")
          (~role Sampling.Role.User)
          (~content (Sampling.tool_result_block (~tool_use_id "c1") (~content [])))))
      (#expect (expect_result_err auto_params result_with_tool_result))

      (let user_role_tool_use
        (Sampling.result
          (~model "m")
          (~role Sampling.Role.User)
          (~content (Sampling.tool_use_block (~id "c1") (~name "get_weather") (~input (Std.Map.empty))))))
      (#expect (expect_result_err auto_params user_role_tool_use)))

    (test "raw wire data and extension fields are preserved across params and results"
      (let raw_params
        (Std.Json.parse
          "{\"_meta\":{\"trace\":\"req-1\"},\"x_custom\":42,\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hi\",\"_meta\":{\"k\":1},\"extraBlock\":true},\"extraMsg\":\"kept\"}],\"maxTokens\":64,\"modelPreferences\":{\"hints\":[{\"name\":\"sonnet\",\"providerHint\":\"anthropic\"}],\"extraPref\":true},\"tools\":[{\"name\":\"calc\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}},\"annotations\":{\"readOnlyHint\":true},\"icons\":[{\"src\":\"https://example.com/i.png\",\"theme\":\"dark\"}],\"extraTool\":9}],\"toolChoice\":{\"mode\":\"auto\",\"extraChoice\":\"ok\"}}"))
      (let req (Sampling.parse raw_params))
      (#expect (== (.raw req) raw_params))
      (#expect (== (Std.Wire.Value.get (.raw req) "x_custom") (Std.Option.Some (Std.Wire.Value.Number "42"))))
      (let msg (Std.Array.at (.messages req) 0))
      (#expect (== (Std.Wire.Value.get (.raw msg) "extraMsg") (Std.Option.Some (Std.Wire.Value.String "kept"))))
      (#expect
        (match (Std.Array.at (.content msg) 0)
          ((Sampling.Content.Text tb)
            (== (Std.Wire.Value.get (.raw tb) "extraBlock") (Std.Option.Some (Std.Wire.Value.Bool true))))
          (_ false)))
      (#expect
        (match (.model_preferences req)
          ((Std.Option.Some prefs)
            (&& (== (Std.Wire.Value.get (.raw prefs) "extraPref") (Std.Option.Some (Std.Wire.Value.Bool true)))
                (== (Std.Wire.Value.get (.raw (Std.Array.at (.hints prefs) 0)) "providerHint")
                    (Std.Option.Some (Std.Wire.Value.String "anthropic")))))
          (Std.Option.None false)))
      (#expect
        (match (.tools req)
          ((Std.Option.Some defs)
            (== (Std.Wire.Value.get (.raw (Std.Array.at defs 0)) "extraTool")
                (Std.Option.Some (Std.Wire.Value.Number "9"))))
          (Std.Option.None false)))
      (#expect
        (match (.tool_choice req)
          ((Std.Option.Some choice)
            (== (Std.Wire.Value.get (.raw choice) "extraChoice")
                (Std.Option.Some (Std.Wire.Value.String "ok"))))
          (Std.Option.None false)))

      (let raw_result
        (Std.Json.parse
          "{\"_meta\":{\"latencyMs\":12},\"role\":\"assistant\",\"content\":{\"type\":\"text\",\"text\":\"ok\",\"_meta\":{\"tok\":1}},\"model\":\"stub-1\",\"stopReason\":\"endTurn\",\"vendorExt\":{\"a\":1}}"))
      (let res (Sampling.parse_result raw_params raw_result))
      (#expect (== (.raw res) raw_result))
      (#expect (== (Std.Wire.Value.get (.raw res) "vendorExt") (Std.Option.Some (Std.Json.parse "{\"a\":1}")))))))
