(mount Std)

(add
  (module TaskFilesTests
    (fn task_obj ((id String) (status String))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map
        (=> "taskId" (Std.Wire.Value.String (Std.Clone.clone id)))
        (=> "status" (Std.Wire.Value.String (Std.Clone.clone status))))))

    (fn hex_digest ((id String))
      (returns (at (global) String)) (effects) (errors)
      (Std.Bytes.to_hex (Std.Crypto.Hash.sha256 (Std.String.to_bytes id))))

    (fn task_path ((dir String) (id String))
      (returns (at (global) String)) (effects) (errors)
      (interpolate (hole dir) "/task-" (hole (hex_digest id)) ".json"))

    (fn temp_path ((dir String) (id String))
      (returns (at (global) String)) (effects) (errors)
      (interpolate (hole dir) "/.task-" (hole (hex_digest id)) ".tmp"))

    (fn repeat_a ((count Int))
      (returns (at (global) String)) (effects) (errors)
      (do
        (let (mut s) "a")
        (let buf (Std.String.Buf.new (~capacity count)))
        (let (mut rem) count)
        (while (> rem 0)
          (if (== (Std.Int.remainder rem 2) 1)
            (Std.String.Buf.push buf s))
          (set rem (/ rem 2))
          (if (> rem 0)
            (set s (interpolate (hole s) (hole s)))))
        (Std.String.Buf.take buf)))

    (fn is_storage_error ((res (Std.Option String)))
      (returns Bool) (effects) (errors)
      (match res
        ((Std.Option.Some msg) (Std.Bool.not (Std.String.is_empty msg)))
        (Std.Option.None false)))

    (fn load_err ((store Std.Files.Memory.Store) (dir String))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (provide (((Std.Files.Memory.Reader store) Std.Files.Read.Service))
        (match (TaskFiles.load dir)
          ((error (:mcp.storage msg)) (Std.Option.Some msg))
          (_ Std.Option.None))))

    (type SaveErr (variant Ok TooLarge (Storage String)))

    (fn save_err ((store Std.Files.Memory.Store) (dir String) (id String) (val Std.Wire.Value))
      (returns (at (global) SaveErr)) (effects) (errors)
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (match (TaskFiles.save dir id val)
          ((error :mcp.too_large) SaveErr.TooLarge)
          ((error (:mcp.storage msg)) (SaveErr.Storage msg))
          (_ SaveErr.Ok))))

    (fn storage_msg ((err SaveErr))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (match err
        ((SaveErr.Storage msg) (Std.Option.Some msg))
        (_ Std.Option.None)))

    (fn remove_err ((store Std.Files.Memory.Store) (dir String) (id String))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (match (TaskFiles.remove dir id)
          ((error (:mcp.storage msg)) (Std.Option.Some msg))
          (_ Std.Option.None))))

    (fn lock_err ((store Std.Files.Memory.Store) (dir String))
      (returns (at (global) (Std.Option String))) (effects) (errors)
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (match (TaskFiles.lock dir)
          ((error (:mcp.storage msg)) (Std.Option.Some msg))
          (_ Std.Option.None))))

    (test "lock creates nested directories, uses Write effect only, and rejects invalid dir paths"
      (let store (Std.Files.Memory.empty))
      (#expect (is_storage_error (lock_err store "")))
      (#expect (is_storage_error (lock_err store "bad\u{0}dir")))
      ; Only Write.Service is required for lock.
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (let guard (TaskFiles.lock "state/tasks/"))
        (Std.Files.Lock.release guard)
        ; Re-locking existing directory succeeds and releases on drop.
        (let _auto (TaskFiles.lock "state/tasks"))
        ())
      (#expect (Std.Files.Memory.Store.has_dir store "state"))
      (#expect (Std.Files.Memory.Store.has_dir store "state/tasks"))
      ; Existing regular file at dir path must fail.
      (Std.Files.Memory.Store.put_file store "not-a-dir" (Std.String.to_bytes "data"))
      (#expect (is_storage_error (lock_err store "not-a-dir"))))

    (test "save, load, and remove handle opaque IDs with minimal effects and zero traversal"
      (let store (Std.Files.Memory.empty))
      (let dir "state/tasks")
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (let _g (TaskFiles.lock dir))
        ())
      (let long_id (interpolate "long-" (hole (repeat_a 300))))
      (let ids [
        "Ab+Cd/Ef0123456789+abc/def=="
        "../escape"
        "../../etc/passwd"
        "nested/path\\slash"
        "."
        ".."
        "task-\"quoted\"-🚀-\n\t"
        long_id
      ])
      ; Save uses Write.Service only.
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (for (id ids)
          (TaskFiles.save dir id (task_obj id "working"))))
      ; No temp files remain and all files live directly inside state/tasks.
      (for (id ids)
        (#expect (Std.Files.Memory.Store.has_file store (task_path dir id)))
        (#expect (Std.Bool.not (Std.Files.Memory.Store.has_file store (temp_path dir id)))))
      ; Load uses Read.Service only.
      (let loaded
        (provide (((Std.Files.Memory.Reader store) Std.Files.Read.Service))
          (TaskFiles.load dir)))
      (#expect (== (Std.Map.len loaded) (Std.Array.len ids)))
      (for (id ids)
        (#expect (== (Std.Map.get loaded id) (Std.Option.Some (task_obj id "working")))))
      ; Atomic overwrite updates existing task cleanly.
      (let first (Std.Array.at ids 0))
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (TaskFiles.save dir first (task_obj first "completed")))
      (let updated
        (provide (((Std.Files.Memory.Reader store) Std.Files.Read.Service))
          (TaskFiles.load dir)))
      (#expect (== (Std.Map.get updated first) (Std.Option.Some (task_obj first "completed"))))
      ; Remove uses Write.Service only and is idempotent.
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (TaskFiles.remove dir first)
        (TaskFiles.remove dir first)
        (TaskFiles.remove dir "never-existed+id/=="))
      (let after
        (provide (((Std.Files.Memory.Reader store) Std.Files.Read.Service))
          (TaskFiles.load dir)))
      (#expect (== (Std.Map.len after) (- (Std.Array.len ids) 1)))
      (#expect (Std.Option.is_none (Std.Map.get after first))))

    (test "load ignores lock, temp, and unrelated files and recovers from interrupted writes"
      (let store (Std.Files.Memory.empty))
      (let dir "tasks")
      (let id_a "alpha+1/==")
      (let id_b "beta+2/==")
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (let _g (TaskFiles.lock dir))
        (TaskFiles.save dir id_a (task_obj id_a "working")))
      ; Plant lock file, leftover temp files, unrelated files, and a subdirectory.
      (Std.Files.Memory.Store.put_file store "tasks/.lock" (Std.String.to_bytes "locked"))
      (Std.Files.Memory.Store.put_file store (temp_path dir id_a) (Std.String.to_bytes "{\"taskId\":"))
      (Std.Files.Memory.Store.put_file store (temp_path dir id_b) (Std.String.to_bytes "corrupt"))
      (Std.Files.Memory.Store.put_file store
        (interpolate (hole (task_path dir id_a)) ".tmp") (Std.String.to_bytes "partial"))
      (Std.Files.Memory.Store.put_file store "tasks/other.json" (Std.String.to_bytes "{not json"))
      (Std.Files.Memory.Store.put_file store "tasks/README.txt" (Std.String.to_bytes "keep me"))
      (Std.Files.Memory.Store.put_file store "tasks/sub/nested.json" (Std.String.to_bytes "nested"))
      ; Load returns only committed task A and ignores all temp/lock/unrelated entries.
      (let loaded
        (provide (((Std.Files.Memory.Reader store) Std.Files.Read.Service))
          (TaskFiles.load dir)))
      (#expect (== (Std.Map.len loaded) 1))
      (#expect (== (Std.Map.get loaded id_a) (Std.Option.Some (task_obj id_a "working"))))
      ; Saving over an interrupted temp file recovers cleanly without touching unrelated files.
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (TaskFiles.save dir id_a (task_obj id_a "completed")))
      (#expect (Std.Bool.not (Std.Files.Memory.Store.has_file store (temp_path dir id_a))))
      ; Removing a task with only a leftover temp file clears the stale temp file idempotently.
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (TaskFiles.remove dir id_b))
      (#expect (Std.Bool.not (Std.Files.Memory.Store.has_file store (temp_path dir id_b))))
      ; Unrelated files remain completely untouched.
      (provide (((Std.Files.Memory.Reader store) Std.Files.Read.Service))
        (#expect (== (Std.Files.read (Std.Files.Path.Relative.parse "tasks/README.txt")) "keep me"))
        (#expect (== (Std.Files.read (Std.Files.Path.Relative.parse "tasks/other.json")) "{not json"))))

    (test "load rejects invalid filenames, non-regular entries, malformed JSON, and taskId mismatches"
      ; Missing directory and non-directory path fail.
      (let empty_store (Std.Files.Memory.empty))
      (#expect (is_storage_error (load_err empty_store "missing")))
      (Std.Files.Memory.Store.put_file empty_store "file-path" (Std.String.to_bytes "{}"))
      (#expect (is_storage_error (load_err empty_store "file-path")))
      ; Invalid task-*.json filenames.
      (let upper_hex "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF")
      (let bad_names [
        "tasks/task-.json"
        "tasks/task-short.json"
        (interpolate "tasks/task-" (hole upper_hex) ".json")
        "tasks/task-zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz.json"
      ])
      (for (bad bad_names)
        (let s (Std.Files.Memory.empty))
        (Std.Files.Memory.Store.put_file s bad (Std.String.to_bytes "{\"taskId\":\"x\"}"))
        (#expect (is_storage_error (load_err s "tasks"))))
      ; Directory named like a valid task file must be rejected.
      (let dir_entry_store (Std.Files.Memory.empty))
      (let valid_name (task_path "tasks" "dir-collision"))
      (Std.Files.Memory.Store.add_dir dir_entry_store "tasks")
      (Std.Files.Memory.Store.add_dir dir_entry_store valid_name)
      (#expect (is_storage_error (load_err dir_entry_store "tasks")))
      ; Invalid JSON, empty, trailing garbage, duplicate keys, non-objects, bad taskId, and mismatch.
      (let id "strict-json-id")
      (let path (task_path "tasks" id))
      (let bad_bodies [
        ""
        "{broken"
        "{\"taskId\":\"strict-json-id\"} trailing"
        "{\"taskId\":\"strict-json-id\",\"taskId\":\"strict-json-id\"}"
        "[]"
        "null"
        "42"
        "{}"
        "{\"taskId\":123}"
        "{\"taskId\":\"\"}"
        "{\"taskId\":\"wrong-id\"}"
      ])
      (for (body bad_bodies)
        (let s (Std.Files.Memory.empty))
        (Std.Files.Memory.Store.put_file s path (Std.String.to_bytes body))
        (#expect (is_storage_error (load_err s "tasks"))))
      ; Invalid UTF-8 bytes must be rejected.
      (let utf8_store (Std.Files.Memory.empty))
      (let bad_utf8 (Std.Bytes.from_array [(Std.Byte.from_int 255) (Std.Byte.from_int 254)]))
      (Std.Files.Memory.Store.put_file utf8_store path bad_utf8)
      (#expect (is_storage_error (load_err utf8_store "tasks"))))

    (test "load and save enforce 256 entry capacity and 1 MiB file size bounds"
      ; Capacity: 256 task files plus unrelated/temp/lock files succeed; 257th fails.
      (let cap_store (Std.Files.Memory.empty))
      (Std.Files.Memory.Store.add_dir cap_store "tasks")
      (Std.Files.Memory.Store.put_file cap_store "tasks/.lock" (Std.String.to_bytes ""))
      (Std.Files.Memory.Store.put_file cap_store "tasks/.task-leftover.tmp" (Std.String.to_bytes ""))
      (Std.Files.Memory.Store.put_file cap_store "tasks/notes.txt" (Std.String.to_bytes "ok"))
      (let (mut i) 0)
      (while (< i 256)
        (let id (interpolate "task-" (hole (Std.Int.to_string i))))
        (let body (interpolate "{\"taskId\":\"" (hole id) "\"}"))
        (Std.Files.Memory.Store.put_file cap_store (task_path "tasks" id) (Std.String.to_bytes body))
        (set i (+ i 1)))
      (let loaded
        (provide (((Std.Files.Memory.Reader cap_store) Std.Files.Read.Service))
          (TaskFiles.load "tasks")))
      (#expect (== (Std.Map.len loaded) 256))
      ; Adding the 257th task file trips the limit.
      (let extra_id "task-256")
      (Std.Files.Memory.Store.put_file cap_store (task_path "tasks" extra_id)
        (Std.String.to_bytes "{\"taskId\":\"task-256\"}"))
      (#expect (is_storage_error (load_err cap_store "tasks")))
      ; Exact max_file_bytes succeeds; max_file_bytes + 1 fails on both save and load.
      (let big_store (Std.Files.Memory.empty))
      (let big_id "big-task")
      (let overhead (+ (Std.String.byte_len "{\"blob\":\"") (Std.String.byte_len "\",\"taskId\":\"big-task\"}")))
      (let exact_pad (- TaskFiles.max_file_bytes overhead))
      (let exact_val (Std.Wire.Value.Object (Std.Map
        (=> "taskId" (Std.Wire.Value.String big_id))
        (=> "blob" (Std.Wire.Value.String (repeat_a exact_pad))))))
      (let over_val (Std.Wire.Value.Object (Std.Map
        (=> "taskId" (Std.Wire.Value.String big_id))
        (=> "blob" (Std.Wire.Value.String (repeat_a (+ exact_pad 1)))))))
      (Std.Files.Memory.Store.add_dir big_store "tasks")
      ; Exact boundary succeeds in save and load.
      (provide (((Std.Files.Memory.Writer big_store) Std.Files.Write.Service))
        (TaskFiles.save "tasks" big_id exact_val))
      (let loaded_exact
        (provide (((Std.Files.Memory.Reader big_store) Std.Files.Read.Service))
          (TaskFiles.load "tasks")))
      (#expect (== (Std.Map.get loaded_exact big_id) (Std.Option.Some exact_val)))
      ; 1 byte over max_file_bytes fails save with :mcp.too_large without modifying existing file or leaving temp.
      (#expect (== (save_err big_store "tasks" big_id over_val) SaveErr.TooLarge))
      (#expect (Std.Bool.not (Std.Files.Memory.Store.has_file big_store (temp_path "tasks" big_id))))
      (let intact
        (provide (((Std.Files.Memory.Reader big_store) Std.Files.Read.Service))
          (TaskFiles.load "tasks")))
      (#expect (== (Std.Map.get intact big_id) (Std.Option.Some exact_val)))
      ; Directly planting max_file_bytes + 1 on disk fails load.
      (let raw_over (Std.Json.encode_bytes over_val))
      (#expect (== (Std.Bytes.len raw_over) (+ TaskFiles.max_file_bytes 1)))
      (Std.Files.Memory.Store.put_file big_store (task_path "tasks" big_id) raw_over)
      (#expect (is_storage_error (load_err big_store "tasks"))))

    (test "save and remove validate inputs, clean up on failure, and emit safe diagnostics"
      (let store (Std.Files.Memory.empty))
      (let secret_dir "secret-dir-token/tasks")
      (let secret_id "secret-id-token+abc/==")
      (Std.Files.Memory.Store.add_dir store "secret-dir-token")
      (Std.Files.Memory.Store.add_dir store secret_dir)
      ; Pre-populate a valid task so failed saves must leave it intact.
      (provide (((Std.Files.Memory.Writer store) Std.Files.Write.Service))
        (TaskFiles.save secret_dir secret_id (task_obj secret_id "working")))
      ; Collect error messages across failure modes and verify no secret dir or ID leaks.
      (let bad_num (Std.Wire.Value.Object (Std.Map
        (=> "taskId" (Std.Wire.Value.String secret_id))
        (=> "n" (Std.Wire.Value.Number "not-a-number")))))
      (let errs [
        (storage_msg (save_err store "" secret_id (task_obj secret_id "working")))
        (storage_msg (save_err store secret_dir "" (task_obj secret_id "working")))
        (storage_msg (save_err store secret_dir secret_id Std.Wire.Value.Null))
        (storage_msg (save_err store secret_dir secret_id (task_obj "other-id" "working")))
        (storage_msg (save_err store secret_dir secret_id bad_num))
        (storage_msg (save_err store "missing-secret-dir-token" secret_id (task_obj secret_id "working")))
        (remove_err store "" secret_id)
        (remove_err store secret_dir "")
        (load_err store "")
        (load_err store "missing-secret-dir-token")
      ])
      (for (err errs)
        (match err
          (Std.Option.None (#expect false))
          ((Std.Option.Some msg)
            (do
              (#expect (Std.Bool.not (Std.String.is_empty msg)))
              (#expect (Std.Bool.not (Std.String.contains msg (~needle "secret-dir-token"))))
              (#expect (Std.Bool.not (Std.String.contains msg (~needle "secret-id-token"))))))))
      ; Existing task survived all failed saves and no temp file was left behind.
      (#expect (Std.Bool.not (Std.Files.Memory.Store.has_file store (temp_path secret_dir secret_id))))
      (let loaded
        (provide (((Std.Files.Memory.Reader store) Std.Files.Read.Service))
          (TaskFiles.load secret_dir)))
      (#expect (== (Std.Map.get loaded secret_id) (Std.Option.Some (task_obj secret_id "working"))))
      ; If destination is unexpectedly a directory, save fails and cleans up its temp file.
      (let blocked_id "blocked-dest")
      (Std.Files.Memory.Store.add_dir store (task_path secret_dir blocked_id))
      (#expect (is_storage_error (storage_msg (save_err store secret_dir blocked_id (task_obj blocked_id "working")))))
      (#expect (Std.Bool.not (Std.Files.Memory.Store.has_file store (temp_path secret_dir blocked_id)))))))
