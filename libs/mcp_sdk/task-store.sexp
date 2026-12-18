(mount Std)

(add
  (module TaskStore
    (doc "Versioned snapshots for one endpoint. with_directory holds the writer lock for the service lifetime.")
    (type Resume (fn (String Std.Wire.Value) (at (global) (Std.Option Tasks.Job))))
    (type Service (Tasks.Service (effects Std.Files.Write.Service)))

    ; Only explicit application state crosses a restart. Never serialize a closure or the original HTTP request.
    (type SavedWork
      (record (.tool String) (.delay_ms Int) (.state Std.Wire.Value) (.inputs Inputs.Fields) (.answers Inputs.Fields)))
    (type Saved
      (record
        (.version Int) (.id String (meta (Std.Wire.name "taskId")))
        (.owner (Std.Array String)) (.created String) (.changed String) (.status String)
        (.work (Std.Option SavedWork) (meta (Std.Wire.none Omit)))
        (.result (Std.Option Std.Wire.Value) (meta (Std.Wire.none Omit)))))

    (fn encode ((entry (at (global) Tasks.Entry))) (returns (at (global) Std.Wire.Value))
      (effects) (errors (:mcp.storage String))
      (do
        (let owner (match (.owner entry)
          (Std.Option.None (Std.Array.empty))
          ((Std.Option.Some (tuple issuer subject)) [issuer subject])))
        (let pending (match (.work entry)
          (Std.Option.None Std.Option.None)
          ((Std.Option.Some work)
            (do
              (let job (.job work))
              (Std.Option.Some (SavedWork .tool (.tool work) .delay_ms (.delay_ms job) .state (.state job)
                .inputs (Inputs.request_fields (.inputs job)) .answers (.answers work)))))))
        (match (Std.Wire.to_value (Saved .version 1 .id (.id entry) .owner owner
            .created (.created entry) .changed (.changed entry) .status (.status entry)
            .work pending .result (.result entry)))
          ((error _) (error (:mcp.storage "Cannot encode task snapshot")))
          (value value))))

    (fn restore_work ((saved (at (global) SavedWork)) (tools (Std.Map String Tasks.Support)) (restore Resume))
      (returns (at (global) Tasks.Work)) (effects) (errors (:mcp.storage String) (:mcp.params String))
      (do
        (if (|| (Std.Bool.not (Std.Map.contains tools (.tool saved)))
                (|| (< (.delay_ms saved) 0) (> (.delay_ms saved) Tasks.ttl_ms)))
          (error (:mcp.storage "Unsupported task or invalid delay")))
        (let inputs (Inputs.Round .requests (Inputs.requests_from_fields (.inputs saved))))
        (if (Std.Bool.not (Std.Map.is_empty (.inputs saved))) (Inputs.check_round inputs))
        (for (field (Std.Map.entries (.answers saved)))
          (match (Std.Map.get (.requests inputs) (.key field))
            (Std.Option.None (error (:mcp.storage "Unexpected saved task answer")))
            ((Std.Option.Some request) (Inputs.check_answer request (.value field)))))
        (let job (match (restore (.tool saved) (.state saved))
          (Std.Option.None (error (:mcp.storage "Cannot restore saved task state")))
          ((Std.Option.Some found) found)))
        (Tasks.Work .tool (.tool saved) .answers (.answers saved)
          .job (with job .inputs inputs .delay_ms (.delay_ms saved) .state (.state saved)))))

    (fn instant ((stamp String)) (returns (at (global) Std.Time.Instant)) (effects) (errors (:mcp.storage String))
      (match (Std.Time.Instant.parse_rfc3339 stamp)
        ((error _) (error (:mcp.storage "Invalid saved task time")))
        (time time)))

    (fn decode ((raw (at (global) Std.Wire.Value)) (tools (Std.Map String Tasks.Support)) (restore Resume)
        (wall Std.Time.Instant) (now Int))
      (returns (at (global) Tasks.Entry)) (effects) (errors (:mcp.storage String))
      (do
        (let saved (match (Std.Wire.from_value raw .a Saved)
          ((error _) (error (:mcp.storage "Invalid saved task")))
          (value value)))
        (if (|| (!= (.version saved) 1) (Std.String.is_empty (.id saved)))
          (error (:mcp.storage "Unsupported task version or missing task identifier")))
        (let owner (match (Std.Array.len (.owner saved))
          (0 Std.Option.None)
          (2
            (do
              (let issuer (Std.Array.at (.owner saved) 0))
              (let subject (Std.Array.at (.owner saved) 1))
              (if (|| (Std.String.is_empty issuer) (Std.String.is_empty subject))
                (error (:mcp.storage "Invalid task owner")))
              (Std.Option.Some (tuple issuer subject))))
          (_ (error (:mcp.storage "Invalid task owner")))))
        (let _ (instant (.created saved)))
        ; Monotonic timestamps are process-local. Count downtime once, saturating at the longest deadline.
        (let elapsed (Std.Time.Instant.duration_between (instant (.changed saved)) wall))
        (let age (match (Std.Time.Duration.to_millis elapsed)
          ((Std.Option.Some ms) (if (< ms 0) 0 (if (> ms Tasks.ttl_ms) Tasks.ttl_ms ms)))
          (_ (error (:mcp.storage "Invalid saved task age")))))
        (let work (match (tuple (.status saved) (.work saved) (.result saved))
          ((tuple (or "working" "input_required") (Std.Option.Some pending) Std.Option.None)
            (match (restore_work pending tools restore)
              ((error (:mcp.params _)) (error (:mcp.storage "Invalid saved task inputs")))
              (item
                (if (== (Tasks.active_status item) (.status saved))
                  (Std.Option.Some item)
                  (error (:mcp.storage "Inconsistent saved task status"))))))
          ((tuple "completed" Std.Option.None (Std.Option.Some result))
            (match (Std.Wire.from_value result .a Tasks.ToolResult)
              (value (when (== (.kind value) "complete")) Std.Option.None)
              ((error _) (error (:mcp.storage "Invalid saved task result")))
              (_ (error (:mcp.storage "Unexpected saved task result type")))))
          ((tuple (or "failed" "cancelled") Std.Option.None Std.Option.None) Std.Option.None)
          (_ (error (:mcp.storage "Invalid saved task status or payload")))))
        (let entry (Tasks.Entry .id (.id saved) .owner owner .created (.created saved) .changed (.changed saved)
          .since (- now (* age 1000000)) .status (.status saved) .work work .result (.result saved)))
        (if (!= raw (encode entry)) (error (:mcp.storage "Noncanonical task snapshot")))
        entry))

    (fn with_directory
      (doc "Open a private store, recover pending work and run the endpoint while holding its exclusive lock.")
      (types (effects 'e) (errors 'x))
      ((dir (at (global) String)) (tools (at (global) (Std.Map String Tasks.Support)))
        (prepare (at (global) Tasks.Prepare)) (restore (at (global) Resume))
        (~serve (fn ((at (global) Service)) Unit (effects 'e) (errors 'x))))
      (returns Unit)
      (effects Std.Files.Read.Service Std.Files.Write.Service Std.Time.Clock.Service Std.Crypto.Random.Service 'e)
      (errors (:mcp.storage String) 'x)
      (do
        (let guard (TaskFiles.lock dir))
        (match (serve (load dir tools prepare restore))
          ((error err) (do (Std.Files.Lock.release guard) (error err)))
          (_ (Std.Files.Lock.release guard)))))

    (fn load
      (doc "Recover a directory for which the caller already holds TaskFiles.lock.")
      ((dir (at (global) String)) (tools (at (global) (Std.Map String Tasks.Support)))
        (prepare (at (global) Tasks.Prepare)) (restore (at (global) Resume)))
      (returns (at (global) Service))
      (effects Std.Files.Read.Service Std.Files.Write.Service Std.Time.Clock.Service Std.Crypto.Random.Service)
      (errors (:mcp.storage String))
      (do
        (let store (Tasks.service tools prepare
          (~commit (fn ((id String) (entry (at (global) (Std.Option Tasks.Entry))))
            (match entry
              (Std.Option.None (TaskFiles.remove dir id))
              ((Std.Option.Some item)
                (do
                  (if (let (Std.Option.Some work) (.work item))
                    (if (Std.Option.is_none (restore (.tool work) (.state (.job work))))
                      (error (:mcp.storage "Job has no recovery handler"))))
                  (TaskFiles.save dir id (encode item)))))))))
        (let snapshots (TaskFiles.load dir))
        (let wall (Std.Time.Clock.now))
        (let now (Std.Time.Clock.Service.monotonic_nanos))
        (for (item (Std.Map.entries snapshots))
          (let entry (decode (.value item) tools restore wall now))
          (set (.entries store) (Std.Map.put (.entries store) (~key (.key item)) (~value entry))))
        ; Validate every sibling before expiring results or finishing overdue jobs.
        (Tasks.tick store now)
        store))))
