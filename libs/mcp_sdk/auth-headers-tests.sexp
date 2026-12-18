(add
  (module AuthHeadersTests
    (fn bearer_err ((headers (Std.Array Std.Http.Header))) (returns (Std.Option String)) (effects) (errors)
      (match (AuthHeaders.bearer headers)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn bearer_rejected ((headers (Std.Array Std.Http.Header))) (returns Bool) (effects) (errors)
      (match (bearer_err headers)
        ((Std.Option.Some msg) (Std.Bool.not (Std.String.is_empty msg)))
        (Std.Option.None false)))

    (fn challenge_err ((headers (Std.Array Std.Http.Header))) (returns (Std.Option String)) (effects) (errors)
      (match (AuthHeaders.challenge headers)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn challenge_rejected ((headers (Std.Array Std.Http.Header))) (returns Bool) (effects) (errors)
      (match (challenge_err headers)
        ((Std.Option.Some msg) (Std.Bool.not (Std.String.is_empty msg)))
        (Std.Option.None false)))

    (fn format_err ((ch AuthHeaders.Challenge)) (returns (Std.Option String)) (effects) (errors)
      (match (AuthHeaders.format ch)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn format_rejected ((ch AuthHeaders.Challenge)) (returns Bool) (effects) (errors)
      (match (format_err ch)
        ((Std.Option.Some msg) (Std.Bool.not (Std.String.is_empty msg)))
        (Std.Option.None false)))

    (fn scopes_err ((raw String)) (returns (Std.Option String)) (effects) (errors)
      (match (AuthHeaders.scopes raw)
        ((error (:mcp.auth msg)) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn scopes_rejected ((raw String)) (returns Bool) (effects) (errors)
      (match (scopes_err raw)
        ((Std.Option.Some msg) (Std.Bool.not (Std.String.is_empty msg)))
        (Std.Option.None false)))

    (fn invalid_utf8_bytes () (returns (at (global) Std.Bytes)) (effects) (errors)
      (do
        (let buf (Std.Bytes.Buf.new))
        (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int 255))
        (Std.Bytes.Buf.take buf)))

    (test "Challenge defaults, fields, and cloning"
      (let empty (AuthHeaders.Challenge))
      (#expect (== (.metadata empty) Std.Option.None))
      (#expect (== (.scopes empty) []))
      (#expect (== (.error empty) Std.Option.None))
      (#expect (== (Std.Clone.clone empty) empty))
      (let full
        (AuthHeaders.Challenge
          .metadata (Std.Option.Some "https://mcp.example.com/.well-known/oauth-protected-resource")
          .scopes ["files:read" "files:write"]
          .error (Std.Option.Some "insufficient_scope")))
      (#expect (== (Std.Clone.clone full) full))
      (#expect (== (.metadata full) (Std.Option.Some "https://mcp.example.com/.well-known/oauth-protected-resource")))
      (#expect (== (.scopes full) ["files:read" "files:write"]))
      (#expect (== (.error full) (Std.Option.Some "insufficient_scope"))))

    (test "valid_token enforces RFC 6750 b64token syntax"
      (for (good
        ["a"
         "0"
         "a="
         "a=="
         "a==="
         "abcDEF012-._~+/=="
         "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"])
        (#expect (AuthHeaders.valid_token good)))
      (for (bad
        [""
         "="
         "=="
         "=a"
         "a=b"
         "a==b"
         "abc def"
         "abc\tdef"
         "abc\r\n"
         "\"abc\""
         "abc:def"
         "abc,def"
         "abc;def"
         "abc!def"
         "héllo"])
        (#expect (Std.Bool.not (AuthHeaders.valid_token bad)))))

    (test "bearer parses single Authorization header and rejects malformed or duplicate headers"
      (#expect (== (AuthHeaders.bearer []) Std.Option.None))
      (#expect (== (AuthHeaders.bearer [(Std.Http.Header.text "Content-Type" "application/json")]) Std.Option.None))
      (#expect
        (== (AuthHeaders.bearer [(Std.Http.Header.text "Authorization" "Bearer eyJhbGciOiJIUzI1NiIs.abc.def==")])
          (Std.Option.Some "eyJhbGciOiJIUzI1NiIs.abc.def==")))
      (#expect
        (== (AuthHeaders.bearer [(Std.Http.Header.text "authorization" "bearer tok-1_2~3+/=")])
          (Std.Option.Some "tok-1_2~3+/=")))
      (#expect
        (== (AuthHeaders.bearer [(Std.Http.Header.text "AUTHORIZATION" "  BeArEr   tok123 \t ")])
          (Std.Option.Some "tok123")))
      (for (bad_headers
        [[(Std.Http.Header.text "Authorization" "")]
         [(Std.Http.Header.text "Authorization" "   ")]
         [(Std.Http.Header.text "Authorization" "Bearer")]
         [(Std.Http.Header.text "Authorization" "Bearer   ")]
         [(Std.Http.Header.text "Authorization" "Bearer\ttok123")]
         [(Std.Http.Header.text "Authorization" "Basic dXNlcjpwYXNz")]
         [(Std.Http.Header.text "Authorization" "Bearer tok1 tok2")]
         [(Std.Http.Header.text "Authorization" "Bearer tok1, Bearer tok2")]
         [(Std.Http.Header.text "Authorization" "Bearer \"tok1\"")]
         [(Std.Http.Header.text "Authorization" "Bearer ==")]
         [(Std.Http.Header.text "Authorization" "Bearer a=b")]
         [(Std.Http.Header.text "Authorization" "Bearer tok1\r\n")]
         [(Std.Http.Header.bytes "Authorization" (invalid_utf8_bytes))]
         [(Std.Http.Header.text "Authorization" "Bearer tok1")
          (Std.Http.Header.text "authorization" "Bearer tok2")]
         [(Std.Http.Header.text "Authorization" "Basic dXNlcjpwYXNz")
          (Std.Http.Header.text "Authorization" "Bearer tok2")]])
        (#expect (bearer_rejected bad_headers))))

    (test "valid_scope, scopes, union, and includes follow RFC 6749 scope set semantics"
      (for (good
        ["files:read"
         "mcp:tools/execute"
         "https://api.example.com/auth/read"
         "!"
         "#"
         "["
         "]"
         "~"
         "!#$%&'()*+,-./09:;<=>?@AZ[]^_`az{|}~"])
        (#expect (AuthHeaders.valid_scope good)))
      (for (bad
        [""
         " "
         "a b"
         "a\tb"
         "a\"b"
         "a\\b"
         "a\nb"
         "a\rb"
         "a\u{007f}b"
         "héllo"])
        (#expect (Std.Bool.not (AuthHeaders.valid_scope bad))))

      (#expect (== (AuthHeaders.scopes "files:read") ["files:read"]))
      (#expect (== (AuthHeaders.scopes "files:read files:write files:read") ["files:read" "files:write"]))
      (#expect (== (AuthHeaders.scopes "Read read") ["Read" "read"]))
      (for (bad ["" " " " files:read" "files:read " "files:read  files:write" "files:read\tfiles:write" "a \"b\"" "a \\b"])
        (#expect (scopes_rejected bad)))

      (#expect (== (AuthHeaders.union [] []) []))
      (#expect (== (AuthHeaders.union ["a" "b" "a"] ["b" "c" "a" "d" "c"]) ["a" "b" "c" "d"]))
      (#expect (== (AuthHeaders.union ["b" "a"] ["c" "a"]) ["b" "a" "c"]))

      (#expect (AuthHeaders.includes [] []))
      (#expect (AuthHeaders.includes ["a" "b"] []))
      (#expect (AuthHeaders.includes ["a" "b" "c"] ["c" "a"]))
      (#expect (Std.Bool.not (AuthHeaders.includes ["a"] ["a" "b"])))
      (#expect (Std.Bool.not (AuthHeaders.includes ["files:Read"] ["files:read"]))))

    (test "challenge parses MCP Bearer challenges across multiple headers, schemes, quotes, and commas"
      (#expect (== (AuthHeaders.challenge []) Std.Option.None))
      (#expect (== (AuthHeaders.challenge [(Std.Http.Header.text "WWW-Authenticate" "Basic realm=\"Example\"")]) Std.Option.None))
      (#expect
        (== (AuthHeaders.challenge
              [(Std.Http.Header.text "WWW-Authenticate"
                 "Newauth realm=\"apps\", type=1, title=\"Login to \\\"apps\\\"\", Basic realm=\"simple\"")])
          Std.Option.None))

      (let c401
        (AuthHeaders.challenge
          [(Std.Http.Header.text "WWW-Authenticate"
             "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", scope=\"files:read\"")]))
      (#expect
        (== c401
          (Std.Option.Some
            (AuthHeaders.Challenge
              .metadata (Std.Option.Some "https://mcp.example.com/.well-known/oauth-protected-resource")
              .scopes ["files:read"]))))

      (let c403
        (AuthHeaders.challenge
          [(Std.Http.Header.text "www-authenticate"
             "bearer error=\"insufficient_scope\", scope=\"files:write files:read files:write\", resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", error_description=\"File \\\"write\\\", permission required\"")]))
      (#expect
        (== c403
          (Std.Option.Some
            (AuthHeaders.Challenge
              .metadata (Std.Option.Some "https://mcp.example.com/.well-known/oauth-protected-resource")
              .scopes ["files:write" "files:read"]
              .error (Std.Option.Some "insufficient_scope")))))

      (let multi_headers
        (AuthHeaders.challenge
          [(Std.Http.Header.text "WWW-Authenticate" "Basic realm=\"Area 1, \\\"quoted\\\"\"")
           (Std.Http.Header.text "WWW-Authenticate"
             "Bearer RESOURCE_METADATA = \"https://mcp.example.com/a,b\" , ERROR = invalid_token , SCOPE = read")
           (Std.Http.Header.text "WWW-Authenticate" "Negotiate YIIabc==")]))
      (#expect
        (== multi_headers
          (Std.Option.Some
            (AuthHeaders.Challenge
              .metadata (Std.Option.Some "https://mcp.example.com/a,b")
              .scopes ["read"]
              .error (Std.Option.Some "invalid_token")))))

      (let combined
        (AuthHeaders.challenge
          [(Std.Http.Header.text "WWW-Authenticate"
             "Basic realm=\"fake, trailing \\\\\", Negotiate YII==, Bearer resource_metadata=\"https:\\/\\/mcp.example.com\\/meta\", realm=\"MCP Café\", Digest realm=\"other\", scope=\"ignored\"")]))
      (#expect
        (== combined
          (Std.Option.Some
            (AuthHeaders.Challenge
              .metadata (Std.Option.Some "https://mcp.example.com/meta")))))

      (let escaped_fake_bearer
        (AuthHeaders.challenge
          [(Std.Http.Header.text "WWW-Authenticate"
             "Basic realm=\"fake, Bearer scope=\\\"evil\\\"\", Bearer scope=\"files:read\"")]))
      (#expect
        (== escaped_fake_bearer
          (Std.Option.Some
            (AuthHeaders.Challenge .scopes ["files:read"]))))

      (#expect
        (== (AuthHeaders.challenge [(Std.Http.Header.text "WWW-Authenticate" "Basic realm=\"a\", Bearer")])
          (Std.Option.Some (AuthHeaders.Challenge))))
      (#expect
        (== (AuthHeaders.challenge [(Std.Http.Header.text "WWW-Authenticate" "Bearer, Basic realm=\"a\"")])
          (Std.Option.Some (AuthHeaders.Challenge))))
      (#expect
        (== (AuthHeaders.challenge [(Std.Http.Header.text "WWW-Authenticate" "Bearer   ")])
          (Std.Option.Some (AuthHeaders.Challenge)))))

    (test "challenge rejects duplicate fields, ambiguous Bearer challenges, and malformed syntax"
      (for (bad
        [[(Std.Http.Header.text "WWW-Authenticate" "")]
         [(Std.Http.Header.text "WWW-Authenticate" "   ")]
         [(Std.Http.Header.text "WWW-Authenticate" ",")]
         [(Std.Http.Header.text "WWW-Authenticate" ", Bearer")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer,")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\",")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\", , error=\"invalid_token\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\" error=\"invalid_token\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer\tscope=\"a\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer token68value==")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer =\"a\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"unterminated")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer realm=\"dangling\\")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer realm=\"bad\r\nline\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer realm=\"bad\\\nline\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer realm=\"bad\u{0000}nul\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer realm=\"bad\u{007f}del\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer , scope=\"a\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Basic , realm = \"a\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\", foo=")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a  b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer resource_metadata=\"\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer resource_metadata=\"https://example.com/a b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer resource_metadata=\"https://example.com/a\\\"b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer resource_metadata=https://example.com/meta")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer error=\"\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer error=\"bad error\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\", scope=\"b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer resource_metadata=\"https://a\", RESOURCE_METADATA=\"https://b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer error=\"a\", ERROR=\"a\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer realm=\"a\", REALM=\"b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Basic realm=\"a\", realm=\"b\", Bearer scope=\"read\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\", Bearer scope=\"b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer, Bearer")]
         [(Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\"")
          (Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"b\"")]
         [(Std.Http.Header.text "WWW-Authenticate" "Basic realm=\"unterminated")
          (Std.Http.Header.text "WWW-Authenticate" "Bearer scope=\"a\"")]
         [(Std.Http.Header.bytes "WWW-Authenticate" (invalid_utf8_bytes))]])
        (#expect (challenge_rejected bad))))

    (test "format emits safe Bearer challenges, roundtrips, and rejects injection or empty scopes"
      (#expect (== (AuthHeaders.format (AuthHeaders.Challenge)) "Bearer"))
      (let formatted
        (AuthHeaders.format
          (AuthHeaders.Challenge
            .metadata (Std.Option.Some "https://mcp.example.com/.well-known/oauth-protected-resource")
            .scopes ["files:read" "files:write" "files:read"]
            .error (Std.Option.Some "insufficient_scope"))))
      (#expect
        (== formatted
          "Bearer resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\", scope=\"files:read files:write\", error=\"insufficient_scope\""))
      (#expect
        (== (AuthHeaders.challenge [(Std.Http.Header.text "WWW-Authenticate" formatted)])
          (Std.Option.Some
            (AuthHeaders.Challenge
              .metadata (Std.Option.Some "https://mcp.example.com/.well-known/oauth-protected-resource")
              .scopes ["files:read" "files:write"]
              .error (Std.Option.Some "insufficient_scope")))))

      (let no_scope (AuthHeaders.format (AuthHeaders.Challenge .error (Std.Option.Some "invalid_token"))))
      (#expect (== no_scope "Bearer error=\"invalid_token\""))
      (#expect (Std.Bool.not (Std.String.contains no_scope (~needle "scope="))))

      (for (bad
        [(AuthHeaders.Challenge .scopes [""])
         (AuthHeaders.Challenge .scopes ["files:read" ""])
         (AuthHeaders.Challenge .scopes ["files read"])
         (AuthHeaders.Challenge .scopes ["a\",error=\"x"])
         (AuthHeaders.Challenge .scopes ["a\\b"])
         (AuthHeaders.Challenge .scopes ["a\r\nX-Evil: 1"])
         (AuthHeaders.Challenge .metadata (Std.Option.Some ""))
         (AuthHeaders.Challenge .metadata (Std.Option.Some "https://x\", scope=\"admin"))
         (AuthHeaders.Challenge .metadata (Std.Option.Some "https://x\\y"))
         (AuthHeaders.Challenge .metadata (Std.Option.Some "https://x\r\nX-Evil: 1"))
         (AuthHeaders.Challenge .metadata (Std.Option.Some "https://x y"))
         (AuthHeaders.Challenge .error (Std.Option.Some ""))
         (AuthHeaders.Challenge .error (Std.Option.Some "bad error"))
         (AuthHeaders.Challenge .error (Std.Option.Some "invalid_token\", scope=\"admin"))
         (AuthHeaders.Challenge .error (Std.Option.Some "invalid_token\r\nX-Evil: 1"))])
        (#expect (format_rejected bad))))

    (test "error messages never include user data or secrets"
      (let secret "SECRET_MARKER_98765")
      (match (bearer_err [(Std.Http.Header.text "Authorization" (++ "Bearer bad " secret))])
        ((Std.Option.Some msg) (#expect (Std.Bool.not (Std.String.contains msg (~needle secret)))))
        (Std.Option.None (#expect false)))
      (match (bearer_err [(Std.Http.Header.text "Authorization" (++ "Basic " secret))])
        ((Std.Option.Some msg) (#expect (Std.Bool.not (Std.String.contains msg (~needle secret)))))
        (Std.Option.None (#expect false)))
      (match (challenge_err [(Std.Http.Header.text "WWW-Authenticate" (interpolate "Bearer resource_metadata=\"" (hole secret) " bad\""))])
        ((Std.Option.Some msg) (#expect (Std.Bool.not (Std.String.contains msg (~needle secret)))))
        (Std.Option.None (#expect false)))
      (match (format_err (AuthHeaders.Challenge .metadata (Std.Option.Some (++ secret " bad"))))
        ((Std.Option.Some msg) (#expect (Std.Bool.not (Std.String.contains msg (~needle secret)))))
        (Std.Option.None (#expect false)))
      (match (scopes_err (++ secret " \"bad\""))
        ((Std.Option.Some msg) (#expect (Std.Bool.not (Std.String.contains msg (~needle secret)))))
        (Std.Option.None (#expect false))))))
