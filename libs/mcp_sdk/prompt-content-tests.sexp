(mount Std)

(add
  (module PromptContentTests
    (test "embedded resources allow optional mimeType and validate mimeType, payload, URI, and _meta when present"
      (for (valid [
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://doc\",\"text\":\"hello\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://doc\",\"text\":\"hello\",\"mimeType\":\"text/plain\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://doc\",\"text\":\"hello\",\"mimeType\":\"text/plain; charset=utf-8\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://bin\",\"blob\":\"YWJj\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://bin\",\"blob\":\"YWJj\",\"mimeType\":\"application/octet-stream\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://ext\",\"text\":\"hi\",\"_meta\":{\"vendor/id\":1},\"x_extra\":true},\"annotations\":{\"audience\":[\"user\"],\"priority\":1},\"_meta\":{\"k\":\"v\"},\"custom\":42}"
        ])
        (#expect (PromptContent.valid_block (Std.Json.parse valid)))
        (#expect (PromptContent.valid_tool_block (Std.Json.parse valid)))
        (#expect (PromptContent.valid [(Prompts.message "assistant" (Std.Json.parse valid))])))
      (for (invalid [
          "{\"type\":\"resource\"}"
          "{\"type\":\"resource\",\"resource\":null}"
          "{\"type\":\"resource\",\"resource\":\"bad\"}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"relative\",\"text\":\"hello\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://empty\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://both\",\"text\":\"hi\",\"blob\":\"YWJj\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://null-text\",\"text\":null}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://null-blob\",\"blob\":null}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://text-null-blob\",\"text\":\"hi\",\"blob\":null}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://bad-b64\",\"blob\":\"!!!\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://bad-mime\",\"text\":\"hi\",\"mimeType\":\"bad\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://empty-mime\",\"text\":\"hi\",\"mimeType\":\"\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://null-mime\",\"text\":\"hi\",\"mimeType\":null}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://num-mime\",\"text\":\"hi\",\"mimeType\":123}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://bad-meta\",\"text\":\"hi\",\"_meta\":\"nope\"}}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://ok\",\"text\":\"hi\"},\"_meta\":[]}"
          "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://ok\",\"text\":\"hi\"},\"annotations\":{\"priority\":1.5}}"
        ])
        (#expect (Std.Bool.not (PromptContent.valid_block (Std.Json.parse invalid))))
        (#expect (Std.Bool.not (PromptContent.valid_tool_block (Std.Json.parse invalid))))))

    (test "standard text, image, audio, and resource_link blocks validate schema fields, annotations, icons, and _meta"
      (for (valid [
          "{\"type\":\"text\",\"text\":\"hello\",\"annotations\":{\"audience\":[\"user\",\"assistant\"],\"priority\":0,\"lastModified\":\"2026-07-28T00:00:00Z\",\"extraAnn\":1},\"_meta\":{\"trace\":\"a\"},\"ext\":true}"
          "{\"type\":\"text\",\"text\":\"\",\"annotations\":{\"priority\":0.5}}"
          "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"YWJj\",\"_meta\":{}}"
          "{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"YWJj\"}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\"}"
          "{\"type\":\"resource_link\",\"uri\":\"https://example.com/r\",\"name\":\"r\",\"title\":\"R\",\"description\":\"Desc\",\"mimeType\":\"text/markdown\",\"size\":0,\"icons\":[{\"src\":\"https://example.com/i.png\",\"mimeType\":\"image/png\",\"sizes\":[\"48x48\"],\"theme\":\"dark\",\"extra\":1},{\"src\":\"data:image/svg+xml;base64,PHN2Zz4=\",\"mimeType\":\"image/svg+xml\",\"theme\":\"light\"}],\"annotations\":{\"audience\":[\"assistant\"],\"priority\":1.0},\"_meta\":{\"vendor/k\":true},\"x_link\":1}"
        ])
        (#expect (PromptContent.valid_block (Std.Json.parse valid)))
        (#expect (PromptContent.valid_tool_block (Std.Json.parse valid))))
      (for (invalid [
          "null"
          "42"
          "\"text\""
          "{}"
          "{\"type\":123}"
          "{\"type\":\"text\"}"
          "{\"type\":\"text\",\"text\":1}"
          "{\"type\":\"text\",\"text\":\"hi\",\"_meta\":null}"
          "{\"type\":\"text\",\"text\":\"hi\",\"annotations\":null}"
          "{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"audience\":[\"system\"]}}"
          "{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"audience\":\"user\"}}"
          "{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"priority\":-0.1}}"
          "{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"priority\":1.1}}"
          "{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"priority\":\"0.5\"}}"
          "{\"type\":\"text\",\"text\":\"hi\",\"annotations\":{\"lastModified\":123}}"
          "{\"type\":\"image\",\"mimeType\":\"image/png\"}"
          "{\"type\":\"image\",\"data\":\"YWJj\"}"
          "{\"type\":\"image\",\"mimeType\":\"bad\",\"data\":\"YWJj\"}"
          "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"!\"}"
          "{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"!\"}"
          "{\"type\":\"audio\",\"mimeType\":\"bad\",\"data\":\"YWJj\"}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\"}"
          "{\"type\":\"resource_link\",\"name\":\"a.txt\"}"
          "{\"type\":\"resource_link\",\"uri\":\"relative\",\"name\":\"a.txt\"}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"title\":null}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"description\":42}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"mimeType\":\"bad\"}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"mimeType\":null}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"size\":-1}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"size\":1.5}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"size\":null}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"icons\":\"bad\"}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"icons\":[{\"src\":\"relative\"}]}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"icons\":[{\"src\":\"https://example.com/i.png\",\"theme\":\"neon\"}]}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"icons\":[{\"src\":\"https://example.com/i.png\",\"mimeType\":\"bad\"}]}"
          "{\"type\":\"resource_link\",\"uri\":\"file:///a.txt\",\"name\":\"a.txt\",\"icons\":[{\"src\":\"https://example.com/i.png\",\"sizes\":[48]}]}"
        ])
        (#expect (Std.Bool.not (PromptContent.valid_block (Std.Json.parse invalid))))
        (#expect (Std.Bool.not (PromptContent.valid_tool_block (Std.Json.parse invalid))))))

    (test "valid_tool_block allows forward-compatible extension block types while valid_block stays strict"
      (let ext_block (Std.Json.parse "{\"type\":\"x-acme/widget\",\"payload\":{\"v\":1},\"_meta\":{\"trace\":\"t1\"}}"))
      (#expect (Std.Bool.not (PromptContent.valid_block ext_block)))
      (#expect (PromptContent.valid_tool_block ext_block))
      (#expect (PromptContent.valid_tool_block (Std.Json.parse "{\"type\":\"video\",\"url\":\"https://example.com/v.mp4\"}")))
      (for (bad_ext [
          "{\"type\":\"\"}"
          "{\"type\":\"x-acme/widget\",\"_meta\":null}"
          "{\"type\":\"x-acme/widget\",\"_meta\":\"bad\"}"
        ])
        (#expect (Std.Bool.not (PromptContent.valid_tool_block (Std.Json.parse bad_ext))))))))
