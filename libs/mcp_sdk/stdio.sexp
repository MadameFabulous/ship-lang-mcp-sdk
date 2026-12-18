(add
  (module Stdio
    (let read_chunk 32768)
    (let retain_limit 65536)

    (fn await_stdin_ready ()
      (returns Unit) (effects Std.Reactor.Service) (errors (:io String))
      (do
        (let token (Std.Reactor.Service.register 0 Std.Reactor.interest_read -1))
        (if (> token 0)
          (do
            (let _guard (Std.Reactor.TokenGuard .token token))
            (let _ (Std.Reactor.await_token token))
            ()))))

    (module (struct) Input
      (doc "Wait for pipe readiness before a blocking read so handlers can run while stdin is idle.")
      (type t (meta (derive None)) (new Unit))
      (fn open () (returns t) (effects) (errors) (t ())))

    (module (behavior canonical (Std.Io.Read Input))
      (type Effects (effects Std.Console.Stdin.Service Std.Reactor.Service))
      (type Errors (tags (:io String)))
      (fn read_into ((_src Input) (dst Std.Bytes.Buf) (~max_bytes Int))
        (returns Int) (effects Std.Console.Stdin.Service Std.Reactor.Service) (errors (:io String))
        (if (<= max_bytes 0) 0
          (do
            (await_stdin_ready)
            (Std.Console.Stdin.Service.read_into dst ~max_bytes)))))

    (type TaskKey
      (variant (Num String) (Str String)))
    (module (behavior derived (Std.Hash TaskKey)))

    (fn task_key ((id Std.Wire.Value)) (returns (at (global) TaskKey)) (effects) (errors)
      (match id
        ((Std.Wire.Value.Number literal) (TaskKey.Num (Std.Clone.clone literal)))
        ((Std.Wire.Value.String text) (TaskKey.Str (Std.Clone.clone text)))
        (_ (TaskKey.Str ""))))

    (type EntrySlot (meta (derive None))
      (record (.removed (mut Bool))))

    (type PendingEntry (types 's) (meta (derive None))
      (record (.slot (at (global) EntrySlot)) (.task (Std.Fiber.Task 's Unit))))

    (type Pending (types 's) (meta (derive None))
      (record (.tasks (at (global) (Std.HashMap.Buf TaskKey (PendingEntry 's))))))

    (type PendingGuard (types 's) (meta (escape Never) (derive None))
      (record (.pending (at (global) (Pending 's))) (.key (at (global) TaskKey)) (.slot (at (global) EntrySlot))))

    (module (behavior canonical (Std.Drop (PendingGuard 's)))
      (fn drop ((self (at (local) (PendingGuard 's))) (_exit Std.Provided))
        (returns Unit) (effects) (errors)
        (if (Std.Bool.not (.removed (.slot self)))
          (do
            (set (.removed (.slot self)) true)
            (let _ (Std.HashMap.Buf.remove (.tasks (.pending self)) (.key self)))
            ()))))

    ; Fibers share a single scheduler. Encoding and appending the delimiter
    ; never suspend, so another worker can only see complete frames.
    (type OutBox (meta (derive None))
      (record
        (.buf (at (global) Std.String.Buf))
        (.flush_immediate (mut Bool))))

    (type ImmediateGuard (meta (escape Never) (derive None))
      (record (.outbox (at (global) OutBox))))

    (module (behavior canonical (Std.Drop ImmediateGuard))
      (fn drop ((self (at (local) ImmediateGuard)) (_exit Std.Provided))
        (returns Unit) (effects) (errors)
        (set (.flush_immediate (.outbox self)) false)))

    (fn flush_outbox ((outbox (at (global) OutBox)))
      (returns Unit) (effects Std.Console.Service) (errors)
      (do
        (let buf (.buf outbox))
        (let size (Std.String.Buf.byte_len buf))
        (if (> size 0)
          (do
            ; Reuse ordinary buffers but release the backing storage of large replies.
            (let text (if (> size retain_limit)
              (Std.String.Buf.take buf)
              (Std.String.Buf.freeze buf)))
            (Std.String.Buf.clear buf)
            (Std.Console.Service.write_bytes (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text)))))))

    (fn rollback_outbox ((outbox OutBox) (mark Int))
      (returns Unit) (effects Std.Console.Service) (errors)
      (do
        (let buf (.buf outbox))
        (let size (Std.String.Buf.byte_len buf))
        (if (> mark 0)
          (do
            (let text (if (> size retain_limit)
              (Std.String.Buf.take buf)
              (Std.String.Buf.freeze buf)))
            (Std.String.Buf.clear buf)
            (let prefix (Std.String.Slice.raw_take_bytes (Std.String.raw_slice text) mark))
            (Std.Console.Service.write_bytes (Std.String.Slice.raw_as_bytes prefix)))
          (if (> size retain_limit)
            (do (let _ (Std.String.Buf.take buf)) ())
            (Std.String.Buf.clear buf)))))

    (fn send_value (types ('a Std.Wire.Encode)) ((outbox (at (global) OutBox)) (value 'a) (immediate Bool))
      (returns Unit) (effects Std.Console.Service) (errors (:wire.encode Std.Wire.EncodeError))
      (do
        (let buf (.buf outbox))
        (let mark (Std.String.Buf.byte_len buf))
        (match (Std.Wire.Encode.encode value (Std.Json.Writer.of_builder buf 0))
          (_
            (do
              (Std.String.Buf.push_str buf "\n")
              (if (|| immediate (|| (.flush_immediate outbox) (>= (Std.String.Buf.byte_len buf) read_chunk)))
                (flush_outbox outbox))))
          ((error err)
            (do
              (rollback_outbox outbox mark)
              (error err))))))

    (fn send_output (types 'ctx (effects 'e))
      ((outbox (at (global) OutBox)) (server (Server 'ctx 'e)) (reply Output))
      (returns Unit) (effects Std.Console.Service) (errors (:wire.encode Std.Wire.EncodeError))
      (do
        (let buf (.buf outbox))
        (let mark (Std.String.Buf.byte_len buf))
        (match (write_output server buf reply)
          (_
            (do
              (Std.String.Buf.push_str buf "\n")
              (if (|| (.flush_immediate outbox) (>= (Std.String.Buf.byte_len buf) read_chunk))
                (flush_outbox outbox))))
          ((error err)
            (do
              (rollback_outbox outbox mark)
              (error err))))))

    (type Dispatch (types (effects 'e))
      (fn ((at (global) Protocol.Request)) (at (global) Output)
        (effects Events.Emit 'e) (errors (:wire.encode Std.Wire.EncodeError))))

    (fn respond (types 'ctx (effects 's) (effects 'e))
      ((server (at (global) (Server 'ctx 's))) (handle (at (global) (Dispatch 'e)))
        (request (at (global) Protocol.Request)) (outbox (at (global) OutBox)))
      (returns Unit) (effects Std.Console.Service 'e) (errors (:wire.encode Std.Wire.EncodeError))
      (match (.changes server)
        ((Std.Option.Some hub) (when (== (method (.capabilities server) (.method request)) Method.Listen))
          (match (Subscriptions.parse (.params request))
            ((error (:mcp.params msg))
              (send_value outbox (Std.JsonRpc.err (.id request) Std.JsonRpc.invalid_params msg) false))
            (requested
              (Changes.serve hub (.id request) (Changes.agree hub requested)
                (~send (fn ((value Std.Wire.Value)) (send_value outbox value true)))
                (~idle (fn () ())) (~stdio true)))))
        (_
          (do
            (let state (Events.start request (Std.Map.contains (.capabilities server) "logging")
              (~limit (.max_events server))))
            (let reply
              (match (handle request)
                (result result)
                ((effect (Events.Emit event))
                  (if (let (Std.Option.Some frame) (Events.notification state event))
                    (do (Std.Fiber.check_cancel) (send_value outbox frame true))))))
            (Std.Fiber.check_cancel)
            (send_output outbox server reply)))))

    (fn find_nl ((input Std.Bytes.Buf) (total Int) (from Int))
      (returns Int) (effects) (errors)
      (do
        (let slice (Std.Bytes.Buf.raw_lock_slice input 0 total))
        (let _lock (Std.Bytes.Buf.Lock .buf input))
        (Std.Bytes.Slice.find_byte slice (Std.Byte.from_int 10) from)))

    (fn take_line_and_next ((input Std.Bytes.Buf) (total Int) (pos Int) (end Int))
      (returns (at (global) (tuple Std.Bytes Int))) (effects) (errors)
      (do
        (let length (- end pos))
        (let slice (Std.Bytes.Buf.raw_lock_slice input 0 total))
        (let _lock (Std.Bytes.Buf.Lock .buf input))
        (let size
          (if (&& (> length 0) (== (Std.Byte.to_int (Std.Bytes.Slice.raw_at slice (- end 1))) 13))
            (- length 1) length))
        (let raw (if (== size 0) (Std.Bytes.empty)
          (Std.Clone.clone (Std.Bytes.Slice.raw_take (Std.Bytes.Slice.raw_drop slice pos) size))))
        (let next_pos (+ end 1))
        (let next_end (if (< next_pos total) (Std.Bytes.Slice.find_byte slice (Std.Byte.from_int 10) next_pos) -1))
        (tuple raw next_end)))

    (type WorkerJob (meta (derive None))
      (record
        (.request (at (global) Protocol.Request))
        (.key (at (global) TaskKey))
        (.slot (at (global) EntrySlot))))

    (type Worker (types 's) (meta (derive None))
      (record
        (.fiber_id (mut (at (global) (Std.Option (Std.Fiber.Id 's)))))
        (.task (mut (at (global) (Std.Option (Std.Fiber.Task 's Unit)))))
        (.job (mut (at (global) (Std.Option WorkerJob))))
        (.stopped (mut Bool))))

    (fn stop_idle_workers (types 's (effects 'e))
      ((pool (at (global) (Std.Array.Buf (Worker 's)))))
      (returns Unit)
      (effects
        (Std.Fiber.Control 's (effects Std.Console.Service 'e) (provides)
          (errors (:wire.encode Std.Wire.EncodeError))))
      (errors)
      (while (> (Std.Array.Buf.len pool) 0)
        (match (Std.Array.Buf.pop pool)
          ((Std.Option.Some worker)
            (do
              (set (.stopped worker) true)
              (if (let (Std.Option.Some fid) (.fiber_id worker))
                (Std.Fiber.Control.wake fid))))
          (Std.Option.None ()))))

    (fn run_worker
      (types 's 'ctx (effects 'r) (effects 'e))
      ((worker (at (global) (Worker 's)))
        (pool (at (global) (Std.Array.Buf (Worker 's))))
        (pool_cap Int)
        (pending (at (global) (Pending 's)))
        (server (at (global) (Server 'ctx 'r)))
        (handle (at (global) (Dispatch 'e)))
        (outbox (at (global) OutBox)))
      (returns Unit)
      (effects
        (Std.Fiber.Control 's (effects Std.Console.Service 'e) (provides)
          (errors (:wire.encode Std.Wire.EncodeError)))
        Std.Console.Service 'e)
      (errors (:wire.encode Std.Wire.EncodeError))
      (do
        (set (.fiber_id worker) (Std.Option.Some (Std.Fiber.Control.current)))
        (while (Std.Bool.not (.stopped worker))
          ; Finish the job's scope before parking. An idle fiber should not
          ; keep the previous request or its arguments alive.
          (if (let (Std.Option.Some job) (.job worker))
            (do
              (set (.job worker) Std.Option.None)
              (let _guard (PendingGuard .pending pending .key (.key job) .slot (.slot job)))
              (respond server handle (.request job) outbox)))
          (Std.Fiber.check_cancel)
          (if (< (Std.Array.Buf.len pool) pool_cap)
            (do
              (Std.Array.Buf.push pool worker)
              (while (&& (Std.Bool.not (.stopped worker)) (Std.Option.is_none (.job worker)))
                (Std.Fiber.Control.park)
                (Std.Fiber.check_cancel)))
            (set (.stopped worker) true)))))

    (fn run
      (types 's 'ctx (effects 'r) (effects 'e))
      ((server (at (global) (Server 'ctx 'r))) (handle (at (global) (Dispatch 'e)))
        (~max_in_flight Int) (~max_line_bytes Int))
      (returns Unit)
      (effects
        (Std.Fiber.Control 's (effects Std.Console.Service 'e) (provides)
          (errors (:wire.encode Std.Wire.EncodeError)))
        Std.Console.Stdin.Service Std.Console.Service Std.Reactor.Service Std.Time.Clock.Service 'e)
      (errors (:io String) :line_too_long (:wire.encode Std.Wire.EncodeError))
      (do
        (let nl (Std.Byte.from_int 10))
        (let (mut input) (Std.Bytes.Buf.new (~capacity read_chunk)))
        (let outbox (OutBox
          .buf (Std.String.Buf.new (~capacity 8192))
          .flush_immediate false))
        (let initial_cap (if (> max_in_flight 64) 64 (if (> max_in_flight 16) max_in_flight 16)))
        (let pool_cap (if (> max_in_flight 8) 8 (if (> max_in_flight 0) max_in_flight 0)))
        (let pool (type (Std.Array.Buf (Worker 's))) (Std.Array.Buf.new (~capacity pool_cap)))
        (let pending (type (Pending 's))
          (Pending .tasks (Std.HashMap.Buf.with_capacity initial_cap)))
        (let (mut active) true)
        (while active
          (flush_outbox outbox)
          ; Wait for stdin readiness only when no complete line remains in input.
          (do
            (set (.flush_immediate outbox) true)
            (let _waiting (ImmediateGuard .outbox outbox))
            (await_stdin_ready))
          ; The prefix retained from the previous read contains no LF. Never rescan it.
          (let scanned (Std.Bytes.Buf.len input))
          (if (== (Std.Console.Stdin.Service.read_into input (~max_bytes read_chunk)) 0)
            (do
              (set active false)
              (if (> scanned 0) (Std.Bytes.Buf.push_byte input nl))))
          (let total (Std.Bytes.Buf.len input))
          (let (mut pos) 0)
          (let (mut spawned) 0)
          (let (mut too_long) false)
          (if (> total 0)
            (do
              (let (mut end) (find_nl input total scanned))
              (while (>= end 0)
                (let length (- end pos))
                (if (> length max_line_bytes)
                  (do (set too_long true) break))
                (let (tuple raw next_end) (take_line_and_next input total pos end))
                (match (Protocol.decode raw)
                  (Protocol.Incoming.Ignore ())
                  ((Protocol.Incoming.Reject reply) (send_value outbox reply false))
                  ((Protocol.Incoming.Cancel id)
                    (do
                      (let key (task_key id))
                      (match (Std.HashMap.Buf.remove (.tasks pending) key)
                        (Std.Option.None ())
                        ((Std.Option.Some entry)
                          (do
                            (set (.removed (.slot entry)) true)
                            (Std.Fiber.cancel_task (.task entry)))))))
                  ((Protocol.Incoming.Call request)
                    (do
                      (let id (.id request))
                      (let key (task_key id))
                      (if (&& (> (Std.HashMap.Buf.len (.tasks pending)) 0)
                              (Std.HashMap.Buf.contains (.tasks pending) key))
                        (send_value outbox (Std.JsonRpc.err id Std.JsonRpc.invalid_request "Duplicate in-flight ID") false)
                        (do
                          (if (>= (Std.HashMap.Buf.len (.tasks pending)) max_in_flight)
                            (do
                              (Std.Fiber.Control.yield)
                              (set spawned 0)))
                          (if (|| (>= (Std.HashMap.Buf.len (.tasks pending)) max_in_flight)
                                  (&& (== (.method request) "completion/complete")
                                    (&& (Std.Map.contains (.capabilities server) "completions")
                                        (Std.Bool.not (admit (.limit server) (Std.Time.Clock.Service.monotonic_nanos))))))
                            (send_value outbox (Std.JsonRpc.err id 429 "Request capacity exceeded") false)
                            (do
                              (let slot (EntrySlot .removed false))
                              (let job (WorkerJob .request request .key key .slot slot))
                              (let task
                                (match (Std.Array.Buf.pop pool)
                                  ((Std.Option.Some worker)
                                    (match (tuple (.task worker) (.fiber_id worker))
                                      ((tuple (Std.Option.Some existing) (Std.Option.Some fid))
                                        (do
                                          (set (.job worker) (Std.Option.Some job))
                                          (Std.Fiber.Control.wake fid)
                                          existing))
                                      (_ (Std.Defect.panic "Idle stdio worker has no task or fiber ID"))))
                                  (Std.Option.None
                                    (do
                                      (let fresh (Worker .fiber_id Std.Option.None .task Std.Option.None
                                        .job (Std.Option.Some job) .stopped false))
                                      (let spawned_task
                                        (Std.Fiber.spawn
                                          (fn () (run_worker fresh pool pool_cap pending server handle outbox))))
                                      (set (.task fresh) (Std.Option.Some spawned_task))
                                      spawned_task))))
                              (Std.HashMap.Buf.put (.tasks pending) ~key (~value (PendingEntry .slot slot .task task)))
                              (set spawned (+ spawned 1)))))))))
                (set pos (+ end 1))
                (set end next_end))))
          (if (> spawned 0)
            (if (&& (== spawned 1) (Std.String.Buf.is_empty (.buf outbox)))
              (do
                ; Single-request turn: flush directly from the worker to avoid a fiber switch before stdout write.
                (set (.flush_immediate outbox) true)
                (let _imm (ImmediateGuard .outbox outbox))
                (Std.Fiber.Control.yield))
              (Std.Fiber.Control.yield)))
          (if (|| too_long (> (- total pos) max_line_bytes))
            (do
              (flush_outbox outbox)
              (stop_idle_workers pool)
              (error :line_too_long)))
          (if (> pos 0)
            (do
              (Std.Bytes.Buf.consume input (~count pos))
              (if (> total retain_limit)
                (do
                  (let tail (Std.Bytes.Buf.freeze input))
                  (set input (Std.Bytes.Buf.new (~capacity read_chunk)))
                  (Std.Bytes.Buf.push input tail))))))
        (flush_outbox outbox)
        (stop_idle_workers pool)))

    (fn serve
      (doc "Serve typed tools over stdin/stdout, cancelling unfinished work when the client exits.")
      (types 'ctx (effects 'e (- Std.Fiber.Control)))
      ((server (at (global) (Server 'ctx 'e))) (ctx (at (global) 'ctx))
        (?max_in_flight Int (= 32)) (?max_line_bytes Int (= 16777216)))
      (returns Unit) (effects Std.Console.Stdin.Service Std.Console.Service Std.Reactor.Service Std.Time.Clock.Service 'e)
      (errors (:io String) :line_too_long (:wire.encode Std.Wire.EncodeError))
      (provide (((Std.Fiber.Scope (Std.Fiber.ScopeOpt.End Std.Fiber.Ending.Cancel)) Std.Fiber.Control))
        (run server (fn ((request (at (global) Protocol.Request))) (dispatch_output server request ctx))
          ~max_in_flight ~max_line_bytes)))

    (fn flush_out ((out Std.String.Buf))
      (returns Unit) (effects Std.Console.Service) (errors)
      (if (Std.Bool.not (Std.String.Buf.is_empty out))
        (do
          ; Reuse ordinary buffers but release the backing storage of large replies.
          (let text (if (> (Std.String.Buf.byte_len out) retain_limit)
            (Std.String.Buf.take out)
            (Std.String.Buf.freeze out)))
          (Std.String.Buf.clear out)
          (Std.Console.Service.write_bytes (Std.String.Slice.raw_as_bytes (Std.String.raw_slice text)))
          (Std.Console.Service.flush))))

    (fn dispatch_serial_line
      (types 'ctx)
      ((server (at (global) (Server 'ctx (effects)))) (ctx (at (global) 'ctx))
        (out Std.String.Buf) (raw Std.Bytes))
      (returns Unit) (effects Std.Console.Service Std.Time.Clock.Service) (errors (:wire.encode Std.Wire.EncodeError))
      (do
        (let mark (Std.String.Buf.byte_len out))
        (match (match (Protocol.decode raw)
            ((Protocol.Incoming.Call request)
              (if (&& (== (.method request) "completion/complete")
                      (&& (Std.Option.is_some (.completions server))
                          (Std.Bool.not (admit (.limit server) (Std.Time.Clock.Service.monotonic_nanos)))))
                (write_output server out (Output.Value (Std.JsonRpc.err (.id request) 429 "Request capacity exceeded")))
                (write_output server out (dispatch_output server request ctx))))
            ((Protocol.Incoming.Reject reply) (write_output server out (Output.Value reply)))
            ((or Protocol.Incoming.Ignore (Protocol.Incoming.Cancel _)) ()))
          (_ (if (> (Std.String.Buf.byte_len out) mark) (Std.String.Buf.push_str out "\n")))
          ((error err)
            (do
              ; Only the complete replies preceding this failed encoding may escape.
              (if (> mark 0)
                (do
                  (let prefix (Std.String.Buf.raw_lock_slice out 0 mark))
                  (let _lock (Std.String.Buf.Lock .buf out))
                  (Std.Console.Service.write_bytes (Std.String.Slice.raw_as_bytes prefix))
                  (Std.Console.Service.flush)))
              (error err))))))

    (fn serve_serial
      (doc "Run pure handlers on the reader thread. Batch only complete, already buffered requests. A change hub still needs concurrent subscriptions.")
      (types 'ctx)
      ((server (at (global) (Server 'ctx (effects)))) (ctx (at (global) 'ctx))
        (?max_line_bytes Int (= 16777216)))
      (returns Unit) (effects Std.Console.Stdin.Service Std.Console.Service Std.Reactor.Service Std.Time.Clock.Service)
      (errors (:io String) :line_too_long (:wire.encode Std.Wire.EncodeError))
      (if (Std.Option.is_some (.changes server))
        (serve server ctx ~max_line_bytes)
        (do
          (let nl (Std.Byte.from_int 10))
          (let (mut input) (Std.Bytes.Buf.new (~capacity read_chunk)))
          (let out (Std.String.Buf.new (~capacity 8192)))
          (let (mut active) true)
          (while active
            ; The prefix retained from the previous read contains no LF. Never rescan it.
            (let scanned (Std.Bytes.Buf.len input))
            (if (== (Std.Console.Stdin.Service.read_into input (~max_bytes read_chunk)) 0)
              (do
                (set active false)
                (if (> scanned 0) (Std.Bytes.Buf.push_byte input nl))))
            (let total (Std.Bytes.Buf.len input))
            (let (mut pos) 0)
            (if (> total 0)
              (do
                (let slice (Std.Bytes.Buf.raw_lock_slice input 0 total))
                (let _lock (Std.Bytes.Buf.Lock .buf input))
                (let (mut end) (Std.Bytes.Slice.find_byte slice nl scanned))
                (while (>= end 0)
                  (let length (- end pos))
                  (if (> length max_line_bytes)
                    (do (flush_out out) (error :line_too_long)))
                  (let size
                    (if (&& (> length 0) (== (Std.Byte.to_int (Std.Bytes.Slice.raw_at slice (- end 1))) 13))
                      (- length 1) length))
                  (let raw (if (== size 0) (Std.Bytes.empty)
                    (Std.Clone.clone (Std.Bytes.Slice.raw_take (Std.Bytes.Slice.raw_drop slice pos) size))))
                  (dispatch_serial_line server ctx out raw)
                  (if (>= (Std.String.Buf.byte_len out) read_chunk) (flush_out out))
                  (set pos (+ end 1))
                  (set end (if (< pos total) (Std.Bytes.Slice.find_byte slice nl pos) -1)))))
            ; Flush even when a partial next line or an ignored notification ends this read.
            (flush_out out)
            (if (> (- total pos) max_line_bytes) (error :line_too_long))
            (if (> pos 0)
              (do
                (Std.Bytes.Buf.consume input (~count pos))
                (if (> total retain_limit)
                  (do
                    (let tail (Std.Bytes.Buf.freeze input))
                    (set input (Std.Bytes.Buf.new (~capacity read_chunk)))
                    (Std.Bytes.Buf.push input tail)))))))))

    (fn serve_events
      (doc "Serve handlers with the Events.Emit effect, including tools that also perform I/O.")
      (types 'ctx (effects 'e (- Std.Fiber.Control Events.Emit)))
      ((server (at (global) (Server 'ctx (effects Events.Emit 'e)))) (ctx (at (global) 'ctx))
        (?max_in_flight Int (= 32)) (?max_line_bytes Int (= 16777216)))
      (returns Unit) (effects Std.Console.Stdin.Service Std.Console.Service Std.Reactor.Service Std.Time.Clock.Service 'e)
      (errors (:io String) :line_too_long (:wire.encode Std.Wire.EncodeError))
      (provide (((Std.Fiber.Scope (Std.Fiber.ScopeOpt.End Std.Fiber.Ending.Cancel)) Std.Fiber.Control))
        (run server (fn ((request (at (global) Protocol.Request))) (dispatch_output server request ctx))
          ~max_in_flight ~max_line_bytes)))))
