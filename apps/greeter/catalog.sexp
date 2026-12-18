(add
  (module Catalog
    (doc "In-memory examples matching the July MCP conformance fixtures.")
    (let counter_uri "test://template/greetings/data")
    (type State (meta (derive None))
      (record
        (.count (mut Int) (= 0))
        (.extra_tool (mut Bool) (= false))
        (.extra_prompt (mut Bool) (= false))
        (.changes (at (global) McpSdk.Changes.Hub))
        (.key Std.Bytes)
        (.answers McpSdk.Inputs.Fields (= (Std.Map.empty)))))

    (fn complete ((query McpSdk.Completions.Query) (_ctx State))
      (returns (at (global) McpSdk.Completions.Suggestions)) (effects McpSdk.Events.Emit)
      (do
        (let choices
          (match (.reference query)
            ((McpSdk.Completions.Reference.Resource _) ["1" "10" "100" "2" "20" "greetings"])
            ((McpSdk.Completions.Reference.Prompt _)
              (match (.name query)
                ("arg1" ["paris" "park" "party" "london"])
                ("arg2" (when (== (Std.Map.get (.arguments query) "arg1") (Std.Option.Some "paris")))
                  ["france" "eiffel tower"])
                ("arg2" ["city" "country"])
                (_ ["test://static-text" "test://static-binary"])))))
        (McpSdk.Completions.match_prefix choices (.value query))))

    ; A one-pixel PNG shared by the binary resource and the image prompt.
    (let png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")

    (fn read_text ((loc McpSdk.Resources.Location) (_ctx State))
      (returns (at (global) (Std.Array McpSdk.Resources.Content)))
      [(McpSdk.Resources.text (.uri loc) "This is the content of the static text resource." (~mime_type "text/plain"))])

    (fn read_image ((loc McpSdk.Resources.Location) (_ctx State))
      (returns (at (global) (Std.Array McpSdk.Resources.Content))) (errors (:mcp.internal String))
      (match (Std.Wire.Base64.decode png)
        (Std.Option.None (error (:mcp.internal "Invalid example PNG")))
        ((Std.Option.Some bytes) [(McpSdk.Resources.binary (.uri loc) bytes (~mime_type "image/png"))])))

    (fn read_template ((loc McpSdk.Resources.Location) (ctx State))
      (returns (at (global) (Std.Array McpSdk.Resources.Content))) (errors (:mcp.internal String))
      (do
        (let id (Std.Option.with_default (Std.Map.get (.variables loc) "id") (~default "")))
        (let base (Std.Map (=> "id" (Std.Wire.Value.String id))
            (=> "templateTest" (Std.Wire.Value.Bool true))
            (=> "data" (Std.Wire.Value.String (++ "Data for ID: " id)))))
        (let data (Std.Wire.Value.Object
          (if (== (.uri loc) counter_uri)
            (Std.Map.put base (~key "count") (~value (Std.Wire.Value.Number (Std.Int.to_string (.count ctx)))))
            base)))
        (match (Std.Json.encode data)
          (json [(McpSdk.Resources.text (.uri loc) json (~mime_type "application/json"))])
          ((error _) (error (:mcp.internal "Cannot serialize template data"))))))

    (fn resources () (returns (at (global) (Std.Array (McpSdk.Resources.Resource State (effects McpSdk.Events.Emit)))))
      [(McpSdk.Resources.Resource
        .definition (McpSdk.Resources.Definition .name "Static text" .uri "test://static-text"
          .description (Std.Option.Some "A short text example") .mime_type (Std.Option.Some "text/plain"))
        .read read_text)
       (McpSdk.Resources.Resource
        .definition (McpSdk.Resources.Definition .name "Static image" .uri "test://static-binary"
          .description (Std.Option.Some "A one-pixel PNG") .mime_type (Std.Option.Some "image/png"))
        .read read_image)])

    (fn templates () (returns (at (global) (Std.Array (McpSdk.Resources.Template State (effects McpSdk.Events.Emit)))))
      [(McpSdk.Resources.Template
        .definition (McpSdk.Resources.TemplateDefinition .name "Data by ID" .uri_template "test://template/{id}/data"
          .description (Std.Option.Some "A JSON record for a given ID") .mime_type (Std.Option.Some "application/json"))
        .read read_template)])

    (fn simple ((_args (Std.Map String String)) (_ctx State)) (returns (at (global) McpSdk.Prompts.Rendered))
      (McpSdk.Prompts.Rendered .messages [(McpSdk.Prompts.user_text "This is a simple prompt for testing.")]))

    (fn arguments ((args (Std.Map String String)) (_ctx State)) (returns (at (global) McpSdk.Prompts.Rendered))
      (do
        (let first (Std.Option.with_default (Std.Map.get args "arg1") (~default "")))
        (let second (Std.Option.with_default (Std.Map.get args "arg2") (~default "")))
        (McpSdk.Prompts.Rendered .messages [(McpSdk.Prompts.user_text
          (interpolate "Prompt with arguments: arg1='" (hole first) "', arg2='" (hole second) "'"))])))

    (fn embedded ((args (Std.Map String String)) (_ctx State))
      (returns (at (global) McpSdk.Prompts.Rendered)) (errors (:mcp.params String))
      (do
        (let uri (Std.Option.with_default (Std.Map.get args "resourceUri") (~default "")))
        (if (Std.Bool.not (McpSdk.ResourceUri.valid uri)) (error (:mcp.params "Expected an absolute resourceUri")))
        (McpSdk.Prompts.Rendered .messages [
          (McpSdk.Prompts.embedded_text_message "user" ~uri
            (~text "Embedded resource content for testing.") (~mime_type "text/plain"))
          (McpSdk.Prompts.user_text "Please process the embedded resource above.")])))

    (fn image ((_args (Std.Map String String)) (_ctx State)) (returns (at (global) McpSdk.Prompts.Rendered))
      (McpSdk.Prompts.Rendered .messages [
        (McpSdk.Prompts.image_message "user" (~data png) (~mime_type "image/png"))
        (McpSdk.Prompts.user_text "Please analyze the image above.")]))

    (fn prompts () (returns (at (global) (Std.Array (McpSdk.Prompts.Prompt State (effects McpSdk.Events.Emit)))))
      [(McpSdk.Prompts.prompt
        (~definition (McpSdk.Prompts.Definition .name "test_simple_prompt"
          .description (Std.Option.Some "A prompt without arguments")))
        (~render simple))
       (McpSdk.Prompts.prompt
        (~definition (McpSdk.Prompts.Definition .name "test_prompt_with_arguments"
          .description (Std.Option.Some "Include two arguments")
          .arguments (Std.Option.Some [
            (McpSdk.Prompts.Argument .name "arg1" .required true)
            (McpSdk.Prompts.Argument .name "arg2" .required true)])))
        (~render arguments))
       (McpSdk.Prompts.prompt
        (~definition (McpSdk.Prompts.Definition .name "test_prompt_with_embedded_resource"
          .description (Std.Option.Some "Embed text with a caller-supplied URI")
          .arguments (Std.Option.Some [(McpSdk.Prompts.Argument .name "resourceUri" .required true)])))
        (~render embedded))
       (McpSdk.Prompts.prompt
        (~definition (McpSdk.Prompts.Definition .name "test_prompt_with_image"
          .description (Std.Option.Some "Describe an image")))
        (~render image))])))
