(mount Std)
(mount JsonSchema)
(mount Mcp)
(mount McpSdk)

(add
  (type Greeting (meta (JsonSchema.Schema true)) (record (.name String)))

  (fn greet ((input Greeting) (_ctx Unit)) (returns (at (global) Mcp.ToolResult))
    (McpSdk.Tools.text_parts ["Hello, " (.name input) "!"]))

  (let usage "Usage: transport_server [--low-latency] (--http PORT | --listen SPEC [--authority HOST[:PORT]])")

  (fn parse_target ((args (Std.Array String)))
    (returns (at (global) (tuple McpSdk.HttpListen.Target Bool)))
    (effects) (errors (:invalid_bind String))
    (do
      (let n (Std.Array.len args))
      (let (mut index) 0)
      (let (mut fast) false)
      (let (mut http_port) (type (Std.Option String)) Std.Option.None)
      (let (mut listen_spec) (type (Std.Option String)) Std.Option.None)
      (let (mut authority) (type (Std.Option String)) Std.Option.None)
      (while (< index n)
        (let flag (Std.Array.at args index))
        (set index (+ index 1))
        (match flag
          ("--low-latency"
            (if fast (error (:invalid_bind usage)) (set fast true)))
          ((or "--http" "--listen" "--authority")
            (if (>= index n) (error (:invalid_bind usage))
              (do
                (let value (Std.Array.at args index))
                (set index (+ index 1))
                (match flag
                  ("--http" (if (Std.Option.is_some http_port) (error (:invalid_bind usage)) (set http_port (Std.Option.Some value))))
                  ("--listen" (if (Std.Option.is_some listen_spec) (error (:invalid_bind usage)) (set listen_spec (Std.Option.Some value))))
                  (_ (if (Std.Option.is_some authority) (error (:invalid_bind usage)) (set authority (Std.Option.Some value))))))))
          (_ (error (:invalid_bind usage)))))
      (let target
        (match (tuple http_port listen_spec)
          ((tuple (Std.Option.Some _) (Std.Option.Some _))
            (error (:invalid_bind "Specify either --http PORT or --listen SPEC, not both")))
          ((tuple (Std.Option.Some port_str) Std.Option.None)
            (McpSdk.HttpListen.from_http_port port_str authority))
          ((tuple Std.Option.None (Std.Option.Some spec_str))
            (McpSdk.HttpListen.prepare spec_str authority (~loopback_only true)))
          ((tuple Std.Option.None Std.Option.None)
            (error (:invalid_bind usage)))))
      (if (&& (.inherited target) fast)
        (error (:invalid_bind "--low-latency cannot be combined with inherited listeners (spin_us must remain 0 in multi-worker mode)")))
      (tuple target fast)))

  (fn fail ((msg String)) (returns Std.Exit) (effects Std.Console.Service) (errors)
    (do (Std.Console.Service.eprint msg) (Std.Exit.Failure 1)))

  (fn (program) transport_server ((args (Std.Array String)))
    (returns Std.Exit)
    (effects Std.Console.Service Std.Console.Stdin.Service Std.Net.Tcp.Service Std.Reactor.Service
      Std.Time.Clock.Service Std.Crypto.Random.Service Std.Crypto.KeyExchange.Service)
    (match (do
      (let server (McpSdk.server (~name "transport-server") (~version "1.0.0")
        (~tools [(Mcp.tool (~name "greet") (~description "Greet someone by name") (~handle greet))])))
      (if (Std.Array.is_empty args)
        (McpSdk.Stdio.serve_serial server ())
        (do
          (let (tuple target fast) (parse_target args))
          (let defaults (Std.Http.Server.Config.make (~bind (.bind_str target)) (~auto_gzip false)))
          ; Only supervised workers need to finish within the launcher's grace period.
          (let cfg (if (.inherited target) (with defaults .drain_timeout_ms 500) defaults))
          (let listener (Std.Net.Tcp.Service.listen (.bind cfg)))
          (let authority
            (match (McpSdk.HttpListen.resolve_authority target (Std.Net.Tcp.Service.listener_addr listener))
              ((error e) (do (Std.Net.Tcp.Service.close_listener listener) (error e)))
              (value value)))
          (let ep
            (match (McpSdk.HttpServer.endpoint server ~authority)
              ((error e) (do (Std.Net.Tcp.Service.close_listener listener) (error e)))
              (value value)))
          (if (&& (.inherited target) (Std.Bool.not (McpSdk.HttpServer.is_stateless ep)))
            (do
              (Std.Net.Tcp.Service.close_listener listener)
              (error (:mcp.header "Inherited listener requires a stateless endpoint (no Changes.Hub or Tasks.Service)"))))
          (if (|| (.ephemeral target) (.inherited target))
            (do
              (Std.Console.Service.print (++ (++ "http://" authority) "/mcp"))
              (Std.Console.Service.flush)))
          (McpSdk.HttpListener.serve_serial listener cfg ep ()
            (~spin_us (if (&& fast (Std.Bool.not (.inherited target))) 50 0))
            (~accept_batch (if (.inherited target) 1 32)))))
      Std.Exit.Success)
      ((error (:invalid_bind msg)) (fail msg))
      ((error (:net.bind msg)) (fail msg))
      ((error (:mcp.header msg)) (fail msg))
      ((error (:mcp.registry msg)) (fail msg))
      ((error (:io msg)) (fail msg))
      ((error _) (fail "Could not run MCP transport test server"))
      (status status))))
