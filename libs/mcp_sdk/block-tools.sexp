(mount Std)

(add
  (module BlockTools
    (doc "No-argument tools serving validated MCP content blocks, including audio and embedded resources.")
    (type Tool
      (record
        (.name String)
        (.description String)
        (.content (Std.Array Std.Wire.Value))
        (.is_error Bool (= false))))

    (fn find ((items (Std.Array Tool)) (name String))
      (returns (Std.Option Tool)) (effects) (errors)
      (Std.Array.find items (~f (fn ((t Tool)) (== (.name t) name)))))))
