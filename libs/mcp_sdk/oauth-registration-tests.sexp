(mount Std)

(add
  (module OAuthRegistrationTests
    (fn mk_server ((methods (Std.Array String)) (?registration String))
      (returns (at (global) AuthDiscovery.Server)) (effects) (errors)
      (AuthDiscovery.Server
        .issuer "http://127.0.0.1:4201"
        .authorize "http://127.0.0.1:4201/authorize"
        .token "http://127.0.0.1:4201/token"
        .registration registration
        .methods methods))

    (fn json_reply ((status Int) (body String) (?content_type String (= "application/json")))
      (returns (at (global) Std.Http.Reply)) (effects) (errors)
      (Std.Http.Reply.fixed
        (Std.Http.Response
          .status status
          .headers [(Std.Http.Header.text "Content-Type" content_type)]
          .body (Std.String.to_bytes body))))

    (type Recorded
      (record
        (.method String)
        (.path String)
        (.headers (Std.Array Std.Http.Header))
        (.body Std.Bytes)))

    (module (behavior derived (Std.Clone Recorded)))

    (type Log (meta (derive None))
      (record (.items (mut (at (global) (Std.Array Recorded))) (= (Std.Array.empty)))))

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
              .path (Std.Url.Web.path (.url request))
              .headers (Std.Clone.clone (.headers request))
              .body (Std.Clone.clone (.body request))))
          (set (.items (.log self)) (Std.Array.push (.items (.log self)) entry))
          (self.route request)))
      (fn drop ((_self (at (local) t)) (_exit Std.Provided)) (returns Unit) (effects) (errors) ()))

    (fn run_register
      ((log (at (global) Log)) (route (at (global) Router))
        (server AuthDiscovery.Server) (name String) (app_type String) (redirect String)
        (loopback Bool) (timeout_ms Int))
      (returns (at (global) OAuthFlow.Client)) (effects) (errors (:mcp.auth String))
      (provide
        (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
         ((MockHandler log route) Std.Http.Handler.Service)
         (Std.Http.Client.Loopback Std.Http.Client.Service))
        (OAuthRegistration.register server name app_type redirect loopback timeout_ms)))

    (test "method selects auth method with precedence none > client_secret_basic/default > client_secret_post"
      (#expect (== (OAuthRegistration.method (mk_server ["client_secret_basic" "none" "client_secret_post"])) "none"))
      (#expect (== (OAuthRegistration.method (mk_server [])) "client_secret_basic"))
      (#expect (== (OAuthRegistration.method (mk_server ["client_secret_post" "client_secret_basic"])) "client_secret_basic"))
      (#expect (== (OAuthRegistration.method (mk_server ["private_key_jwt" "client_secret_post"])) "client_secret_post"))
      (#expect (match (OAuthRegistration.method (mk_server ["private_key_jwt" "client_secret_jwt"]))
        ((error (:mcp.auth msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false))))

    (test "metadata builds RFC 7591 registration document and rejects empty names or invalid application types"
      (let doc (OAuthRegistration.metadata "Ship Client" "native" "http://127.0.0.1:4311/cb" "none"))
      (#expect (== doc (Std.Json.parse
        "{\"client_name\":\"Ship Client\",\"application_type\":\"native\",\"redirect_uris\":[\"http://127.0.0.1:4311/cb\"],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"}")))
      (let web_doc (OAuthRegistration.metadata "Web App" "web" "https://app.example/cb" "client_secret_basic"))
      (#expect (== (Std.Wire.Value.get web_doc "application_type") (Std.Option.Some (Std.Wire.Value.String "web"))))
      (#expect (== (Std.Wire.Value.get web_doc "token_endpoint_auth_method")
        (Std.Option.Some (Std.Wire.Value.String "client_secret_basic"))))
      (for (pair [(tuple "" "native") (tuple "App" "") (tuple "App" "desktop") (tuple "App" "Native")])
        (let (tuple name kind) pair)
        (#expect (match (OAuthRegistration.metadata name kind "http://127.0.0.1:4311/cb" "none")
          ((error (:mcp.auth msg)) (Std.Bool.not (Std.String.is_empty msg)))
          (_ false)))))

    (test "decode validates client_id, redirects, auth method, and discards secrets for public clients"
      (let redir "http://127.0.0.1:4311/cb")
      ; Public client without secret
      (let c_pub (OAuthRegistration.decode (Std.Json.parse
        "{\"client_id\":\"pub-1\",\"redirect_uris\":[\"http://127.0.0.1:4311/cb\"],\"token_endpoint_auth_method\":\"none\"}")
        redir "none"))
      (#expect (== (.id c_pub) "pub-1"))
      (#expect (== (.method c_pub) "none"))
      (#expect (== (.secret c_pub) Std.Option.None))

      ; Public client drops unexpected client_secret string returned by server
      (let c_pub_drop (OAuthRegistration.decode (Std.Json.parse
        "{\"client_id\":\"pub-2\",\"client_secret\":\"unsolicited-secret\"}")
        redir "none"))
      (#expect (== (.id c_pub_drop) "pub-2"))
      (#expect (== (.secret c_pub_drop) Std.Option.None))

      ; Confidential client retains client_secret when requested
      (let c_basic (OAuthRegistration.decode (Std.Json.parse
        "{\"client_id\":\"conf-1\",\"client_secret\":\"sec-1\",\"token_endpoint_auth_method\":\"client_secret_basic\"}")
        redir "client_secret_basic"))
      (#expect (== (.id c_basic) "conf-1"))
      (#expect (== (.method c_basic) "client_secret_basic"))
      (#expect (== (.secret c_basic) (Std.Option.Some "sec-1")))

      ; Reject error field, missing/bad client_id, mismatched redirect/method, missing/invalid secret
      (for (pair [
        (tuple "{\"error\":\"invalid_client_metadata\",\"client_id\":\"x\"}" "none")
        (tuple "{}" "none")
        (tuple "{\"client_id\":123}" "none")
        (tuple "{\"client_id\":\"\"}" "none")
        (tuple "{\"client_id\":\"x\",\"redirect_uris\":[\"http://127.0.0.1:9999/cb\"]}" "none")
        (tuple "{\"client_id\":\"x\",\"redirect_uris\":[\"http://127.0.0.1:4311/cb\",\"https://evil.example/cb\"]}" "none")
        (tuple "{\"client_id\":\"x\",\"redirect_uris\":[]}" "none")
        (tuple "{\"client_id\":\"x\",\"redirect_uris\":\"http://127.0.0.1:4311/cb\"}" "none")
        (tuple "{\"client_id\":\"x\",\"token_endpoint_auth_method\":\"client_secret_basic\"}" "none")
        (tuple "{\"client_id\":\"x\",\"token_endpoint_auth_method\":null}" "none")
        (tuple "{\"client_id\":\"x\",\"client_secret\":123}" "none")
        (tuple "{\"client_id\":\"x\",\"client_secret\":null}" "client_secret_basic")
        (tuple "{\"client_id\":\"x\"}" "client_secret_basic")
        (tuple "{\"client_id\":\"x\",\"client_secret\":\"\"}" "client_secret_post")
      ])
        (let (tuple raw_json method) pair)
        (#expect (match (OAuthRegistration.decode (Std.Json.parse raw_json) redir method)
          ((error (:mcp.auth msg)) (Std.Bool.not (Std.String.is_empty msg)))
          (_ false)))))

    (test "register posts metadata to same-origin registration_endpoint expecting HTTP 201"
      (let redir "http://127.0.0.1:4311/cb")
      (let log (Log))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (if (&& (== (Std.Http.Method.to_string (.method req)) "POST")
                  (== (Std.Url.Web.path (.url req)) "/register"))
            (json_reply 201
              "{\"client_id\":\"dyn-1\",\"client_secret\":\"dyn-sec\",\"redirect_uris\":[\"http://127.0.0.1:4311/cb\"],\"token_endpoint_auth_method\":\"client_secret_basic\"}")
            (Std.Http.Reply.fixed (Std.Http.Response.empty 404)))))
      (let srv (mk_server ["client_secret_basic"] (~registration "http://127.0.0.1:4201/register")))
      (let client (run_register log route srv "My MCP Client" "native" redir true 5000))
      (#expect (== (.id client) "dyn-1"))
      (#expect (== (.method client) "client_secret_basic"))
      (#expect (== (.secret client) (Std.Option.Some "dyn-sec")))
      (#expect (== (Std.Array.len (.items log)) 1))
      (let sent (Std.Array.at (.items log) 0))
      (#expect (== (.method sent) "POST"))
      (#expect (== (.path sent) "/register"))
      (#expect (== (HttpMetadata.single (.headers sent) "Content-Type") (Std.Option.Some "application/json")))
      (#expect (== (HttpMetadata.single (.headers sent) "Accept") (Std.Option.Some "application/json")))
      (let sent_doc (Std.Json.parse_bytes (.body sent)))
      (#expect (== (Std.Wire.Value.get sent_doc "client_name") (Std.Option.Some (Std.Wire.Value.String "My MCP Client"))))
      (#expect (== (Std.Wire.Value.get sent_doc "token_endpoint_auth_method")
        (Std.Option.Some (Std.Wire.Value.String "client_secret_basic"))))

      ; Missing registration_endpoint and cross-origin registration_endpoint fail with zero HTTP requests.
      (let log_zero (Log))
      (let never_route (fn ((_req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
        (Std.Http.Reply.fixed (Std.Http.Response.empty 500))))
      (#expect (match (run_register log_zero never_route (mk_server ["none"]) "App" "native" redir true 5000)
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (run_register log_zero never_route
        (mk_server ["none"] (~registration "http://127.0.0.1:9999/register")) "App" "native" redir true 5000)
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (match (run_register log_zero never_route srv "App" "native" redir false 5000)
        ((error (:mcp.auth _)) true) (_ false)))
      (#expect (Std.Array.is_empty (.items log_zero)))

      ; Non-201 response (e.g. 200 or 400) or non-JSON content type is rejected.
      (for (spec [
        (tuple 200 "{\"client_id\":\"x\"}" "application/json")
        (tuple 400 "{\"error\":\"invalid_client_metadata\"}" "application/json")
        (tuple 201 "{\"client_id\":\"x\"}" "text/plain")
        (tuple 201 "{not-json" "application/json")
      ])
        (let (tuple status body ct) spec)
        (let log_bad (Log))
        (let route_bad (fn ((_req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (json_reply status body (~content_type ct))))
        (#expect (match (run_register log_bad route_bad (mk_server ["none"] (~registration "http://127.0.0.1:4201/register"))
          "App" "native" redir true 5000)
          ((error (:mcp.auth _)) true) (_ false)))))))
