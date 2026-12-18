(mount Std)

(add
  (module AuthClientTests
    (fn json_reply ((status Int) (body String))
      (returns (at (global) Std.Http.Reply)) (effects) (errors)
      (Std.Http.Reply.fixed
        (Std.Http.Response
          .status status
          .headers [(Std.Http.Header.text "Content-Type" "application/json")]
          .body (Std.String.to_bytes body))))

    (fn seed_bytes () (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (Std.Bytes.Buf.new (~capacity 256)))
        (let (mut i) 0)
        (while (< i 256)
          (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int (Std.Int.remainder (+ 11 i) 256)))
          (set i (+ i 1)))
        (Std.Bytes.Buf.take buf)))

    (fn query_param ((url String) (key String)) (returns (at (global) String)) (effects) (errors)
      (match (Std.Url.Uri.parse url)
        ((error _) (Std.Defect.panic (++ "Invalid authorize URL: " url)))
        (uri
          (match (Std.Url.Uri.query uri)
            (Std.Option.None (Std.Defect.panic "Expected query string"))
            ((Std.Option.Some q)
              (match (Std.Url.decode_query q)
                ((error _) (Std.Defect.panic (++ "Invalid query: " q)))
                (entries
                  (do
                    (let (mut found) (type (Std.Option String)) Std.Option.None)
                    (for (e entries)
                      (if (== (.key e) key) (set found (Std.Option.Some (Std.Clone.clone (.value e))))))
                    (match found
                      ((Std.Option.Some v) v)
                      (Std.Option.None (Std.Defect.panic (++ "Missing query param: " key))))))))))))

    (type Counter (meta (derive None))
      (record (.consents (mut Int) (= 0)) (.last_scope (mut String) (= ""))))

    (type Router (fn (Std.Http.Request) (at (global) Std.Http.Reply)))

    (module (struct) MockHandler (<: Std.Http.Handler.Service)
      (type t (record (.route (at (global) Router))))
      (fn init ((route (at (global) Router))) (returns t) (t .route route))
      (fn handle ((self (at (local) t)) (request (at (global) Std.Http.Request)))
        (returns (at (local) Std.Http.Reply)) (effects) (errors)
        (self.route request))
      (fn drop ((_self (at (local) t)) (_exit Std.Provided)) (returns Unit) (effects) (errors) ()))

    (fn advance_ms ((clock (at (global) Std.Timer.Virtual.State)) (ms Int)) (returns Unit) (effects) (errors)
      (set (.now_ns clock) (+ (.now_ns clock) (* ms 1000000))))

    (test "expired enforces exclusive expires_in boundary and never expires when absent"
      (let clock (Std.Timer.Virtual.new))
      (provide (((Std.Timer.Virtual.Clock clock)))
        (let no_exp (AuthClient.Grant .tokens (OAuthFlow.Tokens .access "at") .issued_ns 0))
        (#expect (Std.Bool.not (AuthClient.expired no_exp)))
        (advance_ms clock 100000000)
        (#expect (Std.Bool.not (AuthClient.expired no_exp)))

        (let issued (Std.Time.Clock.Service.monotonic_nanos))
        (let timed (AuthClient.Grant .tokens (OAuthFlow.Tokens .access "at" .expires_in (Std.Option.Some 60)) .issued_ns issued))
        (#expect (Std.Bool.not (AuthClient.expired timed)))
        (advance_ms clock 59999)
        (#expect (Std.Bool.not (AuthClient.expired timed)))
        (advance_ms clock 1)
        (#expect (AuthClient.expired timed))
        (advance_ms clock 10000)
        (#expect (AuthClient.expired timed))))

    (test "oauth and machine validate timeout, endpoint, redirect, issuer, client, and CIMD URL upfront"
      (let consent (fn ((_url String)) (returns (at (global) String)) (effects) (errors (:mcp.auth String))
        "http://127.0.0.1:4311/cb?code=c&state=s"))
      (let reg (AuthClient.Registration.Registered "https://auth.example" (OAuthFlow.Client .id "cid")))
      ; Valid oauth config succeeds, including CIMD URL with path.
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp" (~registration reg)
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent))
        ((error (:mcp.auth _)) false)
        (prov (== (.endpoint prov) "https://mcp.example/mcp"))))
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp"
          (~registration (AuthClient.Registration.Registered "https://auth.example"
            (OAuthFlow.Client .id "https://app.example/client.json")))
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent))
        ((error (:mcp.auth _)) false)
        (_ true)))

      ; Reject non-positive timeout, unsafe endpoint, bad redirect, bad issuer, CIMD without path, invalid client.
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp" (~registration reg)
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent) (~timeout_ms 0))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.oauth "http://127.0.0.1:4220/mcp" (~registration reg)
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent) (~loopback false))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp#frag" (~registration reg)
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp" (~registration reg)
          (~redirect "http://127.0.0.1:4311/cb?code=collide") (~consent consent))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp"
          (~registration (AuthClient.Registration.Registered "https://auth.example?q=1" (OAuthFlow.Client .id "cid")))
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp"
          (~registration (AuthClient.Registration.Registered "https://auth.example" (OAuthFlow.Client .id "https://app.example/")))
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.oauth "https://mcp.example/mcp"
          (~registration (AuthClient.Registration.Registered "https://auth.example"
            (OAuthFlow.Client .id "cid" .method "client_secret_basic")))
          (~redirect "http://127.0.0.1:4311/cb") (~consent consent))
        ((error (:mcp.auth _)) true) (_ false)))

      ; AuthClient.machine upfront validation
      (let creds (OAuthGrants.Credentials.Basic "cid" "sec"))
      (#expect (match (AuthClient.machine "https://mcp.example/mcp" "https://auth.example" creds (~timeout_ms 0))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.machine "http://127.0.0.1:4220/mcp" "https://auth.example" creds (~loopback false))
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (AuthClient.machine "https://mcp.example/mcp" "https://auth.example?q=1" creds)
        ((error (:mcp.auth _)) true) (_ false))))

    (test "oauth provider handles initial 401, refresh without consent, 403 step-up, and rejects bad challenges"
      (let mcp_origin "http://127.0.0.1:4230")
      (let endpoint "http://127.0.0.1:4230/mcp")
      (let issuer "http://127.0.0.1:4231")
      (let redirect "http://127.0.0.1:4311/cb")
      (let counter (Counter))
      (let consent
        (fn ((url String)) (returns (at (global) String)) (effects) (errors (:mcp.auth String))
          (do
            (set (.consents counter) (+ (.consents counter) 1))
            (set (.last_scope counter) (query_param url "scope"))
            (let st (query_param url "state"))
            (interpolate (hole redirect) "?code=auth-code-1&state=" (hole st) "&iss=http%3A%2F%2F127.0.0.1%3A4231"))))
      (let provider
        (AuthClient.oauth endpoint
          (~registration (AuthClient.Registration.Registered issuer (OAuthFlow.Client .id "pub-cid")))
          (~redirect redirect)
          (~consent consent)
          (~loopback true)
          (~timeout_ms 5000)))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Url.Web.origin (.url req)) (Std.Url.Web.path (.url req)))
            ((tuple "http://127.0.0.1:4230" "/.well-known/oauth-protected-resource/mcp")
              (json_reply 200
                "{\"resource\":\"http://127.0.0.1:4230/mcp\",\"authorization_servers\":[\"http://127.0.0.1:4231\"],\"scopes_supported\":[\"read\",\"write\"]}"))
            ((tuple "http://127.0.0.1:4231" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4231\",\"authorization_endpoint\":\"http://127.0.0.1:4231/authorize\",\"token_endpoint\":\"http://127.0.0.1:4231/token\",\"code_challenge_methods_supported\":[\"S256\"],\"authorization_response_iss_parameter_supported\":true,\"scopes_supported\":[\"read\",\"write\",\"offline_access\"]}"))
            ((tuple "http://127.0.0.1:4231" "/token")
              (do
                (let body (Std.Option.with_default (Std.Bytes.to_utf8 (.body req)) (~default "")))
                (if (Std.String.contains body (~needle "grant_type=refresh_token"))
                  (json_reply 200 "{\"access_token\":\"at-refreshed\",\"token_type\":\"Bearer\",\"expires_in\":300}")
                  (json_reply 200 "{\"access_token\":\"at-initial\",\"token_type\":\"Bearer\",\"refresh_token\":\"rt-1\",\"expires_in\":300}"))))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (provide
        (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
         ((Std.Crypto.Random.Fixed (seed_bytes)) Std.Crypto.Random.Service)
         ((MockHandler route) Std.Http.Handler.Service)
         (Std.Http.Client.Loopback Std.Http.Client.Service))
        ; 1. Initial 401 with scope="read offline_access" strips attacker-requested offline_access (offline=false).
        (let hdr401 [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"read offline_access\"")])
        (let g1 (provider.respond Std.Option.None 401 hdr401))
        (#expect (== (.access (.tokens g1)) "at-initial"))
        (#expect (== (.refresh (.tokens g1)) (Std.Option.Some "rt-1")))
        (#expect (== (.consents counter) 1))
        (#expect (== (.last_scope counter) "read"))

        ; 2. Subsequent 401 with existing grant uses refresh_token WITHOUT re-invoking consent.
        (let g2 (provider.respond (Std.Option.Some g1) 401 [(Std.Http.Header.text "WWW-Authenticate" "Bearer error=\"invalid_token\"")]))
        (#expect (== (.access (.tokens g2)) "at-refreshed"))
        (#expect (== (.refresh (.tokens g2)) (Std.Option.Some "rt-1")))
        (#expect (== (.consents counter) 1))

        ; 3. 403 insufficient_scope with new scope "write" steps up via consent with union ["read", "write"].
        (let g3 (provider.respond (Std.Option.Some g2) 403
          [(Std.Http.Header.text "WWW-Authenticate" "Bearer error=\"insufficient_scope\", scope=\"write\"")]))
        (#expect (== (.consents counter) 2))
        (#expect (== (.last_scope counter) "read write"))
        (#expect (== (.access (.tokens g3)) "at-initial"))

        ; 4. 403 for already-granted scope fails closed without re-prompting consent.
        (#expect (match (provider.respond (Std.Option.Some g3) 403
            [(Std.Http.Header.text "WWW-Authenticate" "Bearer error=\"insufficient_scope\", scope=\"read\"")])
          ((error (:mcp.auth msg)) (== msg "MCP resource rejected already granted scopes"))
          (_ false)))
        (#expect (== (.consents counter) 2))

        ; 5. 403 without insufficient_scope and 401 with invalid_request fail closed.
        (#expect (match (provider.respond (Std.Option.Some g3) 403 [])
          ((error (:mcp.auth msg)) (== msg "Forbidden by the MCP resource"))
          (_ false)))
        (#expect (match (provider.respond Std.Option.None 401
            [(Std.Http.Header.text "WWW-Authenticate" "Bearer error=\"invalid_request\"")])
          ((error (:mcp.auth msg)) (== msg "MCP resource rejected the authorization request"))
          (_ false)))))

    (test "machine provider acquires client_credentials on first 401 and refuses replay on prior grant or 403"
      (let endpoint "http://127.0.0.1:4240/mcp")
      (let issuer "http://127.0.0.1:4241")
      (let creds (OAuthGrants.Credentials.Basic "svc-id" "svc-secret"))
      (let provider (AuthClient.machine endpoint issuer creds (~loopback true) (~timeout_ms 5000)))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Url.Web.origin (.url req)) (Std.Url.Web.path (.url req)))
            ((tuple "http://127.0.0.1:4240" "/.well-known/oauth-protected-resource/mcp")
              (json_reply 200
                "{\"resource\":\"http://127.0.0.1:4240/mcp\",\"authorization_servers\":[\"http://127.0.0.1:4241\"],\"scopes_supported\":[\"svc:read\"]}"))
            ((tuple "http://127.0.0.1:4241" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4241\",\"token_endpoint\":\"http://127.0.0.1:4241/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}"))
            ((tuple "http://127.0.0.1:4241" "/token")
              (json_reply 200 "{\"access_token\":\"svc-tok-1\",\"token_type\":\"Bearer\",\"expires_in\":600}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (provide
        (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
         ((Std.Crypto.Random.Fixed (seed_bytes)) Std.Crypto.Random.Service)
         ((MockHandler route) Std.Http.Handler.Service)
         (Std.Http.Client.Loopback Std.Http.Client.Service))
        (let grant (provider.respond Std.Option.None 401 []))
        (#expect (== (.access (.tokens grant)) "svc-tok-1"))
        ; Never replays credentials on second 401 or 403.
        (#expect (match (provider.respond (Std.Option.Some grant) 401 [])
          ((error (:mcp.auth _)) true) (_ false)))
        (#expect (match (provider.respond Std.Option.None 403 [])
          ((error (:mcp.auth _)) true) (_ false)))))))
