module

import LeanIn
import LeanIn.Async
import LeanIn.Net.Tcp

/-!
# `lake exe perfWorkloads` — dependent-shaped workloads on the BENCH-RECORD protocol

One invocation runs exactly one dependent service workload shape in mode `cps` and prints one
`bench|...` record line on the `BENCH-RECORD` (`protocol=1`) protocol documented in
`bench/PROTOCOL.md`. Setup lies outside the measured span; `wallNs` covers the exchange/cycle span
only (for `pinned-serve`, through client close and the route task's drain return) and `nsPerOp` is
its floor division by `--iterations`. The driver `bench/workloads.sh` repeats
invocations, pins CPUs, builds on demand and validates the emitted records.

Shapes (canonical order):

* `pinned-serve` — a pinned-group serve loop through public
  `Runtime.serveGroupCarriersWithReport` (finite accept count, handoff fallback, loopback ephemeral
  port, `Policy.settle` drain) with a fixed 8-byte request/reply echo handler over
  `Runtime.PinnedConn.recv`/`send`, `C` concurrent public TCP clients, and `R` refused connect probes
  after the route has returned and closed its listeners. Optional fields, in order after `loadAfter`:
  `serveWorkers`, `serveConnections`, `serveRefused`, `accepted` (drain report accepted count),
  `served` (completed handler bodies), `refused` (post-close connect probes that failed),
  `settled` (drain report settled count), `cancelRequested`, `cancelFailures`, `drainKind` (`closed`).
* `mailbox-loop` — public `Runtime.ParkedLane.Home.new`/`offer`/`close`, `ParkedLane.attach`,
  `ParkedLane.Ticket.await`, `ParkedLane.Step.continue` and `ParkedLane.Lane.awaitExit` in a runtime
  step context. The `N` exchanges are offered in batches of at most `mailboxCapacity` items, each
  batch's tickets awaited before the next batch. Optional field after `loadAfter`: `mailboxCapacity`.
* `tcp-framed` — public `LeanIn.Net.Tcp.listener` (bind, sockName, accept, close) over
  `Runtime.Listener`/`Conn` and public `LeanIn.Net.Tcp` client `connect`/`send`/`recv`/`close`,
  exchanging 4-byte big-endian length-prefixed frames carrying `frameBytes` payload bytes over `C`
  connections. Optional fields after `loadAfter`: `connections`, `frameBytes`.

Exit codes: `0` record printed; `1` scenario runtime or verification failure; `2` bad argument,
invalid knob, unsupported mode, unreadable required host metadata, or setup failure. No record is
printed on exit 1 or 2; diagnostics go to stderr.
-/

open LeanIn

namespace LeanIn.Exe.PerfWorkloads

private def setupPrefix : String := "setup: "

private def setupError {α : Type} (msg : String) : IO α :=
  throw (IO.userError (setupPrefix ++ msg))

/-! ## Shared helpers -/

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def sanitize (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if c == '|' then '/' else if c == '\n' || c == '\r' then ' ' else c)

private def trimText (s : String) : String := s.trimAscii.toString

/-! ## Host metadata -/

private def readRequired (path : String) : IO String := do
  try
    IO.FS.readFile path
  catch err =>
    setupError s!"cannot read {path}: {err}"

/-- Parse `/proc/self/stat` utime/stime (fields 14 and 15) after the parenthesised comm field. -/
private def parseSelfStat (line : String) : Option (Nat × Nat) :=
  match (line.splitOn ")").getLast? with
  | none => none
  | some tail =>
    let toks := (tail.splitOn " ").filter (fun t => t.length > 0)
    match toks.drop 11 with
    | u :: s :: _ =>
      match String.toNat? u, String.toNat? s with
      | some un, some sn => some (un, sn)
      | _, _ => none
    | _ => none

private def readSelfTicks : IO (Nat × Nat) := do
  let line ← readRequired "/proc/self/stat"
  match parseSelfStat line with
  | some ticks => pure ticks
  | none => setupError "cannot parse utime/stime (fields 14/15) from /proc/self/stat"

private def readLoadAvg : IO String := do
  let text ← readRequired "/proc/loadavg"
  let toks := (text.splitOn " ").filter (fun t => t.length > 0)
  match toks with
  | a :: b :: c :: _ => pure s!"{sanitize a}/{sanitize b}/{sanitize c}"
  | _ => setupError "cannot parse one/five/fifteen-minute load from /proc/loadavg"

private def parseCpuList (text : String) : Option Nat :=
  let parts := (trimText text).splitOn ","
  let rec go (ps : List String) (acc : Nat) : Option Nat :=
    match ps with
    | [] => some acc
    | p :: rest =>
      let p := trimText p
      if p.isEmpty then none
      else
        match p.splitOn "-" with
        | [one] =>
          match String.toNat? one with
          | some _ => go rest (acc + 1)
          | none => none
        | [lo, hi] =>
          match String.toNat? lo, String.toNat? hi with
          | some a, some b =>
            if a <= b then go rest (acc + (b - a + 1)) else none
          | _, _ => none
        | _ => none
  if parts.isEmpty then none else go parts 0

private def readCores (cpuinfo : String) : IO Nat := do
  let online? ← try
      let s ← IO.FS.readFile "/sys/devices/system/cpu/online"
      pure (parseCpuList s)
    catch _ => pure none
  let n := match online? with
    | some n => n
    | none =>
      (cpuinfo.splitOn "\n").foldl (fun acc line =>
        if (trimText line).startsWith "processor" then acc + 1 else acc) 0
  if n == 0 then setupError "cannot determine the online logical CPU count"
  else pure n

private def readCpuPlatform (cpuinfo : String) : IO String := do
  let lines := cpuinfo.splitOn "\n"
  let rec find : List String → Option String
    | [] => none
    | line :: rest =>
      let t := trimText line
      if t.startsWith "model name" then
        match t.splitOn ":" with
        | _ :: tail =>
          let v := trimText (String.intercalate ":" tail)
          if v.isEmpty then none else some v
        | [] => none
      else find rest
  match find lines with
  | some v => pure (sanitize v)
  | none => pure "unknown"

private def readKernel : IO String := do
  let fromProc? ← try
      let s ← readRequired "/proc/sys/kernel/osrelease"
      let t := trimText s
      if t.isEmpty then pure none else pure (some t)
    catch _ => pure none
  match fromProc? with
  | some v => pure (sanitize v)
  | none =>
    let out ← try
        IO.Process.output { cmd := "uname", args := #["-r"] }
      catch _ => setupError "cannot read kernel release from /proc/sys/kernel/osrelease or uname -r"
    if out.exitCode == 0 then
      let t := trimText out.stdout
      if t.isEmpty then setupError "uname -r returned an empty kernel release"
      else pure (sanitize t)
    else setupError s!"uname -r exited {out.exitCode}"

private def readPinning : IO String := do
  let text ← readRequired "/proc/self/status"
  let rec find : List String → Option String
    | [] => none
    | line :: rest =>
      if line.startsWith "Cpus_allowed_list:" then
        match line.splitOn ":" with
        | _ :: tail =>
          let v := trimText (String.intercalate ":" tail)
          if v.isEmpty then none else some v
        | [] => none
      else find rest
  match find (text.splitOn "\n") with
  | some v => pure (sanitize v)
  | none => setupError "cannot read Cpus_allowed_list from /proc/self/status"

private def detectCommit (commitOpt : Option String) : IO String := do
  match commitOpt with
  | some c => pure (sanitize (trimText c))
  | none =>
    let out ← try
        IO.Process.output { cmd := "git", args := #["rev-parse", "HEAD"] }
      catch _ => pure { exitCode := 1, stdout := "", stderr := "" }
    if out.exitCode == 0 then
      let t := trimText out.stdout
      if t.isEmpty then pure "unknown" else pure (sanitize t)
    else pure "unknown"

/-! ## Scenario table, CLI and record printing -/

private def scenarioTable : List (String × List String × String) := [
  ("pinned-serve", ["cps"],
   "N request-reply exchanges over a pinned-group serve loop draining under Policy.settle"),
  ("mailbox-loop", ["cps"],
   "N ParkedLane.Home offer and Ticket cycles on an attached lane with a capacity knob"),
  ("tcp-framed", ["cps"],
   "N length-prefixed framed echo exchanges over public TCP listener and client")
]

private def modesText (ms : List String) : String := String.intercalate "," ms

private def listLines : List String :=
  scenarioTable.map fun (name, modes, desc) =>
    s!"scenario|{name}|modes={modesText modes}|description={desc}"

private def scenarioModes (name : String) : Option (List String) :=
  (scenarioTable.find? (fun e => e.1 == name)).map (fun e => e.2.1)

private def checkPair (scenario mode : String) : Except String Unit :=
  match scenarioModes scenario with
  | none => .error s!"unknown scenario '{scenario}'"
  | some modes =>
    if mode != "cps" then
      .error s!"mode '{mode}' is not supported (expected cps)"
    else if modes.contains mode then
      .ok ()
    else
      .error s!"scenario '{scenario}' does not support mode '{mode}' (supported: {modesText modes})"

private def helpText : String :=
  "Usage: perfWorkloads --scenario <pinned-serve|mailbox-loop|tcp-framed> --mode cps [options]\n" ++
  "       perfWorkloads --list-scenarios\n" ++
  "       perfWorkloads --help\n" ++
  "\n" ++
  "Runs one dependent workload shape once and prints one bench|... BENCH-RECORD (protocol=1) line.\n" ++
  "Only mode cps is supported for every shape.\n" ++
  "\n" ++
  "Options:\n" ++
  "  --scenario <name>        pinned-serve, mailbox-loop or tcp-framed\n" ++
  "  --mode cps               mode label (only cps)\n" ++
  "  --iterations <N>         total exchanges/cycles N (default 1000; positive)\n" ++
  "  --repeat <R>             1-based repeat label (default 1; positive)\n" ++
  "  --commit <sha>           commit override (default git rev-parse HEAD, else unknown)\n" ++
  "  --serve-workers <P>      pinned-serve carrier/executor workers, 1..256 (default 2)\n" ++
  "  --serve-connections <C>  pinned-serve client connections (default 2; N >= C)\n" ++
  "  --serve-refused <R>      pinned-serve post-close refused connect probes (default 1; >= 0)\n" ++
  "  --mailbox-capacity <K>   mailbox-loop ParkedLane.Home capacity/batch depth (default 1; >= 1)\n" ++
  "  --tcp-connections <C>    tcp-framed connections (default 1; N >= C)\n" ++
  "  --tcp-frame-bytes <B>    tcp-framed frame payload bytes, 1..4294967295 (default 64)\n" ++
  "  --list-scenarios         print one scenario line per shape in canonical order\n" ++
  "  --help                   print this help\n" ++
  "\n" ++
  "Optional record fields follow the required fields (after loadAfter) in this documented order:\n" ++
  "  pinned-serve: serveWorkers, serveConnections, serveRefused, accepted, served, refused,\n" ++
  "                settled, cancelRequested, cancelFailures, drainKind\n" ++
  "    serveWorkers/serveConnections/serveRefused are the selected scaling inputs; accepted is the\n" ++
  "    group drain report's accepted count, served is the completed handler body count, refused is\n" ++
  "    the failed post-close connect probe count, settled/cancelRequested/cancelFailures and\n" ++
  "    drainKind are the Policy.settle drain report (drainKind=closed).\n" ++
  "  mailbox-loop: mailboxCapacity (the selected ParkedLane.Home capacity; offers are batched up\n" ++
  "                to this many in flight, awaiting each batch's tickets before the next)\n" ++
  "  tcp-framed: connections, frameBytes (the selected connection and frame payload byte counts)\n" ++
  "  All optional values are decimal numbers except drainKind=closed.\n" ++
  "\n" ++
  "Exit codes: 0 record printed; 1 scenario runtime or verification failure; 2 bad argument,\n" ++
  "invalid knob, unsupported mode, unreadable host metadata, or setup failure. No record is\n" ++
  "printed on exit 1 or 2.\n"

private structure Options where
  scenario         : Option String := none
  mode             : Option String := none
  iterations       : Nat := 1000
  repeatCount      : Nat := 1
  commit           : Option String := none
  serveWorkers     : Nat := 2
  serveConnections : Nat := 2
  serveRefused     : Nat := 1
  mailboxCapacity  : Nat := 1
  tcpConnections   : Nat := 1
  tcpFrameBytes    : Nat := 64
  listScenarios    : Bool := false
  help             : Bool := false

private def parsePositive (flag value : String) : Except String Nat := do
  match String.toNat? value with
  | some n =>
    if n == 0 then .error s!"{flag} must be a positive integer, got {value}"
    else .ok n
  | none => .error s!"{flag} must be a positive integer, got {value}"

private def parseNonnegative (flag value : String) : Except String Nat := do
  match String.toNat? value with
  | some n => .ok n
  | none => .error s!"{flag} must be a nonnegative integer, got {value}"

private def parseBoundedPositive (flag value : String) (max : Nat) : Except String Nat := do
  let n ← parsePositive flag value
  if n > max then .error s!"{flag} must be between 1 and {max}, got {value}"
  else .ok n

private partial def parseArgs (o : Options) : List String → Except String Options
  | [] => .ok o
  | ["--scenario"] => .error "--scenario needs a value"
  | ["--mode"] => .error "--mode needs a value"
  | ["--iterations"] => .error "--iterations needs a value"
  | ["--repeat"] => .error "--repeat needs a value"
  | ["--commit"] => .error "--commit needs a value"
  | ["--serve-workers"] => .error "--serve-workers needs a value"
  | ["--serve-connections"] => .error "--serve-connections needs a value"
  | ["--serve-refused"] => .error "--serve-refused needs a value"
  | ["--mailbox-capacity"] => .error "--mailbox-capacity needs a value"
  | ["--tcp-connections"] => .error "--tcp-connections needs a value"
  | ["--tcp-frame-bytes"] => .error "--tcp-frame-bytes needs a value"
  | "--scenario" :: v :: rest => parseArgs { o with scenario := some v } rest
  | "--mode" :: v :: rest => parseArgs { o with mode := some v } rest
  | "--iterations" :: v :: rest =>
    match parsePositive "--iterations" v with
    | .ok n => parseArgs { o with iterations := n } rest
    | .error msg => .error msg
  | "--repeat" :: v :: rest =>
    match parsePositive "--repeat" v with
    | .ok n => parseArgs { o with repeatCount := n } rest
    | .error msg => .error msg
  | "--commit" :: v :: rest =>
    if (trimText v).isEmpty then .error "--commit needs a nonempty value"
    else parseArgs { o with commit := some v } rest
  | "--serve-workers" :: v :: rest =>
    match parseBoundedPositive "--serve-workers" v 256 with
    | .ok n => parseArgs { o with serveWorkers := n } rest
    | .error msg => .error msg
  | "--serve-connections" :: v :: rest =>
    match parsePositive "--serve-connections" v with
    | .ok n => parseArgs { o with serveConnections := n } rest
    | .error msg => .error msg
  | "--serve-refused" :: v :: rest =>
    match parseNonnegative "--serve-refused" v with
    | .ok n => parseArgs { o with serveRefused := n } rest
    | .error msg => .error msg
  | "--mailbox-capacity" :: v :: rest =>
    match parsePositive "--mailbox-capacity" v with
    | .ok n => parseArgs { o with mailboxCapacity := n } rest
    | .error msg => .error msg
  | "--tcp-connections" :: v :: rest =>
    match parsePositive "--tcp-connections" v with
    | .ok n => parseArgs { o with tcpConnections := n } rest
    | .error msg => .error msg
  | "--tcp-frame-bytes" :: v :: rest =>
    match parseBoundedPositive "--tcp-frame-bytes" v 4294967295 with
    | .ok n => parseArgs { o with tcpFrameBytes := n } rest
    | .error msg => .error msg
  | "--list-scenarios" :: rest => parseArgs { o with listScenarios := true } rest
  | "--help" :: rest => parseArgs { o with help := true } rest
  | arg :: _ => .error s!"unknown or incomplete argument '{arg}'"

private def validateKnobs (scenario : String) (opts : Options) : Except String Unit :=
  match scenario with
  | "pinned-serve" =>
    if opts.iterations < opts.serveConnections then
      .error s!"--iterations ({opts.iterations}) must be at least --serve-connections ({opts.serveConnections})"
    else .ok ()
  | "tcp-framed" =>
    if opts.iterations < opts.tcpConnections then
      .error s!"--iterations ({opts.iterations}) must be at least --tcp-connections ({opts.tcpConnections})"
    else .ok ()
  | _ => .ok ()

private structure RunResult where
  wallNs : Nat
  fields : List (String × String) := []

private structure ServeCounts where
  entered : Nat := 0
  completed : Nat := 0

/-- Run one `IO` action on a pinned connection's owner carrier and return its result. -/
private def ownerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ← try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private partial def pinnedRecvBytes (pc : Runtime.PinnedConn) (needed : Nat) (acc : ByteArray) :
    Runtime.Pinned ByteArray := do
  if needed == 0 then pure acc
  else
    match ← Runtime.PinnedConn.recv pc needed.toUInt64 with
    | none => throw (.userError s!"pinned-serve: connection ended with {needed} request bytes outstanding")
    | some chunk =>
      if chunk.size == 0 then
        throw (.userError "pinned-serve: handler received an empty read while reading a request")
      else if chunk.size > needed then
        throw (.userError s!"pinned-serve: handler read {chunk.size} bytes with {needed} requested")
      else
        pinnedRecvBytes pc (needed - chunk.size) (acc ++ chunk)

private partial def pinnedEchoLoop (pc : Runtime.PinnedConn) (counts : Std.Mutex ServeCounts) :
    Runtime.Pinned Unit := do
  match ← Runtime.PinnedConn.recv pc 8 with
  | none =>
    ownerIO pc do
      counts.atomically do
        let s ← get
        set { s with completed := s.completed + 1 }
  | some chunk =>
    if chunk.size == 0 then
      throw (.userError "pinned-serve: handler received an empty read before end of stream")
    else if chunk.size > 8 then
      throw (.userError s!"pinned-serve: handler read {chunk.size} bytes for an 8-byte request")
    else
      let req ← if chunk.size == 8 then pure chunk else pinnedRecvBytes pc (8 - chunk.size) chunk
      let _ ← Runtime.PinnedConn.send pc req
      pinnedEchoLoop pc counts

private def pinnedEchoHandler (counts : Std.Mutex ServeCounts)
    (enteredGate : IO.Promise (Except IO.Error Unit)) (target : Nat) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  ownerIO pc do
    let entered ← counts.atomically do
      let s ← get
      let s := { s with entered := s.entered + 1 }
      set s
      return s.entered
    if entered == target then
      IO.Promise.resolve (.ok () : Except IO.Error Unit) enteredGate
    else
      pure ()
  pinnedEchoLoop pc counts

private def eightBytePayload (conn req : Nat) : ByteArray :=
  ByteArray.mk #[
    UInt8.ofNat (conn % 256),
    UInt8.ofNat (req % 256),
    UInt8.ofNat ((req / 256) % 256),
    UInt8.ofNat ((req / 65536) % 256),
    UInt8.ofNat 85,
    UInt8.ofNat 170,
    UInt8.ofNat ((conn * 17 + req) % 256),
    UInt8.ofNat ((conn * 31 + req * 7 + 3) % 256)
  ]

private partial def tcpRecvExact (label : String) (c : LeanIn.Net.Tcp.Client) (needed : Nat)
    (acc : ByteArray) : Task.EAsync IO.Error ByteArray := do
  if needed == 0 then pure acc
  else
    match ← LeanIn.Net.Tcp.recv c needed.toUInt64 with
    | none => throw (.userError s!"{label}: connection ended with {needed} bytes outstanding")
    | some chunk =>
      if chunk.size == 0 then
        throw (.userError s!"{label}: empty read with {needed} bytes outstanding")
      else if chunk.size > needed then
        throw (.userError s!"{label}: read {chunk.size} bytes when {needed} were requested")
      else
        tcpRecvExact label c (needed - chunk.size) (acc ++ chunk)

private partial def tcpWriteAll (label : String) (c : LeanIn.Net.Tcp.Client) (bytes : ByteArray)
    (offset : Nat) : Task.EAsync IO.Error Unit := do
  if offset >= bytes.size then pure ()
  else
    let remaining := bytes.extract offset bytes.size
    let chunk := remaining.extract 0 (min remaining.size 65536)
    if chunk.size == 0 then
      throw (.userError s!"{label}: zero-length write chunk at offset {offset}")
    else
      let _ ← LeanIn.Net.Tcp.send c chunk
      tcpWriteAll label c bytes (offset + chunk.size)

private def pinnedClientTask (addr : Std.Net.SocketAddress) (index connections n : Nat)
    (connectedGate releaseGate : IO.Promise (Except IO.Error Unit))
    (hooks : Runtime.Hooks) : Task.EAsync IO.Error Unit := do
  let connOutcome : Except IO.Error (LeanIn.Net.Tcp.Client) ←
    try pure (.ok (← LeanIn.Net.Tcp.connect addr))
    catch e => pure (.error e)
  match connOutcome with
  | .error e =>
    monadLift (IO.Promise.resolve (.error e) connectedGate : BaseIO Unit)
    throw e
  | .ok c =>
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) connectedGate : BaseIO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE hooks releaseGate
    let share := n / connections + (if index < n % connections then 1 else 0)
    let exchangeOutcome : Except IO.Error Unit ←
      try
        for j in [0:share] do
          let payload := eightBytePayload index j
          let _ ← LeanIn.Net.Tcp.send c payload
          let reply ← tcpRecvExact "pinned-serve" c 8 ByteArray.empty
          if reply != payload then
            throw (.userError s!"pinned-serve: reply mismatch on connection {index} exchange {j}")
        pure (.ok ())
      catch e => pure (.error e)
    let closeOutcome : Except IO.Error Unit ←
      try
        let _ ← LeanIn.Net.Tcp.close c
        pure (.ok ())
      catch e => pure (.error e)
    match exchangeOutcome with
    | .error e => throw e
    | .ok () =>
      match closeOutcome with
      | .error e => throw e
      | .ok () => pure ()

private def runPinnedServe (workers connections refusedProbes n : Nat) : IO RunResult := do
  let eRoute ← try
      Sched.Executor.new Task.Item 256 workers
    catch e => setupError s!"cannot create pinned-serve route executor: {e}"
  let routeHooks ← try Runtime.Hooks.new
    catch e => setupError s!"cannot create pinned-serve route hooks: {e}"
  let counts ← try Std.Mutex.new ({} : ServeCounts)
    catch e => setupError s!"cannot create pinned-serve counters: {e}"
  let enteredGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let announced ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Std.Net.SocketAddress)))
  let body := pinnedEchoHandler counts enteredGate connections
  let routeTask ← IO.asTask (do
    try
      let (carriers, outcome, report) ← Runtime.serveGroupCarriersWithReport eRoute routeHooks workers
        (Runtime.loopback 0) (some connections) true
        (fun addr _ => IO.Promise.resolve (.ok addr) announced)
        body
      pure (carriers.count, outcome, report)
    catch err =>
      IO.Promise.resolve (.error err) announced
      throw err) _root_.Task.Priority.dedicated
  let addr ← match ← IO.wait announced.result? with
    | some (.ok addr) => pure addr
    | some (.error err) => setupError s!"pinned-serve route setup failed: {err}"
    | none => setupError "pinned-serve route announce promise was dropped"
  let eClient ← try
      Sched.Executor.new Task.Item 256 1
    catch e => setupError s!"cannot create pinned-serve client executor: {e}"
  let clientHooks ← try Runtime.Hooks.new
    catch e => setupError s!"cannot create pinned-serve client hooks: {e}"
  let clientProgram : Task.EAsync IO.Error RunResult := do
    let mut handles : List (Task.Task (Except IO.Error Unit)) := []
    let mut connectedGates : List (IO.Promise (Except IO.Error Unit)) := []
    let mut releaseGates : List (IO.Promise (Except IO.Error Unit)) := []
    for i in List.range connections do
      let connectedGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
      let releaseGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
      connectedGates := connectedGates ++ [connectedGate]
      releaseGates := releaseGates ++ [releaseGate]
      let h ← Task.EAsync.ofAsync (Task.Async.spawn
        (pinnedClientTask addr i connections n connectedGate releaseGate clientHooks))
      handles := handles ++ [h]
    for connectedGate in connectedGates do
      let _ ← Runtime.Leaf.awaitPromiseE clientHooks connectedGate
      pure ()
    let _ ← Runtime.Leaf.awaitPromiseE clientHooks enteredGate
    let t0 ← eIO IO.monoNanosNow
    for releaseGate in releaseGates do
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) releaseGate : BaseIO Unit)
    let mut firstFailure : Option IO.Error := none
    for h in handles do
      let r ← Task.EAsync.ofAsync (Task.Async.await h)
      match r with
      | .ok () => pure ()
      | .error e =>
        if firstFailure.isNone then firstFailure := some e
    match firstFailure with
    | some e => throw e
    | none => pure ()
    let routeOutcome : Except IO.Error
        (Nat × Except IO.Error Unit × Runtime.Drain.Report) ←
      try
        let res ← Runtime.Leaf.awaitTaskE clientHooks routeTask
        pure (.ok res)
      catch e => pure (.error e)
    let (_, routeInner, report) ← match routeOutcome with
      | .ok res => pure res
      | .error e => throw (.userError (setupPrefix ++ s!"pinned-serve route task failed: {e}"))
    let t1 ← eIO IO.monoNanosNow
    match routeInner with
    | .error err => throw (.userError s!"pinned-serve: route handler failure: {err}")
    | .ok () => pure ()
    if report.kind != .closed then
      throw (.userError "pinned-serve: drain report kind is not closed")
    if report.accepted != connections then
      throw (.userError s!"pinned-serve: accepted {report.accepted}, expected {connections}")
    if report.settled != connections then
      throw (.userError s!"pinned-serve: settled {report.settled}, expected {connections}")
    if report.cancelRequested != 0 then
      throw (.userError s!"pinned-serve: cancelRequested {report.cancelRequested}, expected 0")
    if report.cancelFailures != 0 then
      throw (.userError s!"pinned-serve: cancelFailures {report.cancelFailures}, expected 0")
    let countsNow ← eIO (counts.atomically do return (← get))
    if countsNow.entered != connections then
      throw (.userError s!"pinned-serve: entered {countsNow.entered}, expected {connections}")
    if countsNow.completed != connections then
      throw (.userError s!"pinned-serve: served {countsNow.completed}, expected {connections}")
    let mut refusedObserved := 0
    for _ in [0:refusedProbes] do
      let attempt : Except IO.Error (LeanIn.Net.Tcp.Client) ←
        try pure (.ok (← LeanIn.Net.Tcp.connect addr))
        catch e => pure (.error e)
      match attempt with
      | .ok c =>
        let _ ← LeanIn.Net.Tcp.close c
        throw (.userError "pinned-serve: post-close connect probe succeeded; expected refusal")
      | .error _ =>
        refusedObserved := refusedObserved + 1
    if refusedObserved != refusedProbes then
      throw (.userError s!"pinned-serve: refused {refusedObserved}, expected {refusedProbes}")
    return { wallNs := t1 - t0,
             fields := [
               ("serveWorkers", toString workers),
               ("serveConnections", toString connections),
               ("serveRefused", toString refusedProbes),
               ("accepted", toString report.accepted),
               ("served", toString countsNow.completed),
               ("refused", toString refusedObserved),
               ("settled", toString report.settled),
               ("cancelRequested", toString report.cancelRequested),
               ("cancelFailures", toString report.cancelFailures),
               ("drainKind", "closed")
             ] }
  match ← Runtime.runFresh eClient clientProgram with
  | .ok res => pure res
  | .error err => throw err

private partial def runMailboxBatches (h : Runtime.ParkedLane.Home Nat Nat) (capacity : Nat)
    (nextInput remaining : Nat) : Task.EAsync IO.Error Unit := do
  if remaining == 0 then pure ()
  else
    let batch := min capacity remaining
    let mut tickets : List (Nat × Runtime.ParkedLane.Ticket Nat) := []
    let mut input := nextInput
    for _ in [0:batch] do
      let r ← eAsync (Runtime.ParkedLane.Home.offer h input)
      match r with
      | .offered ticket =>
        tickets := tickets ++ [(input, ticket)]
        input := input + 1
      | .closed => throw (.userError "mailbox-loop: offer returned closed")
      | .full => throw (.userError "mailbox-loop: offer returned full")
    for entry in tickets do
      let (req, ticket) := entry
      let v ← Runtime.ParkedLane.Ticket.await ticket
      if v == req + 1 then pure ()
      else throw (.userError s!"mailbox-loop: ticket value {v}, expected {req + 1}")
    runMailboxBatches h capacity input (remaining - batch)

private def mailboxProgram (capacity n : Nat) : Task.EAsync IO.Error RunResult := do
  let homeOutcome : Except IO.Error (Runtime.ParkedLane.Home Nat Nat) ←
    try pure (.ok (← eIO (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) capacity)))
    catch e => pure (.error e)
  let h ← match homeOutcome with
    | .ok h => pure h
    | .error e => throw (.userError (setupPrefix ++ s!"mailbox-loop Home.new failed: {e}"))
  let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
    fun _ a => pure (Runtime.ParkedLane.Step.continue (a + 1))
  let attachOutcome : Except IO.Error (Runtime.ParkedLane.Lane Nat) ←
    try pure (.ok (← Runtime.ParkedLane.attach h step))
    catch e => pure (.error e)
  let lane ← match attachOutcome with
    | .ok lane => pure lane
    | .error e => throw (.userError (setupPrefix ++ s!"mailbox-loop attach failed: {e}"))
  let t0 ← eIO IO.monoNanosNow
  runMailboxBatches h capacity 1 n
  let t1 ← eIO IO.monoNanosNow
  let _ ← eIO (Runtime.ParkedLane.Home.close h)
  let ex ← eAsync (Runtime.ParkedLane.Lane.awaitExit lane)
  match ex with
  | .closed => pure ()
  | .done _ => throw (.userError "mailbox-loop: attached lane exited done instead of closed")
  | .cancelled reason =>
    throw (.userError s!"mailbox-loop: attached lane exited cancelled: {reason}")
  | .failed cause =>
    throw (.userError s!"mailbox-loop: attached lane exited failed: {cause}")
  return { wallNs := t1 - t0, fields := [("mailboxCapacity", toString capacity)] }

private def runMailbox (capacity n : Nat) : IO RunResult := do
  let e ← try
      Sched.Executor.new Task.Item 256 1
    catch err => setupError s!"cannot create mailbox-loop executor: {err}"
  match ← Runtime.runFresh e (mailboxProgram capacity n) with
  | .ok res => pure res
  | .error err => throw err

private def tcpListenerCap :
    LeanIn.Net.Listener IO.Error Runtime.Listener LeanIn.Net.Tcp.Client :=
  LeanIn.Net.Tcp.listener

private def uint32BE (v : Nat) : ByteArray :=
  ByteArray.mk #[
    UInt8.ofNat ((v / 16777216) % 256),
    UInt8.ofNat ((v / 65536) % 256),
    UInt8.ofNat ((v / 256) % 256),
    UInt8.ofNat (v % 256)
  ]

private def parseUint32BE (bytes : ByteArray) : Nat :=
  let b (i : Nat) : Nat := (bytes.get! i).toNat
  b 0 * 16777216 + b 1 * 65536 + b 2 * 256 + b 3

private def framedPayload (conn req bytes : Nat) : ByteArray :=
  ByteArray.mk ((List.range bytes).map fun k =>
    UInt8.ofNat ((conn * 31 + req * 17 + k * 13 + 7) % 256)).toArray

private def tcpCloseAfterError {α : Type} (c : LeanIn.Net.Tcp.Client) (e : IO.Error) :
    Task.EAsync IO.Error α := do
  let closeOutcome : Except IO.Error Unit ←
    try
      let _ ← LeanIn.Net.Tcp.close c
      pure (.ok ())
    catch ce => pure (.error ce)
  match closeOutcome with
  | .ok () => throw e
  | .error ce => throw (.userError s!"{e}; connection close failed: {ce}")

private def tcpServerTask (listener : Runtime.Listener) (share frameBytes : Nat)
    (acceptedGate releaseGate : IO.Promise (Except IO.Error Unit))
    (hooks : Runtime.Hooks) : Task.EAsync IO.Error (LeanIn.Net.Tcp.Client) := do
  let acceptOutcome : Except IO.Error (LeanIn.Net.Tcp.Client) ←
    try pure (.ok (← tcpListenerCap.accept listener))
    catch e => pure (.error e)
  match acceptOutcome with
  | .error e =>
    monadLift (IO.Promise.resolve (.error e) acceptedGate : BaseIO Unit)
    throw e
  | .ok c =>
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) acceptedGate : BaseIO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE hooks releaseGate
    let loopOutcome : Except IO.Error Unit ←
      try
        for _ in [0:share] do
          let lenBytes ← tcpRecvExact "tcp-framed server" c 4 ByteArray.empty
          let len := parseUint32BE lenBytes
          if len != frameBytes then
            throw (.userError s!"tcp-framed: server read frame length {len}, expected {frameBytes}")
          let payload ← tcpRecvExact "tcp-framed server" c frameBytes ByteArray.empty
          tcpWriteAll "tcp-framed server" c lenBytes 0
          tcpWriteAll "tcp-framed server" c payload 0
        pure (.ok ())
      catch e => pure (.error e)
    match loopOutcome with
    | .ok () => return c
    | .error e => tcpCloseAfterError c e

private def tcpClientTask (addr : Std.Net.SocketAddress) (index share frameBytes : Nat)
    (connectedGate releaseGate : IO.Promise (Except IO.Error Unit))
    (hooks : Runtime.Hooks) : Task.EAsync IO.Error (LeanIn.Net.Tcp.Client) := do
  let connOutcome : Except IO.Error (LeanIn.Net.Tcp.Client) ←
    try pure (.ok (← LeanIn.Net.Tcp.connect addr))
    catch e => pure (.error e)
  match connOutcome with
  | .error e =>
    monadLift (IO.Promise.resolve (.error e) connectedGate : BaseIO Unit)
    throw e
  | .ok c =>
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) connectedGate : BaseIO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE hooks releaseGate
    let loopOutcome : Except IO.Error Unit ←
      try
        for j in [0:share] do
          let payload := framedPayload index j frameBytes
          tcpWriteAll "tcp-framed client" c (uint32BE frameBytes) 0
          tcpWriteAll "tcp-framed client" c payload 0
          let lenBytes ← tcpRecvExact "tcp-framed client" c 4 ByteArray.empty
          let len := parseUint32BE lenBytes
          if len != frameBytes then
            throw (.userError s!"tcp-framed: client read frame length {len}, expected {frameBytes}")
          let reply ← tcpRecvExact "tcp-framed client" c frameBytes ByteArray.empty
          if reply != payload then
            throw (.userError s!"tcp-framed: client payload mismatch on connection {index} exchange {j}")
        pure (.ok ())
      catch e => pure (.error e)
    match loopOutcome with
    | .ok () => return c
    | .error e => tcpCloseAfterError c e

private def tcpFramedProgram (connections frameBytes n : Nat) (hooks : Runtime.Hooks) :
    Task.EAsync IO.Error RunResult := do
  let bindOutcome : Except IO.Error (Runtime.Listener × UInt16) ←
    try
      let listener ← tcpListenerCap.bind (Runtime.loopback 0)
      let bound ← tcpListenerCap.sockName listener
      let port : UInt16 ← match bound with
        | .v4 a => pure a.port
        | .v6 _ => throw (.userError "tcp-framed: listener did not bind an IPv4 loopback address")
      pure (.ok (listener, port))
    catch e => pure (.error e)
  let (listener, port) ← match bindOutcome with
    | .ok pair => pure pair
    | .error e => throw (.userError (setupPrefix ++ s!"tcp-framed listener setup failed: {e}"))
  let addr := Runtime.loopback port
  let mut serverHandles : List (Task.Task (Except IO.Error LeanIn.Net.Tcp.Client)) := []
  let mut clientHandles : List (Task.Task (Except IO.Error LeanIn.Net.Tcp.Client)) := []
  let mut serverReleaseGates : List (IO.Promise (Except IO.Error Unit)) := []
  let mut clientReleaseGates : List (IO.Promise (Except IO.Error Unit)) := []
  for i in List.range connections do
    let acceptedGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let connectedGate ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let serverRelease ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let clientRelease ← eIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let share := n / connections + (if i < n % connections then 1 else 0)
    let sh ← Task.EAsync.ofAsync (Task.Async.spawn
      (tcpServerTask listener share frameBytes acceptedGate serverRelease hooks))
    let ch ← Task.EAsync.ofAsync (Task.Async.spawn
      (tcpClientTask addr i share frameBytes connectedGate clientRelease hooks))
    serverHandles := serverHandles ++ [sh]
    clientHandles := clientHandles ++ [ch]
    serverReleaseGates := serverReleaseGates ++ [serverRelease]
    clientReleaseGates := clientReleaseGates ++ [clientRelease]
    let _ ← Runtime.Leaf.awaitPromiseE hooks acceptedGate
    let _ ← Runtime.Leaf.awaitPromiseE hooks connectedGate
  let t0 ← eIO IO.monoNanosNow
  for g in serverReleaseGates do
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) g : BaseIO Unit)
  for g in clientReleaseGates do
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) g : BaseIO Unit)
  let mut serverClients : List (LeanIn.Net.Tcp.Client) := []
  let mut clientClients : List (LeanIn.Net.Tcp.Client) := []
  let mut firstFailure : Option IO.Error := none
  for h in serverHandles do
    let r ← Task.EAsync.ofAsync (Task.Async.await h)
    match r with
    | .ok c => serverClients := serverClients ++ [c]
    | .error e =>
      if firstFailure.isNone then firstFailure := some e
  for h in clientHandles do
    let r ← Task.EAsync.ofAsync (Task.Async.await h)
    match r with
    | .ok c => clientClients := clientClients ++ [c]
    | .error e =>
      if firstFailure.isNone then firstFailure := some e
  let t1 ← eIO IO.monoNanosNow
  let mut closeFailure : Option IO.Error := none
  for c in clientClients ++ serverClients do
    let closeOutcome : Except IO.Error Unit ←
      try
        let _ ← LeanIn.Net.Tcp.close c
        pure (.ok ())
      catch e => pure (.error e)
    match closeOutcome with
    | .ok () => pure ()
    | .error e => if closeFailure.isNone then closeFailure := some e
  let listenerCloseOutcome : Except IO.Error Unit ←
    try
      let _ ← tcpListenerCap.close listener
      pure (.ok ())
    catch e => pure (.error e)
  match listenerCloseOutcome with
  | .ok () => pure ()
  | .error e => if closeFailure.isNone then closeFailure := some e
  match firstFailure with
  | some e => throw e
  | none =>
    match closeFailure with
    | some e => throw e
    | none => pure ()
  return { wallNs := t1 - t0,
           fields := [
             ("connections", toString connections),
             ("frameBytes", toString frameBytes)
           ] }

private def runTcpFramed (connections frameBytes n : Nat) : IO RunResult := do
  let e ← try
      Sched.Executor.new Task.Item 256 1
    catch err => setupError s!"cannot create tcp-framed executor: {err}"
  let hooks ← try Runtime.Hooks.new
    catch err => setupError s!"cannot create tcp-framed hooks: {err}"
  match ← Runtime.runFresh e (tcpFramedProgram connections frameBytes n hooks) with
  | .ok res => pure res
  | .error err => throw err

private def runScenario (scenario _mode : String) (opts : Options) : IO RunResult := do
  match scenario with
  | "pinned-serve" =>
    runPinnedServe opts.serveWorkers opts.serveConnections opts.serveRefused opts.iterations
  | "mailbox-loop" =>
    runMailbox opts.mailboxCapacity opts.iterations
  | "tcp-framed" =>
    runTcpFramed opts.tcpConnections opts.tcpFrameBytes opts.iterations
  | _ => setupError s!"unknown scenario '{scenario}'"

private def runOne (processStart : Nat) (opts : Options) (scenario mode : String) :
    IO UInt32 := do
  let n := opts.iterations
  let rep := opts.repeatCount
  let startTicks ← readSelfTicks
  let cpuinfo ← readRequired "/proc/cpuinfo"
  let cores ← readCores cpuinfo
  let cpuPlatform ← readCpuPlatform cpuinfo
  let kernel ← readKernel
  let pinning ← readPinning
  let commit ← detectCommit opts.commit
  let loadBefore ← readLoadAvg
  let res ← runScenario scenario mode opts
  let loadAfter ← readLoadAvg
  let endTicks ← readSelfTicks
  let endNs ← IO.monoNanosNow
  let userTicks := endTicks.1 - startTicks.1
  let sysTicks := endTicks.2 - startTicks.2
  if endTicks.1 < startTicks.1 || endTicks.2 < startTicks.2 then
    setupError "process CPU tick counters went backwards while measuring"
  let userMs := userTicks * 10
  let sysMs := sysTicks * 10
  let processWallMs := (endNs - processStart) / 1_000_000
  let wallNs := res.wallNs
  let nsPerOp := wallNs / n
  let optionalText :=
    if res.fields.isEmpty then ""
    else "|" ++ String.intercalate "|" (res.fields.map fun (k, v) => s!"{k}={v}")
  IO.println
    (s!"bench|protocol=1|repeat={rep}|scenario={sanitize scenario}|mode={sanitize mode}" ++
     s!"|iterations={n}|wallNs={wallNs}|nsPerOp={nsPerOp}" ++
     s!"|processWallMs={processWallMs}" ++
     s!"|processCpuUserMs={userMs}|processCpuSysMs={sysMs}|processCpuMs={userMs + sysMs}" ++
     s!"|cores={cores}|pinning={pinning}" ++
     s!"|commit={commit}|kernel={kernel}|cpuPlatform={cpuPlatform}" ++
     s!"|loadBefore={loadBefore}|loadAfter={loadAfter}" ++ optionalText)
  (← IO.getStdout).flush
  return 0

def run (args : List String) : IO UInt32 := do
  let processStart ← IO.monoNanosNow
  match parseArgs {} args with
  | .error msg =>
    IO.eprintln s!"perfWorkloads: {msg}"
    return 2
  | .ok opts =>
    if opts.help then
      IO.print helpText
      return 0
    if opts.listScenarios then
      for line in listLines do IO.println line
      return 0
    match opts.scenario, opts.mode with
    | some scenario, some mode =>
      match checkPair scenario mode with
      | .error msg =>
        IO.eprintln s!"perfWorkloads: {msg}"
        return 2
      | .ok () =>
        match validateKnobs scenario opts with
        | .error msg =>
          IO.eprintln s!"perfWorkloads: {msg}"
          return 2
        | .ok () =>
          try
            runOne processStart opts scenario mode
          catch err =>
            let msg := toString err
            if msg.startsWith setupPrefix then
              IO.eprintln s!"perfWorkloads: {msg}"
              return 2
            else
              IO.eprintln s!"perfWorkloads: scenario {scenario}/{mode} failed: {msg}"
              return 1
    | _, _ =>
      IO.eprintln "perfWorkloads: --scenario and --mode are required (or use --list-scenarios / --help)"
      return 2

end LeanIn.Exe.PerfWorkloads

public def main (args : List String) : IO UInt32 := LeanIn.Exe.PerfWorkloads.run args
