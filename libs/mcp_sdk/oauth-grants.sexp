(mount Std)

(add
  (module OAuthGrants
    (doc "Non-interactive OAuth 2.1 extension grants: client_credentials (Basic and private_key_jwt), RFC 7523 JWT-bearer (WIF), and SEP-990 enterprise-managed authorization (RFC 8693 token exchange + JWT-bearer).")

    (let grant_client_credentials "client_credentials")
    (let grant_jwt_bearer "urn:ietf:params:oauth:grant-type:jwt-bearer")
    (let grant_token_exchange "urn:ietf:params:oauth:grant-type:token-exchange")
    (let client_assertion_jwt_bearer "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
    (let token_type_id_token "urn:ietf:params:oauth:token-type:id_token")
    (let token_type_id_jag "urn:ietf:params:oauth:token-type:id-jag")

    (type Credentials
      (doc "Credentials for non-interactive OAuth 2.1 extension token grants.")
      (variant
        (Basic String String)
        (PrivateKey String String)
        (Workload String String)
        (Enterprise String String String String String String)))

    (module (behavior derived (Std.Clone Credentials)))

    (type Metadata
      (doc "Validated authorization server metadata for non-interactive OAuth token grants.")
      (record
        (.issuer String)
        (.token String)
        (.grants (Std.Array String))
        (.methods (Std.Array String))
        (.signing_algs (Std.Option (Std.Array String)) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Metadata)))

    (fn is_b64url_char ((b Int)) (returns Bool) (effects) (errors)
      (|| (&& (>= b 65) (<= b 90))
        (|| (&& (>= b 97) (<= b 122))
          (|| (&& (>= b 48) (<= b 57))
            (|| (== b 45) (== b 95))))))

    (fn decode_b64url_strict ((segment String))
      (returns (at (global) (Std.Option Std.Bytes))) (effects) (errors)
      (do
        (let len (Std.String.byte_len segment))
        (if (== len 0)
          Std.Option.None
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (while (&& ok (< i len))
              (if (Std.Bool.not (is_b64url_char (Std.Byte.to_int (Std.String.byte_at segment i))))
                (set ok false))
              (set i (+ i 1)))
            (if ok (Std.Wire.Base64.decode_url segment) Std.Option.None)))))

    (fn jwt_header_alg ((jwt String) (err_msg String))
      (returns (at (global) String)) (effects) (errors (:mcp.auth String))
      (do
        (let parts (Std.String.split jwt (~on ".")))
        (if (!= (Std.Array.len parts) 3)
          (error (:mcp.auth (Std.Clone.clone err_msg))))
        (let header_bytes
          (match (decode_b64url_strict (Std.Array.at parts 0))
            ((Std.Option.Some bytes) bytes)
            (Std.Option.None (error (:mcp.auth (Std.Clone.clone err_msg))))))
        (let payload_bytes
          (match (decode_b64url_strict (Std.Array.at parts 1))
            ((Std.Option.Some bytes) bytes)
            (Std.Option.None (error (:mcp.auth (Std.Clone.clone err_msg))))))
        (let sig_bytes
          (match (decode_b64url_strict (Std.Array.at parts 2))
            ((Std.Option.Some bytes)
              (if (> (Std.Bytes.len bytes) 0)
                bytes
                (error (:mcp.auth (Std.Clone.clone err_msg)))))
            (Std.Option.None (error (:mcp.auth (Std.Clone.clone err_msg))))))
        (let _sig sig_bytes)
        (let header_obj
          (match (Std.Json.parse_bytes header_bytes)
            ((error _) (error (:mcp.auth (Std.Clone.clone err_msg))))
            ((Std.Wire.Value.Object obj) obj)
            (_ (error (:mcp.auth (Std.Clone.clone err_msg))))))
        (let _payload_obj
          (match (Std.Json.parse_bytes payload_bytes)
            ((error _) (error (:mcp.auth (Std.Clone.clone err_msg))))
            ((Std.Wire.Value.Object obj) obj)
            (_ (error (:mcp.auth (Std.Clone.clone err_msg))))))
        (match (Std.Map.get header_obj "alg")
          ((Std.Option.Some (Std.Wire.Value.String alg))
            (if (&& (AuthDiscovery.valid_token alg)
                    (Std.Bool.not (Std.String.eq_ignore_ascii_case alg "none")))
              (Std.Clone.clone alg)
              (error (:mcp.auth (Std.Clone.clone err_msg)))))
          (_ (error (:mcp.auth (Std.Clone.clone err_msg)))))))

    (fn required_grant ((credentials Credentials)) (returns String) (effects) (errors)
      (match credentials
        ((Credentials.Basic _ _) grant_client_credentials)
        ((Credentials.PrivateKey _ _) grant_client_credentials)
        ((Credentials.Workload _ _) grant_jwt_bearer)
        ((Credentials.Enterprise _ _ _ _ _ _) grant_jwt_bearer)))

    (fn required_method ((credentials Credentials)) (returns String) (effects) (errors)
      (match credentials
        ((Credentials.Basic _ _) "client_secret_basic")
        ((Credentials.PrivateKey _ _) "private_key_jwt")
        ((Credentials.Workload _ _) "none")
        ((Credentials.Enterprise _ _ _ _ _ _) "client_secret_basic")))

    (fn metadata
      (doc "Validate authorization server metadata for non-interactive grants without requiring PKCE or authorization_code.")
      ((raw Std.Wire.Value) (expected String) (loopback Bool))
      (returns (at (global) Metadata)) (effects) (errors (:mcp.auth String))
      (do
        (if (Std.Bool.not (AuthDiscovery.valid_issuer expected loopback))
          (error (:mcp.auth "Invalid expected authorization server issuer URL")))
        (let obj
          (match raw
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.auth "Authorization server metadata must be a JSON object")))))
        (let doc_issuer
          (match (Std.Map.get obj "issuer")
            ((Std.Option.Some (Std.Wire.Value.String value)) value)
            (_ (error (:mcp.auth "Authorization server metadata missing valid issuer")))))
        (if (!= doc_issuer expected)
          (error (:mcp.auth "Authorization server metadata issuer does not match expected issuer")))
        (let token
          (match (Std.Map.get obj "token_endpoint")
            ((Std.Option.Some (Std.Wire.Value.String value))
              (do
                (let _trusted (OAuthHttp.trusted value expected loopback))
                (Std.Clone.clone value)))
            (_ (error (:mcp.auth "Authorization server metadata missing valid token_endpoint")))))
        ; RFC 8414 Section 2 default grant_types_supported is ["authorization_code", "implicit"].
        (let grants
          (match (Std.Map.get obj "grant_types_supported")
            (Std.Option.None ["authorization_code" "implicit"])
            ((Std.Option.Some value)
              (AuthDiscovery.parse_string_list value AuthDiscovery.valid_token
                "Authorization server metadata has invalid grant_types_supported"))))
        ; RFC 8414 Section 2 default token_endpoint_auth_methods_supported is ["client_secret_basic"].
        (let methods
          (match (Std.Map.get obj "token_endpoint_auth_methods_supported")
            (Std.Option.None ["client_secret_basic"])
            ((Std.Option.Some value)
              (AuthDiscovery.parse_string_list value AuthDiscovery.valid_token
                "Authorization server metadata has invalid token_endpoint_auth_methods_supported"))))
        (let signing_algs
          (match (Std.Map.get obj "token_endpoint_auth_signing_alg_values_supported")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some value)
              (Std.Option.Some
                (AuthDiscovery.parse_string_list value AuthDiscovery.valid_token
                  "Authorization server metadata has invalid token_endpoint_auth_signing_alg_values_supported")))))
        (Metadata
          .issuer (Std.Clone.clone doc_issuer)
          .token token
          .grants grants
          .methods methods
          .signing_algs signing_algs)))

    (fn validate_credentials ((credentials Credentials) (loopback Bool))
      (returns Unit) (effects) (errors (:mcp.auth String))
      (match credentials
        ((Credentials.Basic client_id secret)
          (OAuthFlow.validate_client
            (OAuthFlow.Client
              .id (Std.Clone.clone client_id)
              .secret (Std.Option.Some (Std.Clone.clone secret))
              .method "client_secret_basic")))
        ((Credentials.PrivateKey client_id pem)
          (do
            (if (Std.Bool.not (OAuthFlow.valid_vschar_nonempty client_id))
              (error (:mcp.auth "Invalid OAuth client identifier")))
            (if (Std.String.is_empty (Std.String.trim pem))
              (error (:mcp.auth "Invalid OAuth client private key")))))
        ((Credentials.Workload client_id jwt)
          (do
            (if (&& (Std.Bool.not (Std.String.is_empty client_id))
                    (Std.Bool.not (OAuthFlow.valid_vschar_nonempty client_id)))
              (error (:mcp.auth "Invalid OAuth client identifier")))
            (let _alg (jwt_header_alg jwt "Invalid OAuth workload JWT assertion"))
            ()))
        ((Credentials.Enterprise client_id secret idp_client_id idp_id_token idp_issuer idp_token_endpoint)
          (do
            (OAuthFlow.validate_client
              (OAuthFlow.Client
                .id (Std.Clone.clone client_id)
                .secret (Std.Option.Some (Std.Clone.clone secret))
                .method "client_secret_basic"))
            (if (Std.Bool.not (OAuthFlow.valid_vschar_nonempty idp_client_id))
              (error (:mcp.auth "Invalid OAuth IdP client identifier")))
            (let _alg (jwt_header_alg idp_id_token "Invalid OAuth IdP ID token"))
            (if (Std.Bool.not (AuthDiscovery.valid_issuer idp_issuer loopback))
              (error (:mcp.auth "Invalid OAuth IdP issuer URL")))
            (let _idp_target (OAuthHttp.trusted idp_token_endpoint idp_issuer loopback))
            ()))))

    (fn validate_server ((server Metadata) (credentials Credentials))
      (returns Unit) (effects) (errors (:mcp.auth String))
      (do
        (if (Std.Bool.not (AuthDiscovery.array_contains (.grants server) (required_grant credentials)))
          (error (:mcp.auth "Authorization server does not support the required OAuth grant type")))
        (if (Std.Bool.not (AuthDiscovery.array_contains (.methods server) (required_method credentials)))
          (error (:mcp.auth "Authorization server does not support the required token endpoint authentication method")))
        (if (matches credentials (Credentials.PrivateKey _ _))
          (if (let (Std.Option.Some algs) (.signing_algs server))
            (do
              (if (Std.Array.is_empty algs)
                (error (:mcp.auth "Authorization server advertises no token endpoint signing algorithms")))
              (if (Std.Array.any algs (~f (fn ((alg String)) (Std.String.eq_ignore_ascii_case alg "none"))))
                (error (:mcp.auth "Authorization server must not advertise none as a signing algorithm"))))))))

    (fn post_form
      ((target Std.Url.Web) (params (Std.Array (Std.Entry String String)))
        (authorization (Std.Option String)) (timeout_ms Int))
      (returns (at (global) Std.Wire.Value))
      (effects OAuthHttp.Effects)
      (errors (:mcp.auth String))
      (do
        (let (mut headers)
          [(Std.Http.Header.text "Accept" HttpMetadata.json)
           (Std.Http.Header.text "Content-Type" "application/x-www-form-urlencoded")])
        (if (let (Std.Option.Some auth) authorization)
          (set headers (Std.Array.push headers (Std.Http.Header.text "Authorization" auth))))
        (let body (Std.String.to_bytes (Std.Url.encode_query params)))
        (match (OAuthHttp.fetch (Std.Http.Request.make Std.Http.Method.Post target headers body) timeout_ms)
          (Std.Option.None (error (:mcp.auth "Missing OAuth token response")))
          ((Std.Option.Some raw) raw))))

    (fn decode_id_jag ((raw Std.Wire.Value))
      (returns (at (global) String)) (effects) (errors (:mcp.auth String))
      (match raw
        ((Std.Wire.Value.Object entries)
          (do
            (if (Std.Option.is_some (Std.Map.get entries "error"))
              (error (:mcp.auth "OAuth IdP token exchange returned an error")))
            (match (Std.Map.get entries "issued_token_type")
              ((Std.Option.Some (Std.Wire.Value.String issued))
                (if (!= issued token_type_id_jag)
                  (error (:mcp.auth "OAuth IdP token exchange must issue an ID-JAG token"))))
              (_ (error (:mcp.auth "OAuth IdP token exchange must issue an ID-JAG token"))))
            (match (Std.Map.get entries "token_type")
              ((Std.Option.Some (Std.Wire.Value.String tt))
                (if (Std.Bool.not (Std.String.eq_ignore_ascii_case tt "N_A"))
                  (error (:mcp.auth "OAuth IdP token exchange must return token_type N_A"))))
              (_ (error (:mcp.auth "OAuth IdP token exchange must return token_type N_A"))))
            (match (Std.Map.get entries "access_token")
              ((Std.Option.Some (Std.Wire.Value.String jag))
                (do
                  (let _alg (jwt_header_alg jag "Invalid ID-JAG assertion in token exchange response"))
                  (Std.Clone.clone jag)))
              (_ (error (:mcp.auth "Missing ID-JAG assertion in token exchange response"))))))
        (_ (error (:mcp.auth "OAuth IdP token exchange response must be a JSON object")))))

    (fn exchange_id_jag
      ((idp_client_id String) (idp_id_token String) (idp_issuer String) (idp_token_endpoint String)
        (audience String) (resource String) (scopes (Std.Array String))
        (loopback Bool) (timeout_ms Int))
      (returns (at (global) String))
      (effects OAuthHttp.Effects)
      (errors (:mcp.auth String))
      (do
        (let target (OAuthHttp.trusted idp_token_endpoint idp_issuer loopback))
        (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
        (Std.Array.Buf.push params (Std.Entry .key "grant_type" .value grant_token_exchange))
        (Std.Array.Buf.push params (Std.Entry .key "requested_token_type" .value token_type_id_jag))
        (Std.Array.Buf.push params (Std.Entry .key "audience" .value (Std.Clone.clone audience)))
        (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone resource)))
        (Std.Array.Buf.push params (Std.Entry .key "subject_token" .value (Std.Clone.clone idp_id_token)))
        (Std.Array.Buf.push params (Std.Entry .key "subject_token_type" .value token_type_id_token))
        (Std.Array.Buf.push params (Std.Entry .key "client_id" .value (Std.Clone.clone idp_client_id)))
        (if (Std.Bool.not (Std.Array.is_empty scopes))
          (Std.Array.Buf.push
            params
            (Std.Entry .key "scope" .value (Std.String.join scopes (~sep " ")))))
        (let raw (post_form target (Std.Array.Buf.take params) Std.Option.None timeout_ms))
        (decode_id_jag raw)))

    (fn push_optional_scope
      ((params (Std.Array.Buf (Std.Entry String String))) (scopes (Std.Array String)))
      (returns Unit) (effects) (errors)
      (if (Std.Bool.not (Std.Array.is_empty scopes))
        (Std.Array.Buf.push
          params
          (Std.Entry .key "scope" .value (Std.String.join scopes (~sep " "))))))

    (fn acquire
      (doc "Discover trusted authorization server metadata for a pinned issuer and acquire a Bearer token using the configured grant.")
      ((credentials Credentials) (issuer String) (resource String)
        (scopes (Std.Array String)) (loopback Bool) (timeout_ms Int))
      (returns (at (global) OAuthFlow.Tokens))
      (effects OAuthHttp.Effects Std.Crypto.Random.Service)
      (errors (:mcp.auth String))
      (do
        (if (<= timeout_ms 0)
          (error (:mcp.auth "Expected a positive OAuth timeout")))
        (if (Std.Bool.not (AuthDiscovery.valid_issuer issuer loopback))
          (error (:mcp.auth "Invalid authorization server issuer URL")))
        (if (Std.Bool.not (AuthDiscovery.valid_issuer resource loopback))
          (error (:mcp.auth "Invalid OAuth resource identifier")))
        (let clean_scopes (OAuthFlow.validate_scopes scopes))
        (validate_credentials credentials loopback)
        (let urls (AuthDiscovery.server_urls issuer loopback))
        (let raw_meta (OAuthHttp.discover urls issuer loopback timeout_ms))
        (let server (metadata raw_meta issuer loopback))
        (validate_server server credentials)
        (let token_target (OAuthHttp.trusted (.token server) (.issuer server) loopback))
        (match credentials
          ((Credentials.Basic client_id secret)
            (do
              (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
              (Std.Array.Buf.push params (Std.Entry .key "grant_type" .value grant_client_credentials))
              (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone resource)))
              (push_optional_scope params clean_scopes)
              (let auth (Std.Option.Some (OAuthFlow.basic_authorization client_id secret)))
              (let raw (post_form token_target (Std.Array.Buf.take params) auth timeout_ms))
              (OAuthFlow.tokens raw)))
          ((Credentials.PrivateKey client_id pem)
            (do
              (let assertion (OAuthProof.assertion pem client_id (.issuer server)))
              (let alg (jwt_header_alg assertion "Invalid OAuth client assertion"))
              (if (let (Std.Option.Some algs) (.signing_algs server))
                (if (Std.Bool.not (AuthDiscovery.array_contains algs alg))
                  (error (:mcp.auth "Authorization server does not support the client assertion signing algorithm"))))
              (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
              (Std.Array.Buf.push params (Std.Entry .key "grant_type" .value grant_client_credentials))
              (Std.Array.Buf.push params (Std.Entry .key "client_assertion_type" .value client_assertion_jwt_bearer))
              (Std.Array.Buf.push params (Std.Entry .key "client_assertion" .value assertion))
              (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone resource)))
              (push_optional_scope params clean_scopes)
              (let raw (post_form token_target (Std.Array.Buf.take params) Std.Option.None timeout_ms))
              (OAuthFlow.tokens raw)))
          ((Credentials.Workload client_id jwt)
            (do
              (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
              (Std.Array.Buf.push params (Std.Entry .key "grant_type" .value grant_jwt_bearer))
              (Std.Array.Buf.push params (Std.Entry .key "assertion" .value (Std.Clone.clone jwt)))
              (if (Std.Bool.not (Std.String.is_empty client_id))
                (Std.Array.Buf.push params (Std.Entry .key "client_id" .value (Std.Clone.clone client_id))))
              (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone resource)))
              (push_optional_scope params clean_scopes)
              (let raw (post_form token_target (Std.Array.Buf.take params) Std.Option.None timeout_ms))
              (OAuthFlow.tokens raw)))
          ((Credentials.Enterprise client_id secret idp_client_id idp_id_token idp_issuer idp_token_endpoint)
            (do
              (let id_jag
                (exchange_id_jag
                  idp_client_id idp_id_token idp_issuer idp_token_endpoint
                  (.issuer server) resource clean_scopes loopback timeout_ms))
              (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
              (Std.Array.Buf.push params (Std.Entry .key "grant_type" .value grant_jwt_bearer))
              (Std.Array.Buf.push params (Std.Entry .key "assertion" .value id_jag))
              (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone resource)))
              (push_optional_scope params clean_scopes)
              (let auth (Std.Option.Some (OAuthFlow.basic_authorization client_id secret)))
              (let raw (post_form token_target (Std.Array.Buf.take params) auth timeout_ms))
              (OAuthFlow.tokens raw))))))))
