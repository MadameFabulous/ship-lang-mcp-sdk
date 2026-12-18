(add
  (module HttpListen
    (doc "Parse and validate HTTP listener specs (--listen) and explicit Host authorities (--authority).")

    (type Spec
      (variant
        (Address (at (global) Std.Http.Bind))
        (Fd Int)
        Systemd))

    (type Target
      (record
        (.spec (at (global) Spec))
        (.bind_str (at (global) String))
        (.authority (at (global) (Std.Option String)))
        (.inherited Bool)
        (.ephemeral Bool)))

    (fn is_inherited ((spec Spec)) (returns Bool) (effects) (errors)
      (match spec
        ((Spec.Address _) false)
        ((Spec.Fd _) true)
        (Spec.Systemd true)))

    (fn to_listen_string ((spec Spec)) (returns (at (global) String)) (effects) (errors)
      (match spec
        ((Spec.Address bind) (Std.Http.Bind.to_string bind))
        ((Spec.Fd fd) (++ "fd:" (Std.Int.to_string fd)))
        (Spec.Systemd "systemd")))

    (fn is_loopback_host ((host String)) (returns Bool) (effects) (errors)
      (|| (== host "127.0.0.1")
          (|| (== host "::1")
              (Std.String.eq_ignore_ascii_case host "localhost"))))

    (fn is_ipv6_unspecified ((host String)) (returns Bool) (effects) (errors)
      (do
        (let len (Std.String.byte_len host))
        (let (mut has_colon) false)
        (let (mut all_zero_or_colon) (> len 0))
        (let (mut i) 0)
        (while (&& all_zero_or_colon (< i len))
          (let b (Std.Byte.to_int (Std.String.byte_at host i)))
          (if (== b 58)
            (set has_colon true)
            (if (!= b 48) (set all_zero_or_colon false)))
          (set i (+ i 1)))
        (&& has_colon all_zero_or_colon)))

    (fn is_wildcard_host ((host String)) (returns Bool) (effects) (errors)
      (|| (== host "0.0.0.0") (is_ipv6_unspecified host)))

    (fn is_ascii_digit ((b Int)) (returns Bool) (effects) (errors)
      (&& (>= b 48) (<= b 57)))

    (fn is_host_char ((b Int)) (returns Bool) (effects) (errors)
      (|| (is_ascii_digit b)
          (|| (&& (>= b 65) (<= b 90))
              (|| (&& (>= b 97) (<= b 122))
                  (|| (== b 45) (== b 46))))))

    (fn parse_nonzero_port ((raw String)) (returns Int) (effects) (errors (:invalid_bind String))
      (do
        (let len (Std.String.byte_len raw))
        (if (|| (== len 0) (> len 5))
          (error (:invalid_bind (++ "Invalid authority port: " raw))))
        (if (== (Std.Byte.to_int (Std.String.byte_at raw 0)) 48)
          (error (:invalid_bind (++ "Authority port must be 1..65535 without leading zeros: " raw))))
        (let (mut i) 0)
        (while (< i len)
          (if (Std.Bool.not (is_ascii_digit (Std.Byte.to_int (Std.String.byte_at raw i))))
            (error (:invalid_bind (++ "Invalid authority port: " raw))))
          (set i (+ i 1)))
        (match (Std.String.to_int raw)
          ((Std.Option.Some port)
            (if (&& (>= port 1) (<= port 65535))
              port
              (error (:invalid_bind (++ "Authority port out of range (1..65535): " raw)))))
          (Std.Option.None (error (:invalid_bind (++ "Invalid authority port: " raw)))))))

    (fn check_plain_host ((host String)) (returns Unit) (effects) (errors (:invalid_bind String))
      (do
        (let len (Std.String.byte_len host))
        (if (|| (== len 0) (|| (Std.String.starts_with host (~prefix "."))
                            (Std.String.contains host (~needle ".."))))
          (error (:invalid_bind "Authority host cannot contain an empty label")))
        (let (mut i) 0)
        (while (< i len)
          (if (Std.Bool.not (is_host_char (Std.Byte.to_int (Std.String.byte_at host i))))
            (error (:invalid_bind (++ "Invalid authority host: " host))))
          (set i (+ i 1)))
        (if (is_wildcard_host host)
          (error (:invalid_bind (++ "Authority host cannot be a wildcard address: " host))))))

    (fn check_ipv6_host ((host String)) (returns Unit) (effects) (errors (:invalid_bind String))
      (do
        (let len (Std.String.byte_len host))
        (if (Std.Bool.not (Std.Url.is_valid_ipv6_range host 0 len))
          (error (:invalid_bind (++ "Invalid IPv6 authority host: " host))))
        (if (is_wildcard_host host)
          (error (:invalid_bind (++ "Authority host cannot be a wildcard address: " host))))))

    (fn validate_authority ((raw String)) (returns (at (global) String)) (effects) (errors (:invalid_bind String))
      (do
        (if (Std.String.is_empty raw)
          (error (:invalid_bind "Authority cannot be empty")))
        (if (Std.String.starts_with raw (~prefix "["))
          (match (Std.String.split_once raw (~on "["))
            ((Std.Option.Some open_parts)
              (match (Std.String.split_once (.after open_parts) (~on "]"))
                (Std.Option.None (error (:invalid_bind (++ "Unclosed IPv6 bracket in authority: " raw))))
                ((Std.Option.Some parts)
                  (do
                    (check_ipv6_host (.before parts))
                    (let rest (.after parts))
                    (if (Std.Bool.not (Std.String.is_empty rest))
                      (if (Std.String.starts_with rest (~prefix ":"))
                        (match (Std.String.split_once rest (~on ":"))
                          ((Std.Option.Some p) (do (let _ (parse_nonzero_port (.after p))) ()))
                          (Std.Option.None (error (:invalid_bind (++ "Invalid authority: " raw)))))
                        (error (:invalid_bind (++ "Invalid trailing characters in authority: " raw)))))))))
            (Std.Option.None (error (:invalid_bind (++ "Invalid authority: " raw)))))
          (match (Std.String.rsplit_once raw (~on ":"))
            (Std.Option.None (check_plain_host raw))
            ((Std.Option.Some parts)
              (do
                (if (Std.String.contains (.before parts) (~needle ":"))
                  (error (:invalid_bind (++ "Bracket IPv6 literals in authority (e.g. [::1]:8080): " raw))))
                (check_plain_host (.before parts))
                (let _ (parse_nonzero_port (.after parts)))
                ()))))
        (Std.Clone.clone raw)))

    (fn parse_fd ((raw String)) (returns Int) (effects) (errors (:invalid_bind String))
      (do
        (let len (Std.String.byte_len raw))
        (if (|| (== len 0) (> len 10))
          (error (:invalid_bind (++ "Invalid inherited file descriptor: fd:" raw))))
        (if (&& (> len 1) (== (Std.Byte.to_int (Std.String.byte_at raw 0)) 48))
          (error (:invalid_bind (++ "Inherited file descriptor must not have leading zeros: fd:" raw))))
        (let (mut i) 0)
        (while (< i len)
          (if (Std.Bool.not (is_ascii_digit (Std.Byte.to_int (Std.String.byte_at raw i))))
            (error (:invalid_bind (++ "Invalid inherited file descriptor: fd:" raw))))
          (set i (+ i 1)))
        (match (Std.String.to_int raw)
          ((Std.Option.Some fd)
            (if (< fd 3)
              (error (:invalid_bind "Inherited listener fd must be >= 3 (stdin/stdout/stderr 0..2 cannot be adopted)"))
              (if (> fd 2147483647)
                (error (:invalid_bind (++ "Inherited file descriptor out of range: fd:" raw)))
                fd)))
          (Std.Option.None (error (:invalid_bind (++ "Invalid inherited file descriptor: fd:" raw)))))))

    (fn parse_spec ((raw String) (?loopback_only Bool (= true)))
      (returns (at (global) Spec)) (effects) (errors (:invalid_bind String))
      (if (== raw "systemd")
        Spec.Systemd
        (if (Std.String.starts_with raw (~prefix "fd:"))
          (match (Std.String.split_once raw (~on "fd:"))
            ((Std.Option.Some parts) (Spec.Fd (parse_fd (.after parts))))
            (Std.Option.None (error (:invalid_bind (++ "Invalid listen spec: " raw)))))
          (do
            (let bind (Std.Http.Bind.parse raw))
            (if (&& loopback_only (Std.Bool.not (is_loopback_host (.host bind))))
              (if (|| (Std.String.starts_with raw (~prefix ":")) (is_wildcard_host (.host bind)))
                (error (:invalid_bind (++ "Refusing wildcard listen address without TLS/proxy; use a loopback address (127.0.0.1, [::1], localhost) or an inherited listener (fd:<N>, systemd): " raw)))
                (error (:invalid_bind (++ "Plain HTTP --listen host:port is restricted to loopback (127.0.0.1, [::1], localhost): " raw)))))
            (Spec.Address bind)))))

    (fn from_http_port ((port_str String) (raw_authority (Std.Option String)))
      (returns (at (global) Target)) (effects) (errors (:invalid_bind String))
      (do
        (let port (Std.Http.Bind.parse_port port_str))
        (let bind (Std.Http.Bind.localhost port))
        (let auth (match raw_authority
          (Std.Option.None Std.Option.None)
          ((Std.Option.Some value) (Std.Option.Some (validate_authority value)))))
        (Target
          .spec (Spec.Address bind)
          .bind_str (Std.Http.Bind.to_string bind)
          .authority auth
          .inherited false
          .ephemeral (== port 0))))

    (fn prepare ((raw_spec String) (raw_authority (Std.Option String)) (?loopback_only Bool (= true)))
      (returns (at (global) Target)) (effects) (errors (:invalid_bind String))
      (do
        (let spec (parse_spec raw_spec (~loopback_only loopback_only)))
        (let inherited (is_inherited spec))
        (let auth (match raw_authority
          (Std.Option.None
            (if inherited
              (error (:invalid_bind "Inherited listener (fd:<N> or systemd) requires --authority HOST[:PORT] for MCP Host validation"))
              Std.Option.None))
          ((Std.Option.Some value) (Std.Option.Some (validate_authority value)))))
        (let ephemeral (match spec
          ((Spec.Address bind) (== (.port bind) 0))
          (_ false)))
        (let bind_str (to_listen_string spec))
        (Target .spec spec .bind_str bind_str .authority auth .inherited inherited .ephemeral ephemeral)))

    (fn resolve_authority ((target Target) (listener_addr String))
      (returns (at (global) String)) (effects) (errors (:invalid_bind String))
      (match (.authority target)
        ((Std.Option.Some auth) (Std.Clone.clone auth))
        (Std.Option.None
          (validate_authority listener_addr))))))
