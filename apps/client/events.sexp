(mount Std)
(mount McpSdk)

(add
  (module Reporting
    (type Observer (McpSdk.ClientEvents.Observer (effects Answers.Effects)))

    (fn observer ((level (Std.Option McpSdk.Logging.Level)) (progress Bool))
      (returns (at (global) (Std.Option Observer))) (effects) (errors)
      (if (&& (Std.Option.is_none level) (Std.Bool.not progress)) Std.Option.None
        (do
          (let minimum (Std.Clone.clone level))
          (Std.Option.Some (McpSdk.ClientEvents.Observer
            .select (fn ((request McpSdk.Protocol.Request))
              (returns (at (global) McpSdk.Events.Options))
              (McpSdk.Events.Options .level minimum
                .token (if progress (Std.Option.Some (Std.Clone.clone (.id request))) Std.Option.None)))
            .receive (fn ((_event McpSdk.Events.Event) (raw Std.Wire.Value))
              (returns Unit) (effects Answers.Effects)
              (match (Std.Json.encode raw)
                ((error _) (Std.Console.Service.eprint "Cannot display notification"))
                (text
                  (do
                    (Std.Console.Service.flush)
                    (Std.Console.Service.eprint text)
                    (Std.Console.Service.eflush))))))))))))
