(mount Std)

(add
  (module AuthHeaders
    (doc "HTTP Authorization and WWW-Authenticate Bearer challenge and OAuth scope helpers for MCP protected resources.")

    (type Challenge
      (doc "Bearer WWW-Authenticate challenge parameters for an MCP protected resource.")
      (record
        (.metadata (Std.Option String) (= Std.Option.None))
        (.scopes (Std.Array String) (= (Std.Array.empty)))
        (.error (Std.Option String) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Challenge)))

    (type ParsedText
      (record (.value (at (global) String)) (.next Int)))

    (fn byte_or_neg ((text String) (len Int) (pos Int)) (returns Int) (effects) (errors)
      (if (< pos len) (Std.Byte.to_int (Std.String.byte_at text pos)) -1))

    (fn is_ows ((b Int)) (returns Bool) (effects) (errors)
      (|| (== b 32) (== b 9)))

    (fn is_alpha ((b Int)) (returns Bool) (effects) (errors)
      (|| (&& (>= b 65) (<= b 90)) (&& (>= b 97) (<= b 122))))

    (fn is_digit ((b Int)) (returns Bool) (effects) (errors)
      (&& (>= b 48) (<= b 57)))

    (fn is_b64token_char ((b Int)) (returns Bool) (effects) (errors)
      (|| (is_alpha b)
        (|| (is_digit b)
          (matches b (or 43 45 46 47 95 126)))))

    (fn is_tchar ((b Int)) (returns Bool) (effects) (errors)
      (|| (is_alpha b)
        (|| (is_digit b)
          (matches b (or 33 35 36 37 38 39 42 43 45 46 94 95 96 124 126)))))

    (fn is_nqchar ((b Int)) (returns Bool) (effects) (errors)
      (&& (>= b 33) (&& (<= b 126) (&& (!= b 34) (!= b 92)))))

    (fn is_qdtext ((b Int)) (returns Bool) (effects) (errors)
      (|| (is_ows b)
        (|| (is_nqchar b)
          (&& (>= b 128) (<= b 255)))))

    (fn is_quoted_pair_byte ((b Int)) (returns Bool) (effects) (errors)
      (|| (== b 9)
        (|| (&& (>= b 32) (<= b 126))
          (&& (>= b 128) (<= b 255)))))

    (fn valid_nqchars ((value String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len value))
        (if (== len 0)
          false
          (do
            (let (mut i) 0)
            (let (mut ok) true)
            (while (&& ok (< i len))
              (if (Std.Bool.not (is_nqchar (Std.Byte.to_int (Std.String.byte_at value i))))
                (set ok false))
              (set i (+ i 1)))
            ok))))

    (fn slice_range ((text String) (start Int) (end Int))
      (returns (at (global) String)) (effects) (errors)
      (Std.Clone.clone
        (Std.String.Slice.take_bytes
          (Std.String.Slice.drop_bytes text (~count start))
          (~count (- end start)))))

    (fn skip_ows ((text String) (len Int) (pos Int)) (returns Int) (effects) (errors)
      (do
        (let (mut i) pos)
        (while (is_ows (byte_or_neg text len i))
          (set i (+ i 1)))
        i))

    (fn scan_token ((text String) (len Int) (pos Int)) (returns Int) (effects) (errors)
      (do
        (let (mut i) pos)
        (while (is_tchar (byte_or_neg text len i))
          (set i (+ i 1)))
        i))

    (fn valid_token
      (doc "Check whether token conforms to RFC 6750 b64token syntax.")
      ((token String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len token))
        (let (mut i) 0)
        (let (mut has_body) false)
        (let (mut in_pad) false)
        (let (mut ok) true)
        (while (&& ok (< i len))
          (let b (Std.Byte.to_int (Std.String.byte_at token i)))
          (if (== b 61)
            (if has_body (set in_pad true) (set ok false))
            (if (&& (Std.Bool.not in_pad) (is_b64token_char b))
              (set has_body true)
              (set ok false)))
          (set i (+ i 1)))
        (&& ok has_body)))

    (fn bearer
      (doc "Parse a single RFC 6750 Bearer access token from HTTP Authorization headers.")
      ((headers (Std.Array Std.Http.Header)))
      (returns (at (global) (Std.Option String))) (effects) (errors (:mcp.auth String))
      (do
        (let found (Std.Http.Header.get_all headers "Authorization"))
        (let count (Std.Array.len found))
        (if (== count 0)
          Std.Option.None
          (if (> count 1)
            (error (:mcp.auth "Duplicate Authorization header"))
            (match (Std.Bytes.to_utf8 (Std.Array.at found 0))
              (Std.Option.None
                (error (:mcp.auth "Authorization header is not valid UTF-8")))
              ((Std.Option.Some raw)
                (do
                  (let len (Std.String.byte_len raw))
                  (let start (skip_ows raw len 0))
                  (let (mut end) len)
                  (while (&& (> end start) (is_ows (byte_or_neg raw len (- end 1))))
                    (set end (- end 1)))
                  (if (== start end)
                    (error (:mcp.auth "Malformed Authorization header"))
                    (do
                      (let scheme_end (scan_token raw end start))
                      (if (|| (== scheme_end start)
                            (Std.Bool.not
                              (Std.String.eq_ignore_ascii_case
                                (slice_range raw start scheme_end)
                                "Bearer")))
                        (error (:mcp.auth "Unsupported or malformed Authorization scheme"))
                        (do
                          (let (mut pos) scheme_end)
                          (while (== (byte_or_neg raw end pos) 32)
                            (set pos (+ pos 1)))
                          (if (|| (== pos scheme_end) (== pos end))
                            (error (:mcp.auth "Malformed Bearer Authorization header"))
                            (do
                              (let token (slice_range raw pos end))
                              (if (valid_token token)
                                (Std.Option.Some token)
                                (error (:mcp.auth "Invalid Bearer token syntax"))))))))))))))))

    (fn valid_scope
      (doc "Check whether value is a single valid RFC 6749 scope-token.")
      ((value String)) (returns Bool) (effects) (errors)
      (valid_nqchars value))

    (fn scopes
      (doc "Parse a space-delimited RFC 6749 scope list into a deduplicated stable scope array.")
      ((value String))
      (returns (at (global) (Std.Array String))) (effects) (errors (:mcp.auth String))
      (do
        (let len (Std.String.byte_len value))
        (if (== len 0)
          (error (:mcp.auth "Empty OAuth scope list"))
          (do
            (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new))
            (let seen (type (Std.Map.Buf String Bool)) (Std.Map.Buf.new))
            (let (mut start) 0)
            (let (mut i) 0)
            (while (<= i len)
              (let at_end (== i len))
              (let is_sp (&& (Std.Bool.not at_end) (== (byte_or_neg value len i) 32)))
              (if (|| at_end is_sp)
                (do
                  (if (== i start)
                    (error (:mcp.auth "Invalid OAuth scope list")))
                  (let tok (slice_range value start i))
                  (if (Std.Bool.not (valid_scope tok))
                    (error (:mcp.auth "Invalid OAuth scope token")))
                  (if (Std.Bool.not (Std.Map.Buf.contains seen tok))
                    (do
                      (Std.Map.Buf.put seen (~key (Std.Clone.clone tok)) (~value true))
                      (Std.Array.Buf.push out tok)))
                  (set start (+ i 1))))
              (set i (+ i 1)))
            (Std.Array.Buf.take out)))))

    (fn union
      (doc "Compute the stable deduplicated union of two scope arrays.")
      ((a (Std.Array String)) (b (Std.Array String)))
      (returns (at (global) (Std.Array String))) (effects) (errors)
      (do
        (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new))
        (let seen (type (Std.Map.Buf String Bool)) (Std.Map.Buf.new))
        (for (item a)
          (if (Std.Bool.not (Std.Map.Buf.contains seen item))
            (do
              (Std.Map.Buf.put seen (~key (Std.Clone.clone item)) (~value true))
              (Std.Array.Buf.push out (Std.Clone.clone item)))))
        (for (item b)
          (if (Std.Bool.not (Std.Map.Buf.contains seen item))
            (do
              (Std.Map.Buf.put seen (~key (Std.Clone.clone item)) (~value true))
              (Std.Array.Buf.push out (Std.Clone.clone item)))))
        (Std.Array.Buf.take out)))

    (fn includes
      (doc "Check whether granted contains every scope in required.")
      ((granted (Std.Array String)) (required (Std.Array String)))
      (returns Bool) (effects) (errors)
      (if (Std.Array.is_empty required)
        true
        (do
          (let have (type (Std.Map.Buf String Bool)) (Std.Map.Buf.new))
          (for (item granted)
            (Std.Map.Buf.put have (~key (Std.Clone.clone item)) (~value true)))
          (let (mut ok) true)
          (for (req required)
            (if (&& ok (Std.Bool.not (Std.Map.Buf.contains have req)))
              (set ok false)))
          ok)))

    (fn parse_quoted ((raw String) (len Int) (start Int))
      (returns (at (global) ParsedText)) (effects) (errors (:mcp.auth String))
      (do
        (let buf (Std.Bytes.Buf.new))
        (let (mut pos) (+ start 1))
        (let (mut closed) false)
        (while (&& (Std.Bool.not closed) (< pos len))
          (let b (byte_or_neg raw len pos))
          (if (== b 34)
            (do
              (set pos (+ pos 1))
              (set closed true))
            (if (== b 92)
              (do
                (set pos (+ pos 1))
                (let esc (byte_or_neg raw len pos))
                (if (|| (< esc 0) (Std.Bool.not (is_quoted_pair_byte esc)))
                  (error (:mcp.auth "Invalid escape sequence in WWW-Authenticate header")))
                (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int esc))
                (set pos (+ pos 1)))
              (if (is_qdtext b)
                (do
                  (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int b))
                  (set pos (+ pos 1)))
                (error (:mcp.auth "Invalid character in WWW-Authenticate quoted string"))))))
        (if (Std.Bool.not closed)
          (error (:mcp.auth "Unterminated quoted string in WWW-Authenticate header")))
        (match (Std.Bytes.to_utf8 (Std.Bytes.Buf.take buf))
          (Std.Option.None
            (error (:mcp.auth "Invalid UTF-8 in WWW-Authenticate quoted string")))
          ((Std.Option.Some decoded) (ParsedText .value decoded .next pos)))))

    (fn looks_like_auth_param ((raw String) (len Int) (start Int))
      (returns Bool) (effects) (errors)
      (do
        (let name_end (scan_token raw len start))
        (if (== name_end start)
          false
          (do
            (let eq_pos (skip_ows raw len name_end))
            (if (!= (byte_or_neg raw len eq_pos) 61)
              false
              (do
                (let val_pos (skip_ows raw len (+ eq_pos 1)))
                (let v (byte_or_neg raw len val_pos))
                (|| (== v 34) (is_tchar v))))))))

    (fn scan_token68 ((raw String) (len Int) (start Int)) (returns Int) (effects) (errors)
      (do
        (let (mut i) start)
        (let (mut scanning) true)
        (while (&& scanning (< i len))
          (let b (byte_or_neg raw len i))
          (if (|| (is_ows b) (== b 44))
            (set scanning false)
            (set i (+ i 1))))
        i))

    (fn parse_header_challenges
      ((raw String) (existing (Std.Option Challenge)) (scheme String))
      (returns (at (global) (Std.Option Challenge))) (effects) (errors (:mcp.auth String))
      (do
        (let len (Std.String.byte_len raw))
        (let (mut pos) (skip_ows raw len 0))
        (if (== pos len)
          (error (:mcp.auth "Empty WWW-Authenticate header")))
        (let (mut selected) (Std.Clone.clone existing))
        (while (< pos len)
          (let scheme_end (scan_token raw len pos))
          (if (== scheme_end pos)
            (error (:mcp.auth "Expected authentication scheme in WWW-Authenticate header")))
          (let matches_scheme
            (Std.String.eq_ignore_ascii_case (slice_range raw pos scheme_end) scheme))
          (let (mut sp_end) scheme_end)
          (while (== (byte_or_neg raw len sp_end) 32)
            (set sp_end (+ sp_end 1)))
          (let had_sp (> sp_end scheme_end))
          (let after_ows (skip_ows raw len sp_end))
          (let next (byte_or_neg raw len after_ows))
          (if (|| (== next -1) (== next 44))
            (do
              (if matches_scheme
                (if (Std.Option.is_some selected)
                  (error (:mcp.auth "Ambiguous WWW-Authenticate challenges"))
                  (set selected (Std.Option.Some (Challenge)))))
              (if (== next 44)
                (do
                  (set pos (skip_ows raw len (+ after_ows 1)))
                  (if (== pos len)
                    (error (:mcp.auth "Trailing comma in WWW-Authenticate header"))))
                (set pos len)))
            (do
              (if (|| (Std.Bool.not had_sp) (!= after_ows sp_end))
                (error (:mcp.auth "Malformed WWW-Authenticate challenge")))
              (set pos sp_end)
              (if (looks_like_auth_param raw len pos)
                (do
                  (let seen_params (type (Std.Map.Buf String Bool)) (Std.Map.Buf.new))
                  (let (mut meta) (type (Std.Option String)) Std.Option.None)
                  (let (mut parsed_scopes) (type (Std.Array String)) (Std.Array.empty))
                  (let (mut err_val) (type (Std.Option String)) Std.Option.None)
                  (let (mut in_params) true)
                  (while in_params
                    (let name_end (scan_token raw len pos))
                    (if (== name_end pos)
                      (error (:mcp.auth "Expected parameter name in WWW-Authenticate challenge")))
                    (let name_lower (Std.String.ascii_lowercase (slice_range raw pos name_end)))
                    (let eq_pos (skip_ows raw len name_end))
                    (if (!= (byte_or_neg raw len eq_pos) 61)
                      (error (:mcp.auth "Expected '=' in WWW-Authenticate parameter")))
                    (let val_pos (skip_ows raw len (+ eq_pos 1)))
                    (let parsed_val
                      (if (== (byte_or_neg raw len val_pos) 34)
                        (parse_quoted raw len val_pos)
                        (do
                          (let val_end (scan_token raw len val_pos))
                          (if (== val_end val_pos)
                            (error (:mcp.auth "Expected parameter value in WWW-Authenticate challenge")))
                          (ParsedText .value (slice_range raw val_pos val_end) .next val_end))))
                    (set pos (.next parsed_val))
                    (if (Std.Map.Buf.contains seen_params name_lower)
                      (error (:mcp.auth "Duplicate parameter in WWW-Authenticate challenge")))
                    (Std.Map.Buf.put seen_params (~key (Std.Clone.clone name_lower)) (~value true))
                    (if matches_scheme
                      (match name_lower
                        ("resource_metadata"
                          (if (valid_nqchars (.value parsed_val))
                            (set meta (Std.Option.Some (Std.Clone.clone (.value parsed_val))))
                            (error (:mcp.auth "Invalid resource_metadata parameter in authentication challenge"))))
                        ("scope"
                          (set parsed_scopes (scopes (.value parsed_val))))
                        ("error"
                          (if (valid_nqchars (.value parsed_val))
                            (set err_val (Std.Option.Some (Std.Clone.clone (.value parsed_val))))
                            (error (:mcp.auth "Invalid error parameter in authentication challenge"))))
                        (_ ())))
                    (set pos (skip_ows raw len pos))
                    (let sep (byte_or_neg raw len pos))
                    (if (== sep -1)
                      (set in_params false)
                      (if (== sep 44)
                        (do
                          (set pos (skip_ows raw len (+ pos 1)))
                          (if (== pos len)
                            (error (:mcp.auth "Trailing comma in WWW-Authenticate header")))
                          (let peek_end (scan_token raw len pos))
                          (if (== peek_end pos)
                            (error (:mcp.auth "Malformed WWW-Authenticate header")))
                          (let peek_eq (skip_ows raw len peek_end))
                          (if (!= (byte_or_neg raw len peek_eq) 61)
                            (set in_params false)))
                        (error (:mcp.auth "Expected comma in WWW-Authenticate header")))))
                  (if matches_scheme
                    (if (Std.Option.is_some selected)
                      (error (:mcp.auth "Ambiguous WWW-Authenticate challenges"))
                      (set selected
                        (Std.Option.Some
                          (Challenge .metadata meta .scopes parsed_scopes .error err_val))))))
                (do
                  (if matches_scheme
                    (error (:mcp.auth "This challenge does not accept token68 credentials")))
                  (let tok_end (scan_token68 raw len pos))
                  (let tok (slice_range raw pos tok_end))
                  (if (Std.Bool.not (valid_token tok))
                    (error (:mcp.auth "Malformed WWW-Authenticate challenge")))
                  (set pos (skip_ows raw len tok_end))
                  (let sep (byte_or_neg raw len pos))
                  (if (== sep 44)
                    (do
                      (set pos (skip_ows raw len (+ pos 1)))
                      (if (== pos len)
                        (error (:mcp.auth "Trailing comma in WWW-Authenticate header"))))
                    (if (!= sep -1)
                      (error (:mcp.auth "Malformed WWW-Authenticate header")))))))))
        selected))

    (fn challenge
      (doc "Parse one challenge for the requested scheme from HTTP WWW-Authenticate headers.")
      ((headers (Std.Array Std.Http.Header)) (?scheme String (= "Bearer")))
      (returns (at (global) (Std.Option Challenge))) (effects) (errors (:mcp.auth String))
      (do
        (let found (Std.Http.Header.get_all headers "WWW-Authenticate"))
        (let (mut result) (type (Std.Option Challenge)) Std.Option.None)
        (for (raw_bytes found)
          (match (Std.Bytes.to_utf8 raw_bytes)
            (Std.Option.None
              (error (:mcp.auth "WWW-Authenticate header is not valid UTF-8")))
            ((Std.Option.Some raw)
              (set result (parse_header_challenges raw result scheme)))))
        result))

    (fn format
      (doc "Format a safe HTTP Bearer WWW-Authenticate challenge header value.")
      ((challenge Challenge))
      (returns (at (global) String)) (effects) (errors (:mcp.auth String))
      (do
        (let clean_meta
          (match (.metadata challenge)
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some uri)
              (if (valid_nqchars uri)
                (Std.Option.Some (Std.Clone.clone uri))
                (error (:mcp.auth "Invalid resource_metadata value for Bearer challenge"))))))
        (let clean_scopes (type (Std.Array.Buf String)) (Std.Array.Buf.new))
        (let seen_scopes (type (Std.Map.Buf String Bool)) (Std.Map.Buf.new))
        (for (s (.scopes challenge))
          (if (Std.Bool.not (valid_scope s))
            (error (:mcp.auth "Invalid scope token for Bearer challenge")))
          (if (Std.Bool.not (Std.Map.Buf.contains seen_scopes s))
            (do
              (Std.Map.Buf.put seen_scopes (~key (Std.Clone.clone s)) (~value true))
              (Std.Array.Buf.push clean_scopes (Std.Clone.clone s)))))
        (let scope_list (Std.Array.Buf.take clean_scopes))
        (let clean_err
          (match (.error challenge)
            (Std.Option.None Std.Option.None)
            ((Std.Option.Some code)
              (if (valid_nqchars code)
                (Std.Option.Some (Std.Clone.clone code))
                (error (:mcp.auth "Invalid error value for Bearer challenge"))))))
        (let out (Std.String.Buf.new))
        (Std.String.Buf.push out "Bearer")
        (let (mut first) true)
        (match clean_meta
          (Std.Option.None ())
          ((Std.Option.Some uri)
            (do
              (Std.String.Buf.push out (if first " " ", "))
              (set first false)
              (Std.String.Buf.push out "resource_metadata=\"")
              (Std.String.Buf.push out uri)
              (Std.String.Buf.push out "\""))))
        (if (Std.Bool.not (Std.Array.is_empty scope_list))
          (do
            (Std.String.Buf.push out (if first " " ", "))
            (set first false)
            (Std.String.Buf.push out "scope=\"")
            (let (mut first_scope) true)
            (for (s scope_list)
              (if first_scope
                (set first_scope false)
                (Std.String.Buf.push out " "))
              (Std.String.Buf.push out s))
            (Std.String.Buf.push out "\"")))
        (match clean_err
          (Std.Option.None ())
          ((Std.Option.Some code)
            (do
              (Std.String.Buf.push out (if first " " ", "))
              (set first false)
              (Std.String.Buf.push out "error=\"")
              (Std.String.Buf.push out code)
              (Std.String.Buf.push out "\""))))
        (Std.String.Buf.take out)))))
