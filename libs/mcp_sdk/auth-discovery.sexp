(mount Std)

(add
  (module AuthDiscovery
    (doc "RFC 9728 protected resource and RFC 8414 / OIDC authorization server discovery and metadata validation.")

    (type Resource
      (record
        (.resource String)
        (.issuers (Std.Array String))
        (.scopes (Std.Array String) (= (Std.Array.empty)))))

    (module (behavior derived (Std.Clone Resource)))

    (type Server
      (record
        (.issuer String)
        (.authorize String)
        (.token String)
        (.registration (Std.Option String) (= Std.Option.None))
        (.methods (Std.Array String) (= (Std.Array.empty)))
        (.scopes (Std.Array String) (= (Std.Array.empty)))
        (.iss Bool (= false))
        (.cimd Bool (= false))))

    (module (behavior derived (Std.Clone Server)))

    (fn byte_at ((text String) (pos Int)) (returns Int) (effects) (errors)
      (Std.Byte.to_int (Std.String.byte_at text pos)))

    (fn slice_string ((text String) (from Int) (to Int))
      (returns (at (global) String)) (effects) (errors)
      (if (>= from to)
        ""
        (do
          (let out (Std.String.Buf.new (~capacity (- to from))))
          (Std.String.Buf.push out
            (Std.String.Slice.take_bytes
              (Std.String.Slice.drop_bytes text (~count from))
              (~count (- to from))))
          (Std.String.Buf.take out))))

    (fn is_alnum_lower ((b Int)) (returns Bool) (effects) (errors)
      (|| (&& (>= b 97) (<= b 122)) (&& (>= b 48) (<= b 57))))

    (fn has_disallowed_url_bytes ((url String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len url))
        (let (mut i) 0)
        (let (mut bad) false)
        (while (&& (Std.Bool.not bad) (< i len))
          (let b (byte_at url i))
          (if (|| (< b 33) (|| (>= b 127) (== b 92)))
            (set bad true))
          (set i (+ i 1)))
        bad))

    (fn valid_host ((host String)) (returns Bool) (effects) (errors)
      (if (Std.String.contains host (~needle ":"))
        true
        (do
          (let raw_len (Std.String.byte_len host))
          (if (== raw_len 0)
            false
            (do
              (let end
                (if (== (byte_at host (- raw_len 1)) 46)
                  (- raw_len 1)
                  raw_len))
              (if (== end 0)
                false
                (do
                  (let trimmed (if (== end raw_len) host (slice_string host 0 end)))
                  (let labels (Std.String.split trimmed (~on ".")))
                  (let count (Std.Array.len labels))
                  (let (mut i) 0)
                  (let (mut ok) (> count 0))
                  (while (&& ok (< i count))
                    (let label (Std.Array.at labels i))
                    (let llen (Std.String.byte_len label))
                    (if (|| (== llen 0)
                          (|| (Std.Bool.not (is_alnum_lower (byte_at label 0)))
                              (Std.Bool.not (is_alnum_lower (byte_at label (- llen 1))))))
                      (set ok false))
                    (set i (+ i 1)))
                  ok)))))))

    (fn is_exact_loopback_host ((host String)) (returns Bool) (effects) (errors)
      (|| (== host "localhost") (|| (== host "127.0.0.1") (== host "::1"))))

    (fn parse_safe_url ((url String) (loopback Bool) (allow_query Bool))
      (returns (at (global) (Std.Option Std.Url.Web))) (effects) (errors)
      (if (|| (Std.String.is_empty url) (has_disallowed_url_bytes url))
        Std.Option.None
        (match (Std.Url.Uri.parse url)
          ((error _) Std.Option.None)
          (uri
            (if (|| (Std.Option.is_some (Std.Url.Uri.fragment uri))
                  (|| (Std.Option.is_some (Std.Url.Uri.userinfo uri))
                      (&& (Std.Bool.not allow_query) (Std.Option.is_some (Std.Url.Uri.query uri)))))
              Std.Option.None
              (match (Std.Url.Web.parse url)
                ((error _) Std.Option.None)
                (web
                  (do
                    (let host (Std.Url.Web.host web))
                    (if (Std.Bool.not (valid_host host))
                      Std.Option.None
                      (match (Std.Url.Web.scheme web)
                        (Std.Url.Scheme.Https (Std.Option.Some web))
                        (Std.Url.Scheme.Http
                          (if (&& loopback (is_exact_loopback_host host))
                            (Std.Option.Some web)
                            Std.Option.None))))))))))))

    (fn canonical_web ((web Std.Url.Web)) (returns (at (global) String)) (effects) (errors)
      (do
        (let origin (Std.Url.Web.origin web))
        (let path (Std.Url.Web.path web))
        (if (== path "/") origin (++ origin path))))

    (fn trim_trailing_slashes ((path String)) (returns (at (global) String)) (effects) (errors)
      (do
        (let (mut end) (Std.String.byte_len path))
        (while (&& (> end 0) (== (byte_at path (- end 1)) 47))
          (set end (- end 1)))
        (slice_string path 0 end)))

    (fn path_covers ((advertised String) (requested String)) (returns Bool) (effects) (errors)
      (|| (== advertised "/")
        (|| (== advertised requested)
          (if (Std.String.ends_with advertised (~suffix "/"))
            (Std.String.starts_with requested (~prefix advertised))
            (Std.String.starts_with requested (~prefix (++ advertised "/")))))))

    (fn valid_token ((text String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len text))
        (if (== len 0)
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (while (&& ok (< i len))
              (let b (byte_at text i))
              (if (|| (< b 33) (> b 126))
                (set ok false))
              (set i (+ i 1)))
            ok))))

    (fn valid_response_type ((text String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len text))
        (if (== len 0)
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (let (mut has_non_space) false)
            (while (&& ok (< i len))
              (let b (byte_at text i))
              (if (|| (< b 32) (> b 126))
                (set ok false)
                (if (!= b 32) (set has_non_space true)))
              (set i (+ i 1)))
            (&& ok has_non_space)))))

    (fn array_contains ((items (Std.Array String)) (needle String)) (returns Bool) (effects) (errors)
      (Std.Array.any items (~f (fn ((item String)) (== item needle)))))

    (fn parse_string_list
      ((value Std.Wire.Value) (check (fn (String) Bool)) (err_msg String))
      (returns (at (global) (Std.Array String))) (effects) (errors (:mcp.auth String))
      (match value
        ((Std.Wire.Value.Array items)
          (do
            (let count (Std.Array.len items))
            (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new (~capacity count)))
            (let (mut i) 0)
            (while (< i count)
              (match (Std.Array.at items i)
                ((Std.Wire.Value.String text)
                  (if (check text)
                    (Std.Array.Buf.push out (Std.Clone.clone text))
                    (error (:mcp.auth (Std.Clone.clone err_msg)))))
                (_ (error (:mcp.auth (Std.Clone.clone err_msg)))))
              (set i (+ i 1)))
            (Std.Array.Buf.take out)))
        (_ (error (:mcp.auth (Std.Clone.clone err_msg))))))

    (fn parse_optional_bool ((obj (Std.Map String Std.Wire.Value)) (key String) (err_msg String))
      (returns Bool) (effects) (errors (:mcp.auth String))
      (match (Std.Map.get obj key)
        (Std.Option.None false)
        ((Std.Option.Some (Std.Wire.Value.Bool value)) value)
        (_ (error (:mcp.auth (Std.Clone.clone err_msg))))))

    (fn safe_url
      (doc "Validate an absolute HTTPS URL (or exact loopback HTTP URL when enabled) without fragments, credentials, control characters, or backslashes.")
      ((url String) (loopback Bool)) (returns Bool) (effects) (errors)
      (Std.Option.is_some (parse_safe_url url loopback true)))

    (fn valid_issuer
      (doc "Validate an OAuth/OIDC issuer identifier URL: safe_url with no query component.")
      ((url String) (loopback Bool)) (returns Bool) (effects) (errors)
      (Std.Option.is_some (parse_safe_url url loopback false)))

    (fn canonical
      (doc "Canonicalize an MCP resource URL: lowercase scheme and host, omit query, preserve significant path, omit root slash.")
      ((url String) (loopback Bool)) (returns (at (global) String)) (effects) (errors (:mcp.auth String))
      (match (parse_safe_url url loopback true)
        (Std.Option.None (error (:mcp.auth "Invalid MCP resource URL")))
        ((Std.Option.Some web) (canonical_web web))))

    (fn resource_urls
      (doc "Build ordered RFC 9728 protected resource metadata discovery URLs for an MCP endpoint.")
      ((resource String) (loopback Bool))
      (returns (at (global) (Std.Array String))) (effects) (errors (:mcp.auth String))
      (match (parse_safe_url resource loopback true)
        (Std.Option.None (error (:mcp.auth "Invalid MCP resource URL")))
        ((Std.Option.Some web)
          (do
            (let origin (Std.Url.Web.origin web))
            (let path (Std.Url.Web.path web))
            (let root (++ origin "/.well-known/oauth-protected-resource"))
            (if (== path "/")
              [root]
              [(++ root path) root])))))

    (fn server_urls
      (doc "Build ordered RFC 8414 and OpenID Connect Discovery 1.0 metadata URLs for an authorization server issuer.")
      ((issuer String) (loopback Bool))
      (returns (at (global) (Std.Array String))) (effects) (errors (:mcp.auth String))
      (match (parse_safe_url issuer loopback false)
        (Std.Option.None (error (:mcp.auth "Invalid authorization server issuer URL")))
        ((Std.Option.Some web)
          (do
            (let origin (Std.Url.Web.origin web))
            (let path (trim_trailing_slashes (Std.Url.Web.path web)))
            (if (Std.String.is_empty path)
              [(++ origin "/.well-known/oauth-authorization-server")
               (++ origin "/.well-known/openid-configuration")]
              [(++ (++ origin "/.well-known/oauth-authorization-server") path)
               (++ (++ origin "/.well-known/openid-configuration") path)
               (++ (++ origin path) "/.well-known/openid-configuration")])))))

    (fn resource
      (doc "Validate an RFC 9728 Protected Resource Metadata document against the requested MCP endpoint.")
      ((raw Std.Wire.Value) (expected String) (loopback Bool))
      (returns (at (global) Resource)) (effects) (errors (:mcp.auth String))
      (do
        (let exp_web
          (match (parse_safe_url expected loopback true)
            (Std.Option.None (error (:mcp.auth "Invalid expected MCP resource URL")))
            ((Std.Option.Some web) web)))
        (let obj
          (match raw
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.auth "Protected resource metadata must be a JSON object")))))
        (let res_str
          (match (Std.Map.get obj "resource")
            ((Std.Option.Some (Std.Wire.Value.String value)) value)
            (_ (error (:mcp.auth "Protected resource metadata missing valid resource")))))
        (let res_web
          (match (parse_safe_url res_str loopback false)
            (Std.Option.None (error (:mcp.auth "Protected resource metadata resource URL is invalid")))
            ((Std.Option.Some web) web)))
        (if (Std.Bool.not
              (&& (Std.Url.Web.same_origin res_web exp_web)
                  (path_covers (Std.Url.Web.path res_web) (Std.Url.Web.path exp_web))))
          (error (:mcp.auth "Protected resource metadata resource does not match requested MCP endpoint")))
        (let issuers
          (match (Std.Map.get obj "authorization_servers")
            ((Std.Option.Some value)
              (parse_string_list value
                (fn ((issuer String)) (valid_issuer issuer loopback))
                "Protected resource metadata has invalid authorization_servers"))
            (Std.Option.None
              (error (:mcp.auth "Protected resource metadata missing authorization_servers")))))
        (if (Std.Array.is_empty issuers)
          (error (:mcp.auth "Protected resource metadata requires at least one authorization server")))
        (let scopes
          (match (Std.Map.get obj "scopes_supported")
            (Std.Option.None (Std.Array.empty))
            ((Std.Option.Some value)
              (parse_string_list value AuthHeaders.valid_scope
                "Protected resource metadata has invalid scopes_supported"))))
        (match (Std.Map.get obj "bearer_methods_supported")
          (Std.Option.None ())
          ((Std.Option.Some value)
            (do
              (let methods
                (parse_string_list value valid_token
                  "Protected resource metadata has invalid bearer_methods_supported"))
              (if (Std.Bool.not (array_contains methods "header"))
                (error (:mcp.auth "Protected resource metadata must support bearer header authentication"))))))
        (Resource .resource (canonical_web res_web) .issuers issuers .scopes scopes)))

    (fn server
      (doc "Validate an RFC 8414 or OpenID Connect Discovery 1.0 authorization server metadata document.")
      ((raw Std.Wire.Value) (expected String) (loopback Bool))
      (returns (at (global) Server)) (effects) (errors (:mcp.auth String))
      (do
        (if (Std.Bool.not (valid_issuer expected loopback))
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
        (let authorize
          (match (Std.Map.get obj "authorization_endpoint")
            ((Std.Option.Some (Std.Wire.Value.String value))
              (if (safe_url value loopback)
                (Std.Clone.clone value)
                (error (:mcp.auth "Authorization server metadata has invalid authorization_endpoint"))))
            (_ (error (:mcp.auth "Authorization server metadata missing valid authorization_endpoint")))))
        (let token
          (match (Std.Map.get obj "token_endpoint")
            ((Std.Option.Some (Std.Wire.Value.String value))
              (if (safe_url value loopback)
                (Std.Clone.clone value)
                (error (:mcp.auth "Authorization server metadata has invalid token_endpoint"))))
            (_ (error (:mcp.auth "Authorization server metadata missing valid token_endpoint")))))
        (let registration
          (match (Std.Map.get obj "registration_endpoint")
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some (Std.Wire.Value.String value))
              (if (safe_url value loopback)
                (Std.Option.Some (Std.Clone.clone value))
                (error (:mcp.auth "Authorization server metadata has invalid registration_endpoint"))))
            (_ (error (:mcp.auth "Authorization server metadata has invalid registration_endpoint")))))
        (let pkce_methods
          (match (Std.Map.get obj "code_challenge_methods_supported")
            ((Std.Option.Some value)
              (parse_string_list value valid_token
                "Authorization server metadata has invalid code_challenge_methods_supported"))
            (Std.Option.None
              (error (:mcp.auth "Authorization server metadata missing code_challenge_methods_supported")))))
        (if (Std.Bool.not (array_contains pkce_methods "S256"))
          (error (:mcp.auth "Authorization server metadata must support S256 PKCE")))
        (match (Std.Map.get obj "grant_types_supported")
          (Std.Option.None ())
          ((Std.Option.Some value)
            (do
              (let grants
                (parse_string_list value valid_token
                  "Authorization server metadata has invalid grant_types_supported"))
              (if (Std.Bool.not (array_contains grants "authorization_code"))
                (error (:mcp.auth "Authorization server metadata must support authorization_code grant"))))))
        (match (Std.Map.get obj "response_types_supported")
          (Std.Option.None ())
          ((Std.Option.Some value)
            (do
              (let response_types
                (parse_string_list value valid_response_type
                  "Authorization server metadata has invalid response_types_supported"))
              (if (Std.Bool.not (array_contains response_types "code"))
                (error (:mcp.auth "Authorization server metadata must support code response type"))))))
        (let methods
          (match (Std.Map.get obj "token_endpoint_auth_methods_supported")
            (Std.Option.None (Std.Array.empty))
            ((Std.Option.Some value)
              (parse_string_list value valid_token
                "Authorization server metadata has invalid token_endpoint_auth_methods_supported"))))
        (let scopes
          (match (Std.Map.get obj "scopes_supported")
            (Std.Option.None (Std.Array.empty))
            ((Std.Option.Some value)
              (parse_string_list value AuthHeaders.valid_scope
                "Authorization server metadata has invalid scopes_supported"))))
        (let iss
          (parse_optional_bool obj "authorization_response_iss_parameter_supported"
            "Authorization server metadata has invalid authorization_response_iss_parameter_supported"))
        (let cimd
          (parse_optional_bool obj "client_id_metadata_document_supported"
            "Authorization server metadata has invalid client_id_metadata_document_supported"))
        (Server
          .issuer (Std.Clone.clone doc_issuer)
          .authorize authorize
          .token token
          .registration registration
          .methods methods
          .scopes scopes
          .iss iss
          .cimd cimd)))))
