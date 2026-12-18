(add
  (module CompletionsTests
    (effect Trace ((tag (at (global) String))) (returns Unit))

    (fn make_strings ((count Int)) (returns (at (global) (Std.Array String))) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new (~capacity count)))
        (let (mut i) 0)
        (while (< i count)
          (Std.Array.Buf.push out (interpolate "item-" (hole (Std.Int.to_string i))))
          (set i (+ i 1)))
        (Std.Array.Buf.take out)))

    (fn make_wire_strings ((count Int)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new (~capacity count)))
        (let (mut i) 0)
        (while (< i count)
          (Std.Array.Buf.push out
            (Std.Wire.Value.String (interpolate "v" (hole (Std.Int.to_string i)))))
          (set i (+ i 1)))
        (Std.Wire.Value.Array (Std.Array.Buf.take out))))

    (fn expect_params_err ((value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Completions.parse value)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn expect_protocol_err ((value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Completions.decode value)
        ((error (:mcp.protocol msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (test "Suggestions wire format omits None fields, renames has_more to hasMore, and ignores unknown fields"
      (let minimal (Completions.Suggestions .values ["python" "pytorch"]))
      (#expect (== (.total minimal) Std.Option.None))
      (#expect (== (.has_more minimal) Std.Option.None))
      (#expect
        (== (Std.Wire.to_value minimal)
          (Std.Json.parse "{\"values\":[\"python\",\"pytorch\"]}")))
      (#expect (== (Completions.decode (Std.Wire.to_value minimal)) minimal))

      (let with_total (Completions.Suggestions .values ["a"] .total (Std.Option.Some 5)))
      (#expect
        (== (Std.Wire.to_value with_total)
          (Std.Json.parse "{\"values\":[\"a\"],\"total\":5}")))
      (#expect (== (Completions.decode (Std.Wire.to_value with_total)) with_total))

      (let with_more (Completions.Suggestions .values ["a"] .has_more (Std.Option.Some true)))
      (#expect
        (== (Std.Wire.to_value with_more)
          (Std.Json.parse "{\"values\":[\"a\"],\"hasMore\":true}")))
      (#expect (== (Completions.decode (Std.Wire.to_value with_more)) with_more))

      (let full
        (Completions.Suggestions
          .values ["python" "pytorch" "pyside"]
          .total (Std.Option.Some 10)
          .has_more (Std.Option.Some true)))
      (let full_wire (Std.Wire.to_value full))
      (#expect
        (== full_wire
          (Std.Json.parse "{\"values\":[\"python\",\"pytorch\",\"pyside\"],\"total\":10,\"hasMore\":true}")))
      (#expect (== (Completions.decode full_wire) full))
      (#expect (== (Std.Wire.from_value full_wire .a Completions.Suggestions) full))

      (let extra_wire
        (Std.Json.parse "{\"values\":[\"flask\"],\"total\":1,\"hasMore\":false,\"extra\":123,\"_meta\":{\"x\":true}}"))
      (let expected_flask
        (Completions.Suggestions
          .values ["flask"]
          .total (Std.Option.Some 1)
          .has_more (Std.Option.Some false)))
      (#expect (== (Completions.decode extra_wire) expected_flask))
      (#expect (== (Std.Wire.from_value extra_wire .a Completions.Suggestions) expected_flask)))

    (test "params encodes prompt and resource queries without _meta and omits empty context"
      (let prompt_min
        (Completions.Query
          .reference (Completions.Reference.Prompt "code_review")
          .name "language"
          .value "py"))
      (#expect (== (.arguments prompt_min) (Std.Map.empty)))
      (let prompt_min_wire (Completions.params prompt_min))
      (#expect
        (== prompt_min_wire
          (Std.Json.parse
            "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"code_review\"},\"argument\":{\"name\":\"language\",\"value\":\"py\"}}")))
      (#expect (== (Std.Wire.Value.get prompt_min_wire "_meta") Std.Option.None))
      (#expect (== (Std.Wire.Value.get prompt_min_wire "context") Std.Option.None))
      (#expect (== (Completions.parse prompt_min_wire) prompt_min))

      (let prompt_ctx
        (Completions.Query
          .reference (Completions.Reference.Prompt "code_review")
          .name "framework"
          .value "fla"
          .arguments (Std.Map (=> "language" "python") (=> "version" "3.12"))))
      (let prompt_ctx_wire (Completions.params prompt_ctx))
      (#expect
        (== prompt_ctx_wire
          (Std.Json.parse
            "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"code_review\"},\"argument\":{\"name\":\"framework\",\"value\":\"fla\"},\"context\":{\"arguments\":{\"language\":\"python\",\"version\":\"3.12\"}}}")))
      (#expect (== (Std.Wire.Value.get prompt_ctx_wire "_meta") Std.Option.None))
      (#expect (== (Completions.parse prompt_ctx_wire) prompt_ctx))

      (let resource_min
        (Completions.Query
          .reference (Completions.Reference.Resource "file:///{path}")
          .name "path"
          .value ""))
      (let resource_min_wire (Completions.params resource_min))
      (#expect
        (== resource_min_wire
          (Std.Json.parse
            "{\"ref\":{\"type\":\"ref/resource\",\"uri\":\"file:///{path}\"},\"argument\":{\"name\":\"path\",\"value\":\"\"}}")))
      (#expect (== (Completions.parse resource_min_wire) resource_min))

      (let resource_ctx
        (Completions.Query
          .reference (Completions.Reference.Resource "git://{owner}/{repo}/tree/{branch}")
          .name "branch"
          .value "  main\n🚀 "
          .arguments (Std.Map (=> "owner" "acme") (=> "repo" "007") (=> "empty" ""))))
      (let resource_ctx_wire (Completions.params resource_ctx))
      (#expect (== (Completions.parse resource_ctx_wire) resource_ctx)))

    (test "parse accepts valid prompt/resource refs, optional title, _meta, empty context, and verbatim strings"
      (let with_title_and_meta
        (Completions.parse
          (Std.Json.parse
            "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"},\"ref\":{\"type\":\"ref/prompt\",\"name\":\"review\",\"title\":\"Code Review\"},\"argument\":{\"name\":\"lang\",\"value\":\"\"},\"context\":{}}")))
      (#expect
        (== with_title_and_meta
          (Completions.Query
            .reference (Completions.Reference.Prompt "review")
            .name "lang"
            .value ""
            .arguments (Std.Map.empty))))

      (let with_empty_ctx_args
        (Completions.parse
          (Std.Json.parse
            "{\"ref\":{\"type\":\"ref/resource\",\"uri\":\"test://items/{id}\"},\"argument\":{\"name\":\"id\",\"value\":\"null\"},\"context\":{\"arguments\":{}}}")))
      (#expect
        (== with_empty_ctx_args
          (Completions.Query
            .reference (Completions.Reference.Resource "test://items/{id}")
            .name "id"
            .value "null"
            .arguments (Std.Map.empty))))

      (let verbatim
        (Completions.parse
          (Std.Json.parse
            "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"  42\\ttrue \"},\"context\":{\"arguments\":{\"k1\":\"007\",\"k2\":\"false\",\"k3\":\"\"}}}")))
      (#expect (== (.value verbatim) "  42\ttrue "))
      (#expect (== (Std.Map.get (.arguments verbatim) "k1") (Std.Option.Some "007")))
      (#expect (== (Std.Map.get (.arguments verbatim) "k2") (Std.Option.Some "false")))
      (#expect (== (Std.Map.get (.arguments verbatim) "k3") (Std.Option.Some ""))))

    (test "parse rejects malformed params, references, arguments, and non-string context values"
      (for (raw [
          "null" "[]" "true" "42" "\"hello\""
          "{}"
          "{\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":null,\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":[],\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":\"ref/prompt\",\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":null,\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":123,\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/tool\",\"name\":\"t\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":null},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":42},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":true},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":[]},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":{}},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"uri\":\"file:///a\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\",\"title\":null},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\",\"title\":42},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\",\"title\":true},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/resource\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/resource\",\"uri\":\"\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/resource\",\"uri\":null},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/resource\",\"uri\":42},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/resource\",\"uri\":true},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/resource\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":null}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":[]}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":\"a\"}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"\",\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":null,\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":1,\"value\":\"v\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":null}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":42}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":true}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":[]}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":{}}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":null}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":[]}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":\"x\"}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":42}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":null}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":[]}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":\"x\"}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":1}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":{\"k\":null}}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":{\"k\":42}}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":{\"k\":1.5}}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":{\"k\":true}}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":{\"k\":[]}}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":{\"k\":{}}}}"
          "{\"ref\":{\"type\":\"ref/prompt\",\"name\":\"p\"},\"argument\":{\"name\":\"a\",\"value\":\"v\"},\"context\":{\"arguments\":{\"ok\":\"yes\",\"bad\":0}}}"])
        (#expect (expect_params_err (Std.Json.parse raw)))))

    (test "valid enforces 100-item cap and total/hasMore invariants"
      (let hundred (make_strings 100))
      (let hundred_one (make_strings 101))

      (#expect (Completions.valid (Completions.Suggestions .values [])))
      (#expect (Completions.valid (Completions.Suggestions .values [] .total (Std.Option.Some 0) .has_more (Std.Option.Some false))))
      (#expect (Completions.valid (Completions.Suggestions .values [] .total (Std.Option.Some 3) .has_more (Std.Option.Some true))))
      (#expect (Completions.valid (Completions.Suggestions .values [] .has_more (Std.Option.Some true))))
      (#expect (Completions.valid (Completions.Suggestions .values [] .has_more (Std.Option.Some false))))
      (#expect (Completions.valid (Completions.Suggestions .values ["a" "b"] .total (Std.Option.Some 2))))
      (#expect (Completions.valid (Completions.Suggestions .values ["a" "b"] .total (Std.Option.Some 5))))
      (#expect (Completions.valid (Completions.Suggestions .values ["a" "b"] .total (Std.Option.Some 2) .has_more (Std.Option.Some false))))
      (#expect (Completions.valid (Completions.Suggestions .values ["a" "b"] .total (Std.Option.Some 5) .has_more (Std.Option.Some true))))
      (#expect (Completions.valid (Completions.Suggestions .values hundred)))
      (#expect (Completions.valid (Completions.Suggestions .values hundred .total (Std.Option.Some 100) .has_more (Std.Option.Some false))))
      (#expect (Completions.valid (Completions.Suggestions .values hundred .total (Std.Option.Some 101) .has_more (Std.Option.Some true))))

      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values hundred_one))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values hundred_one .total (Std.Option.Some 101) .has_more (Std.Option.Some false)))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values [] .total (Std.Option.Some -1)))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values ["a" "b"] .total (Std.Option.Some 1)))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values [] .total (Std.Option.Some 0) .has_more (Std.Option.Some true)))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values ["a" "b"] .total (Std.Option.Some 2) .has_more (Std.Option.Some true)))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values ["a" "b"] .total (Std.Option.Some 5) .has_more (Std.Option.Some false)))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values hundred .total (Std.Option.Some 100) .has_more (Std.Option.Some true)))))
      (#expect (Std.Bool.not (Completions.valid (Completions.Suggestions .values hundred .total (Std.Option.Some 101) .has_more (Std.Option.Some false))))))

    (test "decode accepts valid completion subobjects at boundary and rejects malformed shapes or values"
      (let hundred_wire
        (Std.Wire.Value.Object
          (Std.Map
            (=> "values" (make_wire_strings 100))
            (=> "total" (Std.Wire.Value.Number "120"))
            (=> "hasMore" (Std.Wire.Value.Bool true)))))
      (let decoded_100 (Completions.decode hundred_wire))
      (#expect (== (Std.Array.len (.values decoded_100)) 100))
      (#expect (== (.total decoded_100) (Std.Option.Some 120)))
      (#expect (== (.has_more decoded_100) (Std.Option.Some true)))

      (let hundred_one_wire
        (Std.Wire.Value.Object
          (Std.Map (=> "values" (make_wire_strings 101)))))
      (#expect (expect_protocol_err hundred_one_wire))

      (for (raw [
          "null" "[]" "true" "42" "\"x\""
          "{}"
          "{\"values\":null}"
          "{\"values\":{}}"
          "{\"values\":\"a\"}"
          "{\"values\":42}"
          "{\"values\":true}"
          "{\"values\":[null]}"
          "{\"values\":[42]}"
          "{\"values\":[true]}"
          "{\"values\":[[]]}"
          "{\"values\":[{}]}"
          "{\"values\":[\"ok\",1]}"
          "{\"values\":[],\"total\":null}"
          "{\"values\":[],\"total\":1.5}"
          "{\"values\":[],\"total\":1.0}"
          "{\"values\":[],\"total\":1e2}"
          "{\"values\":[],\"total\":\"10\"}"
          "{\"values\":[],\"total\":true}"
          "{\"values\":[],\"total\":[]}"
          "{\"values\":[],\"total\":{}}"
          "{\"values\":[],\"total\":-1}"
          "{\"values\":[],\"total\":999999999999999999999999999999}"
          "{\"values\":[\"a\",\"b\"],\"total\":1}"
          "{\"values\":[],\"hasMore\":null}"
          "{\"values\":[],\"hasMore\":0}"
          "{\"values\":[],\"hasMore\":1}"
          "{\"values\":[],\"hasMore\":\"true\"}"
          "{\"values\":[],\"hasMore\":\"false\"}"
          "{\"values\":[],\"hasMore\":[]}"
          "{\"values\":[],\"hasMore\":{}}"
          "{\"values\":[],\"total\":0,\"hasMore\":true}"
          "{\"values\":[\"a\",\"b\"],\"total\":2,\"hasMore\":true}"
          "{\"values\":[\"a\",\"b\"],\"total\":5,\"hasMore\":false}"])
        (#expect (expect_protocol_err (Std.Json.parse raw)))))

    (test "match_prefix filters in order, handles limits and 100-item cap, and always returns valid Suggestions"
      (let langs ["python" "pytorch" "pyside" "Python" "rust" "ruby" "pydantic" "pyyaml"])

      (let py_all (Completions.match_prefix langs "py"))
      (#expect
        (== py_all
          (Completions.Suggestions
            .values ["python" "pytorch" "pyside" "pydantic" "pyyaml"]
            .total (Std.Option.Some 5)
            .has_more (Std.Option.Some false))))
      (#expect (Completions.valid py_all))

      (let py_limited (Completions.match_prefix langs "py" (~limit 3)))
      (#expect
        (== py_limited
          (Completions.Suggestions
            .values ["python" "pytorch" "pyside"]
            .total (Std.Option.Some 5)
            .has_more (Std.Option.Some true))))
      (#expect (Completions.valid py_limited))

      (let empty_prefix (Completions.match_prefix ["a" "b"] ""))
      (#expect
        (== empty_prefix
          (Completions.Suggestions
            .values ["a" "b"]
            .total (Std.Option.Some 2)
            .has_more (Std.Option.Some false))))

      (let no_match (Completions.match_prefix langs "go"))
      (#expect
        (== no_match
          (Completions.Suggestions
            .values []
            .total (Std.Option.Some 0)
            .has_more (Std.Option.Some false))))

      (let zero_limit_with_matches (Completions.match_prefix langs "py" (~limit 0)))
      (#expect
        (== zero_limit_with_matches
          (Completions.Suggestions
            .values []
            .total (Std.Option.Some 5)
            .has_more (Std.Option.Some true))))
      (#expect (Completions.valid zero_limit_with_matches))

      (let neg_limit_no_matches (Completions.match_prefix langs "go" (~limit -5)))
      (#expect
        (== neg_limit_no_matches
          (Completions.Suggestions
            .values []
            .total (Std.Option.Some 0)
            .has_more (Std.Option.Some false))))
      (#expect (Completions.valid neg_limit_no_matches))

      (let many (make_strings 125))
      (let capped_default (Completions.match_prefix many "item-"))
      (#expect (== (Std.Array.len (.values capped_default)) 100))
      (#expect (== (Std.Array.at (.values capped_default) 0) "item-0"))
      (#expect (== (Std.Array.at (.values capped_default) 99) "item-99"))
      (#expect (== (.total capped_default) (Std.Option.Some 125)))
      (#expect (== (.has_more capped_default) (Std.Option.Some true)))
      (#expect (Completions.valid capped_default))

      (let capped_over (Completions.match_prefix many "item-" (~limit 500)))
      (#expect (== capped_over capped_default))
      (#expect (Completions.valid capped_over)))

    (test "Provider type alias and complete helper preserve effects, propagate errors, and guard output validity"
      (let pure_provider
        (type (Completions.Provider String))
        (fn ((query Completions.Query) (ctx String))
          (returns (at (global) Completions.Suggestions))
          (errors (:mcp.params String) (:mcp.internal String))
          (match (.reference query)
            ((Completions.Reference.Prompt "code_review")
              (if (== (.name query) "framework")
                (match (Std.Map.get (.arguments query) "language")
                  ((Std.Option.Some "python")
                    (Completions.match_prefix ["flask" "fastapi" "django"] (.value query)))
                  (_ (Completions.match_prefix [ctx] (.value query))))
                (error (:mcp.params "Unknown argument"))))
            ((Completions.Reference.Resource "file:///{path}")
              (Completions.match_prefix ["src/main.rs" "src/lib.rs"] (.value query)))
            (_ (error (:mcp.internal "Unsupported reference"))))))

      (let q_flask
        (Completions.Query
          .reference (Completions.Reference.Prompt "code_review")
          .name "framework"
          .value "f"
          .arguments (Std.Map (=> "language" "python"))))
      (let res_flask (Completions.complete pure_provider q_flask "fallback"))
      (#expect
        (== res_flask
          (Completions.Suggestions
            .values ["flask" "fastapi"]
            .total (Std.Option.Some 2)
            .has_more (Std.Option.Some false))))

      (let q_bad_arg
        (Completions.Query
          .reference (Completions.Reference.Prompt "code_review")
          .name "other"
          .value ""))
      (#expect
        (match (Completions.complete pure_provider q_bad_arg "fallback")
          ((error (:mcp.params msg)) (== msg "Unknown argument"))
          ((error (:mcp.internal _)) false)
          (_ false)))

      (let q_bad_ref
        (Completions.Query
          .reference (Completions.Reference.Prompt "unknown")
          .name "x"
          .value ""))
      (#expect
        (match (Completions.complete pure_provider q_bad_ref "fallback")
          ((error (:mcp.internal msg)) (== msg "Unsupported reference"))
          ((error (:mcp.params _)) false)
          (_ false)))

      (let traced_provider
        (type (Completions.Provider Unit (effects Trace)))
        (fn ((query Completions.Query) (_ctx Unit))
          (returns (at (global) Completions.Suggestions))
          (effects Trace)
          (errors (:mcp.params String) (:mcp.internal String))
          (do
            (Trace (.name query))
            (Completions.match_prefix ["alpha" "beta"] (.value query)))))

      (let (mut seen_tag) "")
      (let traced_res
        (match
          (Completions.complete traced_provider
            (Completions.Query
              .reference (Completions.Reference.Resource "file:///{path}")
              .name "path"
              .value "a")
            ())
          (ok ok)
          ((effect (Trace tag)) (do (set seen_tag tag) ()))))
      (#expect (== seen_tag "path"))
      (#expect (== (.values traced_res) ["alpha"]))

      (let oversized_provider
        (type (Completions.Provider Unit))
        (fn ((_query Completions.Query) (_ctx Unit))
          (returns (at (global) Completions.Suggestions))
          (errors (:mcp.params String) (:mcp.internal String))
          (Completions.Suggestions .values (make_strings 101))))
      (#expect
        (match
          (Completions.complete oversized_provider
            (Completions.Query
              .reference (Completions.Reference.Prompt "p")
              .name "a"
              .value "")
            ())
          ((error (:mcp.internal msg)) (Std.Bool.not (Std.String.is_empty msg)))
          ((error (:mcp.params _)) false)
          (_ false)))

      (let inconsistent_provider
        (type (Completions.Provider Unit))
        (fn ((_query Completions.Query) (_ctx Unit))
          (returns (at (global) Completions.Suggestions))
          (errors (:mcp.params String) (:mcp.internal String))
          (Completions.Suggestions
            .values ["a"]
            .total (Std.Option.Some 5)
            .has_more (Std.Option.Some false))))
      (#expect
        (match
          (Completions.complete inconsistent_provider
            (Completions.Query
              .reference (Completions.Reference.Prompt "p")
              .name "a"
              .value "")
            ())
          ((error (:mcp.internal msg)) (Std.Bool.not (Std.String.is_empty msg)))
          ((error (:mcp.params _)) false)
          (_ false))))))
