(mount Std)

(add
  (module OAuthProofTests
    ; Public RFC 7515 Appendix A.3.1 P-256 test vector (NOT a secret key).
    (let rfc7515_d x"8e9b109e719098bf980487df1f5d77e9cb29606ebed2263b5f57c213df84f4b2")
    (let rfc7515_x x"7fcdce2770f6c45d4183cbee6fdb4b7b580733357be9ef13bacf6e3c7bd15445")
    (let rfc7515_y x"c7f144cd1bbd9b7e872cdfedb9eeb9f4b3695d6ea90b24ad8a4623288588e5ad")
    (let rfc7515_x_b64 "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU")
    (let rfc7515_y_b64 "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0")

    (fn der_tlv ((tag Int) (body Std.Bytes)) (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let len (Std.Bytes.len body))
        (let out (Std.Bytes.Buf.new (~capacity (+ len 4))))
        (Std.Bytes.Buf.push_byte out (Std.Byte.from_int tag))
        (if (< len 128)
          (Std.Bytes.Buf.push_byte out (Std.Byte.from_int len))
          (if (< len 256)
            (do
              (Std.Bytes.Buf.push_byte out (Std.Byte.from_int 129))
              (Std.Bytes.Buf.push_byte out (Std.Byte.from_int len)))
            (do
              (Std.Bytes.Buf.push_byte out (Std.Byte.from_int 130))
              (Std.Bytes.Buf.push_byte out (Std.Byte.from_int (/ len 256)))
              (Std.Bytes.Buf.push_byte out (Std.Byte.from_int (Std.Int.remainder len 256))))))
        (Std.Bytes.Buf.push out body)
        (Std.Bytes.Buf.take out)))

    (fn wrap_pem ((label String) (der Std.Bytes) (eol String))
      (returns (at (global) String)) (effects) (errors)
      (do
        (let b64 (Std.Wire.Base64.encode der))
        (interpolate "-----BEGIN " (hole label) "-----" (hole eol)
          (hole b64) (hole eol)
          "-----END " (hole label) "-----" (hole eol))))

    (fn build_pkcs8_der
      ((pkcs8_ver Int) (alg_oid Std.Bytes) (curve_oid Std.Bytes) (sec1_ver Int)
        (d Std.Bytes) (include_params Bool) (params_oid Std.Bytes)
        (pub_opt (Std.Option Std.Bytes)))
      (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let ec_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push ec_buf (der_tlv 2 (Std.Bytes.from_array [(Std.Byte.from_int sec1_ver)])))
        (Std.Bytes.Buf.push ec_buf (der_tlv 4 d))
        (if include_params
          (Std.Bytes.Buf.push ec_buf (der_tlv 160 (der_tlv 6 params_oid))))
        (match pub_opt
          (Std.Option.None ())
          ((Std.Option.Some bit_body)
            (Std.Bytes.Buf.push ec_buf (der_tlv 161 (der_tlv 3 bit_body)))))
        (let ec_seq (der_tlv 48 (Std.Bytes.Buf.take ec_buf)))
        (let alg_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push alg_buf (der_tlv 6 alg_oid))
        (Std.Bytes.Buf.push alg_buf (der_tlv 6 curve_oid))
        (let alg_seq (der_tlv 48 (Std.Bytes.Buf.take alg_buf)))
        (let outer_buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push outer_buf (der_tlv 2 (Std.Bytes.from_array [(Std.Byte.from_int pkcs8_ver)])))
        (Std.Bytes.Buf.push outer_buf alg_seq)
        (Std.Bytes.Buf.push outer_buf (der_tlv 4 ec_seq))
        (der_tlv 48 (Std.Bytes.Buf.take outer_buf))))

    (fn uncompressed_pub_bits ((x Std.Bytes) (y Std.Bytes))
      (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (Std.Bytes.Buf.new (~capacity 66)))
        (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int 0))
        (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int 4))
        (Std.Bytes.Buf.push buf x)
        (Std.Bytes.Buf.push buf y)
        (Std.Bytes.Buf.take buf)))

    (fn rfc7515_pem () (returns (at (global) String)) (effects) (errors)
      (wrap_pem
        "PRIVATE KEY"
        (build_pkcs8_der
          0
          x"2a8648ce3d0201"
          x"2a8648ce3d030107"
          1
          rfc7515_d
          false
          x"2a8648ce3d030107"
          (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y)))
        "\n"))

    (fn key_error ((pem String)) (returns (at (global) (Std.Option String))) (effects) (errors)
      (match (OAuthProof.key pem)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn has_safe_error ((res (Std.Option String)) (forbidden String)) (returns Bool) (effects) (errors)
      (match res
        (Std.Option.None false)
        ((Std.Option.Some msg)
          (&& (Std.Bool.not (Std.String.is_empty msg))
              (Std.Bool.not (Std.String.contains msg (~needle forbidden)))))))

    (test "key parses PKCS#8 P-256 PEM (standard, OpenSSL [0] params, and CRLF) into DER and public-only JWK"
      (let pem (rfc7515_pem))
      (let parsed (OAuthProof.key pem))
      (#expect (== (.x parsed) rfc7515_x_b64))
      (#expect (== (.y parsed) rfc7515_y_b64))
      (#expect (> (Std.Bytes.len (.der parsed)) 100))
      (match (.jwk parsed)
        ((Std.Wire.Value.Object entries)
          (do
            (#expect (== (Std.Map.get entries "kty") (Std.Option.Some (Std.Wire.Value.String "EC"))))
            (#expect (== (Std.Map.get entries "crv") (Std.Option.Some (Std.Wire.Value.String "P-256"))))
            (#expect (== (Std.Map.get entries "x") (Std.Option.Some (Std.Wire.Value.String rfc7515_x_b64))))
            (#expect (== (Std.Map.get entries "y") (Std.Option.Some (Std.Wire.Value.String rfc7515_y_b64))))
            (#expect (Std.Option.is_none (Std.Map.get entries "d")))))
        (_ (#expect false)))
      ; Clone preserves fields.
      (let cloned (Std.Clone.clone parsed))
      (#expect (== (.x cloned) rfc7515_x_b64))
      (#expect (== (.der cloned) (.der parsed)))

      ; OpenSSL-style PKCS#8 with explicit SEC1 [0] P-256 curve OID and CRLF + surrounding whitespace.
      (let with_params_pem
        (interpolate "  \r\n"
          (hole
            (wrap_pem
              "PRIVATE KEY"
              (build_pkcs8_der
                0
                x"2a8648ce3d0201"
                x"2a8648ce3d030107"
                1
                rfc7515_d
                true
                x"2a8648ce3d030107"
                (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y)))
              "\r\n"))
          "\t  "))
      (let parsed2 (OAuthProof.key with_params_pem))
      (#expect (== (.x parsed2) rfc7515_x_b64))
      (#expect (== (.y parsed2) rfc7515_y_b64))

      ; Leading-zero 32-byte coordinates are preserved as fixed 32-byte (43-char base64url) JWK fields.
      (let lead_zero_x x"0000112233445566778899aabbccddeeff00112233445566778899aabbccddee")
      (let lead_zero_y x"00ffeeddccbbaa99887766554433221100ffeeddccbbaa998877665544332211")
      (let lz_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 0 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 rfc7515_d false x"2a8648ce3d030107"
            (Std.Option.Some (uncompressed_pub_bits lead_zero_x lead_zero_y)))
          "\n"))
      (let lz_key (OAuthProof.key lz_pem))
      (#expect (== (Std.String.byte_len (.x lz_key)) 43))
      (#expect (== (Std.String.byte_len (.y lz_key)) 43))
      (#expect (== (.x lz_key) (Std.Wire.Base64.encode_url lead_zero_x)))
      (#expect (== (.y lz_key) (Std.Wire.Base64.encode_url lead_zero_y))))

    (test "key fails closed on missing public key, compressed points, wrong curves/labels, bad DER, and never leaks key bytes"
      (let valid_der
        (build_pkcs8_der
          0
          x"2a8648ce3d0201"
          x"2a8648ce3d030107"
          1
          rfc7515_d
          false
          x"2a8648ce3d030107"
          (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y))))
      (let d_b64 (Std.Wire.Base64.encode rfc7515_d))

      ; Missing [1] publicKey in SEC1.
      (let no_pub_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 0 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 rfc7515_d false x"2a8648ce3d030107" Std.Option.None)
          "\n"))
      (#expect (has_safe_error (key_error no_pub_pem) d_b64))

      ; Compressed SEC1 point (0x02 || x).
      (let comp_buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push_byte comp_buf (Std.Byte.from_int 0))
      (Std.Bytes.Buf.push_byte comp_buf (Std.Byte.from_int 2))
      (Std.Bytes.Buf.push comp_buf rfc7515_x)
      (let comp_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 0 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 rfc7515_d false x"2a8648ce3d030107" (Std.Option.Some (Std.Bytes.Buf.take comp_buf)))
          "\n"))
      (#expect (has_safe_error (key_error comp_pem) d_b64))

      ; Wrong PEM labels (EC PRIVATE KEY, RSA PRIVATE KEY, PUBLIC KEY).
      (#expect (has_safe_error (key_error (wrap_pem "EC PRIVATE KEY" valid_der "\n")) d_b64))
      (#expect (has_safe_error (key_error (wrap_pem "RSA PRIVATE KEY" valid_der "\n")) d_b64))
      (#expect (has_safe_error (key_error (wrap_pem "PUBLIC KEY" valid_der "\n")) d_b64))

      ; Concatenated multiple PEM blocks.
      (let pem (rfc7515_pem))
      (#expect (has_safe_error (key_error (++ pem pem)) d_b64))

      ; Malformed PEM boundary (no whitespace after BEGIN).
      (#expect (has_safe_error (key_error "-----BEGIN PRIVATE KEY-----AAAA\n-----END PRIVATE KEY-----") "AAAA"))

      ; Empty, garbage, bad base64.
      (#expect (Std.Option.is_some (key_error "")))
      (#expect (Std.Option.is_some (key_error "not a pem")))
      (#expect (Std.Option.is_some (key_error "-----BEGIN PRIVATE KEY-----\n***bad***\n-----END PRIVATE KEY-----")))

      ; Wrong PKCS#8 version (v2 = 1).
      (let v2_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 1 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 rfc7515_d false x"2a8648ce3d030107" (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y)))
          "\n"))
      (#expect (has_safe_error (key_error v2_pem) d_b64))

      ; Wrong curve OID (P-384 = 2b81040022).
      (let p384_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 0 x"2a8648ce3d0201" x"2b81040022" 1 rfc7515_d false x"2b81040022" (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y)))
          "\n"))
      (#expect (has_safe_error (key_error p384_pem) d_b64))

      ; Mismatched SEC1 [0] curve OID (P-384 inside P-256).
      (let mismatch_params_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 0 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 rfc7515_d true x"2b81040022" (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y)))
          "\n"))
      (#expect (has_safe_error (key_error mismatch_params_pem) d_b64))

      ; Zero scalar d = 0.
      (let zero32 (Std.Bytes.from_array [
        b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00'
        b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00'
        b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00'
        b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00' b'\x00']))
      (let zero_d_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 0 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 zero32 false x"2a8648ce3d030107" (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y)))
          "\n"))
      (#expect (Std.Option.is_some (key_error zero_d_pem)))

      ; Scalar d == P-256 order n (out of range).
      (let n_d_pem
        (wrap_pem
          "PRIVATE KEY"
          (build_pkcs8_der 0 x"2a8648ce3d0201" x"2a8648ce3d030107" 1 x"ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551" false x"2a8648ce3d030107" (Std.Option.Some (uncompressed_pub_bits rfc7515_x rfc7515_y)))
          "\n"))
      (#expect (Std.Option.is_some (key_error n_d_pem)))

      ; Trailing byte after PKCS#8 outer SEQUENCE.
      (let trailing_buf (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push trailing_buf valid_der)
      (Std.Bytes.Buf.push_byte trailing_buf (Std.Byte.from_int 0))
      (#expect (has_safe_error (key_error (wrap_pem "PRIVATE KEY" (Std.Bytes.Buf.take trailing_buf) "\n")) d_b64))

      ; Non-canonical DER long-form length (0x30 0x81 0x02 0x02 0x00).
      (#expect (Std.Option.is_some (key_error (wrap_pem "PRIVATE KEY" x"3081020200" "\n"))))
      ; Indefinite DER length (0x30 0x80 0x00 0x00).
      (#expect (Std.Option.is_some (key_error (wrap_pem "PRIVATE KEY" x"30800000" "\n")))))

    (test "der_sig_to_jose_es256 handles leading-zero 33-byte and short 31-byte integers and rejects malformed DER"
      ; 33-byte r (0x00 || 0x80 || 31x0x11) and 31-byte s (31x0x22 -> left-padded with 0x00).
      (let r_buf (Std.Bytes.Buf.new (~capacity 33)))
      (Std.Bytes.Buf.push_byte r_buf (Std.Byte.from_int 0))
      (Std.Bytes.Buf.push_byte r_buf (Std.Byte.from_int 128))
      (let (mut i) 0)
      (while (< i 31)
        (Std.Bytes.Buf.push_byte r_buf (Std.Byte.from_int 17))
        (set i (+ i 1)))
      (let s_buf (Std.Bytes.Buf.new (~capacity 31)))
      (set i 0)
      (while (< i 31)
        (Std.Bytes.Buf.push_byte s_buf (Std.Byte.from_int 34))
        (set i (+ i 1)))
      (let seq_body (Std.Bytes.Buf.new))
      (Std.Bytes.Buf.push seq_body (der_tlv 2 (Std.Bytes.Buf.take r_buf)))
      (Std.Bytes.Buf.push seq_body (der_tlv 2 (Std.Bytes.Buf.take s_buf)))
      (let der_sig (der_tlv 48 (Std.Bytes.Buf.take seq_body)))
      (let jose (OAuthProof.der_sig_to_jose_es256 der_sig))
      (#expect (== (Std.Bytes.len jose) 64))
      (#expect (== (Std.Byte.to_int (Std.Bytes.at jose 0)) 128))
      (#expect (== (Std.Byte.to_int (Std.Bytes.at jose 1)) 17))
      (#expect (== (Std.Byte.to_int (Std.Bytes.at jose 31)) 17))
      (#expect (== (Std.Byte.to_int (Std.Bytes.at jose 32)) 0))
      (#expect (== (Std.Byte.to_int (Std.Bytes.at jose 33)) 34))
      (#expect (== (Std.Byte.to_int (Std.Bytes.at jose 63)) 34))

      ; Reject negative r (MSB set without leading 0x00).
      (let neg_ok
        (match (OAuthProof.der_sig_to_jose_es256 x"3006020180020101")
          ((error (:mcp.auth _)) true)
          (_ false)))
      (#expect neg_ok)

      ; Reject non-canonical leading 0x00 when next byte < 0x80.
      (let noncanon_ok
        (match (OAuthProof.der_sig_to_jose_es256 x"30070202007f020101")
          ((error (:mcp.auth _)) true)
          (_ false)))
      (#expect noncanon_ok)

      ; Reject zero integer.
      (let zero_ok
        (match (OAuthProof.der_sig_to_jose_es256 x"3006020100020101")
          ((error (:mcp.auth _)) true)
          (_ false)))
      (#expect zero_ok)

      ; Reject trailing byte.
      (let trail_ok
        (match (OAuthProof.der_sig_to_jose_es256 x"3006020101020101ff")
          ((error (:mcp.auth _)) true)
          (_ false)))
      (#expect trail_ok))))
