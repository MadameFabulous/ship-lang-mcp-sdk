(add
  (module CatalogTests
    (fn exact ((loc Resources.Location) (ctx String))
      (returns (at (global) (Std.Array Resources.Content)))
      [(Resources.text (.uri loc) ctx)])

    (fn named ((loc Resources.Location) (_ctx String))
      (returns (at (global) (Std.Array Resources.Content)))
      [(Resources.text (.uri loc) (Std.Option.with_default (Std.Map.get (.variables loc) "id") (~default "")))])

    (fn resource ((uri String)) (returns (at (global) (Resources.Resource String)))
      (Resources.Resource .definition (Resources.Definition .name "file" .uri (Std.Clone.clone uri)) .read exact))

    (fn template () (returns (at (global) (Resources.Template String)))
      (Resources.Template .definition
        (Resources.TemplateDefinition .name "file" .uri_template "test://data/{id}") .read named))

    (fn req ((name String) (params Std.Wire.Value)) (returns (at (global) Protocol.Request))
      (Protocol.Request .id (Std.Wire.Value.Number "1") .method (Std.Clone.clone name) .params (Std.Clone.clone params)))

    (test "July server identity and catalog metadata round-trip through native dispatch"
      (let icons [(Metadata.Icon .src "https://example.org/icon.png" .theme (Std.Option.Some "dark"))])
      (let attrs (Std.Option.Some (Metadata.Annotations .audience (Std.Option.Some ["assistant"])
        .priority (Std.Option.Some 0.5) .last_modified (Std.Option.Some "2026-01-02T12:00:00Z"))))
      (let meta (Std.Option.Some (Std.Map (=> "example.org/x" (Std.Wire.Value.Bool true)))))
      (let asset (Resources.Definition .name "doc" .uri "test://doc"
        .annotations attrs .icons (Std.Option.Some icons) .meta meta))
      (let pattern (Resources.TemplateDefinition .name "book" .uri_template "test://book/{id}"
        .annotations attrs .icons (Std.Option.Some icons) .meta meta))
      (let prompt (Prompts.Definition .name "summary" .icons (Std.Option.Some icons) .meta meta))
      (let reg (server (~name "demo") (~version "2") (~title "Demo") (~description "Catalog")
        (~website_url "https://example.org/") ~icons
        (~resources [(Resources.Resource .definition asset .read exact)])
        (~templates [(Resources.Template .definition pattern .read named)])
        (~prompts [(Prompts.prompt (~definition prompt)
          (~render (fn ((_args (Std.Map String String)) (ctx String))
            (Prompts.Rendered .messages [(Prompts.user_text ctx)]))))])))
      (let params (Std.Json.parse "{}"))
      (let discovery (ClientResult.discovery (ClientResult.field
        (dispatch reg (req "server/discover" params) "") "result" .a Std.Wire.Value)))
      (#expect (== (.server_info discovery) (Std.Option.Some (Metadata.Implementation
        .name "demo" .version "2" .title (Std.Option.Some "Demo") .description (Std.Option.Some "Catalog")
        .website_url (Std.Option.Some "https://example.org/") .icons (Std.Option.Some icons)))))
      (let resources (ClientResult.field (dispatch reg (req "resources/list" params) "") "result" .a Std.Wire.Value))
      (let templates (ClientResult.field (dispatch reg (req "resources/templates/list" params) "") "result" .a Std.Wire.Value))
      (let prompts (ClientResult.field (dispatch reg (req "prompts/list" params) "") "result" .a Std.Wire.Value))
      (#expect (== (.items (ClientResult.listing resources "resources" .a Resources.Definition)) [asset]))
      (#expect (== (.items (ClientResult.listing templates "resourceTemplates" .a Resources.TemplateDefinition)) [pattern]))
      (#expect (== (.items (ClientResult.listing prompts "prompts" .a Prompts.Definition)) [prompt])))

    (test "registration and typed catalog clients reject malformed metadata"
      (let res (resource "test://example"))
      (#expect (match (server (~name "demo") (~version "1") (~website_url "relative") (~resources [res]))
        ((error (:mcp.registry _)) true)
        (_ false)))
      (let bad (with (.definition res) .annotations (Std.Option.Some (Metadata.Annotations .priority (Std.Option.Some 1.1)))))
      (#expect (match (server (~name "demo") (~version "1") (~resources [(with res .definition bad)]))
        ((error (:mcp.registry _)) true)
        (_ false)))
      (for (field ["\"icons\":[{\"src\":\"relative\"}]" "\"annotations\":{\"audience\":[\"system\"]}"
                  "\"_meta\":null" "\"mimeType\":\"invalid\"" "\"size\":-1"])
        (let raw (Std.Json.parse (interpolate "{\"ttlMs\":0,\"cacheScope\":\"private\",\"resources\":[{\"name\":\"x\",\"uri\":\"test://x\"," (hole field) "}]}")))
        (#expect (match (ClientResult.listing raw "resources" .a Resources.Definition)
          ((error (:mcp.protocol _)) true)
          (_ false)))))

    (test "resource registration rejects invalid URIs and duplicate definitions"
      (let item (resource "test://data/1"))
      (for (entries [[item item] [(resource "relative")] [(resource "bad://name/%ZZ")]])
        (#expect (match (server (~name "demo") (~version "1") (~resources entries))
          ((error (:mcp.registry _)) true)
          (_ false))))
      (#expect (match (server (~name "demo") (~version "1") (~templates [(template) (template)]))
        ((error (:mcp.registry _)) true)
        (_ false))))

    (test "resource-only servers prefer exact URIs, pass context and decode template variables once"
      (let reg (server (~name "demo") (~version "1")
        (~resources [(resource "test://data/fixed")]) (~templates [(template)])))
      (#expect (== (.capabilities reg) (Std.Map (=> "resources" (Std.Wire.Value.Object (Std.Map.empty))))))
      (#expect (== (method (.capabilities reg) "tools/list") Method.Unknown))
      (#expect (== (method (.capabilities reg) "prompts/get") Method.Unknown))
      (let catalog (.resources reg))
      (let fixed (Resources.read catalog "test://data/fixed" "alice"))
      (#expect (== (.text (Std.Array.at fixed 0)) (Std.Option.Some "alice")))
      (let dynamic (Resources.read catalog "test://data/a%252Fb" "alice"))
      (#expect (== (.text (Std.Array.at dynamic 0)) (Std.Option.Some "a%2Fb")))
      (let absent (dispatch reg (req "resources/read" (Std.Json.parse "{\"uri\":\"test://other\"}")) "ctx"))
      (let err (ClientResult.field absent "error" .a Std.Wire.Value))
      (#expect (== (ClientResult.field err "code" .a Int) -32602))
      (#expect (== (ClientResult.field err "data" .a Std.Wire.Value) (Std.Json.parse "{\"uri\":\"test://other\"}"))))

    (test "template-only servers advertise resources and return an empty static list"
      (let reg (server (~name "demo") (~version "1") (~templates [(template)])))
      (let response (dispatch reg (req "resources/list" (Std.Json.parse "{}")) "ctx"))
      (let result (ClientResult.field response "result" .a Std.Wire.Value))
      (#expect (== (Std.Wire.Value.get result "resources") (Std.Option.Some (Std.Wire.Value.Array []))))
      (#expect (== (.scope (ClientResult.cache result)) "private")))

    (fn read_time ((loc Resources.Location) (_ctx Unit))
      (returns (at (global) (Std.Array Resources.Content))) (effects Std.Time.Clock.Service)
      [(Resources.text (.uri loc) (Std.Int.to_string (Std.Time.Clock.Service.monotonic_nanos)))])

    (test "an effectful resource can use the caller's service without registering a tool"
      (let reg (server (~name "demo") (~version "1") (~resources [
        (Resources.Resource .definition (Resources.Definition .name "clock" .uri "test://clock") .read read_time)])))
      (let clock (Std.Timer.Virtual.new))
      (let items (provide (((Std.Timer.Virtual.Clock clock))) (Resources.read (.resources reg) "test://clock" ())))
      (#expect (== (.text (Std.Array.at items 0)) (Std.Option.Some "0"))))

    (fn broken ((loc Resources.Location) (ctx String))
      (returns (at (global) (Std.Array Resources.Content))) (errors (:mcp.internal String))
      (if (== ctx "invalid") [(Resources.Content .uri (Std.Clone.clone (.uri loc)))]
        (error (:mcp.internal "private handler diagnostic"))))

    (test "invalid output and internal read errors never expose private handler diagnostics"
      (let reg (server (~name "demo") (~version "1") (~resources [
        (Resources.Resource .definition (Resources.Definition .name "broken" .uri "test://broken") .read broken)])))
      (let read (req "resources/read" (Std.Json.parse "{\"uri\":\"test://broken\"}")))
      (for (ctx ["invalid" "internal"])
        (#expect (== (dispatch reg read ctx)
          (Std.JsonRpc.err (.id read) -32603 "Resource read failed")))))

    (test "client decodes binary bytes, rejects ambiguous payloads and retains extensions"
      (let raw (Std.Json.parse
        "{\"resultType\":\"complete\",\"cacheScope\":\"private\",\"ttlMs\":0,\"contents\":[{\"uri\":\"test://binary\",\"blob\":\"YWJj\",\"custom\":true}]}"))
      (let read (ClientResult.read raw))
      (#expect (== (.blob (Std.Array.at (.contents read) 0)) (Std.Option.Some b"abc")))
      (#expect (== (.raw read) raw))
      (for (bad ["{\"uri\":\"test://data\",\"text\":\"x\",\"blob\":\"YWJj\"}"
                 "{\"uri\":\"test://data\",\"blob\":\"???\"}" "{\"uri\":\"relative\",\"text\":\"x\"}"])
        (let wrapped (Std.Json.parse (interpolate
          "{\"resultType\":\"complete\",\"cacheScope\":\"private\",\"ttlMs\":0,\"contents\":[" (hole bad) "]}")))
        (#expect
          (match (ClientResult.read wrapped)
            ((error (:mcp.protocol _)) true)
            (_ false)))))

    (test "prompt content validates role, URI, media type, payload and Base64"
      (for (valid ["{\"type\":\"resource\",\"resource\":{\"uri\":\"test://a\",\"text\":\"text\"}}"
                   "{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"YWJj\"}"
                   "{\"type\":\"resource_link\",\"uri\":\"test://a\",\"name\":\"a\"}"])
        (#expect (PromptContent.valid [(Prompts.message "assistant" (Std.Json.parse valid))])))
      (#expect (Std.Bool.not (PromptContent.valid [(Prompts.text_message "system" "invalid")])) )
      (for (invalid ["{\"type\":\"text\",\"text\":1}"
                     "{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"!\"}"
                     "{\"type\":\"image\",\"mimeType\":\"bad\",\"data\":\"YWJj\"}"
                     "{\"type\":\"resource_link\",\"uri\":\"relative\",\"name\":\"a\"}"
                     "{\"type\":\"resource\",\"resource\":{\"uri\":\"test://a\",\"text\":\"text\",\"mimeType\":\"bad\"}}"])
        (#expect (Std.Bool.not (PromptContent.valid_block (Std.Json.parse invalid))))))))
