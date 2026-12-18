(mount Std)
(mount McpSdk)
(open McpSdk)
(open McpSdk.OAuthProofTests)

(add
  (module ProofTests
    (fn seed_bytes ((offset Int) (count Int)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (Std.Bytes.Buf.new (~capacity count)))
        (let (mut i) 0)
        (while (< i count)
          (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int (+ offset i)))
          (set i (+ i 1)))
        (Std.Bytes.Buf.take buf)))

    (fn fixed_instant ((unix_secs Int)) (returns (at (global) Std.Time.Instant)) (effects) (errors)
      (match (Std.Time.Instant.from_unix_seconds unix_secs)
        (inst inst)
        ((error _) (Std.Time.Instant.epoch))))

    (fn decode_jws_json ((segment String)) (returns (at (global) (Std.Option Std.Wire.Value))) (effects) (errors)
      (match (Std.Wire.Base64.decode_url segment)
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some raw)
          (match (Std.Json.parse_bytes raw)
            ((error _) Std.Option.None)
            (val (Std.Option.Some val))))))

    (fn p256_cert_der ((x Std.Bytes) (y Std.Bytes)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let sig_alg (der_tlv 48 (der_tlv 6 x"2a8648ce3d040302")))
        (let validity_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push validity_buf (der_tlv 23 (Std.String.to_bytes "240101000000Z")))
        (Std.Bytes.Buf.push validity_buf (der_tlv 23 (Std.String.to_bytes "350101000000Z")))
        (let validity (der_tlv 48 (Std.Bytes.Buf.take validity_buf)))
        (let spki_alg_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push spki_alg_buf (der_tlv 6 x"2a8648ce3d0201"))
        (Std.Bytes.Buf.push spki_alg_buf (der_tlv 6 x"2a8648ce3d030107"))
        (let spki_alg (der_tlv 48 (Std.Bytes.Buf.take spki_alg_buf)))
        (let spki_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push spki_buf spki_alg)
        (Std.Bytes.Buf.push spki_buf (der_tlv 3 (uncompressed_pub_bits x y)))
        (let spki (der_tlv 48 (Std.Bytes.Buf.take spki_buf)))
        (let empty_seq (der_tlv 48 (Std.Bytes.empty)))
        (let tbs_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push tbs_buf (der_tlv 2 x"01"))
        (Std.Bytes.Buf.push tbs_buf sig_alg)
        (Std.Bytes.Buf.push tbs_buf empty_seq)
        (Std.Bytes.Buf.push tbs_buf validity)
        (Std.Bytes.Buf.push tbs_buf empty_seq)
        (Std.Bytes.Buf.push tbs_buf spki)
        (let tbs (der_tlv 48 (Std.Bytes.Buf.take tbs_buf)))
        (let cert_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push cert_buf tbs)
        (Std.Bytes.Buf.push cert_buf sig_alg)
        (Std.Bytes.Buf.push cert_buf (der_tlv 3 x"0000"))
        (der_tlv 48 (Std.Bytes.Buf.take cert_buf))))

    (fn rfc7515_cert_der () (returns (at (global) Std.Bytes)) (effects) (errors)
      (p256_cert_der rfc7515_x rfc7515_y))

    (fn der_uint_be ((raw Std.Bytes) (offset Int) (len Int)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let end (+ offset len))
        (let (mut start) offset)
        (while (&& (< (+ start 1) end) (== (Std.Byte.to_int (Std.Bytes.at raw start)) 0))
          (set start (+ start 1)))
        (let body (Std.Bytes.Buf.new (~capacity (+ (- end start) 1))))
        (if (>= (Std.Byte.to_int (Std.Bytes.at raw start)) 128)
          (Std.Bytes.Buf.push_byte body (Std.Byte.from_int 0)))
        (let (mut i) start)
        (while (< i end)
          (Std.Bytes.Buf.push_byte body (Std.Bytes.at raw i))
          (set i (+ i 1)))
        (der_tlv 2 (Std.Bytes.Buf.take body))))

    (fn jose_es256_to_der_sig ((sig64 Std.Bytes)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let seq_body (Std.Bytes.Buf.new (~capacity 72)))
        (Std.Bytes.Buf.push seq_body (der_uint_be sig64 0 32))
        (Std.Bytes.Buf.push seq_body (der_uint_be sig64 32 32))
        (der_tlv 48 (Std.Bytes.Buf.take seq_body))))

    (fn flip_byte ((data Std.Bytes) (index Int)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let len (Std.Bytes.len data))
        (let buf (Std.Bytes.Buf.new (~capacity len)))
        (let (mut i) 0)
        (while (< i len)
          (let b (Std.Byte.to_int (Std.Bytes.at data i)))
          (if (== i index)
            (do
              (let flipped (if (== (Std.Int.remainder b 2) 0) (+ b 1) (- b 1)))
              (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int flipped)))
            (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int b)))
          (set i (+ i 1)))
        (Std.Bytes.Buf.take buf)))

    (fn verify_jws_es256 ((cert_der Std.Bytes) (jws String)) (returns Bool) (effects) (errors)
      (do
        (let parts (Std.String.split jws (~on ".")))
        (if (!= (Std.Array.len parts) 3)
          false
          (do
            (let sig_b64 (Std.Array.at parts 2))
            (if (!= (Std.String.byte_len sig_b64) 86)
              false
              (match (Std.Wire.Base64.decode_url sig_b64)
                (Std.Option.None false)
                ((Std.Option.Some sig64)
                  (if (!= (Std.Bytes.len sig64) 64)
                    false
                    (do
                      (let signing_input
                        (Std.String.to_bytes (interpolate (hole (Std.Array.at parts 0)) "." (hole (Std.Array.at parts 1)))))
                      (let der_sig (jose_es256_to_der_sig sig64))
                      (Std.X509.verify_tls13_signature
                        cert_der
                        Std.X509.SignatureScheme.EcdsaSecp256r1Sha256
                        signing_input
                        der_sig))))))))))

    (fn verify_jws_es256_tamper_rejected ((cert_der Std.Bytes) (jws String)) (returns Bool) (effects) (errors)
      (do
        (let parts (Std.String.split jws (~on ".")))
        (if (!= (Std.Array.len parts) 3)
          false
          (match (Std.Wire.Base64.decode_url (Std.Array.at parts 2))
            (Std.Option.None false)
            ((Std.Option.Some sig64)
              (if (!= (Std.Bytes.len sig64) 64)
                false
                (do
                  (let signing_input
                    (Std.String.to_bytes (interpolate (hole (Std.Array.at parts 0)) "." (hole (Std.Array.at parts 1)))))
                  (let der_sig (jose_es256_to_der_sig sig64))
                  (let bad_input (flip_byte signing_input 0))
                  (let bad_der_sig (jose_es256_to_der_sig (flip_byte sig64 63)))
                  (&&
                    (Std.Bool.not
                      (Std.X509.verify_tls13_signature
                        cert_der
                        Std.X509.SignatureScheme.EcdsaSecp256r1Sha256
                        bad_input
                        der_sig))
                    (Std.Bool.not
                      (Std.X509.verify_tls13_signature
                        cert_der
                        Std.X509.SignatureScheme.EcdsaSecp256r1Sha256
                        signing_input
                        bad_der_sig))))))))))

    (fn assertion_error ((pem String) (cid String) (aud String))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (provide (((Std.Crypto.Random.Fixed (seed_bytes 10 64)) Std.Crypto.Random.Service)
          ((Std.Time.Clock.Fixed (fixed_instant 1700000000)) Std.Time.Clock.Service))
        (match (OAuthProof.assertion pem cid aud)
          ((error (:mcp.auth msg)) (Std.Option.Some msg))
          (_ Std.Option.None))))

    (fn dpop_error ((k OAuthProof.Key) (url String) (acc (Std.Option String)) (nonce (Std.Option String)))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (provide (((Std.Crypto.Random.Fixed (seed_bytes 20 64)) Std.Crypto.Random.Service)
          ((Std.Time.Clock.Fixed (fixed_instant 1700000000)) Std.Time.Clock.Service))
        (match (OAuthProof.dpop k url acc nonce)
          ((error (:mcp.auth msg)) (Std.Option.Some msg))
          (_ Std.Option.None))))

    (test "assertion produces valid RFC 7523 / SEP-1046 ES256 client_assertion JWS with unique jti and validates inputs"
      (let pem (rfc7515_pem))
      (let cert (rfc7515_cert_der))
      (provide (((Std.Crypto.Random.Fixed (seed_bytes 1 64)) Std.Crypto.Random.Service)
          ((Std.Time.Clock.Fixed (fixed_instant 1700000100)) Std.Time.Clock.Service))
        (let jws1 (OAuthProof.assertion pem "conformance-test-client" "https://auth.example.com"))
        (let jws2 (OAuthProof.assertion pem "conformance-test-client" "https://auth.example.com/token"))
        (let parts1 (Std.String.split jws1 (~on ".")))
        (let parts2 (Std.String.split jws2 (~on ".")))
        (#expect (== (Std.Array.len parts1) 3))
        (#expect (== (Std.Array.len parts2) 3))
        (match (decode_jws_json (Std.Array.at parts1 0))
          ((Std.Option.Some (Std.Wire.Value.Object hdr))
            (do
              (#expect (== (Std.Map.get hdr "alg") (Std.Option.Some (Std.Wire.Value.String "ES256"))))
              (#expect (== (Std.Map.get hdr "typ") (Std.Option.Some (Std.Wire.Value.String "JWT"))))
              (#expect (Std.Option.is_none (Std.Map.get hdr "jwk")))))
          (_ (#expect false)))
        (let jti1
          (match (decode_jws_json (Std.Array.at parts1 1))
            ((Std.Option.Some (Std.Wire.Value.Object claims))
              (do
                (#expect (== (Std.Map.get claims "iss") (Std.Option.Some (Std.Wire.Value.String "conformance-test-client"))))
                (#expect (== (Std.Map.get claims "sub") (Std.Option.Some (Std.Wire.Value.String "conformance-test-client"))))
                (#expect (== (Std.Map.get claims "aud") (Std.Option.Some (Std.Wire.Value.String "https://auth.example.com"))))
                (#expect (== (Std.Map.get claims "iat") (Std.Option.Some (Std.Wire.Value.Number "1700000100"))))
                (#expect (== (Std.Map.get claims "exp") (Std.Option.Some (Std.Wire.Value.Number "1700000400"))))
                (match (Std.Map.get claims "jti")
                  ((Std.Option.Some (Std.Wire.Value.String j)) (Std.Clone.clone j))
                  (_ (do (#expect false) "")))))
            (_ (do (#expect false) ""))))
        (let jti2
          (match (decode_jws_json (Std.Array.at parts2 1))
            ((Std.Option.Some (Std.Wire.Value.Object claims))
              (do
                (#expect (== (Std.Map.get claims "aud") (Std.Option.Some (Std.Wire.Value.String "https://auth.example.com/token"))))
                (match (Std.Map.get claims "jti")
                  ((Std.Option.Some (Std.Wire.Value.String j)) (Std.Clone.clone j))
                  (_ (do (#expect false) "")))))
            (_ (do (#expect false) ""))))
        (#expect (Std.Bool.not (Std.String.is_empty jti1)))
        (#expect (Std.Bool.not (Std.String.is_empty jti2)))
        (#expect (!= jti1 jti2))
        ; Signature must be raw 64-byte JOSE ES256 (86 base64url chars, no padding) and verify cryptographically.
        (let sig1_b64 (Std.Array.at parts1 2))
        (#expect (== (Std.String.byte_len sig1_b64) 86))
        (match (Std.Wire.Base64.decode_url sig1_b64)
          ((Std.Option.Some sig_bytes) (#expect (== (Std.Bytes.len sig_bytes) 64)))
          (Std.Option.None (#expect false)))
        (#expect (verify_jws_es256 cert jws1))
        (#expect (verify_jws_es256_tamper_rejected cert jws1))
        (#expect (verify_jws_es256 cert jws2))
        (#expect (verify_jws_es256_tamper_rejected cert jws2))

        ; PKCS#8 P-256 without optional SEC1 [1] publicKey still works for assertion and produces valid ES256 signature.
        (let no_pub_pem
          (wrap_pem
            "PRIVATE KEY"
            (build_pkcs8_der 0 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 rfc7515_d false x"2a8648ce3d030107" Std.Option.None)
            "\n"))
        (let jws_nopub (OAuthProof.assertion no_pub_pem "cid-2" "http://localhost:8080"))
        (#expect (== (Std.Array.len (Std.String.split jws_nopub (~on "."))) 3))
        (#expect (verify_jws_es256 cert jws_nopub))
        (#expect (verify_jws_es256_tamper_rejected cert jws_nopub)))

      ; Validation failures.
      (#expect (Std.Option.is_some (assertion_error pem "" "https://auth.example.com")))
      (#expect (Std.Option.is_some (assertion_error pem "   " "https://auth.example.com")))
      (#expect (Std.Option.is_some (assertion_error pem "cid\n" "https://auth.example.com")))
      (#expect (Std.Option.is_some (assertion_error pem "cid" "")))
      (#expect (Std.Option.is_some (assertion_error pem "cid" "/token")))
      (#expect (Std.Option.is_some (assertion_error pem "cid" "ftp://auth.example.com/token")))
      (#expect (Std.Option.is_some (assertion_error pem "cid" "https://auth.example.com/token#frag")))
      (#expect (Std.Option.is_some (assertion_error pem "cid" "https://user:pass@auth.example.com/token")))
      (#expect (Std.Option.is_some (assertion_error "bad-pem" "cid" "https://auth.example.com"))))

    (test "dpop produces RFC 9449 POST proof with public-only jwk, stripped htu, optional ath/nonce, and unique jti"
      (let k (OAuthProof.key (rfc7515_pem)))
      (let cert (rfc7515_cert_der))
      (provide (((Std.Crypto.Random.Fixed (seed_bytes 50 64)) Std.Crypto.Random.Service)
          ((Std.Time.Clock.Fixed (fixed_instant 1700000200)) Std.Time.Clock.Service))
        ; Without ath or nonce; URL has default port, query, and fragment that must be normalized/stripped.
        (let proof1
          (OAuthProof.dpop
            k
            "https://as.example.com:443/token?foo=bar&x=1#section"
            Std.Option.None
            Std.Option.None))
        (let parts1 (Std.String.split proof1 (~on ".")))
        (#expect (== (Std.Array.len parts1) 3))
        (match (decode_jws_json (Std.Array.at parts1 0))
          ((Std.Option.Some (Std.Wire.Value.Object hdr))
            (do
              (#expect (== (Std.Map.get hdr "typ") (Std.Option.Some (Std.Wire.Value.String "dpop+jwt"))))
              (#expect (== (Std.Map.get hdr "alg") (Std.Option.Some (Std.Wire.Value.String "ES256"))))
              (match (Std.Map.get hdr "jwk")
                ((Std.Option.Some (Std.Wire.Value.Object jwk))
                  (do
                    (#expect (== (Std.Map.get jwk "kty") (Std.Option.Some (Std.Wire.Value.String "EC"))))
                    (#expect (== (Std.Map.get jwk "crv") (Std.Option.Some (Std.Wire.Value.String "P-256"))))
                    (#expect (== (Std.Map.get jwk "x") (Std.Option.Some (Std.Wire.Value.String rfc7515_x_b64))))
                    (#expect (== (Std.Map.get jwk "y") (Std.Option.Some (Std.Wire.Value.String rfc7515_y_b64))))
                    (#expect (Std.Option.is_none (Std.Map.get jwk "d")))))
                (_ (#expect false)))))
          (_ (#expect false)))
        (let jti1
          (match (decode_jws_json (Std.Array.at parts1 1))
            ((Std.Option.Some (Std.Wire.Value.Object claims))
              (do
                (#expect (== (Std.Map.get claims "htm") (Std.Option.Some (Std.Wire.Value.String "POST"))))
                (#expect (== (Std.Map.get claims "htu") (Std.Option.Some (Std.Wire.Value.String "https://as.example.com/token"))))
                (#expect (== (Std.Map.get claims "iat") (Std.Option.Some (Std.Wire.Value.Number "1700000200"))))
                ; Optional claims MUST be omitted (not null) when None.
                (#expect (Std.Option.is_none (Std.Map.get claims "ath")))
                (#expect (Std.Option.is_none (Std.Map.get claims "nonce")))
                (match (Std.Map.get claims "jti")
                  ((Std.Option.Some (Std.Wire.Value.String j)) (Std.Clone.clone j))
                  (_ (do (#expect false) "")))))
            (_ (do (#expect false) ""))))
        (#expect (verify_jws_es256 cert proof1))
        (#expect (verify_jws_es256_tamper_rejected cert proof1))

        ; With access token (ath) and nonce on loopback resource endpoint.
        (let token "eyJhbGciOiJFUzI1NiJ9.payload.sig")
        (let expected_ath (Std.Wire.Base64.encode_url (Std.Crypto.Hash.sha256 (Std.String.to_bytes token))))
        (let proof2
          (OAuthProof.dpop
            k
            "http://localhost:8080/mcp?debug=1#top"
            (Std.Option.Some token)
            (Std.Option.Some "conformance-as-dpop-nonce")))
        (let parts2 (Std.String.split proof2 (~on ".")))
        (#expect (== (Std.Array.len parts2) 3))
        (let jti2
          (match (decode_jws_json (Std.Array.at parts2 1))
            ((Std.Option.Some (Std.Wire.Value.Object claims))
              (do
                (#expect (== (Std.Map.get claims "htm") (Std.Option.Some (Std.Wire.Value.String "POST"))))
                (#expect (== (Std.Map.get claims "htu") (Std.Option.Some (Std.Wire.Value.String "http://localhost:8080/mcp"))))
                (#expect (== (Std.Map.get claims "iat") (Std.Option.Some (Std.Wire.Value.Number "1700000200"))))
                (#expect (== (Std.Map.get claims "ath") (Std.Option.Some (Std.Wire.Value.String expected_ath))))
                (#expect (== (Std.Map.get claims "nonce") (Std.Option.Some (Std.Wire.Value.String "conformance-as-dpop-nonce"))))
                (match (Std.Map.get claims "jti")
                  ((Std.Option.Some (Std.Wire.Value.String j)) (Std.Clone.clone j))
                  (_ (do (#expect false) "")))))
            (_ (do (#expect false) ""))))
        (#expect (Std.Bool.not (Std.String.is_empty jti1)))
        (#expect (Std.Bool.not (Std.String.is_empty jti2)))
        (#expect (!= jti1 jti2))
        (#expect (== (Std.String.byte_len (Std.Array.at parts2 2)) 86))
        (#expect (verify_jws_es256 cert proof2))
        (#expect (verify_jws_es256_tamper_rejected cert proof2))

        ; Root URL with query and fragment strips both and yields canonical "/" path.
        (let proof3
          (OAuthProof.dpop k "https://as.example.com?q=1#frag" Std.Option.None Std.Option.None))
        (let parts3 (Std.String.split proof3 (~on ".")))
        (#expect (== (Std.Array.len parts3) 3))
        (let jti3
          (match (decode_jws_json (Std.Array.at parts3 1))
            ((Std.Option.Some (Std.Wire.Value.Object claims))
              (do
                (#expect (== (Std.Map.get claims "htm") (Std.Option.Some (Std.Wire.Value.String "POST"))))
                (#expect (== (Std.Map.get claims "htu") (Std.Option.Some (Std.Wire.Value.String "https://as.example.com/"))))
                (#expect (== (Std.Map.get claims "iat") (Std.Option.Some (Std.Wire.Value.Number "1700000200"))))
                (#expect (Std.Option.is_none (Std.Map.get claims "ath")))
                (#expect (Std.Option.is_none (Std.Map.get claims "nonce")))
                (match (Std.Map.get claims "jti")
                  ((Std.Option.Some (Std.Wire.Value.String j)) (Std.Clone.clone j))
                  (_ (do (#expect false) "")))))
            (_ (do (#expect false) ""))))
        (#expect (Std.Bool.not (Std.String.is_empty jti3)))
        (#expect (!= jti3 jti1))
        (#expect (!= jti3 jti2))
        (#expect (verify_jws_es256 cert proof3))
        (#expect (verify_jws_es256_tamper_rejected cert proof3)))

      ; Validation failures.
      (#expect (Std.Option.is_some (dpop_error k "" Std.Option.None Std.Option.None)))
      (#expect (Std.Option.is_some (dpop_error k "/mcp" Std.Option.None Std.Option.None)))
      (#expect (Std.Option.is_some (dpop_error k "ftp://example.com/mcp" Std.Option.None Std.Option.None)))
      (#expect (Std.Option.is_some (dpop_error k "https://u:p@example.com/mcp" Std.Option.None Std.Option.None)))
      (#expect (Std.Option.is_some (dpop_error k "https://example.com/mcp" (Std.Option.Some "") Std.Option.None)))
      (#expect (Std.Option.is_some (dpop_error k "https://example.com/mcp" (Std.Option.Some "bad token") Std.Option.None)))
      (#expect (Std.Option.is_some (dpop_error k "https://example.com/mcp" Std.Option.None (Std.Option.Some ""))))
      (#expect (Std.Option.is_some (dpop_error k "https://example.com/mcp" Std.Option.None (Std.Option.Some "bad\nnonce"))))
      (let forged (OAuthProof.Key .der (Std.Bytes.empty) .jwk (.jwk k) .x (.x k) .y (.y k)))
      (#expect (Std.Option.is_some (dpop_error forged "https://example.com/mcp" Std.Option.None Std.Option.None))))))
