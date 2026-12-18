(mount Std)

(add
  (module OAuthRegistration
    (doc "Opt-in RFC 7591 compatibility for clients without a pre-registration or metadata document.")

    (fn method ((server AuthDiscovery.Server)) (returns (at (global) String)) (effects) (errors (:mcp.auth String))
      (do
        (let methods (.methods server))
        (match methods
          (_ (when (AuthHeaders.includes methods ["none"])) "none")
          (_ (when (|| (Std.Array.is_empty methods) (AuthHeaders.includes methods ["client_secret_basic"])))
            "client_secret_basic")
          (_ (when (AuthHeaders.includes methods ["client_secret_post"])) "client_secret_post")
          (_ (error (:mcp.auth "No supported token authentication method for registration"))))))

    (fn metadata ((name String) (application_type String) (redirect String) (auth_method String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors (:mcp.auth String))
      (do
        (if (|| (Std.String.is_empty name) (Std.Bool.not (matches application_type (or "native" "web"))))
          (error (:mcp.auth "Registration requires a client name and a native or web application type")))
        (Std.Wire.Value.Object (Std.Map
          (=> "client_name" (Std.Wire.Value.String (Std.Clone.clone name)))
          (=> "application_type" (Std.Wire.Value.String (Std.Clone.clone application_type)))
          (=> "redirect_uris" (Std.Wire.Value.Array [(Std.Wire.Value.String (Std.Clone.clone redirect))]))
          (=> "grant_types" (Std.Wire.Value.Array [(Std.Wire.Value.String "authorization_code") (Std.Wire.Value.String "refresh_token")]))
          (=> "response_types" (Std.Wire.Value.Array [(Std.Wire.Value.String "code")]))
          (=> "token_endpoint_auth_method" (Std.Wire.Value.String (Std.Clone.clone auth_method)))))))

    (fn decode ((raw Std.Wire.Value) (redirect String) (requested String))
      (returns (at (global) OAuthFlow.Client)) (effects) (errors (:mcp.auth String))
      (do
        (if (Std.Option.is_some (Std.Wire.Value.get raw "error"))
          (error (:mcp.auth "OAuth client registration was rejected")))
        (let id (match (Std.Wire.Value.get raw "client_id")
          ((Std.Option.Some (Std.Wire.Value.String id)) (Std.Clone.clone id))
          (_ (error (:mcp.auth "Missing registered client ID")))))
        (if (let (Std.Option.Some redirects) (Std.Wire.Value.get raw "redirect_uris"))
          (if (!= redirects (Std.Wire.Value.Array [(Std.Wire.Value.String (Std.Clone.clone redirect))]))
            (error (:mcp.auth "Registered redirect does not match the requested redirect"))))
        (if (let (Std.Option.Some auth) (Std.Wire.Value.get raw "token_endpoint_auth_method"))
          (if (!= auth (Std.Wire.Value.String requested))
            (error (:mcp.auth "Registration changed the requested token authentication method"))))
        ; Only retain a secret for a negotiated confidential client.
        (let secret (match (Std.Wire.Value.get raw "client_secret")
          (Std.Option.None Std.Option.None)
          ((Std.Option.Some (Std.Wire.Value.String value))
            (if (== requested "none") Std.Option.None (Std.Option.Some (Std.Clone.clone value))))
          (_ (error (:mcp.auth "Invalid registered client secret")))))
        (let client (OAuthFlow.Client .id id .method (Std.Clone.clone requested) .secret secret))
        (OAuthFlow.validate_client client)
        client))

    (fn register ((server AuthDiscovery.Server) (name String) (application_type String) (redirect String)
        (loopback Bool) (timeout_ms Int))
      (returns (at (global) OAuthFlow.Client)) (effects OAuthHttp.Effects) (errors (:mcp.auth String))
      (do
        (let target (match (.registration server)
          ((Std.Option.Some url) (OAuthHttp.trusted url (.issuer server) loopback))
          (_ (error (:mcp.auth "Issuer does not offer dynamic registration. Use a registered client ID")))))
        (let requested (method server))
        (let document (metadata name application_type redirect requested))
        (let body (match (Std.Json.encode document)
          ((error _) (error (:mcp.auth "Could not encode OAuth client metadata")))
          (text (Std.String.to_bytes text))))
        (let headers [(Std.Http.Header.text "Accept" HttpMetadata.json)
                      (Std.Http.Header.text "Content-Type" HttpMetadata.json)])
        (let request (Std.Http.Request.make Std.Http.Method.Post target headers body))
        (match (OAuthHttp.fetch request timeout_ms (~expected 201))
          (Std.Option.None (error (:mcp.auth "Missing client registration response")))
          ((Std.Option.Some raw) (decode raw redirect requested)))))))
