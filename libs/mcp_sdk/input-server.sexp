(mount Std)

(add
  (module InputServer
    (doc "Resolve inputs before running a tool, reading a resource or rendering a prompt.")
    (type Step (types 'ctx) (meta (derive None))
      (variant Pass (Need Inputs.Round) (Ready 'ctx)))
    (type Handler (types 'ctx (effects 'e))
      (fn (Protocol.Request 'ctx) (Step 'ctx) (effects 'e)
        (errors (:mcp.params String) (:mcp.internal String))))

    (fn token
      (doc "Authenticate an application-supplied scope. Include the operation, arguments, authorized principal and stage.")
      ((key Std.Bytes) (scope String)) (returns (at (global) String)) (effects) (errors (:mcp.internal String))
      (do
        (if (< (Std.Bytes.len key) 32) (error (:mcp.internal "Use at least 32 random bytes for the state key")))
        (Std.Wire.Base64.encode (Std.Crypto.Hash.hmac_sha256 key (Std.String.to_bytes scope)))))

    (fn same_state ((left (Std.Option String)) (right (Std.Option String)))
      (returns Bool) (effects) (errors)
      (match (tuple left right)
        ((tuple Std.Option.None Std.Option.None) true)
        ((tuple (Std.Option.Some a) (Std.Option.Some b))
          (Std.Crypto.ct_equal (Std.String.to_bytes a) (Std.String.to_bytes b)))
        (_ false)))

    (fn collect
      (doc "Check the expected round and discard extra answers. None means the client still owes input.")
      ((request Protocol.Request) (round Inputs.Round))
      (returns (at (global) (Std.Option Inputs.Fields))) (effects)
      (errors (:mcp.params String) (:mcp.internal String))
      (do
        (match (Inputs.check_round round)
          ((error (:mcp.params msg)) (error (:mcp.internal msg)))
          (_ ()))
        (let params (.params request))
        (let state (Inputs.state params))
        (let responses (Std.Wire.Value.get params "inputResponses"))
        (let initial (&& (Std.Option.is_none responses) (Std.Option.is_none state)))
        (if (&& (Std.Bool.not initial) (Std.Bool.not (same_state state (.state round))))
          (error (:mcp.params "Unexpected or invalid requestState")))
        (let supplied
          (match responses
            (Std.Option.None (Std.Map.empty))
            ((Std.Option.Some (Std.Wire.Value.Object fields)) fields)
            (_ (error (:mcp.params "Expected an inputResponses object")))))
        (let (mut accepted) (type Inputs.Fields) (Std.Map.empty))
        (for (entry (Std.Map.entries (.requests round)))
          (if (let (Std.Option.Some answer) (Std.Map.get supplied (.key entry)))
            (do
              (Inputs.check_answer (.value entry) answer)
              (set accepted (Std.Map.put accepted (~key (Std.Clone.clone (.key entry)))
                (~value (Std.Clone.clone answer)))))))
        (if (|| initial
              (|| (!= (Std.Map.len accepted) (Std.Map.len (.requests round)))
                (Std.Bool.not (Inputs.allows (Inputs.declared params) (Inputs.required round)))))
          Std.Option.None
          (Std.Option.Some accepted))))

    (fn response ((request Protocol.Request) (round Inputs.Round))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let id (.id request))
        (let need (Inputs.required round))
        (match (Inputs.encode round)
          ((error (:mcp.params _)) (Protocol.error_response (Std.Option.Some id) Std.JsonRpc.internal_error "Invalid input request"))
          (value
            (if (Inputs.allows (Inputs.declared (.params request)) need)
              (Std.Wire.Value.Object (Std.Map
                (=> "jsonrpc" (Std.Wire.Value.String Std.JsonRpc.version))
                (=> "id" (Std.Clone.clone id))
                (=> "result" value)))
              (Protocol.error_response (Std.Option.Some id) -32021 "Missing required client capability"
                (~data (Std.Wire.Value.Object (Std.Map (=> "requiredCapabilities" (Inputs.capabilities need)))))))))))))
