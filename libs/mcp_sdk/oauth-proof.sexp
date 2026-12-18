(mount Std)

(add
  (module OAuthProof
    (doc "Native ES256 (P-256) OAuth cryptographic proofs: RFC 7523 / SEP-1046 private_key_jwt client assertions and RFC 9449 DPoP proofs.")

    (type Key
      (doc "Validated PKCS#8 P-256 private key DER paired with its public-only EC JWK.")
      (record
        (.der Std.Bytes)
        (.jwk Std.Wire.Value)
        (.x String)
        (.y String)))

    (module (behavior derived (Std.Clone Key)))

    (type Tlv
      (record
        (.tag Int)
        (.body_start Int)
        (.body_len Int)
        (.next Int)))

    (type ParsedKey
      (record
        (.der Std.Bytes)
        (.x (Std.Option String))
        (.y (Std.Option String))))

    (type PublicJwk
      (record
        (.crv String)
        (.kty String)
        (.x String)
        (.y String)))

    (type AssertionHeader
      (record
        (.alg String)
        (.typ String)))

    (type AssertionClaims
      (record
        (.iss String)
        (.sub String)
        (.aud String)
        (.jti String)
        (.iat Int)
        (.exp Int)))

    (type DpopHeader
      (record
        (.typ String)
        (.alg String)
        (.jwk PublicJwk)))

    (type DpopClaims
      (meta (Std.Wire.none Std.Wire.NonePolicy.Omit))
      (record
        (.jti String)
        (.htm String)
        (.htu String)
        (.iat Int)
        (.ath (Std.Option String) (= Std.Option.None))
        (.nonce (Std.Option String) (= Std.Option.None))))

    ; OID 1.2.840.10045.2.1 (id-ecPublicKey)
    (let oid_ec_public_key x"2a8648ce3d0201")
    ; OID 1.2.840.10045.3.1.7 (prime256v1 / secp256r1 / P-256)
    (let oid_p256 x"2a8648ce3d030107")
    ; P-256 group order n
    (let p256_n x"ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
    ; P-256 field prime p
    (let p256_p x"ffffffff00000001000000000000000000000000ffffffffffffffffffffffff")
    ; RFC 7523 short-lived client assertion lifetime (seconds)
    (let assertion_ttl_seconds 300)

    (fn is_ascii_ws ((b Int)) (returns Bool) (effects) (errors)
      (|| (== b 32) (|| (== b 9) (|| (== b 10) (== b 13)))))

    (fn valid_vschar_nonempty ((value String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len value))
        (if (== len 0)
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (let (mut has_non_space) false)
            (while (&& ok (< i len))
              (let b (Std.Byte.to_int (Std.String.byte_at value i)))
              (if (|| (< b 32) (> b 126))
                (set ok false)
                (if (> b 32) (set has_non_space true)))
              (set i (+ i 1)))
            (&& ok has_non_space)))))

    (fn valid_vchar_nonempty ((value String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len value))
        (if (== len 0)
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (while (&& ok (< i len))
              (let b (Std.Byte.to_int (Std.String.byte_at value i)))
              (if (|| (< b 33) (> b 126))
                (set ok false))
              (set i (+ i 1)))
            ok))))

    (fn slice_bytes ((data Std.Bytes) (start Int) (len Int))
      (returns (at (global) Std.Bytes)) (effects) (errors)
      (Std.Clone.clone
        (Std.Bytes.Slice.take
          (Std.Bytes.Slice.drop (Std.Bytes.slice data) (~count start))
          (~count len))))

    (fn bytes_equal_range ((data Std.Bytes) (start Int) (len Int) (expected Std.Bytes))
      (returns Bool) (effects) (errors)
      (if (!= len (Std.Bytes.len expected))
        false
        (do
          (let (mut i) 0)
          (let (mut eq) true)
          (while (&& eq (< i len))
            (if (!= (Std.Byte.to_int (Std.Bytes.at data (+ start i)))
                    (Std.Byte.to_int (Std.Bytes.at expected i)))
              (set eq false))
            (set i (+ i 1)))
          eq)))

    (fn bytes_all_zero ((data Std.Bytes) (start Int) (len Int))
      (returns Bool) (effects) (errors)
      (do
        (let (mut i) 0)
        (let (mut zero) true)
        (while (&& zero (< i len))
          (if (!= (Std.Byte.to_int (Std.Bytes.at data (+ start i))) 0)
            (set zero false))
          (set i (+ i 1)))
        zero))

    (fn bytes_less_be32 ((data Std.Bytes) (start Int) (bound Std.Bytes))
      (returns Bool) (effects) (errors)
      (do
        (let (mut i) 0)
        (let (mut decided) false)
        (let (mut less) false)
        (while (&& (Std.Bool.not decided) (< i 32))
          (let a (Std.Byte.to_int (Std.Bytes.at data (+ start i))))
          (let b (Std.Byte.to_int (Std.Bytes.at bound i)))
          (if (< a b)
            (do (set less true) (set decided true))
            (if (> a b) (set decided true)))
          (set i (+ i 1)))
        less))

    (fn decode_pkcs8_pem ((pem String))
      (returns (at (global) Std.Bytes)) (effects) (errors (:mcp.auth String))
      (do
        (let raw (Std.String.to_bytes pem))
        (let total (Std.Bytes.len raw))
        (let (mut start) 0)
        (while (&& (< start total) (is_ascii_ws (Std.Byte.to_int (Std.Bytes.at raw start))))
          (set start (+ start 1)))
        (let (mut end) total)
        (while (&& (> end start) (is_ascii_ws (Std.Byte.to_int (Std.Bytes.at raw (- end 1)))))
          (set end (- end 1)))
        (let begin_marker b"-----BEGIN PRIVATE KEY-----")
        (let end_marker b"-----END PRIVATE KEY-----")
        (let begin_len (Std.Bytes.len begin_marker))
        (let end_len (Std.Bytes.len end_marker))
        (let trimmed_len (- end start))
        (if (< trimmed_len (+ (+ begin_len end_len) 2))
          (error (:mcp.auth "Invalid PKCS#8 private key PEM")))
        (if (|| (Std.Bool.not (bytes_equal_range raw start begin_len begin_marker))
                (Std.Bool.not (bytes_equal_range raw (- end end_len) end_len end_marker)))
          (error (:mcp.auth "Expected a single PKCS#8 PRIVATE KEY PEM block")))
        (let body_start (+ start begin_len))
        (let body_end (- end end_len))
        ; Require boundary whitespace directly after BEGIN and before END to reject malformed labels.
        (if (|| (Std.Bool.not (is_ascii_ws (Std.Byte.to_int (Std.Bytes.at raw body_start))))
                (Std.Bool.not (is_ascii_ws (Std.Byte.to_int (Std.Bytes.at raw (- body_end 1))))))
          (error (:mcp.auth "Invalid PKCS#8 PEM boundary")))
        (let b64_buf (Std.String.Buf.new (~capacity (- body_end body_start))))
        (let (mut i) body_start)
        (while (< i body_end)
          (let c (Std.Byte.to_int (Std.Bytes.at raw i)))
          (if (is_ascii_ws c)
            ()
            (if (&& (>= c 33) (<= c 126))
              (Std.String.Buf.push_char b64_buf (Std.Char.from_code c))
              (error (:mcp.auth "Invalid character in PKCS#8 PEM body"))))
          (set i (+ i 1)))
        (let b64_text (Std.String.Buf.take b64_buf))
        (if (Std.String.is_empty b64_text)
          (error (:mcp.auth "Empty PKCS#8 private key PEM")))
        (match (Std.Wire.Base64.decode b64_text)
          ((Std.Option.Some der)
            (if (== (Std.Bytes.len der) 0)
              (error (:mcp.auth "Empty PKCS#8 private key DER"))
              der))
          (Std.Option.None
            (error (:mcp.auth "Invalid base64 encoding in PKCS#8 private key PEM"))))))

    (fn read_der_tlv ((data Std.Bytes) (offset Int) (limit Int))
      (returns (at (global) Tlv)) (effects) (errors (:mcp.auth String))
      (do
        (if (|| (< offset 0) (> (+ offset 2) limit))
          (error (:mcp.auth "Malformed ASN.1 DER structure")))
        (let tag (Std.Byte.to_int (Std.Bytes.at data offset)))
        (let first (Std.Byte.to_int (Std.Bytes.at data (+ offset 1))))
        (if (< first 128)
          (do
            (let body_start (+ offset 2))
            (let next (+ body_start first))
            (if (> next limit)
              (error (:mcp.auth "Truncated ASN.1 DER element")))
            (Tlv .tag tag .body_start body_start .body_len first .next next))
          (do
            (let count (- first 128))
            (if (|| (== count 0) (> count 4))
              (error (:mcp.auth "Unsupported ASN.1 DER length encoding")))
            (let len_start (+ offset 2))
            (let body_start (+ len_start count))
            (if (> body_start limit)
              (error (:mcp.auth "Truncated ASN.1 DER length")))
            ; Enforce canonical DER minimal length encoding.
            (if (== (Std.Byte.to_int (Std.Bytes.at data len_start)) 0)
              (error (:mcp.auth "Non-canonical ASN.1 DER length")))
            (let (mut len) 0)
            (let (mut i) 0)
            (while (< i count)
              (set len (+ (* len 256) (Std.Byte.to_int (Std.Bytes.at data (+ len_start i)))))
              (set i (+ i 1)))
            (if (< len 128)
              (error (:mcp.auth "Non-canonical ASN.1 DER long-form length")))
            (let next (+ body_start len))
            (if (> next limit)
              (error (:mcp.auth "Truncated ASN.1 DER element")))
            (Tlv .tag tag .body_start body_start .body_len len .next next)))))

    (fn parse_pkcs8_p256 ((pem String) (require_public Bool))
      (returns (at (global) ParsedKey)) (effects) (errors (:mcp.auth String))
      (do
        (let der (decode_pkcs8_pem pem))
        (let total (Std.Bytes.len der))
        (let outer (read_der_tlv der 0 total))
        (if (|| (!= (.tag outer) 48) (!= (.next outer) total))
          (error (:mcp.auth "Invalid PKCS#8 PrivateKeyInfo container")))
        ; PKCS#8 v1 version = 0 (required by Std.X509.sign_tls13)
        (let ver (read_der_tlv der (.body_start outer) (.next outer)))
        (if (|| (!= (.tag ver) 2)
                (|| (!= (.body_len ver) 1)
                    (!= (Std.Byte.to_int (Std.Bytes.at der (.body_start ver))) 0)))
          (error (:mcp.auth "Unsupported PKCS#8 private key version")))
        ; AlgorithmIdentifier: SEQUENCE { OID id-ecPublicKey, OID prime256v1 }
        (let alg (read_der_tlv der (.next ver) (.next outer)))
        (if (!= (.tag alg) 48)
          (error (:mcp.auth "Invalid PKCS#8 AlgorithmIdentifier")))
        (let key_oid (read_der_tlv der (.body_start alg) (.next alg)))
        (if (!= (.tag key_oid) 6)
          (error (:mcp.auth "Invalid PKCS#8 algorithm OID")))
        (if (Std.Bool.not (bytes_equal_range der (.body_start key_oid) (.body_len key_oid) oid_ec_public_key))
          (error (:mcp.auth "PKCS#8 private key must be an EC key")))
        (let curve_oid (read_der_tlv der (.next key_oid) (.next alg)))
        (if (|| (!= (.tag curve_oid) 6) (!= (.next curve_oid) (.next alg)))
          (error (:mcp.auth "Invalid PKCS#8 EC curve parameters")))
        (if (Std.Bool.not (bytes_equal_range der (.body_start curve_oid) (.body_len curve_oid) oid_p256))
          (error (:mcp.auth "PKCS#8 EC private key must use P-256 (prime256v1)")))
        ; privateKey OCTET STRING
        (let priv_oct (read_der_tlv der (.next alg) (.next outer)))
        (if (!= (.tag priv_oct) 4)
          (error (:mcp.auth "Invalid PKCS#8 privateKey OCTET STRING")))
        ; Allow optional PKCS#8 v1 attributes [0] only; fail closed on unexpected trailing fields.
        (if (< (.next priv_oct) (.next outer))
          (do
            (let attrs (read_der_tlv der (.next priv_oct) (.next outer)))
            (if (|| (!= (.tag attrs) 160) (!= (.next attrs) (.next outer)))
              (error (:mcp.auth "Unexpected trailing data in PKCS#8 PrivateKeyInfo")))))
        ; SEC1 ECPrivateKey (RFC 5915)
        (let ec_seq (read_der_tlv der (.body_start priv_oct) (.next priv_oct)))
        (if (|| (!= (.tag ec_seq) 48) (!= (.next ec_seq) (.next priv_oct)))
          (error (:mcp.auth "Invalid SEC1 ECPrivateKey structure")))
        (let ec_ver (read_der_tlv der (.body_start ec_seq) (.next ec_seq)))
        (if (|| (!= (.tag ec_ver) 2)
                (|| (!= (.body_len ec_ver) 1)
                    (!= (Std.Byte.to_int (Std.Bytes.at der (.body_start ec_ver))) 1)))
          (error (:mcp.auth "Unsupported SEC1 ECPrivateKey version")))
        (let d_oct (read_der_tlv der (.next ec_ver) (.next ec_seq)))
        (if (|| (!= (.tag d_oct) 4) (!= (.body_len d_oct) 32))
          (error (:mcp.auth "Invalid P-256 private scalar length")))
        (if (|| (bytes_all_zero der (.body_start d_oct) 32)
                (Std.Bool.not (bytes_less_be32 der (.body_start d_oct) p256_n)))
          (error (:mcp.auth "P-256 private scalar out of range")))
        (let (mut cursor) (.next d_oct))
        ; Optional [0] EXPLICIT parameters (must match P-256 OID if present)
        (if (&& (< cursor (.next ec_seq))
                (== (Std.Byte.to_int (Std.Bytes.at der cursor)) 160))
          (do
            (let params_ctx (read_der_tlv der cursor (.next ec_seq)))
            (let params_oid (read_der_tlv der (.body_start params_ctx) (.next params_ctx)))
            (if (|| (!= (.tag params_oid) 6) (!= (.next params_oid) (.next params_ctx)))
              (error (:mcp.auth "Invalid SEC1 ECPrivateKey parameters")))
            (if (Std.Bool.not (bytes_equal_range der (.body_start params_oid) (.body_len params_oid) oid_p256))
              (error (:mcp.auth "SEC1 ECPrivateKey curve mismatch")))
            (set cursor (.next params_ctx))))
        ; [1] EXPLICIT publicKey (BIT STRING with 0 unused bits + uncompressed 0x04 || x(32) || y(32))
        (if (< cursor (.next ec_seq))
          (do
            (let pub_ctx (read_der_tlv der cursor (.next ec_seq)))
            (if (|| (!= (.tag pub_ctx) 161) (!= (.next pub_ctx) (.next ec_seq)))
              (error (:mcp.auth "Unexpected field in SEC1 ECPrivateKey")))
            (let pub_bits (read_der_tlv der (.body_start pub_ctx) (.next pub_ctx)))
            (if (|| (!= (.tag pub_bits) 3) (!= (.next pub_bits) (.next pub_ctx)))
              (error (:mcp.auth "Invalid SEC1 publicKey BIT STRING")))
            (if (!= (.body_len pub_bits) 66)
              (error (:mcp.auth "P-256 public key must be an uncompressed 65-byte SEC1 point")))
            (let unused (Std.Byte.to_int (Std.Bytes.at der (.body_start pub_bits))))
            (let form (Std.Byte.to_int (Std.Bytes.at der (+ (.body_start pub_bits) 1))))
            (if (|| (!= unused 0) (!= form 4))
              (error (:mcp.auth "P-256 public key must use uncompressed SEC1 point encoding (0x04)")))
            (let x_start (+ (.body_start pub_bits) 2))
            (let y_start (+ x_start 32))
            (if (|| (Std.Bool.not (bytes_less_be32 der x_start p256_p))
                    (Std.Bool.not (bytes_less_be32 der y_start p256_p)))
              (error (:mcp.auth "P-256 public key coordinate out of field range")))
            (if (&& (bytes_all_zero der x_start 32) (bytes_all_zero der y_start 32))
              (error (:mcp.auth "Invalid P-256 public key point")))
            (let x_b64 (Std.Wire.Base64.encode_url (slice_bytes der x_start 32)))
            (let y_b64 (Std.Wire.Base64.encode_url (slice_bytes der y_start 32)))
            (ParsedKey .der der .x (Std.Option.Some x_b64) .y (Std.Option.Some y_b64)))
          (if require_public
            (error (:mcp.auth "PKCS#8 P-256 private key is missing uncompressed public key"))
            (ParsedKey .der der .x Std.Option.None .y Std.Option.None)))))

    (fn make_public_jwk_value ((x_b64 String) (y_b64 String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "crv" (Std.Wire.Value.String "P-256"))
          (=> "kty" (Std.Wire.Value.String "EC"))
          (=> "x" (Std.Wire.Value.String (Std.Clone.clone x_b64)))
          (=> "y" (Std.Wire.Value.String (Std.Clone.clone y_b64))))))

    (fn valid_coord_b64 ((coord String)) (returns Bool) (effects) (errors)
      (if (!= (Std.String.byte_len coord) 43)
        false
        (match (Std.Wire.Base64.decode_url coord)
          ((Std.Option.Some raw)
            (&& (== (Std.Bytes.len raw) 32)
                (bytes_less_be32 raw 0 p256_p)))
          (Std.Option.None false))))

    (fn push_der_uint32_be ((out Std.Bytes.Buf) (der Std.Bytes) (tlv Tlv))
      (returns Unit) (effects) (errors (:mcp.auth String))
      (do
        (if (|| (!= (.tag tlv) 2) (<= (.body_len tlv) 0))
          (error (:mcp.auth "Invalid ECDSA DER signature integer")))
        (let first (Std.Byte.to_int (Std.Bytes.at der (.body_start tlv))))
        ; ASN.1 DER INTEGER must be non-negative (MSB clear).
        (if (>= first 128)
          (error (:mcp.auth "Negative integer in ECDSA DER signature")))
        (let (mut start) (.body_start tlv))
        (let (mut len) (.body_len tlv))
        (if (&& (> len 1) (== first 0))
          (do
            (let second (Std.Byte.to_int (Std.Bytes.at der (+ start 1))))
            ; Canonical DER forbids unnecessary leading 0x00 padding.
            (if (< second 128)
              (error (:mcp.auth "Non-canonical integer padding in ECDSA DER signature")))
            (set start (+ start 1))
            (set len (- len 1))))
        (if (|| (<= len 0) (> len 32))
          (error (:mcp.auth "ECDSA DER signature integer exceeds 32 bytes")))
        (if (bytes_all_zero der start len)
          (error (:mcp.auth "Zero integer in ECDSA DER signature")))
        (let pad (- 32 len))
        (let (mut i) 0)
        (while (< i pad)
          (Std.Bytes.Buf.push_byte out (Std.Byte.from_int 0))
          (set i (+ i 1)))
        (let (mut j) 0)
        (while (< j len)
          (Std.Bytes.Buf.push_byte out (Std.Bytes.at der (+ start j)))
          (set j (+ j 1)))))

    (fn der_sig_to_jose_es256 ((der_sig Std.Bytes))
      (returns (at (global) Std.Bytes)) (effects) (errors (:mcp.auth String))
      (do
        (let total (Std.Bytes.len der_sig))
        (let seq (read_der_tlv der_sig 0 total))
        (if (|| (!= (.tag seq) 48) (!= (.next seq) total))
          (error (:mcp.auth "Invalid ECDSA DER signature container")))
        (let r_tlv (read_der_tlv der_sig (.body_start seq) (.next seq)))
        (let s_tlv (read_der_tlv der_sig (.next r_tlv) (.next seq)))
        (if (!= (.next s_tlv) (.next seq))
          (error (:mcp.auth "Unexpected trailing bytes in ECDSA DER signature")))
        (let out (Std.Bytes.Buf.new (~capacity 64)))
        (push_der_uint32_be out der_sig r_tlv)
        (push_der_uint32_be out der_sig s_tlv)
        (Std.Bytes.Buf.take out)))

    (fn sign_jws_es256 ((der Std.Bytes) (header_bytes Std.Bytes) (payload_bytes Std.Bytes))
      (returns (at (global) String)) (effects) (errors (:mcp.auth String))
      (do
        (let b64_header (Std.Wire.Base64.encode_url header_bytes))
        (let b64_payload (Std.Wire.Base64.encode_url payload_bytes))
        (let signing_input (interpolate (hole b64_header) "." (hole b64_payload)))
        (let der_sig
          (match (Std.X509.sign_tls13
              der
              Std.X509.SignatureScheme.EcdsaSecp256r1Sha256
              (Std.String.to_bytes signing_input))
            (sig sig)
            ((error (:sign_failed _))
              (error (:mcp.auth "ES256 JWS signing failed")))))
        (let jose_sig (der_sig_to_jose_es256 der_sig))
        (let b64_sig (Std.Wire.Base64.encode_url jose_sig))
        (interpolate (hole signing_input) "." (hole b64_sig))))

    (fn fresh_jti ()
      (returns (at (global) String)) (effects Std.Crypto.Random.Service) (errors)
      (Std.Wire.Base64.encode_url (Std.Crypto.Random.Service.bytes 16)))

    (fn now_unix_seconds ()
      (returns Int) (effects Std.Time.Clock.Service) (errors (:mcp.auth String))
      (do
        (let now (Std.Time.Instant.unix_seconds (Std.Time.Clock.now)))
        (if (|| (< now 0) (> now (- 9223372036854775807 assertion_ttl_seconds)))
          (error (:mcp.auth "System clock returned out-of-range Unix timestamp")))
        now))

    (fn validate_audience ((audience String))
      (returns Unit) (effects) (errors (:mcp.auth String))
      (do
        (if (Std.Bool.not (valid_vchar_nonempty audience))
          (error (:mcp.auth "Invalid OAuth assertion audience")))
        (let web
          (match (Std.Url.Web.parse audience)
            (u u)
            ((error (:invalid_url _))
              (error (:mcp.auth "Invalid OAuth assertion audience URL")))))
        (if (Std.Option.is_some (Std.Url.Web.fragment web))
          (error (:mcp.auth "OAuth assertion audience must not contain a fragment")))))

    (fn normalize_dpop_htu ((url String))
      (returns (at (global) String)) (effects) (errors (:mcp.auth String))
      (match (Std.Url.Web.parse url)
        ((error (:invalid_url _))
          (error (:mcp.auth "Invalid HTTP URL for DPoP proof")))
        (web
          (++ (Std.Url.Web.origin web) (Std.Url.Web.path web)))))

    (fn key
      (doc "Parse and strictly validate a PKCS#8 P-256 private key PEM containing an uncompressed SEC1 public key.")
      ((pem String))
      (returns (at (global) Key))
      (effects)
      (errors (:mcp.auth String))
      (do
        (let parsed (parse_pkcs8_p256 pem true))
        (match (tuple (.x parsed) (.y parsed))
          ((tuple (Std.Option.Some x_b64) (Std.Option.Some y_b64))
            (do
              (let jwk (make_public_jwk_value x_b64 y_b64))
              (Key .der (.der parsed) .jwk jwk .x x_b64 .y y_b64)))
          (_ (error (:mcp.auth "PKCS#8 P-256 private key is missing uncompressed public key"))))))

    (fn assertion
      (doc "Build and sign an ES256 RFC 7523 / SEP-1046 private_key_jwt client_assertion for client_id and audience.")
      ((pem String) (client_id String) (audience String))
      (returns (at (global) String))
      (effects Std.Crypto.Random.Service Std.Time.Clock.Service)
      (errors (:mcp.auth String))
      (do
        (if (Std.Bool.not (valid_vschar_nonempty client_id))
          (error (:mcp.auth "Invalid OAuth client_id for client_assertion")))
        (validate_audience audience)
        (let parsed (parse_pkcs8_p256 pem false))
        (let iat (now_unix_seconds))
        (let exp (+ iat assertion_ttl_seconds))
        (let jti (fresh_jti))
        (let header (AssertionHeader .alg "ES256" .typ "JWT"))
        (let claims
          (AssertionClaims
            .iss (Std.Clone.clone client_id)
            .sub (Std.Clone.clone client_id)
            .aud (Std.Clone.clone audience)
            .jti jti
            .iat iat
            .exp exp))
        (let header_bytes
          (match (Std.Json.encode_bytes header)
            (bs bs)
            ((error (:wire.encode _))
              (error (:mcp.auth "Failed to encode client_assertion header")))))
        (let payload_bytes
          (match (Std.Json.encode_bytes claims)
            (bs bs)
            ((error (:wire.encode _))
              (error (:mcp.auth "Failed to encode client_assertion claims")))))
        (sign_jws_es256 (.der parsed) header_bytes payload_bytes)))

    (fn dpop
      (doc "Build and sign an ES256 RFC 9449 DPoP proof JWT for POST with public-only JWK, normalized htu, unique jti, and optional ath and nonce.")
      ((key Key) (url String) (access (Std.Option String)) (nonce (Std.Option String)))
      (returns (at (global) String))
      (effects Std.Crypto.Random.Service Std.Time.Clock.Service)
      (errors (:mcp.auth String))
      (do
        (if (|| (== (Std.Bytes.len (.der key)) 0)
                (|| (Std.Bool.not (valid_coord_b64 (.x key)))
                    (Std.Bool.not (valid_coord_b64 (.y key)))))
          (error (:mcp.auth "Invalid DPoP signing key")))
        (let htu (normalize_dpop_htu url))
        (let ath
          (match access
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some token)
              (if (Std.Bool.not (valid_vchar_nonempty token))
                (error (:mcp.auth "Invalid OAuth access token for DPoP ath"))
                (Std.Option.Some
                  (Std.Wire.Base64.encode_url
                    (Std.Crypto.Hash.sha256 (Std.String.to_bytes token))))))))
        (let nonce_claim
          (match nonce
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some value)
              (if (Std.Bool.not (valid_vschar_nonempty value))
                (error (:mcp.auth "Invalid DPoP nonce"))
                (Std.Option.Some (Std.Clone.clone value))))))
        (let iat (now_unix_seconds))
        (let jti (fresh_jti))
        (let header
          (DpopHeader
            .typ "dpop+jwt"
            .alg "ES256"
            .jwk (PublicJwk
              .crv "P-256"
              .kty "EC"
              .x (Std.Clone.clone (.x key))
              .y (Std.Clone.clone (.y key)))))
        (let claims
          (DpopClaims
            .jti jti
            .htm "POST"
            .htu htu
            .iat iat
            .ath ath
            .nonce nonce_claim))
        (let header_bytes
          (match (Std.Json.encode_bytes header)
            (bs bs)
            ((error (:wire.encode _))
              (error (:mcp.auth "Failed to encode DPoP header")))))
        (let payload_bytes
          (match (Std.Json.encode_bytes claims)
            (bs bs)
            ((error (:wire.encode _))
              (error (:mcp.auth "Failed to encode DPoP claims")))))
        (sign_jws_es256 (.der key) header_bytes payload_bytes)))))
