module

import LeanIn
import LeanIn.Async
import LeanIn.Async.Service
import LeanIn.Task.Sync
import LeanIn.Test.ServiceNarrowing

/-!
# The handler-service acceptance fixture

`lake exe handlerService` drives the service shell with local fixtures only: a `HarnessClock` (no live clock),
scripted `Task.Task` handles resolved from the driver, and no network. Each scenario builds its own executor,
clock and service, so no scenario depends on another's state.

The records are asserted by the executable and by `tests/handler-service-contract.sh`:

- **HS1** a handler awaits a timer and returns its answer; the service publishes it.
- **HS2** a held handler keeps drain pending; releasing it starts the publication, which keeps drain pending
  until its own gate opens.
- **HS3** a cancelled handler is retired, its pending entry is settled, and nothing is published; a
  non-cancelled control on the same service shape publishes through the same detector.
- **HS4** a handler awaits a request/reply-shaped operation and uses the response.
- **HS5** a failing handler reports on the fault channel, and a succeeding handler on the same service publishes
  through the same detector.
- **HS6** the `IO` bridge handler publishes through the same path.

No assertion reads a wall-clock reading. A bounded wait is a round count of harness-clock zero-delay yields, so
a hang is reported as an unmet bound rather than waited out; a missed drain is caught by the same round bound.
-/

open LeanIn
open LeanIn.Async

private def showBytes (b : ByteArray) : String :=
  match String.fromUTF8? b with
  | some s => s
  | none => s!"<{b.size} bytes>"

private def showList (bs : List ByteArray) : String :=
  "[" ++ String.intercalate "," (bs.map showBytes) ++ "]"

private def faultName {ε : Type} : Service.Fault ε → String
  | .handler _ => "handler"
  | .publish _ => "publish"

private def liftA {α : Type} (a : LeanIn.Task.Async α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync a

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def newTask (α : Type) : IO (LeanIn.Task.Task α) := do
  let cell ← LeanIn.Task.Join.new (α := α)
  let token ← LeanIn.Task.Cancel.new
  return ⟨cell, token⟩

private def finished {α : Type} (h : LeanIn.Task.Task α) : IO Bool := do
  return (← LeanIn.Task.Join.value? h.cell).isSome

private def resolveTask {α : Type} (e : Runtime.Executor 256) (h : LeanIn.Task.Task α) (v : α) : IO Unit :=
  LeanIn.Task.Join.resolve h.cell (Runtime.sharedPush e) v

/-- A harness-clock yield: zero delay, so the driver advances one instant without reading a clock. Used to give
spawned computations a deterministic scheduling turn. -/
private def yield0 (clock : Runtime.Clock) : LeanIn.Task.EAsync IO.Error Unit :=
  LeanIn.Task.EAsync.ofAsync (clock.sleep 0)

/-- Wait for a handle up to `rounds` harness-clock turns. `false` is the unmet bound, reported rather than
waited out. -/
private partial def awaitWithin (clock : Runtime.Clock) (h : LeanIn.Task.Task Unit) (rounds : Nat) :
    LeanIn.Task.EAsync IO.Error Bool := do
  if ← liftIO (finished h) then return true
  else if rounds == 0 then return false
  else do
    let _ : Unit ← yield0 clock
    awaitWithin clock h (rounds - 1)

/-- Wait for a predicate to hold, up to `rounds` harness-clock turns. -/
private partial def waitFor (clock : Runtime.Clock) (p : IO Bool) (rounds : Nat) :
    LeanIn.Task.EAsync IO.Error Bool := do
  if ← liftIO p then return true
  else if rounds == 0 then return false
  else do
    let _ : Unit ← yield0 clock
    waitFor clock p (rounds - 1)

-- ===================== handlers =====================

async def hs1Handler (u : Unit) (clock : Runtime.Clock) (delay : Std.Time.Millisecond.Offset)
    (payload : ByteArray) : ByteArray := do
  let _slept : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule delay)
  return payload ++ "!".toUTF8

async def hs2Handler (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (gate : LeanIn.Task.Task Unit)
    (payload : ByteArray) : ByteArray := do
  let _gate : Unit := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await gate))
  return payload ++ "!".toUTF8

async def hs3Handler (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (stop : LeanIn.Task.Task Unit)
    (payload : ByteArray) : ByteArray := do
  let _stop : Unit := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await stop))
  return payload ++ "!".toUTF8

async def hs4Handler (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit) (reply : LeanIn.Task.Task ByteArray)
    (payload : ByteArray) : ByteArray := do
  let answer : ByteArray := await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await reply))
  return payload ++ answer

async def hs5Handler (u : Unit) (payload : ByteArray) : ByteArray := do
  if payload == "fail".toUTF8 then
    throw (IO.userError "handler-service: sentinel failure")
  else
    return payload ++ "!".toUTF8

-- ===================== HS1 =====================

/-- The HS1 driver program: accept the request, drain the service, and report the outstanding count. -/
async def hs1Prog (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (svc : Service.Service ByteArray ByteArray IO.Error) : Nat := do
  let acc : Service.AcceptResult := await (LeanIn.Async.awaitOp push (Service.accept svc "req".toUTF8))
  match acc with
  | .accepted _ => pure ()
  | .full => throw (IO.userError "HS1: the accept was refused; the dispatch queue is full")
  | .closed => throw (IO.userError "HS1: the accept was refused")
  await (LeanIn.Async.awaitOp push (Service.drain svc))
  let outstanding : Nat :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (Service.outstanding svc)))
  return outstanding

/-- A handler awaits a timer and returns its answer; the service publishes it. -/
private def runHs1 : IO Bool := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let published ← IO.mkRef ([] : List ByteArray)
  let faults ← IO.mkRef ([] : List String)
  let handler : Service.Handler ByteArray ByteArray :=
    Service.Handler.machine (fun _push acc done => hs1Handler.run () clock 5 acc.payload.payload done)
  let publish : ByteArray → LeanIn.Task.EAsync IO.Error Unit := fun res =>
    LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (published.modify (· ++ [res])))
  let svc ← Service.new handler publish (fun f => faults.modify (· ++ [faultName f])) (Runtime.sharedPush e) 4
  match ← Runtime.runVirtual hc e (hs1Prog () (Runtime.sharedPush e) svc) with
  | .error err =>
      IO.eprintln s!"HS1 driver failed: {err}"
      return false
  | .ok outstanding =>
      let instant ← hc.now
      let log ← published.get
      let faultLog ← faults.get
      let ok := log == ["req!".toUTF8] && instant == 5_000_000 && outstanding == 0 && faultLog.isEmpty
      IO.println s!"HS1|published={showList log}|at={instant}|outstanding={outstanding}|faults={faultLog.length}"
      return ok

-- ===================== HS2 =====================

/-- A held handler keeps drain pending; releasing it starts the publication, which keeps drain pending until its
own gate opens. -/
private def runHs2 : IO Bool := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let gate ← newTask Unit
  let pubGate ← newTask Unit
  let publishStarted ← IO.mkRef false
  let published ← IO.mkRef ([] : List ByteArray)
  let faults ← IO.mkRef ([] : List String)
  let handler : Service.Handler ByteArray ByteArray :=
    Service.Handler.machine (fun push acc done => hs2Handler.run () push gate acc.payload.payload done)
  let publish : ByteArray → LeanIn.Task.EAsync IO.Error Unit := fun res =>
    LeanIn.Task.EAsync.ofAsync do
      LeanIn.Task.Async.ofIO (publishStarted.set true)
      let _ ← LeanIn.Task.Async.await pubGate
      LeanIn.Task.Async.ofIO (published.modify (· ++ [res]))
  let svc ← Service.new handler publish (fun f => faults.modify (· ++ [faultName f])) (Runtime.sharedPush e) 4
  let prog : LeanIn.Task.EAsync IO.Error (Nat × Bool × Bool × Nat × Bool × Bool × List ByteArray × Nat) := do
    let acc ← liftA (Service.accept svc "hold".toUTF8)
    let _entry ← match acc with
      | .accepted entry => pure entry
      | .full => throw (IO.userError "HS2: the accept was refused; the dispatch queue is full")
      | .closed => throw (IO.userError "HS2: the accept was refused")
    let drainHandle ← liftA (LeanIn.Task.Async.spawn (Service.drain svc))
    let _ : Unit ← yield0 clock
    let pending1 ← liftIO (Service.outstanding svc)
    let drainEarly ← liftIO (finished drainHandle)
    liftIO (resolveTask e gate ())
    let publicationStarted ← waitFor clock (do return ← publishStarted.get) 64
    let pending2 ← liftIO (Service.outstanding svc)
    let drainMid ← liftIO (finished drainHandle)
    liftIO (resolveTask e pubGate ())
    let drained ← awaitWithin clock drainHandle 64
    let log ← liftIO published.get
    let pending3 ← liftIO (Service.outstanding svc)
    return (pending1, drainEarly, publicationStarted, pending2, drainMid, drained, log, pending3)
  match ← Runtime.runVirtual hc e prog with
  | .error err =>
      IO.eprintln s!"HS2 driver failed: {err}"
      return false
  | .ok (pending1, drainEarly, publicationStarted, pending2, drainMid, drained, log, pending3) =>
      let faultLog ← faults.get
      let ok := pending1 == 1 && !drainEarly && publicationStarted && pending2 == 1 && !drainMid &&
        drained && log == ["hold!".toUTF8] && pending3 == 0 && faultLog.isEmpty
      IO.println s!"HS2|pendingHeld={pending1}|drainEarly={drainEarly}|publishStarted={publicationStarted}|\
        pendingPublishing={pending2}|drainWhilePublishing={drainMid}|drained={drained}|published={showList log}|\
        outstanding={pending3}|faults={faultLog.length}"
      return ok

-- ===================== HS3 =====================

/-- A cancelled handler is retired and its entry settled without an answer; a non-cancelled control on the same
shape publishes through the same detector. -/
private def runHs3 : IO Bool := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let retiredCancel ← newTask Unit
  let retiredControl ← newTask Unit
  let published ← IO.mkRef ([] : List ByteArray)
  let faults ← IO.mkRef ([] : List String)
  let mkHandler (retired : LeanIn.Task.Task Unit) : Service.Handler ByteArray ByteArray :=
    Service.Handler.machine (fun push acc done =>
      hs3Handler.run () push acc.payload.stop acc.payload.payload
        { done := fun v => do
            LeanIn.Task.Join.resolve retired.cell push ()
            done.done v
          fail := fun err => do
            LeanIn.Task.Join.resolve retired.cell push ()
            done.fail err })
  let mkService (retired : LeanIn.Task.Task Unit) : IO (Service.Service ByteArray ByteArray IO.Error) :=
    Service.new (mkHandler retired)
      (fun res => LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (published.modify (· ++ [res]))))
      (fun f => faults.modify (· ++ [faultName f])) (Runtime.sharedPush e) 4
  let cancelSvc ← mkService retiredCancel
  let controlSvc ← mkService retiredControl
  let prog : LeanIn.Task.EAsync IO.Error
      (Bool × Bool × List ByteArray × Nat × Bool × List ByteArray × Nat × Nat) := do
    -- the cancelled arm
    let acc ← liftA (Service.accept cancelSvc "cancel".toUTF8)
    let entry ← match acc with
      | .accepted entry => pure entry
      | .full => throw (IO.userError "HS3: the accept was refused; the dispatch queue is full")
      | .closed => throw (IO.userError "HS3: the accept was refused")
    let _ : Unit ← yield0 clock
    let canceled ← liftIO (Service.Entry.cancel cancelSvc entry)
    let retiredOk ← awaitWithin clock retiredCancel 64
    liftA (Service.drain cancelSvc)
    let publishedCanceled ← liftIO published.get
    let pendingCanceled ← liftIO (Service.outstanding cancelSvc)
    -- the affirmative control: the same handler, not cancelled, releases on its stop handle and publishes
    let acc2 ← liftA (Service.accept controlSvc "control".toUTF8)
    let entry2 ← match acc2 with
      | .accepted entry => pure entry
      | .full => throw (IO.userError "HS3: the control accept was refused; the dispatch queue is full")
      | .closed => throw (IO.userError "HS3: the control accept was refused")
    let _ : Unit ← yield0 clock
    liftIO (LeanIn.Task.Join.resolve entry2.stop.cell (Runtime.sharedPush e) ())
    let retiredControlOk ← awaitWithin clock retiredControl 64
    liftA (Service.drain controlSvc)
    let publishedControl ← liftIO published.get
    let pendingControl ← liftIO (Service.outstanding controlSvc)
    let instant ← liftIO hc.now
    return (canceled, retiredOk, publishedCanceled, pendingCanceled,
            retiredControlOk, publishedControl, pendingControl, instant)
  match ← Runtime.runVirtual hc e prog with
  | .error err =>
      IO.eprintln s!"HS3 driver failed: {err}"
      return false
  | .ok (canceled, retiredOk, publishedCanceled, pendingCanceled,
         retiredControlOk, publishedControl, pendingControl, instant) =>
      let faultLog ← faults.get
      let ok := canceled && retiredOk && publishedCanceled.isEmpty && pendingCanceled == 0 &&
        retiredControlOk && publishedControl == ["control!".toUTF8] && pendingControl == 0 &&
        instant == 0 && faultLog.isEmpty
      IO.println s!"HS3|canceled={canceled}|retired={retiredOk}|publishedCanceled={showList publishedCanceled}|\
        pendingCanceled={pendingCanceled}|retiredControl={retiredControlOk}|\
        publishedControl={showList publishedControl}|pendingControl={pendingControl}|at={instant}|\
        faults={faultLog.length}"
      return ok

-- ===================== HS4 =====================

/-- The request the request/reply scenario accepts: the payload and the handle the reply arrives on. -/
structure RrReq where
  payload : ByteArray
  reply : LeanIn.Task.Task ByteArray

/-- The HS4 driver program: accept, yield one harness-clock turn, resolve the reply, drain, and report the
publication log and outstanding count. -/
async def hs4Prog (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (svc : Service.Service RrReq ByteArray IO.Error) (clock : Runtime.Clock)
    (reply : LeanIn.Task.Task ByteArray) (published : IO.Ref (List ByteArray)) :
    List ByteArray × Nat := do
  let req : RrReq := { payload := "req-".toUTF8, reply := reply }
  let acc : Service.AcceptResult := await (LeanIn.Async.awaitOp push (Service.accept svc req))
  match acc with
  | .accepted _ => pure ()
  | .full => throw (IO.userError "HS4: the accept was refused; the dispatch queue is full")
  | .closed => throw (IO.userError "HS4: the accept was refused")
  let _turn : Unit :=
    await (LeanIn.Runtime.Io.sleepRaw clock.schedule (0 : Std.Time.Millisecond.Offset))
  LeanIn.Task.Join.resolve reply.cell push "pong".toUTF8
  await (LeanIn.Async.awaitOp push (Service.drain svc))
  let log : List ByteArray :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO published.get))
  let pending : Nat :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (Service.outstanding svc)))
  return (log, pending)

/-- A handler awaits a request/reply-shaped operation and uses the response. -/
private def runHs4 : IO Bool := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let reply ← newTask ByteArray
  let published ← IO.mkRef ([] : List ByteArray)
  let faults ← IO.mkRef ([] : List String)
  let handler : Service.Handler RrReq ByteArray :=
    Service.Handler.machine (fun push acc done =>
      hs4Handler.run () push acc.payload.payload.reply acc.payload.payload.payload done)
  let svc ← (Service.new handler
    (fun res => LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (published.modify (· ++ [res]))))
    (fun f => faults.modify (· ++ [faultName f])) (Runtime.sharedPush e) 4 :
      IO (Service.Service RrReq ByteArray IO.Error))
  match ← Runtime.runVirtual hc e
      (hs4Prog () (Runtime.sharedPush e) svc clock reply published) with
  | .error err =>
      IO.eprintln s!"HS4 driver failed: {err}"
      return false
  | .ok (log, pending) =>
      let faultLog ← faults.get
      let ok := log == ["req-pong".toUTF8] && pending == 0 && faultLog.isEmpty
      IO.println s!"HS4|published={showList log}|outstanding={pending}|faults={faultLog.length}"
      return ok

-- ===================== HS5 =====================

/-- The HS5 driver program: accept the failing and succeeding requests, drain, and report the publication
log, fault log, and outstanding count. -/
async def hs5Prog (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (svc : Service.Service ByteArray ByteArray IO.Error)
    (published : IO.Ref (List ByteArray)) (faults : IO.Ref (List String)) :
    List ByteArray × List String × Nat := do
  let accF : Service.AcceptResult := await (LeanIn.Async.awaitOp push (Service.accept svc "fail".toUTF8))
  match accF with
  | .accepted _ => pure ()
  | .full => throw (IO.userError "HS5: the failing accept was refused; the dispatch queue is full")
  | .closed => throw (IO.userError "HS5: the failing accept was refused")
  let accO : Service.AcceptResult := await (LeanIn.Async.awaitOp push (Service.accept svc "ok".toUTF8))
  match accO with
  | .accepted _ => pure ()
  | .full => throw (IO.userError "HS5: the succeeding accept was refused; the dispatch queue is full")
  | .closed => throw (IO.userError "HS5: the succeeding accept was refused")
  await (LeanIn.Async.awaitOp push (Service.drain svc))
  let log : List ByteArray :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO published.get))
  let faultLog : List String :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO faults.get))
  let pending : Nat :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (Service.outstanding svc)))
  return (log, faultLog, pending)

/-- A failing handler reports on the fault channel and publishes nothing; a succeeding handler on the same
service publishes through the same detector. -/
private def runHs5 : IO Bool := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let published ← IO.mkRef ([] : List ByteArray)
  let faults ← IO.mkRef ([] : List String)
  let handler : Service.Handler ByteArray ByteArray :=
    Service.Handler.machine (fun _push acc done => hs5Handler.run () acc.payload.payload done)
  let svc ← (Service.new handler
    (fun res => LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (published.modify (· ++ [res]))))
    (fun f => faults.modify (· ++ [faultName f])) (Runtime.sharedPush e) 4 :
      IO (Service.Service ByteArray ByteArray IO.Error))
  match ← Runtime.runVirtual hc e
      (hs5Prog () (Runtime.sharedPush e) svc published faults) with
  | .error err =>
      IO.eprintln s!"HS5 driver failed: {err}"
      return false
  | .ok (log, faultLog, pending) =>
      let ok := log == ["ok!".toUTF8] && faultLog == ["handler"] && pending == 0
      IO.println s!"HS5|published={showList log}|faults={faultLog}|outstanding={pending}"
      return ok

-- ===================== HS6 =====================

/-- The `IO` bridge handler publishes through the same path as a machine. -/
private def runHs6 : IO Bool := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let published ← IO.mkRef ([] : List ByteArray)
  let faults ← IO.mkRef ([] : List String)
  let handler : Service.Handler ByteArray ByteArray :=
    Service.Handler.io (fun acc => return acc.payload.payload ++ "!".toUTF8)
  let svc ← (Service.new handler
    (fun res => LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (published.modify (· ++ [res]))))
    (fun f => faults.modify (· ++ [faultName f])) (Runtime.sharedPush e) 4 :
      IO (Service.Service ByteArray ByteArray IO.Error))
  let prog : LeanIn.Task.EAsync IO.Error (List ByteArray × List String × Nat) := do
    let acc ← liftA (Service.accept svc "io".toUTF8)
    let _entry ← match acc with
      | .accepted entry => pure entry
      | .full => throw (IO.userError "HS6: the accept was refused; the dispatch queue is full")
      | .closed => throw (IO.userError "HS6: the accept was refused")
    liftA (Service.drain svc)
    let log ← liftIO published.get
    let faultLog ← liftIO faults.get
    let pending ← liftIO (Service.outstanding svc)
    return (log, faultLog, pending)
  match ← Runtime.runVirtual hc e prog with
  | .error err =>
      IO.eprintln s!"HS6 driver failed: {err}"
      return false
  | .ok (log, faultLog, pending) =>
      let ok := log == ["io!".toUTF8] && faultLog.isEmpty && pending == 0
      IO.println s!"HS6|published={showList log}|faults={faultLog.length}|outstanding={pending}"
      return ok

-- ===================== HS7 =====================

/-- A full dispatch queue is a typed refusal and the refused unit is rolled back: three accepts against capacity
2 in one driver step yield two accepted and one `full`, with exactly two units outstanding. -/
private def runHs7 : IO Bool := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let published ← IO.mkRef ([] : List ByteArray)
  let faults ← IO.mkRef ([] : List String)
  let handler : Service.Handler ByteArray ByteArray :=
    Service.Handler.io (fun acc => return acc.payload.payload ++ "!".toUTF8)
  let svc ← (Service.new handler
    (fun res => LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (published.modify (· ++ [res]))))
    (fun f => faults.modify (· ++ [faultName f])) (Runtime.sharedPush e) 2 :
      IO (Service.Service ByteArray ByteArray IO.Error))
  let prog : LeanIn.Task.EAsync IO.Error (Nat × Nat × Nat × Nat × Bool × Bool × Bool × Nat) := do
    let a ← liftA (Service.accept svc "a".toUTF8)
    let b ← liftA (Service.accept svc "b".toUTF8)
    let c ← liftA (Service.accept svc "c".toUTF8)
    let acceptedCount :=
      (match a with | .accepted _ => 1 | _ => 0) +
      (match b with | .accepted _ => 1 | _ => 0)
    let fullCount := match c with | .full => 1 | _ => 0
    let pendingBefore ← liftIO (Service.outstanding svc)
    liftA (Service.drain svc)
    let log ← liftIO published.get
    let pendingAfter ← liftIO (Service.outstanding svc)
    let has (needle : ByteArray) := log.contains needle
    return (acceptedCount, fullCount, pendingBefore, log.length,
            has "a!".toUTF8, has "b!".toUTF8, has "c!".toUTF8, pendingAfter)
  match ← Runtime.runVirtual hc e prog with
  | .error err =>
      IO.eprintln s!"HS7 driver failed: {err}"
      return false
  | .ok (acceptedCount, fullCount, pendingBefore, publishedCount,
         hasA, hasB, hasC, pendingAfter) =>
      let faultLog ← faults.get
      let ok := acceptedCount == 2 && fullCount == 1 && pendingBefore == 2 && publishedCount == 2 &&
        hasA && hasB && !hasC && pendingAfter == 0 && faultLog.isEmpty
      IO.println s!"HS7|accepted={acceptedCount}|full={fullCount}|pendingBefore={pendingBefore}|\
        published={publishedCount}|hasA={hasA}|hasB={hasB}|hasC={hasC}|outstanding={pendingAfter}|\
        faults={faultLog.length}"
      return ok

public def main (args : List String) : IO UInt32 := do
  let selected (name : String) : Bool := args.isEmpty || args.contains name
  let mut outcome := true
  let mut ran : List String := []
  if selected "hs1" then
    let ok ← runHs1
    outcome := outcome && ok
    ran := ran ++ ["hs1"]
  if selected "hs2" then
    let ok ← runHs2
    outcome := outcome && ok
    ran := ran ++ ["hs2"]
  if selected "hs3" then
    let ok ← runHs3
    outcome := outcome && ok
    ran := ran ++ ["hs3"]
  if selected "hs4" then
    let ok ← runHs4
    outcome := outcome && ok
    ran := ran ++ ["hs4"]
  if selected "hs5" then
    let ok ← runHs5
    outcome := outcome && ok
    ran := ran ++ ["hs5"]
  if selected "hs6" then
    let ok ← runHs6
    outcome := outcome && ok
    ran := ran ++ ["hs6"]
  if selected "hs7" then
    let ok ← runHs7
    outcome := outcome && ok
    ran := ran ++ ["hs7"]
  Runtime.Io.stop
  IO.println s!"handler-service|ran={String.intercalate "," ran}|ok={outcome}"
  if outcome then
    IO.println "handler-service: all selected acceptance behaviours observed"
    return 0
  else
    IO.eprintln "handler-service: an acceptance behaviour was not observed"
    return 1
