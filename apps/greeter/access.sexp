(mount Std)
(mount McpSdk)

(add
  (module Access
    (doc "Loopback demo only. Configure two opaque, resource-specific grants without exposing credentials in argv.")
    (fn digest ((name String)) (returns (at (global) (Std.Option Std.Bytes)))
      (effects Std.Env.Service) (errors (:mcp.header String))
      (match (Std.Env.Service.get name)
        ((error :not_found) Std.Option.None)
        ((error _) (error (:mcp.header (++ "Invalid environment variable " name))))
        (token
          (if (McpSdk.AuthHeaders.valid_token token)
            (Std.Option.Some (Std.Crypto.Hash.sha256 (Std.String.to_bytes token)))
            (error (:mcp.header (++ "Expected a Bearer token in " name)))))))

    (fn policy ((resource (at (global) String)) (issuer (at (global) String)))
      (returns (at (global) McpSdk.Authorization.Policy))
      (effects Std.Env.Service Std.Time.Clock.Service) (errors (:mcp.header String))
      (do
        (let full (match (digest "MCP_ACCESS_TOKEN")
          ((Std.Option.Some value) value)
          (_ (error (:mcp.header "Set MCP_ACCESS_TOKEN to enable --auth")))))
        (let read (digest "MCP_READ_TOKEN"))
        (if (let (Std.Option.Some value) read)
          (if (Std.Crypto.ct_equal full value)
            (error (:mcp.header "MCP_READ_TOKEN must differ from MCP_ACCESS_TOKEN"))))
        (let expires (+ (Std.Time.Instant.unix_seconds (Std.Time.Clock.now)) 3600))
        (let writer (McpSdk.Authorization.Principal .issuer issuer .audience resource
          .subject "writer" .expires_at expires .scopes ["mcp:read" "mcp:call"]))
        (let reader (with writer .subject "reader" .scopes ["mcp:read"]))
        (match (McpSdk.Authorization.policy ~resource (~issuers [issuer]) (~loopback true)
            (~supported (.scopes writer)) (~required (.scopes reader))
            (~require (fn ((req McpSdk.Protocol.Request)) (returns (at (global) (Std.Array String)))
              (if (== (.method req) "tools/call") ["mcp:call"] [])))
            (~verify (fn ((token String)) (returns (at (global) (Std.Option McpSdk.Authorization.Principal)))
              (do
                (let hash (Std.Crypto.Hash.sha256 (Std.String.to_bytes token)))
                (if (Std.Crypto.ct_equal hash full) (Std.Option.Some writer)
                  (match read
                    ((Std.Option.Some value) (when (Std.Crypto.ct_equal hash value)) (Std.Option.Some reader))
                    (_ Std.Option.None)))))))
          ((error (:mcp.auth msg)) (error (:mcp.header msg)))
          (configured configured))))))
