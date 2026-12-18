(add
  (module AuthDiscoveryTests
    (fn parse_json ((raw String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.parse raw)
        (v v)
        ((error _) (Std.Defect.panic "Invalid test JSON"))))

    (fn is_clean_error ((msg String) (secret String)) (returns Bool) (effects) (errors)
      (&& (Std.Bool.not (Std.String.is_empty msg))
        (Std.Bool.not (Std.String.contains msg (~needle secret)))))

    (fn canonical_rejected ((url String) (loopback Bool) (secret String)) (returns Bool) (effects) (errors)
      (match (AuthDiscovery.canonical url loopback)
        ((error (:mcp.auth msg)) (is_clean_error msg secret))
        (_ false)))

    (fn resource_urls_rejected ((url String) (loopback Bool) (secret String)) (returns Bool) (effects) (errors)
      (match (AuthDiscovery.resource_urls url loopback)
        ((error (:mcp.auth msg)) (is_clean_error msg secret))
        (_ false)))

    (fn server_urls_rejected ((url String) (loopback Bool) (secret String)) (returns Bool) (effects) (errors)
      (match (AuthDiscovery.server_urls url loopback)
        ((error (:mcp.auth msg)) (is_clean_error msg secret))
        (_ false)))

    (fn resource_rejected ((raw Std.Wire.Value) (expected String) (loopback Bool) (secret String))
      (returns Bool) (effects) (errors)
      (match (AuthDiscovery.resource raw expected loopback)
        ((error (:mcp.auth msg)) (is_clean_error msg secret))
        (_ false)))

    (fn server_rejected ((raw Std.Wire.Value) (expected String) (loopback Bool) (secret String))
      (returns Bool) (effects) (errors)
      (match (AuthDiscovery.server raw expected loopback)
        ((error (:mcp.auth msg)) (is_clean_error msg secret))
        (_ false)))

    (fn must_canonical ((url String) (loopback Bool)) (returns (at (global) String)) (effects) (errors)
      (match (AuthDiscovery.canonical url loopback)
        (v v)
        ((error (:mcp.auth msg)) (Std.Defect.panic msg))))

    (fn must_resource_urls ((url String) (loopback Bool))
      (returns (at (global) (Std.Array String))) (effects) (errors)
      (match (AuthDiscovery.resource_urls url loopback)
        (v v)
        ((error (:mcp.auth msg)) (Std.Defect.panic msg))))

    (fn must_server_urls ((url String) (loopback Bool))
      (returns (at (global) (Std.Array String))) (effects) (errors)
      (match (AuthDiscovery.server_urls url loopback)
        (v v)
        ((error (:mcp.auth msg)) (Std.Defect.panic msg))))

    (fn must_resource ((raw Std.Wire.Value) (expected String) (loopback Bool))
      (returns (at (global) AuthDiscovery.Resource)) (effects) (errors)
      (match (AuthDiscovery.resource raw expected loopback)
        (v v)
        ((error (:mcp.auth msg)) (Std.Defect.panic msg))))

    (fn must_server ((raw Std.Wire.Value) (expected String) (loopback Bool))
      (returns (at (global) AuthDiscovery.Server)) (effects) (errors)
      (match (AuthDiscovery.server raw expected loopback)
        (v v)
        ((error (:mcp.auth msg)) (Std.Defect.panic msg))))

    (test "Resource and Server records expose defaults and derive Std.Clone"
      (let res (AuthDiscovery.Resource .resource "https://mcp.example.com" .issuers ["https://auth.example.com"]))
      (#expect (== (.scopes res) (Std.Array.empty)))
      (#expect (== (Std.Clone.clone res) res))

      (let srv
        (AuthDiscovery.Server
          .issuer "https://auth.example.com"
          .authorize "https://auth.example.com/authorize"
          .token "https://auth.example.com/token"))
      (#expect (== (.registration srv) Std.Option.None))
      (#expect (== (.methods srv) (Std.Array.empty)))
      (#expect (== (.scopes srv) (Std.Array.empty)))
      (#expect (== (.iss srv) false))
      (#expect (== (.cimd srv) false))
      (#expect (== (Std.Clone.clone srv) srv)))

    (test "safe_url enforces https or exact loopback http and rejects unsafe URL syntax"
      (for (ok_https
        ["https://mcp.example.com"
         "https://mcp.example.com/"
         "HTTPS://MCP.EXAMPLE.COM:8443/server/mcp"
         "https://mcp.example.com/authorize?tenant=acme&mode=1"
         "https://mcp.example.com/authorize?"
         "https://localhost:8443/mcp"
         "https://127.0.0.1:8443/mcp"
         "https://[::1]:8443/mcp"
         "https://[2001:DB8::1]/mcp"
         "https://example.com./mcp"])
        (#expect (AuthDiscovery.safe_url ok_https false))
        (#expect (AuthDiscovery.safe_url ok_https true)))

      (for (ok_loopback
        ["http://localhost"
         "http://localhost/mcp"
         "http://LOCALHOST:3000/mcp?x=1"
         "http://127.0.0.1"
         "http://127.0.0.1:3000/mcp"
         "http://[::1]"
         "http://[::1]:3000/mcp?a=b"])
        (#expect (Std.Bool.not (AuthDiscovery.safe_url ok_loopback false)))
        (#expect (AuthDiscovery.safe_url ok_loopback true)))

      (for (bad
        [""
         "/mcp"
         "mcp.example.com"
         "//mcp.example.com/mcp"
         "https:mcp.example.com"
         "ftp://mcp.example.com/mcp"
         "javascript:alert(1)"
         "file:///etc/passwd"
         "http://example.com/mcp"
         "http://localhost.evil.com/mcp"
         "http://sub.localhost/mcp"
         "http://localhost./mcp"
         "http://127.0.0.2/mcp"
         "http://127.1/mcp"
         "http://0.0.0.0/mcp"
         "http://[::ffff:127.0.0.1]/mcp"
         "http://[0:0:0:0:0:0:0:1]/mcp"
         "http://[::0:1]/mcp"
         "https://mcp.example.com#frag"
         "https://mcp.example.com/mcp#"
         "https://mcp.example.com?a=1#frag"
         "https://user:pass@mcp.example.com/mcp"
         "https://user@mcp.example.com/mcp"
         "https://@mcp.example.com/mcp"
         "http://user@localhost/mcp"
         "https://mcp.example.com/a\\b"
         "https://mcp.example.com\\@evil.com"
         "https://mcp.example.com/?k=\\v"
         "https://mcp.example.com/a\nb"
         "https://mcp.example.com/a\u{d}b"
         "https://mcp.example.com/a\tb"
         "https://mcp.example.com/a\u{0}b"
         "https://mcp.example.com/a\u{7f}b"
         "https://mcp.example.com/has space"
         " https://mcp.example.com"
         "https://mcp.example.com "
         "https://mcp.example.com/%2"
         "https://mcp.example.com/%ZZ"
         "https://mcp.example.com/?q=%GG"
         "https://mcp.example.com:/mcp"
         "https://mcp.example.com:0/mcp"
         "https://mcp.example.com:65536/mcp"
         "https://mcp.example.com:abc/mcp"
         "https:///mcp"
         "https://"
         "https://."
         "https://.."
         "https://.example.com"
         "https://example..com"
         "https://-example.com"
         "https://example-.com"
         "https://[::1"
         "https://[v1.abc]/mcp"
         "https://ex%61mple.com/mcp"
         "https://mcp.example.com/café"
         "https://mcp.example.com/{id}"])
        (#expect (Std.Bool.not (AuthDiscovery.safe_url bad false)))
        (#expect (Std.Bool.not (AuthDiscovery.safe_url bad true)))))

    (test "valid_issuer matches safe_url except rejecting any query component"
      (#expect (AuthDiscovery.valid_issuer "https://auth.example.com" false))
      (#expect (AuthDiscovery.valid_issuer "https://auth.example.com/tenant1" false))
      (#expect (AuthDiscovery.valid_issuer "https://auth.example.com:8443/a/b/" false))
      (#expect (AuthDiscovery.valid_issuer "http://localhost:9000/realm" true))
      (#expect (AuthDiscovery.valid_issuer "http://127.0.0.1:9000" true))
      (#expect (AuthDiscovery.valid_issuer "http://[::1]:9000" true))
      (#expect (Std.Bool.not (AuthDiscovery.valid_issuer "http://localhost:9000" false)))
      (#expect (Std.Bool.not (AuthDiscovery.valid_issuer "https://auth.example.com?tenant=1" false)))
      (#expect (Std.Bool.not (AuthDiscovery.valid_issuer "https://auth.example.com?" false)))
      (#expect (Std.Bool.not (AuthDiscovery.valid_issuer "https://auth.example.com/tenant1?x=1" true)))
      (#expect (Std.Bool.not (AuthDiscovery.valid_issuer "https://auth.example.com#frag" false))))

    (test "canonical normalizes scheme, host, default port, query, and root slash while preserving significant path"
      (#expect (== (must_canonical "https://mcp.example.com" false) "https://mcp.example.com"))
      (#expect (== (must_canonical "https://mcp.example.com/" false) "https://mcp.example.com"))
      (#expect (== (must_canonical "HTTPS://MCP.EXAMPLE.COM:443/" false) "https://mcp.example.com"))
      (#expect (== (must_canonical "https://mcp.example.com:8443/" false) "https://mcp.example.com:8443"))
      (#expect (== (must_canonical "https://mcp.example.com:80/mcp" false) "https://mcp.example.com:80/mcp"))
      (#expect (== (must_canonical "https://MCP.Example.com/Server/MCP?foo=bar" false) "https://mcp.example.com/Server/MCP"))
      (#expect (== (must_canonical "https://mcp.example.com/mcp/" false) "https://mcp.example.com/mcp/"))
      (#expect (== (must_canonical "https://mcp.example.com/?foo=bar" false) "https://mcp.example.com"))
      (#expect (== (must_canonical "https://mcp.example.com?foo=bar" false) "https://mcp.example.com"))
      (#expect (== (must_canonical "https://mcp.example.com/a/b/../c" false) "https://mcp.example.com/a/c"))
      (#expect (== (must_canonical "https://[2001:DB8::1]:8443/mcp?x=1" false) "https://[2001:db8::1]:8443/mcp"))
      (#expect (== (must_canonical "HTTP://LOCALHOST:80/mcp?k=v" true) "http://localhost/mcp"))
      (#expect (== (must_canonical "http://127.0.0.1:3000/" true) "http://127.0.0.1:3000"))
      (#expect (== (must_canonical "http://[::1]:3000/" true) "http://[::1]:3000"))

      (let secret "CANON_SECRET_TOKEN")
      (#expect (canonical_rejected (++ "https://mcp.example.com#" secret) false secret))
      (#expect (canonical_rejected (++ "http://localhost/" secret) false secret))
      (#expect (canonical_rejected (++ "http://evil.example/" secret) true secret))
      (#expect (canonical_rejected (++ (++ "https://user:" secret) "@mcp.example.com") false secret)))

    (test "resource_urls constructs ordered RFC 9728 well-known URLs"
      (#expect
        (== (must_resource_urls "https://example.com" false)
            ["https://example.com/.well-known/oauth-protected-resource"]))
      (#expect
        (== (must_resource_urls "https://EXAMPLE.COM:443/?x=1" false)
            ["https://example.com/.well-known/oauth-protected-resource"]))
      (#expect
        (== (must_resource_urls "https://example.com/public/mcp" false)
            ["https://example.com/.well-known/oauth-protected-resource/public/mcp"
             "https://example.com/.well-known/oauth-protected-resource"]))
      (#expect
        (== (must_resource_urls "https://example.com:8443/public/mcp?v=2" false)
            ["https://example.com:8443/.well-known/oauth-protected-resource/public/mcp"
             "https://example.com:8443/.well-known/oauth-protected-resource"]))
      (#expect
        (== (must_resource_urls "https://example.com/public/mcp/" false)
            ["https://example.com/.well-known/oauth-protected-resource/public/mcp/"
             "https://example.com/.well-known/oauth-protected-resource"]))
      (#expect
        (== (must_resource_urls "http://[::1]:3000/mcp" true)
            ["http://[::1]:3000/.well-known/oauth-protected-resource/mcp"
             "http://[::1]:3000/.well-known/oauth-protected-resource"]))

      (let secret "RES_URL_SECRET")
      (#expect (resource_urls_rejected (++ "http://localhost/" secret) false secret))
      (#expect (resource_urls_rejected (++ "https://example.com#" secret) false secret)))

    (test "server_urls constructs ordered RFC 8414 and OIDC discovery URLs"
      (#expect
        (== (must_server_urls "https://auth.example.com" false)
            ["https://auth.example.com/.well-known/oauth-authorization-server"
             "https://auth.example.com/.well-known/openid-configuration"]))
      (#expect
        (== (must_server_urls "https://AUTH.EXAMPLE.COM:443/" false)
            ["https://auth.example.com/.well-known/oauth-authorization-server"
             "https://auth.example.com/.well-known/openid-configuration"]))
      (#expect
        (== (must_server_urls "https://auth.example.com/tenant1" false)
            ["https://auth.example.com/.well-known/oauth-authorization-server/tenant1"
             "https://auth.example.com/.well-known/openid-configuration/tenant1"
             "https://auth.example.com/tenant1/.well-known/openid-configuration"]))
      (#expect
        (== (must_server_urls "https://auth.example.com/tenant1/" false)
            ["https://auth.example.com/.well-known/oauth-authorization-server/tenant1"
             "https://auth.example.com/.well-known/openid-configuration/tenant1"
             "https://auth.example.com/tenant1/.well-known/openid-configuration"]))
      (#expect
        (== (must_server_urls "http://localhost:9000/realms/demo" true)
            ["http://localhost:9000/.well-known/oauth-authorization-server/realms/demo"
             "http://localhost:9000/.well-known/openid-configuration/realms/demo"
             "http://localhost:9000/realms/demo/.well-known/openid-configuration"]))

      (let secret "SRV_URL_SECRET")
      (#expect (server_urls_rejected (++ "https://auth.example.com/tenant1?q=" secret) false secret))
      (#expect (server_urls_rejected (++ "http://localhost/" secret) false secret)))

    (test "resource validates RFC 9728 metadata, same-origin root and segment prefixes, scopes, and bearer header"
      (let exact_doc
        (parse_json
          "{\"resource\":\"https://MCP.EXAMPLE.COM:443/public/mcp\",\"authorization_servers\":[\"https://auth1.example.com\",\"https://auth2.example.com/tenant1\"],\"scopes_supported\":[\"files:read\",\"files:write\"],\"bearer_methods_supported\":[\"body\",\"header\"],\"extra\":123}"))
      (let parsed_exact (must_resource exact_doc "https://mcp.example.com/public/mcp?v=1" false))
      (#expect (== (.resource parsed_exact) "https://mcp.example.com/public/mcp"))
      (#expect (== (.issuers parsed_exact) ["https://auth1.example.com" "https://auth2.example.com/tenant1"]))
      (#expect (== (.scopes parsed_exact) ["files:read" "files:write"]))

      (let root_doc
        (parse_json
          "{\"resource\":\"https://mcp.example.com/\",\"authorization_servers\":[\"https://auth.example.com\"]}"))
      (let parsed_root (must_resource root_doc "https://mcp.example.com/public/mcp" false))
      (#expect (== (.resource parsed_root) "https://mcp.example.com"))
      (#expect (== (.issuers parsed_root) ["https://auth.example.com"]))
      (#expect (== (.scopes parsed_root) (Std.Array.empty)))

      (let prefix_doc
        (parse_json
          "{\"resource\":\"https://mcp.example.com/public\",\"authorization_servers\":[\"https://auth.example.com\"],\"scopes_supported\":[]}"))
      (let parsed_prefix (must_resource prefix_doc "https://mcp.example.com/public/mcp" false))
      (#expect (== (.resource parsed_prefix) "https://mcp.example.com/public"))
      (#expect (== (.scopes parsed_prefix) (Std.Array.empty)))

      (let slash_prefix_doc
        (parse_json
          "{\"resource\":\"https://mcp.example.com/public/\",\"authorization_servers\":[\"https://auth.example.com\"]}"))
      (let parsed_slash_prefix (must_resource slash_prefix_doc "https://mcp.example.com/public/mcp" false))
      (#expect (== (.resource parsed_slash_prefix) "https://mcp.example.com/public/"))

      (let local_doc
        (parse_json
          "{\"resource\":\"http://127.0.0.1:8080/mcp\",\"authorization_servers\":[\"http://localhost:9000\"],\"bearer_methods_supported\":[\"header\"]}"))
      (let parsed_local (must_resource local_doc "http://127.0.0.1:8080/mcp" true))
      (#expect (== (.resource parsed_local) "http://127.0.0.1:8080/mcp"))
      (#expect (resource_rejected local_doc "http://127.0.0.1:8080/mcp" false "127.0.0.1")))

    (test "resource rejects mismatches, invalid fields, non-header bearer methods, and leaks no attacker values"
      (let secret "RES_ATTACKER_991")
      (let bad_cases
        [
          (parse_json "[]")
          (parse_json "{\"authorization_servers\":[\"https://auth.example.com\"]}")
          (parse_json (++ (++ "{\"resource\":\"https://mcp.example.com/public/mcp?" secret) "\",\"authorization_servers\":[\"https://auth.example.com\"]}"))
          (parse_json (++ (++ "{\"resource\":\"https://" secret) ".example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"]}"))
          (parse_json "{\"resource\":\"https://mcp.example.com:8443/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/pub\",\"authorization_servers\":[\"https://auth.example.com\"]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp/sub\",\"authorization_servers\":[\"https://auth.example.com\"]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp/\",\"authorization_servers\":[\"https://auth.example.com\"]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/PUBLIC/mcp\",\"authorization_servers\":[\"https://auth.example.com\"]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\"}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[]}")
          (parse_json (++ (++ "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com?" secret) "\"]}"))
          (parse_json (++ (++ "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"http://evil.example/" secret) "\"]}"))
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[123]}")
          (parse_json (++ (++ "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"scopes_supported\":[\"bad " secret) "\"]}"))
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"scopes_supported\":[\"\"]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"scopes_supported\":null}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"bearer_methods_supported\":[]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"bearer_methods_supported\":[\"query\"]}")
          (parse_json "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"bearer_methods_supported\":[\"body\",\"query\"]}")
          (parse_json (++ (++ "{\"resource\":\"https://mcp.example.com/public/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"bearer_methods_supported\":\"" secret) "\"}"))
        ])
      (for (doc bad_cases)
        (#expect (resource_rejected doc "https://mcp.example.com/public/mcp" false secret)))

      (let subpath_doc
        (parse_json "{\"resource\":\"https://mcp.example.com/mcp\",\"authorization_servers\":[\"https://auth.example.com\"]}"))
      (#expect (resource_rejected subpath_doc "https://mcp.example.com" false secret))

      (let scheme_doc
        (parse_json "{\"resource\":\"http://localhost/mcp\",\"authorization_servers\":[\"http://localhost:9000\"]}"))
      (#expect (resource_rejected scheme_doc "https://localhost/mcp" true secret))

      (let valid_doc
        (parse_json "{\"resource\":\"https://mcp.example.com/mcp\",\"authorization_servers\":[\"https://auth.example.com\"]}"))
      (#expect (resource_rejected valid_doc (++ "https://mcp.example.com#" secret) false secret)))

    (test "server validates RFC 8414 and OIDC metadata with defaults and optional capabilities"
      (let minimal_doc
        (parse_json
          "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize?ui=1\",\"token_endpoint\":\"https://oauth2.googleapis.com/token\",\"code_challenge_methods_supported\":[\"S256\"]}"))
      (let min_srv (must_server minimal_doc "https://auth.example.com" false))
      (#expect (== (.issuer min_srv) "https://auth.example.com"))
      (#expect (== (.authorize min_srv) "https://auth.example.com/authorize?ui=1"))
      (#expect (== (.token min_srv) "https://oauth2.googleapis.com/token"))
      (#expect (== (.registration min_srv) Std.Option.None))
      (#expect (== (.methods min_srv) (Std.Array.empty)))
      (#expect (== (.scopes min_srv) (Std.Array.empty)))
      (#expect (== (.iss min_srv) false))
      (#expect (== (.cimd min_srv) false))

      (let full_doc
        (parse_json
          "{\"issuer\":\"https://AUTH.example.com/tenant1/\",\"authorization_endpoint\":\"https://auth.example.com/tenant1/authorize\",\"token_endpoint\":\"https://auth.example.com/tenant1/token\",\"registration_endpoint\":\"https://auth.example.com/tenant1/register\",\"code_challenge_methods_supported\":[\"plain\",\"S256\"],\"grant_types_supported\":[\"authorization_code\",\"refresh_token\"],\"response_types_supported\":[\"code\",\"code id_token\"],\"token_endpoint_auth_methods_supported\":[\"none\",\"client_secret_basic\",\"private_key_jwt\"],\"scopes_supported\":[\"openid\",\"offline_access\",\"files:read\"],\"authorization_response_iss_parameter_supported\":true,\"client_id_metadata_document_supported\":true,\"jwks_uri\":\"https://auth.example.com/jwks.json\"}"))
      (let full_srv (must_server full_doc "https://AUTH.example.com/tenant1/" false))
      (#expect (== (.issuer full_srv) "https://AUTH.example.com/tenant1/"))
      (#expect (== (.authorize full_srv) "https://auth.example.com/tenant1/authorize"))
      (#expect (== (.token full_srv) "https://auth.example.com/tenant1/token"))
      (#expect (== (.registration full_srv) (Std.Option.Some "https://auth.example.com/tenant1/register")))
      (#expect (== (.methods full_srv) ["none" "client_secret_basic" "private_key_jwt"]))
      (#expect (== (.scopes full_srv) ["openid" "offline_access" "files:read"]))
      (#expect (== (.iss full_srv) true))
      (#expect (== (.cimd full_srv) true))

      (let explicit_false_doc
        (parse_json
          "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"authorization_response_iss_parameter_supported\":false,\"client_id_metadata_document_supported\":false}"))
      (let ef_srv (must_server explicit_false_doc "https://auth.example.com" false))
      (#expect (== (.iss ef_srv) false))
      (#expect (== (.cimd ef_srv) false))

      (let local_doc
        (parse_json
          "{\"issuer\":\"http://[::1]:9000/realm\",\"authorization_endpoint\":\"http://localhost:9000/authorize\",\"token_endpoint\":\"http://127.0.0.1:9000/token\",\"code_challenge_methods_supported\":[\"S256\"]}"))
      (let local_srv (must_server local_doc "http://[::1]:9000/realm" true))
      (#expect (== (.issuer local_srv) "http://[::1]:9000/realm"))
      (#expect (server_rejected local_doc "http://[::1]:9000/realm" false "9000")))

    (test "server enforces exact issuer comparison with no normalization and validates required capabilities"
      (let secret "SRV_ATTACKER_773")
      (let issuer_mismatches
        [
          "https://auth.example.com/"
          "https://AUTH.example.com"
          "HTTPS://auth.example.com"
          "https://auth.example.com:443"
          "https://honest.example"
          (++ (++ "https://" secret) ".example")
        ])
      (for (wrong_iss issuer_mismatches)
        (let doc
          (Std.Wire.Value.Object (Std.Map
            (=> "issuer" (Std.Wire.Value.String wrong_iss))
            (=> "authorization_endpoint" (Std.Wire.Value.String "https://auth.example.com/authorize"))
            (=> "token_endpoint" (Std.Wire.Value.String "https://auth.example.com/token"))
            (=> "code_challenge_methods_supported" (Std.Wire.Value.Array [(Std.Wire.Value.String "S256")])))))
        (#expect (server_rejected doc "https://auth.example.com" false secret)))

      (let pct_doc
        (parse_json
          "{\"issuer\":\"https://auth.example.com/tenant%31\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"]}"))
      (#expect (server_rejected pct_doc "https://auth.example.com/tenant1" false secret))

      (let bad_docs
        [
          (parse_json "null")
          (parse_json "{\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"]}")
          (parse_json (++ (++ "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"http://evil.example/" secret) "\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"]}"))
          (parse_json (++ (++ "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize#" secret) "\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"]}"))
          (parse_json (++ (++ "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://user:" secret) "@auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"]}"))
          (parse_json (++ (++ "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"registration_endpoint\":\"http://evil.example/" secret) "\",\"code_challenge_methods_supported\":[\"S256\"]}"))
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"registration_endpoint\":null,\"code_challenge_methods_supported\":[\"S256\"]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\"}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"plain\"]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"s256\"]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"grant_types_supported\":[]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"grant_types_supported\":[\"client_credentials\"]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"response_types_supported\":[]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"response_types_supported\":[\"token\"]}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"response_types_supported\":[\"code id_token\"]}")
          (parse_json (++ (++ "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"token_endpoint_auth_methods_supported\":[\"bad " secret) "\"]}"))
          (parse_json (++ (++ "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"scopes_supported\":[\"bad " secret) "\"]}"))
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"authorization_response_iss_parameter_supported\":\"true\"}")
          (parse_json "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"],\"client_id_metadata_document_supported\":1}")
        ])
      (for (doc bad_docs)
        (#expect (server_rejected doc "https://auth.example.com" false secret)))

      (let ok_doc
        (parse_json
          "{\"issuer\":\"https://auth.example.com\",\"authorization_endpoint\":\"https://auth.example.com/authorize\",\"token_endpoint\":\"https://auth.example.com/token\",\"code_challenge_methods_supported\":[\"S256\"]}"))
      (#expect (server_rejected ok_doc (++ "https://auth.example.com?" secret) false secret)))))
