(mount Std)

(add
  (module AuthClient
    (doc "Keep each grant and its client credentials bound to one issuer, resource and HTTP connection.")
    (type Binding (meta (derive None))
      (record
        (.server AuthDiscovery.Server)
        (.resource String)
        (.metadata (Std.Option String))
        (.client OAuthFlow.Client)))

    (type Grant (meta (derive None))
      (record (.binding (Std.Option Binding) (= Std.Option.None)) (.tokens OAuthFlow.Tokens) (.issued_ns Int)))

    (type Proof (types (effects 'e))
      (fn (String (Std.Option String)) (at (global) String)
        (effects Std.Time.Clock.Service 'e) (errors (:mcp.auth String))))

    (type Provider (types (effects 'e)) (meta (derive None))
      (record
        (.endpoint String)
        (.proof (at (global) (Std.Option (Proof 'e))) (= Std.Option.None))
        (.respond (at (global) (fn ((at (global) (Std.Option Grant)) Int (Std.Array Std.Http.Header))
          (at (global) Grant) (effects OAuthHttp.Effects 'e) (errors (:mcp.auth String)))))))

    (type Consent (types (effects 'e)) (fn (String) (at (global) String) (effects 'e) (errors (:mcp.auth String))))
    (type SelectIssuer (types (effects 'e))
      (fn (AuthDiscovery.Resource) (at (global) String) (effects 'e) (errors (:mcp.auth String))))

    (type Registration (types (effects 'e)) (meta (derive None))
      (variant
        (Registered String OAuthFlow.Client)
        (Dynamic String String (at (global) (SelectIssuer 'e)))))

    (type Options (types (effects 'e)) (meta (derive None))
      (record
        (.endpoint String)
        (.registration (at (global) (Registration 'e)))
        (.consent (at (global) (Consent 'e)))
        (.redirect String)
        (.key (at (global) (Std.Option OAuthProof.Key)))
        (.offline Bool)
        (.loopback Bool)
        (.timeout_ms Int)))

    (fn expired ((grant Grant)) (returns Bool) (effects Std.Time.Clock.Service) (errors)
      (match (.expires_in (.tokens grant))
        (Std.Option.None false)
        ((Std.Option.Some seconds)
          (>= (/ (- (Std.Time.Clock.Service.monotonic_nanos) (.issued_ns grant)) 1000000000) seconds))))

    (fn protected_resource ((endpoint String) (local Bool) (timeout Int) (metadata (Std.Option String)))
      (returns (at (global) AuthDiscovery.Resource)) (effects OAuthHttp.Effects) (errors (:mcp.auth String))
      (do
        (let urls (match metadata
          ((Std.Option.Some url) [url])
          (_ (AuthDiscovery.resource_urls endpoint local))))
        (let raw (OAuthHttp.discover urls endpoint local timeout))
        (AuthDiscovery.resource raw endpoint local)))

    (fn bind
      (types (effects 'e))
      ((options (at (global) (Options 'e))) (resource (at (global) AuthDiscovery.Resource))
        (metadata (at (global) (Std.Option String))))
      (returns (at (global) Binding)) (effects OAuthHttp.Effects 'e) (errors (:mcp.auth String))
      (do
        ; Only an application decision can authorize the first request to an issuer.
        (let issuer (match (.registration options)
          ((Registration.Registered pinned _) pinned)
          ((Registration.Dynamic _ _ choose) (choose resource))))
        (if (Std.Bool.not (AuthHeaders.includes (.issuers resource) [issuer]))
          (error (:mcp.auth "Protected resource does not list the selected OAuth issuer")))
        (let local (.loopback options))
        (let timeout (.timeout_ms options))
        (let raw (OAuthHttp.discover (AuthDiscovery.server_urls issuer local) issuer local timeout))
        (let server (AuthDiscovery.server raw issuer local))
        (if (Std.Option.is_some (.key options))
          (do
            (let algorithms (Std.Option.with_default (Std.Wire.Value.get raw "dpop_signing_alg_values_supported")
              (~default Std.Wire.Value.Null)))
            (if (Std.Bool.not (AuthDiscovery.array_contains
                (AuthDiscovery.parse_string_list algorithms AuthDiscovery.valid_token "Expected DPoP signing algorithms") "ES256"))
              (error (:mcp.auth "Issuer does not support ES256 DPoP proofs")))))
        (let _authorize (OAuthHttp.trusted (.authorize server) issuer local))
        (let _token (OAuthHttp.trusted (.token server) issuer local))
        (let client
          (match (.registration options)
            ((Registration.Registered _ client)
              (do
                (if (&& (Std.String.contains (.id client) (~needle "://")) (Std.Bool.not (.cimd server)))
                  (error (:mcp.auth "Issuer does not support client ID metadata documents. Use a registered client ID")))
                (if (&& (Std.Bool.not (Std.Array.is_empty (.methods server)))
                        (Std.Bool.not (AuthHeaders.includes (.methods server) [(.method client)])))
                  (error (:mcp.auth "Issuer does not support the configured token authentication method")))
                client))
            ((Registration.Dynamic name kind _)
              (OAuthRegistration.register server name kind (.redirect options) local timeout))))
        (Binding .server server .resource (.resource resource) .metadata metadata .client client)))

    (fn issue (types (effects 'e))
      ((options (Options 'e)) (binding (at (global) Binding)) (form OAuthFlow.Form)
        (scopes (at (global) (Std.Array String))) (?refresh (at (global) String)))
      (returns (at (global) Grant)) (effects OAuthHttp.Effects Std.Crypto.Random.Service) (errors (:mcp.auth String))
      (do
        (let issued (Std.Time.Clock.Service.monotonic_nanos))
        (let tokens (OAuthHttp.redeem (.server binding) form (.loopback options) (.timeout_ms options) (?key (.key options))))
        (Grant .binding (Std.Option.Some binding) .issued_ns issued
          .tokens (with tokens
            .scopes (if (Std.Array.is_empty (.scopes tokens)) scopes (.scopes tokens))
            .refresh (if (Std.Option.is_some (.refresh tokens)) (.refresh tokens) refresh)))))

    (fn authorize
      (types (effects 'e))
      ((options (Options 'e)) (binding (at (global) Binding)) (requested (Std.Array String)))
      (returns (at (global) Grant)) (effects OAuthHttp.Effects Std.Crypto.Random.Service 'e) (errors (:mcp.auth String))
      (do
        (let server (.server binding))
        ; A resource challenge cannot opt the user into long-lived offline access.
        (let allowed (type (Std.Array.Buf String)) (Std.Array.Buf.new))
        (for (scope requested)
          (if (!= scope "offline_access") (Std.Array.Buf.push allowed (Std.Clone.clone scope))))
        (if (&& (.offline options) (AuthHeaders.includes (.scopes server) ["offline_access"]))
          (Std.Array.Buf.push allowed "offline_access"))
        (let scopes (Std.Array.Buf.take allowed))
        (let pending (OAuthFlow.begin (.authorize server) (.issuer server) (.iss server)
          (.client binding) (.redirect options) (.resource binding) scopes))
        (let callback (options.consent (.url pending)))
        (issue options binding (OAuthFlow.exchange pending callback) scopes)))

    (fn respond
      (types (effects 'e))
      ((options (at (global) (Options 'e))) (prior (at (global) (Std.Option Grant)))
        (status Int) (headers (Std.Array Std.Http.Header)))
      (returns (at (global) Grant)) (effects OAuthHttp.Effects Std.Crypto.Random.Service 'e) (errors (:mcp.auth String))
      (do
        (let scheme (if (Std.Option.is_some (.key options)) "DPoP" "Bearer"))
        (let challenge (Std.Option.with_default (AuthHeaders.challenge headers ~scheme) (~default (AuthHeaders.Challenge))))
        (let required (.scopes challenge))
        (if (&& (== status 403) (|| (!= (.error challenge) (Std.Option.Some "insufficient_scope"))
                                    (Std.Array.is_empty required)))
          (error (:mcp.auth "Forbidden by the MCP resource")))
        (if (&& (== status 401) (&& (Std.Option.is_some (.error challenge))
                                   (!= (.error challenge) (Std.Option.Some "invalid_token"))))
          (error (:mcp.auth "MCP resource rejected the authorization request")))
        ; Revalidate the resource before spending a refresh token or asking for more scopes.
        (let previous (match prior
          (Std.Option.None Std.Option.None)
          ((Std.Option.Some grant) (.binding grant))))
        (let metadata (match previous
          ((Std.Option.Some old) (when (Std.Option.is_none (.metadata challenge))) (.metadata old))
          (_ (.metadata challenge))))
        (let resource (protected_resource (.endpoint options) (.loopback options) (.timeout_ms options) metadata))
        (match (tuple prior previous)
          ((tuple _ (Std.Option.Some old)) (when (!= (.resource resource) (.resource old)))
            (error (:mcp.auth "The protected resource changed during authorization")))
          ((tuple (Std.Option.Some grant) (Std.Option.Some old))
            (when (AuthHeaders.includes (.issuers resource) [(.issuer (.server old))]))
            (do
              (let binding (with old .metadata metadata))
              (let tokens (.tokens grant))
              (let scopes (.scopes tokens))
              (if (&& (== status 403) (AuthHeaders.includes scopes required))
                (error (:mcp.auth "MCP resource rejected already granted scopes")))
              (match (.refresh tokens)
                ((Std.Option.Some refresh) (when (== status 401))
                  (issue options binding (OAuthFlow.refresh (.client binding) (.resource binding) refresh [])
                    scopes (~refresh refresh)))
                (_ (authorize options binding (AuthHeaders.union scopes required))))))
          ; Never send the old client ID, token or grant to a replacement issuer.
          (_ (authorize options (bind options resource metadata)
            (if (Std.Array.is_empty required) (.scopes resource) required))))))

    (fn oauth
      (doc "Consent returns the full redirect URL. Dynamic registration additionally requires issuer approval.")
      (types (effects 'e))
      ((endpoint String) (~registration (at (global) (Registration 'e))) (~redirect String)
        (~consent (at (global) (Consent 'e))) (?loopback Bool (= false))
        (?key (at (global) OAuthProof.Key)) (?offline Bool (= false)) (?timeout_ms Int (= 30000)))
      (returns (at (global) (Provider (effects Std.Crypto.Random.Service 'e)))) (effects) (errors (:mcp.auth String))
      (do
        (if (<= timeout_ms 0) (error (:mcp.auth "Expected a positive OAuth timeout")))
        (let _resource (OAuthHttp.trusted endpoint endpoint loopback))
        (let _redirect (OAuthHttp.trusted redirect redirect true))
        (let _parsed (OAuthFlow.parse_redirect_uri redirect))
        (if (let (Registration.Registered issuer client) registration)
          (do
            (if (Std.Bool.not (AuthDiscovery.valid_issuer issuer loopback))
              (error (:mcp.auth "Invalid configured OAuth issuer")))
            (OAuthFlow.validate_client client)
            (if (Std.String.contains (.id client) (~needle "://"))
              (do
                (let doc (OAuthHttp.trusted (.id client) (.id client) false))
                (if (== (Std.Url.Web.path doc) "/")
                  (error (:mcp.auth "Expected a path in the client ID metadata URL")))))))
        (let opts (Options .key key .endpoint (Std.Clone.clone endpoint) .registration registration .consent consent
          .redirect (Std.Clone.clone redirect) .loopback loopback .offline offline .timeout_ms timeout_ms))
        (let proof (type (at (global) (Std.Option (Proof (effects Std.Crypto.Random.Service 'e)))))
          (match key
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some signer) (Std.Option.Some (fn ((access String) (nonce (Std.Option String)))
              (OAuthProof.dpop signer (.endpoint opts) (Std.Option.Some access) nonce))))))
        (Provider .endpoint (.endpoint opts) .proof proof
          .respond (fn ((prior (at (global) (Std.Option Grant))) (status Int) (fields (Std.Array Std.Http.Header)))
            (respond opts prior status fields)))))

    (fn machine
      (doc "A non-interactive grant may only be issued to the pinned issuer after resource discovery. Never replay assertions.")
      (types (effects 'e))
      ((endpoint String) (issuer String) (credentials (at (global) OAuthGrants.Credentials))
        (?loopback Bool (= false)) (?timeout_ms Int (= 30000)))
      (returns (at (global) (Provider (effects Std.Crypto.Random.Service 'e)))) (effects) (errors (:mcp.auth String))
      (do
        (if (<= timeout_ms 0) (error (:mcp.auth "Expected a positive OAuth timeout")))
        (let url (Std.Clone.clone endpoint))
        (let pinned (Std.Clone.clone issuer))
        (let _target (OAuthHttp.trusted url url loopback))
        (if (Std.Bool.not (AuthDiscovery.valid_issuer pinned loopback)) (error (:mcp.auth "Invalid OAuth issuer")))
        (OAuthGrants.validate_credentials credentials loopback)
        (Provider .endpoint url
          .respond (fn ((prior (at (global) (Std.Option Grant))) (status Int) (fields (Std.Array Std.Http.Header)))
            (do
              (if (|| (!= status 401) (Std.Option.is_some prior))
                (error (:mcp.auth "Service grant expired or was rejected. Supply fresh credentials")))
              (let challenge (Std.Option.with_default (AuthHeaders.challenge fields) (~default (AuthHeaders.Challenge))))
              (let resource (protected_resource url loopback timeout_ms (.metadata challenge)))
              (if (Std.Bool.not (AuthHeaders.includes (.issuers resource) [pinned]))
                (error (:mcp.auth "Protected resource does not list the pinned issuer")))
              (let scopes (if (Std.Array.is_empty (.scopes challenge)) (.scopes resource) (.scopes challenge)))
              (let now (Std.Time.Clock.Service.monotonic_nanos))
              (Grant .issued_ns now .tokens (OAuthGrants.acquire credentials pinned (.resource resource) scopes loopback timeout_ms)))))))))
