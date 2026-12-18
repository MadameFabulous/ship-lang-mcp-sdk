(mount Std)
(open Std.Workspace)

(add
  (fn workspace () (returns Unit) (effects Graph)
    (do
      (let schema
        (library (PackageName "JsonSchema")
          (~source (LibrarySource.HandWritten (RelDir ".build/ship/libs/json_schema")))))
      (let mcp
        (library (PackageName "Mcp")
          (~source (LibrarySource.HandWritten (RelDir ".build/ship/libs/mcp")))
          (~mounts [schema])))
      (let sdk
        (library (PackageName "McpSdk")
          (~source (LibrarySource.HandWritten (RelDir "libs/mcp_sdk")))
          (~mounts [schema mcp])))
      (let _greeter
        (app (PackageName "greeter")
          (~source (PackageSource.HandWritten (RelDir "apps/greeter")))
          (~mounts [schema mcp sdk])))
      (let _client
        (app (PackageName "client")
          (~source (PackageSource.HandWritten (RelDir "apps/client")))
          (~mounts [sdk])))
      (let _signing
        (library (PackageName "SigningTests")
          (~source (LibrarySource.HandWritten (RelDir "tests/signing")))
          (~mounts [sdk])))
      (let _timers
        (library (PackageName "TimerTests")
          (~source (LibrarySource.HandWritten (RelDir "tests/timers")))
          (~mounts [schema mcp sdk])))
      (let _transport_server
        (app (PackageName "transport_server")
          (~source (PackageSource.HandWritten (RelDir "tests/transport/server")))
          (~mounts [schema mcp sdk])))
      (let _delay
        (app (PackageName "delay")
          (~source (PackageSource.HandWritten (RelDir "tests/delay")))
          (~mounts [schema mcp sdk])))
      (protect (~branch Branch.Any) (~policy BranchPolicy.scratch))
      (protect (~branch (Branch.Exact BranchName.live)) (~policy BranchPolicy.permissive))
      ())))
