(add
  (module HttpListenTests
    (fn is_err (types 'a) ((check (fn () 'a (errors (:invalid_bind String)))))
      (returns Bool) (effects) (errors)
      (match (check)
        ((error (:invalid_bind _)) true)
        (_ false)))

    (test "HttpListen accepts loopback addresses, inherited fd >= 3, and systemd with valid authority"
      (let t1 (HttpListen.prepare "127.0.0.1:0" Std.Option.None))
      (#expect (== (.bind_str t1) "127.0.0.1:0"))
      (#expect (Std.Bool.not (.inherited t1)))
      (#expect (.ephemeral t1))
      (#expect (== (HttpListen.resolve_authority t1 "127.0.0.1:41234") "127.0.0.1:41234"))

      (let t2 (HttpListen.prepare "[::1]:8080" Std.Option.None))
      (#expect (== (.bind_str t2) "[::1]:8080"))
      (#expect (Std.Bool.not (.inherited t2)))
      (#expect (Std.Bool.not (.ephemeral t2)))
      (#expect (== (HttpListen.resolve_authority t2 "[::1]:8080") "[::1]:8080"))

      (let t3 (HttpListen.prepare "LOCALHOST:8080" (Std.Option.Some "mcp.example.com:8443")))
      (#expect (== (.bind_str t3) "LOCALHOST:8080"))
      (#expect (== (HttpListen.resolve_authority t3 "localhost:8080") "mcp.example.com:8443"))

      (let t4 (HttpListen.prepare "fd:3" (Std.Option.Some "127.0.0.1:9000")))
      (#expect (== (.bind_str t4) "fd:3"))
      (#expect (.inherited t4))
      (#expect (Std.Bool.not (.ephemeral t4)))
      (#expect (== (HttpListen.resolve_authority t4 "0.0.0.0:9000") "127.0.0.1:9000"))

      (let t5 (HttpListen.prepare "fd:17" (Std.Option.Some "[::1]:9000")))
      (#expect (== (.bind_str t5) "fd:17"))
      (#expect (.inherited t5))
      (#expect (== (HttpListen.resolve_authority t5 "0.0.0.0:9000") "[::1]:9000"))

      (let t6 (HttpListen.prepare "systemd" (Std.Option.Some "mcp.example.com")))
      (#expect (== (.bind_str t6) "systemd"))
      (#expect (.inherited t6))
      (#expect (== (HttpListen.resolve_authority t6 "0.0.0.0:9000") "mcp.example.com"))

      (let t7 (HttpListen.from_http_port "0" Std.Option.None))
      (#expect (== (.bind_str t7) "127.0.0.1:0"))
      (#expect (.ephemeral t7))
      (#expect (Std.Bool.not (.inherited t7))))

    (test "HttpListen enforces loopback protection, inherited fd safety, and required authority"
      ; Inherited listeners require --authority.
      (#expect (is_err (fn () (HttpListen.prepare "fd:3" Std.Option.None))))
      (#expect (is_err (fn () (HttpListen.prepare "systemd" Std.Option.None))))

      ; Inherited descriptor safety: reject stdio fds 0..2, negative, leading zeros, overflow, non-numeric.
      (for (bad_fd ["fd:" "fd:0" "fd:1" "fd:2" "fd:-1" "fd:+3" "fd:03" "fd:abc" "fd:systemd" "fd:3x" "fd:2147483648" "fd:99999999999"])
        (#expect (is_err (fn () (HttpListen.prepare bad_fd (Std.Option.Some "127.0.0.1:8080"))))))

      ; Loopback protection: reject wildcards and non-loopback hosts in plain HTTP mode.
      (for (bad_bind [":8080" "0.0.0.0:8080" "0.0.0.0:0" "[::]:8080" "[0:0:0:0:0:0:0:0]:8080"
                      "192.168.1.10:8080" "10.0.0.1:8080" "example.com:8080" "127.0.0.1" "127.0.0.1:70000" ""])
        (#expect (is_err (fn () (HttpListen.prepare bad_bind Std.Option.None)))))

      ; Malformed or wildcard authorities are rejected.
      (for (bad_auth ["" "0.0.0.0" "0.0.0.0:8080" "[::]" "[::]:8080" "[0:0:0:0:0:0:0:0]:8080"
                      "127.0.0.1:0" "127.0.0.1:08080" "127.0.0.1:65536" "127.0.0.1:"
                      "http://127.0.0.1:8080" "127.0.0.1:8080/mcp" "user@127.0.0.1:8080"
                      "127.0.0.1:8080?x=1" "127.0.0.1:8080#f" "127.0.0.1:8080 "
                      "..." "a..b" "[1:2]" "[1::2::3]" "[abcd::12345]" "::1" "[::1" "[]:8080" "[::1]:0" "[::1]extra"])
        (#expect (is_err (fn () (HttpListen.validate_authority bad_auth)))))

      ; Unresolved wildcard listener_addr without explicit authority is rejected.
      (let t (HttpListen.prepare "127.0.0.1:0" Std.Option.None))
      (#expect (is_err (fn () (HttpListen.resolve_authority t "0.0.0.0:8080")))))))
