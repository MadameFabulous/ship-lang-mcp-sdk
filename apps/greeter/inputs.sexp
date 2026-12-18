(mount Std)
(mount Mcp)
(mount McpSdk)

(add
  (module Examples
    (doc "Opt-in July input examples. All responses are local demonstrations, never access grants.")
    (let prompt_name "test_input_required_result_prompt")
    (let roots_uri "test://inputs/roots")
    (let sample "test_input_required_result_sampling")
    (let list_roots "test_input_required_result_list_roots")
    (let elicit "test_input_required_result_elicitation")
    (let consent "test_url_elicitation")
    (let combined "test_input_required_result_multiple_inputs")
    (let stages "test_input_required_result_multi_round")
    (let confirm "test_input_required_result_request_state")
    (let verified "test_input_required_result_tampered_state")
    (let gated "test_input_required_result_capabilities")
    (let required "test_missing_capability")
    (let streamed "test_streaming_elicitation")

    (fn answer_text ((ctx Catalog.State)) (returns (at (global) String))
      (do
        (let values (Std.Map.entries (.answers ctx)))
        (let answer (if (== (Std.Array.len values) 1)
          (.value (Std.Array.at values 0)) (Std.Wire.Value.Object (.answers ctx))))
        (match (Std.Json.encode answer)
          (json json)
          ((error _) "Cannot encode input"))))

    (fn echo ((ctx Catalog.State)) (returns (at (global) Mcp.ToolResult))
      (Mcp.ToolResult.text (answer_text ctx)))

    (fn tools () (returns (at (global) (Std.Array (Mcp.Tool Catalog.State (effects McpSdk.Events.Emit)))))
      [
        (Mcp.tool_no_args (~name sample) (~description "Ask the client to sample a short answer") (~handle echo))
        (Mcp.tool_no_args (~name list_roots) (~description "Show the roots the client shares") (~handle echo))
        (Mcp.tool_no_args (~name elicit) (~description "Ask for a display name") (~handle echo))
        (Mcp.tool_no_args (~name consent) (~description "Demonstrate out-of-band URL consent") (~handle echo))
        (Mcp.tool_no_args (~name combined) (~description "Request a name, a greeting and roots together") (~handle echo))
        (Mcp.tool_no_args (~name stages) (~description "Ask for a name and then a color") (~handle echo))
        (Mcp.tool_no_args (~name confirm) (~description "Validate the returned state")
          (~handle (fn ((ctx Catalog.State)) (Mcp.ToolResult.text (++ "state-ok " (answer_text ctx))))))
        (Mcp.tool_no_args (~name verified) (~description "Check confirmation with signed state") (~handle echo))
        (Mcp.tool_no_args (~name gated) (~description "Ask for a suggestion using declared capabilities") (~handle echo))
        (Mcp.tool_no_args (~name required) (~description "Require sampling support") (~handle echo))
        (Mcp.tool_no_args (~name streamed) (~description "Request a display name over the response stream") (~handle echo))
      ])

    (fn prompt () (returns (at (global) (McpSdk.Prompts.Prompt Catalog.State (effects McpSdk.Events.Emit))))
      (McpSdk.Prompts.prompt (~definition (McpSdk.Prompts.Definition .name prompt_name
          .description (Std.Option.Some "Ask for context before rendering the prompt")))
        (~render (fn ((_args (Std.Map String String)) (ctx Catalog.State))
          (McpSdk.Prompts.Rendered .messages [(McpSdk.Prompts.user_text (answer_text ctx))])))))

    (fn resource () (returns (at (global) (McpSdk.Resources.Resource Catalog.State (effects McpSdk.Events.Emit))))
      (McpSdk.Resources.Resource .definition (McpSdk.Resources.Definition .name "Client roots" .uri roots_uri)
        .read (fn ((loc McpSdk.Resources.Location) (ctx Catalog.State))
          [(McpSdk.Resources.text (.uri loc) (answer_text ctx) (~mime_type "application/json"))])))

    (fn field ((message String) (key String) (kind String))
      (returns (at (global) McpSdk.Inputs.Request))
      (do
        (let property (Std.Wire.Value.Object (Std.Map (=> "type" (Std.Wire.Value.String kind)))))
        (let schema (Std.Wire.Value.Object (Std.Map
          (=> "type" (Std.Wire.Value.String "object"))
          (=> "properties" (Std.Wire.Value.Object (Std.Map (=> key property))))
          (=> "required" (Std.Wire.Value.Array [(Std.Wire.Value.String key)])))))
        (McpSdk.Inputs.Request.Elicit (McpSdk.Elicitation.form message schema))))

    (fn ask_name () (returns (at (global) McpSdk.Inputs.Request))
      (field "What display name should I use?" "name" "string"))

    (fn one ((key String) (input McpSdk.Inputs.Request))
      (returns (at (global) McpSdk.Inputs.Round))
      (McpSdk.Inputs.Round .requests (Std.Map (=> (Std.Clone.clone key) (Std.Clone.clone input)))))

    (fn signed ((ctx Catalog.State) (stage String) (round McpSdk.Inputs.Round))
      (returns (at (global) McpSdk.Inputs.Round)) (errors (:mcp.internal String))
      (with (Std.Clone.clone round) .state (Std.Option.Some (McpSdk.InputServer.token (.key ctx) stage))))

    (fn finish ((request McpSdk.Protocol.Request) (ctx Catalog.State) (round McpSdk.Inputs.Round))
      (returns (McpSdk.InputServer.Step Catalog.State)) (errors (:mcp.params String) (:mcp.internal String))
      (match (McpSdk.InputServer.collect request round)
        (Std.Option.None (McpSdk.InputServer.Step.Need round))
        ((Std.Option.Some answers) (McpSdk.InputServer.Step.Ready (with ctx .answers answers)))))

    (fn two_steps ((request McpSdk.Protocol.Request) (ctx Catalog.State))
      (returns (McpSdk.InputServer.Step Catalog.State)) (errors (:mcp.params String) (:mcp.internal String))
      (do
        (let first (signed ctx "name" (one "step1" (ask_name))))
        (let second (signed ctx "color" (one "step2" (field "Favorite color?" "color" "string"))))
        (if (McpSdk.InputServer.same_state (McpSdk.Inputs.state (.params request)) (.state second))
          (finish request ctx second)
          (match (McpSdk.InputServer.collect request first)
            (Std.Option.None (McpSdk.InputServer.Step.Need first))
            ((Std.Option.Some answers)
              (match (Std.Map.get answers "step1")
                ((Std.Option.Some value)
                  (when (== (Std.Wire.Value.get value "action") (Std.Option.Some (Std.Wire.Value.String "accept"))))
                  (McpSdk.InputServer.Step.Need second))
                (_ (McpSdk.InputServer.Step.Ready (with ctx .answers answers)))))))))

    (fn inputs ((request McpSdk.Protocol.Request) (ctx Catalog.State))
      (returns (McpSdk.InputServer.Step Catalog.State)) (effects McpSdk.Events.Emit) (errors (:mcp.params String) (:mcp.internal String))
      (do
        (let params (.params request))
        (let key (if (== (.method request) "resources/read") "uri" "name"))
        (let target (match (Std.Wire.Value.get params key)
          ((Std.Option.Some (Std.Wire.Value.String name)) name) (_ "")))
        (match (.method request)
          ("prompts/get" (when (== target prompt_name))
            (finish request ctx (one "user_context" (field "Prompt context?" "context" "string"))))
          ("resources/read" (when (== target roots_uri))
            (finish request ctx (one "client_roots" (McpSdk.Inputs.roots))))
          ("tools/call"
            (match target
              (_ (when (== target list_roots)) (finish request ctx (one "client_roots" (McpSdk.Inputs.roots))))
              (_ (when (|| (== target elicit) (== target streamed))) (finish request ctx (one "user_name" (ask_name))))
              (_ (when (== target consent))
                (finish request ctx (one "consent" (McpSdk.Inputs.Request.Elicit
                  (McpSdk.Elicitation.url "Review the example consent page" "https://example.com/consent")))))
              (_ (when (|| (== target sample) (|| (== target required) (== target gated))))
                (finish request ctx (one "capital_question" (McpSdk.Inputs.Request.Sample
                  (McpSdk.Sampling.text "What is the capital of France?" 100)))))
              (_ (when (== target stages)) (two_steps request ctx))
              (_ (when (|| (== target confirm) (== target verified)))
                (finish request ctx (signed ctx target (one "confirm" (field "Please confirm" "ok" "boolean")))))
              (_ (when (== target combined))
                (finish request ctx (signed ctx combined (McpSdk.Inputs.Round .requests (Std.Map
                  (=> "user_name" (ask_name))
                  (=> "greeting" (McpSdk.Inputs.Request.Sample (McpSdk.Sampling.text "Generate a greeting" 50)))
                  (=> "client_roots" (McpSdk.Inputs.roots)))))))
              (_ McpSdk.InputServer.Step.Pass)))
          (_ McpSdk.InputServer.Step.Pass))))))
