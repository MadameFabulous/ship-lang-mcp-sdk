(mount Std)
(mount Mcp)

(add
  (module Tasks
    (doc "SEP-2663 scheduled tool results. Each service belongs to one HTTP endpoint and scheduler.")
    (let extension "io.modelcontextprotocol/tasks")
    (let ttl_ms 120000)
    (let poll_ms 100)
    (let capacity 256)

    (type Finish (fn (Inputs.Fields) (at (global) Mcp.ToolResult) (errors (:mcp.internal String))))
    (type Job (meta (derive None))
      (record (.delay_ms Int (= 0)) (.inputs Inputs.Round (= (Inputs.Round)))
        (.state Std.Wire.Value (= Std.Wire.Value.Null)) (.finish (at (global) Finish))))
    (type Plan (meta (derive None)) (variant Immediate (Ask Inputs.Round) (Schedule Job)))
    (type Prepare (fn (Protocol.Request) (at (global) Plan) (errors (:mcp.params String) (:mcp.internal String))))
    (type Support (variant Optional Required))
    (type Owner (Std.Option (tuple String String)))
    (type Work (meta (derive None))
      (record (.tool String) (.job Job) (.answers Inputs.Fields (= (Std.Map.empty)))))
    (type Entry (meta (derive None))
      (record
        (.id String) (.owner Owner) (.created String) (.changed String) (.since Int)
        (.status String) (.work (Std.Option Work) (= Std.Option.None))
        (.result (Std.Option Std.Wire.Value) (= Std.Option.None))))

    (type Commit (types (effects 'p))
      (fn (String (at (global) (Std.Option Entry))) Unit (effects 'p) (errors (:mcp.storage String) :mcp.too_large)))
    (type Service (types (effects 'p)) (meta (derive None))
      (record
        (.key Std.Bytes)
        (.serial (mut Int) (= 0))
        (.tools (Std.Map String Support))
        (.prepare (at (global) Prepare))
        (.commit (at (global) (Std.Option (Commit 'p))) (= Std.Option.None))
        (.changes (mut (at (global) Changes.Hub)) (= (Changes.hub)))
        (.entries (mut (at (global) (Std.Map String Entry))) (= (Std.Map.empty)))))

    (fn service (types (effects 'p))
      ((tools (at (global) (Std.Map String Support))) (prepare (at (global) Prepare))
        (?commit (at (global) (Commit 'p))))
      (returns (at (global) (Service 'p))) (effects Std.Crypto.Random.Service) (errors)
      (Service .key (Std.Crypto.Random.Service.bytes 32) .tools tools .prepare prepare .commit commit))

    (fn owner ((identity (at (global) (Std.Option Authorization.Principal))))
      (returns (at (global) Owner)) (effects) (errors)
      (match identity
        (Std.Option.None Std.Option.None)
        ((Std.Option.Some who) (Std.Option.Some (tuple (.issuer who) (.subject who))))))

    (fn capabilities ((?existing (at (global) Inputs.Fields) (= (Std.Map.empty))))
      (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map.put existing (~key extension) (~value (Std.Wire.Value.Object (Std.Map.empty))))))

    (fn enabled ((caps Inputs.Fields)) (returns Bool) (effects) (errors)
      (match (Std.Map.get caps "extensions")
        ((Std.Option.Some extensions) (Std.Option.is_some (Inputs.object extensions extension)))
        (_ false)))

    (fn declared ((params Std.Wire.Value)) (returns Bool) (effects) (errors)
      (do
        (let meta (Std.Option.with_default (Std.Wire.Value.get params "_meta") (~default Std.Wire.Value.Null)))
        (let caps (Std.Option.with_default (Std.Wire.Value.get meta Protocol.capabilities_key) (~default Std.Wire.Value.Null)))
        (match caps
          ((Std.Wire.Value.Object fields) (enabled fields))
          (_ false))))

    (fn verb ((name String)) (returns Bool) (effects) (errors)
      (matches name (or "tasks/get" "tasks/update" "tasks/cancel")))

    (fn missing ((req Protocol.Request)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Protocol.error_response (Std.Option.Some (.id req)) -32021 "Missing required client capability"
        (~data (Std.Wire.Value.Object (Std.Map (=> "requiredCapabilities"
          (Std.Wire.Value.Object (Std.Map (=> "extensions" (capabilities))))))))))

    (fn timestamp () (returns (at (global) String)) (effects Std.Time.Clock.Service) (errors)
      (Std.Time.Instant.to_rfc3339 (Std.Time.Clock.now)))

    (fn pending ((work (at (global) Work)))
      (returns (at (global) Inputs.Round)) (effects) (errors)
      (do
        (let (mut requests) (.requests (.inputs (.job work))))
        (for (field (Std.Map.entries (.answers work)))
          (set requests (Std.Map.remove requests (.key field))))
        (Inputs.Round .requests requests)))

    (fn active_status ((work Work)) (returns (at (global) String)) (effects) (errors)
      (if (== (Std.Map.len (.answers work)) (Std.Map.len (.requests (.inputs (.job work)))))
        "working" "input_required"))

    (fn detail ((entry (at (global) Entry)) (?summary Bool (= false)))
      (returns (at (global) Inputs.Fields)) (effects) (errors)
      (do
        (let (mut fields) (Std.Map
          (=> "taskId" (Std.Wire.Value.String (.id entry)))
          (=> "status" (Std.Wire.Value.String (.status entry)))
          (=> "createdAt" (Std.Wire.Value.String (.created entry)))
          (=> "lastUpdatedAt" (Std.Wire.Value.String (.changed entry)))
          (=> "ttlMs" (Std.Wire.Value.Number (Std.Int.to_string ttl_ms)))
          (=> "pollIntervalMs" (Std.Wire.Value.Number (Std.Int.to_string poll_ms)))))
        (if (Std.Bool.not summary)
          (match (.status entry)
            ("input_required"
              (if (let (Std.Option.Some work) (.work entry))
                (set fields (Std.Map.put fields (~key "inputRequests")
                  (~value (Std.Wire.Value.Object (Inputs.request_fields (pending work))))))))
            ("failed"
              (set fields (Std.Map.put fields (~key "error") (~value (Std.Wire.Value.Object (Std.Map
                (=> "code" (Std.Wire.Value.Number "-32603"))
                (=> "message" (Std.Wire.Value.String "Task execution failed"))))))))
            ("completed"
              (if (let (Std.Option.Some result) (.result entry))
                (set fields (Std.Map.put fields (~key "result") (~value result)))))
            (_ ())))
        fields))

    (fn snapshot ((entry (at (global) Entry)) (create Bool)) (returns (at (global) Std.Wire.Value)) (effects) (errors)
      (Std.Wire.Value.Object (Std.Map.put (detail entry (~summary create))
        (~key "resultType") (~value (Std.Wire.Value.String (if create "task" "complete"))))))

    (fn event ((entry (at (global) Entry))) (returns (at (global) Subscriptions.Event)) (effects) (errors)
      (Subscriptions.Event.Task (Std.Wire.Value.Object (detail entry))))

    (fn subscribe (types (effects 'p))
      ((store (at (global) (Service 'p))) (who Owner) (requested Subscriptions.Filter)
        (base (at (global) Subscriptions.Filter)))
      (returns (at (global) (tuple Subscriptions.Filter (Std.Array Subscriptions.Event)))) (effects) (errors)
      (do
        (let ids (type (Std.Array.Buf String)) (Std.Array.Buf.new))
        (let initial (type (Std.Array.Buf Subscriptions.Event)) (Std.Array.Buf.new))
        (for (id (.task_ids requested))
          (if (let (Std.Option.Some entry) (Std.Map.get (.entries store) id))
            (if (== who (.owner entry))
              (do
                (Std.Array.Buf.push ids (.id entry))
                (Std.Array.Buf.push initial (event entry))))))
        (tuple (with base .task_ids (Std.Array.Buf.take ids)) (Std.Array.Buf.take initial))))

    ; Candidates are immutable. No caller or subscriber observes an uncommitted change.
    (fn put (types (effects 'p)) ((store (at (global) (Service 'p))) (entry (at (global) Entry)))
      (returns Unit) (effects 'p) (errors (:mcp.storage String))
      (match (if (let (Std.Option.Some write) (.commit store)) (write (.id entry) (Std.Option.Some entry)))
        ; A pure result that is too large will never fit on retry. Persist a small protocol failure instead.
        ((error :mcp.too_large)
          (if (== (.status entry) "completed")
            (put store (with entry .status "failed" .result Std.Option.None))
            (error (:mcp.storage "Task snapshot exceeds the storage limit"))))
        (_
          (do
            (set (.entries store) (Std.Map.put (.entries store) (~key (.id entry)) (~value entry)))
            (Changes.publish (.changes store) (event entry) (~owner (.owner entry)))))))

    (fn forget (types (effects 'p)) ((store (at (global) (Service 'p))) (id String))
      (returns Unit) (effects 'p) (errors (:mcp.storage String))
      (do
        (if (let (Std.Option.Some write) (.commit store))
          (match (write id Std.Option.None)
            ((error :mcp.too_large) (error (:mcp.storage "Cannot remove expired task")))
            (_ ())))
        (set (.entries store) (Std.Map.remove (.entries store) id))))

    (fn terminal ((entry (at (global) Entry)) (status (at (global) String)) (now Int)
        (?result (at (global) Std.Wire.Value)))
      (returns (at (global) Entry)) (effects Std.Time.Clock.Service) (errors)
      (with entry .work Std.Option.None .result result .status status .since now .changed (timestamp)))

    (type ToolResult
      (record (.kind String (= "complete") (meta (Std.Wire.name "resultType")))
        (.content (Std.Array Mcp.Content)) (.is_error Bool (meta (Std.Wire.name "isError")))
        (.structured (Std.Option Std.Wire.Value) (meta (Std.Wire.name "structuredContent") (Std.Wire.none Omit)))))

    (fn finish ((work Work)) (returns (at (global) Std.Wire.Value)) (effects)
      (errors (:wire.encode Std.Wire.EncodeError) (:mcp.internal String))
      (do
        (let job (.job work))
        (let result (job.finish (.answers work)))
        (Std.Wire.to_value (ToolResult .content (.content result) .is_error (.is_error result)
          .structured (.structured_content result)))))

    (fn advance (types (effects 'p))
      ((store (at (global) (Service 'p))) (entry (at (global) Entry)) (now Int))
      (returns Unit) (effects Std.Time.Clock.Service 'p) (errors (:mcp.storage String))
      (do
        (let elapsed (/ (- now (.since entry)) 1000000))
        (match (.work entry)
          (Std.Option.None (if (>= elapsed ttl_ms) (forget store (.id entry))))
          ((Std.Option.Some _) (when (== (.status entry) "input_required"))
            (if (>= elapsed ttl_ms) (put store (terminal entry "cancelled" now))))
          ((Std.Option.Some work)
            (if (>= elapsed (.delay_ms (.job work)))
              (put store (match (finish work)
                ((error _) (terminal entry "failed" now))
                (result (terminal entry "completed" now (~result result))))))))))

    (fn tick (types (effects 'p)) ((store (at (global) (Service 'p))) (now Int))
      (returns Unit) (effects Std.Time.Clock.Service 'p) (errors (:mcp.storage String))
      (do
        (let (mut failed) false)
        (for (item (Std.Map.entries (.entries store)))
          (match (advance store (.value item) now)
            ((error _) (set failed true))
            (_ ())))
        (if failed (error (:mcp.storage "Could not commit one or more task transitions")))))

    (effect StorageFailure ((message String)) (returns Unit))

    (fn run (types (effects 'p)) ((store (at (global) (Service 'p))))
      (returns Unit) (effects Std.Time.Clock.Service Std.Reactor.Service 'p) (errors)
      (match (run_monitored store)
        ((effect (StorageFailure _)) ())
        (_ ())))

    (fn run_monitored
      (doc "Retry failed commits on subsequent ticks. Notify the application once per outage.")
      (types (effects 'p)) ((store (at (global) (Service 'p))))
      (returns Unit) (effects Std.Time.Clock.Service Std.Reactor.Service StorageFailure 'p) (errors)
      (do
        (let (mut notified) false)
        (while true
          (Std.Timer.sleep (Std.Time.Duration.millis poll_ms))
          (Std.Fiber.check_cancel)
          (match (tick store (Std.Time.Clock.Service.monotonic_nanos))
            ((error (:mcp.storage msg))
              (do
                (if (Std.Bool.not notified) (StorageFailure msg))
                (set notified true)))
            (_ (set notified false))))))

    (fn create (types (effects 'p))
      ((store (at (global) (Service 'p))) (tool (at (global) String)) (job (at (global) Job))
        (who (at (global) Owner)) (req Protocol.Request))
      (returns (at (global) Std.Wire.Value)) (effects Std.Time.Clock.Service 'p)
      (errors (:mcp.storage String) (:mcp.internal String) (:mcp.params String) (:wire.encode Std.Wire.EncodeError))
      (do
        (if (|| (< (.delay_ms job) 0) (> (.delay_ms job) ttl_ms)) (error (:mcp.internal "Invalid task delay")))
        (if (>= (Std.Map.len (.entries store)) capacity) (error (:mcp.internal "Task capacity reached")))
        (let round (.inputs job))
        (let waiting (Std.Bool.not (Std.Map.is_empty (.requests round))))
        (if (Std.Option.is_some (.state round)) (error (:mcp.internal "Tasks cannot use requestState")))
        (if waiting (Inputs.check_round round))
        (if (&& waiting (Std.Bool.not (Inputs.allows (Inputs.declared (.params req)) (Inputs.required round))))
          (InputServer.response req round)
          (do
            (set (.serial store) (+ (.serial store) 1))
            (let id (InputServer.token (.key store) (Std.Int.to_string (.serial store))))
            (let stamp (timestamp))
            (let work (Work .tool tool .job job))
            (let entry (Entry .id id .created stamp .changed stamp .owner who
              .since (Std.Time.Clock.Service.monotonic_nanos) .work (Std.Option.Some work) .status (active_status work)))
            (let reply (Std.JsonRpc.ok (.id req) (snapshot entry true)))
            (put store entry)
            reply))))

    (fn update (types (effects 'p))
      ((store (at (global) (Service 'p))) (entry (at (global) Entry)) (params Std.Wire.Value))
      (returns Unit) (effects Std.Time.Clock.Service 'p) (errors (:mcp.params String) (:mcp.storage String))
      (do
        (let work (match (.work entry)
          ((Std.Option.Some item) (when (== (.status entry) "input_required")) item)
          (_ (error (:mcp.params "Task is not waiting for input")))))
        (let supplied (match (Inputs.object params "inputResponses")
          (Std.Option.None (error (:mcp.params "Expected inputResponses object")))
          ((Std.Option.Some values) values)))
        (let outstanding (.requests (pending work)))
        (let (mut answers) (.answers work))
        (for (field (Std.Map.entries supplied))
          (let key (.key field))
          (if (let (Std.Option.Some input) (Std.Map.get outstanding key))
            (do
              (Inputs.check_answer input (.value field))
              (set answers (Std.Map.put answers (~key (Std.Clone.clone key)) (~value (Std.Clone.clone (.value field))))))))
        (if (!= (Std.Map.len answers) (Std.Map.len (.answers work)))
          (do
            (let next (with work .answers answers))
            (put store (with entry .work (Std.Option.Some next) .status (active_status next)
              .since (Std.Time.Clock.Service.monotonic_nanos) .changed (timestamp)))))))

    (fn control (types (effects 'p)) ((store (at (global) (Service 'p))) (owner Owner) (req Protocol.Request))
      (returns (at (global) Std.Wire.Value)) (effects Std.Time.Clock.Service 'p)
      (errors (:mcp.storage String) (:mcp.params String) (:wire.encode Std.Wire.EncodeError))
      (do
        (let params (.params req))
        (let id (match (Std.Wire.Value.get params "taskId")
          ((Std.Option.Some (Std.Wire.Value.String key)) key)
          (_ (error (:mcp.params "Expected taskId")))))
        (let entry (match (Std.Map.get (.entries store) id)
          ((Std.Option.Some found) (when (== owner (.owner found))) found)
          (_ (error (:mcp.params "Unknown task")))))
        (let ack (Std.Wire.Value.Object (Std.Map (=> "resultType" (Std.Wire.Value.String "complete")))))
        (match (.method req)
          ("tasks/get" (Std.JsonRpc.ok (.id req) (snapshot entry false)))
          ("tasks/update" (do (update store entry params) (Std.JsonRpc.ok (.id req) ack)))
          (_
            (do
              (if (matches (.status entry) (or "working" "input_required"))
                (put store (terminal entry "cancelled" (Std.Time.Clock.Service.monotonic_nanos))))
              (Std.JsonRpc.ok (.id req) ack))))))

    (fn dispatch (types (effects 'p)) ((store (at (global) (Service 'p))) (identity (at (global) (Std.Option Authorization.Principal)))
        (req (at (global) Protocol.Request)))
      (returns (at (global) (Std.Option Std.Wire.Value))) (effects Std.Time.Clock.Service 'p)
      (errors (:mcp.storage String) (:mcp.params String) (:mcp.internal String) (:wire.encode Std.Wire.EncodeError))
      (do
        (let who (owner identity))
        (let params (.params req))
        (match (.method req)
          ("tools/call"
            (match (Std.Wire.Value.get params "name")
              ((Std.Option.Some (Std.Wire.Value.String name))
                (match (Std.Map.get (.tools store) name)
                  (Std.Option.None Std.Option.None)
                  ((Std.Option.Some support)
                    (if (declared params)
                      (match (store.prepare req)
                        (Plan.Immediate Std.Option.None)
                        ((Plan.Ask round) (Std.Option.Some (InputServer.response req round)))
                        ((Plan.Schedule job) (Std.Option.Some (create store name job who req))))
                      (if (== support Support.Required) (Std.Option.Some (missing req)) Std.Option.None)))))
              (_ Std.Option.None)))
          (name (when (verb name))
            (Std.Option.Some (if (declared params) (control store who req) (missing req))))
          (_ Std.Option.None))))))
