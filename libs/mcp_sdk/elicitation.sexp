(mount Std)

(add
  (module Elicitation
    (doc "Native MCP elicitation/create request and response validation and builders (form and URL modes).")

    (type FieldRule
      (variant
        BoolRule
        (NumRule Bool (Std.Option String) (Std.Option String))
        (StrRule (Std.Option Int) (Std.Option Int) (Std.Option String))
        (EnumRule (Std.Set String))
        (MultiEnumRule (Std.Option Int) (Std.Option Int) (Std.Set String))))

    (type ParsedForm
      (record (.fields (Std.Map String FieldRule)) (.required (Std.Array String))))

    (type ParsedParams
      (variant UrlMode (FormMode ParsedForm)))

    (fn byte_at ((text String) (pos Int)) (returns Int) (effects) (errors)
      (Std.Byte.to_int (Std.String.byte_at text pos)))

    (fn slice_string ((text String) (from Int) (to Int))
      (returns (at (global) String)) (effects) (errors)
      (if (>= from to)
        ""
        (do
          (let out (Std.String.Buf.new (~capacity (- to from))))
          (Std.String.Buf.push out
            (Std.String.Slice.take_bytes
              (Std.String.Slice.drop_bytes text (~count from))
              (~count (- to from))))
          (Std.String.Buf.take out))))

    (fn is_digit ((b Int)) (returns Bool) (effects) (errors) (&& (>= b 48) (<= b 57)))
    (fn is_upper ((b Int)) (returns Bool) (effects) (errors) (&& (>= b 65) (<= b 90)))
    (fn is_lower ((b Int)) (returns Bool) (effects) (errors) (&& (>= b 97) (<= b 122)))
    (fn is_alpha ((b Int)) (returns Bool) (effects) (errors) (|| (is_upper b) (is_lower b)))
    (fn is_alnum ((b Int)) (returns Bool) (effects) (errors) (|| (is_alpha b) (is_digit b)))

    (fn utf8_len ((text String)) (returns Int) (effects) (errors)
      (do
        (let len (Std.String.byte_len text))
        (let (mut i) 0)
        (let (mut count) 0)
        (while (< i len)
          (let b (byte_at text i))
          (if (|| (< b 128) (>= b 192)) (set count (+ count 1)))
          (set i (+ i 1)))
        count))

    (fn parse_float ((raw String)) (returns (Std.Option Std.Float)) (effects) (errors)
      (match (Std.Wire.from_value (Std.Wire.Value.Number (Std.Clone.clone raw)) .a Std.Float)
        (v (Std.Option.Some v))
        ((error _) Std.Option.None)))

    (fn parse_int ((raw String)) (returns (Std.Option Int)) (effects) (errors)
      (match (Std.Wire.from_value (Std.Wire.Value.Number (Std.Clone.clone raw)) .a Int)
        (v (Std.Option.Some v))
        ((error _) Std.Option.None)))

    (fn is_json_integer ((raw String)) (returns Bool) (effects) (errors)
      (if (Std.Option.is_none (parse_float raw))
        false
        (do
          (let len (Std.String.byte_len raw))
          (let (mut i) (if (&& (> len 0) (== (byte_at raw 0) 45)) 1 0))
          (let (mut int_zero) true)
          (let (mut trail_zeros) 0)
          (while (&& (< i len) (is_digit (byte_at raw i)))
            (if (== (byte_at raw i) 48)
              (set trail_zeros (+ trail_zeros 1))
              (do (set int_zero false) (set trail_zeros 0)))
            (set i (+ i 1)))
          (let (mut last_nz) 0)
          (if (&& (< i len) (== (byte_at raw i) 46))
            (do
              (set i (+ i 1))
              (let (mut frac_pos) 0)
              (while (&& (< i len) (is_digit (byte_at raw i)))
                (set frac_pos (+ frac_pos 1))
                (if (!= (byte_at raw i) 48) (set last_nz frac_pos))
                (set i (+ i 1)))))
          (let (mut exp) 0)
          (if (&& (< i len) (|| (== (byte_at raw i) 101) (== (byte_at raw i) 69)))
            (do
              (set i (+ i 1))
              (let (mut exp_neg) false)
              (if (< i len)
                (if (== (byte_at raw i) 45)
                  (do (set exp_neg true) (set i (+ i 1)))
                  (if (== (byte_at raw i) 43) (set i (+ i 1)))))
              (let (mut mag) 0)
              (while (&& (< i len) (is_digit (byte_at raw i)))
                (if (< mag 1000000) (set mag (+ (* mag 10) (- (byte_at raw i) 48))))
                (set i (+ i 1)))
              (set exp (if exp_neg (- 0 mag) mag))))
          (if (> last_nz 0)
            (>= exp last_nz)
            (|| int_zero (|| (>= exp 0) (>= trail_zeros (- 0 exp))))))))

    (fn num_le ((a String) (b String)) (returns Bool) (effects) (errors)
      (match (tuple (parse_int a) (parse_int b))
        ((tuple (Std.Option.Some ai) (Std.Option.Some bi)) (<= ai bi))
        (_
          (match (tuple (parse_float a) (parse_float b))
            ((tuple (Std.Option.Some af) (Std.Option.Some bf)) (<= af bf))
            (_ false)))))

    (fn parse_nonneg_int ((value Std.Wire.Value) (label String))
      (returns Int) (effects) (errors (:mcp.params String))
      (match value
        ((Std.Wire.Value.Number raw)
          (match (parse_int raw)
            ((Std.Option.Some n) (when (>= n 0)) n)
            (_ (error (:mcp.params (interpolate "Expected a non-negative integer for " (hole label)))))))
        (_ (error (:mcp.params (interpolate "Expected a non-negative integer for " (hole label)))))))

    (fn parse_number_bound ((value Std.Wire.Value) (label String))
      (returns (at (global) String)) (effects) (errors (:mcp.params String))
      (match value
        ((Std.Wire.Value.Number raw)
          (if (Std.Option.is_some (parse_float raw))
            (Std.Clone.clone raw)
            (error (:mcp.params (interpolate "Expected a finite number for " (hole label))))))
        (_ (error (:mcp.params (interpolate "Expected a number for " (hole label)))))))

    (fn check_opt_string ((fields (Std.Map String Std.Wire.Value)) (key String) (ctx String))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields key)
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.String _))) ())
        (_ (error (:mcp.params (interpolate "Expected a string for " (hole ctx) "." (hole key)))))))

    (fn check_opt_meta ((fields (Std.Map String Std.Wire.Value)))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields "_meta")
        ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Object _))) ())
        (_ (error (:mcp.params "Expected an object for _meta")))))

    (fn check_allowed_keys
      ((fields (Std.Map String Std.Wire.Value)) (allowed (Std.Array String)) (ctx String))
      (returns Unit) (effects) (errors (:mcp.params String))
      (for (entry (Std.Map.entries fields))
        (let key (.key entry))
        (if (Std.Bool.not (Std.Array.any allowed (~f (fn ((k String)) (== k key)))))
          (error (:mcp.params (interpolate "Unsupported key \"" (hole key) "\" in " (hole ctx)))))))

    ; --- String format validators (email, uri, date, date-time) ---

    (fn all_bytes ((text String) (pred (fn (Int) Bool))) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len text))
        (let (mut i) 0)
        (let (mut ok) true)
        (while (&& ok (< i len))
          (if (Std.Bool.not (pred (byte_at text i))) (set ok false))
          (set i (+ i 1)))
        ok))

    (fn valid_email_label ((lab String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len lab))
        (&& (> len 0)
          (&& (<= len 63)
            (&& (!= (byte_at lab 0) 45)
              (&& (!= (byte_at lab (- len 1)) 45)
                (all_bytes lab (fn ((b Int)) (|| (is_alnum b) (== b 45))))))))))

    (fn valid_email ((value String)) (returns Bool) (effects) (errors)
      (match (Std.String.split_once value (~on "@"))
        (Std.Option.None false)
        ((Std.Option.Some parts)
          (do
            (let local (.before parts))
            (let domain (.after parts))
            (let llen (Std.String.byte_len local))
            (let dlen (Std.String.byte_len domain))
            (let local_ok
              (&& (> llen 0)
                (&& (<= llen 64)
                  (&& (!= (byte_at local 0) 46)
                    (&& (!= (byte_at local (- llen 1)) 46)
                      (&& (Std.Bool.not (Std.String.contains local (~needle "..")))
                        (all_bytes local (fn ((b Int))
                          (|| (is_alnum b)
                              (matches b (or 33 35 36 37 38 39 42 43 45 46 47 61 63 94 95 96 123 124 125 126)))))))))))
            (if (|| (Std.Bool.not local_ok) (|| (Std.String.contains domain (~needle "@")) (|| (< dlen 3) (> dlen 253))))
              false
              (do
                (let labels (Std.String.split domain (~on ".")))
                (let n (Std.Array.len labels))
                (if (|| (< n 2) (Std.Bool.not (Std.Array.all labels (~f valid_email_label))))
                  false
                  (do
                    (let tld (Std.Array.at labels (- n 1)))
                    (let tlen (Std.String.byte_len tld))
                    (&& (>= tlen 2)
                      (|| (all_bytes tld is_alpha)
                          (&& (>= tlen 5)
                              (Std.String.starts_with (Std.String.ascii_lowercase tld) (~prefix "xn--")))))))))))))

    (fn parse_digits ((text String) (from Int) (count Int))
      (returns (Std.Option Int)) (effects) (errors)
      (if (> (+ from count) (Std.String.byte_len text))
        Std.Option.None
        (do
          (let (mut i) 0)
          (let (mut acc) 0)
          (let (mut ok) true)
          (while (&& ok (< i count))
            (let b (byte_at text (+ from i)))
            (if (is_digit b) (set acc (+ (* acc 10) (- b 48))) (set ok false))
            (set i (+ i 1)))
          (if ok (Std.Option.Some acc) Std.Option.None))))

    (fn days_in_month ((year Int) (month Int)) (returns Int) (effects) (errors)
      (match month
        ((or 1 3 5 7 8 10 12) 31)
        ((or 4 6 9 11) 30)
        (2
          (if (|| (&& (== (Std.Int.remainder year 4) 0) (!= (Std.Int.remainder year 100) 0))
                  (== (Std.Int.remainder year 400) 0))
            29 28))
        (_ 0)))

    (fn valid_date_prefix ((text String)) (returns Bool) (effects) (errors)
      (&& (>= (Std.String.byte_len text) 10)
        (&& (== (byte_at text 4) 45)
          (&& (== (byte_at text 7) 45)
            (match (tuple (parse_digits text 0 4) (parse_digits text 5 2) (parse_digits text 8 2))
              ((tuple (Std.Option.Some y) (Std.Option.Some m) (Std.Option.Some d))
                (&& (>= m 1) (&& (<= m 12) (&& (>= d 1) (<= d (days_in_month y m))))))
              (_ false))))))

    (fn valid_date_time ((value String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len value))
        (if (|| (< len 20)
              (|| (Std.Bool.not (valid_date_prefix value))
                (|| (Std.Bool.not (matches (byte_at value 10) (or 84 116)))
                  (|| (!= (byte_at value 13) 58) (!= (byte_at value 16) 58)))))
          false
          (match (tuple (parse_digits value 11 2) (parse_digits value 14 2) (parse_digits value 17 2))
            ((tuple (Std.Option.Some hh) (Std.Option.Some mm) (Std.Option.Some ss))
              (if (|| (> hh 23) (|| (> mm 59) (> ss 59)))
                false
                (do
                  (let (mut i) 19)
                  (let (mut ok) true)
                  (if (&& (< i len) (== (byte_at value i) 46))
                    (do
                      (set i (+ i 1))
                      (let start i)
                      (while (&& (< i len) (is_digit (byte_at value i))) (set i (+ i 1)))
                      (if (== i start) (set ok false))))
                  (if (|| (Std.Bool.not ok) (>= i len))
                    false
                    (match (byte_at value i)
                      ((or 90 122) (== (+ i 1) len))
                      ((or 43 45)
                        (&& (== (+ i 6) len)
                          (&& (== (byte_at value (+ i 3)) 58)
                            (match (tuple (parse_digits value (+ i 1) 2) (parse_digits value (+ i 4) 2))
                              ((tuple (Std.Option.Some oh) (Std.Option.Some om)) (&& (<= oh 23) (<= om 59)))
                              (_ false)))))
                      (_ false))))))
            (_ false)))))

    (fn valid_format ((format String) (value String)) (returns Bool) (effects) (errors)
      (match format
        ("email" (valid_email value))
        ("uri"
          (match (Std.Url.Uri.parse value)
            ((error (:invalid_uri _)) false)
            (_ true)))
        ("date" (&& (== (Std.String.byte_len value) 10) (valid_date_prefix value)))
        ("date-time" (valid_date_time value))
        (_ false)))

    ; --- Credential-collection & safe URL checks ---

    (fn tokenize_ident ((name String)) (returns (at (global) (Std.Array String))) (effects) (errors)
      (do
        (let len (Std.String.byte_len name))
        (let tokens (type (Std.Array.Buf String)) (Std.Array.Buf.new))
        (let (mut start) -1)
        (let (mut i) 0)
        (while (< i len)
          (let b (byte_at name i))
          (if (is_alnum b)
            (if (== start -1)
              (set start i)
              (do
                (let prev (byte_at name (- i 1)))
                (let next_lower (&& (< (+ i 1) len) (is_lower (byte_at name (+ i 1)))))
                (if (&& (is_upper b) (|| (is_lower prev) (|| (is_digit prev) (&& (is_upper prev) next_lower))))
                  (do
                    (Std.Array.Buf.push tokens (Std.String.ascii_lowercase (slice_string name start i)))
                    (set start i)))))
            (if (!= start -1)
              (do
                (Std.Array.Buf.push tokens (Std.String.ascii_lowercase (slice_string name start i)))
                (set start -1))))
          (set i (+ i 1)))
        (if (!= start -1)
          (Std.Array.Buf.push tokens (Std.String.ascii_lowercase (slice_string name start len))))
        (Std.Array.Buf.take tokens)))

    (fn has_token ((tokens (Std.Array String)) (target String)) (returns Bool) (effects) (errors)
      (Std.Array.any tokens (~f (fn ((t String)) (== t target)))))

    (fn any_token ((tokens (Std.Array String)) (pred (fn (String) Bool))) (returns Bool) (effects) (errors)
      (Std.Array.any tokens (~f pred)))

    (fn is_credential_tokens ((tokens (Std.Array String)) (allow_generic_token Bool))
      (returns Bool) (effects) (errors)
      (do
        (let count (Std.Array.len tokens))
        (if (== count 0)
          false
          (do
            (let first (Std.Array.at tokens 0))
            (let last (Std.Array.at tokens (- count 1)))
            (|| (any_token tokens (fn ((t String))
                  (matches t
                    (or "password" "passwd" "passphrase" "pwd" "secret" "secrets"
                        "credential" "credentials" "cvv" "cvc" "cvn" "ssn" "iban"
                        "apikey" "accesstoken" "refreshtoken" "idtoken" "authtoken"
                        "bearertoken" "sessiontoken" "privatekey" "secretkey" "clientsecret"
                        "creditcard" "debitcard" "cardnumber" "bankaccount" "routingnumber"
                        "passcode" "pincode" "totp" "otp" "mfa"))))
              (|| (&& (== count 1) (matches first (or "pin" "authorization" "bearer")))
                (|| (&& (Std.Bool.not allow_generic_token) (== last "token"))
                  (|| (&& (has_token tokens "token")
                        (any_token tokens (fn ((t String))
                          (matches t (or "access" "refresh" "auth" "bearer" "api" "id" "session" "oauth" "personal" "security")))))
                    (|| (&& (has_token tokens "key")
                          (any_token tokens (fn ((t String))
                            (matches t (or "api" "private" "secret" "auth" "access" "signing" "ssh" "pgp" "gpg"
                                           "master" "encryption" "decrypt" "client" "bearer" "session" "license"
                                           "service" "token" "account" "recovery" "backup")))))
                      (|| (&& (has_token tokens "pin")
                            (any_token tokens (fn ((t String))
                              (matches t (or "card" "atm" "bank" "payment" "security" "user" "account" "unlock")))))
                        (|| (&& (has_token tokens "card")
                              (any_token tokens (fn ((t String))
                                (matches t (or "credit" "debit" "payment" "number" "num" "no" "exp" "expiry" "expiration" "security" "code")))))
                          (|| (&& (has_token tokens "bank")
                                (any_token tokens (fn ((t String)) (matches t (or "account" "routing" "number")))))
                            (|| (&& (has_token tokens "routing") (has_token tokens "number"))
                                (&& (has_token tokens "auth")
                                  (any_token tokens (fn ((t String)) (matches t (or "header" "code" "bearer"))))))))))))))))))

    (fn has_credential_params ((raw String)) (returns Bool) (effects) (errors)
      (if (Std.String.is_empty raw)
        false
        (Std.Array.any (Std.String.split raw (~on "&"))
          (~f (fn ((part String))
            (match (Std.String.split_once part (~on "="))
              (Std.Option.None false)
              ((Std.Option.Some kv)
                (do
                  (let decoded
                    (match (Std.Url.percent_decode (.before kv))
                      ((error _) (Std.Clone.clone (.before kv)))
                      (d d)))
                  (is_credential_tokens (tokenize_ident decoded) true)))))))))

    (fn valid_url
      (doc "Validate a safe web URL for URL-mode elicitation (HTTPS or loopback HTTP, no credentials).")
      ((target String)) (returns Bool) (effects) (errors)
      (match (Std.Url.Web.parse target)
        ((error (:invalid_url _)) false)
        (parsed
          (do
            (let host (.host parsed))
            (let scheme_ok
              (match (.scheme parsed)
                (Std.Url.Scheme.Https true)
                (Std.Url.Scheme.Http
                  (|| (matches host (or "localhost" "127.0.0.1" "::1"))
                      (Std.String.ends_with host (~suffix ".localhost"))))))
            (let frag_bad
              (match (.fragment parsed)
                (Std.Option.None false)
                ((Std.Option.Some frag) (has_credential_params frag))))
            (&& (Std.Bool.not (Std.String.is_empty host))
              (&& scheme_ok (&& (Std.Bool.not (has_credential_params (.query parsed))) (Std.Bool.not frag_bad))))))))

    ; --- Property schema parsing and value validation ---

    (fn parse_enum_strings ((value Std.Wire.Value) (label String))
      (returns (at (global) (Std.Set String))) (effects) (errors (:mcp.params String))
      (match value
        ((Std.Wire.Value.Array items) (when (Std.Bool.not (Std.Array.is_empty items)))
          (do
            (let (mut seen) (type (at (global) (Std.Set String))) (Std.Set.empty))
            (for (item items)
              (match item
                ((Std.Wire.Value.String text)
                  (if (Std.Set.contains seen text)
                    (error (:mcp.params (interpolate "Duplicate enum value \"" (hole text) "\" in " (hole label))))
                    (set seen (Std.Set.add seen (Std.Clone.clone text)))))
                (_ (error (:mcp.params (interpolate "Expected string items in " (hole label)))))))
            seen))
        (_ (error (:mcp.params (interpolate "Expected a non-empty string array for " (hole label)))))))

    (fn parse_titled_options ((value Std.Wire.Value) (label String))
      (returns (at (global) (Std.Set String))) (effects) (errors (:mcp.params String))
      (match value
        ((Std.Wire.Value.Array items) (when (Std.Bool.not (Std.Array.is_empty items)))
          (do
            (let (mut seen) (type (at (global) (Std.Set String))) (Std.Set.empty))
            (for (item items)
              (match item
                ((Std.Wire.Value.Object opt_fields)
                  (do
                    (check_allowed_keys opt_fields ["const" "title"] label)
                    (let const_val
                      (match (Std.Map.get opt_fields "const")
                        ((Std.Option.Some (Std.Wire.Value.String s)) s)
                        (_ (error (:mcp.params (interpolate "Expected string const in " (hole label)))))))
                    (match (Std.Map.get opt_fields "title")
                      ((Std.Option.Some (Std.Wire.Value.String _)) ())
                      (_ (error (:mcp.params (interpolate "Expected string title in " (hole label))))))
                    (if (Std.Set.contains seen const_val)
                      (error (:mcp.params (interpolate "Duplicate enum option \"" (hole const_val) "\" in " (hole label))))
                      (set seen (Std.Set.add seen (Std.Clone.clone const_val))))))
                (_ (error (:mcp.params (interpolate "Expected option objects in " (hole label)))))))
            seen))
        (_ (error (:mcp.params (interpolate "Expected a non-empty option array for " (hole label)))))))

    (fn check_field_value ((name String) (rule FieldRule) (value Std.Wire.Value))
      (returns Unit) (effects) (errors (:mcp.params String))
      (match rule
        (FieldRule.BoolRule
          (if (Std.Bool.not (matches value (Std.Wire.Value.Bool _)))
            (error (:mcp.params (interpolate "Expected a boolean for field \"" (hole name) "\"")))))
        ((FieldRule.NumRule is_int min_opt max_opt)
          (match value
            ((Std.Wire.Value.Number raw)
              (do
                (if (Std.Option.is_none (parse_float raw))
                  (error (:mcp.params (interpolate "Expected a finite number for field \"" (hole name) "\""))))
                (if (&& is_int (Std.Bool.not (is_json_integer raw)))
                  (error (:mcp.params (interpolate "Expected an integer for field \"" (hole name) "\""))))
                (if (let (Std.Option.Some lo) min_opt)
                  (if (Std.Bool.not (num_le lo raw))
                    (error (:mcp.params (interpolate "Field \"" (hole name) "\" is below minimum")))))
                (if (let (Std.Option.Some hi) max_opt)
                  (if (Std.Bool.not (num_le raw hi))
                    (error (:mcp.params (interpolate "Field \"" (hole name) "\" exceeds maximum")))))))
            (_ (error (:mcp.params (interpolate "Expected a number for field \"" (hole name) "\""))))))
        ((FieldRule.StrRule min_opt max_opt fmt_opt)
          (match value
            ((Std.Wire.Value.String text)
              (do
                (let n (utf8_len text))
                (if (let (Std.Option.Some lo) min_opt)
                  (if (< n lo) (error (:mcp.params (interpolate "Field \"" (hole name) "\" is shorter than minLength")))))
                (if (let (Std.Option.Some hi) max_opt)
                  (if (> n hi) (error (:mcp.params (interpolate "Field \"" (hole name) "\" exceeds maxLength")))))
                (if (let (Std.Option.Some fmt) fmt_opt)
                  (if (Std.Bool.not (valid_format fmt text))
                    (error (:mcp.params (interpolate "Field \"" (hole name) "\" does not match format \"" (hole fmt) "\"")))))))
            (_ (error (:mcp.params (interpolate "Expected a string for field \"" (hole name) "\""))))))
        ((FieldRule.EnumRule allowed)
          (match value
            ((Std.Wire.Value.String text)
              (if (Std.Bool.not (Std.Set.contains allowed text))
                (error (:mcp.params (interpolate "Field \"" (hole name) "\" is not an allowed enum value")))))
            (_ (error (:mcp.params (interpolate "Expected a string enum value for field \"" (hole name) "\""))))))
        ((FieldRule.MultiEnumRule min_opt max_opt allowed)
          (match value
            ((Std.Wire.Value.Array items)
              (do
                (let count (Std.Array.len items))
                (if (let (Std.Option.Some lo) min_opt)
                  (if (< count lo) (error (:mcp.params (interpolate "Field \"" (hole name) "\" has fewer items than minItems")))))
                (if (let (Std.Option.Some hi) max_opt)
                  (if (> count hi) (error (:mcp.params (interpolate "Field \"" (hole name) "\" exceeds maxItems")))))
                (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
                (for (item items)
                  (match item
                    ((Std.Wire.Value.String text)
                      (do
                        (if (Std.Bool.not (Std.Set.contains allowed text))
                          (error (:mcp.params (interpolate "Field \"" (hole name) "\" contains an invalid enum value"))))
                        (if (Std.Set.contains seen text)
                          (error (:mcp.params (interpolate "Field \"" (hole name) "\" contains duplicate enum values"))))
                        (set seen (Std.Set.add seen (Std.Clone.clone text)))))
                    (_ (error (:mcp.params (interpolate "Expected string items for field \"" (hole name) "\""))))))))
            (_ (error (:mcp.params (interpolate "Expected an array for field \"" (hole name) "\""))))))))

    (fn opt_nonneg_int ((fields (Std.Map String Std.Wire.Value)) (key String) (ctx String))
      (returns (Std.Option Int)) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields key)
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some v) (Std.Option.Some (parse_nonneg_int v (++ ctx (++ "." key)))))))

    (fn opt_num_bound ((fields (Std.Map String Std.Wire.Value)) (key String) (ctx String))
      (returns (at (global) (Std.Option String))) (effects) (errors (:mcp.params String))
      (match (Std.Map.get fields key)
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some v) (Std.Option.Some (parse_number_bound v (++ ctx (++ "." key)))))))

    (fn parse_property ((name String) (schema Std.Wire.Value))
      (returns (at (global) FieldRule)) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match schema
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params (interpolate "Expected a schema object for property \"" (hole name) "\""))))))
        (let kind
          (match (Std.Map.get fields "type")
            ((Std.Option.Some (Std.Wire.Value.String t)) t)
            (_ (error (:mcp.params (interpolate "Expected string type for property \"" (hole name) "\""))))))
        (check_opt_string fields "title" name)
        (if (let (Std.Option.Some (Std.Wire.Value.String title)) (Std.Map.get fields "title"))
          (if (is_credential_tokens (tokenize_ident title) false)
            (error (:mcp.params
              (interpolate "Form elicitation must not collect sensitive credentials (property \""
                (hole name) "\"); use URL mode instead")))))
        (check_opt_string fields "description" name)
        (let rule
          (match kind
            ("boolean"
              (do
                (check_allowed_keys fields ["type" "title" "description" "default"] name)
                FieldRule.BoolRule))
            ((or "number" "integer")
              (do
                (check_allowed_keys fields ["type" "title" "description" "minimum" "maximum" "default"] name)
                (let min_opt (opt_num_bound fields "minimum" name))
                (let max_opt (opt_num_bound fields "maximum" name))
                (match (tuple min_opt max_opt)
                  ((tuple (Std.Option.Some lo) (Std.Option.Some hi))
                    (if (Std.Bool.not (num_le lo hi))
                      (error (:mcp.params (interpolate "Property \"" (hole name) "\" has minimum greater than maximum")))))
                  (_ ()))
                (FieldRule.NumRule (== kind "integer") min_opt max_opt)))
            ("string"
              (match (tuple (Std.Map.get fields "enum") (Std.Map.get fields "oneOf"))
                ((tuple (Std.Option.Some _) (Std.Option.Some _))
                  (error (:mcp.params (interpolate "Property \"" (hole name) "\" cannot specify both enum and oneOf"))))
                ((tuple (Std.Option.Some enum_val) Std.Option.None)
                  (do
                    (check_allowed_keys fields ["type" "title" "description" "enum" "enumNames" "default"] name)
                    (let allowed (parse_enum_strings enum_val (++ name ".enum")))
                    (if (let (Std.Option.Some names_val) (Std.Map.get fields "enumNames"))
                      (match (tuple enum_val names_val)
                        ((tuple (Std.Wire.Value.Array evs) (Std.Wire.Value.Array nvs))
                          (do
                            (if (!= (Std.Array.len evs) (Std.Array.len nvs))
                              (error (:mcp.params (interpolate "Property \"" (hole name) "\" enumNames length must match enum"))))
                            (for (nv nvs)
                              (if (Std.Bool.not (matches nv (Std.Wire.Value.String _)))
                                (error (:mcp.params (interpolate "Expected string items in " (hole name) ".enumNames")))))))
                        (_ (error (:mcp.params (interpolate "Expected an array for " (hole name) ".enumNames"))))))
                    (FieldRule.EnumRule allowed)))
                ((tuple Std.Option.None (Std.Option.Some one_of_val))
                  (do
                    (check_allowed_keys fields ["type" "title" "description" "oneOf" "default"] name)
                    (FieldRule.EnumRule (parse_titled_options one_of_val (++ name ".oneOf")))))
                ((tuple Std.Option.None Std.Option.None)
                  (do
                    (check_allowed_keys fields ["type" "title" "description" "minLength" "maxLength" "format" "default"] name)
                    (let min_opt (opt_nonneg_int fields "minLength" name))
                    (let max_opt (opt_nonneg_int fields "maxLength" name))
                    (match (tuple min_opt max_opt)
                      ((tuple (Std.Option.Some lo) (Std.Option.Some hi))
                        (if (> lo hi)
                          (error (:mcp.params (interpolate "Property \"" (hole name) "\" has minLength greater than maxLength")))))
                      (_ ()))
                    (let fmt_opt
                      (match (Std.Map.get fields "format")
                        (Std.Option.None Std.Option.None)
                        ((Std.Option.Some (Std.Wire.Value.String f))
                          (when (matches f (or "email" "uri" "date" "date-time")))
                          (Std.Option.Some (Std.Clone.clone f)))
                        (_ (error (:mcp.params (interpolate "Unsupported string format in property \"" (hole name) "\""))))))
                    (FieldRule.StrRule min_opt max_opt fmt_opt)))))
            ("array"
              (do
                (check_allowed_keys fields ["type" "title" "description" "minItems" "maxItems" "items" "default"] name)
                (let min_opt (opt_nonneg_int fields "minItems" name))
                (let max_opt (opt_nonneg_int fields "maxItems" name))
                (match (tuple min_opt max_opt)
                  ((tuple (Std.Option.Some lo) (Std.Option.Some hi))
                    (if (> lo hi)
                      (error (:mcp.params (interpolate "Property \"" (hole name) "\" has minItems greater than maxItems")))))
                  (_ ()))
                (let items_fields
                  (match (Std.Map.get fields "items")
                    ((Std.Option.Some (Std.Wire.Value.Object entries)) entries)
                    (_ (error (:mcp.params (interpolate "Expected an items object for array property \"" (hole name) "\""))))))
                (let allowed
                  (match (tuple (Std.Map.get items_fields "enum") (Std.Map.get items_fields "anyOf"))
                    ((tuple (Std.Option.Some enum_val) Std.Option.None)
                      (do
                        (check_allowed_keys items_fields ["type" "enum"] (++ name ".items"))
                        (if (!= (Std.Map.get items_fields "type") (Std.Option.Some (Std.Wire.Value.String "string")))
                          (error (:mcp.params (interpolate "Expected items.type \"string\" for property \"" (hole name) "\""))))
                        (parse_enum_strings enum_val (++ name ".items.enum"))))
                    ((tuple Std.Option.None (Std.Option.Some any_of_val))
                      (do
                        (check_allowed_keys items_fields ["anyOf"] (++ name ".items"))
                        (parse_titled_options any_of_val (++ name ".items.anyOf"))))
                    (_ (error (:mcp.params (interpolate "Array property \"" (hole name) "\" items must define either enum or anyOf"))))))
                (FieldRule.MultiEnumRule min_opt max_opt allowed)))
            (_ (error (:mcp.params (interpolate "Unsupported property type \"" (hole kind) "\" for \"" (hole name) "\""))))))
        (if (let (Std.Option.Some def_val) (Std.Map.get fields "default"))
          (check_field_value name rule def_val))
        rule))

    (fn parse_form_schema ((schema Std.Wire.Value))
      (returns (at (global) ParsedForm)) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match schema
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected an object for requestedSchema")))))
        (check_allowed_keys fields ["type" "properties" "required" "$schema" "title" "description" "additionalProperties"] "requestedSchema")
        (match (Std.Map.get fields "additionalProperties")
          ((or Std.Option.None (Std.Option.Some (Std.Wire.Value.Bool false))) ())
          (_ (error (:mcp.params "Only closed elicitation forms are supported"))))
        (if (!= (Std.Map.get fields "type") (Std.Option.Some (Std.Wire.Value.String "object")))
          (error (:mcp.params "Expected requestedSchema.type to be \"object\"")))
        (check_opt_string fields "$schema" "requestedSchema")
        (check_opt_string fields "title" "requestedSchema")
        (check_opt_string fields "description" "requestedSchema")
        (let raw_props
          (match (Std.Map.get fields "properties")
            ((Std.Option.Some (Std.Wire.Value.Object entries)) entries)
            (_ (error (:mcp.params "Expected an object for requestedSchema.properties")))))
        (let (mut parsed_fields) (type (at (global) (Std.Map String FieldRule))) (Std.Map.empty))
        (for (entry (Std.Map.entries raw_props))
          (let key (.key entry))
          (if (Std.String.is_empty key)
            (error (:mcp.params "Expected non-empty property names in requestedSchema.properties")))
          (if (is_credential_tokens (tokenize_ident key) false)
            (error (:mcp.params
              (interpolate "Form elicitation must not collect sensitive credentials (property \""
                (hole key) "\"); use URL mode instead"))))
          (let rule (parse_property key (.value entry)))
          (set parsed_fields (Std.Map.put parsed_fields (~key (Std.Clone.clone key)) (~value rule))))
        (let required
          (match (Std.Map.get fields "required")
            (Std.Option.None (Std.Array.empty))
            ((Std.Option.Some (Std.Wire.Value.Array items))
              (do
                (let out (type (Std.Array.Buf String)) (Std.Array.Buf.new (~capacity (Std.Array.len items))))
                (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
                (for (item items)
                  (match item
                    ((Std.Wire.Value.String req_name)
                      (do
                        (if (Std.Bool.not (Std.Map.contains parsed_fields req_name))
                          (error (:mcp.params (interpolate "Required field \"" (hole req_name) "\" is not defined in properties"))))
                        (if (Std.Set.contains seen req_name)
                          (error (:mcp.params (interpolate "Duplicate required field \"" (hole req_name) "\""))))
                        (set seen (Std.Set.add seen (Std.Clone.clone req_name)))
                        (Std.Array.Buf.push out (Std.Clone.clone req_name))))
                    (_ (error (:mcp.params "Expected string items in requestedSchema.required")))))
                (Std.Array.Buf.take out)))
            (_ (error (:mcp.params "Expected an array for requestedSchema.required")))))
        (ParsedForm .fields parsed_fields .required required)))

    (fn parse_params ((params Std.Wire.Value))
      (returns (at (global) ParsedParams)) (effects) (errors (:mcp.params String))
      (do
        (let fields
          (match params
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected an elicitation params object")))))
        (check_opt_meta fields)
        (match (Std.Map.get fields "message")
          ((Std.Option.Some (Std.Wire.Value.String msg))
            (if (Std.String.is_empty (Std.String.trim msg))
              (error (:mcp.params "Expected a non-empty elicitation message"))))
          (_ (error (:mcp.params "Expected a string elicitation message"))))
        (let mode
          (match (Std.Map.get fields "mode")
            (Std.Option.None "form")
            ((Std.Option.Some (Std.Wire.Value.String m)) m)
            (_ (error (:mcp.params "Expected elicitation mode to be \"form\" or \"url\"")))))
        (match mode
          ("form"
            (do
              (check_allowed_keys fields ["mode" "message" "requestedSchema" "_meta"] "form elicitation params")
              (match (Std.Map.get fields "requestedSchema")
                ((Std.Option.Some s) (ParsedParams.FormMode (parse_form_schema s)))
                (Std.Option.None (error (:mcp.params "Missing requestedSchema for form elicitation"))))))
          ("url"
            (do
              (check_allowed_keys fields ["mode" "message" "url" "_meta"] "URL elicitation params")
              (match (Std.Map.get fields "url")
                ((Std.Option.Some (Std.Wire.Value.String target))
                  (if (valid_url target)
                    ParsedParams.UrlMode
                    (error (:mcp.params "Expected a safe HTTPS or loopback HTTP URL without embedded credentials"))))
                (_ (error (:mcp.params "Expected a string url for URL elicitation"))))))
          (_ (error (:mcp.params "Expected elicitation mode to be \"form\" or \"url\""))))))

    ; --- Public API ---

    (fn is_url
      (doc "Return true when elicitation params explicitly select URL mode.")
      ((params Std.Wire.Value)) (returns Bool) (effects) (errors)
      (== (Std.Wire.Value.get params "mode") (Std.Option.Some (Std.Wire.Value.String "url"))))

    (fn check
      (doc "Validate MCP elicitation/create request parameters for form or URL mode.")
      ((params Std.Wire.Value)) (returns Unit) (effects) (errors (:mcp.params String))
      (do
        (let _ (parse_params params))
        ()))

    (fn check_result
      (doc "Validate an MCP elicitation/create result against validated request parameters.")
      ((params Std.Wire.Value) (result Std.Wire.Value))
      (returns Unit) (effects) (errors (:mcp.params String))
      (do
        (let parsed (parse_params params))
        (let fields
          (match result
            ((Std.Wire.Value.Object entries) entries)
            (_ (error (:mcp.params "Expected an elicitation result object")))))
        (check_allowed_keys fields ["action" "content" "_meta"] "elicitation result")
        (check_opt_meta fields)
        (let action
          (match (Std.Map.get fields "action")
            ((Std.Option.Some (Std.Wire.Value.String a)) a)
            (_ (error (:mcp.params "Expected a string action in elicitation result")))))
        (match action
          ((or "decline" "cancel")
            (if (Std.Map.contains fields "content")
              (error (:mcp.params "Declined or cancelled elicitation result must not include content"))))
          ("accept"
            (match parsed
              (ParsedParams.UrlMode
                (if (Std.Map.contains fields "content")
                  (error (:mcp.params "URL-mode elicitation result must not include content"))))
              ((ParsedParams.FormMode form_spec)
                (do
                  (let content
                    (match (Std.Map.get fields "content")
                      ((Std.Option.Some (Std.Wire.Value.Object entries)) entries)
                      (_ (error (:mcp.params "Accepted form elicitation result must include a content object")))))
                  (for (req (.required form_spec))
                    (if (Std.Bool.not (Std.Map.contains content req))
                      (error (:mcp.params (interpolate "Missing required field \"" (hole req) "\" in elicitation content")))))
                  (for (entry (Std.Map.entries content))
                    (let key (.key entry))
                    (match (Std.Map.get (.fields form_spec) key)
                      (Std.Option.None
                        (error (:mcp.params (interpolate "Unexpected field \"" (hole key) "\" in elicitation content"))))
                      ((Std.Option.Some rule)
                        (check_field_value key rule (.value entry)))))))))
          (_ (error (:mcp.params "Expected elicitation action to be \"accept\", \"decline\", or \"cancel\""))))))

    (fn form
      (doc "Build a form-mode elicitation/create params object.")
      ((message String) (schema Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "mode" (Std.Wire.Value.String "form"))
          (=> "message" (Std.Wire.Value.String (Std.Clone.clone message)))
          (=> "requestedSchema" (Std.Clone.clone schema)))))

    (fn url
      (doc "Build a URL-mode elicitation/create params object.")
      ((message String) (target String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "mode" (Std.Wire.Value.String "url"))
          (=> "message" (Std.Wire.Value.String (Std.Clone.clone message)))
          (=> "url" (Std.Wire.Value.String (Std.Clone.clone target))))))

    (fn accept
      (doc "Build an accepted form-mode elicitation result object carrying content.")
      ((content Std.Wire.Value))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object
        (Std.Map
          (=> "action" (Std.Wire.Value.String "accept"))
          (=> "content" (Std.Clone.clone content)))))

    (fn accept_url
      (doc "Build an accepted URL-mode elicitation result object without content.")
      ()
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map (=> "action" (Std.Wire.Value.String "accept")))))

    (fn decline
      (doc "Build a declined elicitation result object.")
      ()
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map (=> "action" (Std.Wire.Value.String "decline")))))

    (fn cancel
      (doc "Build a cancelled elicitation result object.")
      ()
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map (=> "action" (Std.Wire.Value.String "cancel")))))

    (fn schema
      (doc "Build a flat object requestedSchema with properties and optional required field names.")
      ((properties (Std.Map String Std.Wire.Value)) (?required (Std.Array String) (= (Std.Array.empty))))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let base
          (Std.Map
            (=> "type" (Std.Wire.Value.String "object"))
            (=> "properties" (Std.Wire.Value.Object (Std.Clone.clone properties)))))
        (if (Std.Array.is_empty required)
          (Std.Wire.Value.Object base)
          (do
            (let req_arr (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new (~capacity (Std.Array.len required))))
            (for (r required)
              (Std.Array.Buf.push req_arr (Std.Wire.Value.String (Std.Clone.clone r))))
            (Std.Wire.Value.Object
              (Std.Map.put base (~key "required") (~value (Std.Wire.Value.Array (Std.Array.Buf.take req_arr)))))))))))
