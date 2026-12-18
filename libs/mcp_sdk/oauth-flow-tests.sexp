(add
  (module OAuthFlowTests
    (fn seed_bytes ((offset Int)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (Std.Bytes.Buf.new (~capacity 64)))
        (let (mut i) 0)
        (while (< i 64)
          (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int (+ offset i)))
          (set i (+ i 1)))
        (Std.Bytes.Buf.take buf)))

    (fn query_map ((url String)) (returns (at (global) (Std.Map String String))) (effects) (errors)
      (match (Std.Url.Uri.parse url)
        ((error _) (Std.Defect.panic (++ "Invalid test URL: " url)))
        (uri
          (match (Std.Url.Uri.query uri)
            (Std.Option.None (Std.Map.empty))
            ((Std.Option.Some q)
              (match (Std.Url.decode_query q)
                ((error _) (Std.Defect.panic (++ "Invalid query string: " q)))
                (entries
                  (do
                    (let out (type (Std.Map.Buf String String)) (Std.Map.Buf.new))
                    (for (e entries)
                      (Std.Map.Buf.put out (~key (Std.Clone.clone (.key e))) (~value (Std.Clone.clone (.value e)))))
                    (Std.Map.Buf.take out)))))))))

    (fn form_map ((form OAuthFlow.Form)) (returns (at (global) (Std.Map String String))) (effects) (errors)
      (match (Std.Bytes.to_utf8 (.body form))
        (Std.Option.None (Std.Defect.panic "Invalid UTF-8 in form body"))
        ((Std.Option.Some body)
          (match (Std.Url.decode_query body)
            ((error _) (Std.Defect.panic (++ "Invalid form body: " body)))
            (entries
              (do
                (let out (type (Std.Map.Buf String String)) (Std.Map.Buf.new))
                (for (e entries)
                  (Std.Map.Buf.put out (~key (Std.Clone.clone (.key e))) (~value (Std.Clone.clone (.value e)))))
                (Std.Map.Buf.take out)))))))

    (fn decode_basic ((header String)) (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (Std.String.Slice.strip_prefix header (~prefix "Basic "))
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some encoded)
          (match (Std.Wire.Base64.decode encoded)
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some raw) (Std.Bytes.to_utf8 raw))))))

    (fn start_pending
      ((endpoint String) (issuer String) (iss Bool) (client OAuthFlow.Client)
        (redirect String) (resource String) (scopes (Std.Array String)))
      (returns (at (global) OAuthFlow.Pending)) (effects) (errors (:mcp.auth String))
      (provide (((Std.Crypto.Random.Fixed (seed_bytes 17)) Std.Crypto.Random.Service))
        (OAuthFlow.begin endpoint issuer iss client redirect resource scopes)))

    (fn begin_error
      ((endpoint String) (issuer String) (iss Bool) (client OAuthFlow.Client)
        (redirect String) (resource String) (scopes (Std.Array String)))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (start_pending endpoint issuer iss client redirect resource scopes)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn exchange_error ((pending (at (global) OAuthFlow.Pending)) (callback String))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (OAuthFlow.exchange pending callback)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn refresh_error
      ((client OAuthFlow.Client) (resource String) (token String) (scopes (Std.Array String)))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (OAuthFlow.refresh client resource token scopes)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn tokens_error ((json_text String))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (Std.Json.parse json_text)
        ((error _) Std.Option.None)
        (raw
          (match (OAuthFlow.tokens raw)
            ((error (:mcp.auth msg)) (Std.Option.Some msg))
            (_ Std.Option.None)))))

    (fn is_auth_error ((res (Std.Option String))) (returns Bool) (effects) (errors)
      (match res
        (Std.Option.None false)
        ((Std.Option.Some msg) (Std.Bool.not (Std.String.is_empty msg)))))

    (fn has_error ((res (Std.Option String)) (forbidden String)) (returns Bool) (effects) (errors)
      (match res
        (Std.Option.None false)
        ((Std.Option.Some msg)
          (&& (Std.Bool.not (Std.String.is_empty msg))
              (Std.Bool.not (Std.String.contains msg (~needle forbidden)))))))

    (test "proof-bound and bearer tokens are never interchangeable"
      (let bearer (Std.Json.parse "{\"access_token\":\"token\",\"token_type\":\"Bearer\"}"))
      (let bound (Std.Json.parse "{\"access_token\":\"token\",\"token_type\":\"DPoP\"}"))
      (#expect (== (.access (OAuthFlow.tokens bound (~dpop true))) "token"))
      (#expect (match (OAuthFlow.tokens bearer (~dpop true)) ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (OAuthFlow.tokens bound) ((error (:mcp.auth _)) true) (_ false))))

    (test "defaults and Std.Clone work on Client, Form, and Tokens"
      (let client (OAuthFlow.Client .id "cid-1"))
      (#expect (== (.id client) "cid-1"))
      (#expect (== (.secret client) Std.Option.None))
      (#expect (== (.method client) "none"))
      (let client_copy (Std.Clone.clone client))
      (#expect (== (.id client_copy) "cid-1"))
      (#expect (== (.method client_copy) "none"))

      (let form (OAuthFlow.Form .body b"grant_type=refresh_token"))
      (#expect (== (.authorization form) Std.Option.None))
      (let form_copy (Std.Clone.clone form))
      (#expect (== (.body form_copy) b"grant_type=refresh_token"))

      (let toks (OAuthFlow.Tokens .access "at_123"))
      (#expect (== (.access toks) "at_123"))
      (#expect (== (.refresh toks) Std.Option.None))
      (#expect (== (.expires_in toks) Std.Option.None))
      (#expect (== (.scopes toks) []))
      (let toks_copy (Std.Clone.clone toks))
      (#expect (== (.access toks_copy) "at_123")))

    (test "begin builds PKCE S256 authorize URL with RFC 8707 resource, optional scopes, and safe endpoint query"
      (let client (OAuthFlow.Client .id "https://app.example/client.json"))
      (let pending
        (start_pending
          "https://auth.example.com/authorize?prompt=consent"
          "https://auth.example.com"
          true
          client
          "http://127.0.0.1:4311/callback"
          "https://mcp.example.com/mcp"
          ["files:read" "files:write" "files:read"]))
      (#expect (== (.issuer pending) "https://auth.example.com"))
      (#expect (.iss pending))
      (#expect (== (.redirect pending) "http://127.0.0.1:4311/callback"))
      (#expect (== (.resource pending) "https://mcp.example.com/mcp"))
      (#expect (== (.scopes pending) ["files:read" "files:write"]))
      (#expect (== (.id (.client pending)) "https://app.example/client.json"))
      (#expect (Std.Bool.not (== (.state pending) (.verifier pending))))
      (#expect (== (Std.String.byte_len (.state pending)) 43))
      (#expect (== (Std.String.byte_len (.verifier pending)) 43))
      (#expect (Std.String.starts_with (.url pending) (~prefix "https://auth.example.com/authorize?prompt=consent&")))
      (let params (query_map (.url pending)))
      (#expect (== (Std.Map.get params "prompt") (Std.Option.Some "consent")))
      (#expect (== (Std.Map.get params "response_type") (Std.Option.Some "code")))
      (#expect (== (Std.Map.get params "client_id") (Std.Option.Some "https://app.example/client.json")))
      (#expect (== (Std.Map.get params "redirect_uri") (Std.Option.Some "http://127.0.0.1:4311/callback")))
      (#expect (== (Std.Map.get params "code_challenge_method") (Std.Option.Some "S256")))
      (#expect (== (Std.Map.get params "code_challenge")
        (Std.Option.Some (Std.OAuth.Pkce.challenge_s256 (.verifier pending)))))
      (#expect (== (Std.Map.get params "state") (Std.Option.Some (.state pending))))
      (#expect (== (Std.Map.get params "resource") (Std.Option.Some "https://mcp.example.com/mcp")))
      (#expect (== (Std.Map.get params "scope") (Std.Option.Some "files:read files:write")))

      ; Empty scopes omits scope parameter; trailing ? or & on endpoint is handled safely.
      (let p_no_scope
        (start_pending
          "https://auth.example.com/authorize?"
          "https://auth.example.com"
          false
          (OAuthFlow.Client
            .id "cid-basic"
            .secret (Std.Option.Some "SECRET_NEVER_IN_URL")
            .method "client_secret_basic")
          "http://127.0.0.1:4311/callback"
          "https://mcp.example.com"
          []))
      (#expect (Std.Bool.not (Std.String.contains (.url p_no_scope) (~needle "?&"))))
      (#expect (Std.Bool.not (Std.String.contains (.url p_no_scope) (~needle "SECRET_NEVER_IN_URL"))))
      (let params2 (query_map (.url p_no_scope)))
      (#expect (== (Std.Map.get params2 "scope") Std.Option.None))
      (#expect (== (Std.Map.get params2 "resource") (Std.Option.Some "https://mcp.example.com")))

      (let p_amp
        (start_pending
          "https://auth.example.com/authorize?tenant=t1&"
          "https://auth.example.com"
          false
          client
          "http://127.0.0.1:4311/callback"
          "https://mcp.example.com"
          []))
      (#expect (Std.Bool.not (Std.String.contains (.url p_amp) (~needle "&&"))))
      (#expect (== (Std.Map.get (query_map (.url p_amp)) "tenant") (Std.Option.Some "t1"))))

    (test "begin validates endpoint, issuer, client, redirect, resource, and scopes without echoing secrets"
      (let ok_client (OAuthFlow.Client .id "cid"))
      ; Endpoint fragments, bad URI, colliding query params
      (#expect (has_error (begin_error "https://auth.example/authorize#frag" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example" []) "frag"))
      (#expect (has_error (begin_error "not-a-uri" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example" []) "not-a-uri"))
      (#expect (has_error (begin_error "https://auth.example/authorize?state=COLLIDE" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example" []) "COLLIDE"))
      (#expect (has_error (begin_error "https://auth.example/authorize?a=1&a=2" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example" []) "a=1"))
      ; Issuer with query or fragment or missing scheme
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example?q=ISS_SENTINEL" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example" []) "ISS_SENTINEL"))
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example#ISS_SENTINEL" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example" []) "ISS_SENTINEL"))
      ; Client method / secret mismatches
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true (OAuthFlow.Client .id "cid" .secret (Std.Option.Some "SECRET_SENTINEL") .method "none") "http://127.0.0.1:8080/cb" "https://mcp.example" []) "SECRET_SENTINEL"))
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true (OAuthFlow.Client .id "cid" .method "client_secret_basic") "http://127.0.0.1:8080/cb" "https://mcp.example" []) "cid"))
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true (OAuthFlow.Client .id "cid" .secret (Std.Option.Some "SECRET_SENTINEL") .method "private_key_jwt") "http://127.0.0.1:8080/cb" "https://mcp.example" []) "SECRET_SENTINEL"))
      (#expect (is_auth_error (begin_error "https://auth.example/authorize" "https://auth.example" true (OAuthFlow.Client .id "") "http://127.0.0.1:8080/cb" "https://mcp.example" [])))
      ; Redirect fragment or colliding callback param
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb#REDIR_FRAG" "https://mcp.example" []) "REDIR_FRAG"))
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb?code=REDIR_CODE" "https://mcp.example" []) "REDIR_CODE"))
      ; Resource missing scheme or fragment
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb" "mcp.example.com" []) "mcp.example.com"))
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example#RES_FRAG" []) "RES_FRAG"))
      ; Invalid scope
      (#expect (has_error (begin_error "https://auth.example/authorize" "https://auth.example" true ok_client "http://127.0.0.1:8080/cb" "https://mcp.example" ["bad\"SCOPE_SENTINEL"]) "SCOPE_SENTINEL")))

    (test "exchange encodes authorization_code POST forms for none, client_secret_basic, and client_secret_post"
      ; 1. Public client ("none") with redirect query parameter retained
      (let p_none
        (start_pending
          "https://auth.example.com/authorize"
          "https://auth.example.com"
          true
          (OAuthFlow.Client .id "public-client")
          "http://127.0.0.1:4311/cb?app=mcp"
          "https://mcp.example.com/mcp"
          ["files:read"]))
      (let cb_none
        (interpolate
          "http://127.0.0.1:4311/cb?app=mcp&code=code_abc&state="
          (hole (.state p_none))
          "&iss=https%3A%2F%2Fauth.example.com"))
      (let f_none (OAuthFlow.exchange p_none cb_none))
      (#expect (== (.authorization f_none) Std.Option.None))
      (let m_none (form_map f_none))
      (#expect (== (Std.Map.get m_none "grant_type") (Std.Option.Some "authorization_code")))
      (#expect (== (Std.Map.get m_none "code") (Std.Option.Some "code_abc")))
      (#expect (== (Std.Map.get m_none "redirect_uri") (Std.Option.Some "http://127.0.0.1:4311/cb?app=mcp")))
      (#expect (== (Std.Map.get m_none "code_verifier") (Std.Option.Some (.verifier p_none))))
      (#expect (== (Std.Map.get m_none "resource") (Std.Option.Some "https://mcp.example.com/mcp")))
      (#expect (== (Std.Map.get m_none "client_id") (Std.Option.Some "public-client")))
      (#expect (== (Std.Map.get m_none "client_secret") Std.Option.None))
      (#expect (== (Std.Map.get m_none "scope") Std.Option.None))

      ; Single-use guard: replaying the same Pending fails even with the exact same valid callback.
      (#expect (has_error (exchange_error p_none cb_none) "code_abc"))

      ; 2. Confidential client ("client_secret_basic") with RFC 6749 Section 2.3.1 encoding
      (let p_basic
        (start_pending
          "https://auth.example.com/authorize"
          "https://auth.example.com"
          false
          (OAuthFlow.Client
            .id "https://app.example/c:1"
            .secret (Std.Option.Some "sec:ret+1/2= 3%")
            .method "client_secret_basic")
          "http://127.0.0.1:4311/cb"
          "https://mcp.example.com/mcp"
          []))
      (let cb_basic
        (interpolate "http://127.0.0.1:4311/cb?code=code_b&state=" (hole (.state p_basic))))
      (let f_basic (OAuthFlow.exchange p_basic cb_basic))
      (let m_basic (form_map f_basic))
      (#expect (== (Std.Map.get m_basic "grant_type") (Std.Option.Some "authorization_code")))
      (#expect (== (Std.Map.get m_basic "code") (Std.Option.Some "code_b")))
      (#expect (== (Std.Map.get m_basic "client_id") Std.Option.None))
      (#expect (== (Std.Map.get m_basic "client_secret") Std.Option.None))
      (let decoded_basic
        (match (.authorization f_basic)
          ((Std.Option.Some h) (decode_basic h))
          (Std.Option.None Std.Option.None)))
      (#expect
        (== decoded_basic
          (Std.Option.Some "https%3A%2F%2Fapp.example%2Fc%3A1:sec%3Aret%2B1%2F2%3D%203%25")))

      ; 3. Confidential client ("client_secret_post")
      (let p_post
        (start_pending
          "https://auth.example.com/authorize"
          "https://auth.example.com"
          false
          (OAuthFlow.Client
            .id "post-client"
            .secret (Std.Option.Some "post-secret")
            .method "client_secret_post")
          "http://127.0.0.1:4311/cb"
          "https://mcp.example.com/mcp"
          []))
      (let cb_post
        (interpolate
          "http://127.0.0.1:4311/cb?code=code_p&state="
          (hole (.state p_post))
          "&iss=https%3A%2F%2Fauth.example.com"))
      (let f_post (OAuthFlow.exchange p_post cb_post))
      (#expect (== (.authorization f_post) Std.Option.None))
      (let m_post (form_map f_post))
      (#expect (== (Std.Map.get m_post "client_id") (Std.Option.Some "post-client")))
      (#expect (== (Std.Map.get m_post "client_secret") (Std.Option.Some "post-secret"))))

    (test "exchange enforces exact RFC 9207 issuer checks on success and error responses"
      (let client (OAuthFlow.Client .id "cid"))
      (let mk
        (fn ((iss_req Bool)) (returns (at (global) OAuthFlow.Pending))
          (start_pending
            "https://auth.example.com/authorize"
            "https://auth.example.com"
            iss_req
            client
            "http://127.0.0.1:4311/cb"
            "https://mcp.example.com/mcp"
            [])))

      ; iss=true requires iss to be present on both success and error
      (let p1 (mk true))
      (#expect (has_error (exchange_error p1 (interpolate "http://127.0.0.1:4311/cb?code=C1&state=" (hole (.state p1)))) "C1"))
      ; Failed exchange still consumes single-use Pending!
      (#expect (has_error (exchange_error p1 (interpolate "http://127.0.0.1:4311/cb?code=C1&state=" (hole (.state p1)) "&iss=https%3A%2F%2Fauth.example.com")) "C1"))

      (let p2 (mk true))
      (#expect (has_error (exchange_error p2 (interpolate "http://127.0.0.1:4311/cb?error=access_denied&error_description=ERR_SECRET&state=" (hole (.state p2)))) "ERR_SECRET"))

      ; RFC 9207 exact string comparison: reject case folding, default port, trailing slash, extra pct encoding
      (for (bad_iss
        ["https%3A%2F%2FAUTH.example.com"
         "HTTPS%3A%2F%2Fauth.example.com"
         "https%3A%2F%2Fauth.example.com%3A443"
         "https%3A%2F%2Fauth.example.com%2F"
         "https%3A%2F%2Fevil.example.com"])
        (let p_ok (mk true))
        (#expect
          (has_error
            (exchange_error p_ok
              (interpolate "http://127.0.0.1:4311/cb?code=C_SENTINEL&state=" (hole (.state p_ok)) "&iss=" (hole bad_iss)))
            "C_SENTINEL"))
        ; Even when iss=false, a present iss MUST match exactly on both success and error responses.
        (let p_opt (mk false))
        (#expect
          (has_error
            (exchange_error p_opt
              (interpolate "http://127.0.0.1:4311/cb?code=C_SENTINEL&state=" (hole (.state p_opt)) "&iss=" (hole bad_iss)))
            "C_SENTINEL"))
        (let p_err (mk false))
        (#expect
          (has_error
            (exchange_error p_err
              (interpolate "http://127.0.0.1:4311/cb?error=access_denied&error_description=LEAK_ME&state=" (hole (.state p_err)) "&iss=" (hole bad_iss)))
            "LEAK_ME")))

      ; RFC 9207 no percent-encoding normalization after form-urldecoding
      (let p_pct
        (start_pending
          "https://auth.example.com/authorize"
          "https://auth.example.com/~tenant"
          true
          client
          "http://127.0.0.1:4311/cb"
          "https://mcp.example.com/mcp"
          []))
      (#expect
        (has_error
          (exchange_error p_pct
            (interpolate
              "http://127.0.0.1:4311/cb?code=C_PCT&state="
              (hole (.state p_pct))
              "&iss=https%3A%2F%2Fauth.example.com%2F%257Etenant"))
          "C_PCT"))

      ; Valid iss + valid state + error response still fails with fixed diagnostic (never echoing error/description)
      (let p_valid_err (mk true))
      (#expect
        (has_error
          (exchange_error p_valid_err
            (interpolate
              "http://127.0.0.1:4311/cb?error=access_denied&error_description=USER_CANCELLED_SENTINEL&state="
              (hole (.state p_valid_err))
              "&iss=https%3A%2F%2Fauth.example.com"))
          "USER_CANCELLED_SENTINEL")))

    (test "exchange rejects mismatched URI, fragments, duplicate params, bad state, and missing code"
      (let client (OAuthFlow.Client .id "cid"))
      (let mk
        (fn ((redir String)) (returns (at (global) OAuthFlow.Pending))
          (start_pending
            "https://auth.example.com/authorize"
            "https://auth.example.com"
            true
            client
            redir
            "https://mcp.example.com/mcp"
            [])))

      ; Wrong host, port, scheme, path, trailing slash
      (for (wrong_base
        ["https://127.0.0.1:4311/cb"
         "http://127.0.0.1:4312/cb"
         "http://localhost:4311/cb"
         "http://127.0.0.1:4311/other"
         "http://127.0.0.1:4311/cb/"])
        (let p (mk "http://127.0.0.1:4311/cb"))
        (#expect
          (has_error
            (exchange_error p
              (interpolate (hole wrong_base) "?code=C1&state=" (hole (.state p)) "&iss=https%3A%2F%2Fauth.example.com"))
            "C1")))

      ; Missing or mismatched redirect query parameter
      (let p_rq1 (mk "http://127.0.0.1:4311/cb?app=mcp"))
      (#expect (has_error (exchange_error p_rq1 (interpolate "http://127.0.0.1:4311/cb?code=C1&state=" (hole (.state p_rq1)) "&iss=https%3A%2F%2Fauth.example.com")) "C1"))
      (let p_rq2 (mk "http://127.0.0.1:4311/cb?app=mcp"))
      (#expect (has_error (exchange_error p_rq2 (interpolate "http://127.0.0.1:4311/cb?app=other&code=C1&state=" (hole (.state p_rq2)) "&iss=https%3A%2F%2Fauth.example.com")) "C1"))

      ; Fragments (non-empty and empty #)
      (let p_f1 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_f1 (interpolate "http://127.0.0.1:4311/cb?code=C1&state=" (hole (.state p_f1)) "&iss=https%3A%2F%2Fauth.example.com#FRAG_SENTINEL")) "FRAG_SENTINEL"))
      (let p_f2 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_f2 (interpolate "http://127.0.0.1:4311/cb?code=C1&state=" (hole (.state p_f2)) "&iss=https%3A%2F%2Fauth.example.com#")) "C1"))

      ; Duplicate parameters (including percent-encoded duplicate key)
      (let p_d1 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_d1 (interpolate "http://127.0.0.1:4311/cb?code=C1&code=C2&state=" (hole (.state p_d1)) "&iss=https%3A%2F%2Fauth.example.com")) "C2"))
      (let p_d2 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_d2 (interpolate "http://127.0.0.1:4311/cb?code=C1&%63ode=C2&state=" (hole (.state p_d2)) "&iss=https%3A%2F%2Fauth.example.com")) "C2"))
      (let p_d3 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_d3 (interpolate "http://127.0.0.1:4311/cb?code=C1&state=" (hole (.state p_d3)) "&state=" (hole (.state p_d3)) "&iss=https%3A%2F%2Fauth.example.com")) "C1"))
      (let p_d4 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_d4 (interpolate "http://127.0.0.1:4311/cb?code=C1&state=" (hole (.state p_d4)) "&iss=https%3A%2F%2Fauth.example.com&x=1&x=2")) "C1"))

      ; Missing or wrong state
      (let p_s1 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_s1 "http://127.0.0.1:4311/cb?code=C1&iss=https%3A%2F%2Fauth.example.com") "C1"))
      (let p_s2 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_s2 "http://127.0.0.1:4311/cb?code=C1&state=WRONG_STATE_SENTINEL&iss=https%3A%2F%2Fauth.example.com") "WRONG_STATE_SENTINEL"))

      ; Missing or empty code
      (let p_c1 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_c1 (interpolate "http://127.0.0.1:4311/cb?state=" (hole (.state p_c1)) "&iss=https%3A%2F%2Fauth.example.com")) (.state p_c1)))
      (let p_c2 (mk "http://127.0.0.1:4311/cb"))
      (#expect (has_error (exchange_error p_c2 (interpolate "http://127.0.0.1:4311/cb?code=&state=" (hole (.state p_c2)) "&iss=https%3A%2F%2Fauth.example.com")) (.state p_c2))))

    (test "refresh encodes refresh_token forms for all auth methods and validates inputs"
      ; Public client with scopes
      (let f1
        (OAuthFlow.refresh
          (OAuthFlow.Client .id "pub-cid")
          "https://mcp.example.com/mcp"
          "rt_secret_1"
          ["files:read" "files:write" "files:read"]))
      (#expect (== (.authorization f1) Std.Option.None))
      (let m1 (form_map f1))
      (#expect (== (Std.Map.get m1 "grant_type") (Std.Option.Some "refresh_token")))
      (#expect (== (Std.Map.get m1 "refresh_token") (Std.Option.Some "rt_secret_1")))
      (#expect (== (Std.Map.get m1 "resource") (Std.Option.Some "https://mcp.example.com/mcp")))
      (#expect (== (Std.Map.get m1 "scope") (Std.Option.Some "files:read files:write")))
      (#expect (== (Std.Map.get m1 "client_id") (Std.Option.Some "pub-cid")))
      (#expect (== (Std.Map.get m1 "client_secret") Std.Option.None))

      ; Basic auth with empty scopes omits scope and body client credentials
      (let f2
        (OAuthFlow.refresh
          (OAuthFlow.Client .id "c:id" .secret (Std.Option.Some "s:ec") .method "client_secret_basic")
          "https://mcp.example.com"
          "rt_secret_2"
          []))
      (let m2 (form_map f2))
      (#expect (== (Std.Map.get m2 "grant_type") (Std.Option.Some "refresh_token")))
      (#expect (== (Std.Map.get m2 "refresh_token") (Std.Option.Some "rt_secret_2")))
      (#expect (== (Std.Map.get m2 "scope") Std.Option.None))
      (#expect (== (Std.Map.get m2 "client_id") Std.Option.None))
      (#expect (== (Std.Map.get m2 "client_secret") Std.Option.None))
      (let decoded2
        (match (.authorization f2)
          ((Std.Option.Some h) (decode_basic h))
          (Std.Option.None Std.Option.None)))
      (#expect (== decoded2 (Std.Option.Some "c%3Aid:s%3Aec")))

      ; Post auth
      (let f3
        (OAuthFlow.refresh
          (OAuthFlow.Client .id "post-id" .secret (Std.Option.Some "post-sec") .method "client_secret_post")
          "https://mcp.example.com"
          "rt_secret_3"
          []))
      (#expect (== (.authorization f3) Std.Option.None))
      (let m3 (form_map f3))
      (#expect (== (Std.Map.get m3 "client_id") (Std.Option.Some "post-id")))
      (#expect (== (Std.Map.get m3 "client_secret") (Std.Option.Some "post-sec")))

      ; Reject bad inputs without echoing secrets
      (#expect (has_error (refresh_error (OAuthFlow.Client .id "cid") "https://mcp.example#FRAG" "RT_SENTINEL" []) "RT_SENTINEL"))
      (#expect (is_auth_error (refresh_error (OAuthFlow.Client .id "cid") "https://mcp.example" "" [])))
      (#expect (has_error (refresh_error (OAuthFlow.Client .id "cid") "https://mcp.example" "RT_BAD\nLINE" []) "RT_BAD"))
      (#expect (has_error (refresh_error (OAuthFlow.Client .id "cid") "https://mcp.example" "RT_SENTINEL" ["bad\\SCOPE"]) "SCOPE"))
      (#expect (has_error (refresh_error (OAuthFlow.Client .id "cid" .secret (Std.Option.Some "SEC_SENTINEL") .method "none") "https://mcp.example" "RT_SENTINEL" []) "SEC_SENTINEL")))

    (test "tokens strictly validates Bearer token JSON responses"
      ; Minimal valid Bearer response
      (let t1
        (OAuthFlow.tokens
          (Std.Json.parse "{\"access_token\":\"eyJ0eXAi.eyJzdWI.sig_1-2~+/=\",\"token_type\":\"Bearer\"}")))
      (#expect (== (.access t1) "eyJ0eXAi.eyJzdWI.sig_1-2~+/="))
      (#expect (== (.refresh t1) Std.Option.None))
      (#expect (== (.expires_in t1) Std.Option.None))
      (#expect (== (.scopes t1) []))

      ; Full valid Bearer response with case-insensitive token_type and unknown extra fields ignored
      (let t2
        (OAuthFlow.tokens
          (Std.Json.parse
            "{\"access_token\":\"at_valid-123\",\"token_type\":\"bEaReR\",\"refresh_token\":\"rt:opaque-1\",\"expires_in\":3600,\"scope\":\"files:read files:write files:read\",\"id_token\":\"ignored\",\"extra\":true}")))
      (#expect (== (.access t2) "at_valid-123"))
      (#expect (== (.refresh t2) (Std.Option.Some "rt:opaque-1")))
      (#expect (== (.expires_in t2) (Std.Option.Some 3600)))
      (#expect (== (.scopes t2) ["files:read" "files:write"]))

      ; Reject invalid responses and never echo secrets or error descriptions
      (for (bad
        ["null"
         "[]"
         "\"TOKEN_SENTINEL\""
         "{}"
         "{\"access_token\":\"TOKEN_SENTINEL\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"DPoP\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer \"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":null}"
         "{\"token_type\":\"Bearer\"}"
         "{\"access_token\":\"\",\"token_type\":\"Bearer\"}"
         "{\"access_token\":\"bad TOKEN_SENTINEL\",\"token_type\":\"Bearer\"}"
         "{\"access_token\":\"=TOKEN_SENTINEL\",\"token_type\":\"Bearer\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"refresh_token\":\"\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"refresh_token\":\"bad\\nTOKEN_SENTINEL\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"refresh_token\":null}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":0}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":-60}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":3600.5}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":3600.0}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":1e3}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":\"3600\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":99999999999999999999999}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"expires_in\":null}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"scope\":\"\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"scope\":\"a  b\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"scope\":\"bad\\\"TOKEN_SENTINEL\"}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"scope\":[\"files:read\"]}"
         "{\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\",\"scope\":null}"
         "{\"error\":\"invalid_grant\",\"error_description\":\"TOKEN_SENTINEL\"}"
         "{\"error\":\"invalid_grant\",\"access_token\":\"TOKEN_SENTINEL\",\"token_type\":\"Bearer\"}"])
        (#expect (has_error (tokens_error bad) "TOKEN_SENTINEL"))))))
