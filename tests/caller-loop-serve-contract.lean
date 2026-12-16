module

import LeanIn
import LeanIn.Net.Tcp
import LeanIn.Sched.LaneProvenance

/-!
# Serving one request on the caller's own carrier loop

A standalone LeanIn application caller, run from `tests/caller-loop-serve-contract.sh`. It creates one carrier
loop with `Runtime.withCarrierLoop`, runs the same typed client exchange through `Runtime.runOn` on that loop
once as a control, then serves one listener through `Runtime.serveShared` on the same loop. The handler reads
its request from the accepted connection, enters its own client exchange through `Runtime.runOn` against the
same loop, forwards the peer's reply, and stores the threads it and its client ran on in a caller-owned cell.
After the route returns, the caller runs one more client exchange on the same loop. Still on that loop, it then
calls `Runtime.serveShared` a second time with an announce callback that records the bound address and raises a
fixed `IO.userError`; it reports the exception the call raised, and whether the recorded address can be bound
again once one no-op `Runtime.runOn` has let the loop apply queued close work. It prints one record.

The fixture reads the announced address and the printed record; nothing here reads a registry, a listener
field, an accept loop or a private serving function. Every value the record reports is the value the public
operation produced.
-/

namespace CallerLoopServeContract

/-- A record field holds one `|`-free line, because the fixture splits records on `|` and lines. -/
private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

/-- The constructor word of an `IO.Error`, so the fixture can name the failure's kind and not only its text. -/
private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "otherError"

/-- The error's payload for a `userError`, and the rendering for any other constructor. -/
private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

/-- The transport channel's result as a word. -/
private def netWord : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

/-- Print one record line and flush, so a caller stopped at the fixture's bound still leaves what it reached. -/
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

/-- Lift a `BaseIO` action onto an error-carrying computation. `IO.getTID` is a `BaseIO` operation, and the
typed client's channel is `LeanIn.Net.Error`, for which no `MonadLift` instance is declared. -/
private def ioLift {ε α : Type} (act : BaseIO α) : LeanIn.Task.EAsync ε α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (liftM act))

/-- Read until one line has arrived on a typed client. The peer writes one short reply and closes, so the first
receive usually carries the newline; a partial read continues on the typed carrier's own read path. -/
private partial def recvLine (c : LeanIn.Net.Tcp.Client) (acc : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error String := do
  let lines := acc.splitOn "\n"
  if lines.length > 1 then
    return lines.headD acc
  match ← (LeanIn.Net.Tcp.transport).recv c 4096 with
  | some bytes => recvLine c (acc ++ String.fromUTF8! bytes)
  | none => return (acc.splitOn "\n").headD acc

/-- Read until one line has arrived on a connection the route accepted. -/
private partial def recvSharedLine (hooks : LeanIn.Runtime.Hooks) (c : LeanIn.Runtime.Conn)
    (acc : String) : LeanIn.Task.EAsync IO.Error String := do
  let lines := acc.splitOn "\n"
  if lines.length > 1 then
    return lines.headD acc
  match ← LeanIn.Runtime.Conn.recv c hooks 4096 with
  | some bytes => recvSharedLine hooks c (acc ++ String.fromUTF8! bytes)
  | none => return (acc.splitOn "\n").headD acc

/-- The one client exchange the control, the handler and the post-return operation all use: connect to the
peer, send the request line, read the reply line, close. It reports the thread its first step ran on and checks
that the exchange did not move to another thread before it finished, so a resumed-on-another-carrier operation
cannot pass as a same-thread one. -/
private def clientExchange (peerPort : UInt16) (request : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Nat × String) := do
  let started ← ioLift (show BaseIO UInt64 from IO.getTID)
  let c ← LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback peerPort)
  (LeanIn.Net.Tcp.transport).sendAll c #[(request ++ "\n").toUTF8]
  let reply ← recvLine c ""
  (LeanIn.Net.Tcp.transport).close c
  let ended ← ioLift (show BaseIO UInt64 from IO.getTID)
  if ended.toNat != started.toNat then
    throw (.io s!"the client exchange moved from thread {started.toNat} to {ended.toNat}")
  return (started.toNat, reply)

/-- What the handler recorded before the route returned: the thread it ran on, the thread its client exchange
ran on, the peer's reply when one arrived, and the failure when one did not. -/
private structure HandlerObservation where
  handlerTid : Nat
  clientTid? : Option Nat
  peerResponse? : Option String
  clientError? : Option String

/-- Run one computation on the caller's loop, reporting a `runOn` refusal as a value. `EAsync`'s `catch`
recovers its channel's error values; a driver that refuses the loop raises a real `IO` exception from the
step, so the caller wraps the `IO` action itself. -/
private def runOnCaught {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (a : LeanIn.Task.Async α) : IO (Except IO.Error α) :=
  try
    pure (.ok (← LeanIn.Runtime.runOn lp e a))
  catch err => pure (.error err)

/-- The handler's own record of its work. It catches a client or `runOn` failure into the observation instead of
letting it escape, so a failed exchange still reaches the scenario's `Then` rather than the route's result. -/
private def handlerBody {cap : Nat} (lp : LeanIn.Runtime.Io.CarrierLoop)
    (e : LeanIn.Runtime.Executor cap) (hooks : LeanIn.Runtime.Hooks) (peerPort : UInt16)
    (observed : Std.Mutex (Option HandlerObservation)) :
    LeanIn.Runtime.Conn → LeanIn.Runtime.Shared (Except IO.Error Unit) := fun c =>
  LeanIn.Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from do
    let handlerTid ← monadLift (show BaseIO UInt64 from IO.getTID)
    let request ← recvSharedLine hooks c ""
    let stored : HandlerObservation ←
      match ← monadLift (show IO (Except IO.Error (Except LeanIn.Net.Error (Nat × String))) from
          runOnCaught lp e (clientExchange peerPort ("upstream:" ++ request))) with
      | .error err =>
          pure { handlerTid := handlerTid.toNat, clientTid? := none,
                 peerResponse? := none,
                 clientError? := some ("io:" ++ errorKind err ++ ":" ++ errorText err) }
      | .ok (.error netErr) =>
          pure { handlerTid := handlerTid.toNat, clientTid? := none,
                 peerResponse? := none, clientError? := some ("net:" ++ netWord netErr) }
      | .ok (.ok (clientTid, reply)) =>
          if reply.isEmpty then
            pure { handlerTid := handlerTid.toNat, clientTid? := some clientTid,
                   peerResponse? := none, clientError? := some "net: the peer reply was empty" }
          else
            LeanIn.Runtime.Conn.sendAll c hooks #[(reply ++ "\n").toUTF8]
            pure { handlerTid := handlerTid.toNat, clientTid? := some clientTid,
                   peerResponse? := some reply, clientError? := none }
    monadLift (show IO Unit from observed.atomically do set (some stored))
    pure ())

/-- Everything the caller observed, bound to the public operation each value came from. -/
private structure ServeReport where
  loopOwnerTid : Nat
  controlClientTid : Nat
  serve : Except (String × String) Unit
  observed : Option HandlerObservation
  post : Except String Unit
  announceError : String
  announcedAddress : String
  rebindOutcome : String
  reboundAddress : String

private def handlerTidText : Option HandlerObservation → String
  | some o => toString o.handlerTid
  | none => "-"

private def clientTidText : Option HandlerObservation → String
  | some o =>
      match o.clientTid? with
      | some tid => toString tid
      | none => "-"
  | none => "-"

private def clientErrorText : Option HandlerObservation → String
  | some o => o.clientError?.getD "none"
  | none => "none"

private def peerResponseText : Option HandlerObservation → String
  | some o =>
      match o.peerResponse? with
      | some text => oneLine text
      | none => "-"
  | none => "-"

/-- CL1: the control exchange, the serving call and the handler's own exchange all run on the loop the caller
created, and one more exchange on that loop succeeds after the call returns. -/
private def runCase (peerPort : UInt16) (announcePath : String) : IO UInt32 := do
  let hooks ← LeanIn.Runtime.Hooks.new
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let observed ← Std.Mutex.new (none : Option HandlerObservation)
  let report : Except String ServeReport ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      let some loopOwner ← lp.ownerTid?
        | return .error "the caller-owned loop reports no owning thread"
      say s!"cl1|start|loopOwnerTid={loopOwner}"
      -- The affirmative control: the same exchange on the same loop through the same public entry the handler
      -- uses, so the detector that reads the handler's exchange has been shown accepting a same-loop one.
      let control : Except String Nat ←
        try
          match ← LeanIn.Runtime.runOn lp e (clientExchange peerPort "cl1-control-request") with
          | .ok (clientTid, _) => pure (.ok clientTid)
          | .error netErr => pure (.error ("net:" ++ netWord netErr))
        catch err => pure (.error ("io:" ++ errorKind err ++ ":" ++ errorText err))
      let controlClientTid ← match control with
        | .ok tid => pure tid
        | .error detail => return .error s!"the caller-loop control client failed: {detail}"
      let announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit := fun addr _ =>
        IO.FS.writeFile ⟨announcePath⟩ (toString addr ++ "\n")
      let body := handlerBody lp e hooks peerPort observed
      let serve : Except (String × String) Unit ←
        try
          match ← LeanIn.Runtime.serveShared lp e hooks (LeanIn.Runtime.loopback 0) (some 1) announce body with
          | .ok () => pure (.ok ())
          | .error err => pure (.error (errorKind err, errorText err))
        catch err => pure (.error (errorKind err, errorText err))
      let seen ← observed.atomically do pure (← get)
      let post : Except String Unit ←
        try
          match ← LeanIn.Runtime.runOn lp e (clientExchange peerPort "cl1-post-return-request") with
          | .ok _ => pure (.ok ())
          | .error netErr => pure (.error ("net:" ++ netWord netErr))
        catch err => pure (.error ("io:" ++ errorKind err ++ ":" ++ errorText err))
      -- The affirmative control for the rebind detector below: on another ephemeral address, bind, read the
      -- address, close, let the loop apply the close, and bind that exact address again. A detector that cannot
      -- accept a correct retire-and-rebind in this invocation would make the observation below meaningless, so a
      -- control that does not hold is a setup error.
      let rebindControl : Except String Unit ←
        try
          let first ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
          let firstAddr ← LeanIn.Runtime.Listener.sockName first
          LeanIn.Runtime.Listener.close first
          let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
          let second ← LeanIn.Runtime.Listener.bind firstAddr
          let secondAddr ← LeanIn.Runtime.Listener.sockName second
          LeanIn.Runtime.Listener.close second
          let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
          if toString secondAddr != toString firstAddr then
            pure (.error s!"the rebind reported {secondAddr}, not the closed address {firstAddr}")
          else pure (.ok ())
        catch err => pure (.error (errorKind err ++ ":" ++ errorText err))
      match rebindControl with
      | .ok () => pure ()
      | .error detail => return .error s!"the bind-close-rebind control failed: {detail}"
      -- The second observation on the same loop: a serving call whose announce raises must report that exact
      -- exception, and must retire the listener it bound, so the address it announced is bindable again once
      -- the loop has applied the close.
      let announceMarker := "cl1-announce-refused"
      let announced ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
      let refusingAnnounce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit :=
        fun addr _ => do
          announced.atomically do set (some addr)
          throw (IO.userError announceMarker)
      let announceError : String ←
        try
          let _ ← LeanIn.Runtime.serveShared lp e hooks (LeanIn.Runtime.loopback 0) (some 1) refusingAnnounce
            (fun _ => LeanIn.Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from pure ()))
          pure "none"
        catch err => pure (errorKind err ++ ":" ++ errorText err)
      -- One no-op on the same loop: its owner applies whatever close work the failed startup queued.
      let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
      let announcedAddr? ← announced.atomically do pure (← get)
      let announcedAddress : String := match announcedAddr? with
        | some addr => toString addr
        | none => "-"
      let rebind : Except String String × Option LeanIn.Runtime.Listener ←
        match announcedAddr? with
        | none => pure (.error "no address was announced", none)
        | some addr =>
            try
              let l' ← LeanIn.Runtime.Listener.bind addr
              let name ← LeanIn.Runtime.Listener.sockName l'
              pure (.ok (toString name), some l')
            catch err => pure (.error (errorKind err ++ ":" ++ errorText err), none)
      -- The close of the successful rebind is the fixture retiring the listener it bound: a failure there is this
      -- harness failing, not the route's outcome, so it is reported as the caller's own error and never folded into
      -- `rebindOutcome`.
      let closeProblem : Option String ←
        match rebind.2 with
        | some l' =>
            try
              LeanIn.Runtime.Listener.close l'
              pure none
            catch err => pure (some (errorKind err ++ ":" ++ errorText err))
        | none => pure none
      match closeProblem with
      | some detail => return .error s!"the rebound listener close failed: {detail}"
      | none => pure ()
      -- Apply the close of the rebound listener too, so a failed observation leaves no avoidable port open.
      let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
      let rebindOutcome : String := match rebind.1 with
        | .ok _ => "ok"
        | .error detail => "error:" ++ oneLine detail
      let reboundAddress : String := match rebind.1 with
        | .ok text => text
        | .error _ => "-"
      return .ok {
        loopOwnerTid := loopOwner
        controlClientTid := controlClientTid
        serve := serve
        observed := seen
        post := post
        announceError := announceError
        announcedAddress := announcedAddress
        rebindOutcome := rebindOutcome
        reboundAddress := reboundAddress }
  match report with
  | .error message =>
      IO.eprintln s!"caller-loop-serve-contract: {message}"
      return 2
  | .ok r =>
      let serveOutcome : String := match r.serve with
        | .ok () => "ok"
        | .error _ => "error"
      let serveKind : String := match r.serve with
        | .ok () => "none"
        | .error (kind, _) => kind
      let serveText : String := match r.serve with
        | .ok () => "-"
        | .error (_, text) => oneLine text
      let handlerRan : String := match r.observed with
        | some _ => "1"
        | none => "0"
      let postReturn : String := match r.post with
        | .ok () => "ok"
        | .error detail => oneLine detail
      say (s!"cl1|result|loopOwnerTid={r.loopOwnerTid}|controlClientTid={r.controlClientTid}"
        ++ s!"|serveOutcome={serveOutcome}|serveKind={serveKind}|serveText={serveText}"
        ++ s!"|handlerRan={handlerRan}|handlerTid={handlerTidText r.observed}"
        ++ s!"|clientOperationTid={clientTidText r.observed}"
        ++ s!"|clientError={clientErrorText r.observed}"
        ++ s!"|peerResponse={peerResponseText r.observed}|postReturn={postReturn}"
        ++ s!"|announceError={r.announceError}|announcedAddress={r.announcedAddress}"
        ++ s!"|rebindOutcome={r.rebindOutcome}|reboundAddress={r.reboundAddress}")
      LeanIn.Runtime.Io.stop
      return 0

/-- Write one stage marker under the fixture's marker directory, newline-terminated so the fixture never reads a
write still in flight. -/
private def writeMarker (markerDir name : String) : IO Unit :=
  IO.FS.writeFile ⟨markerDir ++ "/" ++ name⟩ (name ++ "\n")

/-- Whether the named marker file exists with its complete `<name>\n` content. -/
private def markerIs (markerDir name : String) : IO Bool := do
  try
    let text ← IO.FS.readFile ⟨markerDir ++ "/" ++ name⟩
    pure (text == name ++ "\n")
  catch _ => pure false

/-- Wait, bounded, for one marker file; the bound is a watchdog only, never an outcome. -/
private partial def waitForMarker (markerDir name : String) (remaining : Nat) : IO Unit := do
  if ← markerIs markerDir name then
    pure ()
  else if remaining == 0 then
    throw (IO.userError s!"the {name} marker was not observed within the bound")
  else do
    IO.sleep 1
    waitForMarker markerDir name (remaining - 1)

/-- Poll the public off-carrier metrics until the serving driver is recorded parked, bounded. -/
private partial def waitForParked (handle : LeanIn.Runtime.Handle LeanIn.Task.Item 256)
    (remaining : Nat) : IO Nat := do
  let m ← LeanIn.Runtime.Handle.metrics handle
  if m.parked >= 1 then
    pure m.parked
  else if remaining == 0 then
    throw (IO.userError "the serving driver was not recorded parked within the bound")
  else do
    IO.sleep 1
    waitForParked handle (remaining - 1)

/-- What the CL2 actors recorded, each value written where the actor produced it. -/
private structure PoolObservation where
  handlerRan : Bool := false
  handlerTid? : Option Nat := none
  request? : Option String := none
  poolSubmitted : Bool := false
  parkedSeen? : Option Nat := none
  pushed : Bool := false
  childDone : Bool := false
  childResult? : Option String := none
  jobResult? : Option String := none
  reply? : Option String := none
deriving Inhabited

private def boolText (b : Bool) : String :=
  if b then "1" else "0"

/-- The blocking job, entered on the pool thread: wait for the handler's `poolSubmitted` marker, poll the public
off-carrier metrics until the serving driver is recorded parked, then push the child's root onto worker 0
through the public `Runtime.Spawn.spawn e .normal`, write `pushed`, and await the child through a public one-shot
cell. The job's result is the child's value itself. -/
private def poolJob (e : LeanIn.Runtime.Executor 256) (request : String)
    (markerDir : String) (observed : Std.Mutex PoolObservation) : IO String := do
  waitForMarker markerDir "poolSubmitted" 20000
  let handle : LeanIn.Runtime.Handle LeanIn.Task.Item 256 := LeanIn.Runtime.handle e
  let parked ← waitForParked handle 20000
  observed.atomically do
    let o ← get
    set { o with parkedSeen? := some parked }
  let cell ← IO.Promise.new (α := String)
  let childStep : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO (do
    writeMarker markerDir "childDone"
    let value := s!"child({request})"
    observed.atomically do
      let o ← get
      set { o with childDone := true, childResult? := some value }
    cell.resolve value)
  let _ ← LeanIn.Runtime.Spawn.spawn e .normal childStep
  writeMarker markerDir "pushed"
  observed.atomically do
    let o ← get
    set { o with pushed := true }
  match ← IO.wait (cell.result?) with
  | some childValue => pure childValue
  | none => throw (IO.userError "the pool job's child cell resolved with no value")

/-- The CL2 handler: the served connection writes the `poolSubmitted` marker, submits the blocking job to the
pool, awaits it, and sends the reply derived from the job's result and the request text. -/
private def poolHandlerBody (e : LeanIn.Runtime.Executor 256) (hooks : LeanIn.Runtime.Hooks)
    (pool : LeanIn.Runtime.BlockingPool) (markerDir : String)
    (observed : Std.Mutex PoolObservation) :
    LeanIn.Runtime.Conn → LeanIn.Runtime.Shared (Except IO.Error Unit) := fun c =>
  LeanIn.Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from do
    let entryTid ← monadLift (show BaseIO UInt64 from IO.getTID)
    let request ← recvSharedLine hooks c ""
    monadLift (show IO Unit from observed.atomically do
      let o ← get
      set { o with handlerRan := true, handlerTid? := some entryTid.toNat,
                   request? := some request })
    monadLift (show IO Unit from writeMarker markerDir "poolSubmitted")
    monadLift (show IO Unit from observed.atomically do
      let o ← get
      set { o with poolSubmitted := true })
    let jobResult ← LeanIn.Runtime.spawnBlockingE pool hooks (poolJob e request markerDir observed)
    monadLift (show IO Unit from observed.atomically do
      let o ← get
      set { o with jobResult? := some jobResult })
    let reply := s!"cl2-marker:{jobResult}{request}"
    monadLift (show IO Unit from observed.atomically do
      let o ← get
      set { o with reply? := some reply })
    let _ ← LeanIn.Runtime.Conn.sendAll c hooks #[(reply ++ "\n").toUTF8]
    pure ())

private structure PoolServeReport where
  loopOwnerTid : Nat
  serve : Except (String × String) Unit

/-- CL2: a handler on the serving loop submits to the pool and awaits it; the pool job pushes a child onto the
serving worker's own queue while the serving driver is recorded parked, and the reply is computable only after
that child runs. -/
private def runPoolBlockCase (announcePath markerDir : String) : IO UInt32 := do
  let hooks ← LeanIn.Runtime.Hooks.new
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let pool ← LeanIn.Runtime.BlockingPool.new 1
  let observed ← Std.Mutex.new ({} : PoolObservation)
  let report : Except String PoolServeReport ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      let some loopOwner ← lp.ownerTid?
        | return .error "the caller-owned loop reports no owning thread"
      say s!"cl2|start|loopOwnerTid={loopOwner}"
      let announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit := fun addr _ =>
        IO.FS.writeFile ⟨announcePath⟩ (toString addr ++ "\n")
      let body := poolHandlerBody e hooks pool markerDir observed
      let serve : Except (String × String) Unit ←
        try
          match ← LeanIn.Runtime.serveShared lp e hooks (LeanIn.Runtime.loopback 0) (some 1) announce body with
          | .ok () => pure (.ok ())
          | .error err => pure (.error (errorKind err, errorText err))
        catch err => pure (.error (errorKind err, errorText err))
      pure (.ok { loopOwnerTid := loopOwner, serve := serve })
  let seen ← observed.atomically do pure (← get)
  try LeanIn.Runtime.BlockingPool.shutdownAndWait pool catch _ => pure ()
  match report with
  | .error message =>
      IO.eprintln s!"caller-loop-serve-contract: {message}"
      return 2
  | .ok r =>
      let serveOutcome : String := match r.serve with
        | .ok () => "ok"
        | .error _ => "error"
      let serveKind : String := match r.serve with
        | .ok () => "none"
        | .error (kind, _) => kind
      let serveText : String := match r.serve with
        | .ok () => "-"
        | .error (_, text) => oneLine text
      let handlerTid : String := match seen.handlerTid? with
        | some tid => toString tid
        | none => "-"
      let parkedSeen : String := match seen.parkedSeen? with
        | some n => toString n
        | none => "-"
      let childResult : String := seen.childResult?.getD "-"
      let jobResult : String := seen.jobResult?.getD "-"
      let requestText : String := seen.request?.getD "-"
      let replyText : String := seen.reply?.getD "-"
      say (s!"cl2|result|loopOwnerTid={r.loopOwnerTid}"
        ++ s!"|serveOutcome={serveOutcome}|serveKind={serveKind}|serveText={serveText}"
        ++ s!"|handlerRan={boolText seen.handlerRan}|handlerTid={handlerTid}"
        ++ s!"|poolSubmitted={boolText seen.poolSubmitted}|parkedSeen={parkedSeen}"
        ++ s!"|pushed={boolText seen.pushed}|childDone={boolText seen.childDone}"
        ++ s!"|childResult={oneLine childResult}|jobResult={oneLine jobResult}"
        ++ s!"|request={oneLine requestText}|reply={oneLine replyText}")
      LeanIn.Runtime.Io.stop
      return 0

/-- CL3 arm A: the owner-thread affirmative control. A fresh lane is read empty by the take detector, then the
owner route is pushed from a thread bound with `LaneProvenance.withLane e.ownerInstanceId 0` — the same lane
binding the refusal detector reads — and the same take detector must find the pushed item. -/
private def runArmA : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new Nat 256 1
  let before ← e.takePinned 0
  let beforeText : String := match before with
    | some _ => "some"
    | none   => "none"
  let item : Nat := 101
  LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
    e.pushPinnedOwnerRaw 0 item
  let taken ← e.takePinned 0
  let takenText : String := match taken with
    | some x => toString x
    | none   => "none"
  say s!"cl3|arm=A|beforePush={beforeText}|pushed={item}|taken={takenText}"
  return 0

/-- CL3 arm B: the restored-binding teardown delivery. A one-worker group route serves one pinned handler that
raises a raw error after the accept loop has parked its next accept. The raw exception ends the carrier shift
without a drain, so the leaving carrier's onExit cleanup aborts that parked accept through the owner route on
the lane's own thread — under the approved `withLane` restore. With the cell still live, the pushed settlement
is takeable afterwards with the same take detector used in arms A and D. -/
private def runArmB (announcePath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let before ← e.takePinned 0
  let beforeText : String := match before with
    | some _ => "some"
    | none   => "none"
  let hooks ← LeanIn.Runtime.Hooks.new
  let announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit := fun addr _ =>
    IO.FS.writeFile ⟨announcePath⟩ (toString addr ++ "\n")
  let body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
    let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _resume => do
      throw (IO.userError "CL3_TEARDOWN_RAW_EXIT"))
    pure ()
  let server ← IO.asTask
    (LeanIn.Runtime.serveGroupCarriers e hooks 1 (LeanIn.Runtime.loopback 0) none true announce body)
    _root_.Task.Priority.dedicated
  let outer ← IO.wait server
  let taken ← e.takePinned 0
  let takenText : String := match taken with
    | some _ => "some"
    | none   => "none"
  match outer with
  | .ok (carriers, outcome) =>
      let inner : String := match outcome with
        | .ok ()     => "ok"
        | .error _   => "error"
      say (s!"cl3|arm=B|beforeRoute={beforeText}|outer=returned|carriers={carriers.count}"
        ++ s!"|inner={inner}|taken={takenText}")
  | .error _ =>
      say s!"cl3|arm=B|beforeRoute={beforeText}|outer=raised|carriers=-|inner=-|taken={takenText}"
  return 0

/-- CL3 arm C: the foreign push on a live, non-stopping executor. The calling thread carries no lane binding.
The arm reads the fresh lane empty, records its probe, writes the `armCPush` marker, and pushes through the
owner route. On a tree that refuses the foreign maker the process ends at the push, so the taken-item record
below is never written; on a tree without the refusal the push returns and the take reports the item. -/
private def runArmC (markerDir : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new Nat 256 1
  let before ← e.takePinned 0
  let beforeText : String := match before with
    | some _ => "some"
    | none   => "none"
  let item : Nat := 104
  say s!"cl3|probe|arm=C|beforePush={beforeText}|item={item}"
  IO.FS.writeFile ⟨markerDir ++ "/armCPush"⟩ "armCPush\n"
  e.pushPinnedOwnerRaw 0 item
  let taken ← e.takePinned 0
  let takenText : String := match taken with
    | some x => toString x
    | none   => "none"
  say s!"cl3|arm=C|afterPush=returned|taken={takenText}"
  return 0

/-- CL3 arm D: the stopping-carve-out control. A fresh executor is stopped through the public `stop`, then an
unbound-thread push through the owner route is appended unchanged and the take detector finds that item. -/
private def runArmD : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new Nat 256 1
  let before ← e.takePinned 0
  let beforeText : String := match before with
    | some _ => "some"
    | none   => "none"
  e.stop
  let stopping ← e.isStopping
  let stoppingText : String := if stopping then "1" else "0"
  let item : Nat := 103
  e.pushPinnedOwnerRaw 0 item
  let taken ← e.takePinned 0
  let takenText : String := match taken with
    | some x => toString x
    | none   => "none"
  say (s!"cl3|arm=D|beforePush={beforeText}|stopping={stoppingText}"
    ++ s!"|pushed={item}|taken={takenText}")
  return 0

/-- Install a counting wake on `e` through the public `Executor.setCarrierWake` seam: every invocation of the
installed wake increments the returned counter. The same detector reads every CL4 arm. -/
private def installCountingWake (e : LeanIn.Sched.Executor Nat 256) : IO (IO.Ref Nat) := do
  let counter ← IO.mkRef (0 : Nat)
  e.setCarrierWake (counter.modify (· + 1))
  pure counter

/-- CL4 arm A: the foreign pinned push on a bare one-worker executor. The calling thread carries no lane
binding. The counting wake is installed through the public `setCarrierWake` seam, the foreign push reports its
admission, the installed wake's count is read, and the take detector reads the lane. On the fixed tree the
accepted foreign push runs the installed wake and delivers the item, so the record binds `accepted=true`,
`wakeCount=1` and the taken item; at base the same push is accepted and delivered with `wakeCount=0`. -/
private def runWakeArmA : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new Nat 256 1
  let wakes ← installCountingWake e
  let item : Nat := 101
  let admitted ← e.tryPushPinnedRaw 0 item
  let accepted : String := match admitted with
    | .accepted => "true"
    | .refused => "false"
  let wakeCount ← wakes.get
  let taken ← e.takePinned 0
  let takenText : String := match taken with
    | some x => toString x
    | none   => "none"
  say s!"cl4|arm=A|accepted={accepted}|wakeCount={wakeCount}|taken={takenText}"
  return 0

/-- CL4 arm B: the owner-route push on a bare one-worker executor with the same counting wake installed. The
push comes from the thread bound to worker 0's lane through `LaneProvenance.withLane e.ownerInstanceId 0`, so it
is the owner-origin route the P8 maker-keyed rule exempts: the item lands and the installed wake is not run. -/
private def runWakeArmB : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new Nat 256 1
  let wakes ← installCountingWake e
  let item : Nat := 102
  LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
    e.pushPinnedOwnerRaw 0 item
  let wakeCount ← wakes.get
  let taken ← e.takePinned 0
  let takenText : String := match taken with
    | some x => toString x
    | none   => "none"
  say s!"cl4|arm=B|wakeCount={wakeCount}|taken={takenText}"
  return 0

/-- CL4 arm C: the refused-branch control. `Executor.stop` closes admission on a bare one-worker executor; the
counting wake is installed after the close because `stop` itself runs an installed wake, so the counter reads
the refused push alone. The foreign pinned push on the stopped executor reports the refusal and runs no wake. -/
private def runWakeArmC : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new Nat 256 1
  e.stop
  let wakes ← installCountingWake e
  let item : Nat := 103
  let admitted ← e.tryPushPinnedRaw 0 item
  let accepted : String := match admitted with
    | .accepted => "true"
    | .refused => "false"
  let wakeCount ← wakes.get
  say s!"cl4|arm=C|accepted={accepted}|wakeCount={wakeCount}"
  return 0

end CallerLoopServeContract

/-- `caller-loop-serve-contract <peer-port> <announce-file>`, or
`caller-loop-serve-contract poolblock <announce-file> <marker-dir>`. -/
public def main (args : List String) : IO UInt32 :=
  match args with
  | "poolblock" :: announcePath :: markerDir :: _ =>
      CallerLoopServeContract.runPoolBlockCase announcePath markerDir
  | "armA" :: _ => CallerLoopServeContract.runArmA
  | "armB" :: announcePath :: _ => CallerLoopServeContract.runArmB announcePath
  | "armC" :: markerDir :: _ => CallerLoopServeContract.runArmC markerDir
  | "armD" :: _ => CallerLoopServeContract.runArmD
  | "wakeA" :: _ => CallerLoopServeContract.runWakeArmA
  | "wakeB" :: _ => CallerLoopServeContract.runWakeArmB
  | "wakeC" :: _ => CallerLoopServeContract.runWakeArmC
  | peer :: announcePath :: _ =>
      match peer.toNat? with
      | some port => CallerLoopServeContract.runCase port.toUInt16 announcePath
      | none => do
          IO.eprintln "caller-loop-serve-contract: the peer port is not a number"
          return 2
  | _ => do
      IO.eprintln "usage: caller-loop-serve-contract <peer-port> <announce-file> | caller-loop-serve-contract poolblock <announce-file> <marker-dir> | caller-loop-serve-contract armA|armB <announce-file>|armC <marker-dir>|armD|wakeA|wakeB|wakeC"
      return 2
