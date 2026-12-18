(mount Std)

(add
  (module OAuthHttpTests
    (fn repeat_a ((count Int)) (returns (at (global) String)) (effects) (errors)
      (do
        (let (mut s) "a")
        (let buf (Std.String.Buf.new (~capacity count)))
        (let (mut rem) count)
        (while (> rem 0)
          (if (== (Std.Int.remainder rem 2) 1) (Std.String.Buf.push buf s))
          (set rem (/ rem 2))
          (if (> rem 0) (set s (interpolate (hole s) (hole s)))))
        (Std.String.Buf.take buf)))

    (fn json_reply ((status Int) (body String) (?headers (Std.Array Std.Http.Header) (= (Std.Array.empty))))
      (returns (at (global) Std.Http.Reply)) (effects) (errors)
      (do
        (let buf (type (Std.Array.Buf Std.Http.Header)) (Std.Array.Buf.new))
        (Std.Array.Buf.push buf (Std.Http.Header.text "Content-Type" "application/json"))
        (for (h headers) (Std.Array.Buf.push buf (Std.Clone.clone h)))
        (Std.Http.Reply.fixed
          (Std.Http.Response .status status .headers (Std.Array.Buf.take buf) .body (Std.String.to_bytes body)))))

    (type Log (meta (derive None))
      (record (.paths (mut (at (global) (Std.Array String))) (= (Std.Array.empty)))))

    (type Router (fn (Std.Http.Request) (at (global) Std.Http.Reply)))

    (module (struct) MockHandler (<: Std.Http.Handler.Service)
      (type t (record (.log (at (global) Log)) (.route (at (global) Router))))
      (fn init ((log (at (global) Log)) (route (at (global) Router))) (returns t)
        (t .log log .route route))
      (fn handle ((self (at (local) t)) (request (at (global) Std.Http.Request)))
        (returns (at (local) Std.Http.Reply)) (effects) (errors)
        (do
          (set (.paths (.log self)) (Std.Array.push (.paths (.log self)) (Std.Url.Web.path (.url request))))
          (self.route request)))
      (fn drop ((_self (at (local) t)) (_exit Std.Provided)) (returns Unit) (effects) (errors) ()))

    (fn trusted_ok ((url String) (origin String) (loopback Bool)) (returns Bool) (effects) (errors)
      (match (OAuthHttp.trusted url origin loopback)
        ((error (:mcp.auth _)) false)
        (_ true)))

    (test "trusted enforces safe URLs, exact same-origin pinning, loopback gating, and safe query parameters"
      (#expect (trusted_ok "https://auth.example.com/token" "https://auth.example.com" false))
      (#expect (trusted_ok "HTTPS://AUTH.EXAMPLE.COM:443/token?x=1" "https://auth.example.com/base" false))
      (#expect (trusted_ok "http://127.0.0.1:8080/token" "http://127.0.0.1:8080" true))
      (#expect (trusted_ok "http://localhost:8080/token" "http://localhost:8080" true))
      (#expect (trusted_ok "http://[::1]:8080/token" "http://[::1]:8080" true))

      ; Loopback=false rejects HTTP loopback; cross-origin host/port/scheme rejected; access_token query rejected.
      (for (triple [
        (tuple "http://127.0.0.1:8080/token" "http://127.0.0.1:8080" false)
        (tuple "https://evil.example.com/token" "https://auth.example.com" false)
        (tuple "https://auth.example.com:8443/token" "https://auth.example.com" false)
        (tuple "http://127.0.0.1:8080/token" "https://127.0.0.1:8080" true)
        (tuple "https://auth.example.com/token?access_token=leak" "https://auth.example.com" false)
        (tuple "https://auth.example.com/token?ACCESS%5FTOKEN=leak" "https://auth.example.com" false)
        (tuple "https://auth.example.com/token?q=%ZZ" "https://auth.example.com" false)
        (tuple "https://auth.example.com/token#frag" "https://auth.example.com" false)
        (tuple "https://user:pass@auth.example.com/token" "https://auth.example.com" false)
        (tuple "https://auth.example.com/token" "not-a-url" false)
        (tuple "not-a-url" "https://auth.example.com" false)
      ])
        (let (tuple url origin loopback) triple)
        (#expect (Std.Bool.not (trusted_ok url origin loopback)))))

    (test "nonce validates single DPoP-Nonce header syntax and 4096-byte upper bound"
      (let exact_max (repeat_a 4096))
      (let over_max (repeat_a 4097))
      (#expect (== (OAuthHttp.nonce [(Std.Http.Header.text "DPoP-Nonce" "abc-123_~")]) "abc-123_~"))
      (#expect (== (OAuthHttp.nonce [(Std.Http.Header.text "dpop-nonce" exact_max)]) exact_max))
      (for (bad_hdrs [
        []
        [(Std.Http.Header.text "DPoP-Nonce" "a") (Std.Http.Header.text "dpop-nonce" "b")]
        [(Std.Http.Header.text "DPoP-Nonce" "")]
        [(Std.Http.Header.text "DPoP-Nonce" "has space")]
        [(Std.Http.Header.text "DPoP-Nonce" "bad\"quote")]
        [(Std.Http.Header.text "DPoP-Nonce" "bad\\slash")]
        [(Std.Http.Header.text "DPoP-Nonce" over_max)]
      ])
        (#expect (match (OAuthHttp.nonce bad_hdrs)
          ((error (:mcp.auth msg)) (Std.Bool.not (Std.String.is_empty msg)))
          (_ false)))))

    (test "fetch and read enforce status codes, content-type, JSON parsing, DPoP nonce errors, and 1 MiB body bound"
      (let target (OAuthHttp.trusted "http://127.0.0.1:4210/ep" "http://127.0.0.1:4210" true))
      (let run_fetch
        (fn ((req Std.Http.Request) (route (at (global) Router)) (expected Int))
          (returns (at (global) (Std.Option (Std.Option Std.Wire.Value)))) (effects) (errors)
          (do
            (let log (Log))
            (provide
              (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
               ((MockHandler log route) Std.Http.Handler.Service)
               (Std.Http.Client.Loopback Std.Http.Client.Service))
              (match (OAuthHttp.fetch req 5000 (~expected expected))
                (v (Std.Option.Some v))
                ((error (:mcp.auth _)) Std.Option.None))))))

      (let get_req (Std.Http.Request.make Std.Http.Method.Get target [] b""))
      (let post_req (Std.Http.Request.make Std.Http.Method.Post target [] b"{}"))

      ; GET 200 JSON succeeds (including charset parameter); GET 404/405 returns Some None.
      (#expect (== (run_fetch get_req (fn ((_r Std.Http.Request)) (json_reply 200 "{\"ok\":1}")) 200)
        (Std.Option.Some (Std.Option.Some (Std.Json.parse "{\"ok\":1}")))))
      (#expect (== (run_fetch get_req (fn ((_r Std.Http.Request))
        (Std.Http.Reply.fixed (Std.Http.Response
          .status 200
          .headers [(Std.Http.Header.text "Content-Type" "application/json; charset=utf-8")]
          .body b"{\"ok\":2}"))) 200)
        (Std.Option.Some (Std.Option.Some (Std.Json.parse "{\"ok\":2}")))))
      (#expect (== (run_fetch get_req (fn ((_r Std.Http.Request)) (Std.Http.Reply.fixed (Std.Http.Response.empty 404))) 200)
        (Std.Option.Some Std.Option.None)))
      (#expect (== (run_fetch get_req (fn ((_r Std.Http.Request)) (Std.Http.Reply.fixed (Std.Http.Response.empty 405))) 200)
        (Std.Option.Some Std.Option.None)))

      ; POST 404/405, wrong status, wrong content-type, and invalid JSON fail closed.
      (#expect (Std.Option.is_none (run_fetch post_req (fn ((_r Std.Http.Request)) (Std.Http.Reply.fixed (Std.Http.Response.empty 404))) 200)))
      (#expect (Std.Option.is_none (run_fetch post_req (fn ((_r Std.Http.Request)) (Std.Http.Reply.fixed (Std.Http.Response.empty 405))) 200)))
      (#expect (Std.Option.is_none (run_fetch post_req (fn ((_r Std.Http.Request)) (json_reply 200 "{\"ok\":1}")) 201)))
      (#expect (Std.Option.is_none (run_fetch get_req (fn ((_r Std.Http.Request))
        (Std.Http.Reply.fixed (Std.Http.Response
          .status 200 .headers [(Std.Http.Header.text "Content-Type" "text/plain")] .body b"{}"))) 200)))
      (#expect (Std.Option.is_none (run_fetch get_req (fn ((_r Std.Http.Request)) (json_reply 200 "{broken")) 200)))

      ; Exact 1 MiB (1048576 bytes) succeeds; 1048577 bytes fails with "OAuth response exceeds 1 MiB".
      (let overhead (Std.String.byte_len "{\"p\":\"\"}"))
      (let exact_body (interpolate "{\"p\":\"" (hole (repeat_a (- 1048576 overhead))) "\"}"))
      (let over_body (interpolate "{\"p\":\"" (hole (repeat_a (+ (- 1048576 overhead) 1))) "\"}"))
      (#expect (== (Std.String.byte_len exact_body) 1048576))
      (#expect (== (Std.String.byte_len over_body) 1048577))
      (#expect (Std.Option.is_some (run_fetch get_req (fn ((_r Std.Http.Request)) (json_reply 200 exact_body)) 200)))
      (let over_log (Log))
      (let over_route (fn ((_r Std.Http.Request)) (returns (at (global) Std.Http.Reply)) (json_reply 200 over_body)))
      (let over_err
        (provide
          (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
           ((MockHandler over_log over_route) Std.Http.Handler.Service)
           (Std.Http.Client.Loopback Std.Http.Client.Service))
          (match (OAuthHttp.fetch get_req 5000)
            ((error (:mcp.auth msg)) msg)
            (_ ""))))
      (#expect (== over_err "OAuth response exceeds 1 MiB"))

      ; DPoP 400 use_dpop_nonce raises :mcp.nonce in read and "Repeated DPoP nonce challenge" in fetch.
      (let dpop_req (Std.Http.Request.make Std.Http.Method.Post target [(Std.Http.Header.text "DPoP" "proof-jwt")] b"a=1"))
      (let nonce_log (Log))
      (let nonce_route (fn ((_r Std.Http.Request)) (returns (at (global) Std.Http.Reply))
        (json_reply 400 "{\"error\":\"use_dpop_nonce\"}"
          (~headers [(Std.Http.Header.text "DPoP-Nonce" "fresh-nonce-1")]))))
      (let read_nonce
        (provide
          (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
           ((MockHandler nonce_log nonce_route) Std.Http.Handler.Service)
           (Std.Http.Client.Loopback Std.Http.Client.Service))
          (match (OAuthHttp.read dpop_req 5000 200)
            ((error (:mcp.nonce n)) n)
            (_ ""))))
      (#expect (== read_nonce "fresh-nonce-1"))
      (let fetch_nonce_err
        (provide
          (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
           ((MockHandler nonce_log nonce_route) Std.Http.Handler.Service)
           (Std.Http.Client.Loopback Std.Http.Client.Service))
          (match (OAuthHttp.fetch dpop_req 5000)
            ((error (:mcp.auth msg)) msg)
            (_ ""))))
      (#expect (== fetch_nonce_err "Repeated DPoP nonce challenge"))
      ; DPoP 400 with another error returns "DPoP token request rejected".
      (let other_route (fn ((_r Std.Http.Request)) (returns (at (global) Std.Http.Reply))
        (json_reply 400 "{\"error\":\"invalid_grant\"}")))
      (let other_err
        (provide
          (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
           ((MockHandler nonce_log other_route) Std.Http.Handler.Service)
           (Std.Http.Client.Loopback Std.Http.Client.Service))
          (match (OAuthHttp.fetch dpop_req 5000)
            ((error (:mcp.auth msg)) msg)
            (_ ""))))
      (#expect (== other_err "DPoP token request rejected")))

    (test "discover stops on first 200 candidate, fails if all 404/405, and redeem decodes Bearer tokens"
      (let origin "http://127.0.0.1:4211")
      (let urls [
        "http://127.0.0.1:4211/first"
        "http://127.0.0.1:4211/second"
        "http://127.0.0.1:4211/third"
      ])
      (let log (Log))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (Std.Url.Web.path (.url req))
            ("/first" (Std.Http.Reply.fixed (Std.Http.Response.empty 404)))
            ("/second" (json_reply 200 "{\"found\":true}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 500))))))
      (let found
        (provide
          (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
           ((MockHandler log route) Std.Http.Handler.Service)
           (Std.Http.Client.Loopback Std.Http.Client.Service))
          (OAuthHttp.discover urls origin true 5000)))
      (#expect (== found (Std.Json.parse "{\"found\":true}")))
      (#expect (== (.paths log) ["/first" "/second"]))

      ; All 404/405 fails with "No OAuth metadata found".
      (let log_miss (Log))
      (let miss_route (fn ((_r Std.Http.Request)) (returns (at (global) Std.Http.Reply))
        (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))
      (let miss_err
        (provide
          (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
           ((MockHandler log_miss miss_route) Std.Http.Handler.Service)
           (Std.Http.Client.Loopback Std.Http.Client.Service))
          (match (OAuthHttp.discover urls origin true 5000)
            ((error (:mcp.auth msg)) msg)
            (_ ""))))
      (#expect (== miss_err "No OAuth metadata found"))
      (#expect (== (.paths log_miss) ["/first" "/second" "/third"]))

      ; redeem posts form to token endpoint and validates Bearer tokens.
      (let srv (AuthDiscovery.Server
        .issuer origin
        .authorize "http://127.0.0.1:4211/authorize"
        .token "http://127.0.0.1:4211/token"))
      (let form (OAuthFlow.Form .body b"grant_type=refresh_token&refresh_token=rt1"
        .authorization (Std.Option.Some "Basic Y2lkOnNlYw==")))
      (let log_tok (Log))
      (let tok_route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (if (&& (== (Std.Url.Web.path (.url req)) "/token")
                  (== (HttpMetadata.single (.headers req) "Authorization") (Std.Option.Some "Basic Y2lkOnNlYw==")))
            (json_reply 200 "{\"access_token\":\"at-redeemed\",\"token_type\":\"Bearer\",\"expires_in\":120}")
            (Std.Http.Reply.fixed (Std.Http.Response.empty 401)))))
      (let tokens
        (provide
          (((Std.Time.Clock.Fixed (Std.Time.Instant.epoch)) Std.Time.Clock.Service)
           ((Std.Crypto.Random.Fixed b"01234567890123456789012345678901") Std.Crypto.Random.Service)
           ((MockHandler log_tok tok_route) Std.Http.Handler.Service)
           (Std.Http.Client.Loopback Std.Http.Client.Service))
          (OAuthHttp.redeem srv form true 5000)))
      (#expect (== (.access tokens) "at-redeemed"))
      (#expect (== (.expires_in tokens) (Std.Option.Some 120))))))
