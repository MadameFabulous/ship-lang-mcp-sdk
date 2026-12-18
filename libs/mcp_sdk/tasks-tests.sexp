(mount Std)
(mount Mcp)

(add
  (module TasksTests
    (fn task_meta ((?roots Bool (= false)) (?form Bool (= false)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (do
        (let (mut caps) (type (Std.Map String Std.Wire.Value))
          (Std.Map (=> "extensions" (Tasks.capabilities))))
        (if roots
          (set caps (Std.Map.put caps (~key "roots") (~value (Std.Wire.Value.Object (Std.Map.empty))))))
        (if form
          (set caps (Std.Map.put caps (~key "elicitation")
            (~value (Std.Wire.Value.Object (Std.Map (=> "form" (Std.Wire.Value.Object (Std.Map.empty)))))))))
        (Std.Wire.Value.Object (Std.Map
          (=> Protocol.version_key (Std.Wire.Value.String Protocol.version))
          (=> Protocol.capabilities_key (Std.Wire.Value.Object caps))))))

    (fn plain_meta () (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map
        (=> Protocol.version_key (Std.Wire.Value.String Protocol.version))
        (=> Protocol.capabilities_key (Std.Wire.Value.Object (Std.Map.empty))))))

    (fn call_req ((id Int) (tool String) (meta Std.Wire.Value))
      (returns (at (global) Protocol.Request)) (effects) (errors)
      (Protocol.Request
        .id (Std.Wire.Value.Number (Std.Int.to_string id))
        .method "tools/call"
        .params (Std.Wire.Value.Object (Std.Map
          (=> "name" (Std.Wire.Value.String (Std.Clone.clone tool)))
          (=> "arguments" (Std.Wire.Value.Object (Std.Map.empty)))
          (=> "_meta" meta)))))

    (fn task_req ((id Int) (method String) (task_id (Std.Option String)) (meta Std.Wire.Value)
        (?extra (Std.Map String Std.Wire.Value) (= (Std.Map.empty))))
      (returns (at (global) Protocol.Request)) (effects) (errors)
      (do
        (let (mut fields) (Std.Map.put extra (~key "_meta") (~value meta)))
        (if (let (Std.Option.Some tid) task_id)
          (set fields (Std.Map.put fields (~key "taskId") (~value (Std.Wire.Value.String tid)))))
        (Protocol.Request
          .id (Std.Wire.Value.Number (Std.Int.to_string id))
          .method (Std.Clone.clone method)
          .params (Std.Wire.Value.Object fields))))

    (fn principal ((issuer String) (subject String))
      (returns (at (global) Authorization.Principal)) (effects) (errors)
      (Authorization.Principal
        .issuer (Std.Clone.clone issuer)
        .subject (Std.Clone.clone subject)
        .audience "https://mcp.example/mcp"
        .expires_at 9999
        .scopes ["read"]))

    (fn extract_result ((reply (Std.Option Std.Wire.Value)))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match reply
        ((Std.Option.Some obj)
          (match (Std.Wire.Value.get obj "result")
            ((Std.Option.Some res) res)
            (Std.Option.None (Std.Defect.panic "Expected result in JSON-RPC reply"))))
        (Std.Option.None (Std.Defect.panic "Expected Some reply from Tasks.dispatch"))))

    (fn parse_json ((raw String)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (match (Std.Json.parse raw)
        (v v)
        ((error _) (Std.Defect.panic "Invalid test JSON"))))

    (fn form_request () (returns (at (global) Inputs.Request)) (effects) (errors)
      (Inputs.Request.Elicit
        (parse_json
          "{\"mode\":\"form\",\"message\":\"Confirm\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}},\"required\":[\"ok\"]}}")))

    (fn roots_answer () (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (parse_json "{\"roots\":[{\"uri\":\"file:///workspace\",\"name\":\"ws\"}]}"))

    (fn form_answer () (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (parse_json "{\"action\":\"accept\",\"content\":{\"ok\":true}}"))

    (fn advance_ms ((clock (at (global) Std.Timer.Virtual.State)) (ms Int)) (returns Unit) (effects) (errors)
      (set (.now_ns clock) (+ (.now_ns clock) (* ms 1000000))))

    (fn mk_service ((tools (at (global) (Std.Map String Tasks.Support))) (prepare (at (global) Tasks.Prepare)))
      (returns (at (global) (Tasks.Service (effects)))) (effects) (errors)
      (provide (((Std.Crypto.Random.Fixed b"01234567890123456789012345678901") Std.Crypto.Random.Service))
        (Tasks.service tools prepare)))

    ; Seeds an entry via Tasks.put (avoiding InputServer.token's raw_hmac_sha256, which Ship's interpreter denies).
    (fn seed_entry (types (effects 'p))
      ((store (at (global) (Tasks.Service 'p))) (id String) (tool String) (job (at (global) Tasks.Job))
        (who (at (global) Tasks.Owner)))
      (returns (at (global) Std.Wire.Value)) (effects Std.Time.Clock.Service 'p) (errors (:mcp.storage String))
      (do
        (let stamp (Tasks.timestamp))
        (let work (Tasks.Work .tool tool .job job))
        (let entry (Tasks.Entry .id id .created stamp .changed stamp .owner who
          .since (Std.Time.Clock.Service.monotonic_nanos) .work (Std.Option.Some work)
          .status (Tasks.active_status work)))
        (let created (Tasks.snapshot entry true))
        (Tasks.put store entry)
        created))

    (test "core state machine transitions working -> completed, working -> failed, and input_required -> working -> completed"
      (let clock (Std.Timer.Virtual.new))
      (let fast_job (Tasks.Job .delay_ms 500
        .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "done-fast"))))
      (let boom_job (Tasks.Job .delay_ms 200
        .finish (fn ((_a Inputs.Fields)) (error (:mcp.internal "secret internal stack trace")))))
      (let interactive_job (Tasks.Job .delay_ms 300
        .inputs (Inputs.Round .requests (Std.Map
          (=> "r" (Inputs.roots))
          (=> "c" (form_request))))
        .finish (fn ((answers Inputs.Fields))
          (if (&& (Std.Map.contains answers "r") (Std.Map.contains answers "c"))
            (Mcp.ToolResult.text "both-answered")
            (Mcp.ToolResult.error_text "missing")))))
      (let tools (Std.Map
        (=> "fast" Tasks.Support.Optional)
        (=> "boom" Tasks.Support.Required)
        (=> "interactive" Tasks.Support.Required)
        (=> "immediate" Tasks.Support.Optional)
        (=> "ask" Tasks.Support.Optional)))
      (let prepare
        (fn ((req Protocol.Request)) (returns (at (global) Tasks.Plan))
          (match (Std.Wire.Value.get (.params req) "name")
            ((Std.Option.Some (Std.Wire.Value.String "interactive")) (Tasks.Plan.Schedule interactive_job))
            ((Std.Option.Some (Std.Wire.Value.String "ask"))
              (Tasks.Plan.Ask (Inputs.Round .requests (Std.Map (=> "r" (Inputs.roots))))))
            (_ Tasks.Plan.Immediate))))
      (let store (mk_service tools prepare))
      (provide (((Std.Timer.Virtual.Clock clock)))
        ; Capability gating: Support.Optional without capability returns None; Support.Required returns -32021.
        (#expect (Std.Option.is_none (Tasks.dispatch store Std.Option.None (call_req 1 "fast" (plain_meta)))))
        (let missing_reply (Tasks.dispatch store Std.Option.None (call_req 2 "boom" (plain_meta))))
        (#expect (match missing_reply
          ((Std.Option.Some obj)
            (match (Std.Wire.Value.get obj "error")
              ((Std.Option.Some err) (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32021"))))
              (_ false)))
          (_ false)))
        ; Task verbs without capability also return -32021.
        (for (verb ["tasks/get" "tasks/update" "tasks/cancel"])
          (#expect (match (Tasks.dispatch store Std.Option.None (task_req 3 verb (Std.Option.Some "any") (plain_meta)))
            ((Std.Option.Some obj)
              (match (Std.Wire.Value.get obj "error")
                ((Std.Option.Some err) (== (Std.Wire.Value.get err "code") (Std.Option.Some (Std.Wire.Value.Number "-32021"))))
                (_ false)))
            (_ false))))
        ; Plan.Immediate returns None; Plan.Ask returns input_required response without creating a task entry.
        (#expect (Std.Option.is_none (Tasks.dispatch store Std.Option.None (call_req 4 "immediate" (task_meta)))))
        (let ask_res (extract_result (Tasks.dispatch store Std.Option.None (call_req 5 "ask" (task_meta (~roots true))))))
        (#expect (== (Std.Wire.Value.get ask_res "resultType") (Std.Option.Some (Std.Wire.Value.String "input_required"))))
        (#expect (Std.Map.is_empty (.entries store)))

        ; 1. working -> completed after delay_ms
        (let fast_id "task-fast")
        (let fast_created (seed_entry store fast_id "fast" fast_job Std.Option.None))
        (#expect (== (Std.Wire.Value.get fast_created "resultType") (Std.Option.Some (Std.Wire.Value.String "task"))))
        (#expect (== (Std.Wire.Value.get fast_created "status") (Std.Option.Some (Std.Wire.Value.String "working"))))
        (#expect (Std.Option.is_none (Std.Wire.Value.get fast_created "result")))
        ; Tick at 499ms: still working
        (advance_ms clock 499)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (let fast_mid (extract_result (Tasks.dispatch store Std.Option.None (task_req 11 "tasks/get" (Std.Option.Some fast_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get fast_mid "resultType") (Std.Option.Some (Std.Wire.Value.String "complete"))))
        (#expect (== (Std.Wire.Value.get fast_mid "status") (Std.Option.Some (Std.Wire.Value.String "working"))))
        ; Tick at 500ms: completed with tool result
        (advance_ms clock 1)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (let fast_done (extract_result (Tasks.dispatch store Std.Option.None (task_req 12 "tasks/get" (Std.Option.Some fast_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get fast_done "status") (Std.Option.Some (Std.Wire.Value.String "completed"))))
        (let fast_call (ClientResult.call (Std.Option.with_default (Std.Wire.Value.get fast_done "result") (~default Std.Wire.Value.Null))))
        (#expect (Std.Bool.not (.is_error fast_call)))
        (#expect (== (.content fast_call) [(Prompts.text_content "done-fast")]))

        ; 2. working -> failed hides internal diagnostic
        (let boom_id "task-boom")
        (let _ (seed_entry store boom_id "boom" boom_job Std.Option.None))
        (advance_ms clock 200)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (let boom_done (extract_result (Tasks.dispatch store Std.Option.None (task_req 21 "tasks/get" (Std.Option.Some boom_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get boom_done "status") (Std.Option.Some (Std.Wire.Value.String "failed"))))
        (let boom_err (Std.Option.with_default (Std.Wire.Value.get boom_done "error") (~default Std.Wire.Value.Null)))
        (#expect (== (Std.Wire.Value.get boom_err "code") (Std.Option.Some (Std.Wire.Value.Number "-32603"))))
        (#expect (== (Std.Wire.Value.get boom_err "message") (Std.Option.Some (Std.Wire.Value.String "Task execution failed"))))

        ; 3. input_required -> partial update -> working -> completed
        ; Without client roots+form capability, Tasks.dispatch returns InputServer.response without creating a task entry.
        (let before_count (Std.Map.len (.entries store)))
        (let no_cap (Tasks.dispatch store Std.Option.None (call_req 30 "interactive" (task_meta (~roots true) (~form false)))))
        (#expect (Std.Option.is_some no_cap))
        (#expect (== (Std.Map.len (.entries store)) before_count))
        ; Seed input_required task and verify summary omits inputRequests while tasks/get includes both keys.
        (let int_id "task-interactive")
        (let int_created (seed_entry store int_id "interactive" interactive_job Std.Option.None))
        (#expect (== (Std.Wire.Value.get int_created "status") (Std.Option.Some (Std.Wire.Value.String "input_required"))))
        (#expect (Std.Option.is_none (Std.Wire.Value.get int_created "inputRequests")))
        (let int_get1 (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 32 "tasks/get" (Std.Option.Some int_id) (task_meta)))))
        (let reqs1 (Std.Option.with_default (Std.Wire.Value.get int_get1 "inputRequests") (~default Std.Wire.Value.Null)))
        (#expect (Std.Option.is_some (Std.Wire.Value.get reqs1 "r")))
        (#expect (Std.Option.is_some (Std.Wire.Value.get reqs1 "c")))
        ; Partial update supplies "r" only -> remains input_required with only "c" outstanding.
        (let upd1 (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 33 "tasks/update" (Std.Option.Some int_id) (task_meta)
            (~extra (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Map (=> "r" (roots_answer)))))))))))
        (#expect (== (Std.Wire.Value.get upd1 "resultType") (Std.Option.Some (Std.Wire.Value.String "complete"))))
        (let int_get2 (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 34 "tasks/get" (Std.Option.Some int_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get int_get2 "status") (Std.Option.Some (Std.Wire.Value.String "input_required"))))
        (let reqs2 (Std.Option.with_default (Std.Wire.Value.get int_get2 "inputRequests") (~default Std.Wire.Value.Null)))
        (#expect (Std.Option.is_none (Std.Wire.Value.get reqs2 "r")))
        (#expect (Std.Option.is_some (Std.Wire.Value.get reqs2 "c")))
        ; Supplying already-answered or unknown keys is a safe no-op.
        (let _ (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 35 "tasks/update" (Std.Option.Some int_id) (task_meta)
            (~extra (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Map
              (=> "r" (roots_answer))
              (=> "unknown" Std.Wire.Value.Null))))))))))
        (let int_get2b (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 36 "tasks/get" (Std.Option.Some int_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get int_get2b "status") (Std.Option.Some (Std.Wire.Value.String "input_required"))))
        ; Supplying final answer "c" moves task to working and resets delay baseline.
        (advance_ms clock 5000)
        (let _ (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 37 "tasks/update" (Std.Option.Some int_id) (task_meta)
            (~extra (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Map (=> "c" (form_answer)))))))))))
        (let int_get3 (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 38 "tasks/get" (Std.Option.Some int_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get int_get3 "status") (Std.Option.Some (Std.Wire.Value.String "working"))))
        ; Still working before 300ms elapses from the update.
        (advance_ms clock 299)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (let int_get3b (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 39 "tasks/get" (Std.Option.Some int_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get int_get3b "status") (Std.Option.Some (Std.Wire.Value.String "working"))))
        ; Completes at 300ms with both answers delivered to finish.
        (advance_ms clock 1)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (let int_done (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 40 "tasks/get" (Std.Option.Some int_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get int_done "status") (Std.Option.Some (Std.Wire.Value.String "completed"))))
        (let int_call (ClientResult.call (Std.Option.with_default (Std.Wire.Value.get int_done "result") (~default Std.Wire.Value.Null))))
        (#expect (== (.content int_call) [(Prompts.text_content "both-answered")]))))

    (test "owner isolation protects tasks across principals, issuers, anonymous callers, and subscriptions"
      (let clock (Std.Timer.Virtual.new))
      (let tools (Std.Map (=> "work" Tasks.Support.Required)))
      (let work_job (Tasks.Job .delay_ms 1000
        .inputs (Inputs.Round .requests (Std.Map (=> "r" (Inputs.roots))))
        .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "ok"))))
      (let prepare (fn ((_req Protocol.Request)) (returns (at (global) Tasks.Plan)) Tasks.Plan.Immediate))
      (let store (mk_service tools prepare))
      (let alice (Std.Option.Some (principal "https://auth.example" "alice")))
      (let bob (Std.Option.Some (principal "https://auth.example" "bob")))
      (let alice_other (Std.Option.Some (principal "https://other.example" "alice")))
      (let anon (type (Std.Option Authorization.Principal)) Std.Option.None)
      (provide (((Std.Timer.Virtual.Clock clock)))
        (let alice_id "task-alice")
        (let anon_id "task-anon")
        (let _ (seed_entry store alice_id "work" work_job (Tasks.owner alice)))
        (let _ (seed_entry store anon_id "work" work_job (Tasks.owner anon)))
        ; Unauthorized callers cannot get, update, or cancel alice's task.
        (for (caller [bob alice_other anon])
          (for (req [
            (task_req 3 "tasks/get" (Std.Option.Some alice_id) (task_meta))
            (task_req 4 "tasks/update" (Std.Option.Some alice_id) (task_meta)
              (~extra (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Map (=> "r" (roots_answer))))))))
            (task_req 5 "tasks/cancel" (Std.Option.Some alice_id) (task_meta))
          ])
            (#expect (match (Tasks.dispatch store caller req)
              ((error (:mcp.params msg)) (== msg "Unknown task"))
              (_ false)))))
        ; Authenticated caller cannot access anonymous task.
        (#expect (match (Tasks.dispatch store alice (task_req 6 "tasks/get" (Std.Option.Some anon_id) (task_meta)))
          ((error (:mcp.params msg)) (== msg "Unknown task"))
          (_ false)))
        ; Tasks.subscribe filters taskIds strictly by owner.
        (let requested (Subscriptions.Filter .task_ids [alice_id anon_id "missing"]))
        (let (tuple alice_filter alice_events)
          (Tasks.subscribe store (Tasks.owner alice) requested (Subscriptions.Filter)))
        (#expect (== (.task_ids alice_filter) [alice_id]))
        (#expect (== (Std.Array.len alice_events) 1))
        (let (tuple bob_filter bob_events)
          (Tasks.subscribe store (Tasks.owner bob) requested (Subscriptions.Filter)))
        (#expect (Std.Array.is_empty (.task_ids bob_filter)))
        (#expect (Std.Array.is_empty bob_events))
        (let (tuple anon_filter anon_events)
          (Tasks.subscribe store (Tasks.owner anon) requested (Subscriptions.Filter)))
        (#expect (== (.task_ids anon_filter) [anon_id]))
        (#expect (== (Std.Array.len anon_events) 1))))

    (test "TTL expiry cancels stale input_required tasks and evicts expired terminal tasks"
      (let clock (Std.Timer.Virtual.new))
      (let tools (Std.Map (=> "quick" Tasks.Support.Required) (=> "wait" Tasks.Support.Required)))
      (let quick_job (Tasks.Job .delay_ms 0 .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "instant"))))
      (let wait_job (Tasks.Job .delay_ms 100
        .inputs (Inputs.Round .requests (Std.Map (=> "r" (Inputs.roots))))
        .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "never"))))
      (let prepare (fn ((_req Protocol.Request)) (returns (at (global) Tasks.Plan)) Tasks.Plan.Immediate))
      (let store (mk_service tools prepare))
      (provide (((Std.Timer.Virtual.Clock clock)))
        (let quick_id "task-quick")
        (let wait_id "task-wait")
        (let _ (seed_entry store quick_id "quick" quick_job Std.Option.None))
        (let _ (seed_entry store wait_id "wait" wait_job Std.Option.None))
        ; Tick at 0ms completes quick_id immediately.
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (let q0 (extract_result (Tasks.dispatch store Std.Option.None (task_req 3 "tasks/get" (Std.Option.Some quick_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get q0 "status") (Std.Option.Some (Std.Wire.Value.String "completed"))))
        ; At ttl_ms - 1: quick_id is still present and wait_id is still input_required.
        (advance_ms clock (- Tasks.ttl_ms 1))
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (#expect (== (Std.Wire.Value.get (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 4 "tasks/get" (Std.Option.Some quick_id) (task_meta)))) "status")
          (Std.Option.Some (Std.Wire.Value.String "completed"))))
        (#expect (== (Std.Wire.Value.get (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 5 "tasks/get" (Std.Option.Some wait_id) (task_meta)))) "status")
          (Std.Option.Some (Std.Wire.Value.String "input_required"))))
        ; At ttl_ms: quick_id is evicted, wait_id transitions to cancelled (retained for another ttl_ms).
        (advance_ms clock 1)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (#expect (match (Tasks.dispatch store Std.Option.None (task_req 6 "tasks/get" (Std.Option.Some quick_id) (task_meta)))
          ((error (:mcp.params msg)) (== msg "Unknown task"))
          (_ false)))
        (#expect (== (Std.Wire.Value.get (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 7 "tasks/get" (Std.Option.Some wait_id) (task_meta)))) "status")
          (Std.Option.Some (Std.Wire.Value.String "cancelled"))))
        ; After another ttl_ms: cancelled wait_id is evicted too.
        (advance_ms clock Tasks.ttl_ms)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (#expect (match (Tasks.dispatch store Std.Option.None (task_req 8 "tasks/get" (Std.Option.Some wait_id) (task_meta)))
          ((error (:mcp.params msg)) (== msg "Unknown task"))
          (_ false)))
        (#expect (Std.Map.is_empty (.entries store)))))

    (type CommitSpy (meta (derive None))
      (record
        (.calls (mut Int) (= 0))
        (.mode (mut String) (= "ok"))))

    (test "invalid transitions, cancel idempotency, validation bounds, and commit failure handling"
      (let clock (Std.Timer.Virtual.new))
      (let spy (CommitSpy))
      (let commit
        (fn ((_id String) (_entry (at (global) (Std.Option Tasks.Entry))))
          (returns Unit) (effects) (errors (:mcp.storage String) :mcp.too_large)
          (do
            (set (.calls spy) (+ (.calls spy) 1))
            (match (.mode spy)
              ("too_large"
                (do
                  ; Fail only the first call (completed -> fallback to failed succeeds on second call).
                  (set (.mode spy) "ok")
                  (error :mcp.too_large)))
              ("always_too_large" (error :mcp.too_large))
              ("storage" (error (:mcp.storage "disk full")))
              (_ ())))))
      (let work_job (Tasks.Job .delay_ms 100 .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "ok"))))
      (let wait_job (Tasks.Job .delay_ms 100
        .inputs (Inputs.Round .requests (Std.Map (=> "r" (Inputs.roots))))
        .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "ok"))))
      (let tools (Std.Map
        (=> "neg" Tasks.Support.Required)
        (=> "over" Tasks.Support.Required)
        (=> "stateful" Tasks.Support.Required)
        (=> "work" Tasks.Support.Required)
        (=> "wait" Tasks.Support.Required)))
      (let prepare
        (fn ((req Protocol.Request)) (returns (at (global) Tasks.Plan))
          (match (Std.Wire.Value.get (.params req) "name")
            ((Std.Option.Some (Std.Wire.Value.String "neg"))
              (Tasks.Plan.Schedule (Tasks.Job .delay_ms -1 .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "x")))))
            ((Std.Option.Some (Std.Wire.Value.String "over"))
              (Tasks.Plan.Schedule (Tasks.Job .delay_ms (+ Tasks.ttl_ms 1) .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "x")))))
            ((Std.Option.Some (Std.Wire.Value.String "stateful"))
              (Tasks.Plan.Schedule (Tasks.Job .delay_ms 0
                .inputs (Inputs.Round .state (Std.Option.Some "forbidden"))
                .finish (fn ((_a Inputs.Fields)) (Mcp.ToolResult.text "x")))))
            (_ (Tasks.Plan.Schedule work_job)))))
      (let store
        (provide (((Std.Crypto.Random.Fixed b"01234567890123456789012345678901") Std.Crypto.Random.Service))
          (Tasks.service tools prepare (~commit commit))))
      (provide (((Std.Timer.Virtual.Clock clock)))
        ; Invalid delay_ms and forbidden requestState reject with :mcp.internal.
        (for (bad_tool ["neg" "over" "stateful"])
          (#expect (match (Tasks.dispatch store Std.Option.None (call_req 1 bad_tool (task_meta)))
            ((error (:mcp.internal _)) true)
            (_ false))))
        ; Missing or non-string taskId rejects with :mcp.params.
        (#expect (match (Tasks.dispatch store Std.Option.None (task_req 2 "tasks/get" Std.Option.None (task_meta)))
          ((error (:mcp.params _)) true) (_ false)))
        (#expect (match (Tasks.dispatch store Std.Option.None (task_req 3 "tasks/get" Std.Option.None (task_meta)
          (~extra (Std.Map (=> "taskId" (Std.Wire.Value.Number "1"))))))
          ((error (:mcp.params _)) true) (_ false)))

        ; Create a working task; tasks/update on working must fail.
        (let w_id "task-work")
        (let _ (seed_entry store w_id "work" work_job Std.Option.None))
        (#expect (match (Tasks.dispatch store Std.Option.None
          (task_req 5 "tasks/update" (Std.Option.Some w_id) (task_meta)
            (~extra (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Map.empty)))))))
          ((error (:mcp.params msg)) (== msg "Task is not waiting for input"))
          (_ false)))

        ; Cancel working task -> cancelled; repeating cancel is idempotent and does NOT call commit again.
        (let c1 (extract_result (Tasks.dispatch store Std.Option.None (task_req 6 "tasks/cancel" (Std.Option.Some w_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get c1 "resultType") (Std.Option.Some (Std.Wire.Value.String "complete"))))
        (let calls_after_cancel (.calls spy))
        (let c2 (extract_result (Tasks.dispatch store Std.Option.None (task_req 7 "tasks/cancel" (Std.Option.Some w_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get c2 "resultType") (Std.Option.Some (Std.Wire.Value.String "complete"))))
        (#expect (== (.calls spy) calls_after_cancel))
        (#expect (== (Std.Wire.Value.get (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 8 "tasks/get" (Std.Option.Some w_id) (task_meta)))) "status")
          (Std.Option.Some (Std.Wire.Value.String "cancelled"))))
        ; Updating a cancelled task fails.
        (#expect (match (Tasks.dispatch store Std.Option.None
          (task_req 9 "tasks/update" (Std.Option.Some w_id) (task_meta)
            (~extra (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Map.empty)))))))
          ((error (:mcp.params msg)) (== msg "Task is not waiting for input"))
          (_ false)))

        ; input_required validation: missing inputResponses and invalid answer payload fail cleanly.
        (let wait_id "task-wait-err")
        (let _ (seed_entry store wait_id "wait" wait_job Std.Option.None))
        (#expect (match (Tasks.dispatch store Std.Option.None (task_req 11 "tasks/update" (Std.Option.Some wait_id) (task_meta)))
          ((error (:mcp.params _)) true) (_ false)))
        (#expect (match (Tasks.dispatch store Std.Option.None
          (task_req 12 "tasks/update" (Std.Option.Some wait_id) (task_meta)
            (~extra (Std.Map (=> "inputResponses" (Std.Wire.Value.Object (Std.Map (=> "r" Std.Wire.Value.Null))))))))
          ((error (:mcp.params _)) true) (_ false)))
        ; Cancel input_required task transitions to cancelled.
        (let _ (extract_result (Tasks.dispatch store Std.Option.None (task_req 13 "tasks/cancel" (Std.Option.Some wait_id) (task_meta)))))
        (#expect (== (Std.Wire.Value.get (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 14 "tasks/get" (Std.Option.Some wait_id) (task_meta)))) "status")
          (Std.Option.Some (Std.Wire.Value.String "cancelled"))))

        ; :mcp.too_large on completed transitions to failed instead of getting stuck.
        (let big_id "task-big")
        (let _ (seed_entry store big_id "work" work_job Std.Option.None))
        (set (.mode spy) "too_large")
        (advance_ms clock 100)
        (Tasks.tick store (Std.Time.Clock.Service.monotonic_nanos))
        (#expect (== (Std.Wire.Value.get (extract_result (Tasks.dispatch store Std.Option.None
          (task_req 16 "tasks/get" (Std.Option.Some big_id) (task_meta)))) "status")
          (Std.Option.Some (Std.Wire.Value.String "failed"))))
        ; Cancelling a failed task is idempotent and does not invoke commit.
        (let calls_before_noop (.calls spy))
        (let _ (extract_result (Tasks.dispatch store Std.Option.None (task_req 17 "tasks/cancel" (Std.Option.Some big_id) (task_meta)))))
        (#expect (== (.calls spy) calls_before_noop))

        ; Storage failure during put leaves .entries unchanged (no uncommitted state visible).
        (let count_before_fail (Std.Map.len (.entries store)))
        (set (.mode spy) "storage")
        (#expect (match (seed_entry store "task-fail-storage" "work" work_job Std.Option.None)
          ((error (:mcp.storage _)) true) (_ false)))
        (#expect (== (Std.Map.len (.entries store)) count_before_fail))
        ; :mcp.too_large on non-completed put maps to :mcp.storage and leaves .entries unchanged.
        (set (.mode spy) "always_too_large")
        (#expect (match (seed_entry store "task-fail-large" "work" work_job Std.Option.None)
          ((error (:mcp.storage _)) true) (_ false)))
        (#expect (== (Std.Map.len (.entries store)) count_before_fail))

        ; Capacity limit (256 entries) rejects new scheduled tasks in Tasks.dispatch before token minting.
        (set (.mode spy) "ok")
        (let (mut i) (Std.Map.len (.entries store)))
        (while (< i Tasks.capacity)
          (let _ (seed_entry store (++ "cap-" (Std.Int.to_string i)) "work" work_job Std.Option.None))
          (set i (+ i 1)))
        (#expect (== (Std.Map.len (.entries store)) Tasks.capacity))
        (#expect (match (Tasks.dispatch store Std.Option.None (call_req 20 "work" (task_meta)))
          ((error (:mcp.internal msg)) (== msg "Task capacity reached"))
          (_ false)))))))
