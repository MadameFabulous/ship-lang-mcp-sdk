(mount Std)

(add
  (module Protocol
    (let version "2026-07-28")
    (let version_key "io.modelcontextprotocol/protocolVersion")
    (let capabilities_key "io.modelcontextprotocol/clientCapabilities")

    (type Request
      (doc "Validated envelope. Preserve all method parameters and extension metadata.")
      (record (.id Std.Wire.Value) (.method String) (.params Std.Wire.Value)))

    (type Incoming
      (variant (Call Request) (Cancel Std.Wire.Value) Ignore (Reject Std.Wire.Value)))

    (fn valid_id ((value Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match value
        ((Std.Wire.Value.String _) true)
        ((Std.Wire.Value.Number _) (== (Std.Wire.Value.kind value) Std.Wire.Kind.Int))
        (_ false)))

    (fn error_response
      (doc "July error responses omit an unreadable ID. The legacy encoder always writes an ID.")
      ((id (Std.Option Std.Wire.Value)) (code Int) (message String) (?data Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let error_fields
          (Std.Map
            (=> "code" (Std.Wire.Value.Number (Std.Int.to_string code)))
            (=> "message" (Std.Wire.Value.String (Std.Clone.clone message)))))
        (let detail
          (match data
            (Std.Option.None error_fields)
            ((Std.Option.Some d) (Std.Map.put error_fields (~key "data") (~value (Std.Clone.clone d))))))
        (let response
          (Std.Map
            (=> "jsonrpc" (Std.Wire.Value.String Std.JsonRpc.version))
            (=> "error" (Std.Wire.Value.Object detail))))
        (Std.Wire.Value.Object
          (match id
            (Std.Option.None response)
            ((Std.Option.Some key) (Std.Map.put response (~key "id") (~value (Std.Clone.clone key))))))))

    (fn reject
      ((id (Std.Option Std.Wire.Value)) (code Int) (message String) (?data Std.Wire.Value))
      (returns (at (global) Incoming)) (effects) (errors)
      (Incoming.Reject (error_response id code message (?data data))))

    (fn notification ((method String) (params (Std.Option Std.Wire.Value)))
      (returns (at (global) Incoming)) (effects) (errors)
      (match params
        (Std.Option.None Incoming.Ignore)
        ((Std.Option.Some (Std.Wire.Value.Object fields))
          (match (Std.Map.get fields "requestId")
            ((Std.Option.Some id)
              (if (&& (== method "notifications/cancelled") (valid_id id))
                (Incoming.Cancel (Std.Clone.clone id))
                Incoming.Ignore))
            (Std.Option.None Incoming.Ignore)))
        (_ Incoming.Ignore)))

    (fn check_meta
      ((request (at (global) Request)) (meta (Std.Map String Std.Wire.Value)))
      (returns (at (global) Incoming)) (effects) (errors)
      (do
        (let id (Std.Option.Some (.id request)))
        (match (Std.Map.get meta version_key)
          ((Std.Option.Some (Std.Wire.Value.String requested))
            (if (Std.String.is_empty requested)
              (reject id Std.JsonRpc.invalid_params "Expected a nonempty protocolVersion")
              (if (!= requested version)
                (reject id -32022 "Unsupported protocol version"
                  (~data (Std.Wire.Value.Object
                    (Std.Map
                      (=> "requested" (Std.Wire.Value.String (Std.Clone.clone requested)))
                      (=> "supported" (Std.Wire.Value.Array [(Std.Wire.Value.String version)]))))))
                (match (Std.Map.get meta capabilities_key)
                  ((Std.Option.Some (Std.Wire.Value.Object _))
                    ; Both mandatory fields are present. Only additional keys can request events.
                    (if (== (Std.Map.len meta) 2)
                      (Incoming.Call request)
                      (match (Events.parse meta)
                        ((error (:mcp.params msg)) (reject id Std.JsonRpc.invalid_params msg))
                        (_ (Incoming.Call request)))))
                  (_ (reject id Std.JsonRpc.invalid_params "Expected clientCapabilities object in params._meta"))))))
          (_ (reject id Std.JsonRpc.invalid_params "Expected protocolVersion string in params._meta")))))

    (fn validate
      (doc "Check per-request metadata after any transport-level comparisons.")
      ((request (at (global) Request))) (returns (at (global) Incoming)) (effects) (errors)
      (do
        (let id (Std.Option.Some (.id request)))
        (match (Std.Wire.Value.get (.params request) "_meta")
          (Std.Option.None
            (if (== (.method request) "initialize")
              (reject id Std.JsonRpc.method_not_found (++ "This server implements MCP " version))
              (reject id Std.JsonRpc.invalid_params "Missing params._meta")))
          ((Std.Option.Some (Std.Wire.Value.Object meta)) (check_meta request meta))
          (_ (reject id Std.JsonRpc.invalid_params "Expected params._meta object")))))

    (fn request
      ((id (at (global) Std.Wire.Value)) (method (at (global) String))
        (params (at (global) (Std.Option Std.Wire.Value))))
      (returns (at (global) Incoming)) (effects) (errors)
      (match params
        (Std.Option.None
          (Incoming.Call (Request .id id .method method .params (Std.Wire.Value.Object (Std.Map.empty)))))
        ((Std.Option.Some (Std.Wire.Value.Object fields))
          (Incoming.Call (Request .id id .method method .params (Std.Wire.Value.Object fields))))
        ((Std.Option.Some (Std.Wire.Value.Array _))
          (reject (Std.Option.Some id) Std.JsonRpc.invalid_params "Expected params object"))
        (_ (reject (Std.Option.Some id) Std.JsonRpc.invalid_request "Expected structured params"))))

    (fn envelope ((fields (at (global) (Std.Map String Std.Wire.Value))))
      (returns (at (global) Incoming)) (effects) (errors)
      (do
        (let id (Std.Map.get fields "id"))
        (let invalid_id
          (match id
            (Std.Option.None false)
            ((Std.Option.Some key) (Std.Bool.not (valid_id key)))))
        (if invalid_id
          (reject Std.Option.None Std.JsonRpc.invalid_request "Expected string or integer ID")
          (if (!= (Std.Map.get fields "jsonrpc") (Std.Option.Some (Std.Wire.Value.String Std.JsonRpc.version)))
            (reject id Std.JsonRpc.invalid_request "Expected JSON-RPC 2.0")
            (match (Std.Map.get fields "method")
              ((Std.Option.Some (Std.Wire.Value.String method))
                (if (Std.String.is_empty method)
                  (reject id Std.JsonRpc.invalid_request "Empty method")
                  (match id
                    (Std.Option.None (notification method (Std.Map.get fields "params")))
                    ((Std.Option.Some key) (request key method (Std.Map.get fields "params"))))))
              (_ (reject id Std.JsonRpc.invalid_request "Expected a string method")))))))

    (fn parse
      (doc "Check the JSON-RPC envelope. A Call still needs validate before dispatch.")
      ((raw Std.Bytes)) (returns (at (global) Incoming)) (effects) (errors)
      (match (Std.Json.parse_bytes raw)
        ((error _) (reject Std.Option.None Std.JsonRpc.parse_error "Invalid JSON"))
        ((Std.Wire.Value.Object fields) (envelope fields))
        (_ (reject Std.Option.None Std.JsonRpc.invalid_request "Expected a single JSON-RPC object"))))

    (fn decode ((raw Std.Bytes)) (returns (at (global) Incoming)) (effects) (errors)
      (match (parse raw)
        ((Incoming.Call req) (validate req))
        (other other)))))
