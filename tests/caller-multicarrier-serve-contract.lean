import LeanIn

/-!
# Serving one request on the caller's own carrier loop with one active carrier

A standalone LeanIn application caller, run from `tests/caller-multicarrier-serve-contract.sh`. It creates one
carrier loop with `Runtime.withCarrierLoop`, keeps worker `0`'s LIFO slot occupied with a caller-thread pump that
drives that loop (`lp.driveOnce true; e.tickFor 0; Runtime.Spawn.spawn e .high next`), starts exactly one carrier at
index `1`, and serves one listener through `Runtime.serveShared` on the same loop. The handler sends a fixed
readiness chunk, waits for the fixture client's request through the public `Conn.recv`, sends a fixed
response, and records the thread each observation ran on. After the route returns the caller issues one more
operation on the same loop, rebinds the announced address, runs the bind/close/flush/rebind control on a separate
ephemeral address, and stops and joins the carrier. It prints one record.

The fixture reads the announced address and the printed record; nothing here reads a registry, an executor queue,
a listener field, an accept loop or a private serving function. Every value the record reports is the value the
public operation produced.
-/

namespace CallerMulticarrierServeContract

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

/-- Print one record line and flush, so a caller stopped at the fixture's bound still leaves what it reached. -/
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

/-- The pump's enable flag: set by the caller, cleared by the handler's finalizer. -/
private def readFlag (enabled : Std.Mutex Bool) : IO Bool := enabled.atomically do pure (← get)

private def writeFlag (enabled : Std.Mutex Bool) (value : Bool) : IO Unit :=
  enabled.atomically do set value

/-- The thread the current step runs on. -/
private def tidAsync : LeanIn.Task.EAsync IO.Error Nat := do
  let tid ← monadLift (show BaseIO UInt64 from IO.getTID)
  return tid.toNat

/-- Await a join cell without leaving the error-carrying layer. -/
private def awaitJoin (stopped : LeanIn.Task.Join Unit) : LeanIn.Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady stopped ctx (fun _ ctx' => k (.ok ()) ctx')⟩

/-- One pump step. It runs on worker `0`'s thread, so `lp.driveOnce` passes the owner check. The order is fixed:
drive the caller-owned loop, refresh worker `0`'s ordinary allowance, then either enqueue the next step on
worker `0`'s LIFO slot or resolve the stop cell and enqueue nothing. -/
private partial def pumpStep {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (lp : LeanIn.Runtime.Io.CarrierLoop) (enabled : Std.Mutex Bool)
    (stopped : LeanIn.Task.Join Unit) : LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
    if ← readFlag enabled then do
      let _ ← lp.driveOnce true
      e.tickFor 0
      if ← readFlag enabled then do
        let _ ← LeanIn.Runtime.Spawn.spawn e .high (pumpStep e lp enabled stopped)
        k () ctx
      else do
        LeanIn.Task.Join.resolve stopped ctx.resume ()
        k () ctx
    else do
      LeanIn.Task.Join.resolve stopped ctx.resume ()
      k () ctx⟩

/-- What the handler recorded, bound to the public operation each value came from. -/
private structure BodyObservation where
  entryTid : Nat
  afterReadySendTid? : Option Nat := none
  afterRecvTid? : Option Nat := none
  afterResponseSendTid? : Option Nat := none
  response? : Option String := none
  failure? : Option String := none

private def updateObservation (observed : Std.Mutex (Option BodyObservation))
    (f : BodyObservation → BodyObservation) : IO Unit :=
  observed.atomically do
    match ← get with
    | some o => set (some (f o))
    | none => pure ()

/-- The handler body: record its entry thread, send readiness, wait for the client's request through the public
`Conn.recv`, send the fixed response, then disable the pump and await its stop before returning. A failure is
caught into the observation and rethrown only after the finalizer, so the pump is always stopped. -/
private def handlerBody (hooks : LeanIn.Runtime.Hooks) (readyBytes responseBytes : ByteArray)
    (responseText : String) (enabled : Std.Mutex Bool) (stopped : LeanIn.Task.Join Unit)
    (observed : Std.Mutex (Option BodyObservation)) :
    LeanIn.Runtime.Conn → LeanIn.Runtime.Shared (Except IO.Error Unit) := fun c =>
  LeanIn.Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from do
    let entry ← tidAsync
    monadLift (show IO Unit from observed.atomically do
      set (some ({ entryTid := entry } : BodyObservation)))
    let failure : Option IO.Error ←
      try
        let _ ← LeanIn.Runtime.Conn.sendAll c hooks #[readyBytes]
        let afterReady ← tidAsync
        monadLift (show IO Unit from updateObservation observed
          (fun o => { o with afterReadySendTid? := some afterReady }))
        let request ← LeanIn.Runtime.Conn.recv c hooks 4096
        let afterRecv ← tidAsync
        monadLift (show IO Unit from updateObservation observed
          (fun o => { o with afterRecvTid? := some afterRecv }))
        match request with
        | none => throw (IO.userError "the client closed before sending its request")
        | some _ => pure ()
        let _ ← LeanIn.Runtime.Conn.sendAll c hooks #[responseBytes]
        let afterResponse ← tidAsync
        monadLift (show IO Unit from updateObservation observed
          (fun o => { o with afterResponseSendTid? := some afterResponse }))
        monadLift (show IO Unit from updateObservation observed
          (fun o => { o with response? := some responseText }))
        pure (none : Option IO.Error)
      catch err => pure (some err)
    monadLift (show IO Unit from writeFlag enabled false)
    let _ ← awaitJoin stopped
    match failure with
    | some err =>
        monadLift (show IO Unit from updateObservation observed
          (fun o => { o with failure? := some (errorKind err ++ ":" ++ errorText err) }))
        throw err
    | none => pure ())

/-- Record the handler's entry thread. -/
private def recordEntryTid (observed : Std.Mutex (Option BodyObservation)) : IO Unit := do
  let tid := (← IO.getTID).toNat
  observed.atomically do set (some ({ entryTid := tid } : BodyObservation))

/-- Record the thread after the readiness send completes. -/
private def recordAfterReadyTid (observed : Std.Mutex (Option BodyObservation)) : IO Unit := do
  let tid := (← IO.getTID).toNat
  updateObservation observed (fun o => { o with afterReadySendTid? := some tid })

/-- Record the thread after the request read completes. -/
private def recordAfterRecvTid (observed : Std.Mutex (Option BodyObservation)) : IO Unit := do
  let tid := (← IO.getTID).toNat
  updateObservation observed (fun o => { o with afterRecvTid? := some tid })

/-- Record the thread after the response send completes. -/
private def recordAfterResponseTid (observed : Std.Mutex (Option BodyObservation)) : IO Unit := do
  let tid := (← IO.getTID).toNat
  updateObservation observed (fun o => { o with afterResponseSendTid? := some tid })

/-- Rethrow a failed unit result so the compiled machine reports it. -/
private def unwrapUnitResult : Except IO.Error Unit → IO Unit
  | .ok () => pure ()
  | .error e => throw e

/-- Require the request read to have returned bytes rather than end of stream. -/
private def requireRequestResult : Except IO.Error (Option ByteArray) → IO Unit
  | .ok (some _) => pure ()
  | .ok none => throw (IO.userError "the client closed before sending its request")
  | .error e => throw e

/-- A compiled `async def` handler body: awaits its public connection operations through
`LeanIn.Async.awaitOp` with the executor's shared inject and records the thread at each completion. -/
private async def compiledHandlerBody (c : LeanIn.Runtime.Conn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (hooks : LeanIn.Runtime.Hooks) (readyBytes : ByteArray) (responseBytes : ByteArray)
    (responseText : String) (enabled : Std.Mutex Bool) (stopped : LeanIn.Task.Join Unit)
    (observed : Std.Mutex (Option BodyObservation)) : Unit := do
  recordEntryTid observed
  let readyResult : Except IO.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.Conn.sendAll c hooks #[readyBytes]))
  recordAfterReadyTid observed
  unwrapUnitResult readyResult
  let requestResult : Except IO.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.Conn.recv c hooks 4096))
  recordAfterRecvTid observed
  requireRequestResult requestResult
  let responseResult : Except IO.Error Unit :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.Conn.sendAll c hooks #[responseBytes]))
  recordAfterResponseTid observed
  unwrapUnitResult responseResult
  updateObservation observed (fun o => { o with response? := some responseText })
  writeFlag enabled false
  let stopResult : Except IO.Error Unit :=
    await (LeanIn.Async.awaitOp push (awaitJoin stopped))
  unwrapUnitResult stopResult
  return ()

/-- What the caller observed, bound to the public operation each value came from. -/
private structure ServeReport where
  loopOwnerTid : Nat
  callerTid : Nat
  serve : Except (String × String) Unit
  observed : Option BodyObservation
  post : Except String Unit
  announcedAddress : String
  rebindControl : Except String Unit
  rebind : Except String String
  pumpStopped : Bool

private def entryTidText : Option BodyObservation → String
  | some o => toString o.entryTid
  | none => "-"

private def optTidText (f : BodyObservation → Option Nat) : Option BodyObservation → String
  | some o =>
      match f o with
      | some tid => toString tid
      | none => "-"
  | none => "-"

private def responseField : Option BodyObservation → String
  | some o =>
      match o.response? with
      | some text => oneLine text
      | none => "-"
  | none => "-"

private def failureField : Option BodyObservation → String
  | some o => o.failure?.getD "none"
  | none => "none"

/-- Run the scenario. The owner-thread control is read before any carrier starts; the pump's first step is
enqueued before the carrier starts, so the base composition leaves the shared body to that carrier. -/
private def runCase (scenario announcePath : String) : IO UInt32 := do
  let recordPrefix := if scenario == "CMS2" then "cms2" else "cms1"
  let hooks ← LeanIn.Runtime.Hooks.new
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let enabled : Std.Mutex Bool ← Std.Mutex.new true
  let stopped : LeanIn.Task.Join Unit ← LeanIn.Task.Join.new
  let observed ← Std.Mutex.new (none : Option BodyObservation)
  let report : Except String ServeReport ←
    try
      LeanIn.Runtime.withCarrierLoop fun lp => do
        let some loopOwner ← lp.ownerTid?
          | return .error "the caller-owned loop reports no owning thread"
        let callerTid : Nat := (← (show BaseIO UInt64 from IO.getTID)).toNat
        say s!"{recordPrefix}|start|loopOwnerTid={loopOwner}|callerTid={callerTid}"
        if callerTid != loopOwner then
          return .error s!"the loop owner control failed: loop owner {loopOwner}, calling thread {callerTid}"
        -- The pump's first step is a worker-0 `.high` task; the carrier starts after it, so the base route's
        -- shared body cannot displace the pump from worker 0's LIFO slot.
        let _ ← LeanIn.Runtime.Spawn.spawn e .high (pumpStep e lp enabled stopped)
        let carsRef ← IO.mkRef (none : Option (LeanIn.Runtime.Carriers 256))
        let outcome : Except String ServeReport ←
          try
            let cars ← LeanIn.Runtime.startCarriersFrom e 1 1
            carsRef.set (some cars)
            let announced ← Std.Mutex.new (none : Option Std.Net.SocketAddress)
            let announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit :=
              fun addr _ => do
                announced.atomically do set (some addr)
                IO.FS.writeFile ⟨announcePath⟩ (toString addr ++ "\n")
            let readyLine := s!"{recordPrefix}-ready"
            let responseLine := s!"{recordPrefix}-response"
            let body :
                LeanIn.Runtime.Conn → LeanIn.Runtime.Shared (Except IO.Error Unit) :=
              match scenario with
              | "CMS2" =>
                  let push := LeanIn.Runtime.sharedPush e
                  fun c => LeanIn.Runtime.Shared.ofEAsync
                    (compiledHandlerBody c push hooks (readyLine ++ "\n").toUTF8
                      (responseLine ++ "\n").toUTF8 responseLine enabled stopped observed)
              | _ =>
                  handlerBody hooks (readyLine ++ "\n").toUTF8 (responseLine ++ "\n").toUTF8
                    responseLine enabled stopped observed
            let serve : Except (String × String) Unit ←
              try
                match ← LeanIn.Runtime.serveShared lp e hooks (LeanIn.Runtime.loopback 0) (some 1) announce
                    body with
                | .ok () => pure (.ok ())
                | .error err => pure (.error (errorKind err, errorText err))
              catch err => pure (.error (errorKind err, errorText err))
            let seen ← observed.atomically do pure (← get)
            let post : Except String Unit ←
              try
                let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
                pure (.ok ())
              catch err => pure (.error (errorKind err ++ ":" ++ errorText err))
            -- The affirmative control for the rebind detector below: on another ephemeral address, bind, read the
            -- address, close, let the loop apply the close, and bind that exact address again.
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
                  pure (.error s!"the rebind control reported {secondAddr}, not the closed address {firstAddr}")
                else pure (.ok ())
              catch err => pure (.error (errorKind err ++ ":" ++ errorText err))
            let announcedAddr? ← announced.atomically do pure (← get)
            let announcedAddress : String := match announcedAddr? with
              | some addr => toString addr
              | none => "-"
            let rebind : Except String String × Option LeanIn.Runtime.Listener ←
              match announcedAddr? with
              | none => pure (.error "no address was announced", none)
              | some addr =>
                  try
                    let l ← LeanIn.Runtime.Listener.bind addr
                    let name ← LeanIn.Runtime.Listener.sockName l
                    pure (.ok (toString name), some l)
                  catch err => pure (.error (errorKind err ++ ":" ++ errorText err), none)
            let closeProblem : Option String ←
              match rebind.2 with
              | some l =>
                  try
                    LeanIn.Runtime.Listener.close l
                    pure none
                  catch err => pure (some (errorKind err ++ ":" ++ errorText err))
              | none => pure none
            -- Apply the close of the rebound listener too, so a failed observation leaves no avoidable port open.
            let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
            match closeProblem with
            | some detail => pure (.error s!"the rebound listener close failed: {detail}")
            | none =>
                pure (.ok {
                  loopOwnerTid := loopOwner
                  callerTid := callerTid
                  serve := serve
                  observed := seen
                  post := post
                  announcedAddress := announcedAddress
                  rebindControl := rebindControl
                  rebind := rebind.1
                  pumpStopped := false })
          catch err => pure (.error (errorKind err ++ ":" ++ errorText err))
        -- Outer finalization: the pump must not outlive the continuation. The handler's own finalizer already
        -- stopped it on the success path; on a failure before the handler ran, disabling it and driving worker 0
        -- once lets the pending step resolve the stop cell.
        writeFlag enabled false
        let pumpProblem : Option String ←
          if (← LeanIn.Task.Join.value? stopped).isNone then
            try
              let _ ← LeanIn.Runtime.runOn lp e (pure () : LeanIn.Task.Async Unit)
              pure none
            catch err => pure (some (errorKind err ++ ":" ++ errorText err))
          else pure none
        let pumpStopped := (← LeanIn.Task.Join.value? stopped).isSome
        let stopProblem : Option String ←
          match ← carsRef.get with
          | some cars =>
              try
                cars.stop
                cars.join
                pure none
              catch err => pure (some (errorKind err ++ ":" ++ errorText err))
          | none => pure none
        match outcome with
        | .error message =>
            match pumpProblem with
            | some detail => pure (.error s!"{message}; the pump stop operation failed: {detail}")
            | none => pure (.error message)
        | .ok r =>
            match pumpProblem, stopProblem with
            | some detail, _ => pure (.error s!"the pump stop operation failed: {detail}")
            | none, some detail => pure (.error s!"the carrier stop/join failed: {detail}")
            | none, none => pure (.ok { r with pumpStopped := pumpStopped })
    catch err => pure (.error (errorKind err ++ ":" ++ errorText err))
  match report with
  | .error message =>
      IO.eprintln s!"caller-multicarrier-serve-contract: {message}"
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
      let rebindControlOutcome : String := match r.rebindControl with
        | .ok () => "ok"
        | .error detail => "error:" ++ oneLine detail
      let rebindOutcome : String := match r.rebind with
        | .ok _ => "ok"
        | .error detail => "error:" ++ oneLine detail
      let reboundAddress : String := match r.rebind with
        | .ok text => text
        | .error _ => "-"
      say (s!"{recordPrefix}|result|loopOwnerTid={r.loopOwnerTid}|callerTid={r.callerTid}"
        ++ s!"|serveOutcome={serveOutcome}|serveKind={serveKind}|serveText={serveText}"
        ++ s!"|handlerRan={handlerRan}|bodyEntryTid={entryTidText r.observed}"
        ++ s!"|afterReadySendTid={optTidText (fun o => o.afterReadySendTid?) r.observed}"
        ++ s!"|afterRecvTid={optTidText (fun o => o.afterRecvTid?) r.observed}"
        ++ s!"|afterResponseSendTid={optTidText (fun o => o.afterResponseSendTid?) r.observed}"
        ++ s!"|response={responseField r.observed}|bodyFailure={failureField r.observed}"
        ++ s!"|postReturn={postReturn}|announcedAddress={r.announcedAddress}"
        ++ s!"|rebindControlOutcome={rebindControlOutcome}"
        ++ s!"|rebindOutcome={rebindOutcome}|reboundAddress={reboundAddress}"
        ++ s!"|pumpStopped={if r.pumpStopped then "1" else "0"}")
      LeanIn.Runtime.Io.stop
      return 0

end CallerMulticarrierServeContract

/-- `caller-multicarrier-serve-contract <announce-file> <CMS1|CMS2>`. -/
def main (args : List String) : IO UInt32 :=
  match args with
  | [announcePath, scenario] =>
      if scenario == "CMS1" || scenario == "CMS2" then
        CallerMulticarrierServeContract.runCase scenario announcePath
      else do
        IO.eprintln "usage: caller-multicarrier-serve-contract <announce-file> <CMS1|CMS2>"
        return 2
  | _ => do
      IO.eprintln "usage: caller-multicarrier-serve-contract <announce-file> <CMS1|CMS2>"
      return 2
