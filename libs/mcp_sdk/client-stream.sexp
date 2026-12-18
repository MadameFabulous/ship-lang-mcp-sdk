(mount Std)

(add
  (module ClientStream
    (doc "One filter negotiation and its subsequent events, independent of stream framing.")
    (type State (meta (derive None))
      (record
        (.requested (at (global) Subscriptions.Filter))
        (.cancelled (mut Bool) (= false))
        (.events (mut Int) (= 0))
        (.agreed (mut (at (global) (Std.Option Subscriptions.Filter))) (= Std.Option.None))))

    (type Stale
      (variant
        None
        Notification
        (Terminal Std.Wire.Value)))

    (effect Deliver ((event (at (global) Subscriptions.Event)) (raw (at (global) Std.Wire.Value))) (returns Bool))

    (fn accept ((state (at (global) State)) (event (at (global) Subscriptions.Event)))
      (returns Unit) (effects) (errors (:mcp.protocol String))
      (do
        (match (tuple (.agreed state) event)
          ((tuple Std.Option.None (Subscriptions.Event.Acknowledged filter))
            (if (Subscriptions.allows (.requested state) event)
              (set (.agreed state) (Std.Option.Some filter))
              (error (:mcp.protocol "Server acknowledged an unrequested subscription"))))
          ((tuple Std.Option.None _) (error (:mcp.protocol "Expected subscription acknowledgment first")))
          ((tuple _ (Subscriptions.Event.Acknowledged _)) (error (:mcp.protocol "Duplicate subscription acknowledgment")))
          ((tuple (Std.Option.Some filter) _)
            (if (Std.Bool.not (Subscriptions.allows filter event))
              (error (:mcp.protocol "Event outside the acknowledged subscription filter")))))
        (set (.events state) (+ (.events state) 1))))

    (fn has_id ((ids (Std.Array Std.Wire.Value)) (target Std.Wire.Value))
      (returns Bool) (effects) (errors)
      (Std.Array.any ids (~f (fn ((id Std.Wire.Value)) (== id target)))))

    (fn subscription_meta_id ((params (Std.Map String Std.Wire.Value)))
      (returns (at (global) (Std.Option Std.Wire.Value))) (effects) (errors)
      (match (Std.Map.get params "_meta")
        ((Std.Option.Some (Std.Wire.Value.Object meta))
          (match (Std.Map.get meta Subscriptions.subscription_id_key)
            ((Std.Option.Some sub_id) (Std.Option.Some (Std.Clone.clone sub_id)))
            (Std.Option.None Std.Option.None)))
        (_ Std.Option.None)))

    (fn cancelled_id ((fields (at (global) (Std.Map String Std.Wire.Value))))
      (returns (at (global) (Std.Option Std.Wire.Value))) (effects) (errors (:mcp.protocol String))
      (if (== (Std.Map.get fields "method") (Std.Option.Some (Std.Wire.Value.String "notifications/cancelled")))
        (match (Std.Map.get fields "params")
          ((Std.Option.Some (Std.Wire.Value.Object params))
            (match (Std.Map.get params "requestId")
              ((Std.Option.Some req_id)
                (if (Std.Bool.not (Protocol.valid_id req_id))
                  (error (:mcp.protocol "Invalid cancellation requestId: expected string or integer"))
                  (do
                    (match (Std.Map.get params "reason")
                      (Std.Option.None ())
                      ((Std.Option.Some (Std.Wire.Value.String _)) ())
                      (_ (error (:mcp.protocol "Expected string reason in cancellation notification"))))
                    (match (Std.Map.get params "_meta")
                      (Std.Option.None ())
                      ((Std.Option.Some (Std.Wire.Value.Object meta))
                        (if (let (Std.Option.Some sub_id) (Std.Map.get meta Subscriptions.subscription_id_key))
                          (if (|| (Std.Bool.not (Protocol.valid_id sub_id)) (!= sub_id req_id))
                            (error (:mcp.protocol "Mismatched subscriptionId in cancellation notification")))))
                      (_ (error (:mcp.protocol "Expected params._meta object"))))
                    (Std.Option.Some (Std.Clone.clone req_id)))))
              (Std.Option.None (error (:mcp.protocol "Missing requestId in cancellation notification")))))
          (_ (error (:mcp.protocol "Expected object params in cancellation notification"))))
        Std.Option.None))

    (fn classify_stale
      (doc "Recognize a late notification, cancellation, or final reply for a previously cancelled stdio subscription.")
      ((fields (at (global) (Std.Map String Std.Wire.Value))) (current_id Std.Wire.Value)
        (cancelled (Std.Array Std.Wire.Value)))
      (returns (at (global) Stale)) (effects) (errors (:mcp.protocol String))
      (if (Std.Array.is_empty cancelled)
        Stale.None
        (if (Std.Map.contains fields "method")
          (if (|| (Std.Map.contains fields "id")
                  (|| (Std.Map.contains fields "result") (Std.Map.contains fields "error")))
            Stale.None
            (if (!= (Std.Map.get fields "jsonrpc") (Std.Option.Some (Std.Wire.Value.String Std.JsonRpc.version)))
              Stale.None
              (if (== (Std.Map.get fields "method") (Std.Option.Some (Std.Wire.Value.String "notifications/cancelled")))
                (match (Std.Map.get fields "params")
                  ((Std.Option.Some (Std.Wire.Value.Object params))
                    (match (Std.Map.get params "requestId")
                      ((Std.Option.Some req_id)
                        (if (&& (!= req_id current_id) (has_id cancelled req_id))
                          (match (cancelled_id fields)
                            ((Std.Option.Some validated) (Stale.Terminal validated))
                            (Std.Option.None Stale.None))
                          Stale.None))
                      (Std.Option.None Stale.None)))
                  (_ Stale.None))
                (match (Std.Map.get fields "params")
                  ((Std.Option.Some (Std.Wire.Value.Object params))
                    (match (subscription_meta_id params)
                      ((Std.Option.Some sub_id)
                        (if (&& (!= sub_id current_id) (has_id cancelled sub_id))
                          (do
                            (let _ (Subscriptions.decode (Std.Wire.Value.Object fields) sub_id))
                            Stale.Notification)
                          Stale.None))
                      (Std.Option.None Stale.None)))
                  (_ Stale.None)))))
          (match (Std.Map.get fields "id")
            ((Std.Option.Some resp_id)
              (if (&& (!= resp_id current_id) (has_id cancelled resp_id))
                (do
                  (match (Response.envelope fields resp_id)
                    ((Response.Incoming.Success result)
                      (do
                        (ClientResult.complete result)
                        (match result
                          ((Std.Wire.Value.Object obj)
                            (match (Std.Map.get obj "_meta")
                              (Std.Option.None ())
                              ((Std.Option.Some (Std.Wire.Value.Object meta))
                                (if (let (Std.Option.Some sub_id) (Std.Map.get meta Subscriptions.subscription_id_key))
                                  (if (|| (Std.Bool.not (Protocol.valid_id sub_id)) (!= sub_id resp_id))
                                    (error (:mcp.protocol "Mismatched subscriptionId in late subscription result")))))
                              (_ (error (:mcp.protocol "Expected result._meta object")))))
                          (_ (error (:mcp.protocol "Expected a subscription result"))))))
                    ((Response.Incoming.Failure _) ())
                    (Response.Incoming.Notification (error (:mcp.protocol "Expected a response"))))
                  (Stale.Terminal (Std.Clone.clone resp_id)))
                Stale.None))
            (Std.Option.None Stale.None)))))

    (fn decode_fields
      (doc "None continues the read loop. A terminal Notification ends the subscription without a result.")
      ((state (at (global) State)) (fields (at (global) (Std.Map String Std.Wire.Value)))
        (id Std.Wire.Value) (?stdio Bool (= false)))
      (returns (at (global) (Std.Option Response.Incoming))) (effects Deliver) (errors (:mcp.protocol String))
      (match (Response.envelope fields id)
        (Response.Incoming.Notification
          (when (&& stdio (== (Std.Map.get fields "method") (Std.Option.Some (Std.Wire.Value.String "notifications/cancelled")))))
          (match (cancelled_id fields)
            ((Std.Option.Some req_id) (when (== req_id id))
              (do (set (.cancelled state) true) (Std.Option.Some Response.Incoming.Notification)))
            (_ Std.Option.None)))
        (Response.Incoming.Notification
          (do
            (let raw (Std.Wire.Value.Object fields))
            (let event (Subscriptions.decode raw id))
            (accept state event)
            (if (Deliver event raw) Std.Option.None (Std.Option.Some Response.Incoming.Notification))))
        ((Response.Incoming.Success result)
          (do
            (if (Std.Option.is_none (.agreed state))
              (error (:mcp.protocol "Subscription ended without acknowledgment")))
            (ClientResult.complete result)
            (match result
              ((Std.Wire.Value.Object obj) (Subscriptions.check_subscription_id obj id))
              (_ (error (:mcp.protocol "Expected a subscription result"))))
            (Std.Option.Some (Response.Incoming.Success result))))
        (failure (Std.Option.Some failure))))

    (fn decode
      (doc "None continues the read loop. A terminal Notification ends the subscription without a result.")
      ((state (at (global) State)) (body Std.Bytes) (id Std.Wire.Value) (?stdio Bool (= false)))
      (returns (at (global) (Std.Option Response.Incoming))) (effects Deliver) (errors (:mcp.protocol String))
      (decode_fields state (Response.fields body) id ~stdio))))
