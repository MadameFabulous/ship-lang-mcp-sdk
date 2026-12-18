(mount Std)
(mount McpSdk)

(add
  (let usage "Usage: mcp-client [--timeout-ms MS] [--inputs] [--log-level LEVEL] [--progress] [--bearer-env NAME | --oauth-grant ISSUER ENV | --oauth ISSUER CLIENT_ID REDIRECT_URI [--dpop-env NAME] [--offline-access] [--client-secret-env METHOD NAME] | --oauth-register REDIRECT_URI [--dpop-env NAME] [--offline-access]] [--call TOOL JSON ... | [--wait-ms MS] --task (call TOOL JSON | start TOOL JSON | get ID | wait ID | update ID JSON | cancel ID) | --resources | --templates | --read URI | --prompts | --prompt NAME JSON | --complete JSON | --listen FILTER_JSON [--count N]] (--http URL | SERVER [ARG ...])")
  (type Invocation (record (.name String) (.args Std.Wire.Value)))
  (type Action (variant Tools Resources Templates Prompts (Calls (Std.Array Invocation))
    (Complete McpSdk.Completions.Query) (Listen McpSdk.Subscriptions.Filter Int)
    (Read String) (Prompt String (Std.Map String String)) (Task TaskCommand.Verb (Std.Option Int))))

  (type Output (meta (derive None))
    (record (.buf (mut (at (global) Std.Bytes.Buf)))))

  (fn new_output () (returns (at (global) Output)) (effects) (errors)
    (Output .buf (Std.Bytes.Buf.new (~capacity 512))))

  (fn flush_output ((out (at (local) Output)))
    (returns Unit) (effects Std.Console.Service) (errors)
    (do
      (let buf (.buf out))
      (let _ (Std.Bytes.Buf.with_slice buf
        (~f (fn ((slice (at (local) Std.Bytes.Slice)))
          (do (Std.Console.Service.write_bytes slice) ())))))
      (if (> (Std.Bytes.Buf.len buf) 65536)
        (set (.buf out) (Std.Bytes.Buf.new (~capacity 512)))
        (Std.Bytes.Buf.clear buf))))

  (fn show_value ((out (at (local) Output)) (raw Std.Wire.Value))
    (returns Unit) (effects Std.Console.Service) (errors (:mcp.client String))
    (match (Std.Json.encode raw)
      (text
        (do
          (let buf (.buf out))
          (Std.Bytes.Buf.clear buf)
          (Std.Bytes.Buf.push buf text)
          (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int 10))
          (flush_output out)))
      ((error _) (error (:mcp.client "Cannot print JSON result")))))

  (fn show_result
    ((out (at (local) Output)) (span_opt (Std.Option McpSdk.Response.RawSpan)) (raw Std.Wire.Value))
    (returns Unit) (effects Std.Console.Service) (errors (:mcp.client String))
    (match span_opt
      ((Std.Option.Some span)
        (do
          (let buf (.buf out))
          (Std.Bytes.Buf.clear buf)
          (Std.Bytes.Buf.push buf
            (Std.Bytes.Slice.take
              (Std.Bytes.Slice.drop (.bytes span) (~count (.start span)))
              (~count (- (.end span) (.start span)))))
          (Std.Bytes.Buf.push_byte buf (Std.Byte.from_int 10))
          (flush_output out)))
      (Std.Option.None (show_value out raw))))

  (fn show_page (types (effects 'e))
    ((out (at (local) Output)) (session (at (local) (McpSdk.Client.Connection 'e))) (action Action) (cursor (Std.Option String)))
    (returns (at (global) (Std.Option String))) (effects Std.Console.Service 'e) (errors McpSdk.Client.Errors)
    (match action
      (Action.Resources
        (do
          (let page (McpSdk.Client.list_resources session (?cursor cursor)))
          (show_result out (McpSdk.Client.take_last_result_json session) (.raw page))
          (.next_cursor page)))
      (Action.Templates
        (do
          (let page (McpSdk.Client.list_resource_templates session (?cursor cursor)))
          (show_result out (McpSdk.Client.take_last_result_json session) (.raw page))
          (.next_cursor page)))
      (Action.Prompts
        (do
          (let page (McpSdk.Client.list_prompts session (?cursor cursor)))
          (show_result out (McpSdk.Client.take_last_result_json session) (.raw page))
          (.next_cursor page)))
      (_
        (do
          (let page (McpSdk.Client.list_tools session (?cursor cursor)))
          (show_result out (McpSdk.Client.take_last_result_json session) (.raw page))
          (.next_cursor page)))))

  (fn inspect (types (effects 'e)) ((session (at (local) (McpSdk.Client.Connection 'e))) (action Action))
    (returns Unit) (effects Std.Console.Service Std.Reactor.Service Std.Time.Clock.Service 'e) (errors McpSdk.Client.Errors)
    (do
      (let out (new_output))
      (let discovery (McpSdk.Client.discover session))
      (show_result out (McpSdk.Client.take_last_result_json session) (.raw discovery))
      (if (let (Action.Task verb wait_ms) action)
        (TaskCommand.run session discovery verb wait_ms))
      (let capability
        (match action
          ((Action.Complete _) "completions")
          ((or Action.Resources Action.Templates (Action.Read _)) "resources")
          ((or Action.Prompts (Action.Prompt _ _)) "prompts")
          (_ "tools")))
      (if (|| (matches action (or (Action.Listen _ _) (Action.Task _ _))) (Std.Map.contains (.capabilities discovery) capability))
        (match action
          ((Action.Task _ _) ())
          ((Action.Complete query)
            (do
              (let res (McpSdk.Client.complete session query))
              (show_result out (McpSdk.Client.take_last_result_json session) (.raw res))))
          ((Action.Listen filter limit)
            (do
              (let (mut remaining) limit)
              (match (McpSdk.Client.listen session filter)
                (_ ())
                ((effect (McpSdk.ClientStream.Deliver _ raw))
                  (do
                    (show_value out raw)
                    (Std.Console.Service.flush)
                    (if (> remaining 0) (set remaining (- remaining 1)))
                    (|| (== limit 0) (> remaining 0)))))))
          ((Action.Read uri)
            (do
              (let res (McpSdk.Client.read_resource session ~uri))
              (show_result out (McpSdk.Client.take_last_result_json session) (.raw res))))
          ((Action.Prompt name args)
            (do
              (let res (McpSdk.Client.get_prompt session ~name (~arguments args)))
              (show_result out (McpSdk.Client.take_last_result_json session) (.raw res))))
          (_
            (do
              (let (mut seen) (type (Std.Set String)) (Std.Set.empty))
              (let (mut cursor) (show_page out session action Std.Option.None))
              (while (Std.Option.is_some cursor)
                (let key (Std.Option.with_default cursor (~default "")))
                (if (Std.Set.contains seen key) (error (:mcp.protocol "Repeated cursor")))
                (if (>= (Std.Set.len seen) 99) (error (:mcp.client "Stopped after 100 list pages")))
                (set seen (Std.Set.add seen key))
                (set cursor (show_page out session action cursor)))
              (if (let (Action.Calls calls) action)
                (for (call calls)
                  (let res (McpSdk.Client.call_tool session (~name (.name call)) (~arguments (.args call))))
                  (show_result out (McpSdk.Client.take_last_result_json session) (.raw res)))))))
        (if (Std.Bool.not (matches action Action.Tools))
          (error (:mcp.client (++ "Server does not advertise " capability)))))))

  (type Network (effects Std.Env.Service Std.Net.Tcp.Service Std.Crypto.KeyExchange.Service))

  (fn http ((url String) (timeout_ms Int) (action Action) (interactive Bool)
      (mode Access.Mode) (reader (at (global) Answers.Reader))
      (events (at (global) (Std.Option Reporting.Observer))))
    (returns Unit) (effects Network Std.Reactor.Service Std.Time.Clock.Service Answers.Effects) (errors McpSdk.Client.Errors)
    (provide ((Std.Net.Live Std.Net.Service))
      (let authorization (Access.bearer mode))
      (let oauth (Access.oauth mode url timeout_ms reader))
      (let endpoint (match (Std.Url.Web.parse url)
        ((error (:invalid_url msg)) (error (:mcp.client msg)))
        (parsed parsed)))
      (let origin (Std.Url.Web.origin endpoint))
      (let defaults (with (Std.Http.ClientConfig.default) .auto_gzip false))
      ; Live loads system roots eagerly. Plain HTTP never follows redirects,
      ; but an OAuth provider can contact an HTTPS issuer on this same client.
      (let cfg (match (tuple (Std.Url.Web.scheme endpoint) oauth)
        ((tuple Std.Url.Scheme.Http Std.Option.None) (with defaults .tls_roots Std.Tls.Roots.Bundled))
        (_ defaults)))
      (match (provide (((Std.Http.Client.Live cfg) Std.Http.Client.Service))
          (McpSdk.HttpClient.with_http url ~timeout_ms (?authorization authorization) (?oauth oauth)
            (?events events) (?inputs (Answers.handler interactive origin reader))
            (~use (fn ((s (at (local) (McpSdk.Client.Connection (effects McpSdk.HttpClient.Effects Answers.Effects))))) (inspect s action)))))
        ((error (:http err)) (error (:mcp.transport (.message err))))
        (value value))))

  (fn arguments ((json String)) (returns (at (global) Std.Wire.Value)) (effects) (errors (:mcp.client String))
    (match (Std.Json.parse json)
      ((Std.Wire.Value.Object fields) (Std.Wire.Value.Object fields))
      (_ (error (:mcp.client "Expected a JSON object of arguments")))
      ((error _) (error (:mcp.client "Invalid argument JSON")))))

  (fn parse_action ((args (at (global) (Std.Array String))) (index Int))
    (returns (at (global) (tuple Action Int))) (effects) (errors (:mcp.client String))
    (do
      (let n (Std.Array.len args))
      (if (< (- n index) 3) (error (:mcp.client usage)))
      (let flag (Std.Array.at args index))
      (let raw
        (match (Std.Json.parse (Std.Array.at args (+ index 1)))
          (value value)
          ((error _) (error (:mcp.client (++ "Expected valid JSON after " flag))))))
      (let next (+ index 2))
      (if (== flag "--complete")
        (match (McpSdk.Completions.parse raw)
          ((error (:mcp.params msg)) (error (:mcp.client msg)))
          (parsed (tuple (Action.Complete parsed) next)))
        (do
          (let requested
            (match (McpSdk.Subscriptions.parse_filter raw)
              ((error (:mcp.params msg)) (error (:mcp.client msg)))
              (parsed parsed)))
          (if (== (Std.Array.at args next) "--count")
            (do
              (if (< (- n next) 3) (error (:mcp.client usage)))
              (match (Std.String.to_int (Std.Array.at args (+ next 1)))
                ((Std.Option.Some size) (when (> size 0)) (tuple (Action.Listen requested size) (+ next 2)))
                (_ (error (:mcp.client "Expected a positive --count")))))
            (tuple (Action.Listen requested 0) next))))))

  (fn run ((args (at (global) (Std.Array String))))
    (returns Unit) (effects McpSdk.Client.Effects Network Answers.Effects) (errors McpSdk.Client.Errors)
    (do
      (let n (Std.Array.len args))
      (let (mut index) 0)
      (let (mut timeout_ms) 30000)
      (let (mut mode) Access.Mode.Public)
      (let (mut action) Action.Tools)
      (let (mut interactive) false)
      (let (mut progress) false)
      (let (mut wait_ms) (type (Std.Option Int)) Std.Option.None)
      (let (mut level) (type (Std.Option McpSdk.Logging.Level)) Std.Option.None)
      (while (&& (< index n) (matches (Std.Array.at args index) (or "--inputs" "--progress" "--timeout-ms" "--wait-ms" "--log-level"
          "--oauth" "--oauth-grant" "--dpop-env" "--oauth-register" "--bearer-env" "--offline-access" "--client-secret-env")))
        (let option (Std.Array.at args index))
        (set index (+ index 1))
        (match option
          ("--inputs" (set interactive true))
          ("--progress" (set progress true))
          ((or "--oauth" "--oauth-grant" "--dpop-env" "--oauth-register" "--bearer-env" "--offline-access" "--client-secret-env")
            (do
              (let (tuple configured next) (Access.option mode args index))
              (set mode configured)
              (set index next)))
          (_
            (do
              (if (>= index n) (error (:mcp.client usage)))
              (let arg (Std.Array.at args index))
              (set index (+ index 1))
              (match option
                ("--timeout-ms"
                  (match (Std.String.to_int arg)
                    ((Std.Option.Some ms) (set timeout_ms ms))
                    (_ (error (:mcp.client "Expected milliseconds after --timeout-ms")))))
                ("--wait-ms"
                  (match (Std.String.to_int arg)
                    ((Std.Option.Some ms) (when (> ms 0)) (set wait_ms (Std.Option.Some ms)))
                    (_ (error (:mcp.client "Expected positive milliseconds after --wait-ms")))))
                (_
                  (do
                    (set level (McpSdk.Logging.parse arg))
                    (if (Std.Option.is_none level)
                      (error (:mcp.client "Expected --log-level debug, info, notice, warning, error, critical, alert or emergency"))))))))))
      (let events (Reporting.observer level progress))
      (if (>= index n) (error (:mcp.client usage)))
      (let flag (Std.Array.at args index))
      (match flag
        ((or "--resources" "--templates" "--prompts")
          (do
            (set action (match flag ("--resources" Action.Resources) ("--templates" Action.Templates) (_ Action.Prompts)))
            (set index (+ index 1))))
        ("--read"
          (do
            (if (< (- n index) 3) (error (:mcp.client usage)))
            (set action (Action.Read (Std.Array.at args (+ index 1))))
            (set index (+ index 2))))
        ((or "--complete" "--listen")
          (do
            (let (tuple selected next) (parse_action args index))
            (set action selected)
            (set index next)))
        ("--task"
          (do
            (let (tuple verb next) (TaskCommand.parse args index))
            (if (&& (Std.Option.is_some wait_ms) (Std.Bool.not (TaskCommand.waits verb)))
              (error (:mcp.client "--wait-ms applies to --task call and --task wait")))
            (set action (Action.Task verb wait_ms))
            (set index next)))
        ("--call"
          (do
            (let calls (type (Std.Array.Buf Invocation)) (Std.Array.Buf.new))
            (while (&& (< index n) (== (Std.Array.at args index) "--call"))
              (if (< (- n index) 4) (error (:mcp.client usage)))
              (Std.Array.Buf.push calls (Invocation .name (Std.Array.at args (+ index 1))
                .args (arguments (Std.Array.at args (+ index 2)))))
              (set index (+ index 3)))
            (set action (Action.Calls (Std.Array.Buf.take calls)))))
        ("--prompt"
          (do
            (if (< (- n index) 4) (error (:mcp.client usage)))
            (let name (Std.Array.at args (+ index 1)))
            (match (Std.Wire.from_value (arguments (Std.Array.at args (+ index 2))) .a (Std.Map String String))
              (args_map (set action (Action.Prompt name args_map)))
              ((error _) (error (:mcp.client "Prompt arguments must be strings"))))
            (set index (+ index 3))))
        (_ ()))
      (if (&& (Std.Option.is_some wait_ms) (Std.Bool.not (matches action (Action.Task _ _))))
        (error (:mcp.client "--wait-ms applies to --task call and --task wait")))
      (if (>= index n) (error (:mcp.client usage)))
      (let program (Std.Array.at args index))
      (let reader (Std.Io.BufferedReader.of (Std.Console.stdin)))
      (if (== program "--http")
        (if (== (- n index) 2)
          (http (Std.Array.at args (+ index 1)) timeout_ms action interactive mode reader events)
          (error (:mcp.client usage)))
        (do
          (if (Std.Bool.not (matches mode Access.Mode.Public))
            (error (:mcp.client "Authorization options require --http")))
          (if (Std.String.starts_with program (~prefix "-")) (error (:mcp.client usage)))
          ; Keep child output separate from JSON prompts and notifications.
          (let command (Std.Process.command program (~args (Std.Array.slice args (~from (+ index 1)) (~to n)))
            (~stderr (if (|| interactive (Std.Option.is_some events)) Std.Process.Stdio.Null Std.Process.Stdio.Inherit))))
          (McpSdk.Client.with_stdio command ~timeout_ms (?events events) (?inputs (Answers.handler interactive program reader))
            (~use (fn ((s (at (local) (McpSdk.Client.Connection (effects McpSdk.Client.Effects Answers.Effects))))) (inspect s action))))))))

  (fn fail ((msg String)) (returns Std.Exit) (effects Std.Console.Service) (errors)
    (do (Std.Console.Service.eprint msg) (Std.Exit.Failure 1)))

  (fn (program) client ((args (at (global) (Std.Array String))))
    (returns Std.Exit) (effects McpSdk.Client.Effects Network Answers.Effects)
    (match (if (== args ["--help"]) (Std.Console.Service.print usage) (run args))
      (_ Std.Exit.Success)
      ((error (:mcp.rpc err))
        (fail (interpolate "MCP error " (hole (.code err)) ": " (hole (.message err)))))
      ((error (:mcp.client msg)) (fail msg))
      ((error (:mcp.input_required _)) (fail "The server requested input. Use --inputs to review each request and supply a JSON answer"))
      ((error (:mcp.protocol msg)) (fail (++ "Invalid MCP response: " msg)))
      ((error (:mcp.transport msg)) (fail (++ "MCP transport failed: " msg)))
      ((error :mcp.cancelled) (fail "Server cancelled this subscription. Refresh and subscribe again"))
      ((error :mcp.timeout) (fail "MCP request timed out")))))
