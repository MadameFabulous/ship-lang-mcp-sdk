(mount Std)

(add
  (module Authorization
    (doc "OAuth protected resource. Only an application verifier can turn a credential into a principal.")
    (type Principal
      (record
        (.subject String)
        (.issuer String)
        (.audience String)
        (.expires_at Int)
        (.scopes (Std.Array String))))

    (type Verifier (fn (String) (at (global) (Std.Option Principal))))
    (type Requirements (fn (Protocol.Request) (at (global) (Std.Array String))))
    (type Permission (fn (Principal Protocol.Request) Bool))

    (type Policy (meta (derive None))
      (record
        (.resource String)
        (.issuers (Std.Array String))
        (.supported (Std.Array String))
        (.required (Std.Array String))
        (.metadata_url String)
        (.metadata_path String)
        (.verify (at (global) Verifier))
        (.require (at (global) (Std.Option Requirements)))
        (.allow (at (global) (Std.Option Permission)))))

    (fn valid_scopes ((scopes (Std.Array String))) (returns Bool) (effects) (errors)
      (Std.Bool.not (Std.Array.any scopes (~f (fn ((value String))
        (|| (== value "offline_access") (Std.Bool.not (AuthHeaders.valid_scope value))))))))

    (fn policy
      (doc "Configure the trusted public resource URL, allowed issuers and baseline and per-operation scopes.")
      ((~resource String) (~issuers (Std.Array String)) (~verify (at (global) Verifier))
        (?supported (Std.Array String) (= (Std.Array.empty)))
        (?required (Std.Array String) (= (Std.Array.empty)))
        (?require (at (global) Requirements)) (?allow (at (global) Permission))
        (?loopback Bool (= false)))
      (returns (at (global) Policy)) (effects) (errors (:mcp.auth String))
      (do
        (let target (AuthDiscovery.canonical resource loopback))
        (if (!= target resource) (error (:mcp.auth "Expected the canonical MCP resource URL without query or fragment")))
        (if (|| (Std.Array.is_empty issuers)
              (Std.Array.any issuers (~f (fn ((issuer String)) (Std.Bool.not (AuthDiscovery.valid_issuer issuer loopback))))))
          (error (:mcp.auth "Expected at least one valid authorization server issuer")))
        (if (Std.Bool.not (&& (valid_scopes supported) (valid_scopes required)))
          (error (:mcp.auth "Invalid protected resource scopes")))
        (let url (Std.Array.at (AuthDiscovery.resource_urls target loopback) 0))
        (let path (match (Std.Url.Web.parse url)
          ((error _) (error (:mcp.auth "Invalid metadata URL")))
          (parsed (Std.Url.Web.path parsed))))
        (Policy .resource target .issuers (Std.Clone.clone issuers) .supported (AuthHeaders.union supported required)
          .required (Std.Clone.clone required) .metadata_url url .metadata_path path
          .verify verify .require require .allow allow)))

    (fn metadata ((policy Policy)) (returns (at (global) Std.Http.Response)) (effects) (errors)
      (match (Std.Http.Response.json 200 (Std.Wire.Value.Object (Std.Map
          (=> "resource" (Std.Wire.Value.String (.resource policy)))
          (=> "authorization_servers" (Std.Wire.to_value (.issuers policy)))
          (=> "scopes_supported" (Std.Wire.to_value (.supported policy)))
          (=> "bearer_methods_supported" (Std.Wire.Value.Array [(Std.Wire.Value.String "header")])))))
        (response response)
        ((error _) (Std.Http.Response.empty 500))))

    (fn challenge ((policy Policy) (status Int) (scopes (Std.Array String)) (?reason String))
      (returns (at (global) Std.Http.Response)) (effects) (errors)
      (match (AuthHeaders.format (AuthHeaders.Challenge
          .metadata (Std.Option.Some (.metadata_url policy)) .scopes scopes .error reason))
        ((error _) (Std.Http.Response.empty 500))
        (value (Std.Http.Response.with_headers (Std.Http.Response.empty status)
          [(Std.Http.Header.text "WWW-Authenticate" value) (Std.Http.Header.text "Cache-Control" "no-store")]))))

    (fn safe_query ((query String)) (returns Bool) (effects) (errors)
      (match (Std.Url.decode_query query)
        ((error _) false)
        (fields (Std.Bool.not (Std.Array.any fields
          (~f (fn ((pair (Std.Entry String String))) (Std.String.eq_ignore_ascii_case (.key pair) "access_token"))))))))

    (fn valid ((policy Policy) (principal Principal) (now Int)) (returns Bool) (effects) (errors)
      (&& (> (.expires_at principal) now)
        (&& (== (.audience principal) (.resource policy))
          (Std.Array.any (.issuers policy) (~f (fn ((issuer String)) (== issuer (.issuer principal))))))))

    (type Decision (variant (Grant Principal) (Deny Std.Http.Response)))

    (fn authenticate ((policy Policy) (headers (Std.Array Std.Http.Header)) (now Int))
      (returns (at (global) Decision)) (effects) (errors)
      (match (AuthHeaders.bearer headers)
        ((error _) (Decision.Deny (challenge policy 400 [] (~reason "invalid_request"))))
        (Std.Option.None (Decision.Deny (challenge policy 401 (.required policy))))
        ((Std.Option.Some token)
          (match (policy.verify token)
            ((Std.Option.Some principal) (when (valid policy principal now))
              (if (AuthHeaders.includes (.scopes principal) (.required policy))
                (Decision.Grant principal)
                (Decision.Deny (challenge policy 403 (.required policy) (~reason "insufficient_scope")))))
            (_ (Decision.Deny (challenge policy 401 (.required policy) (~reason "invalid_token"))))))))

    (fn denied ((policy Policy) (principal Principal) (request Protocol.Request))
      (returns (at (global) (Std.Option Std.Http.Response))) (effects) (errors)
      (do
        (let required
          (match (.require policy)
            (Std.Option.None (.required policy))
            ((Std.Option.Some required_for) (AuthHeaders.union (.required policy) (required_for request)))))
        (if (Std.Bool.not (valid_scopes required)) (Std.Option.Some (Std.Http.Response.empty 500))
          (if (Std.Bool.not (AuthHeaders.includes (.scopes principal) required))
            (Std.Option.Some (challenge policy 403 required (~reason "insufficient_scope")))
            (match (.allow policy)
              ((Std.Option.Some permits) (when (Std.Bool.not (permits principal request)))
                (Std.Option.Some (Std.Http.Response.empty 403)))
              (_ Std.Option.None))))))))
