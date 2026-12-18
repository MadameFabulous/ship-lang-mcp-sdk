(mount Mcp)
(mount JsonSchema)

(add
  (type Capabilities (Std.Map String Std.Wire.Value))

  (type CachePolicy
    (doc "Use private caching unless every caller may share the discovery, list and read results.")
    (record (.ttl_ms Int (= 0)) (.scope String (= "private"))))
  (module (behavior derived (Std.Clone CachePolicy)))

  (type CompletionLimit (meta (derive None))
    (record (.maximum Int) (.period (mut Int) (= -1)) (.used (mut Int) (= 0))))

  (fn admit ((limit CompletionLimit) (now_ns Int)) (returns Bool) (effects) (errors)
    (do
      (let period (/ now_ns 1000000000))
      (if (!= period (.period limit))
        (do (set (.period limit) period) (set (.used limit) 0)))
      (if (>= (.used limit) (.maximum limit)) false
        (do (set (.used limit) (+ (.used limit) 1)) true))))

  (type ToolSlot
    (variant (Plain Int) (Rich Int) (Block Int)))

  (type EncodedMeta
    (record
      (.info (at (global) Metadata.Implementation))
      (.meta (at (global) ResultMeta))
      (.json (at (global) String))))

  (type EncodedDiscovery
    (record (.result (at (global) DiscoverResult)) (.json (at (global) String))))

  (type EncodedToolPage
    (record
      (.info (at (global) Metadata.Implementation))
      (.cache (at (global) CachePolicy))
      (.page_size Int)
      (.tools_len Int)
      (.rich_len Int)
      (.blocks_len Int)
      (.page (at (global) ToolPage))
      (.json (at (global) String))))

  (type Server
    (doc "A fixed registry with a shared completion budget and optional change notifications.")
    (types 'ctx (effects 'e))
    (record
      (.info (at (global) Metadata.Implementation))
      (.encoded_meta (at (global) (Std.Option EncodedMeta)) (= Std.Option.None))
      (.encoded_discovery (at (global) (Std.Option EncodedDiscovery)) (= Std.Option.None))
      (.encoded_tool_page (at (global) (Std.Option EncodedToolPage)) (= Std.Option.None))
      (.tool_index (at (global) (Std.HashMap String ToolSlot)) (= (Std.HashMap.empty)))
      (.instructions (at (global) (Std.Option String)))
      (.rich_tools (at (global) (Std.Array (Tools.Tool 'ctx 'e))))
      (.capabilities (at (global) Capabilities))
      (.page_size Int)
      (.cache (at (global) CachePolicy))
      (.max_events Int)
      (.inputs (at (global) (Std.Option (InputServer.Handler 'ctx 'e))))
      (.changes (at (global) (Std.Option Changes.Hub)))
      (.completions (at (global) (Std.Option (Completions.Provider 'ctx 'e))))
      (.limit (at (global) CompletionLimit))
      (.tools (at (global) (Std.Array (Mcp.Tool 'ctx 'e))))
      (.blocks (at (global) (Std.Array BlockTools.Tool)))
      (.resources (at (global) (Resources.Registry 'ctx 'e)))
      (.prompts (at (global) (Std.Array (Prompts.Prompt 'ctx 'e))))))

  (fn server
    (doc "Verify the registry once. The order of registration is the order of tools/list.")
    (types 'ctx (effects 'e))
    ((~name String) (~version String)
      (?instructions String)
      (?title String) (?description String) (?website_url String) (?icons (Std.Array Metadata.Icon))
      (?cache CachePolicy (= (CachePolicy)))
      (?rich_tools (at (global) (Std.Array (Tools.Tool 'ctx 'e))) (= (Std.Array.empty)))
      (?page_size Int (= 100))
      (?logging Bool (= false))
      (?max_events Int (= Events.default_limit))
      (?inputs (at (global) (InputServer.Handler 'ctx 'e)))
      (?changes (at (global) Changes.Hub))
      (?completions (at (global) (Completions.Provider 'ctx 'e)))
      (?completions_per_second Int (= 60))
      (?tools (at (global) (Std.Array (Mcp.Tool 'ctx 'e))) (= (Std.Array.empty)))
      (?blocks (at (global) (Std.Array BlockTools.Tool)) (= (Std.Array.empty)))
      (?resources (at (global) (Std.Array (Resources.Resource 'ctx 'e))) (= (Std.Array.empty)))
      (?templates (at (global) (Std.Array (Resources.Template 'ctx 'e))) (= (Std.Array.empty)))
      (?prompts (at (global) (Std.Array (Prompts.Prompt 'ctx 'e))) (= (Std.Array.empty))))
    (returns (at (global) (Server 'ctx 'e))) (effects) (errors (:mcp.registry String))
    (do
      (if (|| (< (.ttl_ms cache) 0) (Std.Bool.not (matches (.scope cache) (or "private" "public"))))
        (error (:mcp.registry "Expected a nonnegative cache lifetime and private or public scope")))
      (if (<= page_size 0) (error (:mcp.registry "page_size must be positive")))
      (if (< max_events 0) (error (:mcp.registry "max_events must be nonnegative")))
      (if (<= completions_per_second 0) (error (:mcp.registry "completions_per_second must be positive")))
      (let info (Metadata.Implementation .name (Std.Clone.clone name) .version (Std.Clone.clone version)
        .title (Std.Clone.clone title) .description (Std.Clone.clone description)
        .website_url (Std.Clone.clone website_url) .icons (Std.Clone.clone icons)))
      (Metadata.validate "serverInfo" info)
      (let total_tools (+ (+ (Std.Array.len tools) (Std.Array.len rich_tools)) (Std.Array.len blocks)))
      (let index_buf (type (Std.Option (Std.HashMap.Buf String ToolSlot)))
        (if (> total_tools 4)
          (Std.Option.Some (Std.HashMap.Buf.with_capacity total_tools))
          Std.Option.None))
      (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
      (let (mut idx) 0)
      (for (tool tools)
        (let key (.name tool))
        (if (Std.String.is_empty key) (error (:mcp.registry "Tool names cannot be empty")))
        (if (match index_buf
              ((Std.Option.Some buf) (Std.HashMap.Buf.contains buf key))
              (Std.Option.None (Std.Set.contains seen key)))
          (error (:mcp.registry (++ "Duplicate tool name: " key))))
        (if (!= (Std.Wire.Value.get (.input_schema tool) "type")
                (Std.Option.Some (Std.Wire.Value.String "object")))
          (error (:mcp.registry (++ "Tool input must have an object schema: " key))))
        (match index_buf
          ((Std.Option.Some buf)
            (Std.HashMap.Buf.put buf (~key (Std.Clone.clone key)) (~value (ToolSlot.Plain idx))))
          (Std.Option.None (set seen (Std.Set.add seen key))))
        (set idx (+ idx 1)))
      (set idx 0)
      (for (tool rich_tools)
        (let def (.definition tool))
        (let key (.name def))
        (if (Std.String.is_empty key) (error (:mcp.registry "Tool names cannot be empty")))
        (if (match index_buf
              ((Std.Option.Some buf) (Std.HashMap.Buf.contains buf key))
              (Std.Option.None (Std.Set.contains seen key)))
          (error (:mcp.registry (++ "Duplicate tool name: " key))))
        (Tools.validate def)
        (match index_buf
          ((Std.Option.Some buf)
            (Std.HashMap.Buf.put buf (~key (Std.Clone.clone key)) (~value (ToolSlot.Rich idx))))
          (Std.Option.None (set seen (Std.Set.add seen key))))
        (set idx (+ idx 1)))
      (set idx 0)
      (for (block blocks)
        (let key (.name block))
        (if (Std.String.is_empty key) (error (:mcp.registry "Tool names cannot be empty")))
        (if (match index_buf
              ((Std.Option.Some buf) (Std.HashMap.Buf.contains buf key))
              (Std.Option.None (Std.Set.contains seen key)))
          (error (:mcp.registry (++ "Duplicate tool name: " key))))
        (if (Std.Bool.not (Std.Array.all (.content block) (~f PromptContent.valid_block)))
          (error (:mcp.registry (++ "Invalid tool content block: " key))))
        (match index_buf
          ((Std.Option.Some buf)
            (Std.HashMap.Buf.put buf (~key (Std.Clone.clone key)) (~value (ToolSlot.Block idx))))
          (Std.Option.None (set seen (Std.Set.add seen key))))
        (set idx (+ idx 1)))
      (let tool_index
        (match index_buf
          ((Std.Option.Some buf) (Std.HashMap.Buf.take buf))
          (Std.Option.None (Std.HashMap.empty))))
      (let catalog (Resources.registry resources templates))
      (Prompts.validate prompts)
      (let (mut caps) (type Capabilities) (Std.Map.empty))
      (let (mut tool_flags) (type Capabilities) (Std.Map.empty))
      (let (mut resource_flags) (type Capabilities) (Std.Map.empty))
      (let (mut prompt_flags) (type Capabilities) (Std.Map.empty))
      (if (let (Std.Option.Some hub) changes)
        (do
          (let yes (Std.Wire.Value.Bool true))
          (if (.tools hub) (set tool_flags (Std.Map.put tool_flags (~key "listChanged") (~value yes))))
          (if (.prompts hub) (set prompt_flags (Std.Map.put prompt_flags (~key "listChanged") (~value yes))))
          (if (.resources hub) (set resource_flags (Std.Map.put resource_flags (~key "listChanged") (~value yes))))
          (if (Std.Option.is_some (.accept hub))
            (set resource_flags (Std.Map.put resource_flags (~key "subscribe") (~value yes))))))
      (if (|| (> total_tools 0) (> (Std.Map.len tool_flags) 0))
        (set caps (Std.Map.put caps (~key "tools") (~value (Std.Wire.Value.Object tool_flags)))))
      (if (|| (> (Std.Map.len resource_flags) 0) (|| (> (Std.Array.len resources) 0) (> (Std.Array.len templates) 0)))
        (set caps (Std.Map.put caps (~key "resources") (~value (Std.Wire.Value.Object resource_flags)))))
      (if (|| (> (Std.Array.len prompts) 0) (> (Std.Map.len prompt_flags) 0))
        (set caps (Std.Map.put caps (~key "prompts") (~value (Std.Wire.Value.Object prompt_flags)))))
      (if logging
        (set caps (Std.Map.put caps (~key "logging") (~value (Std.Wire.Value.Object (Std.Map.empty))))))
      (if (Std.Option.is_some completions)
        (set caps (Std.Map.put caps (~key "completions") (~value (Std.Wire.Value.Object (Std.Map.empty))))))
      (let cache_copy (Std.Clone.clone cache))
      (let instructions_copy (Std.Clone.clone instructions))
      (let result_meta (ResultMeta .info info))
      (let encoded_meta
        (match (Std.Json.encode result_meta)
          ((error _) (error (:mcp.registry "Cannot encode result metadata")))
          (encoded (Std.Option.Some (EncodedMeta .info info .meta result_meta .json encoded)))))
      (let encoded_discovery (encode_discovery info instructions_copy cache_copy caps))
      (let encoded_tool_page
        (if (> total_tools 0)
          (match (Pagination.window "tools/list" (Std.Wire.Value.Object (Std.Map.empty)) total_tools page_size)
            ((error _) Std.Option.None)
            (window
              (do
                (let page (build_tool_page info cache_copy tools rich_tools blocks window))
                (match (Std.Json.encode page)
                  ((error _) Std.Option.None)
                  (encoded
                    (Std.Option.Some (EncodedToolPage
                      .info info
                      .cache cache_copy
                      .page_size page_size
                      .tools_len (Std.Array.len tools)
                      .rich_len (Std.Array.len rich_tools)
                      .blocks_len (Std.Array.len blocks)
                      .page page
                      .json encoded)))))))
          Std.Option.None))
      (Server
        .cache cache_copy
        .instructions instructions_copy .rich_tools rich_tools
        .page_size page_size .max_events max_events .inputs inputs .changes changes .completions completions
        .limit (CompletionLimit .maximum completions_per_second)
        .encoded_meta encoded_meta
        .encoded_discovery encoded_discovery
        .encoded_tool_page encoded_tool_page
        .tool_index tool_index
        .info info
        .capabilities caps .tools tools .blocks blocks .resources catalog .prompts prompts)))

  (fn encode_discovery
    ((info (at (global) Metadata.Implementation))
      (instructions (at (global) (Std.Option String)))
      (cache (at (global) CachePolicy))
      (capabilities (at (global) Capabilities)))
    (returns (at (global) (Std.Option EncodedDiscovery))) (effects) (errors)
    (do
      (let result
        (DiscoverResult
          .instructions instructions
          .ttl_ms (.ttl_ms cache)
          .scope (.scope cache)
          .versions [Protocol.version]
          .capabilities capabilities
          .meta (ResultMeta .info info)))
      (match (Std.Json.encode result)
        ((error _) Std.Option.None)
        (encoded (Std.Option.Some (EncodedDiscovery .result result .json encoded))))))

  (fn refresh_discovery
    (types 'ctx (effects 'e))
    ((registry (at (global) (Server 'ctx 'e))))
    (returns (at (global) (Server 'ctx 'e))) (effects) (errors)
    (with registry .encoded_discovery
      (encode_discovery (.info registry) (.instructions registry) (.cache registry) (.capabilities registry))))

  (type ResultMeta
    (record (.info (at (global) Metadata.Implementation) (meta (Std.Wire.name "io.modelcontextprotocol/serverInfo")))))

  (type DiscoverResult
    (record
      (.instructions (Std.Option String) (= Std.Option.None) (meta (Std.Wire.none Omit)))
      (.versions (Std.Array String) (meta (Std.Wire.name "supportedVersions")))
      (.capabilities Capabilities)
      (.meta ResultMeta (meta (Std.Wire.name "_meta")))
      (.kind String (= "complete") (meta (Std.Wire.name "resultType")))
      (.ttl_ms Int (= 0) (meta (Std.Wire.name "ttlMs")))
      (.scope String (= "private") (meta (Std.Wire.name "cacheScope")))))

  (fn cached
    (doc "List pages and resource reads carry the same July cache policy and server identity.")
    (types ('a Std.Wire.Encode))
    ((id Std.Wire.Value) (meta ResultMeta) (field String) (items (Std.Array 'a)) (?next_cursor String) (?cache CachePolicy (= (CachePolicy))))
    (returns (at (global) Std.Wire.Value)) (effects) (errors (:wire.encode Std.Wire.EncodeError))
    (do
      (let fields (Std.Map
        (=> "resultType" (Std.Wire.Value.String "complete"))
        (=> "ttlMs" (Std.Wire.Value.Number (Std.Int.to_string (.ttl_ms cache))))
        (=> "cacheScope" (Std.Wire.Value.String (.scope cache)))
        (=> "_meta" (Std.Wire.to_value meta))
        (=> field (Std.Wire.to_value items))))
      (Std.JsonRpc.ok id (Std.Wire.Value.Object
        (match next_cursor
          (Std.Option.None fields)
          ((Std.Option.Some token) (Std.Map.put fields (~key "nextCursor") (~value (Std.Wire.Value.String token)))))))))

  (fn list_result
    (doc "Project only entries in the requested page, including when the registry has many tools.")
    (types ('a Std.Wire.Encode))
    ((request Protocol.Request) (meta ResultMeta) (field String) (count Int) (page_size Int)
      (?cache CachePolicy (= (CachePolicy)))
      (~item (fn (Int) (at (global) 'a))))
    (returns (at (global) Std.Wire.Value)) (effects) (errors (:wire.encode Std.Wire.EncodeError))
    (match (Pagination.window (.method request) (.params request) count page_size)
      ((error (:mcp.params msg)) (Std.JsonRpc.err (.id request) Std.JsonRpc.invalid_params msg))
      (window
        (do
          (let items (type (Std.Array.Buf 'a)) (Std.Array.Buf.new))
          (let (mut index) (.start window))
          (while (< index (.end window))
            (Std.Array.Buf.push items (item index))
            (set index (+ index 1)))
          (cached (.id request) meta field (Std.Array.Buf.take items) ~cache (?next_cursor (.next_cursor window)))))))

  (type PromptResult
    (record
      (.messages (Std.Array Prompts.Message))
      (.description (Std.Option String) (meta (Std.Wire.none Omit)))
      (.meta ResultMeta (meta (Std.Wire.name "_meta")))
      (.kind String (= "complete") (meta (Std.Wire.name "resultType")))))

  (type CallResult (types 'a)
    (record
      (.content (Std.Array 'a))
      (.structured_content (Std.Option Std.Wire.Value)
        (meta (Std.Wire.none Omit) (Std.Wire.name "structuredContent")))
      (.is_error Bool (meta (Std.Wire.name "isError")))
      (.meta ResultMeta (meta (Std.Wire.name "_meta")))
      (.kind String (= "complete") (meta (Std.Wire.name "resultType")))))

  (type Call (record (.name String) (.args Std.Wire.Value)))

  (fn call_params ((params Std.Wire.Value) (?resumable Bool (= false)))
    (returns Call) (effects) (errors (:mcp.params String))
    (do
      (if (&& (Std.Bool.not resumable)
              (|| (Std.Option.is_some (Std.Wire.Value.get params "requestState"))
                  (Std.Option.is_some (Std.Wire.Value.get params "inputResponses"))))
        (error (:mcp.params "This server cannot resume calls with requestState or inputResponses")))
      (let name
        (match (Std.Wire.Value.get params "name")
          ((Std.Option.Some (Std.Wire.Value.String key)) key)
          (_ (error (:mcp.params "Expected a string tool name")))))
      (let args
        (match (Std.Wire.Value.get params "arguments")
          (Std.Option.None (JsonSchema.Builder.empty_object))
          ((Std.Option.Some (Std.Wire.Value.Object entries)) (Std.Wire.Value.Object entries))
          (_ (error (:mcp.params "Expected an arguments object")))))
      (Call .name name .args args)))

  (fn run_plain_tool
    (types 'ctx (effects 'e))
    ((tool (Mcp.Tool 'ctx 'e)) (call Call) (ctx 'ctx))
    (returns (at (global) Mcp.ToolResult)) (effects 'e) (errors)
    (match (tool.invoke (.args call) ctx)
      (result result)
      ((error (:mcp.invalid_args detail))
        (Mcp.ToolResult.error_text (interpolate "Invalid arguments for " (hole (.name call)) ": " (hole detail))))))

  (fn invoke
    (types 'ctx (effects 'e))
    ((tools (Std.Array (Mcp.Tool 'ctx 'e))) (params Std.Wire.Value) (ctx 'ctx))
    (returns (at (global) Mcp.ToolResult)) (effects 'e) (errors (:mcp.params String))
    (invoke_tool tools (call_params params) ctx))

  (fn invoke_tool
    (types 'ctx (effects 'e))
    ((tools (Std.Array (Mcp.Tool 'ctx 'e))) (call Call) (ctx 'ctx))
    (returns (at (global) Mcp.ToolResult)) (effects 'e) (errors (:mcp.params String))
    (match (Mcp.find_tool tools (.name call))
      ((Std.Option.Some found) (run_plain_tool found call ctx))
      (Std.Option.None (error (:mcp.params "Unknown tool. Use tools/list to see available names")))))

  (module (behavior derived (Std.Clone ResultMeta)))

  (type ToolPage
    (record
      (.tools (Std.Array Tools.Definition))
      (.next_cursor (Std.Option String) (meta (Std.Wire.none Omit) (Std.Wire.name "nextCursor")))
      (.meta ResultMeta (meta (Std.Wire.name "_meta")))
      (.kind String (= "complete") (meta (Std.Wire.name "resultType")))
      (.ttl_ms Int (= 0) (meta (Std.Wire.name "ttlMs")))
      (.scope String (= "private") (meta (Std.Wire.name "cacheScope")))))

  (type Output
    (doc "Keep typed replies intact until the transport chooses JSON or an in-memory value.")
    (variant
      (Discovery (Std.JsonRpc.OkResponse DiscoverResult))
      (CachedDiscovery Std.Wire.Value EncodedDiscovery)
      (Catalog (Std.JsonRpc.OkResponse ToolPage))
      (CachedCatalog Std.Wire.Value EncodedToolPage)
      (Text (Std.JsonRpc.OkResponse (CallResult Mcp.Content)))
      (Blocks (Std.JsonRpc.OkResponse (CallResult Std.Wire.Value)))
      (Value Std.Wire.Value)))

  (module (behavior canonical (Std.Wire.Encode Output))
    (fn encode (reply out)
      (match reply
        ((Output.Discovery response) (Std.Wire.Encode.encode response out))
        ((Output.CachedDiscovery id cached)
          (Std.Wire.Encode.encode
            (Std.JsonRpc.OkResponse .jsonrpc Std.JsonRpc.version .id id .result (.result cached)) out))
        ((Output.Catalog response) (Std.Wire.Encode.encode response out))
        ((Output.CachedCatalog id cached)
          (Std.Wire.Encode.encode
            (Std.JsonRpc.OkResponse .jsonrpc Std.JsonRpc.version .id id .result (.page cached)) out))
        ((Output.Text response) (Std.Wire.Encode.encode response out))
        ((Output.Blocks response) (Std.Wire.Encode.encode response out))
        ((Output.Value response) (Std.Wire.Encode.encode response out)))))

  (fn output_capacity ((reply Output)) (returns Int) (effects) (errors)
    ; Leave space for the envelope after a large first text block or pre-encoded
    ; discovery/catalog result. Escaping and additional blocks can still grow the buffer as usual.
    (match reply
      ((Output.CachedDiscovery _ cached) (+ 64 (Std.String.byte_len (.json cached))))
      ((Output.CachedCatalog _ cached) (+ 64 (Std.String.byte_len (.json cached))))
      ((Output.Text response) (when (Std.Bool.not (Std.Array.is_empty (.content (.result response)))))
        (match (Std.Array.at (.content (.result response)) 0)
          ((Mcp.Content.Text .text text) (+ 256 (Std.String.byte_len text)))))
      (_ 512)))

  (fn output_buffer ((reply Output)) (returns (at (global) Std.String.Buf)) (effects) (errors)
    (Std.String.Buf.new (~capacity (output_capacity reply))))

  (fn write_cached_result ((buf Std.String.Buf) (out Std.Json.Writer) (id Std.Wire.Value) (json String))
    (returns Unit) (effects) (errors (:wire.encode Std.Wire.EncodeError))
    (do
      (Std.String.Buf.push_str buf "{\"jsonrpc\":\"2.0\",\"id\":")
      (Std.Wire.Encode.encode id out)
      (Std.String.Buf.push_str buf ",\"result\":")
      (Std.String.Buf.push_str buf json)
      (Std.String.Buf.push_str buf "}")))

  (fn write_output
    (doc "Serialize a dispatched reply into a transport buffer. Immutable metadata, discovery, and page-1 tool catalogs may be pre-encoded; dynamic values always go through the JSON writer.")
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (buf Std.String.Buf) (reply Output))
    (returns Unit) (effects) (errors (:wire.encode Std.Wire.EncodeError))
    (do
      (let out (Std.Json.Writer.of_builder buf 0))
      (match reply
        ((Output.CachedDiscovery id cached)
          (write_cached_result buf out id (.json cached)))
        ((Output.CachedCatalog id cached)
          (write_cached_result buf out id (.json cached)))
        ((Output.Text response)
          (match (.encoded_meta server)
            ((Std.Option.Some cached)
              (when (&& (== (.jsonrpc response) Std.JsonRpc.version)
                (&& (== (.kind (.result response)) "complete")
                    (== (.info (.meta (.result response))) (.info cached)))))
              (do
                (let result (.result response))
                (Std.String.Buf.push_str buf "{\"jsonrpc\":\"2.0\",\"id\":")
                (Std.Wire.Encode.encode (.id response) out)
                (Std.String.Buf.push_str buf ",\"result\":{\"content\":[")
                (let (mut first) true)
                (for (item (.content result))
                  (match item
                    ((Mcp.Content.Text .text text)
                      (do
                        (if (Std.Bool.not first) (Std.String.Buf.push_str buf ","))
                        (Std.String.Buf.push_str buf "{\"type\":\"text\",\"text\":")
                        (Std.Json.Writer.push_quoted buf text)
                        (Std.String.Buf.push_str buf "}")
                        (set first false)))))
                (Std.String.Buf.push_str buf "]")
                (if (let (Std.Option.Some structured) (.structured_content result))
                  (do (Std.String.Buf.push_str buf ",\"structuredContent\":")
                      (Std.Wire.Encode.encode structured out)))
                (Std.String.Buf.push_str buf (if (.is_error result) ",\"isError\":true" ",\"isError\":false"))
                (Std.String.Buf.push_str buf ",\"resultType\":\"complete\",\"_meta\":")
                (Std.String.Buf.push_str buf (.json cached))
                (Std.String.Buf.push_str buf "}}")))
            (_ (Std.Wire.Encode.encode reply out))))
        (_ (Std.Wire.Encode.encode reply out)))))

  (fn output_value ((reply (at (global) Output))) (returns (at (global) Std.Wire.Value))
    (effects) (errors (:wire.encode Std.Wire.EncodeError))
    (match reply
      ((Output.Value response) response)
      (_ (Std.Wire.to_value reply))))

  (fn build_tool_page
    (types 'ctx (effects 'e))
    ((info (at (global) Metadata.Implementation))
      (cache (at (global) CachePolicy))
      (tools (at (global) (Std.Array (Mcp.Tool 'ctx 'e))))
      (rich_tools (at (global) (Std.Array (Tools.Tool 'ctx 'e))))
      (blocks (at (global) (Std.Array BlockTools.Tool)))
      (window Pagination.Window))
    (returns (at (global) ToolPage)) (effects) (errors)
    (do
      (let count (Std.Array.len tools))
      (let dynamic_end (+ count (Std.Array.len rich_tools)))
      (let page (type (Std.Array.Buf Tools.Definition))
        (Std.Array.Buf.new (~capacity (- (.end window) (.start window)))))
      (let (mut i) (.start window))
      (while (< i (.end window))
        (Std.Array.Buf.push page
          (if (< i count)
            (do
              (let t (Std.Array.at tools i))
              (Tools.Definition .name (.name t) .description (Std.Option.Some (.description t)) .input_schema (.input_schema t)))
            (if (< i dynamic_end)
              (.definition (Std.Array.at rich_tools (- i count)))
              (do
                (let t (Std.Array.at blocks (- i dynamic_end)))
                (Tools.Definition .name (.name t) .description (Std.Option.Some (.description t))
                  .input_schema (Mcp.schema_of .a Mcp.NoArgs))))))
        (set i (+ i 1)))
      (ToolPage .meta (ResultMeta .info info)
        .ttl_ms (.ttl_ms cache) .scope (.scope cache)
        .tools (Std.Array.Buf.take page) .next_cursor (.next_cursor window))))

  (fn is_first_page_params ((params Std.Wire.Value)) (returns Bool) (effects) (errors)
    (match params
      ((Std.Wire.Value.Object entries) (Std.Bool.not (Std.Map.contains entries "cursor")))
      (_ false)))

  (fn tool_page_fresh
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (cached EncodedToolPage))
    (returns Bool) (effects) (errors)
    (&& (== (.tools_len cached) (Std.Array.len (.tools registry)))
      (&& (== (.rich_len cached) (Std.Array.len (.rich_tools registry)))
        (&& (== (.blocks_len cached) (Std.Array.len (.blocks registry)))
          (&& (== (.page_size cached) (.page_size registry))
            (&& (== (.cache cached) (.cache registry))
              (== (.info cached) (.info registry))))))))

  (fn tool_page
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (request Protocol.Request))
    (returns (at (global) Output)) (effects) (errors (:mcp.params String))
    (match (.encoded_tool_page registry)
      ((Std.Option.Some cached)
        (when (&& (== (.method request) "tools/list")
          (&& (is_first_page_params (.params request))
              (tool_page_fresh registry cached))))
        (Output.CachedCatalog (Std.Clone.clone (.id request)) cached))
      (_
        (do
          (let tools (.tools registry))
          (let rich_tools (.rich_tools registry))
          (let blocks (.blocks registry))
          (let total (+ (+ (Std.Array.len tools) (Std.Array.len rich_tools)) (Std.Array.len blocks)))
          (let window (Pagination.window (.method request) (.params request) total (.page_size registry)))
          (Output.Catalog (Std.JsonRpc.OkResponse .jsonrpc Std.JsonRpc.version .id (Std.Clone.clone (.id request))
            .result (build_tool_page (.info registry) (.cache registry) tools rich_tools blocks window)))))))

  (fn discovery_fresh
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (cached DiscoverResult))
    (returns Bool) (effects) (errors)
    (&& (== (.info (.meta cached)) (.info registry))
      (&& (== (.instructions cached) (.instructions registry))
        (&& (== (.ttl_ms cached) (.ttl_ms (.cache registry)))
          (&& (== (.scope cached) (.scope (.cache registry)))
            (== (.capabilities cached) (.capabilities registry)))))))

  (fn discovery_output
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (request Protocol.Request))
    (returns (at (global) Output)) (effects) (errors)
    (do
      (let id (Std.Clone.clone (.id request)))
      (match (.encoded_discovery registry)
        ((Std.Option.Some cached)
          (when (discovery_fresh registry (.result cached)))
          (Output.CachedDiscovery id cached))
        (_
          (Output.Discovery (Std.JsonRpc.OkResponse .jsonrpc Std.JsonRpc.version .id id
            .result (DiscoverResult .instructions (.instructions registry)
              .ttl_ms (.ttl_ms (.cache registry)) .scope (.scope (.cache registry))
              .versions [Protocol.version] .capabilities (.capabilities registry)
              .meta (ResultMeta .info (.info registry)))))))))

  (fn plain_output
    (types 'ctx (effects 'e))
    ((tool (Mcp.Tool 'ctx 'e)) (call Call) (id (at (global) Std.Wire.Value)) (ctx 'ctx) (meta (at (global) ResultMeta)))
    (returns (at (global) Output)) (effects 'e) (errors)
    (do
      (let result (run_plain_tool tool call ctx))
      (Output.Text (Std.JsonRpc.OkResponse .jsonrpc Std.JsonRpc.version .id id
        .result (CallResult .meta meta .content (.content result)
          .structured_content (.structured_content result) .is_error (.is_error result))))))

  (fn rich_output
    (types 'ctx (effects 'e))
    ((tool (Tools.Tool 'ctx 'e)) (call Call) (id (at (global) Std.Wire.Value)) (ctx 'ctx) (meta (at (global) ResultMeta)))
    (returns (at (global) Output)) (effects 'e) (errors (:wire.encode Std.Wire.EncodeError))
    (do
      (let result (tool.invoke (.args call) ctx))
      (if (|| (Std.Bool.not (Std.Array.all (.content result) (~f PromptContent.valid_block)))
              (&& (Std.Option.is_some (.output_schema (.definition tool)))
                (&& (Std.Bool.not (.is_error result)) (Std.Option.is_none (.structured_content result)))))
        (Output.Value (Std.JsonRpc.err id Std.JsonRpc.internal_error "Invalid tool result"))
        (Output.Blocks (Std.JsonRpc.OkResponse .jsonrpc Std.JsonRpc.version .id id
          .result (CallResult .meta meta .content (.content result)
            .structured_content (.structured_content result) .is_error (.is_error result)))))))

  (fn block_output
    ((block BlockTools.Tool) (call Call) (id (at (global) Std.Wire.Value)) (meta (at (global) ResultMeta)))
    (returns (at (global) Output)) (effects) (errors)
    (do
      (let bad (!= (.args call) (JsonSchema.Builder.empty_object)))
      (Output.Blocks (Std.JsonRpc.OkResponse .jsonrpc Std.JsonRpc.version .id id
        .result (CallResult .meta meta .structured_content Std.Option.None
          .content (if bad [(Prompts.text_content "Expected an empty arguments object")] (.content block))
          .is_error (|| bad (.is_error block)))))))

  (fn call_output_non_plain
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (call Call) (id (at (global) Std.Wire.Value)) (ctx 'ctx) (meta (at (global) ResultMeta)))
    (returns (at (global) Output)) (effects 'e)
    (errors (:wire.encode Std.Wire.EncodeError) (:mcp.params String))
    (do
      (let name (.name call))
      (let rich
        (if (Std.Array.is_empty (.rich_tools registry))
          Std.Option.None
          (Std.Array.find (.rich_tools registry)
            (~f (fn ((tool (Tools.Tool 'ctx 'e))) (== (.name (.definition tool)) name))))))
      (match rich
        ((Std.Option.Some tool) (rich_output tool call id ctx meta))
        (Std.Option.None
          (if (Std.Array.is_empty (.blocks registry))
            (error (:mcp.params "Unknown tool. Use tools/list to see available names"))
            (match (BlockTools.find (.blocks registry) name)
              ((Std.Option.Some block) (block_output block call id meta))
              (Std.Option.None (error (:mcp.params "Unknown tool. Use tools/list to see available names")))))))))

  (fn call_output_linear
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (call Call) (id (at (global) Std.Wire.Value)) (ctx 'ctx) (meta (at (global) ResultMeta)))
    (returns (at (global) Output)) (effects 'e)
    (errors (:wire.encode Std.Wire.EncodeError) (:mcp.params String))
    (if (Std.Bool.not (Std.Array.is_empty (.tools registry)))
      (match (Mcp.find_tool (.tools registry) (.name call))
        ((Std.Option.Some tool) (plain_output tool call id ctx meta))
        (Std.Option.None (call_output_non_plain registry call id ctx meta)))
      (call_output_non_plain registry call id ctx meta)))

  (fn call_output
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx) (meta (at (global) ResultMeta)))
    (returns (at (global) Output)) (effects 'e)
    (errors (:wire.encode Std.Wire.EncodeError) (:mcp.params String))
    (do
      (let call (call_params (.params request)))
      (let id (Std.Clone.clone (.id request)))
      (let index (.tool_index registry))
      (let index_len (Std.HashMap.len index))
      (if (> index_len 0)
        (do
          (let tools (.tools registry))
          (let rich_tools (.rich_tools registry))
          (let blocks (.blocks registry))
          (let total (+ (+ (Std.Array.len tools) (Std.Array.len rich_tools)) (Std.Array.len blocks)))
          (if (== index_len total)
            (match (Std.HashMap.get index (.name call))
              ((Std.Option.Some (ToolSlot.Plain i))
                (when (&& (>= i 0) (&& (< i (Std.Array.len tools))
                          (== (.name (Std.Array.at tools i)) (.name call)))))
                (plain_output (Std.Array.at tools i) call id ctx meta))
              ((Std.Option.Some (ToolSlot.Rich i))
                (when (&& (>= i 0) (&& (< i (Std.Array.len rich_tools))
                          (== (.name (.definition (Std.Array.at rich_tools i))) (.name call)))))
                (rich_output (Std.Array.at rich_tools i) call id ctx meta))
              ((Std.Option.Some (ToolSlot.Block i))
                (when (&& (>= i 0) (&& (< i (Std.Array.len blocks))
                          (== (.name (Std.Array.at blocks i)) (.name call)))))
                (block_output (Std.Array.at blocks i) call id meta))
              (_ (call_output_linear registry call id ctx meta)))
            (call_output_linear registry call id ctx meta)))
        (call_output_linear registry call id ctx meta))))

  (fn call_tool
    (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx) (meta (at (global) ResultMeta)))
    (returns (at (global) Std.Wire.Value)) (effects 'e)
    (errors (:wire.encode Std.Wire.EncodeError) (:mcp.params String))
    (output_value (call_output registry request ctx meta)))

  (type Method
    (variant Discover ListTools CallTool ListResources ListTemplates ReadResource ListPrompts GetPrompt Complete Listen Unknown))

  (fn supports_changes ((caps Capabilities)) (returns Bool) (effects) (errors)
    (Std.Array.any ["tools" "prompts" "resources"]
      (~f (fn ((key String))
        (match (Std.Map.get caps key)
          ((Std.Option.Some flags)
            (|| (== (Std.Wire.Value.get flags "listChanged") (Std.Option.Some (Std.Wire.Value.Bool true)))
              (&& (== key "resources")
                (== (Std.Wire.Value.get flags "subscribe") (Std.Option.Some (Std.Wire.Value.Bool true))))))
          (_ false))))))

  (fn method ((caps Capabilities) (name String)) (returns Method) (effects) (errors)
    (match name
      ("server/discover" Method.Discover)
      ("tools/list" (when (Std.Map.contains caps "tools")) Method.ListTools)
      ("tools/call" (when (Std.Map.contains caps "tools")) Method.CallTool)
      ("resources/list" (when (Std.Map.contains caps "resources")) Method.ListResources)
      ("resources/templates/list" (when (Std.Map.contains caps "resources")) Method.ListTemplates)
      ("resources/read" (when (Std.Map.contains caps "resources")) Method.ReadResource)
      ("prompts/list" (when (Std.Map.contains caps "prompts")) Method.ListPrompts)
      ("prompts/get" (when (Std.Map.contains caps "prompts")) Method.GetPrompt)
      ("completion/complete" (when (Std.Map.contains caps "completions")) Method.Complete)
      ("subscriptions/listen" (when (|| (supports_changes caps) (Tasks.enabled caps))) Method.Listen)
      (_ Method.Unknown)))

  (fn read_resource
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx) (meta ResultMeta))
    (returns (at (global) Std.Wire.Value)) (effects 'e) (errors (:wire.encode Std.Wire.EncodeError))
    (do
      (let id (.id request))
      (let params (.params request))
      (match (Std.Wire.Value.get params "uri")
        ((Std.Option.Some (Std.Wire.Value.String uri))
          (match (Resources.read (.resources server) uri ctx)
            ((error :mcp.not_found)
              (Protocol.error_response (Std.Option.Some id) Std.JsonRpc.invalid_params "Resource not found"
                (~data (Std.Wire.Value.Object (Std.Map (=> "uri" (Std.Wire.Value.String uri)))))))
            ((error (:mcp.params msg)) (Std.JsonRpc.err id Std.JsonRpc.invalid_params msg))
            ((error (:mcp.internal _)) (Std.JsonRpc.err id Std.JsonRpc.internal_error "Resource read failed"))
            (items (cached id meta "contents" items (~cache (.cache server))))))
        (_ (Std.JsonRpc.err id Std.JsonRpc.invalid_params "Expected a resource URI string")))))

  (fn can_suggest (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (query Completions.Query))
    (returns Bool) (effects) (errors (:mcp.params String))
    (do
      (let key (.name query))
      (match (.reference query)
        ((Completions.Reference.Prompt name)
          (match (Prompts.find (.prompts registry) name)
            (Std.Option.None (error (:mcp.params "Unknown prompt. See prompts/list")))
            ((Std.Option.Some prompt)
              (if (Std.Bool.not (Std.Array.any
                    (Std.Option.with_default (.arguments (.definition prompt)) (~default (Std.Array.empty)))
                    (~f (fn ((arg Prompts.Argument)) (== (.name arg) key)))))
                (error (:mcp.params "Unknown prompt argument"))
                true))))
        ; A registered static resource has no template variables to complete.
        ((Completions.Reference.Resource uri)
          (when (Std.Option.is_some (Resources.find (.resources registry) uri))) false)
        ((Completions.Reference.Resource uri)
          (match (Std.Array.find (.routes (.resources registry))
              (~f (fn ((route (Resources.Route 'ctx 'e))) (== (.uri_template (.definition (.template route))) uri))))
            (Std.Option.None (error (:mcp.params "Unknown resource template. See resources/templates/list")))
            ((Std.Option.Some route)
              (if (Std.Bool.not (Std.Array.any (.segments (.pattern route))
                    (~f (fn ((seg ResourceUri.Segment)) (== seg (ResourceUri.Segment.Variable key))))))
                (error (:mcp.params "Unknown resource template argument"))
                true)))))))

  (fn suggest (types 'ctx (effects 'e))
    ((registry (Server 'ctx 'e)) (params Std.Wire.Value) (ctx 'ctx))
    (returns (at (global) Completions.Suggestions)) (effects 'e) (errors (:mcp.params String) (:mcp.internal String))
    (do
      (let query (Completions.parse params))
      (if (can_suggest registry query)
        (match (.completions registry)
          (Std.Option.None (error (:mcp.internal "Missing completion provider")))
          ((Std.Option.Some handler) (Completions.complete handler query ctx)))
        (Completions.Suggestions .values (Std.Array.empty)))))

  (type CompletionResult
    (record (.completion Completions.Suggestions) (.meta ResultMeta (meta (Std.Wire.name "_meta")))
      (.kind String (= "complete") (meta (Std.Wire.name "resultType")))))

  (type Prepared (types 'ctx) (meta (derive None))
    (variant (Run Protocol.Request 'ctx) (Reply (at (global) Std.Wire.Value))))

  (fn prepare_inputs
    (doc "Resolve the next round before committing transport headers or invoking application handlers.")
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx))
    (returns (Prepared 'ctx)) (effects 'e) (errors)
    (match (.inputs server)
      ((Std.Option.Some handle)
        (when (&& (Inputs.eligible (.method request))
                  (!= (method (.capabilities server) (.method request)) Method.Unknown)))
        (match (handle request ctx)
          ((error (:mcp.params msg))
            (Prepared.Reply (Protocol.error_response (Std.Option.Some (.id request)) Std.JsonRpc.invalid_params msg)))
          ((error (:mcp.internal _))
            (Prepared.Reply (Protocol.error_response (Std.Option.Some (.id request)) Std.JsonRpc.internal_error "Input handling failed")))
          (InputServer.Step.Pass (Prepared.Run request ctx))
          ((InputServer.Step.Need round) (Prepared.Reply (InputServer.response request round)))
          ((InputServer.Step.Ready next)
            (match (.params request)
              ((Std.Wire.Value.Object fields)
                (Prepared.Run (with request .params (Std.Wire.Value.Object (Inputs.strip fields))) next))
              (_ (Prepared.Reply (Protocol.error_response (Std.Option.Some (.id request)) Std.JsonRpc.invalid_params "Expected a params object")))))))
      (_ (Prepared.Run request ctx))))

  (fn dispatch
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx))
    (returns (at (global) Std.Wire.Value)) (effects 'e) (errors (:wire.encode Std.Wire.EncodeError))
    (output_value (dispatch_output server request ctx)))

  (fn dispatch_output
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx))
    (returns (at (global) Output)) (effects 'e) (errors (:wire.encode Std.Wire.EncodeError))
    (match (prepare_inputs server request ctx)
      ((Prepared.Reply reply) (Output.Value reply))
      ((Prepared.Run req current) (output_ready server req current))))

  (fn dispatch_ready
    (doc "Handle one validated July request. Direct calls, reads and prompt renders require no handshake.")
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx))
    (returns (at (global) Std.Wire.Value)) (effects 'e) (errors (:wire.encode Std.Wire.EncodeError))
    (output_value (output_ready server request ctx)))

  (fn output_ready
    (doc "Handle one validated July request. Direct calls, reads and prompt renders require no handshake.")
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx))
    (returns (at (global) Output)) (effects 'e) (errors (:wire.encode Std.Wire.EncodeError))
    (do
      (let action (method (.capabilities server) (.method request)))
      (match (match action
          (Method.CallTool
            (do
              (let meta
                (match (.encoded_meta server)
                  ((Std.Option.Some cached) (when (== (.info cached) (.info server))) (.meta cached))
                  (_ (ResultMeta .info (.info server)))))
              (call_output server request ctx meta)))
          (Method.ListTools (tool_page server request))
          (Method.Discover (discovery_output server request))
          (_ (Output.Value (other_result server request ctx action))))
        ((error (:mcp.params msg)) (Output.Value (Std.JsonRpc.err (.id request) Std.JsonRpc.invalid_params msg)))
        (reply reply))))

  (fn other_result
    (types 'ctx (effects 'e))
    ((server (Server 'ctx 'e)) (request Protocol.Request) (ctx 'ctx) (action Method))
    (returns (at (global) Std.Wire.Value)) (effects 'e) (errors (:wire.encode Std.Wire.EncodeError))
    (do
      (let id (.id request))
      (let params (.params request))
      (let meta (ResultMeta .info (.info server)))
      (match action
        (Method.ListResources
          (list_result request meta "resources" (Std.Array.len (.resources (.resources server))) (.page_size server)
            (~cache (.cache server)) (~item (fn ((i Int)) (returns (at (global) Resources.Definition))
              (.definition (Std.Array.at (.resources (.resources server)) i))))))
        (Method.ListTemplates
          (list_result request meta "resourceTemplates" (Std.Array.len (.routes (.resources server))) (.page_size server)
            (~cache (.cache server)) (~item (fn ((i Int)) (returns (at (global) Resources.TemplateDefinition))
              (.definition (.template (Std.Array.at (.routes (.resources server)) i)))))))
        (Method.ListPrompts
          (list_result request meta "prompts" (Std.Array.len (.prompts server)) (.page_size server)
            (~cache (.cache server)) (~item (fn ((i Int)) (returns (at (global) Prompts.Definition))
              (.definition (Std.Array.at (.prompts server) i))))))
        (Method.Complete
          (match (suggest server params ctx)
            ((error (:mcp.params msg)) (Std.JsonRpc.err id Std.JsonRpc.invalid_params msg))
            ((error (:mcp.internal _)) (Std.JsonRpc.err id Std.JsonRpc.internal_error "Completion failed"))
            (result (Std.JsonRpc.ok id (CompletionResult .completion result .meta meta)))))
        (Method.Listen
          (Std.JsonRpc.err id Std.JsonRpc.invalid_request "subscriptions/listen requires a streaming transport"))
        (Method.ReadResource
          (when (|| (Std.Option.is_some (Std.Wire.Value.get params "requestState"))
                    (Std.Option.is_some (Std.Wire.Value.get params "inputResponses"))))
          (Std.JsonRpc.err id Std.JsonRpc.invalid_params "This server cannot resume a resource read"))
        (Method.ReadResource (read_resource server request ctx meta))
        (Method.GetPrompt
          (match (Prompts.get (.prompts server) params ctx)
            ((error (:mcp.params msg)) (Std.JsonRpc.err id Std.JsonRpc.invalid_params msg))
            ((error (:mcp.internal _)) (Std.JsonRpc.err id Std.JsonRpc.internal_error "Prompt rendering failed"))
            (result
              (if (PromptContent.valid (.messages result))
                (Std.JsonRpc.ok id
                  (PromptResult .messages (.messages result) .description (.description result) .meta meta))
                (Std.JsonRpc.err id Std.JsonRpc.internal_error "Prompt returned invalid messages")))))
        (_ (Std.JsonRpc.err id Std.JsonRpc.method_not_found (++ "Method not found in MCP " Protocol.version)))))))
