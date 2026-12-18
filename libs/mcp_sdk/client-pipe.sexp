(add
  (module ClientPipe
    (doc "A single reader owns the server's stdout. One absolute deadline covers each exchange.")
    (type Effects (effects Std.Process.Service Std.Reactor.Service Std.Time.Clock.Service))
    (type Errors (tags (:mcp.transport String) :mcp.timeout))

    (let max_cancelled_ids 64)
    (let max_stale_frames 256)

    (type Pipe (meta (derive None))
      (record
        (.child Std.Process.Child)
        (.deadline_ns (mut Int))
        (.ready (mut Bool) (= true))
        (.chunk (mut (at (global) Std.Bytes)) (= b""))
        (.offset (mut Int) (= 0))
        (.cancelled (mut (at (global) (Std.Array Std.Wire.Value))) (= (Std.Array.empty)))
        (.stdout_fd (mut Int) (= -2))
        (.stdin_fd (mut Int) (= -2))))

    (fn has_cancelled ((pipe Pipe)) (returns Bool) (effects) (errors)
      (Std.Bool.not (Std.Array.is_empty (.cancelled pipe))))

    (fn is_cancelled ((pipe Pipe) (id Std.Wire.Value)) (returns Bool) (effects) (errors)
      (Std.Array.any (.cancelled pipe) (~f (fn ((cid Std.Wire.Value)) (== cid id)))))

    (fn remember_cancelled ((pipe (at (global) Pipe)) (id Std.Wire.Value)) (returns Unit) (effects) (errors)
      (if (Std.Bool.not (is_cancelled pipe id))
        (do
          (let current (.cancelled pipe))
          (let n (Std.Array.len current))
          (let start (if (>= n max_cancelled_ids) (+ (- n max_cancelled_ids) 1) 0))
          (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
          (let (mut i) start)
          (while (< i n)
            (Std.Array.Buf.push out (Std.Clone.clone (Std.Array.at current i)))
            (set i (+ i 1)))
          (Std.Array.Buf.push out (Std.Clone.clone id))
          (set (.cancelled pipe) (Std.Array.Buf.take out)))))

    (fn forget_cancelled ((pipe (at (global) Pipe)) (id Std.Wire.Value)) (returns Unit) (effects) (errors)
      (if (is_cancelled pipe id)
        (do
          (let out (type (Std.Array.Buf Std.Wire.Value)) (Std.Array.Buf.new))
          (for (cid (.cancelled pipe))
            (if (!= cid id)
              (Std.Array.Buf.push out (Std.Clone.clone cid))))
          (set (.cancelled pipe) (Std.Array.Buf.take out)))))

    (fn after_ms ((ms Int)) (returns Int) (effects Std.Time.Clock.Service) (errors)
      (Std.Time.Mark.to_nanos (Std.Time.Mark.add (Std.Time.Clock.mark) (Std.Time.Duration.millis ms))))

    (fn check ((pipe Pipe)) (returns Unit) (effects Std.Time.Clock.Service) (errors :mcp.timeout)
      (if (>= (Std.Time.Clock.Service.monotonic_nanos) (.deadline_ns pipe)) (error :mcp.timeout)))

    (type WaitGuard (meta (escape Never) (derive None))
      (record (.token Int) (.armed (mut Bool))))

    (module (behavior canonical (Std.Drop WaitGuard))
      (fn drop ((self (at (local) WaitGuard)) (_exit Std.Provided))
        (returns Unit) (effects Std.Reactor.Service) (errors)
        (if (.armed self) (Std.Reactor.Service.deregister (.token self)))))

    (fn cached_stdout_fd ((pipe Pipe)) (returns Int) (effects Std.Process.Service) (errors)
      (do
        (let fd (.stdout_fd pipe))
        (if (!= fd -2)
          fd
          (do
            (let resolved (Std.Process.stdout_fd (.child pipe)))
            (set (.stdout_fd pipe) resolved)
            resolved))))

    (fn cached_stdin_fd ((pipe Pipe)) (returns Int) (effects Std.Process.Service) (errors)
      (do
        (let fd (.stdin_fd pipe))
        (if (!= fd -2)
          fd
          (do
            (let resolved (Std.Process.stdin_fd (.child pipe)))
            (set (.stdin_fd pipe) resolved)
            resolved))))

    (fn wait_fast ((token Int))
      (returns Int) (effects Std.Reactor.Service) (errors)
      (do
        (let (mut done) false)
        (let (mut flags) 0)
        (while (Std.Bool.not done)
          (let raw (Std.Reactor.Service.wait [token] -1))
          (let n (Std.Bytes.len raw))
          (if (< n 4)
            (set done true)
            (do
              (let view (Std.Bytes.View.slice raw))
              (let count (Std.Bytes.Slice.read_i32_be view 0))
              (if (== count 0)
                (set done true)
                (do
                  (let (mut i) 0)
                  (let (mut off) 4)
                  (while (&& (Std.Bool.not done) (&& (< i count) (<= (+ off 9) n)))
                    (if (== (Std.Bytes.Slice.read_i64_be view off) token)
                      (do
                        (set flags (Std.Byte.to_int (Std.Bytes.Slice.raw_at view (+ off 8))))
                        (set done true)))
                    (set i (+ i 1))
                    (set off (+ off 9))))))))
        flags))

    (fn wait_ready ((pipe Pipe) (fd Int) (interest Int))
      (returns Unit) (effects Std.Reactor.Service) (errors Errors)
      (do
        (let token
          (match (Std.Reactor.Service.register fd interest (.deadline_ns pipe))
            (t t)
            ((error (:io msg)) (error (:mcp.transport msg)))))
        (let guard (WaitGuard .token token .armed true))
        (let flags
          (if (&& (Std.Bool.not (Std.Fiber.has_scheduler))
                (&& (Std.Bool.not (Std.Fiber.has_deadline_tokens))
                    (Std.Array.is_empty (Std.Fiber.active_cancel_tokens))))
            (wait_fast token)
            (Std.Reactor.await_token token)))
        (if (!= flags 0) (set (.armed guard) false))
        (if (== flags Std.Reactor.event_timeout) (error :mcp.timeout))))

    (fn refill ((pipe (at (global) Pipe)) (?max_bytes Int (= 8192)))
      (returns Unit) (effects Effects) (errors Errors)
      (do
        (let fd (cached_stdout_fd pipe))
        (while (== (.offset pipe) (Std.Bytes.len (.chunk pipe)))
          (check pipe)
          (match (Std.Process.try_read_stdout (.child pipe) ~max_bytes)
            ((Std.Process.ReadPoll.Chunk bytes) (do (set (.chunk pipe) bytes) (set (.offset pipe) 0)))
            (Std.Process.ReadPoll.WouldBlock
              (wait_ready pipe fd Std.Reactor.interest_read))
            (Std.Process.ReadPoll.Eof
              (error (:mcp.transport "Server closed stdout before a complete reply")))
            ((error (:io_error msg)) (error (:mcp.transport msg)))))))

    (fn read_line
      (doc "Require LF even at EOF. Keep bytes after the delimiter for the next message.")
      ((pipe (at (global) Pipe)) (limit Int))
      (returns (at (global) Std.Bytes)) (effects Effects) (errors Errors (:mcp.protocol String))
      (do
        (if (== (.offset pipe) (Std.Bytes.len (.chunk pipe)))
          (refill pipe (~max_bytes 1024))
          (check pipe))
        (let tail (Std.Bytes.Slice.drop (.chunk pipe) (~count (.offset pipe))))
        (let lf (Std.Bytes.Slice.find_byte tail (Std.Byte.from_int 10) 0))
        (if (>= lf 0)
          (do
            (if (> lf limit)
              (error (:mcp.protocol "Server reply exceeds max_line_bytes")))
            (set (.offset pipe) (+ (.offset pipe) (+ lf 1)))
            (Std.Clone.clone (Std.Bytes.Slice.take tail (~count lf))))
          (do
            (let first_len (Std.Bytes.len tail))
            (if (> first_len limit)
              (error (:mcp.protocol "Server reply exceeds max_line_bytes")))
            (let buf (Std.Bytes.Buf.new (~capacity (if (> first_len 256) (* first_len 2) 256))))
            (Std.Bytes.Buf.push buf tail)
            (set (.offset pipe) (Std.Bytes.len (.chunk pipe)))
            (let (mut done) false)
            (while (Std.Bool.not done)
              (refill pipe (~max_bytes 8192))
              (let next_tail (Std.Bytes.Slice.drop (.chunk pipe) (~count (.offset pipe))))
              (let next_lf (Std.Bytes.Slice.find_byte next_tail (Std.Byte.from_int 10) 0))
              (let n (if (< next_lf 0) (Std.Bytes.len next_tail) next_lf))
              (if (> n (- limit (Std.Bytes.Buf.len buf)))
                (error (:mcp.protocol "Server reply exceeds max_line_bytes")))
              (Std.Bytes.Buf.push buf (Std.Bytes.Slice.take next_tail (~count n)))
              (set done (>= next_lf 0))
              (set (.offset pipe) (+ (.offset pipe) (if done (+ n 1) n))))
            (Std.Bytes.Buf.take buf)))))

    (fn send ((pipe Pipe) (bytes Std.Bytes) (?checked Bool (= false)))
      (returns Unit) (effects Effects) (errors Errors)
      (do
        (let (mut offset) 0)
        (let (mut skip_check) checked)
        (while (< offset (Std.Bytes.len bytes))
          (if skip_check
            (set skip_check false)
            (check pipe))
          (match (Std.Process.try_write_stdin (.child pipe) (Std.Process.stdin_chunk bytes offset))
            (n (when (> n 0)) (set offset (+ offset n)))
            ((error :broken_pipe) (error (:mcp.transport "Server closed stdin")))
            ((error (:io_error msg)) (error (:mcp.transport msg)))
            ((error :would_block)
              (wait_ready pipe (cached_stdin_fd pipe) Std.Reactor.interest_write))
            (_ (error (:mcp.transport "Could not write to server stdin")))))))

    (fn wait_exit ((child Std.Process.Child) (ms Int))
      (returns Bool) (effects Effects) (errors)
      (do
        (let deadline (after_ms ms))
        ; Fast children usually exit on EOF. Back off for slower shutdowns.
        (let (mut delay) 1)
        (let (mut done) false)
        (while (&& (Std.Bool.not done) (< (Std.Time.Clock.Service.monotonic_nanos) deadline))
          (match (Std.Process.try_wait child)
            (Std.Option.None
              (do
                (let next (after_ms delay))
                (Std.Timer.sleep_until_ns (if (< next deadline) next deadline))
                (if (< delay 8) (set delay (* 2 delay)))))
            (_ (set done true))
            ((error _) (set done true))))
        done))

    (fn shutdown ((child Std.Process.Child)) (returns Unit) (effects Effects) (errors)
      (do
        (Std.Process.close_stdin child)
        (if (Std.Bool.not (wait_exit child 500))
          (do
            (match (Std.Process.signal child Std.Process.Signal.Term) (_ ()) ((error _) ()))
            (let _ (wait_exit child 200))))))

    ; Even if interrupted during a wait, close the handles and reap the child.
    ; The pinned Ship runtime kills a still-running process in Process.close.
    (type Guard (meta (escape Never) (derive None)) (record (.child Std.Process.Child)))
    (module (behavior canonical (Std.Drop Guard))
      (fn drop ((self (at (local) Guard)) (_exit Std.Provided))
        (returns Unit) (effects Std.Process.Service) (errors)
        (Std.Process.close (.child self))))))
