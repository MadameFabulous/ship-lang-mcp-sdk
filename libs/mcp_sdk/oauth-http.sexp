(mount Std)

(add
  (module OAuthHttp
    (doc "Bounded JSON exchanges with pinned origins. No MCP bearer credentials, redirects or reflected error bodies.")
    (type Effects (effects Std.Http.Client.Service Std.Time.Clock.Service))

    (fn trusted ((url String) (origin String) (loopback Bool))
      (returns (at (global) Std.Url.Web)) (effects) (errors (:mcp.auth String))
      (do
        (if (Std.Bool.not (AuthDiscovery.safe_url url loopback))
          (error (:mcp.auth "Unsafe OAuth endpoint")))
        (match (tuple (Std.Url.Web.parse url) (Std.Url.Web.parse origin))
          ((error _) (error (:mcp.auth "Invalid OAuth endpoint")))
          ((tuple target base)
            (if (&& (Std.Url.Web.same_origin target base) (Authorization.safe_query (Std.Url.Web.query target)))
              target
              (error (:mcp.auth "OAuth endpoint must use its configured origin and omit access tokens")))))))

    (fn nonce ((headers (Std.Array Std.Http.Header))) (returns (at (global) String))
      (effects) (errors (:mcp.auth String))
      (match (HttpMetadata.single headers "DPoP-Nonce")
        ((Std.Option.Some value) (when (&& (<= (Std.String.byte_len value) 4096) (AuthHeaders.valid_scope value))) value)
        (_ (error (:mcp.auth "Expected a single valid DPoP nonce")))))

    (fn read ((request Std.Http.Request) (timeout_ms Int) (expected Int))
      (returns (at (global) (Std.Option Std.Wire.Value))) (effects Effects)
      (errors (:http Std.Http.ClientError) (:mcp.auth String) (:mcp.nonce String))
      (do
        (let timeout (Std.Time.Duration.millis timeout_ms))
        (let deadline (ClientPipe.after_ms timeout_ms))
        (let options (Std.Http.SendOptions .connect_timeout timeout .write_timeout timeout .read_timeout timeout
          .redirects Std.Http.RedirectPolicy.None .auto_gzip false))
        (let stream (Std.Http.open request ~options))
        (let status (.status stream))
        (if (&& (== (.method request) Std.Http.Method.Get) (matches status (or 404 405)))
          Std.Option.None
          (do
            (let challenged (&& (== status 400) (Std.Option.is_some (Std.Http.Header.get (.headers request) "DPoP"))))
            (if (&& (!= status expected) (Std.Bool.not challenged))
              (error (:mcp.auth (interpolate "OAuth endpoint returned HTTP " (hole status)))))
            (if (!= (HttpMetadata.content_type (.headers stream)) HttpMetadata.json)
              (error (:mcp.auth "Expected application/json from OAuth endpoint")))
            (let buf (Std.Bytes.Buf.new))
            (let (mut remaining) 1048576)
            (let (mut done) false)
            (while (Std.Bool.not done)
              (if (>= (Std.Time.Clock.Service.monotonic_nanos) deadline)
                (error (:mcp.auth "OAuth request timed out")))
              (match (Std.Http.Client.Service.next_chunk (.handle stream))
                (Std.Http.StreamFrame.Done (set done true))
                ((Std.Http.StreamFrame.Chunk chunk)
                  (do
                    (set remaining (- remaining (Std.Bytes.len chunk)))
                    (if (< remaining 0) (error (:mcp.auth "OAuth response exceeds 1 MiB")))
                    (Std.Bytes.Buf.push buf chunk)))))
            (match (Std.Json.parse_bytes (Std.Bytes.Buf.take buf))
              ((error _) (error (:mcp.auth "Invalid OAuth JSON response")))
              (raw
                (if challenged
                  (if (== (Std.Wire.Value.get raw "error") (Std.Option.Some (Std.Wire.Value.String "use_dpop_nonce")))
                    (error (:mcp.nonce (nonce (.headers stream))))
                    (error (:mcp.auth "DPoP token request rejected")))
                  (Std.Option.Some raw))))))))

    (fn fetch ((request Std.Http.Request) (timeout_ms Int) (?expected Int (= 200)))
      (returns (at (global) (Std.Option Std.Wire.Value))) (effects Effects) (errors (:mcp.auth String))
      (match (read request timeout_ms expected)
        ((error (:mcp.nonce _)) (error (:mcp.auth "Repeated DPoP nonce challenge")))
        ((error (:http _)) (error (:mcp.auth "OAuth transport failed")))
        (value value)))

    (fn discover ((urls (Std.Array String)) (origin String) (loopback Bool) (timeout_ms Int))
      (returns (at (global) Std.Wire.Value)) (effects Effects) (errors (:mcp.auth String))
      (do
        (let headers [(Std.Http.Header.text "Accept" HttpMetadata.json)
                      (Std.Http.Header.text HttpMetadata.version Protocol.version)])
        (let (mut found) (type (Std.Option Std.Wire.Value)) Std.Option.None)
        (for (url urls)
          (if (Std.Option.is_none found)
            (set found (fetch (Std.Http.Request.make Std.Http.Method.Get
              (trusted url origin loopback) headers b"") timeout_ms))))
        (match found
          (Std.Option.None (error (:mcp.auth "No OAuth metadata found")))
          ((Std.Option.Some raw) raw))))

    (fn redeem ((server AuthDiscovery.Server) (form OAuthFlow.Form) (loopback Bool) (timeout_ms Int)
        (?key OAuthProof.Key))
      (returns (at (global) OAuthFlow.Tokens)) (effects Effects Std.Crypto.Random.Service) (errors (:mcp.auth String))
      (do
        (let target (trusted (.token server) (.issuer server) loopback))
        (let (mut headers) [(Std.Http.Header.text "Accept" HttpMetadata.json)
          (Std.Http.Header.text "Content-Type" "application/x-www-form-urlencoded")])
        (if (let (Std.Option.Some basic) (.authorization form))
          (set headers (Std.Array.push headers (Std.Http.Header.text "Authorization" basic))))
        (let response (match key
          (Std.Option.None (fetch (Std.Http.Request.make Std.Http.Method.Post target headers (.body form)) timeout_ms))
          ((Std.Option.Some signing)
            (do
              (let proof (OAuthProof.dpop signing (.token server) Std.Option.None Std.Option.None))
              (let request (Std.Http.Request.make Std.Http.Method.Post target
                (Std.Array.push headers (Std.Http.Header.text "DPoP" proof)) (.body form)))
              (match (read request timeout_ms 200)
                ((error (:http _)) (error (:mcp.auth "OAuth transport failed")))
                ((error (:mcp.nonce value))
                  (do
                    (let fresh (OAuthProof.dpop signing (.token server) Std.Option.None (Std.Option.Some value)))
                    (fetch (Std.Http.Request.make Std.Http.Method.Post target
                      (Std.Array.push headers (Std.Http.Header.text "DPoP" fresh)) (.body form)) timeout_ms)))
                (value value))))))
        (match response
          (Std.Option.None (error (:mcp.auth "Missing token response")))
          ((Std.Option.Some raw) (OAuthFlow.tokens raw (~dpop (Std.Option.is_some key)))))))))
