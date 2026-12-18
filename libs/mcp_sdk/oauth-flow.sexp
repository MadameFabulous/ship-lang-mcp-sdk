(mount Std)

(add
  (module OAuthFlow
    (doc "Native OAuth 2.1 authorization code + PKCE S256 client flow codecs with RFC 8707 resource indicators and RFC 9207 issuer verification.")

    (type Client
      (doc "OAuth 2.1 client credentials and token endpoint authentication method.")
      (record
        (.id String)
        (.secret (Std.Option String) (= Std.Option.None))
        (.method String (= "none"))))

    (module (behavior derived (Std.Clone Client)))

    (type Pending
      (doc "Single-use pending OAuth 2.1 authorization code request state.")
      (meta (derive None))
      (record
        (.url String)
        (.state String)
        (.verifier String)
        (.issuer String)
        (.iss Bool)
        (.redirect String)
        (.resource String)
        (.scopes (Std.Array String))
        (.client Client)
        (.used (mut Bool) (= false))))

    (type Form
      (doc "Encoded application/x-www-form-urlencoded token request body and optional Basic Authorization header.")
      (record
        (.body Std.Bytes)
        (.authorization (Std.Option String) (= Std.Option.None))))

    (module (behavior derived (Std.Clone Form)))

    (type Tokens
      (doc "Validated OAuth 2.1 Bearer token response.")
      (record
        (.access String)
        (.refresh (Std.Option String) (= Std.Option.None))
        (.expires_in (Std.Option Int) (= Std.Option.None))
        (.scopes (Std.Array String) (= (Std.Array.empty)))))

    (module (behavior derived (Std.Clone Tokens)))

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

    (fn slice_range ((text String) (start Int) (end Int))
      (returns (at (global) String)) (effects) (errors)
      (if (>= start end)
        ""
        (Std.Clone.clone
          (Std.String.Slice.take_bytes
            (Std.String.Slice.drop_bytes text (~count start))
            (~count (- end start))))))

    (fn validate_client ((client Client))
      (returns Unit) (effects) (errors (:mcp.auth String))
      (do
        (if (Std.Bool.not (valid_vschar_nonempty (.id client)))
          (error (:mcp.auth "Invalid OAuth client identifier")))
        (match (.method client)
          ("none"
            (match (.secret client)
              (Std.Option.None ())
              ((Std.Option.Some _)
                (error (:mcp.auth "Public OAuth client must not provide a client secret")))))
          ((or "client_secret_basic" "client_secret_post")
            (match (.secret client)
              (Std.Option.None
                (error (:mcp.auth "Confidential OAuth client requires a client secret")))
              ((Std.Option.Some secret)
                (if (Std.Bool.not (valid_vschar_nonempty secret))
                  (error (:mcp.auth "Invalid OAuth client secret"))))))
          (_ (error (:mcp.auth "Unsupported OAuth client authentication method"))))))

    (fn validate_scopes ((scopes (Std.Array String)))
      (returns (at (global) (Std.Array String))) (effects) (errors (:mcp.auth String))
      (do
        (for (item scopes)
          (if (Std.Bool.not (AuthHeaders.valid_scope item))
            (error (:mcp.auth "Invalid OAuth scope"))))
        (AuthHeaders.union scopes [])))

    (fn parse_uri_no_fragment ((raw String) (msg String))
      (returns (at (global) Std.Url.Uri)) (effects) (errors (:mcp.auth String))
      (do
        (let parsed
          (match (Std.Url.Uri.parse raw)
            (u u)
            ((error (:invalid_uri _)) (error (:mcp.auth (Std.Clone.clone msg))))))
        (if (Std.Option.is_some (Std.Url.Uri.fragment parsed))
          (error (:mcp.auth (Std.Clone.clone msg))))
        parsed))

    (fn parse_issuer_uri ((raw String))
      (returns (at (global) Std.Url.Uri)) (effects) (errors (:mcp.auth String))
      (do
        (let parsed (parse_uri_no_fragment raw "Invalid OAuth issuer identifier"))
        (if (|| (Std.Bool.not (Std.Url.Uri.has_authority parsed))
                (Std.Option.is_some (Std.Url.Uri.query parsed)))
          (error (:mcp.auth "Invalid OAuth issuer identifier")))
        parsed))

    (fn parse_query_map ((raw_query String) (dup_msg String) (bad_msg String))
      (returns (at (global) (Std.Map String String))) (effects) (errors (:mcp.auth String))
      (do
        (let entries
          (match (Std.Url.decode_query raw_query)
            (es es)
            ((error :bad_encoding) (error (:mcp.auth (Std.Clone.clone bad_msg))))))
        (let out (type (Std.Map.Buf String String)) (Std.Map.Buf.new))
        (for (entry entries)
          (if (Std.Map.Buf.contains out (.key entry))
            (error (:mcp.auth (Std.Clone.clone dup_msg))))
          (Std.Map.Buf.put
            out
            (~key (Std.Clone.clone (.key entry)))
            (~value (Std.Clone.clone (.value entry)))))
        (Std.Map.Buf.take out)))

    (fn is_auth_request_param ((name String)) (returns Bool) (effects) (errors)
      (matches name
        (or "response_type" "client_id" "redirect_uri" "state"
            "code_challenge" "code_challenge_method" "resource" "scope")))

    (fn is_callback_param ((name String)) (returns Bool) (effects) (errors)
      (matches name
        (or "code" "state" "iss" "error" "error_description" "error_uri")))

    (type ParsedRedirect
      (record
        (.uri Std.Url.Uri)
        (.query (Std.Map String String))))

    (fn parse_redirect_uri ((raw String))
      (returns (at (global) ParsedRedirect))
      (effects) (errors (:mcp.auth String))
      (do
        (let parsed (parse_uri_no_fragment raw "Invalid OAuth redirect URI"))
        (let query_map
          (match (Std.Url.Uri.query parsed)
            (Std.Option.None (Std.Map.empty))
            ((Std.Option.Some q)
              (do
                (let m
                  (parse_query_map
                    q
                    "Duplicate query parameter in OAuth redirect URI"
                    "Invalid query encoding in OAuth redirect URI"))
                (for (k (Std.Map.keys m))
                  (if (is_callback_param k)
                    (error (:mcp.auth "OAuth redirect URI query collides with callback parameters"))))
                m))))
        (ParsedRedirect .uri parsed .query query_map)))

    (fn append_query_safely ((base String) (uri Std.Url.Uri) (encoded String))
      (returns (at (global) String)) (effects) (errors)
      (if (< (.query_start uri) 0)
        (interpolate (hole base) "?" (hole encoded))
        (if (|| (== (.query_start uri) (Std.String.byte_len base))
                (Std.String.ends_with base (~suffix "&")))
          (interpolate (hole base) (hole encoded))
          (interpolate (hole base) "&" (hole encoded)))))

    (fn basic_authorization ((id String) (secret String))
      (returns (at (global) String)) (effects) (errors)
      (do
        (let encoded_id (Std.Url.percent_encode id))
        (let encoded_secret (Std.Url.percent_encode secret))
        (let raw (interpolate (hole encoded_id) ":" (hole encoded_secret)))
        (interpolate "Basic " (hole (Std.Wire.Base64.encode (Std.String.to_bytes raw))))))

    (fn apply_client_auth
      ((client Client) (params (Std.Array.Buf (Std.Entry String String))))
      (returns (at (global) (Std.Option String))) (effects) (errors (:mcp.auth String))
      (do
        (validate_client client)
        (match (.method client)
          ("none"
            (do
              (Std.Array.Buf.push
                params
                (Std.Entry .key "client_id" .value (Std.Clone.clone (.id client))))
              Std.Option.None))
          ("client_secret_basic"
            (match (.secret client)
              ((Std.Option.Some secret)
                (Std.Option.Some (basic_authorization (.id client) secret)))
              (Std.Option.None
                (error (:mcp.auth "Confidential OAuth client requires a client secret")))))
          ("client_secret_post"
            (match (.secret client)
              ((Std.Option.Some secret)
                (do
                  (Std.Array.Buf.push
                    params
                    (Std.Entry .key "client_id" .value (Std.Clone.clone (.id client))))
                  (Std.Array.Buf.push
                    params
                    (Std.Entry .key "client_secret" .value (Std.Clone.clone secret)))
                  Std.Option.None))
              (Std.Option.None
                (error (:mcp.auth "Confidential OAuth client requires a client secret")))))
          (_ (error (:mcp.auth "Unsupported OAuth client authentication method"))))))

    (fn parse_positive_int ((raw String)) (returns (Std.Option Int)) (effects) (errors)
      (do
        (let bytes (Std.String.to_bytes raw))
        (if (&& (>= (Std.Wire.NumberScan.valid_len bytes) 0)
                (Std.Wire.NumberScan.is_integer bytes))
          (match (Std.Wire.NumberScan.parse_int bytes)
            ((Std.Option.Some n) (if (> n 0) (Std.Option.Some n) Std.Option.None))
            (Std.Option.None Std.Option.None))
          Std.Option.None)))

    (fn begin
      (doc "Start an OAuth 2.1 authorization code request with CSPRNG state, PKCE S256, RFC 8707 resource, and optional scopes.")
      ((endpoint String) (issuer String) (iss Bool) (client Client)
        (redirect String) (resource String) (scopes (Std.Array String)))
      (returns (at (global) Pending))
      (effects Std.Crypto.Random.Service)
      (errors (:mcp.auth String))
      (do
        (let ep_uri (parse_uri_no_fragment endpoint "Invalid OAuth authorization endpoint"))
        (if (Std.Bool.not (Std.Url.Uri.has_authority ep_uri))
          (error (:mcp.auth "Invalid OAuth authorization endpoint")))
        (match (Std.Url.Uri.query ep_uri)
          (Std.Option.None ())
          ((Std.Option.Some q)
            (do
              (let ep_params
                (parse_query_map
                  q
                  "Duplicate query parameter in OAuth authorization endpoint"
                  "Invalid query encoding in OAuth authorization endpoint"))
              (for (k (Std.Map.keys ep_params))
                (if (is_auth_request_param k)
                  (error (:mcp.auth "OAuth authorization endpoint query collides with request parameters")))))))
        (let _iss_uri (parse_issuer_uri issuer))
        (validate_client client)
        (let _redir (parse_redirect_uri redirect))
        (let _res_uri (parse_uri_no_fragment resource "Invalid OAuth resource identifier"))
        (let clean_scopes (validate_scopes scopes))
        (let state (Std.Wire.Base64.encode_url (Std.Crypto.Random.Service.bytes 32)))
        (let pkce (Std.OAuth.Pkce.generate))
        (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
        (Std.Array.Buf.push params (Std.Entry .key "response_type" .value "code"))
        (Std.Array.Buf.push params (Std.Entry .key "client_id" .value (Std.Clone.clone (.id client))))
        (Std.Array.Buf.push params (Std.Entry .key "redirect_uri" .value (Std.Clone.clone redirect)))
        (Std.Array.Buf.push params (Std.Entry .key "code_challenge" .value (Std.Clone.clone (.challenge pkce))))
        (Std.Array.Buf.push params (Std.Entry .key "code_challenge_method" .value (Std.Clone.clone (.method pkce))))
        (Std.Array.Buf.push params (Std.Entry .key "state" .value (Std.Clone.clone state)))
        (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone resource)))
        (if (Std.Bool.not (Std.Array.is_empty clean_scopes))
          (Std.Array.Buf.push
            params
            (Std.Entry .key "scope" .value (Std.String.join clean_scopes (~sep " ")))))
        (let encoded (Std.Url.encode_query (Std.Array.Buf.take params)))
        (let full_url (append_query_safely endpoint ep_uri encoded))
        (Pending
          .url full_url
          .state state
          .verifier (.verifier pkce)
          .issuer (Std.Clone.clone issuer)
          .iss iss
          .redirect (Std.Clone.clone redirect)
          .resource (Std.Clone.clone resource)
          .scopes clean_scopes
          .client (Std.Clone.clone client)
          .used false)))

    (fn exchange
      (doc "Consume a single-use Pending request, verify the full callback URI, state, and RFC 9207 issuer, and encode the authorization_code token POST form.")
      ((pending (at (global) Pending)) (callback String))
      (returns (at (global) Form))
      (effects)
      (errors (:mcp.auth String))
      (do
        (if (.used pending)
          (error (:mcp.auth "OAuth authorization request was already consumed")))
        (set (.used pending) true)
        (validate_client (.client pending))
        (if (Std.Bool.not (valid_vschar_nonempty (.state pending)))
          (error (:mcp.auth "Invalid pending OAuth state")))
        (if (Std.Bool.not (valid_vschar_nonempty (.verifier pending)))
          (error (:mcp.auth "Invalid pending PKCE verifier")))
        (let _iss_uri (parse_issuer_uri (.issuer pending)))
        (let _res_uri (parse_uri_no_fragment (.resource pending) "Invalid OAuth resource identifier"))
        (let _scopes (validate_scopes (.scopes pending)))
        (let redir (parse_redirect_uri (.redirect pending)))
        (let redir_uri (.uri redir))
        (let redir_query (.query redir))
        (let cb_uri
          (match (Std.Url.Uri.parse callback)
            (u u)
            ((error (:invalid_uri _)) (error (:mcp.auth "Invalid OAuth callback URI")))))
        (if (Std.Option.is_some (Std.Url.Uri.fragment cb_uri))
          (error (:mcp.auth "OAuth callback URI must not contain a fragment")))
        (let expected_base (slice_range (.redirect pending) 0 (.path_end redir_uri)))
        (let actual_base (slice_range callback 0 (.path_end cb_uri)))
        (if (Std.Bool.not (Std.Equality.equal actual_base expected_base))
          (error (:mcp.auth "OAuth callback URI does not match redirect URI")))
        (let raw_query
          (match (Std.Url.Uri.query cb_uri)
            ((Std.Option.Some q) q)
            (Std.Option.None (error (:mcp.auth "OAuth callback missing query parameters")))))
        (let cb_params
          (parse_query_map
            raw_query
            "Duplicate query parameter in OAuth callback"
            "Invalid query encoding in OAuth callback"))
        (for (entry (Std.Map.entries redir_query))
          (match (Std.Map.get cb_params (.key entry))
            ((Std.Option.Some actual)
              (if (Std.Bool.not (Std.Equality.equal actual (.value entry)))
                (error (:mcp.auth "OAuth callback URI does not match redirect URI"))))
            (Std.Option.None
              (error (:mcp.auth "OAuth callback URI does not match redirect URI")))))
        ; RFC 9207 Section 2.4 issuer validation applies to both success and error responses.
        (match (Std.Map.get cb_params "iss")
          ((Std.Option.Some cb_iss)
            (if (Std.Bool.not (Std.Equality.equal cb_iss (.issuer pending)))
              (error (:mcp.auth "OAuth callback issuer mismatch"))))
          (Std.Option.None
            (if (.iss pending)
              (error (:mcp.auth "OAuth callback missing required issuer parameter")))))
        (match (Std.Map.get cb_params "state")
          (Std.Option.None
            (error (:mcp.auth "OAuth callback missing state parameter")))
          ((Std.Option.Some cb_state)
            (if (Std.Bool.not (Std.Crypto.ct_equal cb_state (.state pending)))
              (error (:mcp.auth "OAuth callback state mismatch")))))
        (if (Std.Option.is_some (Std.Map.get cb_params "error"))
          (error (:mcp.auth "OAuth authorization server returned an error")))
        (let code
          (match (Std.Map.get cb_params "code")
            (Std.Option.None
              (error (:mcp.auth "OAuth callback missing authorization code")))
            ((Std.Option.Some raw_code)
              (if (valid_vschar_nonempty raw_code)
                (Std.Clone.clone raw_code)
                (error (:mcp.auth "Invalid OAuth authorization code"))))))
        (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
        (Std.Array.Buf.push params (Std.Entry .key "grant_type" .value "authorization_code"))
        (Std.Array.Buf.push params (Std.Entry .key "code" .value code))
        (Std.Array.Buf.push params (Std.Entry .key "redirect_uri" .value (Std.Clone.clone (.redirect pending))))
        (Std.Array.Buf.push params (Std.Entry .key "code_verifier" .value (Std.Clone.clone (.verifier pending))))
        (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone (.resource pending))))
        (let auth_header (apply_client_auth (.client pending) params))
        (let body (Std.String.to_bytes (Std.Url.encode_query (Std.Array.Buf.take params))))
        (Form .body body .authorization auth_header)))

    (fn refresh
      (doc "Encode an OAuth 2.1 refresh_token POST form with RFC 8707 resource, optional scopes, and client authentication.")
      ((client Client) (resource String) (token String) (scopes (Std.Array String)))
      (returns (at (global) Form))
      (effects)
      (errors (:mcp.auth String))
      (do
        (validate_client client)
        (let _res_uri (parse_uri_no_fragment resource "Invalid OAuth resource identifier"))
        (if (Std.Bool.not (valid_vschar_nonempty token))
          (error (:mcp.auth "Invalid OAuth refresh token")))
        (let clean_scopes (validate_scopes scopes))
        (let params (type (Std.Array.Buf (Std.Entry String String))) (Std.Array.Buf.new))
        (Std.Array.Buf.push params (Std.Entry .key "grant_type" .value "refresh_token"))
        (Std.Array.Buf.push params (Std.Entry .key "refresh_token" .value (Std.Clone.clone token)))
        (Std.Array.Buf.push params (Std.Entry .key "resource" .value (Std.Clone.clone resource)))
        (if (Std.Bool.not (Std.Array.is_empty clean_scopes))
          (Std.Array.Buf.push
            params
            (Std.Entry .key "scope" .value (Std.String.join clean_scopes (~sep " ")))))
        (let auth_header (apply_client_auth client params))
        (let body (Std.String.to_bytes (Std.Url.encode_query (Std.Array.Buf.take params))))
        (Form .body body .authorization auth_header)))

    (fn tokens
      (doc "Require the negotiated access token type, including for refresh responses.")
      ((raw Std.Wire.Value) (?dpop Bool (= false)))
      (returns (at (global) Tokens))
      (effects)
      (errors (:mcp.auth String))
      (match raw
        ((Std.Wire.Value.Object entries)
          (do
            (if (Std.Option.is_some (Std.Map.get entries "error"))
              (error (:mcp.auth "OAuth token endpoint returned an error")))
            (match (Std.Map.get entries "token_type")
              ((Std.Option.Some (Std.Wire.Value.String token_type))
                (if (Std.Bool.not (Std.String.eq_ignore_ascii_case token_type (if dpop "DPoP" "Bearer")))
                  (error (:mcp.auth "Unexpected OAuth token_type"))))
              (_ (error (:mcp.auth "Unexpected OAuth token_type"))))
            (let access
              (match (Std.Map.get entries "access_token")
                ((Std.Option.Some (Std.Wire.Value.String at))
                  (if (AuthHeaders.valid_token at)
                    (Std.Clone.clone at)
                    (error (:mcp.auth "Invalid or missing access_token in OAuth token response"))))
                (_ (error (:mcp.auth "Invalid or missing access_token in OAuth token response")))))
            (let refresh_opt
              (match (Std.Map.get entries "refresh_token")
                (Std.Option.None Std.Option.None)
                ((Std.Option.Some (Std.Wire.Value.String rt))
                  (if (valid_vschar_nonempty rt)
                    (Std.Option.Some (Std.Clone.clone rt))
                    (error (:mcp.auth "Invalid refresh_token in OAuth token response"))))
                ((Std.Option.Some _)
                  (error (:mcp.auth "Invalid refresh_token in OAuth token response")))))
            (let expires_opt
              (match (Std.Map.get entries "expires_in")
                (Std.Option.None Std.Option.None)
                ((Std.Option.Some (Std.Wire.Value.Number text))
                  (match (parse_positive_int text)
                    ((Std.Option.Some secs) (Std.Option.Some secs))
                    (Std.Option.None
                      (error (:mcp.auth "Invalid expires_in in OAuth token response")))))
                ((Std.Option.Some _)
                  (error (:mcp.auth "Invalid expires_in in OAuth token response")))))
            (let parsed_scopes
              (match (Std.Map.get entries "scope")
                (Std.Option.None (Std.Array.empty))
                ((Std.Option.Some (Std.Wire.Value.String raw_scope))
                  (match (AuthHeaders.scopes raw_scope)
                    (list list)
                    ((error (:mcp.auth _))
                      (error (:mcp.auth "Invalid scope in OAuth token response")))))
                ((Std.Option.Some _)
                  (error (:mcp.auth "Invalid scope in OAuth token response")))))
            (Tokens
              .access access
              .refresh refresh_opt
              .expires_in expires_opt
              .scopes parsed_scopes)))
        (_ (error (:mcp.auth "OAuth token response must be a JSON object")))))))
