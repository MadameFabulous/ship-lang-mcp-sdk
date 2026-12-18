(mount Std)

(add
  (module Changes
    (doc "A bounded notification hub shared by producers and listeners in one Ship scheduler.")
    (type Listener (meta (derive None))
      (record
        (.filter Subscriptions.Filter)
        (.owner Tasks.Owner (= Std.Option.None))
        (.pending (mut (at (global) (Std.Array Subscriptions.Event))) (= (Std.Array.empty)))
        (.closed (mut Bool) (= false))
        (.overflow (mut Bool) (= false))
        (.token (mut Int) (= 0))))

    (type Hub (meta (derive None))
      (record
        (.tools Bool)
        (.prompts Bool)
        (.resources Bool)
        (.accept (at (global) (Std.Option (fn (String) Bool))))
        (.listeners (mut (at (global) (Std.Map Int Listener))) (= (Std.Map.empty)))
        (.serial (mut Int) (= 0))))

    (fn hub
      (doc "Enable selected change sources. The URI predicate decides which resources may be watched.")
      ((?tools Bool (= false)) (?prompts Bool (= false)) (?resources Bool (= false))
        (?accept (at (global) (fn (String) Bool))))
      (returns (at (global) Hub)) (effects) (errors)
      (Hub .tools tools .prompts prompts .resources resources .accept accept))

    (fn agree ((hub Hub) (requested Subscriptions.Filter))
      (returns (at (global) Subscriptions.Filter)) (effects) (errors)
      (do
        (let uris (type (Std.Array.Buf String)) (Std.Array.Buf.new))
        (if (let (Std.Option.Some accept) (.accept hub))
          (for (uri (.uris requested))
            (if (accept uri) (Std.Array.Buf.push uris (Std.Clone.clone uri)))))
        (Subscriptions.Filter
          .tools (&& (.tools hub) (.tools requested))
          .resources (&& (.resources hub) (.resources requested))
          .prompts (&& (.prompts hub) (.prompts requested))
          .uris (Std.Array.Buf.take uris))))

    (type Registration (meta (escape Never) (derive None))
      (record (.hub (at (global) Hub)) (.key Int) (.listener (at (global) Listener))))

    (fn register ((hub (at (global) Hub)) (filter (at (global) Subscriptions.Filter))
        (?owner (at (global) Tasks.Owner) (= Std.Option.None)))
      (returns (at (local) Registration)) (effects) (errors)
      (do
        ; IDs are scoped to the request's transport. Two HTTP clients can use the same ID.
        (let key (+ (.serial hub) 1))
        (let listener (Listener .filter filter .owner owner))
        (set (.serial hub) key)
        (set (.listeners hub) (Std.Map.put (.listeners hub) ~key (~value listener)))
        (Registration .hub hub .key key .listener listener)))

    (module (behavior canonical (Std.Drop Registration))
      (fn drop ((self (at (local) Registration)) (_exit Std.Provided))
        (returns Unit) (effects) (errors)
        (do
          (let hub (.hub self))
          (set (.listeners hub) (Std.Map.remove (.listeners hub) (.key self)))
          (let token (.token (.listener self)))
          (if (!= token 0) (Std.Fiber.cancel_wake token)))))

    ; Ship allocates negative wake tokens. Only zero means this listener isn't waiting.
    (fn wake ((listener Listener)) (returns Unit) (effects) (errors)
      (if (!= (.token listener) 0) (Std.Fiber.notify_wake (.token listener))))

    (fn publish ((hub (at (global) Hub)) (event Subscriptions.Event) (?owner Tasks.Owner (= Std.Option.None)))
      (returns Unit) (effects) (errors)
      (for (entry (Std.Map.entries (.listeners hub)))
        (let target (.value entry))
        (if (&& (Std.Bool.not (.closed target))
              (&& (Std.Bool.not (matches event (Subscriptions.Event.Acknowledged _)))
                (&& (|| (Std.Bool.not (matches event (Subscriptions.Event.Task _))) (== owner (.owner target)))
                    (Subscriptions.allows (.filter target) event))))
          (do
            ; A slow reader must not block a publisher or grow a queue without limit.
            (if (>= (Std.Array.len (.pending target)) 64)
              (do (set (.overflow target) true) (set (.closed target) true))
              (set (.pending target) (Std.Array.push (.pending target) (Std.Clone.clone event))))
            (wake target)))))

    (fn close ((hub (at (global) Hub))) (returns Unit) (effects) (errors)
      (for (entry (Std.Map.entries (.listeners hub)))
        (set (.closed (.value entry)) true)
        (wake (.value entry))))

    (fn heartbeat ((hub (at (global) Hub))) (returns Unit) (effects) (errors)
      (for (entry (Std.Map.entries (.listeners hub))) (wake (.value entry))))

    (fn keep_alive
      (doc "Run once alongside the HTTP listener. A comment write detects disconnected idle clients.")
      ((hub (at (global) Hub)))
      (returns Unit) (effects Std.Time.Clock.Service Std.Reactor.Service) (errors)
      (while true
        (Std.Timer.sleep (Std.Time.Duration.millis 5000))
        (Std.Fiber.check_cancel)
        (heartbeat hub)))

    (fn drain ((listener (at (global) Listener)))
      (returns (at (global) (Std.Array Subscriptions.Event))) (effects) (errors)
      (do
        (if (&& (Std.Array.is_empty (.pending listener)) (Std.Bool.not (.closed listener)))
          (do
            (let token (Std.Fiber.alloc_wake))
            (set (.token listener) token)
            (let _ (Std.Fiber.await_tokens [token]))
            (set (.token listener) 0)
            (Std.Fiber.check_cancel)))
        (let events (.pending listener))
        (set (.pending listener) (Std.Array.empty))
        events))

    (fn serve (types (effects 'e) (errors 'x))
      ((hub (at (global) Hub)) (id Std.Wire.Value) (filter (at (global) Subscriptions.Filter))
        (~send (fn (Std.Wire.Value) Unit (effects 'e) (errors 'x)))
        (~idle (fn () Unit (effects 'e) (errors 'x)))
        (?owner (at (global) Tasks.Owner) (= Std.Option.None))
        (?initial (at (global) (Std.Array Subscriptions.Event)) (= (Std.Array.empty)))
        (?stdio Bool (= false)))
      (returns Unit) (effects 'e) (errors 'x)
      (do
        (let registration (register hub filter ~owner))
        (let listener (.listener registration))
        (send (Subscriptions.notification id (Subscriptions.Event.Acknowledged filter)))
        (for (event initial) (send (Subscriptions.notification id event)))
        (while (|| (Std.Bool.not (Std.Array.is_empty (.pending listener)))
                   (&& (Std.Bool.not (.closed listener)) (Std.Fiber.has_scheduler)))
          (let events (drain listener))
          (if (Std.Array.is_empty events)
            (if (Std.Bool.not (.closed listener)) (idle))
            (for (event events)
              (Std.Fiber.check_cancel)
              (send (Subscriptions.notification id event)))))
        (Std.Fiber.check_cancel)
        (if (.overflow listener)
          (if stdio
            (send (Subscriptions.build_notification "notifications/cancelled" (Std.Map
              (=> "_meta" (Subscriptions.meta_with_id id))
              (=> "requestId" (Std.Clone.clone id))
              (=> "reason" (Std.Wire.Value.String "Subscription queue full. Refresh and subscribe again"))))))
          (send (Subscriptions.finish id)))))))
