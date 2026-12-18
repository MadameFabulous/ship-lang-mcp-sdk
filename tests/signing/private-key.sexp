(mount Std)
(mount McpSdk)
(open McpSdk)
(open McpSdk.OAuthGrantsTests)

(add
  (module PrivateKeyTests
    (fn decode_jwt_part ((jwt String) (index Int))
      (returns (at (global) (Std.Option Std.Wire.Value))) (effects) (errors)
      (do
        (let parts (Std.String.split jwt (~on ".")))
        (if (<= (Std.Array.len parts) index)
          Std.Option.None
          (match (Std.Wire.Base64.decode_url (Std.Array.at parts index))
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some raw)
              (match (Std.Json.parse_bytes raw)
                ((error _) Std.Option.None)
                (val (Std.Option.Some val))))))))

    (test "client_credentials with private_key_jwt signs assertion for exact issuer audience and checks signing algs"
      (let issuer "http://127.0.0.1:4110")
      (let resource "http://127.0.0.1:4111/mcp")
      (let log (Log))
      (let route
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (match (tuple (Std.Http.Method.to_string (.method req)) (Std.Url.Web.path (.url req)))
            ((tuple "GET" "/.well-known/oauth-authorization-server")
              (json_reply 200
                "{\"issuer\":\"http://127.0.0.1:4110\",\"token_endpoint\":\"http://127.0.0.1:4110/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"private_key_jwt\"],\"token_endpoint_auth_signing_alg_values_supported\":[\"ES256\"]}"))
            ((tuple "POST" "/token")
              (json_reply 200 "{\"access_token\":\"cc-jwt-tok\",\"token_type\":\"Bearer\",\"expires_in\":3600}"))
            (_ (Std.Http.Reply.fixed (Std.Http.Response.empty 404))))))
      (let creds (OAuthGrants.Credentials.PrivateKey "conformance-test-client" (OAuthProofTests.rfc7515_pem)))
      (let tokens (run_acquire log route creds issuer resource ["read"] true 5000))
      (#expect (== (.access tokens) "cc-jwt-tok"))
      (#expect (== (Std.Array.len (.items log)) 2))
      (let post_req (Std.Array.at (.items log) 1))
      (#expect (Std.Option.is_none (HttpMetadata.single (.headers post_req) "Authorization")))
      (let form (decode_form (.body post_req)))
      (#expect (== (Std.Map.get form "grant_type") (Std.Option.Some "client_credentials")))
      (#expect (== (Std.Map.get form "client_assertion_type")
        (Std.Option.Some "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")))
      (#expect (== (Std.Map.get form "resource") (Std.Option.Some resource)))
      (#expect (== (Std.Map.get form "scope") (Std.Option.Some "read")))
      (let assertion
        (match (Std.Map.get form "client_assertion")
          ((Std.Option.Some value) value)
          (Std.Option.None (do (#expect false) ""))))
      (let parts (Std.String.split assertion (~on ".")))
      (#expect (== (Std.Array.len parts) 3))
      (let hdr (decode_jwt_part assertion 0))
      (let pay (decode_jwt_part assertion 1))
      (match hdr
        ((Std.Option.Some (Std.Wire.Value.Object obj))
          (do
            (#expect (== (Std.Map.get obj "alg") (Std.Option.Some (Std.Wire.Value.String "ES256"))))
            (#expect (== (Std.Map.get obj "typ") (Std.Option.Some (Std.Wire.Value.String "JWT"))))
            (#expect (Std.Option.is_none (Std.Map.get obj "jwk")))))
        (_ (#expect false)))
      (match pay
        ((Std.Option.Some (Std.Wire.Value.Object obj))
          (do
            (#expect (== (Std.Map.get obj "iss") (Std.Option.Some (Std.Wire.Value.String "conformance-test-client"))))
            (#expect (== (Std.Map.get obj "sub") (Std.Option.Some (Std.Wire.Value.String "conformance-test-client"))))
            (#expect (== (Std.Map.get obj "aud") (Std.Option.Some (Std.Wire.Value.String issuer))))
            (match (Std.Map.get obj "jti")
              ((Std.Option.Some (Std.Wire.Value.String j)) (#expect (Std.Bool.not (Std.String.is_empty j))))
              (_ (#expect false)))
            (match (tuple (Std.Map.get obj "iat") (Std.Map.get obj "exp"))
              ((tuple (Std.Option.Some (Std.Wire.Value.Number iat_s)) (Std.Option.Some (Std.Wire.Value.Number exp_s)))
                (match (tuple (Std.String.to_int iat_s) (Std.String.to_int exp_s))
                  ((tuple (Std.Option.Some iat_n) (Std.Option.Some exp_n)) (#expect (== (- exp_n iat_n) 300)))
                  (_ (#expect false))))
              (_ (#expect false)))))
        (_ (#expect false)))
      (let cert (ProofTests.rfc7515_cert_der))
      (#expect (ProofTests.verify_jws_es256 cert assertion))
      (#expect (ProofTests.verify_jws_es256_tamper_rejected cert assertion))

      ; Reject unsupported signing algorithm before posting to /token.
      (let log_rs (Log))
      (let route_rs
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (if (== (Std.Url.Web.path (.url req)) "/.well-known/oauth-authorization-server")
            (json_reply 200
              "{\"issuer\":\"http://127.0.0.1:4110\",\"token_endpoint\":\"http://127.0.0.1:4110/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"private_key_jwt\"],\"token_endpoint_auth_signing_alg_values_supported\":[\"RS256\"]}")
            (Std.Http.Reply.fixed (Std.Http.Response.empty 500)))))
      (#expect (OAuthGrantsTests.has_safe_error (run_acquire_error log_rs route_rs creds issuer resource [] true 5000) "BEGIN PRIVATE KEY"))
      (#expect (== (Std.Array.len (.items log_rs)) 1))

      ; Reject 'none' in signing alg values and omitted private_key_jwt auth method.
      (let log_none (Log))
      (let route_none
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (json_reply 200
            "{\"issuer\":\"http://127.0.0.1:4110\",\"token_endpoint\":\"http://127.0.0.1:4110/token\",\"grant_types_supported\":[\"client_credentials\"],\"token_endpoint_auth_methods_supported\":[\"private_key_jwt\"],\"token_endpoint_auth_signing_alg_values_supported\":[\"ES256\",\"none\"]}")))
      (#expect (Std.Option.is_some (run_acquire_error log_none route_none creds issuer resource [] true 5000)))
      (#expect (== (Std.Array.len (.items log_none)) 1))

      (let log_def (Log))
      (let route_def
        (fn ((req Std.Http.Request)) (returns (at (global) Std.Http.Reply))
          (json_reply 200
            "{\"issuer\":\"http://127.0.0.1:4110\",\"token_endpoint\":\"http://127.0.0.1:4110/token\",\"grant_types_supported\":[\"client_credentials\"]}")))
      (#expect (Std.Option.is_some (run_acquire_error log_def route_def creds issuer resource [] true 5000)))
      (#expect (== (Std.Array.len (.items log_def)) 1))

      ; Invalid PEM fails without posting to /token or leaking PEM contents.
      (let log_bad_pem (Log))
      (let bad_pem "secret-invalid-pem-material")
      (#expect (OAuthGrantsTests.has_safe_error
        (run_acquire_error log_bad_pem route (OAuthGrants.Credentials.PrivateKey "cid" bad_pem) issuer resource [] true 5000)
        bad_pem))
      (#expect (== (Std.Array.len (.items log_bad_pem)) 1)))))
