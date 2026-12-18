(add
  (module ElicitationTests
    (fn parse_json ((raw String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.parse raw)
        (v v)
        ((error _) (Std.Defect.panic (++ "Invalid test JSON: " raw)))))

    (fn must_check ((params Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Elicitation.check params)
        ((error (:mcp.params _)) false)
        (_ true)))

    (fn check_rejected ((params Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Elicitation.check params)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn must_result ((params Std.Wire.Value) (result Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Elicitation.check_result params result)
        ((error (:mcp.params _)) false)
        (_ true)))

    (fn result_rejected ((params Std.Wire.Value) (result Std.Wire.Value)) (returns Bool) (effects) (errors)
      (match (Elicitation.check_result params result)
        ((error (:mcp.params msg)) (Std.Bool.not (Std.String.is_empty msg)))
        (_ false)))

    (fn form_with_prop ((prop_name String) (prop_json String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Elicitation.form "Provide input"
        (Elicitation.schema (Std.Map (=> (Std.Clone.clone prop_name) (parse_json prop_json))))))

    (test "builders emit canonical params and result objects and is_url discriminates modes"
      (let schema (Elicitation.schema (Std.Map (=> "name" (parse_json "{\"type\":\"string\"}"))) (~required ["name"])))
      (let form_p (Elicitation.form "Enter name" schema))
      (#expect (Std.Bool.not (Elicitation.is_url form_p)))
      (#expect (== (Std.Wire.Value.get form_p "mode") (Std.Option.Some (Std.Wire.Value.String "form"))))
      (#expect (== (Std.Wire.Value.get form_p "message") (Std.Option.Some (Std.Wire.Value.String "Enter name"))))
      (#expect (== (Std.Wire.Value.get form_p "requestedSchema") (Std.Option.Some schema)))
      (#expect (must_check form_p))

      (let url_p (Elicitation.url "Connect account" "https://mcp.example.com/ui/connect"))
      (#expect (Elicitation.is_url url_p))
      (#expect (== (Std.Wire.Value.get url_p "mode") (Std.Option.Some (Std.Wire.Value.String "url"))))
      (#expect (== (Std.Wire.Value.get url_p "url") (Std.Option.Some (Std.Wire.Value.String "https://mcp.example.com/ui/connect"))))
      (#expect (must_check url_p))

      (#expect (Std.Bool.not (Elicitation.is_url (parse_json "{\"message\":\"No mode\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"))))
      (#expect (Std.Bool.not (Elicitation.is_url Std.Wire.Value.Null)))

      (let acc (Elicitation.accept (parse_json "{\"name\":\"octocat\"}")))
      (#expect (== (Std.Wire.Value.get acc "action") (Std.Option.Some (Std.Wire.Value.String "accept"))))
      (#expect (Std.Option.is_some (Std.Wire.Value.get acc "content")))
      (#expect (must_result form_p acc))

      (let acc_url (Elicitation.accept_url))
      (#expect (== acc_url (parse_json "{\"action\":\"accept\"}")))
      (#expect (must_result url_p acc_url))
      (#expect (== (Elicitation.decline) (parse_json "{\"action\":\"decline\"}")))
      (#expect (== (Elicitation.cancel) (parse_json "{\"action\":\"cancel\"}"))))

    (test "form params allow absent mode and _meta while rejecting structural errors"
      (let absent_mode
        (parse_json "{\"message\":\"GitHub handle\",\"requestedSchema\":{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\",\"type\":\"object\",\"properties\":{\"username\":{\"type\":\"string\"}},\"required\":[\"username\"]},\"_meta\":{\"trace\":\"1\"}}"))
      (#expect (Std.Bool.not (Elicitation.is_url absent_mode)))
      (#expect (must_check absent_mode))
      (#expect (must_result absent_mode (Elicitation.accept (parse_json "{\"username\":\"octocat\"}"))))

      ; Empty properties object is valid with empty content.
      (let empty_form (Elicitation.form "Confirm" (Elicitation.schema (Std.Map.empty))))
      (#expect (must_check empty_form))
      (#expect (must_result empty_form (Elicitation.accept (parse_json "{}"))))

      (let closed (Elicitation.form "Confirm"
        (parse_json "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}")))
      (#expect (must_check closed))
      (#expect (result_rejected closed (Elicitation.accept (parse_json "{\"extra\":true}"))))

      ; Structural rejections.
      (for (bad [
        "null"
        "[]"
        "{\"mode\":\"form\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"
        "{\"mode\":\"form\",\"message\":\"   \",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"
        "{\"mode\":\"other\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"
        "{\"mode\":1,\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"
        "{\"mode\":\"form\",\"message\":\"Hi\"}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"url\":\"https://example.com\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"_meta\":123,\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"array\",\"properties\":{}}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\"}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{},\"additionalProperties\":{}}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"nested\":{\"type\":\"object\"}}}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"tags\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"missing\"]}}"
        "{\"mode\":\"form\",\"message\":\"Hi\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\",\"name\"]}}"
      ])
        (#expect (check_rejected (parse_json bad)))))

    (test "string constraints, unicode length, and email/uri/date/date-time formats"
      (let params
        (parse_json "{\"mode\":\"form\",\"message\":\"Profile\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"nick\":{\"type\":\"string\",\"minLength\":2,\"maxLength\":3,\"default\":\"aé\"},\"email\":{\"type\":\"string\",\"format\":\"email\",\"default\":\"user@example.com\"},\"site\":{\"type\":\"string\",\"format\":\"uri\",\"default\":\"https://example.com/x\"},\"day\":{\"type\":\"string\",\"format\":\"date\",\"default\":\"2024-02-29\"},\"ts\":{\"type\":\"string\",\"format\":\"date-time\",\"default\":\"2026-07-28T12:30:45.5Z\"}},\"required\":[\"nick\"]}}"))
      (#expect (must_check params))
      ; Unicode codepoint length: "aé🚀" is 3 codepoints (7 UTF-8 bytes) -> within maxLength 3.
      (#expect (must_result params (Elicitation.accept
        (parse_json "{\"nick\":\"aé🚀\",\"email\":\"a.b+tag@sub.example.co\",\"site\":\"urn:isbn:0451450523\",\"day\":\"2026-07-28\",\"ts\":\"2026-07-28t09:15:00-05:30\"}"))))

      ; Length violations.
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"nick\":\"🚀\"}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"nick\":\"abcd\"}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"nick\":42}"))))

      ; Email rejections.
      (for (bad_email ["plain" "a@b" "a@b@c.com" ".a@example.com" "a..b@example.com" "a@-ex.com" "a@ex.123" "a b@example.com"])
        (#expect (result_rejected params (Elicitation.accept
          (Std.Wire.Value.Object (Std.Map (=> "nick" (Std.Wire.Value.String "ok")) (=> "email" (Std.Wire.Value.String bad_email))))))))

      ; URI rejections.
      (for (bad_uri ["" "/relative" "not a uri" "https://example.com/a b"])
        (#expect (result_rejected params (Elicitation.accept
          (Std.Wire.Value.Object (Std.Map (=> "nick" (Std.Wire.Value.String "ok")) (=> "site" (Std.Wire.Value.String bad_uri))))))))

      ; Date rejections (including non-leap Feb 29).
      (for (bad_date ["2025-02-29" "2026-04-31" "2026-13-01" "2026-7-28" "2026-07-28T00:00:00Z"])
        (#expect (result_rejected params (Elicitation.accept
          (Std.Wire.Value.Object (Std.Map (=> "nick" (Std.Wire.Value.String "ok")) (=> "day" (Std.Wire.Value.String bad_date))))))))

      ; Date-time rejections.
      (for (bad_ts ["2026-07-28T12:30:45" "2026-07-28T24:00:00Z" "2026-07-28T12:30:45.Z" "2026-07-28T12:30:45+24:00" "2025-02-29T00:00:00Z"])
        (#expect (result_rejected params (Elicitation.accept
          (Std.Wire.Value.Object (Std.Map (=> "nick" (Std.Wire.Value.String "ok")) (=> "ts" (Std.Wire.Value.String bad_ts))))))))

      ; Invalid string schema constraints and defaults.
      (for (bad_prop [
        "{\"type\":\"string\",\"format\":\"password\"}"
        "{\"type\":\"string\",\"format\":\"uuid\"}"
        "{\"type\":\"string\",\"minLength\":-1}"
        "{\"type\":\"string\",\"minLength\":5,\"maxLength\":3}"
        "{\"type\":\"string\",\"minLength\":3,\"default\":\"ab\"}"
        "{\"type\":\"string\",\"format\":\"email\",\"default\":\"bad\"}"
      ])
        (#expect (check_rejected (form_with_prop "field" bad_prop)))))

    (test "number, integer, and boolean schemas enforce types and bounds"
      (let params
        (parse_json "{\"mode\":\"form\",\"message\":\"Settings\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"age\":{\"type\":\"integer\",\"minimum\":18,\"maximum\":120,\"default\":30},\"ratio\":{\"type\":\"number\",\"minimum\":-1.5,\"maximum\":1.5,\"default\":0.5},\"agree\":{\"type\":\"boolean\",\"default\":false}},\"required\":[\"age\",\"agree\"]}}"))
      (#expect (must_check params))
      (#expect (must_result params (Elicitation.accept (parse_json "{\"age\":18,\"ratio\":-1.5,\"agree\":true}"))))
      (#expect (must_result params (Elicitation.accept (parse_json "{\"age\":1e2,\"ratio\":1.5,\"agree\":false}"))))
      (#expect (must_result params (Elicitation.accept (parse_json "{\"age\":20.0,\"agree\":true}"))))

      ; Reject non-integers, out-of-range, and wrong types.
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"age\":17,\"agree\":true}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"age\":121,\"agree\":true}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"age\":20.5,\"agree\":true}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"age\":9007199254740993.5,\"agree\":true}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"age\":20,\"ratio\":1.51,\"agree\":true}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"age\":20,\"agree\":\"true\"}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"age\":20,\"ratio\":null,\"agree\":true}"))))

      ; Invalid numeric/boolean schemas and defaults.
      (for (bad_prop [
        "{\"type\":\"number\",\"minimum\":10,\"maximum\":5}"
        "{\"type\":\"integer\",\"default\":3.5}"
        "{\"type\":\"number\",\"maximum\":10,\"default\":11}"
        "{\"type\":\"boolean\",\"default\":\"false\"}"
        "{\"type\":\"number\",\"minimum\":\"0\"}"
      ])
        (#expect (check_rejected (form_with_prop "val" bad_prop)))))

    (test "single-select, legacy titled, and multi-select enums validate schema and content"
      (let params
        (parse_json "{\"mode\":\"form\",\"message\":\"Choose\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"single\":{\"type\":\"string\",\"enum\":[\"Red\",\"Green\",\"Blue\"],\"default\":\"Red\"},\"titled\":{\"type\":\"string\",\"oneOf\":[{\"const\":\"#FF0000\",\"title\":\"Red\"},{\"const\":\"#00FF00\",\"title\":\"Green\"}],\"default\":\"#FF0000\"},\"legacy\":{\"type\":\"string\",\"enum\":[\"a\",\"b\"],\"enumNames\":[\"Alpha\",\"Beta\"],\"default\":\"a\"},\"multi\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":2,\"items\":{\"type\":\"string\",\"enum\":[\"Red\",\"Green\",\"Blue\"]},\"default\":[\"Red\"]},\"multi_titled\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":2,\"items\":{\"anyOf\":[{\"const\":\"#FF0000\",\"title\":\"Red\"},{\"const\":\"#00FF00\",\"title\":\"Green\"},{\"const\":\"#0000FF\",\"title\":\"Blue\"}]},\"default\":[\"#FF0000\",\"#00FF00\"]}},\"required\":[\"single\",\"multi\"]}}"))
      (#expect (must_check params))
      (#expect (must_result params (Elicitation.accept
        (parse_json "{\"single\":\"Green\",\"titled\":\"#00FF00\",\"legacy\":\"b\",\"multi\":[\"Red\",\"Blue\"],\"multi_titled\":[\"#0000FF\"]}"))))

      ; Invalid enum values, duplicates, and item count bounds.
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Yellow\",\"multi\":[\"Red\"]}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Red\",\"titled\":\"Red\",\"multi\":[\"Red\"]}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Red\",\"multi\":[]}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Red\",\"multi\":[\"Red\",\"Green\",\"Blue\"]}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Red\",\"multi\":[\"Red\",\"Red\"]}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Red\",\"multi\":[\"Yellow\"]}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Red\",\"multi\":[1]}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"single\":\"Red\",\"multi\":[\"Red\"],\"multi_titled\":[\"bad\"]}"))))

      ; Invalid enum schemas.
      (for (bad_prop [
        "{\"type\":\"string\",\"enum\":[]}"
        "{\"type\":\"string\",\"enum\":[\"a\",\"a\"]}"
        "{\"type\":\"string\",\"enum\":[\"a\"],\"oneOf\":[{\"const\":\"a\",\"title\":\"A\"}]}"
        "{\"type\":\"string\",\"enum\":[\"a\"],\"minLength\":1}"
        "{\"type\":\"string\",\"enum\":[\"a\",\"b\"],\"enumNames\":[\"A\"]}"
        "{\"type\":\"string\",\"oneOf\":[{\"const\":\"a\"}]}"
        "{\"type\":\"string\",\"oneOf\":[{\"const\":\"a\",\"title\":\"A\"},{\"const\":\"a\",\"title\":\"B\"}]}"
        "{\"type\":\"string\",\"enum\":[\"a\"],\"default\":\"b\"}"
        "{\"type\":\"array\",\"minItems\":3,\"maxItems\":1,\"items\":{\"type\":\"string\",\"enum\":[\"a\",\"b\",\"c\"]}}"
        "{\"type\":\"array\",\"items\":{\"type\":\"number\",\"enum\":[\"a\"]}}"
        "{\"type\":\"array\",\"items\":{\"anyOf\":[{\"const\":\"a\",\"title\":\"A\"}]},\"default\":[\"a\",\"a\"]}"
      ])
        (#expect (check_rejected (form_with_prop "choice" bad_prop)))))

    (test "required fields, extra fields, decline, and cancel semantics"
      (let params
        (Elicitation.form "Contact"
          (Elicitation.schema
            (Std.Map
              (=> "name" (parse_json "{\"type\":\"string\"}"))
              (=> "email" (parse_json "{\"type\":\"string\",\"format\":\"email\"}")))
            (~required ["name"]))))
      (#expect (must_result params (Elicitation.accept (parse_json "{\"name\":\"Ada\"}"))))
      (#expect (must_result params (Elicitation.decline)))
      (#expect (must_result params (Elicitation.cancel)))

      ; Missing required, unexpected extra field, missing/invalid content, content on decline/cancel, invalid action.
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"email\":\"ada@example.com\"}"))))
      (#expect (result_rejected params (Elicitation.accept (parse_json "{\"name\":\"Ada\",\"extra\":\"no\"}"))))
      (#expect (result_rejected params (Elicitation.accept_url)))
      (#expect (result_rejected params (Elicitation.accept (parse_json "\"not-an-object\""))))
      (#expect (result_rejected params (parse_json "{\"action\":\"decline\",\"content\":{}}")))
      (#expect (result_rejected params (parse_json "{\"action\":\"cancel\",\"content\":{\"name\":\"Ada\"}}")))
      (#expect (result_rejected params (parse_json "{\"action\":\"unknown\"}")))
      (#expect (result_rejected params (parse_json "{\"action\":\"decline\",\"extra\":1}")))

      ; Invalid params fail check_result even for decline.
      (#expect (result_rejected (parse_json "{\"mode\":\"form\",\"message\":\"\"}") (Elicitation.decline))))

    (test "url mode accepts safe web URLs, rejects unsafe/credential URLs, and forbids content"
      (for (good [
        "https://mcp.example.com/ui/set_api_key"
        "https://mcp.example.com/ui/settings#api-key"
        "https://mcp.example.com/connect?flow=123&state=xyz&client_id=app"
        "http://localhost:8080/callback"
        "http://127.0.0.1:9000/auth"
        "http://[::1]:8080/auth"
        "http://dev.localhost/auth"
      ])
        (let p (Elicitation.url "Complete sign-in in browser" good))
        (#expect (Elicitation.valid_url good))
        (#expect (must_check p))
        (#expect (must_result p (Elicitation.accept_url)))
        (#expect (must_result p (Elicitation.decline)))
        (#expect (must_result p (Elicitation.cancel)))
        (#expect (result_rejected p (Elicitation.accept (parse_json "{}"))))
        (#expect (result_rejected p (parse_json "{\"action\":\"decline\",\"content\":{}}"))))

      (for (bad [
        ""
        "/relative/path"
        "http://mcp.example.com/auth"
        "javascript:alert(1)"
        "data:text/html,<h1>x</h1>"
        "file:///etc/passwd"
        "ftp://example.com/file"
        "https://user:pass@mcp.example.com/auth"
        "https://user@mcp.example.com/auth"
        "https://mcp.example.com/auth?password=secret"
        "https://mcp.example.com/auth?api_key=sk_123"
        "https://mcp.example.com/auth?client_secret=abc"
        "https://mcp.example.com/auth#access_token=abc"
      ])
        (#expect (Std.Bool.not (Elicitation.valid_url bad)))
        (#expect (check_rejected (Elicitation.url "Open" bad))))

      ; URL mode rejects requestedSchema and missing url.
      (#expect (check_rejected (parse_json "{\"mode\":\"url\",\"message\":\"Open\"}")))
      (#expect (check_rejected (parse_json "{\"mode\":\"url\",\"message\":\"Open\",\"url\":\"https://example.com\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"))))

    (test "form mode blocks credential collection while allowing profile and non-secret fields"
      (for (secret_field [
        "password" "userPassword" "db_passwd" "passphrase"
        "apiKey" "api_key" "APIKey" "openai_api_key"
        "access_token" "accessToken" "refresh_token" "auth_token" "github_token" "token"
        "secret" "clientSecret" "private_key" "ssh_key"
        "credit_card" "cardNumber" "cvv" "cvc" "ssn" "pin" "bank_account" "iban" "credentials" "authorization"
      ])
        (#expect (check_rejected (form_with_prop secret_field "{\"type\":\"string\"}"))))

      ; Also reject credential collection disguised via field title.
      (#expect (check_rejected (form_with_prop "input" "{\"type\":\"string\",\"title\":\"API Key\"}")))
      (#expect (check_rejected (form_with_prop "val" "{\"type\":\"string\",\"title\":\"User Password\"}")))

      (for (safe_field [
        "name" "fullName" "username" "github_username" "email" "age"
        "website" "sort_key" "max_tokens" "keyword" "map_pin" "card_title"
      ])
        (#expect (must_check (form_with_prop safe_field "{\"type\":\"string\"}")))))))
