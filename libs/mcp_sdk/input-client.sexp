(mount Std)

(add
  (module InputClient
    (type Handler (types (effects 'e))
      (record
        (.support Inputs.Support)
        (.max_rounds Int (= 8))
        (.answer (at (global) (fn (String Inputs.Request) (at (global) Std.Wire.Value)
          (effects 'e) (errors (:mcp.client String)))))))

    (fn support (types (effects 'e)) ((inputs (Std.Option (Handler 'e))))
      (returns Inputs.Support) (effects) (errors)
      (match inputs
        (Std.Option.None (Inputs.Support))
        ((Std.Option.Some h) (.support h))))

    (fn answers
      (doc "Reject the entire batch before asking for any answer if one request needs an undeclared capability.")
      (types (effects 'e))
      ((handler (Handler 'e)) (round Inputs.Round))
      (returns (at (global) Inputs.Fields)) (effects 'e) (errors (:mcp.protocol String) (:mcp.client String))
      (do
        (if (Std.Bool.not (Inputs.allows (.support handler) (Inputs.required round)))
          (error (:mcp.protocol "Server requested an undeclared client capability")))
        (let (mut answers) (type Inputs.Fields) (Std.Map.empty))
        (for (entry (Std.Map.entries (.requests round)))
          (let answer (handler.answer (.key entry) (.value entry)))
          (match (Inputs.check_answer (.value entry) answer)
            ((error (:mcp.params detail)) (error (:mcp.client (++ "Invalid input response: " detail))))
            (_ (set answers (Std.Map.put answers (~key (.key entry)) (~value answer))))))
        answers))

    (fn retry
      (doc "Validate the entire batch before asking for answers. Retry only with this round's fields.")
      (types (effects 'e))
      ((handler (Handler 'e)) (original Inputs.Fields) (raw (at (global) Std.Wire.Value)))
      (returns (at (global) Inputs.Fields)) (effects 'e) (errors (:mcp.protocol String) (:mcp.client String))
      (do
        (let round
          (match (Inputs.parse raw)
            ((error (:mcp.params msg)) (error (:mcp.protocol msg)))
            (parsed parsed)))
        (let answers (answers handler round))
        (let base (Inputs.with_state (Std.Clone.clone (Inputs.strip original)) round))
        (if (Std.Map.is_empty answers) base
          (Std.Map.put base (~key "inputResponses") (~value (Std.Wire.Value.Object answers))))))))
