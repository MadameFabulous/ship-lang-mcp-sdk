(mount Std)
(mount McpSdk)

(add
  (module Answers
    (doc "Explicit JSON-line answers. Never open a URL, scan directories or call a model.")
    (type Effects (effects Std.Console.Service Std.Console.Stdin.Service Std.Crypto.Random.Service))
    (type Reader (Std.Io.BufferedReader Std.Console.Stdin.Reader))

    (fn handler ((enabled Bool) (target String) (reader (at (global) Reader)))
      (returns (at (global) (Std.Option (McpSdk.InputClient.Handler (effects Effects)))))
      (effects) (errors)
      (if (Std.Bool.not enabled) Std.Option.None
        (do
          (let server (Std.Clone.clone target))
          (Std.Option.Some (McpSdk.InputClient.Handler
            .support (McpSdk.Inputs.Support .sampling true .form true .url true .roots true)
            .answer (fn ((key String) (input McpSdk.Inputs.Request))
              (returns (at (global) Std.Wire.Value)) (effects Effects) (errors (:mcp.client String))
              (do
                (let prompt (Std.Wire.Value.Object (Std.Map
                  (=> "server" (Std.Wire.Value.String server))
                  (=> "key" (Std.Wire.Value.String key))
                  (=> "method" (Std.Wire.Value.String (McpSdk.Inputs.method input)))
                  (=> "params" (McpSdk.Inputs.params input)))))
                (Std.Console.Service.flush)
                (match (Std.Json.encode prompt)
                  ((error _) (error (:mcp.client "Cannot display input request")))
                  (text (Std.Console.Service.eprint text)))
                (Std.Console.Service.eflush)
                (let buf (Std.Bytes.Buf.new))
                (match (Std.Io.BufRead.line reader buf (~max_bytes 16777216))
                  ((error _) (error (:mcp.client "Could not read input response (limit 16 MiB)")))
                  (false (error (:mcp.client "No input response on stdin. Supply one JSON result per request")))
                  (true
                    (match (Std.Json.parse_bytes (Std.Bytes.Buf.take buf))
                      ((error _) (error (:mcp.client "Expected a JSON input response on one line")))
                      (value value)))))))))))))
