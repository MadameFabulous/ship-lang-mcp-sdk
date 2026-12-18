(mount Std)

(add
  (module Inputs
    (doc "July multi-round-trip requests. Embedded inputs have map keys, never JSON-RPC IDs.")
    (type Fields (Std.Map String Std.Wire.Value))
    (type Request
      (variant (Sample Std.Wire.Value) (Elicit Std.Wire.Value) (ListRoots Std.Wire.Value)))
    (type Round
      (record
        (.requests (Std.Map String Request) (= (Std.Map.empty)))
        (.state (Std.Option String) (= Std.Option.None))))
    (type Support
      (record
        (.sampling Bool (= false))
        (.tools Bool (= false))
        (.context Bool (= false))
        (.roots Bool (= false))
        (.form Bool (= false))
        (.url Bool (= false))))

    (fn eligible ((method String)) (returns Bool) (effects) (errors)
      (matches method (or "tools/call" "resources/read" "prompts/get")))

    (fn roots () (returns (at (global) Request)) (effects) (errors)
      (Request.ListRoots (Std.Wire.Value.Object (Std.Map.empty))))

    (fn method ((input Request)) (returns (at (global) String)) (effects) (errors)
      (match input
        ((Request.Sample _) "sampling/createMessage")
        ((Request.Elicit _) "elicitation/create")
        ((Request.ListRoots _) "roots/list")))

    (fn params ((input Request)) (returns Std.Wire.Value) (effects) (errors)
      (match input
        ((Request.Sample p) p)
        ((Request.Elicit p) p)
        ((Request.ListRoots p) p)))

    (fn check ((input Request)) (returns Unit) (effects) (errors (:mcp.params String))
      (match input
        ((Request.Sample p) (Sampling.check p))
        ((Request.Elicit p) (Elicitation.check p))
        ((Request.ListRoots p) (Roots.check p))))

    (fn check_answer ((input Request) (answer Std.Wire.Value))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match input
        ((Request.Sample p) (Sampling.check_result p answer))
        ((Request.Elicit p) (Elicitation.check_result p answer))
        ((Request.ListRoots _) (Roots.check_result answer))))

    (fn object ((value Std.Wire.Value) (key String))
      (returns (Std.Option Fields)) (effects) (errors)
      (match (Std.Wire.Value.get value key)
        ((Std.Option.Some (Std.Wire.Value.Object fields)) (Std.Option.Some fields))
        (_ Std.Option.None)))

    (fn flag ((fields Fields) (key String)) (returns Bool) (effects) (errors)
      (matches (Std.Map.get fields key) (Std.Option.Some (Std.Wire.Value.Object _))))

    (fn declared ((params Std.Wire.Value)) (returns Support) (effects) (errors)
      (do
        (let meta (Std.Option.with_default (Std.Wire.Value.get params "_meta") (~default Std.Wire.Value.Null)))
        (let caps (Std.Option.with_default (object meta Protocol.capabilities_key) (~default (Std.Map.empty))))
        (let sampling (object (Std.Wire.Value.Object caps) "sampling"))
        (let options (Std.Option.with_default sampling (~default (Std.Map.empty))))
        (let elicit (object (Std.Wire.Value.Object caps) "elicitation"))
        (let modes (Std.Option.with_default elicit (~default (Std.Map.empty))))
        (Support .sampling (Std.Option.is_some sampling) .tools (flag options "tools")
          .context (flag options "context") .roots (flag caps "roots")
          .form (&& (Std.Option.is_some elicit) (|| (Std.Map.is_empty modes) (flag modes "form")))
          .url (flag modes "url"))))

    (fn enable ((fields (at (global) Fields)) (key String) (enabled Bool))
      (returns (at (global) Fields)) (effects) (errors)
      (if enabled
        (Std.Map.put fields (~key (Std.Clone.clone key)) (~value (Std.Wire.Value.Object (Std.Map.empty))))
        fields))

    (fn capabilities ((support Support)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut caps) (enable (Std.Map.empty) "roots" (.roots support)))
        (let sampling (enable (enable (Std.Map.empty) "tools" (.tools support)) "context" (.context support)))
        (if (|| (.sampling support) (Std.Bool.not (Std.Map.is_empty sampling)))
          (set caps (Std.Map.put caps (~key "sampling") (~value (Std.Wire.Value.Object sampling)))))
        (let modes (enable (enable (Std.Map.empty) "form" (.form support)) "url" (.url support)))
        (if (Std.Bool.not (Std.Map.is_empty modes))
          (set caps (Std.Map.put caps (~key "elicitation") (~value (Std.Wire.Value.Object modes)))))
        (Std.Wire.Value.Object caps)))

    (fn required ((round Round)) (returns Support) (effects) (errors)
      (do
        (let (mut need) (Support))
        (for (entry (Std.Map.entries (.requests round)))
          (match (.value entry)
            ((Request.ListRoots _) (set need (with need .roots true)))
            ((Request.Elicit p)
              (set need (if (Elicitation.is_url p) (with need .url true) (with need .form true))))
            ((Request.Sample p)
              (set need (with need .sampling true .tools (|| (.tools need) (Sampling.uses_tools p))
                .context (|| (.context need) (Sampling.uses_context p)))))))
        need))

    (fn allows ((support Support) (need Support)) (returns Bool) (effects) (errors)
      (do
        (let sampling (|| (.sampling support) (|| (.tools support) (.context support))))
        (match need
          (_ (when (&& (.roots need) (Std.Bool.not (.roots support)))) false)
          (_ (when (&& (.form need) (Std.Bool.not (.form support)))) false)
          (_ (when (&& (.url need) (Std.Bool.not (.url support)))) false)
          (_ (when (&& (.tools need) (Std.Bool.not (.tools support)))) false)
          (_ (when (&& (.context need) (Std.Bool.not (.context support)))) false)
          (_ (|| (Std.Bool.not (.sampling need)) sampling)))))

    (fn state ((raw Std.Wire.Value)) (returns (at (global) (Std.Option String)))
      (effects) (errors (:mcp.params String))
      (match (Std.Wire.Value.get raw "requestState")
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some (Std.Wire.Value.String value)) (Std.Option.Some (Std.Clone.clone value)))
        (_ (error (:mcp.params "Expected a requestState string")))))

    (fn with_state ((fields (at (global) Fields)) (round Round))
      (returns (at (global) Fields)) (effects) (errors)
      (match (.state round)
        (Std.Option.None fields)
        ((Std.Option.Some opaque)
          (Std.Map.put fields (~key "requestState") (~value (Std.Wire.Value.String (Std.Clone.clone opaque)))))))

    (fn check_round ((round Round)) (returns Unit) (effects) (errors (:mcp.params String))
      (do
        (if (&& (Std.Map.is_empty (.requests round)) (Std.Option.is_none (.state round)))
          (error (:mcp.params "Expected inputRequests or requestState")))
        (for (entry (Std.Map.entries (.requests round))) (check (.value entry)))))

    (fn requests_from_fields ((fields (at (global) Fields)))
      (returns (at (global) (Std.Map String Request))) (effects) (errors (:mcp.params String))
      (do
        (let (mut requests) (type (Std.Map String Request)) (Std.Map.empty))
        (for (entry (Std.Map.entries fields))
          (let value (.value entry))
          (for (key ["id" "jsonrpc" "result" "error"])
            (if (Std.Option.is_some (Std.Wire.Value.get value key))
              (error (:mcp.params "Expected an embedded request, without a JSON-RPC envelope"))))
          (let p (Std.Wire.Value.get value "params"))
          (let input
            (match (Std.Wire.Value.get value "method")
              ((Std.Option.Some (Std.Wire.Value.String "roots/list"))
                (Request.ListRoots (Std.Option.with_default p (~default (Std.Wire.Value.Object (Std.Map.empty))))))
              ((Std.Option.Some (Std.Wire.Value.String "sampling/createMessage"))
                (Request.Sample (Std.Option.with_default p (~default Std.Wire.Value.Null))))
              ((Std.Option.Some (Std.Wire.Value.String "elicitation/create"))
                (Request.Elicit (Std.Option.with_default p (~default Std.Wire.Value.Null))))
              (_ (error (:mcp.params "Unknown input request method")))))
          (set requests (Std.Map.put requests (~key (.key entry)) (~value input))))
        requests))

    (fn parse ((raw (at (global) Std.Wire.Value)))
      (returns (at (global) Round)) (effects) (errors (:mcp.params String))
      (do
        (if (!= (Std.Wire.Value.get raw "resultType") (Std.Option.Some (Std.Wire.Value.String "input_required")))
          (error (:mcp.params "Expected an input_required result")))
        (match (Std.Wire.Value.get raw "_meta")
          ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Object _))) ())
          (_ (error (:mcp.params "Expected an object for input_required metadata"))))
        (let requests (match (Std.Wire.Value.get raw "inputRequests")
          (Std.Option.None (Std.Map.empty))
          ((Std.Option.Some (Std.Wire.Value.Object fields)) (requests_from_fields fields))
          (_ (error (:mcp.params "Expected an inputRequests object")))))
        (let round (Round .requests requests .state (state raw)))
        (check_round round)
        round))

    (fn request_fields ((round Round)) (returns (at (global) Fields)) (effects) (errors)
      (do
        (let (mut requests) (type Fields) (Std.Map.empty))
        (for (entry (Std.Map.entries (.requests round)))
          (let input (.value entry))
          (let value (Std.Wire.Value.Object (Std.Map
            (=> "method" (Std.Wire.Value.String (method input)))
            (=> "params" (Std.Clone.clone (params input))))))
          (set requests (Std.Map.put requests (~key (Std.Clone.clone (.key entry))) (~value value))))
        requests))

    (fn encode ((round Round)) (returns (at (global) Std.Wire.Value))
      (effects) (errors (:mcp.params String))
      (do
        (check_round round)
        (let requests (request_fields round))
        (let base (with_state (Std.Map (=> "resultType" (Std.Wire.Value.String "input_required"))) round))
        (Std.Wire.Value.Object
          (if (Std.Map.is_empty requests) base
            (Std.Map.put base (~key "inputRequests") (~value (Std.Wire.Value.Object requests)))))))

    (fn strip ((fields Fields)) (returns Fields) (effects) (errors)
      (Std.Map.remove (Std.Map.remove fields "requestState") "inputResponses"))))
