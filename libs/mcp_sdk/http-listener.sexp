(add
  (module HttpListener
    (doc "One nonblocking event loop for small pools of persistent clients and short, pure MCP handlers.")

    ; Staggered arrivals in a burst can span several reactor wakeups.
    (let probe_turns 3)
    ; Pre-reserve (.tx h) once for large frames so pushing trailing metadata never doubles it.
    (let direct_reserve_min 16384)
    (let hex_digits b"0123456789abcdef")
    (let http11_json_head_prefix b"HTTP/1.1 200 OK\x0d\ncontent-type: application/json\x0d\nContent-Length: ")
    (let http_head_end_rpc b"\x0d\n\x0d\n{\"jsonrpc\":\"2.0\",\"id\":")
    (let json_rpc_prefix b"{\"jsonrpc\":\"2.0\",\"id\":")
    (let json_result_sep b",\"result\":")
    (let json_content_open b",\"result\":{\"content\":[")
    (let json_text_open b"{\"type\":\"text\",\"text\":")
    (let json_single_text_open_q b",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"")
    (let json_meta_true b"],\"isError\":true,\"resultType\":\"complete\",\"_meta\":")
    (let json_meta_false b"],\"isError\":false,\"resultType\":\"complete\",\"_meta\":")
    (let json_single_text_meta_true_q b"\"}],\"isError\":true,\"resultType\":\"complete\",\"_meta\":")
    (let json_single_text_meta_false_q b"\"}],\"isError\":false,\"resultType\":\"complete\",\"_meta\":")
    (let json_close2 b"}}")

    (type Peer (meta (derive None))
      (record
        (.id Int)
        (.fd Int (= -1))
        (.closed (mut Bool) (= false))
        (.http (at (global) Std.Http.Http1.Conn))
        (.deadline (mut Int))
        ; An armed watch owns the peer until it wakes. Only unarmed peers do I/O.
        (.token (mut Int) (= -1))
        (.probes_left (mut Int) (= 0))
        (.idle (mut Bool) (= false))
        (.buffered (mut Bool) (= false))
        (.sent (mut Int) (= 0))
        ; Intrusive indices for O(1) pool and armed-token removal.
        (.pool_idx (mut Int) (= -1))
        (.token_idx (mut Int) (= -1))
        (.in_active (mut Bool) (= false))
        (.in_probing (mut Bool) (= false))))

    (type Pool (meta (escape Never) (derive None))
      (record
        (.listener (mut Int))
        (.peers (at (global) (Std.Array.Buf Peer)) (= (Std.Array.Buf.new)))
        (.active (at (global) (Std.Array.Buf Peer)) (= (Std.Array.Buf.new)))
        (.probing (at (global) (Std.Array.Buf Peer)) (= (Std.Array.Buf.new)))
        (.armed_tokens (at (global) (Std.Array.Buf Int)) (= (Std.Array.Buf.new)))
        (.armed_peers (at (global) (Std.Array.Buf Peer)) (= (Std.Array.Buf.new)))
        (.token_map (at (global) (Std.HashMap.Buf Int Peer)) (= (Std.HashMap.Buf.new)))
        (.out (mut (at (global) Std.Bytes.Buf)) (= (Std.Bytes.Buf.new)))
        (.accept (mut Int) (= -1))
        (.signal (mut Int) (= -1))
        (.retry (mut Int) (= 0))))

    (fn enqueue_active ((pool (at (local) Pool)) (p (at (global) Peer)))
      (returns Unit) (effects) (errors)
      (if (Std.Bool.not (.in_active p))
        (do
          (set (.in_active p) true)
          (Std.Array.Buf.push (.active pool) p))))

    (fn enqueue_probing ((pool (at (local) Pool)) (p (at (global) Peer)))
      (returns Unit) (effects) (errors)
      (if (&& (> (.probes_left p) 0) (Std.Bool.not (.in_probing p)))
        (do
          (set (.in_probing p) true)
          (Std.Array.Buf.push (.probing pool) p))))

    (fn set_probes ((pool (at (local) Pool)) (p (at (global) Peer)) (turns Int))
      (returns Unit) (effects) (errors)
      (do
        (set (.probes_left p) turns)
        (enqueue_probing pool p)))

    (fn arm_peer ((pool (at (local) Pool)) (p (at (global) Peer)))
      (returns Unit) (effects Std.Reactor.Service) (errors (:io String))
      (if (< (.token p) 0)
        (do
          (let interest (if (Std.Http.Http1.Conn.has_tx (.http p))
            Std.Reactor.interest_write Std.Reactor.interest_read))
          (let tok (Std.Reactor.Service.register (.fd p) interest (* (.deadline p) 1000000)))
          (let idx (Std.Array.Buf.len (.armed_tokens pool)))
          (set (.token p) tok)
          (set (.token_idx p) idx)
          (Std.Array.Buf.push (.armed_tokens pool) tok)
          (Std.Array.Buf.push (.armed_peers pool) p)
          (Std.HashMap.Buf.put (.token_map pool) (~key tok) (~value p)))))

    (fn detach_armed ((pool (at (local) Pool)) (p (at (global) Peer)))
      (returns Unit) (effects) (errors)
      (do
        (let idx (.token_idx p))
        (let tokens (.armed_tokens pool))
        (let armed (.armed_peers pool))
        (let last (- (Std.Array.Buf.len tokens) 1))
        (if (&& (>= idx 0) (<= idx last))
          (do
            (let _t (Std.Array.Buf.swap_remove tokens idx))
            (let _p (Std.Array.Buf.swap_remove armed idx))
            (if (< idx last)
              (set (.token_idx (Std.Array.Buf.at armed idx)) idx))))
        (set (.token p) -1)
        (set (.token_idx p) -1)))

    (fn disarm_peer ((pool (at (local) Pool)) (p (at (global) Peer)) (deregister_os Bool))
      (returns Unit) (effects Std.Reactor.Service) (errors)
      (do
        (let tok (.token p))
        (if (>= tok 0)
          (do
            (if deregister_os (Std.Reactor.Service.deregister tok))
            (let _ (Std.HashMap.Buf.remove (.token_map pool) tok))
            (detach_armed pool p)))))

    (fn disarm_all ((pool (at (local) Pool)))
      (returns Unit) (effects Std.Reactor.Service) (errors)
      (do
        (let armed (.armed_peers pool))
        (let n (Std.Array.Buf.len armed))
        (let (mut i) 0)
        (while (< i n)
          (let p (Std.Array.Buf.at armed i))
          (if (>= (.token p) 0) (Std.Reactor.Service.deregister (.token p)))
          (set (.token p) -1)
          (set (.token_idx p) -1)
          (enqueue_active pool p)
          (set i (+ i 1)))
        (Std.Array.Buf.clear (.armed_tokens pool))
        (Std.Array.Buf.clear armed)
        (Std.HashMap.Buf.clear (.token_map pool))))

    (fn add_peer ((pool (at (local) Pool)) (p (at (global) Peer)))
      (returns Unit) (effects) (errors)
      (do
        (let peers (.peers pool))
        (set (.pool_idx p) (Std.Array.Buf.len peers))
        (Std.Array.Buf.push peers p)
        (enqueue_active pool p)))

    (fn remove_peer ((pool (at (local) Pool)) (p (at (global) Peer)))
      (returns Unit) (effects Std.Reactor.Service) (errors)
      (do
        (disarm_peer pool p true)
        (set (.closed p) true)
        (set (.probes_left p) 0)
        (let idx (.pool_idx p))
        (let peers (.peers pool))
        (let last (- (Std.Array.Buf.len peers) 1))
        (if (&& (>= idx 0) (<= idx last))
          (do
            (let _removed (Std.Array.Buf.swap_remove peers idx))
            (if (< idx last)
              (set (.pool_idx (Std.Array.Buf.at peers idx)) idx))))
        (set (.pool_idx p) -1)))

    (fn stop_accepting ((pool (at (local) Pool)))
      (returns Unit) (effects Std.Net.Tcp.Service Std.Reactor.Service) (errors)
      (do
        (if (>= (.accept pool) 0) (Std.Reactor.Service.deregister (.accept pool)))
        (if (>= (.signal pool) 0) (Std.Reactor.Service.deregister (.signal pool)))
        (Std.Net.Tcp.Service.close_listener (.listener pool))
        (set (.signal pool) -1)
        (set (.accept pool) -1)
        (set (.listener pool) -1)))

    (module (behavior canonical (Std.Drop Pool))
      (fn drop ((pool (at (local) Pool)) (_exit Std.Provided))
        (returns Unit) (effects Std.Net.Tcp.Service Std.Reactor.Service) (errors)
        (do
          (if (>= (.listener pool) 0) (stop_accepting pool))
          (for (p (Std.Array.Buf.take (.peers pool)))
            (if (>= (.token p) 0) (Std.Reactor.Service.deregister (.token p)))
            (set (.token p) -1)
            (set (.token_idx p) -1)
            (set (.pool_idx p) -1)
            (Std.Net.Tcp.Service.close (.id p) false))
          (Std.Array.Buf.clear (.active pool))
          (Std.Array.Buf.clear (.probing pool))
          (Std.Array.Buf.clear (.armed_tokens pool))
          (Std.Array.Buf.clear (.armed_peers pool))
          (Std.HashMap.Buf.clear (.token_map pool)))))

    (fn flush ((p (at (global) Peer)) (cfg Std.Http.Server.Config))
      (returns Unit) (effects Std.Net.Tcp.Service) (errors)
      (do
        (let h (.http p))
        (match (Std.Http.Http1.Conn.with_tx h (~f (fn (data)
            (Std.Net.Tcp.Service.try_write (.id p) data (.sent p)))))
          ((error _) (set (.closed p) true))
          ; A full socket returns a nonpositive count. Retry the same offset on writability.
          (n (when (<= n 0)) ())
          (n (when (< (+ (.sent p) n) (Std.Http.Http1.Conn.tx_len h)))
            (set (.sent p) (+ (.sent p) n)))
          (_ (when (== (Std.Http.Http1.Conn.state h) Std.Http.Http1.ConnState.Closed)) (set (.closed p) true))
          (_ (do
            (if (> (Std.Http.Http1.Conn.tx_len h) 65536)
              (do (let _ (Std.Http.Http1.Conn.take_tx h)) ())
              (Std.Bytes.Buf.clear (.tx h)))
            (set (.sent p) 0)
            (set (.probes_left p) probe_turns)
            (set (.buffered p) (> (Std.Http.Http1.Conn.rx_len h) 0))
            (set (.idle p) (Std.Bool.not (.buffered p)))
            (set (.deadline p) (Std.Http.Server.deadline_after
              (if (.idle p) (.keep_alive_timeout_ms cfg) (.header_read_timeout_ms cfg)))))))))

    (fn respond ((h Std.Http.Http1.Conn) (response Std.Http.Response))
      (returns Unit) (effects) (errors)
      (do
        (let _ (Std.Http.Http1.Conn.respond h (.status response) (.headers response)
          (Std.Bytes.raw_slice (.body response))))
        ()))

    (fn push_str_bytes ((out Std.Bytes.Buf) (text String)) (returns Unit) (effects) (errors)
      (Std.Bytes.Buf.raw_push out (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text))))

    (fn escape_extra ((code Int)) (returns Int) (effects) (errors)
      ; \" \\ \b \t \n \f \r add 1 byte; other control bytes 0x00..0x1f use \u00XX (+5 bytes).
      (if (|| (== code 34) (|| (== code 92) (|| (== code 8)
            (|| (== code 9) (|| (== code 10) (|| (== code 12) (== code 13)))))))
        1 5))

    (fn scan_escaped_extra ((bytes Std.Bytes.Slice) (first_esc Int) (n Int)) (returns Int) (effects) (errors)
      (do
        (let (mut at) first_esc)
        (let (mut extra) 0)
        (while (< at n)
          (let code (Std.Byte.to_int (Std.Bytes.Slice.raw_at bytes at)))
          (set extra (+ extra (escape_extra code)))
          (set at (Std.Json.Scan.scan_plain_string_slice bytes (+ at 1) n)))
        extra))

    (fn quoted_byte_len ((text String)) (returns Int) (effects) (errors)
      (do
        (let bytes (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text)))
        (let n (Std.Bytes.Slice.raw_len bytes))
        (let first_esc (Std.Json.Scan.scan_plain_string_slice bytes 0 n))
        (if (== first_esc n)
          (+ n 2)
          (+ (+ n 2) (scan_escaped_extra bytes first_esc n)))))

    (fn push_escape_bytes ((out Std.Bytes.Buf) (code Int)) (returns Unit) (effects) (errors)
      (match code
        (34 (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\\"")))
        (92 (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\\\")))
        (8 (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\b")))
        (9 (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\t")))
        (10 (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\n")))
        (12 (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\f")))
        (13 (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\r")))
        (_
          (do
            (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"\\u00"))
            (Std.Bytes.Buf.push_byte out (Std.Bytes.raw_at hex_digits (/ code 16)))
            (Std.Bytes.Buf.push_byte out (Std.Bytes.raw_at hex_digits (Std.Int.remainder code 16)))))))

    (fn push_quoted_body_from ((out Std.Bytes.Buf) (bytes Std.Bytes.Slice) (first_esc Int) (n Int))
      (returns Unit) (effects) (errors)
      (if (== first_esc n)
        (if (> n 0) (Std.Bytes.Buf.raw_push out bytes))
        (do
          (let (mut run) 0)
          (let (mut at) first_esc)
          (while (< at n)
            (if (< run at)
              (Std.Bytes.Buf.raw_push out
                (Std.Bytes.Slice.raw_take (Std.Bytes.Slice.raw_drop bytes run) (- at run))))
            (push_escape_bytes out (Std.Byte.to_int (Std.Bytes.Slice.raw_at bytes at)))
            (set run (+ at 1))
            (set at (Std.Json.Scan.scan_plain_string_slice bytes run n)))
          (if (< run n)
            (Std.Bytes.Buf.raw_push out (Std.Bytes.Slice.raw_drop bytes run))))))

    (fn push_quoted_bytes ((out Std.Bytes.Buf) (text String)) (returns Unit) (effects) (errors)
      (do
        (let bytes (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text)))
        (let n (Std.Bytes.Slice.raw_len bytes))
        (Std.Bytes.Buf.push_byte out b'"')
        (push_quoted_body_from out bytes (Std.Json.Scan.scan_plain_string_slice bytes 0 n) n)
        (Std.Bytes.Buf.push_byte out b'"')))

    (fn id_byte_len ((id Std.Wire.Value)) (returns Int) (effects) (errors)
      (match id
        (Std.Wire.Value.Null 4)
        ((Std.Wire.Value.Number literal)
          (if (Std.Json.Scan.is_valid_number_str literal)
            (Std.String.byte_len literal)
            -1))
        ((Std.Wire.Value.String text) (quoted_byte_len text))
        (_ -1)))

    (fn push_valid_id_bytes ((out Std.Bytes.Buf) (id Std.Wire.Value)) (returns Unit) (effects) (errors)
      (match id
        (Std.Wire.Value.Null (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice b"null")))
        ((Std.Wire.Value.Number literal) (push_str_bytes out literal))
        ((Std.Wire.Value.String text) (push_quoted_bytes out text))
        (_ ())))

    (fn write_cached_tail ((out Std.Bytes.Buf) (id Std.Wire.Value) (json String))
      (returns Unit) (effects) (errors)
      (do
        (push_valid_id_bytes out id)
        (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice json_result_sep))
        (push_str_bytes out json)
        (Std.Bytes.Buf.push_byte out b'}')))

    (fn write_text_items_tail
      ((out Std.Bytes.Buf) (id Std.Wire.Value) (result (CallResult Mcp.Content)) (meta_json String))
      (returns Unit) (effects) (errors)
      (do
        (push_valid_id_bytes out id)
        (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice json_content_open))
        (let content (.content result))
        (let count (Std.Array.len content))
        (let (mut i) 0)
        (while (< i count)
          (match (Std.Array.at content i)
            ((Mcp.Content.Text .text text)
              (do
                (if (> i 0) (Std.Bytes.Buf.push_byte out b','))
                (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice json_text_open))
                (push_quoted_bytes out text)
                (Std.Bytes.Buf.push_byte out b'}'))))
          (set i (+ i 1)))
        (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice
          (if (.is_error result) json_meta_true json_meta_false)))
        (push_str_bytes out meta_json)
        (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice json_close2))))

    (fn try_write_cached_bytes ((out Std.Bytes.Buf) (id Std.Wire.Value) (json String))
      (returns Bool) (effects) (errors)
      (if (< (id_byte_len id) 0)
        false
        (do
          (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice json_rpc_prefix))
          (write_cached_tail out id json)
          true)))

    (fn try_write_output_bytes (types 'ctx (effects 'e))
      ((server (Server 'ctx 'e)) (out Std.Bytes.Buf) (reply Output))
      (returns Bool) (effects) (errors)
      (match reply
        ((Output.CachedDiscovery id cached) (try_write_cached_bytes out id (.json cached)))
        ((Output.CachedCatalog id cached) (try_write_cached_bytes out id (.json cached)))
        ((Output.Text response)
          (match (.encoded_meta server)
            ((Std.Option.Some cached)
              (do
                (let result (.result response))
                (if (&& (Std.Option.is_none (.structured_content result))
                      (&& (== (.jsonrpc response) Std.JsonRpc.version)
                        (&& (== (.kind result) "complete")
                            (== (.info (.meta result)) (.info cached)))))
                  (if (< (id_byte_len (.id response)) 0)
                    false
                    (do
                      (Std.Bytes.Buf.raw_push out (Std.Bytes.raw_slice json_rpc_prefix))
                      (write_text_items_tail out (.id response) result (.json cached))
                      true))
                  false)))
            (Std.Option.None false)))
        (_ false)))

    (fn can_direct_http11 ((h Std.Http.Http1.Conn)) (returns Bool) (effects) (errors)
      (&& (== (Std.Http.Http1.Conn.state h) Std.Http.Http1.ConnState.ReadyToRespond)
        (&& (== (Std.Http.Http1.Conn.version h) Std.Http.Http1.Version.Http11)
          (&& (Std.Http.Http1.Conn.keep_alive h)
              (Std.Bool.not (Std.Http.Http1.Conn.is_head_request h))))))

    (fn finish_direct_response ((h Std.Http.Http1.Conn)) (returns Unit) (effects) (errors)
      (do
        ; Match Std.Http.Http1.Conn.respond's keep-alive post-response state transition.
        (Std.Http.Http1.Conn.consume_current_head h)
        (if (> (Std.Bytes.Buf.len (.body h)) 0) (Std.Bytes.Buf.clear (.body h)))
        (if (> (Std.Bytes.Buf.len (.trailer_buf h)) 0) (Std.Bytes.Buf.clear (.trailer_buf h)))
        (Std.Array.Buf.clear (.header_spans h))
        (if (> (Std.Array.Buf.len (.trailer_spans h)) 0) (Std.Array.Buf.clear (.trailer_spans h)))
        (set (.state h) Std.Http.Http1.ConnState.ReadingHead)))

    (fn push_http11_json_head_rpc ((tx Std.Bytes.Buf) (body_len Int)) (returns Unit) (effects) (errors)
      (do
        (if (> body_len direct_reserve_min)
          (do
            (let start (Std.Bytes.Buf.len tx))
            ; 65-byte prefix + up to 19 decimal digits + 4-byte CRLFCRLF = 88 bytes max.
            (Std.Bytes.Buf.reserve_zeros tx (~count (+ body_len 88)))
            (Std.Bytes.Buf.truncate tx start)))
        (Std.Bytes.Buf.raw_push tx (Std.Bytes.raw_slice http11_json_head_prefix))
        (Std.Http.Http1.push_uint_decimal tx body_len)
        (Std.Bytes.Buf.raw_push tx (Std.Bytes.raw_slice http_head_end_rpc))))

    (fn try_respond_direct_cached ((h Std.Http.Http1.Conn) (id Std.Wire.Value) (json String))
      (returns Bool) (effects) (errors)
      (do
        (let id_len (id_byte_len id))
        (if (< id_len 0)
          false
          (do
            ; json_rpc_prefix (22) + id_len + json_result_sep (10) + json + "}" (1)
            (let body_len (+ (+ 33 id_len) (Std.String.byte_len json)))
            (let tx (.tx h))
            (push_http11_json_head_rpc tx body_len)
            (write_cached_tail tx id json)
            (finish_direct_response h)
            true))))

    (fn try_respond_direct_text
      ((h Std.Http.Http1.Conn) (response (Std.JsonRpc.OkResponse (CallResult Mcp.Content))) (cached EncodedMeta))
      (returns Bool) (effects) (errors)
      (do
        (let result (.result response))
        (if (&& (Std.Option.is_none (.structured_content result))
              (&& (== (.jsonrpc response) Std.JsonRpc.version)
                (&& (== (.kind result) "complete")
                    (== (.info (.meta result)) (.info cached)))))
          (do
            (let id (.id response))
            (let id_len (id_byte_len id))
            (if (< id_len 0)
              false
              (do
                (let content (.content result))
                (let count (Std.Array.len content))
                (let meta_json (.json cached))
                (let tx (.tx h))
                (if (== count 1)
                  (match (Std.Array.at content 0)
                    ((Mcp.Content.Text .text text)
                      (do
                        (let bytes (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text)))
                        (let n (Std.Bytes.Slice.raw_len bytes))
                        (let first_esc (Std.Json.Scan.scan_plain_string_slice bytes 0 n))
                        (let escaped_len (if (== first_esc n) n (+ n (scan_escaped_extra bytes first_esc n))))
                        (let meta_prefix_q (if (.is_error result) json_single_text_meta_true_q json_single_text_meta_false_q))
                        ; json_rpc_prefix (22) + id_len + json_single_text_open_q (45) + escaped_len + meta_prefix_q + meta_json + "}}" (2)
                        (let body_len (+ (+ (+ 69 id_len) (+ escaped_len (Std.Bytes.len meta_prefix_q))) (Std.String.byte_len meta_json)))
                        (push_http11_json_head_rpc tx body_len)
                        (push_valid_id_bytes tx id)
                        (Std.Bytes.Buf.raw_push tx (Std.Bytes.raw_slice json_single_text_open_q))
                        (if (== first_esc n)
                          (if (> n 0) (Std.Bytes.Buf.raw_push tx bytes))
                          (push_quoted_body_from tx bytes first_esc n))
                        (Std.Bytes.Buf.raw_push tx (Std.Bytes.raw_slice meta_prefix_q))
                        (push_str_bytes tx meta_json)
                        (Std.Bytes.Buf.raw_push tx (Std.Bytes.raw_slice json_close2))
                        (finish_direct_response h)
                        true)))
                  (do
                    (let meta_prefix (if (.is_error result) json_meta_true json_meta_false))
                    (let (mut items_len) 0)
                    (let (mut i) 0)
                    (while (< i count)
                      (match (Std.Array.at content i)
                        ((Mcp.Content.Text .text text)
                          (set items_len (+ items_len (+ (if (> i 0) 24 23) (quoted_byte_len text))))))
                      (set i (+ i 1)))
                    ; json_rpc_prefix (22) + id_len + json_content_open (22) + items_len + meta_prefix + meta_json + "}}" (2)
                    (let body_len (+ (+ (+ (+ 46 id_len) items_len) (Std.Bytes.len meta_prefix)) (Std.String.byte_len meta_json)))
                    (push_http11_json_head_rpc tx body_len)
                    (write_text_items_tail tx id result meta_json)
                    (finish_direct_response h)
                    true)))))
          false)))

    ; The prebuilt HTTP/1.1 prefix is valid only for the default header list.
    (fn has_default_json_headers ((headers (Std.Array Std.Http.Header))) (returns Bool) (effects) (errors)
      (&& (== (Std.Array.len headers) 1)
        (do
          (let header (Std.Array.at headers 0))
          (&& (== (.name header) "content-type") (HttpMetadata.bytes_eq_string (.value header) HttpMetadata.json)))))

    (fn try_respond_direct (types 'ctx (effects 'e))
      ((ep (HttpServer.Endpoint 'ctx 'e)) (h Std.Http.Http1.Conn) (reply Output))
      (returns Bool) (effects) (errors)
      (if (&& (can_direct_http11 h) (has_default_json_headers (.json_headers ep)))
        (match reply
          ((Output.CachedDiscovery id cached) (try_respond_direct_cached h id (.json cached)))
          ((Output.CachedCatalog id cached) (try_respond_direct_cached h id (.json cached)))
          ((Output.Text response)
            (match (.encoded_meta (.server ep))
              ((Std.Option.Some cached) (try_respond_direct_text h response cached))
              (Std.Option.None false)))
          (_ false))
        false))

    (fn respond_output (types 'ctx)
      ((pool (at (local) Pool)) (h Std.Http.Http1.Conn)
        (ep (at (global) (HttpServer.Endpoint 'ctx (effects)))) (reply Output))
      (returns Unit) (effects) (errors)
      (if (Std.Bool.not (try_respond_direct ep h reply))
        (if (> (output_capacity reply) HttpServer.serial_max_retain)
          (respond h (HttpServer.output_response ep reply))
          (do
            (let out (.out pool))
            (if (try_write_output_bytes (.server ep) out reply)
              (do
                ; Conn.respond copies into the peer's transmit queue before returning.
                (let _ (Std.Bytes.Buf.with_slice out (~f (fn (sl)
                  (Std.Http.Http1.Conn.respond h 200 (.json_headers ep) sl)))))
                ())
              (respond h (HttpServer.output_response ep reply)))
            (if (> (Std.Bytes.Buf.len out) HttpServer.serial_max_retain)
              (set (.out pool) (Std.Bytes.Buf.new))
              (Std.Bytes.Buf.clear out))))))

    (fn route_ready (types 'ctx)
      ((h Std.Http.Http1.Conn) (ep (at (global) (HttpServer.Endpoint 'ctx (effects)))))
      (returns (at (local) HttpServer.Routed)) (effects Std.Time.Clock.Service) (errors)
      (match (Std.Http.Server.build_request h false)
        (Std.Option.None (HttpServer.Routed.Reply (Std.Http.Reply.fixed (Std.Http.Response.not_implemented))))
        ((Std.Option.Some req) (HttpServer.route ep req))))

    (fn dispatch_ready (types 'ctx)
      ((h Std.Http.Http1.Conn)
        (ep (at (global) (HttpServer.Endpoint 'ctx (effects)))) (ctx (at (global) 'ctx)))
      (returns (at (local) HttpServer.SerialReply)) (effects Std.Time.Clock.Service) (errors)
      ; Returning across route_ready and dispatch_ready releases large request bodies
      ; and parsed arguments before allocating the response transmit buffer.
      (HttpServer.handle_route_serial ep ctx (route_ready h ep)))

    (fn advance (types 'ctx)
      ((pool (at (local) Pool)) (p (at (global) Peer)) (cfg Std.Http.Server.Config)
        (ep (at (global) (HttpServer.Endpoint 'ctx (effects)))) (ctx (at (global) 'ctx)))
      (returns Unit) (effects Std.Net.Tcp.Service Std.Time.Clock.Service) (errors)
      (do
        (let h (.http p))
        (let before (Std.Http.Http1.Conn.state h))
        (set (.buffered p) false)
        (match (Std.Http.Http1.Conn.advance h)
          (Std.Http.Http1.StepOutcome.NeedMore
            (do
              (if (!= before (Std.Http.Http1.Conn.state h))
                (set (.deadline p) (Std.Http.Server.deadline_after (.body_read_timeout_ms cfg)))
                (if (.idle p)
                  (set (.deadline p) (Std.Http.Server.deadline_after (.header_read_timeout_ms cfg)))))
              (set (.idle p) false)))
          (Std.Http.Http1.StepOutcome.Closed (set (.closed p) true))
          ((Std.Http.Http1.StepOutcome.Err err)
            (do
              (Std.Http.Http1.Conn.write_error h err)
              (set (.deadline p) (Std.Http.Server.deadline_after 5000))))
          (Std.Http.Http1.StepOutcome.RequestReady
            (do
              (set (.deadline p) (Std.Http.Server.deadline_after (.body_read_timeout_ms cfg)))
              (match (dispatch_ready h ep ctx)
                ((HttpServer.SerialReply.Json result) (respond_output pool h ep result))
                ((HttpServer.SerialReply.Reply (Std.Http.Reply.Fixed response)) (respond h response))
                ; Streaming endpoints are delegated before entering the loop.
                ((HttpServer.SerialReply.Reply (Std.Http.Reply.Stream .head _ .chunks chunks))
                  (do (Std.Http.ChunkStream.abort chunks) (set (.closed p) true)))))))))

    (fn drive (types 'ctx)
      ((pool (at (local) Pool)) (p (at (global) Peer)) (cfg Std.Http.Server.Config) (now Int)
        (ep (at (global) (HttpServer.Endpoint 'ctx (effects)))) (ctx (at (global) 'ctx)))
      (returns Unit) (effects Std.Net.Tcp.Service Std.Time.Clock.Service) (errors)
      (do
        (let h (.http p))
        (match (Std.Http.Http1.Conn.has_tx h)
          (writing (when (&& (> (.deadline p) 0) (>= now (.deadline p))))
            (if (|| (.idle p) writing) (set (.closed p) true)
              (do
                (Std.Http.Http1.Conn.close h)
                (Std.Bytes.Buf.push (.tx h) Std.Http.Server.resp_408_bytes)
                (set (.deadline p) (Std.Http.Server.deadline_after 2000)))))
          (true ())
          (false (when (.buffered p)) (advance pool p cfg ep ctx))
          (false (match (Std.Net.Tcp.Service.try_read_into (.id p) (.rx h) 8192)
            ((error _) (set (.closed p) true))
            (0 (set (.closed p) true))
            (-1 ())
            (_ (advance pool p cfg ep ctx)))))))

    (fn wait_ready
      ((pool (at (local) Pool)) (timeout_ns Int))
      (returns Bool) (effects Std.Reactor.Service) (errors (:io String))
      (do
        ; Arm non-buffered live active peers; keep buffered peers unarmed in .active.
        (let active (.active pool))
        (let (mut wi) 0)
        (let (mut i) 0)
        (let active_len (Std.Array.Buf.len active))
        (while (< i active_len)
          (let p (Std.Array.Buf.at active i))
          (if (|| (< (.pool_idx p) 0) (.closed p))
            (set (.in_active p) false)
            (if (&& (.buffered p) (Std.Bool.not (Std.Http.Http1.Conn.has_tx (.http p))))
              (do
                (if (!= wi i) (Std.Array.Buf.put active (~at wi) (~item p)))
                (set wi (+ wi 1)))
              (do
                (set (.in_active p) false)
                (if (< (.token p) 0) (arm_peer pool p)))))
          (set i (+ i 1)))
        (Std.Array.Buf.truncate active wi)
        ; Snapshot dense armed_tokens + accept/signal tokens, then truncate back in O(1).
        (let armed_tokens (.armed_tokens pool))
        (let base_len (Std.Array.Buf.len armed_tokens))
        (if (>= (.accept pool) 0) (Std.Array.Buf.push armed_tokens (.accept pool)))
        (if (>= (.signal pool) 0) (Std.Array.Buf.push armed_tokens (.signal pool)))
        (let snapshot (Std.Array.Buf.freeze armed_tokens))
        (Std.Array.Buf.truncate armed_tokens base_len)
        (let ready (Std.Reactor.decode_events (Std.Reactor.Service.wait snapshot timeout_ns)))
        ; Dispatch fired events in O(1) via token_map; native reactor auto-removes fired watches.
        (let (mut stop) false)
        (for (event ready)
          (let tok (.token event))
          (if (>= tok 0)
            (if (== tok (.accept pool))
              (set (.accept pool) -1)
              (if (== tok (.signal pool))
                (set stop true)
                (match (Std.HashMap.Buf.remove (.token_map pool) tok)
                  ((Std.Option.Some p)
                    (do
                      (detach_armed pool p)
                      (enqueue_active pool p)))
                  (Std.Option.None ()))))))
        ; Keep quiet sockets armed. Disarm all remaining peers only on shutdown.
        (if (|| stop (< (.listener pool) 0))
          (disarm_all pool))
        ; Probe recently active peers on this wakeup so requests arriving during
        ; dispatch can join the batch. This never shortens the wait or wakes an idle server.
        (let probing (.probing pool))
        (set i 0)
        (while (< i (Std.Array.Buf.len probing))
          (let p (Std.Array.Buf.at probing i))
          (if (|| (< (.pool_idx p) 0) (|| (.closed p) (<= (.probes_left p) 0)))
            (do
              (set (.in_probing p) false)
              (let _removed (Std.Array.Buf.swap_remove probing i))
              ())
            (do
              (if (>= (.token p) 0)
                (do
                  (disarm_peer pool p true)
                  (enqueue_active pool p)))
              (let next (- (.probes_left p) 1))
              (set (.probes_left p) next)
              (if (<= next 0)
                (do
                  (set (.in_probing p) false)
                  (let _removed (Std.Array.Buf.swap_remove probing i))
                  ())
                (set i (+ i 1))))))
        stop))

    (fn capacity ((cfg Std.Http.Server.Config) (peers (Std.Array.Buf Peer)))
      (returns Bool) (effects) (errors)
      (|| (<= (.max_connections cfg) 0) (< (Std.Array.Buf.len peers) (.max_connections cfg))))

    (fn accept_ready ((pool (at (local) Pool)) (cfg Std.Http.Server.Config) (now Int) (?batch Int (= 32)))
      (returns Unit) (effects Std.Net.Tcp.Service) (errors (:io String))
      (do
        (let peers (.peers pool))
        ; Bound the work per turn even if the connection limit is disabled.
        (let step (if (> batch 0) batch 1))
        (let start (Std.Array.Buf.len peers))
        (let limit (+ start step))
        (let (mut accepting) true)
        (while (&& accepting (&& (< (Std.Array.Buf.len peers) limit) (capacity cfg peers)))
          (match (Std.Net.Tcp.Service.try_accept (.listener pool))
            ((error :net.would_block) (set accepting false))
            ((error :net.closed) (error (:io "HTTP listener closed")))
            ((error _) (do (set accepting false) (set (.retry pool) (+ now 50))))
            (id (add_peer pool (Peer .id id .fd (Std.Net.Tcp.Service.conn_fd id)
              .http (Std.Http.Http1.Conn.init (~config (.limits cfg)))
              .deadline (Std.Http.Server.deadline_after (.header_read_timeout_ms cfg)))))))
        ; On a shared inherited listener (batch == 1), briefly defer re-arming the
        ; listen fd after accepting a peer so Linux's LIFO epoll wakeup hands the
        ; next connection in a burst to another idle worker.
        (if (&& (== step 1) (> (Std.Array.Buf.len peers) start))
          (set (.retry pool) (+ now 1)))))

    (fn send_pool ((pool (at (local) Pool)) (cfg Std.Http.Server.Config) (draining Bool))
      (returns Bool) (effects Std.Net.Tcp.Service Std.Reactor.Service) (errors)
      (if draining
        (do
          (let now (Std.Net.Tcp.Service.monotonic_ms))
          (let peers (.peers pool))
          (let (mut i) 0)
          (while (< i (Std.Array.Buf.len peers))
            (let p (Std.Array.Buf.at peers i))
            (if (&& (> (.deadline p) 0) (>= now (.deadline p))) (set (.closed p) true))
            (if (&& (< (.token p) 0) (&& (Std.Bool.not (.closed p)) (Std.Http.Http1.Conn.has_tx (.http p))))
              (flush p cfg))
            (if (|| (.closed p) (Std.Bool.not (Std.Http.Http1.Conn.has_tx (.http p))))
              (do
                (remove_peer pool p)
                (Std.Net.Tcp.Service.close (.id p) true))
              (set i (+ i 1))))
          ; Compact .active to drop any closed/removed peers.
          (let active (.active pool))
          (let (mut wi) 0)
          (set i 0)
          (let active_len (Std.Array.Buf.len active))
          (while (< i active_len)
            (let p (Std.Array.Buf.at active i))
            (if (< (.pool_idx p) 0)
              (set (.in_active p) false)
              (do
                (if (!= wi i) (Std.Array.Buf.put active (~at wi) (~item p)))
                (set wi (+ wi 1))))
            (set i (+ i 1)))
          (Std.Array.Buf.truncate active wi)
          false)
        (do
          (let active (.active pool))
          (let (mut buffered) false)
          (let (mut wi) 0)
          (let (mut i) 0)
          (let n (Std.Array.Buf.len active))
          (while (< i n)
            (let p (Std.Array.Buf.at active i))
            (if (&& (< (.token p) 0) (&& (Std.Bool.not (.closed p)) (Std.Http.Http1.Conn.has_tx (.http p))))
              (do
                (flush p cfg)
                (if (Std.Bool.not (.closed p)) (enqueue_probing pool p))))
            (if (|| (< (.pool_idx p) 0) (.closed p))
              (do
                (set (.in_active p) false)
                (if (>= (.pool_idx p) 0)
                  (do
                    (remove_peer pool p)
                    (Std.Net.Tcp.Service.close (.id p) true))))
              (do
                (if (.buffered p) (set buffered true))
                (if (!= wi i) (Std.Array.Buf.put active (~at wi) (~item p)))
                (set wi (+ wi 1))))
            (set i (+ i 1)))
          (Std.Array.Buf.truncate active wi)
          buffered)))

    (fn read_ahead
      (doc "Trade CPU time for a faster turnaround on one busy connection.")
      ((p (at (global) Peer)) (budget_ns Int))
      (returns Bool) (effects Std.Net.Tcp.Service Std.Time.Clock.Service) (errors)
      (if (&& (== (.probes_left p) probe_turns) (.idle p))
        (do
          (let until (+ (Std.Time.Clock.Service.monotonic_nanos) budget_ns))
          (let (mut n) -1)
          ; Also bound attempts when the supplied clock has coarse resolution.
          (let (mut attempts) 0)
          (while (&& (== n -1) (&& (< attempts 256) (< (Std.Time.Clock.Service.monotonic_nanos) until)))
            (set attempts (+ attempts 1))
            (set n (match (Std.Net.Tcp.Service.try_read_into (.id p) (.rx (.http p)) 8192)
              ((error _) 0)
              (count count))))
          (if (> n 0) (set (.buffered p) true))
          (if (== n 0) (set (.closed p) true))
          (if (>= n 0) (set (.probes_left p) 0))
          (>= n 0))
        false))

    (fn serve_serial
      (doc "Serve short, pure JSON calls on one thread. Optional spin_us (0–100, default 0) polls for the next request during single-client bursts. Optional accept_batch (default 32) caps accepts per turn.")
      (types 'ctx)
      ((listener Int) (cfg Std.Http.Server.Config)
        (ep (at (global) (HttpServer.Endpoint 'ctx (effects)))) (ctx (at (global) 'ctx))
        (?spin_us Int (= 0)) (?accept_batch Int (= 32)))
      (returns Unit)
      (effects Std.Net.Tcp.Service Std.Reactor.Service Std.Time.Clock.Service
        Std.Crypto.Random.Service Std.Crypto.KeyExchange.Service)
      (errors (:io String))
      (if (|| (.auto_gzip cfg) (|| (Std.Option.is_some (.tls cfg))
          (|| (Std.Option.is_some (.auth ep)) (|| (Std.Option.is_some (.changes (.server ep)))
          (|| (Std.Option.is_some (.tasks ep)) (< (Std.Net.Tcp.Service.listener_fd listener) 0))))))
        (Std.Http.Server.serve_listener listener cfg (Std.Http.Server.StopSignal.new)
          (fn ((req (at (global) Std.Http.Request))) (returns (at (local) Std.Http.Reply))
            (HttpServer.handle ep ctx req)))
        (do
          (let pool (Pool .listener listener))
          (let peers (.peers pool))
          (let active (.active pool))
          (let fd (Std.Net.Tcp.Service.listener_fd listener))
          (let signal_fd (Std.Net.Tcp.Service.shutdown_fd))
          (if (>= signal_fd 0)
            (set (.signal pool) (Std.Reactor.Service.register signal_fd Std.Reactor.interest_read 0)))
          (let spin_ns (* 1000 (if (> spin_us 100) 100 (if (< spin_us 0) 0 spin_us))))
          (let (mut last_wait_ms) -1)
          (let (mut stop) false)
          (while (Std.Bool.not stop)
            (let now (Std.Net.Tcp.Service.monotonic_ms))
            (if (&& (< (.accept pool) 0) (>= now (.retry pool))) (accept_ready pool cfg now (~batch accept_batch)))
            ; Process one request per active peer, then issue the ready writes back to back.
            ; Never wait to fill a batch or read ahead of a blocked write.
            (let active_len (Std.Array.Buf.len active))
            (let (mut i) 0)
            (while (< i active_len)
              (let p (Std.Array.Buf.at active i))
              (if (&& (< (.token p) 0) (Std.Bool.not (.closed p))) (drive pool p cfg now ep ctx))
              (set i (+ i 1)))
            (let buffered (send_pool pool cfg false))
            (let retry (- (.retry pool) now))
            (if (&& (< (.accept pool) 0) (&& (<= retry 0) (capacity cfg peers)))
              (set (.accept pool) (Std.Reactor.Service.register fd Std.Reactor.interest_read 0)))
            ; Poll only during a burst. Return to the reactor on a miss or a
            ; change of millisecond so other clients and shutdown get a turn.
            (let eager (&& (> spin_ns 0) (&& (== last_wait_ms now)
              (&& (== (Std.Array.Buf.len peers) 1)
                (&& (== (Std.Array.Buf.len active) 1)
                  (read_ahead (Std.Array.Buf.at active 0) spin_ns))))))
            (if (Std.Bool.not eager)
              (do
                (set last_wait_ms now)
                (set stop (wait_ready pool (if buffered 0 (if (> retry 0) (* retry 1000000) -1)))))))
          ; No handler is running now. Give any pending writes the configured drain time.
          (stop_accepting pool)
          (let until (+ (Std.Net.Tcp.Service.monotonic_ms) (.drain_timeout_ms cfg)))
          (let (mut left) (.drain_timeout_ms cfg))
          (while (&& (> left 0) (> (Std.Array.Buf.len peers) 0))
            (let _sent (send_pool pool cfg true))
            (if (> (Std.Array.Buf.len peers) 0)
              (do (let _ (wait_ready pool (* left 1000000))) ()))
            (set left (- until (Std.Net.Tcp.Service.monotonic_ms)))))))))
