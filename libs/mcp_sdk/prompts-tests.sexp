(add
  (module PromptsTests
    (effect Trace ((tag (at (global) String))) (returns Unit))

    (fn review_prompt () (returns (at (global) (Prompts.Prompt String))) (effects) (errors)
      (Prompts.prompt
        (~definition
          (Prompts.Definition
            .name "code_review"
            .title (Std.Option.Some "Request Code Review")
            .description (Std.Option.Some "Review code quality")
            .arguments (Std.Option.Some
              [
                (Prompts.Argument
                  .name "code"
                  .description (Std.Option.Some "The code to review")
                  .required true
                  .title (Std.Option.Some "Code"))
                (Prompts.Argument
                  .name "style"
                  .description (Std.Option.Some "Optional style guide"))
              ])))
        (~render
          (fn ((args (Std.Map String String)) (ctx String)) (returns (at (global) Prompts.Rendered))
            (do
              (let code
                (match (Std.Map.get args "code")
                  ((Std.Option.Some c) c)
                  (Std.Option.None "")))
              (let style
                (match (Std.Map.get args "style")
                  ((Std.Option.Some s) s)
                  (Std.Option.None "default")))
              (Prompts.Rendered
                .description (Std.Option.Some (interpolate "Review for " (hole ctx)))
                .messages [
                  (Prompts.user_text (interpolate "[" (hole style) "] " (hole code)))
                ]))))))

    (fn ping_prompt () (returns (at (global) (Prompts.Prompt String))) (effects) (errors)
      (Prompts.prompt
        (~definition (Prompts.Definition .name "ping"))
        (~render
          (fn ((_args (Std.Map String String)) (ctx String)) (returns (at (global) Prompts.Rendered))
            (Prompts.Rendered .messages [(Prompts.assistant_text ctx)])))))

    (fn traced_prompt ((def Prompts.Definition))
      (returns (at (global) (Prompts.Prompt Unit (effects Trace)))) (effects) (errors)
      (Prompts.prompt
        (~definition def)
        (~render
          (fn ((args (Std.Map String String)) (_ctx Unit))
            (returns (at (global) Prompts.Rendered)) (effects Trace)
            (do
              (Trace (.name def))
              (let body
                (match (Std.Map.get args "input")
                  ((Std.Option.Some s) s)
                  (Std.Option.None "<none>")))
              (Prompts.Rendered .messages [(Prompts.user_text body)]))))))

    (fn expect_params_err
      ((prompts (Std.Array (Prompts.Prompt Unit (effects Trace)))) (params Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (do
        (let (mut called) false)
        (let ok
          (match (Prompts.get prompts params ())
            ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
            ((error (:mcp.internal _)) false)
            ((effect (Trace _)) (do (set called true) ()))
            (_ false)))
        (&& ok (Std.Bool.not called))))

    (test "wire records omit None fields, default Argument.required to false, and ignore unknown fields"
      (let minimal_arg (Prompts.Argument .name "topic"))
      (#expect (== (Std.Wire.to_value minimal_arg) (Std.Json.parse "{\"name\":\"topic\",\"required\":false}")))
      (let decoded_arg
        (Std.Wire.from_value
          (Std.Json.parse "{\"name\":\"topic\",\"extra\":123,\"nested\":{\"a\":true}}")
          .a Prompts.Argument))
      (#expect (== decoded_arg minimal_arg))

      (let full_arg
        (Prompts.Argument
          .name "code"
          .description (Std.Option.Some "Source code")
          .required true
          .title (Std.Option.Some "Source")))
      (let full_arg_wire (Std.Wire.to_value full_arg))
      (#expect
        (== full_arg_wire
          (Std.Json.parse "{\"name\":\"code\",\"description\":\"Source code\",\"required\":true,\"title\":\"Source\"}")))
      (#expect (== (Std.Wire.from_value full_arg_wire .a Prompts.Argument) full_arg))

      (let minimal_def (Prompts.Definition .name "brief"))
      (#expect (== (Std.Wire.to_value minimal_def) (Std.Json.parse "{\"name\":\"brief\"}")))
      (#expect
        (== (Std.Wire.from_value
              (Std.Json.parse "{\"name\":\"brief\",\"icons\":[{\"src\":\"https://example.com/i.png\"}],\"_meta\":{\"x\":1},\"extra\":true}")
              .a Prompts.Definition)
          (with minimal_def
            .icons (Std.Option.Some [(Metadata.Icon .src "https://example.com/i.png")])
            .meta (Std.Option.Some (Std.Map (=> "x" (Std.Wire.Value.Number "1")))))))

      (let full_def
        (Prompts.Definition
          .name "review"
          .description (Std.Option.Some "Code review")
          .arguments (Std.Option.Some [full_arg minimal_arg])
          .title (Std.Option.Some "Review")))
      (let full_def_wire (Std.Wire.to_value full_def))
      (#expect (== (Std.Wire.from_value full_def_wire .a Prompts.Definition) full_def))

      (let msg (Prompts.user_text "hello"))
      (#expect
        (== (Std.Wire.from_value
              (Std.Json.parse "{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hello\"},\"extra\":true}")
              .a Prompts.Message)
          msg))

      (let rendered_min (Prompts.Rendered .messages [msg]))
      (#expect
        (== (Std.Wire.to_value rendered_min)
          (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hello\"}}]}")))
      (#expect
        (== (Std.Wire.from_value
              (Std.Json.parse "{\"resultType\":\"complete\",\"_meta\":{},\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hello\"}}]}")
              .a Prompts.Rendered)
          rendered_min))

      (let rendered_desc (Prompts.Rendered .messages [msg] .description (Std.Option.Some "desc")))
      (#expect
        (== (Std.Wire.to_value rendered_desc)
          (Std.Json.parse "{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"hello\"}}],\"description\":\"desc\"}")))
      (#expect (== (Std.Wire.from_value (Std.Wire.to_value rendered_desc) .a Prompts.Rendered) rendered_desc)))

    (test "validate accepts valid registries and rejects empty or duplicate prompt and argument names"
      (let empty (type (Std.Array (Prompts.Prompt String))) [])
      (#expect (== (Prompts.validate empty) ()))

      (let valid [(review_prompt) (ping_prompt)])
      (#expect (== (Prompts.validate valid) ()))

      (let shared_arg_a
        (Prompts.prompt
          (~definition (Prompts.Definition .name "a" .arguments (Std.Option.Some [(Prompts.Argument .name "x")])))
          (~render (fn ((_args (Std.Map String String)) (_ctx Unit)) (returns (at (global) Prompts.Rendered))
            (Prompts.Rendered .messages [])))))
      (let shared_arg_b
        (Prompts.prompt
          (~definition (Prompts.Definition .name "b" .arguments (Std.Option.Some [(Prompts.Argument .name "x")])))
          (~render (fn ((_args (Std.Map String String)) (_ctx Unit)) (returns (at (global) Prompts.Rendered))
            (Prompts.Rendered .messages [])))))
      (let empty_args_prompt
        (Prompts.prompt
          (~definition (Prompts.Definition .name "c" .arguments (Std.Option.Some [])))
          (~render (fn ((_args (Std.Map String String)) (_ctx Unit)) (returns (at (global) Prompts.Rendered))
            (Prompts.Rendered .messages [])))))
      (#expect (== (Prompts.validate [shared_arg_a shared_arg_b empty_args_prompt]) ()))

      (let empty_name
        (Prompts.prompt
          (~definition (Prompts.Definition .name ""))
          (~render (fn ((_args (Std.Map String String)) (_ctx Unit)) (returns (at (global) Prompts.Rendered))
            (Prompts.Rendered .messages [])))))
      (#expect
        (match (Prompts.validate [empty_name])
          ((error (:mcp.registry _)) true)
          (_ false)))

      (#expect
        (match (Prompts.validate [(ping_prompt) (ping_prompt)])
          ((error (:mcp.registry _)) true)
          (_ false)))

      (let empty_arg_name
        (Prompts.prompt
          (~definition (Prompts.Definition .name "bad_arg" .arguments (Std.Option.Some [(Prompts.Argument .name "")])))
          (~render (fn ((_args (Std.Map String String)) (_ctx Unit)) (returns (at (global) Prompts.Rendered))
            (Prompts.Rendered .messages [])))))
      (#expect
        (match (Prompts.validate [empty_arg_name])
          ((error (:mcp.registry _)) true)
          (_ false)))

      (let dup_arg
        (Prompts.prompt
          (~definition
            (Prompts.Definition
              .name "dup_arg"
              .arguments (Std.Option.Some [(Prompts.Argument .name "k") (Prompts.Argument .name "k")])))
          (~render (fn ((_args (Std.Map String String)) (_ctx Unit)) (returns (at (global) Prompts.Rendered))
            (Prompts.Rendered .messages [])))))
      (#expect
        (match (Prompts.validate [dup_arg])
          ((error (:mcp.registry _)) true)
          (_ false))))

    (test "definitions preserves registration order and wire fields"
      (let defs (Prompts.definitions [(review_prompt) (ping_prompt)]))
      (#expect (== (Std.Array.len defs) 2))
      (#expect (== (.name (Std.Array.at defs 0)) "code_review"))
      (#expect (== (.title (Std.Array.at defs 0)) (Std.Option.Some "Request Code Review")))
      (#expect (== (.name (Std.Array.at defs 1)) "ping"))
      (#expect (== (.arguments (Std.Array.at defs 1)) Std.Option.None)))

    (test "get invokes matching prompt with context, optional omitted arguments, and preserved string values"
      (let prompts [(review_prompt) (ping_prompt)])
      (let ping_omitted (Prompts.get prompts (Std.Json.parse "{\"name\":\"ping\"}") "alice"))
      (#expect (== ping_omitted (Prompts.Rendered .messages [(Prompts.assistant_text "alice")])))
      (let ping_bob (Prompts.get prompts (Std.Json.parse "{\"name\":\"ping\",\"arguments\":{}}") "bob"))
      (#expect (== ping_bob (Prompts.Rendered .messages [(Prompts.assistant_text "bob")])))

      (let review_ok
        (Prompts.get prompts
          (Std.Json.parse "{\"name\":\"code_review\",\"_meta\":{\"x\":1},\"arguments\":{\"code\":\"  42\\n🚀 \",\"style\":\"true\"}}")
          "carol"))
      (#expect
        (== review_ok
          (Prompts.Rendered
            .description (Std.Option.Some "Review for carol")
            .messages [(Prompts.user_text "[true]   42\n🚀 ")])))

      (let review_empty_required
        (Prompts.get prompts
          (Std.Json.parse "{\"name\":\"code_review\",\"arguments\":{\"code\":\"\"}}")
          "carol"))
      (#expect
        (== review_empty_required
          (Prompts.Rendered
            .description (Std.Option.Some "Review for carol")
            .messages [(Prompts.user_text "[default] ")])))

      (let echo_all
        (Prompts.prompt
          (~definition (Prompts.Definition .name "echo"))
          (~render
            (fn ((args (Std.Map String String)) (_ctx Unit)) (returns (at (global) Prompts.Rendered))
              (do
                (let num (match (Std.Map.get args "num") ((Std.Option.Some v) v) (Std.Option.None "missing")))
                (let nil (match (Std.Map.get args "nil") ((Std.Option.Some v) v) (Std.Option.None "missing")))
                (let blank (match (Std.Map.get args "blank") ((Std.Option.Some v) v) (Std.Option.None "missing")))
                (Prompts.Rendered
                  .messages [(Prompts.user_text (interpolate (hole num) "|" (hole nil) "|" (hole blank)))]))))))
      (let echoed
        (Prompts.get [echo_all]
          (Std.Json.parse "{\"name\":\"echo\",\"arguments\":{\"num\":\"007\",\"nil\":\"null\",\"blank\":\"\"}}")
          ()))
      (#expect (== echoed (Prompts.Rendered .messages [(Prompts.user_text "007|null|")]))))

    (test "get rejects malformed params, resumption input, unknown prompts, bad argument types, and missing required args before invoking render"
      (let prompts
        [
          (traced_prompt
            (Prompts.Definition
              .name "need"
              .arguments (Std.Option.Some
                [
                  (Prompts.Argument .name "input" .required true)
                  (Prompts.Argument .name "opt" .required false)
                ])))
          (traced_prompt (Prompts.Definition .name "plain"))
        ])
      (for (raw ["null" "[]" "true" "42" "\"need\""
                 "{}"
                 "{\"name\":\"\"}"
                 "{\"name\":null}"
                 "{\"name\":42}"
                 "{\"name\":true}"
                 "{\"name\":[]}"
                 "{\"name\":{}}"
                 "{\"name\":\"unknown\"}"
                 "{\"name\":\"plain\",\"requestState\":\"tok\"}"
                 "{\"name\":\"plain\",\"requestState\":\"\"}"
                 "{\"name\":\"plain\",\"requestState\":null}"
                 "{\"name\":\"plain\",\"inputResponses\":[]}"
                 "{\"name\":\"plain\",\"inputResponses\":null}"
                 "{\"name\":\"plain\",\"arguments\":null}"
                 "{\"name\":\"plain\",\"arguments\":[]}"
                 "{\"name\":\"plain\",\"arguments\":42}"
                 "{\"name\":\"plain\",\"arguments\":true}"
                 "{\"name\":\"plain\",\"arguments\":\"hi\"}"
                 "{\"name\":\"need\",\"arguments\":{\"input\":42}}"
                 "{\"name\":\"need\",\"arguments\":{\"input\":true}}"
                 "{\"name\":\"need\",\"arguments\":{\"input\":null}}"
                 "{\"name\":\"need\",\"arguments\":{\"input\":[]}}"
                 "{\"name\":\"need\",\"arguments\":{\"input\":{}}}"
                 "{\"name\":\"need\",\"arguments\":{\"input\":\"ok\",\"opt\":1}}"
                 "{\"name\":\"need\"}"
                 "{\"name\":\"need\",\"arguments\":{}}"
                 "{\"name\":\"need\",\"arguments\":{\"opt\":\"only\"}}"])
        (#expect (expect_params_err prompts (Std.Json.parse raw))))

      (let (mut traced) "")
      (let ok
        (match (Prompts.get prompts (Std.Json.parse "{\"name\":\"need\",\"arguments\":{\"input\":\"hello\"}}") ())
          (res res)
          ((effect (Trace tag)) (do (set traced tag) ()))))
      (#expect (== traced "need"))
      (#expect (== ok (Prompts.Rendered .messages [(Prompts.user_text "hello")]))))

    (test "get propagates callback :mcp.params and :mcp.internal errors"
      (let failing
        (Prompts.prompt
          (~definition (Prompts.Definition .name "fail"))
          (~render
            (fn ((args (Std.Map String String)) (_ctx Unit))
              (returns (at (global) Prompts.Rendered))
              (errors (:mcp.params String) (:mcp.internal String))
              (match (Std.Map.get args "mode")
                ((Std.Option.Some "params") (error (:mcp.params "bad domain arg")))
                ((Std.Option.Some "internal") (error (:mcp.internal "backend down")))
                (_ (Prompts.Rendered .messages [(Prompts.user_text "ok")])))))))
      (#expect
        (match (Prompts.get [failing] (Std.Json.parse "{\"name\":\"fail\",\"arguments\":{\"mode\":\"params\"}}") ())
          ((error (:mcp.params msg)) (== msg "bad domain arg"))
          ((error (:mcp.internal _)) false)
          (_ false)))
      (#expect
        (match (Prompts.get [failing] (Std.Json.parse "{\"name\":\"fail\",\"arguments\":{\"mode\":\"internal\"}}") ())
          ((error (:mcp.internal msg)) (== msg "backend down"))
          ((error (:mcp.params _)) false)
          (_ false))))

    (test "message and content helpers build valid MCP content blocks"
      (let custom_block
        (Std.Json.parse "{\"type\":\"resource_link\",\"uri\":\"file:///a.rs\",\"name\":\"a.rs\"}"))
      (#expect
        (== (Std.Wire.to_value (Prompts.message "user" custom_block))
          (Std.Json.parse "{\"role\":\"user\",\"content\":{\"type\":\"resource_link\",\"uri\":\"file:///a.rs\",\"name\":\"a.rs\"}}")))
      (#expect
        (== (Std.Wire.to_value (Prompts.text_message "assistant" "hi"))
          (Std.Json.parse "{\"role\":\"assistant\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}")))
      (#expect
        (== (Std.Wire.to_value (Prompts.image_message "user" (~data "AQID") (~mime_type "image/png")))
          (Std.Json.parse "{\"role\":\"user\",\"content\":{\"type\":\"image\",\"data\":\"AQID\",\"mimeType\":\"image/png\"}}")))
      (#expect
        (== (Std.Wire.to_value
              (Prompts.embedded_text_message "assistant"
                (~uri "file:///doc.txt") (~mime_type "text/plain") (~text "hello")))
          (Std.Json.parse "{\"role\":\"assistant\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///doc.txt\",\"text\":\"hello\",\"mimeType\":\"text/plain\"}}}")))
      (#expect
        (== (Std.Wire.to_value
              (Prompts.embedded_blob_message "user"
                (~uri "file:///img.bin") (~mime_type "application/octet-stream") (~blob "AAEC")))
          (Std.Json.parse "{\"role\":\"user\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///img.bin\",\"blob\":\"AAEC\",\"mimeType\":\"application/octet-stream\"}}}")))
      (let text_no_mime (Prompts.embedded_text_message "assistant" (~uri "file:///plain.txt") (~text "hello")))
      (#expect
        (== (Std.Wire.to_value text_no_mime)
          (Std.Json.parse "{\"role\":\"assistant\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///plain.txt\",\"text\":\"hello\"}}}")))
      (#expect (PromptContent.valid [text_no_mime]))
      (let blob_no_mime (Prompts.embedded_blob_message "user" (~uri "file:///raw.bin") (~blob "AAEC")))
      (#expect
        (== (Std.Wire.to_value blob_no_mime)
          (Std.Json.parse "{\"role\":\"user\",\"content\":{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///raw.bin\",\"blob\":\"AAEC\"}}}")))
      (#expect (PromptContent.valid [blob_no_mime]))
      (let opt_mime (Std.Option.Some "text/markdown"))
      (let no_mime (type (Std.Option String)) Std.Option.None)
      (#expect
        (== (Prompts.embedded_text_resource (~uri "file:///a.md") (~text "# hi") (?mime_type opt_mime))
          (Std.Json.parse "{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///a.md\",\"text\":\"# hi\",\"mimeType\":\"text/markdown\"}}")))
      (#expect
        (== (Prompts.embedded_blob_resource (~uri "file:///a.bin") (~blob "AAEC") (?mime_type no_mime))
          (Std.Json.parse "{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///a.bin\",\"blob\":\"AAEC\"}}"))))))
