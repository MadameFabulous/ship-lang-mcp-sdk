(mount Std)

(add
  (module OAuthGrantsTests
    (fn seed_bytes ((offset Int)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (Std.Bytes.Buf.new (~capacity 64)))
        (let (mut i) 0)
        (while (< i 64)
          (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int (+ offset i)))
          (set i (+ i 1)))
        (Std.Bytes.Buf.take buf)))

    (fn make_jwt ((header_json String) (payload_json String) (sig_raw String))
      (returns (at (global) String)) (effects) (errors)
      (do
        (let h (Std.Wire.Base64.encode_url (Std.String.to_bytes header_json)))
        (let p (Std.Wire.Base64.encode_url (Std.String.to_bytes payload_json)))
        (let s (Std.Wire.Base64.encode_url (Std.String.to_bytes sig_raw)))
        (interpolate (hole h) "." (hole p) "." (hole s))))

    (fn decode_form ((body Std.Bytes))
      (returns (at (global) (Std.Map String String))) (effects) (errors)
      (match (Std.Bytes.to_utf8 body)
        (Std.Option.None (Std.Defect.panic "Invalid UTF-8 in form body"))
        ((Std.Option.Some raw)
          (match (Std.Url.decode_query raw)
            ((error _) (Std.Defect.panic (++ "Invalid form body: " raw)))
            (entries
              (do
                (let out (type (Std.Map.Buf String String)) (Std.Map.Buf.new))
                (for (entry entries)
                  (Std.Map.Buf.put out
                    (~key (Std.Clone.clone (.key entry)))
                    (~value (Std.Clone.clone (.value entry)))))
                (Std.Map.Buf.take out)))))))

    (fn decode_basic ((headers (Std.Array Std.Http.Header)))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (HttpMetadata.single headers "Authorization")
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some raw)
          (match (Std.String.Slice.strip_prefix raw (~prefix "Basic "))
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some encoded)
              (match (Std.Wire.Base64.decode encoded)
                (Std.Option.None Std.Option.None)
                ((Std.Option.Some bytes) (Std.Bytes.to_utf8 bytes))))))))

    (fn json_reply ((status Int) (body String))
      (returns (at (global) Std.Http.Reply)) (effects) (errors)
      (Std.Http.Reply.fixed
        (Std.Http.Response
          .status status
          .headers [(Std.Http.Header.text "Content-Type" "application/json")]
          .body (Std.String.to_bytes body))))

    (type Recorded
      (record
        (.method String)
        (.origin String)
        (.path String)
        (.headers (Std.Array Std.Http.Header))
        (.body Std.Bytes)))

    (module (behavior derived (Std.Clone Recorded)))

    (type Log
      (meta (derive None))
      (record
        (.items (mut (at (global) (Std.Array Recorded))) (= (Std.Array.empty)))))

    (type Router (fn (Std.Http.Request) (at (global) Std.Http.Reply)))

    (module (struct) MockHandler (<: Std.Http.Handler.Service)
      (type t (record (.log (at (global) Log)) (.route (at (global) Router))))
      (fn init ((log (at (global) Log)) (route (at (global) Router))) (returns t)
        (t .log log .route route))
      (fn handle ((self (at (local) t)) (request (at (global) Std.Http.Request)))
        (returns (at (local) Std.Http.Reply)) (effects) (errors)
        (do
          (let entry
            (Recorded
              .method (Std.Http.Method.to_string (.method request))
              .origin (Std.Url.Web.origin (.url request))
              .path (Std.Url.Web.path (.url request))
              .headers (Std.Clone.clone (.headers request))
              .body (Std.Clone.clone (.body request))))
          (set (.items (.log self)) (Std.Array.push (.items (.log self)) entry))
          (self.route request)))
      (fn drop ((_self (at (local) t)) (_exit Std.Provided)) (returns Unit) (effects) (errors) ()))

    (fn test_instant () (returns (at (global) Std.Time.Instant)) (effects) (errors)
      (match (Std.Time.Instant.from_unix_seconds 1750000000)
        ((error _) (Std.Time.Instant.epoch))
        (inst inst)))

    (fn run_acquire
      ((log (at (global) Log)) (route (at (global) Router))
        (creds OAuthGrants.Credentials) (issuer String) (resource String)
        (scopes (Std.Array String)) (loopback Bool) (timeout_ms Int))
      (returns (at (global) OAuthFlow.Tokens)) (effects) (errors (:mcp.auth String))
      (provide
        (((Std.Time.Clock.Fixed (test_instant)) Std.Time.Clock.Service)
         ((Std.Crypto.Random.Fixed (seed_bytes 31)) Std.Crypto.Random.Service)
         ((MockHandler log route) Std.Http.Handler.Service)
         (Std.Http.Client.Loopback Std.Http.Client.Service))
        (OAuthGrants.acquire creds issuer resource scopes loopback timeout_ms)))

    (fn run_acquire_error
      ((log (at (global) Log)) (route (at (global) Router))
        (creds OAuthGrants.Credentials) (issuer String) (resource String)
        (scopes (Std.Array String)) (loopback Bool) (timeout_ms Int))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (run_acquire log route creds issuer resource scopes loopback timeout_ms)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn has_safe_error ((err (Std.Option String)) (secret String)) (returns Bool) (effects) (errors)
      (match err
        (Std.Option.None false)
        ((Std.Option.Some msg)
          (&& (Std.Bool.not (Std.String.is_empty msg))
              (Std.Bool.not (Std.String.contains msg (~needle secret)))))))

    (fn never_router () (returns (at (global) Router)) (effects) (errors)
      (fn ((_req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
        (Std.Http.Reply.fixed (Std.Http.Response.empty 500))))

    (test "client_credentials with client_secret_basic works without PKCE or authorization_code metadata"
      (let issuer "http://127.0.0.1:4101")
      (let resource "http://127.0.0.1:4102/mcp")
      (let log (Log))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "GET" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4101\",\"token_endpoint\":\"http://127.0.0.1:4101/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}"))
            ((tuple "POST" "/token")
              (json_reply 200
                "{\"access_token\":\"cc-basic-tok\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"scope\":\"files:read files:write\"}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (let creds (OAuthGrants.Credentials.Basic "conformance-test-client" "conformance-test-secret"))
      (let tokens (run_acquire log route creds issuer resource ["files:read" "files:write" "files:read"] true 5000))
      (#expect (== (.access tokens) "cc-basic-tok"))
      (#expect (== (.expires_in tokens) (Std.Option.Some 3600)))
      (#expect (== (.scopes tokens) ["files:read" "files:write"]))
      (#expect (== (Std.Array.len (.items log)) 2))
      (let post_req (Std.Array.at (.items log) 1))
      (#expect (== (.method post_req) "POST"))
      (#expect (== (.path post_req) "/token"))
      (#expect (== (decode_basic (.headers post_req)) (Std.Option.Some "conformance-test-client:conformance-test-secret")))
      (#expect (== (HttpMetadata.single (.headers post_req) "Content-Type")
        (Std.Option.Some "application/x-www-form-urlencoded")))
      (let form (decode_form (.body post_req)))
      (#expect (== (Std.Map.get form "grant_type") (Std.Option.Some "client_credentials")))
      (#expect (== (Std.Map.get form "resource") (Std.Option.Some resource)))
      (#expect (== (Std.Map.get form "scope") (Std.Option.Some "files:read files:write")))
      (#expect (Std.Option.is_none (Std.Map.get form "client_secret")))

      ; RFC 8414 default token_endpoint_auth_methods_supported allows client_secret_basic when omitted,
      ; and empty scopes omits the scope form parameter.
      (let log2 (Log))
      (let route2
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "GET" "/.well-known/oauth-authorization-server")
              (Std.Http.Reply.fixed (Std.Http.Response.empty 404)))
            ((tuple "GET" "/.well-known/openid-configuration")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4101\",\"token_endpoint\":\"http://127.0.0.1:4101/token\",\"grant_types_supported\":[\"client_credentials\"]}"))
            ((tuple "POST" "/token")
              (json_reply 200 "{\"access_token\":\"cc-basic-2\",\"token_type\":\"Bearer\"}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (let tokens2 (run_acquire log2 route2 creds issuer resource [] true 5000))
      (#expect (== (.access tokens2) "cc-basic-2"))
      (#expect (== (Std.Array.len (.items log2)) 3))
      (let form2 (decode_form (.body (Std.Array.at (.items log2) 2))))
      (#expect (Std.Option.is_none (Std.Map.get form2 "scope"))))

    (test "WIF jwt-bearer submits workload assertion and surfaces AS rejection without retrying or switching grants"
      (let issuer "http://127.0.0.1:4120")
      (let resource "http://127.0.0.1:4121/mcp")
      (let workload_jwt (make_jwt "{\"alg\":\"ES256\"}" "{\"iss\":\"https://idp.example\",\"sub\":\"conformance-workload\"}" "sig-bytes-1234"))
      (let log (Log))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "GET" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4120\",\"token_endpoint\":\"http://127.0.0.1:4120/token\",\"grant_types_supported\":[\"urn:ietf:params:oauth:grant-type:jwt-bearer\"],\"token_endpoint_auth_methods_supported\":[\"none\"]}"))
            ((tuple "POST" "/token")
              (json_reply 200 "{\"access_token\":\"wif-tok-1\",\"token_type\":\"Bearer\",\"expires_in\":3600}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (let creds (OAuthGrants.Credentials.Workload "conformance-wif-workload" workload_jwt))
      (let tokens (run_acquire log route creds issuer resource ["data:read"] true 5000))
      (#expect (== (.access tokens) "wif-tok-1"))
      (#expect (== (Std.Array.len (.items log)) 2))
      (let post_req (Std.Array.at (.items log) 1))
      (#expect (Std.Option.is_none (HttpMetadata.single (.headers post_req) "Authorization")))
      (let form (decode_form (.body post_req)))
      (#expect (== (Std.Map.get form "grant_type") (Std.Option.Some "urn:ietf:params:oauth:grant-type:jwt-bearer")))
      (#expect (== (Std.Map.get form "assertion") (Std.Option.Some workload_jwt)))
      (#expect (== (Std.Map.get form "client_id") (Std.Option.Some "conformance-wif-workload")))
      (#expect (== (Std.Map.get form "resource") (Std.Option.Some resource)))
      (#expect (== (Std.Map.get form "scope") (Std.Option.Some "data:read")))

      ; Empty client_id is permitted for anonymous RFC 7523 JWT-bearer and omits client_id parameter.
      (let log_anon (Log))
      (let tokens_anon (run_acquire log_anon route (OAuthGrants.Credentials.Workload "" workload_jwt) issuer resource [] true 5000))
      (#expect (== (.access tokens_anon) "wif-tok-1"))
      (let form_anon (decode_form (.body (Std.Array.at (.items log_anon) 1))))
      (#expect (Std.Option.is_none (Std.Map.get form_anon "client_id")))

      ; Error from AS (e.g. invalid_grant) is surfaced immediately with exactly 1 POST (no retry, no fallback).
      (let log_err (Log))
      (let route_err
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "GET" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4120\",\"token_endpoint\":\"http://127.0.0.1:4120/token\",\"grant_types_supported\":[\"urn:ietf:params:oauth:grant-type:jwt-bearer\"],\"token_endpoint_auth_methods_supported\":[\"none\"]}"))
            ((tuple "POST" "/token")
              (json_reply 400 "{\"error\":\"invalid_grant\",\"error_description\":\"sensitive-server-detail\"}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (let err (run_acquire_error log_err route_err creds issuer resource [] true 5000))
      (#expect (has_safe_error err "sensitive-server-detail"))
      (#expect (has_safe_error err workload_jwt))
      (#expect (== (Std.Array.len (.items log_err)) 2))

      ; Reject malformed and alg:none workload JWTs upfront with zero HTTP requests.
      (let none_jwt (make_jwt "{\"alg\":\"none\"}" "{\"sub\":\"x\"}" "sig"))
      (for (bad ["" "not-a-jwt" "a.b" "a.b.c.d" none_jwt "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ4In0."])
        (let log_bad (Log))
        (#expect (Std.Option.is_some
          (run_acquire_error log_bad (never_router) (OAuthGrants.Credentials.Workload "cid" bad) issuer resource [] true 5000)))
        (#expect (Std.Array.is_empty (.items log_bad)))))

    (test "enterprise-managed authorization performs IdP token exchange then AS jwt-bearer with strict origin isolation"
      (let idp_issuer "http://127.0.0.1:4130")
      (let idp_token "http://127.0.0.1:4130/token")
      (let as_issuer "http://127.0.0.1:4131")
      (let resource "http://127.0.0.1:4132/mcp")
      (let id_token (make_jwt "{\"alg\":\"ES256\"}" "{\"sub\":\"demo-user@example.com\",\"aud\":\"idp-client\"}" "idp-sig-1"))
      (let id_jag (make_jwt "{\"alg\":\"ES256\",\"typ\":\"oauth-id-jag+jwt\"}" "{\"sub\":\"demo-user@example.com\"}" "jag-sig-2"))
      (let log (Log))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Url.Web.origin (.url req)) (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "http://127.0.0.1:4131" "GET" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4131\",\"token_endpoint\":\"http://127.0.0.1:4131/token\",\"grant_types_supported\":[\"urn:ietf:params:oauth:grant-type:jwt-bearer\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}"))
            ((tuple "http://127.0.0.1:4130" "POST" "/token")
              (json_reply 200
                (interpolate "{\"access_token\":\"" (hole id_jag) "\",\"issued_token_type\":\"urn:ietf:params:oauth:token-type:id-jag\",\"token_type\":\"N_A\"}")))
            ((tuple "http://127.0.0.1:4131" "POST" "/token")
              (json_reply 200 "{\"access_token\":\"ent-access-tok\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"scope\":\"mcp:tools\"}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (let creds
        (OAuthGrants.Credentials.Enterprise
          "as-client" "as-secret" "idp-client" id_token idp_issuer idp_token))
      (let tokens (run_acquire log route creds as_issuer resource ["mcp:tools"] true 5000))
      (#expect (== (.access tokens) "ent-access-tok"))
      (#expect (== (.scopes tokens) ["mcp:tools"]))
      (#expect (== (Std.Array.len (.items log)) 3))

      ; Verify IdP exchange request never receives AS Basic Authorization header.
      (let idp_req (Std.Array.at (.items log) 1))
      (#expect (== (.origin idp_req) idp_issuer))
      (#expect (== (.path idp_req) "/token"))
      (#expect (Std.Option.is_none (HttpMetadata.single (.headers idp_req) "Authorization")))
      (let idp_form (decode_form (.body idp_req)))
      (#expect (== (Std.Map.get idp_form "grant_type") (Std.Option.Some "urn:ietf:params:oauth:grant-type:token-exchange")))
      (#expect (== (Std.Map.get idp_form "requested_token_type") (Std.Option.Some "urn:ietf:params:oauth:token-type:id-jag")))
      (#expect (== (Std.Map.get idp_form "audience") (Std.Option.Some as_issuer)))
      (#expect (== (Std.Map.get idp_form "resource") (Std.Option.Some resource)))
      (#expect (== (Std.Map.get idp_form "subject_token") (Std.Option.Some id_token)))
      (#expect (== (Std.Map.get idp_form "subject_token_type") (Std.Option.Some "urn:ietf:params:oauth:token-type:id_token")))
      (#expect (== (Std.Map.get idp_form "client_id") (Std.Option.Some "idp-client")))
      (#expect (== (Std.Map.get idp_form "scope") (Std.Option.Some "mcp:tools")))

      ; Verify AS JWT-bearer request sends ID-JAG assertion and Basic auth, never the raw ID token.
      (let as_req (Std.Array.at (.items log) 2))
      (#expect (== (.origin as_req) as_issuer))
      (#expect (== (.path as_req) "/token"))
      (#expect (== (decode_basic (.headers as_req)) (Std.Option.Some "as-client:as-secret")))
      (let as_form (decode_form (.body as_req)))
      (#expect (== (Std.Map.get as_form "grant_type") (Std.Option.Some "urn:ietf:params:oauth:grant-type:jwt-bearer")))
      (#expect (== (Std.Map.get as_form "assertion") (Std.Option.Some id_jag)))
      (#expect (== (Std.Map.get as_form "resource") (Std.Option.Some resource)))
      (#expect (== (Std.Map.get as_form "scope") (Std.Option.Some "mcp:tools")))

      ; Cross-origin IdP token endpoint is rejected upfront with zero HTTP calls.
      (let log_xorigin (Log))
      (let bad_creds
        (OAuthGrants.Credentials.Enterprise
          "as-client" "as-secret" "idp-client" id_token idp_issuer "http://127.0.0.1:9999/token"))
      (#expect (has_safe_error
        (run_acquire_error log_xorigin (never_router) bad_creds as_issuer resource [] true 5000) "as-secret"))
      (#expect (Std.Array.is_empty (.items log_xorigin)))

      ; IdP token endpoint with access_token query param is rejected upfront.
      (let log_q (Log))
      (let bad_q_creds
        (OAuthGrants.Credentials.Enterprise
          "as-client" "as-secret" "idp-client" id_token idp_issuer "http://127.0.0.1:4130/token?access_token=leak"))
      (#expect (Std.Option.is_some (run_acquire_error log_q (never_router) bad_q_creds as_issuer resource [] true 5000)))
      (#expect (Std.Array.is_empty (.items log_q)))

      ; Invalid IdP responses (wrong issued_token_type, Bearer token_type, error field, alg:none) fail before AS POST.
      (let bad_jag (make_jwt "{\"alg\":\"none\"}" "{\"sub\":\"u\"}" "sig"))
      (let bad_idp_bodies
        [(interpolate "{\"access_token\":\"" (hole id_jag) "\",\"issued_token_type\":\"urn:ietf:params:oauth:token-type:access_token\",\"token_type\":\"N_A\"}")
         (interpolate "{\"access_token\":\"" (hole id_jag) "\",\"issued_token_type\":\"urn:ietf:params:oauth:token-type:id-jag\",\"token_type\":\"Bearer\"}")
         (interpolate "{\"access_token\":\"" (hole bad_jag) "\",\"issued_token_type\":\"urn:ietf:params:oauth:token-type:id-jag\",\"token_type\":\"N_A\"}")
         (interpolate "{\"error\":\"invalid_grant\",\"access_token\":\"" (hole id_jag) "\",\"issued_token_type\":\"urn:ietf:params:oauth:token-type:id-jag\",\"token_type\":\"N_A\"}")])
      (for (bad_body bad_idp_bodies)
        (let log_bad_idp (Log))
        (let route_bad_idp
          (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
            (match (tuple (Std.Url.Web.origin (.url req)) (Std.Url.Web.path (.url req)))
              ((tuple "http://127.0.0.1:4131" "/.well-known/oauth-authorization-server")
                (json_reply 200
                  "{\"issuer\":\"http://127.0.0.1:4131\",\"token_endpoint\":\"http://127.0.0.1:4131/token\",\"grant_types_supported\":[\"urn:ietf:params:oauth:grant-type:jwt-bearer\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}"))
              ((tuple "http://127.0.0.1:4130" "/token") (json_reply 200 bad_body))
              (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 500))))))
        (#expect (Std.Option.is_some (run_acquire_error log_bad_idp route_bad_idp creds as_issuer resource [] true 5000)))
        ; Must stop after GET AS metadata + POST IdP; never POST to AS /token.
        (#expect (== (Std.Array.len (.items log_bad_idp)) 2)))

      ; If AS metadata rejects the grant, IdP is never contacted.
      (let log_as_fail (Log))
      (let route_as_fail
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (json_reply 200
            "{\"issuer\":\"http://127.0.0.1:4131\",\"token_endpoint\":\"http://127.0.0.1:4131/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}")))
      (#expect (Std.Option.is_some (run_acquire_error log_as_fail route_as_fail creds as_issuer resource [] true 5000)))
      (#expect (== (Std.Array.len (.items log_as_fail)) 1)))

    (test "metadata issuer matching is exact, endpoints stay same-origin, path issuers discover cleanly, and Bearer decoding is strict"
      (let creds (OAuthGrants.Credentials.Basic "cid" "super-secret-value"))

      ; Exact issuer match: trailing slash mismatch must fail before POST /token.
      (let log_slash (Log))
      (let route_slash
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (json_reply 200
            "{\"issuer\":\"http://127.0.0.1:4140/\",\"token_endpoint\":\"http://127.0.0.1:4140/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}")))
      (#expect (has_safe_error
        (run_acquire_error log_slash route_slash creds "http://127.0.0.1:4140" "http://127.0.0.1:4141/mcp" [] true 5000)
        "super-secret-value"))
      (#expect (== (Std.Array.len (.items log_slash)) 1))

      ; Cross-origin token_endpoint in AS metadata must fail before POST /token.
      (let log_xo (Log))
      (let route_xo
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (json_reply 200
            "{\"issuer\":\"http://127.0.0.1:4140\",\"token_endpoint\":\"http://127.0.0.1:9999/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}")))
      (#expect (Std.Option.is_some
        (run_acquire_error log_xo route_xo creds "http://127.0.0.1:4140" "http://127.0.0.1:4141/mcp" [] true 5000)))
      (#expect (== (Std.Array.len (.items log_xo)) 1))

      ; Omitted grant_types_supported defaults to authorization_code/implicit per RFC 8414, rejecting client_credentials.
      (let log_omit (Log))
      (let route_omit
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (json_reply 200
            "{\"issuer\":\"http://127.0.0.1:4140\",\"token_endpoint\":\"http://127.0.0.1:4140/token\",\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}")))
      (#expect (Std.Option.is_some
        (run_acquire_error log_omit route_omit creds "http://127.0.0.1:4140" "http://127.0.0.1:4141/mcp" [] true 5000)))
      (#expect (== (Std.Array.len (.items log_omit)) 1))

      ; Path-based issuer tries all RFC 8414 / OIDC URLs in order and succeeds on the third.
      (let log_path (Log))
      (let route_path
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "GET" "/tenant/.well-known/openid-configuration")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4145/tenant\",\"token_endpoint\":\"http://127.0.0.1:4145/tenant/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}"))
            ((tuple "POST" "/tenant/token")
              (json_reply 200 "{\"access_token\":\"tenant-tok\",\"token_type\":\"Bearer\"}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (let tenant_tok (run_acquire log_path route_path creds "http://127.0.0.1:4145/tenant" "http://127.0.0.1:4146/mcp" [] true 5000))
      (#expect (== (.access tenant_tok) "tenant-tok"))
      (#expect (== (Std.Array.len (.items log_path)) 4))

      ; Non-Bearer token_type from AS token endpoint is strictly rejected by OAuthFlow.tokens.
      (let log_dpop (Log))
      (let route_dpop
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "GET" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4140\",\"token_endpoint\":\"http://127.0.0.1:4140/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}"))
            ((tuple "POST" "/token")
              (json_reply 200 "{\"access_token\":\"dpop-tok\",\"token_type\":\"DPoP\"}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (#expect (Std.Option.is_some
        (run_acquire_error log_dpop route_dpop creds "http://127.0.0.1:4140" "http://127.0.0.1:4141/mcp" [] true 5000)))

      ; Input validation: non-positive timeout, loopback=false with HTTP, fragment in resource, bad scope.
      (let log_in (Log))
      (#expect (Std.Option.is_some
        (run_acquire_error log_in (never_router) creds "https://auth.example" "https://mcp.example/mcp" [] false 0)))
      (#expect (Std.Option.is_some
        (run_acquire_error log_in (never_router) creds "http://127.0.0.1:4140" "http://127.0.0.1:4141/mcp" [] false 5000)))
      (#expect (Std.Option.is_some
        (run_acquire_error log_in (never_router) creds "https://auth.example" "https://mcp.example/mcp#frag" [] false 5000)))
      (#expect (Std.Option.is_some
        (run_acquire_error log_in (never_router) creds "https://auth.example" "https://mcp.example/mcp" ["bad scope"] false 5000)))
      (#expect (Std.Array.is_empty (.items log_in))))))
