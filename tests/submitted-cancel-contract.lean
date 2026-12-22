module

import LeanIn
import LeanIn.Net.Udp

/-!
# Submitted/select-owner cancel lifecycle contract driver

Standalone linked driver for `tests/submitted-cancel-contract.md`. Compiled from stdin by
`tests/submitted-cancel-contract.sh` against the built tree, linked through the tree's static archives, and
printing the baseline header `submitted-cancel-contract driver` followed by one record or one setup-failure
marker for the selected scenario SCC1–SCC6.
-/

open LeanIn
open LeanIn.Net
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl
open LeanIn.Sched
open LeanIn.Task

namespace SubmittedCancelContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def netKind : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

private def optText {α : Type} (f : α → String) : Option α → String
  | some v => s!"some:{f v}"
  | none => "none"

private def refusalText : OwnerArmRefusal → String
  | .noOwnerCapability op => s!"noOwnerCapability:{op}"
  | .noLaneIdentity op => s!"noLaneIdentity:{op}"
  | .ownerCapabilityMismatch op firing => s!"ownerCapabilityMismatch:{op}:{firing}"
  | .wrongLane op firing owner => s!"wrongLane:{op}:{firing}:{owner}"
  | .noOwnerRoute op => s!"noOwnerRoute:{op}"
  | .foreignSubmitted op firing owner => s!"foreignSubmitted:{op}:{firing}:{owner}"
  | .spentSubmitted op => s!"spentSubmitted:{op}"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def errorKindText (e : Runtime.PinnedServeFailure) : String :=
  match e with
  | .refused .nonOwner => "refused:nonOwner"
  | .refused .unregisteredThread => "refused:unregisteredThread"
  | .refused .stoppedLane => "refused:stoppedLane"
  | .failed cause => s!"failed:{errorText cause}"

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (keys : List String) : IO Rec := do
  pure { m := ← Std.Mutex.new (keys.map fun k => (k, "0")) }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  r.m.atomically do
    set ((k, oneLine v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do
    return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => pure v
  | none => throw (IO.userError s!"submitted-cancel-contract: record field {k} is undeclared")

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def aIO {α : Type} (act : IO α) : Task.Async α := Task.Async.ofIO act

private def aBase {α : Type} (act : BaseIO α) : Task.Async α :=
  Task.Async.ofIO (liftM act)

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def eBase {α : Type} (act : BaseIO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

private def netCapture {α : Type} (a : Task.EAsync LeanIn.Net.Error α) :
    Task.Async (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def armCapture {α : Type} (a : Task.EAsync OwnerArmRefusal α) :
    Task.EAsync IO.Error (Except OwnerArmRefusal α) :=
  Task.EAsync.ofAsync ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def asAsync {ε α : Type} (a : Task.EAsync ε α) : Task.Async (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def joinAwait {α : Type} (cell : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some v => k v ctx
    | none => Task.Join.onReady cell ctx k⟩

private def resolveJoin {α : Type} (cell : Task.Join α) (v : α) : Task.Async Unit := do
  let push ← Task.Async.push
  aIO (Task.Join.resolve cell push v)

private def lanePush {cap : Nat} (e : Runtime.Executor cap) (worker : Nat) :
    Task.Item → BaseIO Unit :=
  fun it => do
    let _ ← Sched.Executor.tryPushPinnedRaw e worker (Task.Item.sendable it).val
    pure ()

private def scopedCtx {α : Type} (modify : Task.Ctx → Task.Ctx) (a : Task.Async α) :
    Task.Async α :=
  ⟨fun k ctx => a.step (fun v _ => k v ctx) (modify ctx)⟩

private def runWithCtxVal {α : Type} (ctx : Task.Ctx) (a : Task.Async α) : IO (Option α) := do
  let cell ← Std.Mutex.new (none : Option α)
  a.step (fun v _ => cell.atomically do set (some v)) ctx
  cell.atomically do get

private def runOnLaneE {cap : Nat} {α : Type} (e : Runtime.Executor cap) (lane : Nat)
    (a : Task.Async α) : Task.Async (Except IO.Error α) := do
  let cell ← aIO (Task.Join.new : IO (Task.Join (Except IO.Error α)))
  let cancel ← aIO Task.Cancel.new
  let item := Task.Item.ofIndexed (some cancel) (fun i =>
    try
      Runtime.fired cancel e
        (show Task.EAsync IO.Error α from
          ⟨fun k ctx => a.step (fun v ctx' => k (.ok v) ctx') ctx⟩)
        (fun v _ => Task.Join.resolveFirst cell (lanePush e 0) v) i
    catch err =>
      Task.Join.resolveFirst cell (lanePush e 0) (.error err))
  match ← aIO (Sched.Executor.tryPushPinnedRaw e lane (Task.Item.sendable item).val) with
  | .accepted => pure ()
  | .refused => pure ()
  let waitCancel ← aIO Task.Cancel.new
  Task.Async.await (show Task.Task (Except IO.Error α) from ⟨cell, waitCancel⟩)

private def yieldOnce : Task.Async Unit := do
  let cell ← aIO (Task.Join.new : IO (Task.Join Unit))
  let _ ← Task.Async.spawn (show Task.Async Unit from do
    let push ← Task.Async.push
    aIO (Task.Join.resolveFirst cell push ()))
  joinAwait cell

private def netEventText : Except LeanIn.Net.Error Runtime.PinnedConnEvent → String
  | .ok (.readable bytes) => s!"readable:{bytes.size}"
  | .ok .peerClose => "peerClose"
  | .ok .peerReset => "peerReset"
  | .error .cancelled => "cancelled"
  | .error e => s!"error:{netKind e}"

private def armUnitText : Except OwnerArmRefusal Unit → String
  | .ok () => "ok"
  | .error e => s!"err:{refusalText e}"

private def armResultText {α : Type} : Except OwnerArmRefusal α → String
  | .ok _ => "ok"
  | .error e => s!"err:{refusalText e}"

private def selText : Except OwnerArmRefusal String → String
  | .ok v => s!"ok:{v}"
  | .error e => s!"err:{refusalText e}"

private def refusalStringOf {α : Type} (r : Except IO.Error (Except OwnerArmRefusal α)) : String :=
  match r with
  | .ok (.ok _) => "ok"
  | .ok (.error e) => s!"err:{refusalText e}"
  | .error e => s!"ioerr:{errorText e}"

private def readyText : OwnerReady → String
  | .work => "work"
  | .sealed => "sealed"
  | .closed => "closed"

private def phaseText : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def natListText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

private structure Latch where
  state : Std.Mutex Bool
  cv : Std.Condvar

private def Latch.new : IO Latch := do
  pure { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit := do
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit := do
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

-- =====================================================================================================
-- SCC5 — Shutdown teardown of an unconsumed submitted readEvent does not make a foreign owner-only push
-- =====================================================================================================

private def scc5Keys : List String := [
  "AnnounceCalls", "BodyRuns", "Route", "Armed", "Early", "ReadStep", "Serve", "Loop"]

private def runSCC5 : IO UInt32 := do
  let r ← Rec.new scc5Keys
  let announceCalls ← Std.Mutex.new (0 : Nat)
  let bodyRuns ← Std.Mutex.new (0 : Nat)
  try
    let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
    let hooks ← Runtime.Hooks.new
    let mut loopText := "ok"
    try
      Runtime.withCarrierLoop fun lp => do
        let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
          announceCalls.atomically do modify (fun n => n + 1)
          let calls ← announceCalls.atomically do get
          r.put "AnnounceCalls" (natText calls)
          say s!"scc5|ready={addrText addr}"
        let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
          Runtime.PinnedConn.liftIO (α := Unit) (bodyRuns.atomically do modify (fun n => n + 1))
          let runs ← Runtime.PinnedConn.liftIO (α := Nat)
            (show IO Nat from bodyRuns.atomically do get)
          Runtime.PinnedConn.liftIO (α := Unit) (r.put "BodyRuns" (natText runs))
          Runtime.PinnedConn.liftIO (α := Unit) (say s!"scc5|stage|bodyRuns={runs}")
          let routeRes ← (Runtime.PinnedConn.route pc).run (fun pc' => do
            let armed ← eIO (Task.Join.new : IO (Task.Join Unit))
            let readWitness ← eIO (Std.Mutex.new (false : Bool))
            let early ← eIO (Std.Mutex.new (false : Bool))
            let readOp : Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
              ⟨fun k ctx => do
                (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64))).step
                  (fun res ctx' => do
                    early.atomically do set true
                    k res ctx') ctx
                readWitness.atomically do set true
                let _ ← Task.Join.resolveFirst? armed ctx.resume ()
                pure ()⟩
            let sRes ← armCapture (Runtime.Submitted.start readOp)
            let armedText := match sRes with
              | .ok _ => "yes"
              | .error err => s!"refused:{refusalText err}"
            eIO (r.put "Armed" armedText)
            let _ ← eAsync (joinAwait armed)
            let witnessNow ← eIO (readWitness.atomically do get)
            let earlyNow ← eIO (early.atomically do get)
            let witnessText := boolText witnessNow
            let earlyText := boolText earlyNow
            eIO (r.put "Early" earlyText)
            eIO (r.put "ReadStep" witnessText)
            eIO (say s!"scc5|stage|armed={armedText}|early={earlyText}|readStep={witnessText}")
            pure ())
          let routeText := match routeRes with
            | .ok () => "ok"
            | .error err => s!"error:{errorText err}"
          Runtime.PinnedConn.liftIO (α := Unit) (r.put "Route" routeText)
          Runtime.PinnedConn.liftIO (α := Unit) (say s!"scc5|stage|route={routeText}")
          pure ()
        let serveRes ← Runtime.servePinned lp e hooks (Runtime.loopback 0) (some 1) announce body
        let serveText := match serveRes with
          | .ok () => "ok"
          | .error err => errorKindText err
        r.put "Serve" serveText
        say s!"scc5|stage|serve={serveText}"
    catch err =>
      loopText := s!"error:{errorText err}"
    r.put "Loop" loopText
    say (← r.line "record:submittedcancel|case=SCC5" scc5Keys)
    return 0
  catch err =>
    say s!"record:submittedcancel|case=SCC5|setupError={errorKind err}:{errorText err}"
    return 2

-- =====================================================================================================
-- SCC6 — Stop-drain delivery of a parked select waiter over a submitted pending read
-- =====================================================================================================

private def scc6Keys : List String := [
  "PreWitness", "PreWc", "PrePend", "PreCont", "PreResult",
  "PostResult", "PostCont", "PostWorker", "PostWc", "PostPend", "Join"]

private def readEventResultText : Except LeanIn.Net.Error Runtime.PinnedConnEvent → String
  | .ok (.readable _) => "readable"
  | .ok .peerClose => "peerClose"
  | .ok .peerReset => "peerReset"
  | .error .closed => "closed"
  | .error .cancelled => "cancelled"
  | .error err => s!"error:{netKind err}"

private def selectResultText : Except OwnerArmRefusal String → String
  | .ok v => s!"ok:{v}"
  | .error err => s!"err:{refusalText err}"

private def connectCapture {cap : Nat} {α : Type} (e : Runtime.Executor cap)
    (addr : Std.Net.SocketAddress)
    (body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error α)) :
    Task.EAsync IO.Error (Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit α)) :=
  ⟨fun k ctx => (Runtime.connectPinned e addr (5000 : UInt32) body).step
      (fun r ctx' => k (.ok r) ctx') ctx⟩

private def runSCC6 (portText : String) : IO UInt32 := do
  let r ← Rec.new scc6Keys
  try
    let port := (portText.toNat?.getD 0).toUInt16
    let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
    let carriers ← Runtime.startCarriers e 1
    let ready ← Latch.new
    let resultCell ← (Task.Join.new : IO (Task.Join (Except OwnerArmRefusal String)))
    let slotHolder ← Std.Mutex.new
      (none : Option (Runtime.Submitted (Except LeanIn.Net.Error Runtime.PinnedConnEvent)))
    let hcHolder ← Std.Mutex.new (none : Option Runtime.HarnessClock)
    let contCell ← Std.Mutex.new (0 : Nat)
    let workerCell ← Std.Mutex.new (999 : Nat)
    let addr := Runtime.loopback port
    let actor : Task.EAsync IO.Error Unit := do
      let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
        let routeRes ← (Runtime.PinnedConn.route pc).run (fun pc' => do
          let hc ← eIO Runtime.HarnessClock.new
          eIO (hcHolder.atomically do set (some hc))
          let baseClock := Runtime.HarnessClock.clock hc
          let armedJoin ← eIO (Task.Join.new : IO (Task.Join Unit))
          let clock : Runtime.Clock :=
            { baseClock with
              scheduleCancel := fun d cancel fire onCancel => do
                let retire ← baseClock.scheduleCancel d cancel fire onCancel
                let _ ← Task.Join.resolveFirst? armedJoin (Runtime.sharedPush e) ()
                pure retire }
          let readArmed ← eIO (Task.Join.new : IO (Task.Join Unit))
          let readWitness ← eIO (Std.Mutex.new (false : Bool))
          let early ← eIO (Std.Mutex.new (false : Bool))
          let readOp : Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
            ⟨fun k ctx => do
              (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64))).step
                (fun res ctx' => do
                  early.atomically do set true
                  k res ctx') ctx
              readWitness.atomically do set true
              let _ ← Task.Join.resolveFirst? readArmed ctx.resume ()
              pure ()⟩
          let sRes ← armCapture (Runtime.Submitted.start readOp)
          let sRead ← match sRes with
            | .ok s => pure s
            | .error err =>
                throw (.userError s!"SCC6 setup: Submitted.start refused: {refusalText err}")
          eIO (slotHolder.atomically do set (some sRead))
          let _ ← eAsync (joinAwait readArmed)
          let witnessNow ← eIO (readWitness.atomically do get)
          eIO (r.put "PreWitness" (boolText witnessNow))
          let earlyNow ← eIO (early.atomically do get)
          if earlyNow then
            throw (.userError "SCC6 setup: the submitted read settled before the select parked")
          let _ ← eAsync (Task.Async.spawn
            (show Task.Async (Except OwnerArmRefusal String) from do
              let res ← asAsync (Runtime.selectOwner
                (Runtime.SelectArm.submitted sRead readEventResultText)
                [Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer"])
              let lane? ← Task.Async.currentOwnerLane?
              let w := match lane? with | some (_, i) => i | none => 999
              let _ ← aIO (workerCell.atomically do set w)
              let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
              let _ ← aIO (Task.Join.resolveFirst? resultCell
                (fun (_ : Task.Item) => (pure () : BaseIO Unit)) res)
              pure res))
          let _ ← eAsync (joinAwait armedJoin)
          let preWc ← eIO (Runtime.Submitted.waiterCount sRead)
          let prePend ← eIO (Runtime.HarnessClock.pending hc)
          let preCont ← eIO (show IO Nat from contCell.atomically do get)
          let preResult ← eIO (Task.Join.value? resultCell)
          let preResultText :=
            match preResult with
            | some v => selectResultText v
            | none => "none"
          eIO do
            r.put "PreWc" (natText preWc)
            r.put "PrePend" (natText prePend)
            r.put "PreCont" (natText preCont)
            r.put "PreResult" preResultText
          eIO ready.signal
          let never ← eIO (Task.Join.new : IO (Task.Join Unit))
          let _ ← eAsync (joinAwait never)
          pure ())
        match routeRes with
        | .ok () => pure ()
        | .error err => throw (.userError s!"SCC6 route body failed: {errorText err}")
        pure (.ok ())
      let res ← connectCapture e addr body
      match res with
      | .ok (.done ()) => pure ()
      | .ok (.lost err) => throw err
      | .error _ => pure ()
    let _ ← Runtime.Spawn.spawnCallerLane e actor
    ready.wait
    let mut joinText := "ok"
    try
      Sched.Executor.stop e
      Runtime.Carriers.join carriers
    catch err =>
      joinText := s!"error:{errorText err}"
    let postResult ← Task.Join.value? resultCell
    let postResultText :=
      match postResult with
      | some v => selectResultText v
      | none => "none"
    let postCont ← contCell.atomically do get
    let postWorker ← workerCell.atomically do get
    let slotOpt ← slotHolder.atomically do get
    let postWc ← match slotOpt with
      | some sRead => Runtime.Submitted.waiterCount sRead
      | none => pure 999
    let hcOpt ← hcHolder.atomically do get
    let postPend ← match hcOpt with
      | some hc => Runtime.HarnessClock.pending hc
      | none => pure 999
    r.put "PostResult" postResultText
    r.put "PostCont" (natText postCont)
    r.put "PostWorker" (natText postWorker)
    r.put "PostWc" (natText postWc)
    r.put "PostPend" (natText postPend)
    r.put "Join" joinText
    say (← r.line "record:submittedcancel|case=SCC6" scc6Keys)
    return 0
  catch err =>
    say s!"record:submittedcancel|case=SCC6|setupError={errorKind err}:{errorText err}"
    return 2

-- =====================================================================================================
-- SCC1 — Pending op cancellation, withdrawal, first-wins/no-loss and later read
-- =====================================================================================================

private def scc1Keys : List String := [
  "FailureVoice", "StartA", "GateWaitA", "CancelA", "CancelWorkerA", "CancelTokenA",
  "GateWaitAfterA", "DrainA", "DrainWorkerA", "DrainTokenA", "RepeatCancelA", "RepeatDrainA",
  "Take1A", "Take2A", "LateOpRunsA", "SlotWcA",
  "CancelB", "DrainB", "RepeatCancelB", "RepeatDrainB", "Take1B", "Take2B", "OpRunsB",
  "StartC", "WitnessC", "EarlyC", "CancelC", "DrainC", "Take1C", "Take2C", "SendC",
  "LaterC", "RouteC", "JoinC"]

private def runSCC1 (portText : String) : IO UInt32 := do
  let r ← Rec.new scc1Keys
  try
    let port := (portText.toNat?.getD 0).toUInt16
    r.put "FailureVoice" "none"
    -- Episodes A and B: pure task-layer owner-lane program under a fresh single-worker executor.
    let hcAB ← Runtime.HarnessClock.new
    let eAB ← Sched.Executor.new LeanIn.Task.Item 256 1
    let program : Task.Async Unit := do
      -- (A) pending gated operation: cancellation withdraws the gate waiter, settles first-wins with 99,
      -- repeated cancel/drain are inert, take consumes once and the late gate resolve runs nothing.
      let gateA ← aIO (Task.Join.new : IO (Task.Join Unit))
      let armedA ← aIO (Task.Join.new : IO (Task.Join Unit))
      let opRunsA ← aIO (Std.Mutex.new (0 : Nat))
      let opA : Task.Async Nat := do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst armedA push ())
        let _ ← joinAwait gateA
        aIO (opRunsA.atomically do modify (fun n => n + 1))
        pure 41
      let startA ← Runtime.Submitted.start opA
      aIO (r.put "StartA" (armResultText startA))
      match startA with
      | .error _ => pure ()
      | .ok slotA => do
          let _ ← joinAwait armedA
          let gateWaitA ← aIO (Task.Join.waiterCount gateA)
          let cancelA ← Runtime.Submitted.cancel slotA 99
          let laneCA? ← Task.Async.currentOwnerLane?
          let cancelWorkerA := match laneCA? with | some (_, i) => i | none => 999
          let cancelTokenA := match laneCA? with
            | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken eAB)
            | none => false
          let gateWaitAfterA ← aIO (Task.Join.waiterCount gateA)
          let drainA ← Runtime.Submitted.drain slotA
          let laneDA? ← Task.Async.currentOwnerLane?
          let drainWorkerA := match laneDA? with | some (_, i) => i | none => 999
          let drainTokenA := match laneDA? with
            | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken eAB)
            | none => false
          let repeatCancelA ← Runtime.Submitted.cancel slotA 100
          let repeatDrainA ← Runtime.Submitted.drain slotA
          let take1A ← aIO (Runtime.Submitted.take? slotA)
          let take2A ← aIO (Runtime.Submitted.take? slotA)
          let _ ← resolveJoin gateA ()
          let _ ← yieldOnce
          let lateOpRunsA ← aIO (show IO Nat from opRunsA.atomically do get)
          let slotWcA ← aIO (Runtime.Submitted.waiterCount slotA)
          aIO do
            r.put "GateWaitA" (natText gateWaitA)
            r.put "CancelA" (armUnitText cancelA)
            r.put "CancelWorkerA" (natText cancelWorkerA)
            r.put "CancelTokenA" (boolText cancelTokenA)
            r.put "GateWaitAfterA" (natText gateWaitAfterA)
            r.put "DrainA" (armUnitText drainA)
            r.put "DrainWorkerA" (natText drainWorkerA)
            r.put "DrainTokenA" (boolText drainTokenA)
            r.put "RepeatCancelA" (armUnitText repeatCancelA)
            r.put "RepeatDrainA" (armUnitText repeatDrainA)
            r.put "Take1A" (optText natText take1A)
            r.put "Take2A" (optText natText take2A)
            r.put "LateOpRunsA" (natText lateOpRunsA)
            r.put "SlotWcA" (natText slotWcA)
      -- (B) operation completed before cancellation: the completed value wins and is retained unchanged.
      let witnessB ← aIO (Task.Join.new : IO (Task.Join Unit))
      let opRunsB ← aIO (Std.Mutex.new (0 : Nat))
      let opB : Task.Async Nat := do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessB push ())
        aIO (opRunsB.atomically do modify (fun n => n + 1))
        pure 7
      let startB ← Runtime.Submitted.start opB
      match startB with
      | .error err => aIO (r.put "CancelB" (s!"startRefused:{refusalText err}"))
      | .ok slotB => do
          let _ ← joinAwait witnessB
          let cancelB ← Runtime.Submitted.cancel slotB 88
          let drainB ← Runtime.Submitted.drain slotB
          let repeatCancelB ← Runtime.Submitted.cancel slotB 89
          let repeatDrainB ← Runtime.Submitted.drain slotB
          let take1B ← aIO (Runtime.Submitted.take? slotB)
          let take2B ← aIO (Runtime.Submitted.take? slotB)
          let opRunsBN ← aIO (show IO Nat from opRunsB.atomically do get)
          aIO do
            r.put "CancelB" (armUnitText cancelB)
            r.put "DrainB" (armUnitText drainB)
            r.put "RepeatCancelB" (armUnitText repeatCancelB)
            r.put "RepeatDrainB" (armUnitText repeatDrainB)
            r.put "Take1B" (optText natText take1B)
            r.put "Take2B" (optText natText take2B)
            r.put "OpRunsB" (natText opRunsBN)
    Runtime.runVirtual hcAB eAB program

    -- (C) pending PinnedConn.readEvent on a real one-carrier executor and owner-lane actor with a same-host
    -- loopback peer: cancel withdraws the Lean registration, a later direct read sees the peer's byte.
    let eC : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
    let carriers ← Runtime.startCarriers eC 1
    let done ← Latch.new
    let addr := Runtime.loopback port
    let actor : Task.EAsync IO.Error Unit := do
      let _ ← try
        let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
          let routeRes ← (Runtime.PinnedConn.route pc).run (fun pc' => do
            let armedC ← eIO (Task.Join.new : IO (Task.Join Unit))
            let readWitnessC ← eIO (Std.Mutex.new (false : Bool))
            let earlyC ← eIO (Std.Mutex.new (false : Bool))
            let readOp : Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
              ⟨fun k ctx => do
                (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64))).step
                  (fun res ctx' => do
                    earlyC.atomically do set true
                    k res ctx') ctx
                readWitnessC.atomically do set true
                let _ ← Task.Join.resolveFirst? armedC ctx.resume ()
                pure ()⟩
            let startC ← eAsync (Runtime.Submitted.start readOp)
            eIO (r.put "StartC" (armResultText startC))
            match startC with
            | .error _ => pure ()
            | .ok slotC => do
                let _ ← eAsync (joinAwait armedC)
                let witnessNow ← eIO (show IO Bool from readWitnessC.atomically do get)
                let earlyNow ← eIO (show IO Bool from earlyC.atomically do get)
                eIO do
                  r.put "WitnessC" (boolText witnessNow)
                  r.put "EarlyC" (boolText earlyNow)
                let cancelledVal : Except LeanIn.Net.Error Runtime.PinnedConnEvent :=
                  .error .cancelled
                let cancelC ← eAsync (Runtime.Submitted.cancel slotC cancelledVal)
                eIO (r.put "CancelC" (armUnitText cancelC))
                let drainC ← eAsync (Runtime.Submitted.drain slotC)
                eIO (r.put "DrainC" (armUnitText drainC))
                let take1C ← eIO (Runtime.Submitted.take? slotC)
                let take2C ← eIO (Runtime.Submitted.take? slotC)
                eIO do
                  r.put "Take1C" (optText netEventText take1C)
                  r.put "Take2C" (optText netEventText take2C)
                let sendC ← eAsync (Runtime.PinnedConn.sendAsync pc' "T".toUTF8)
                let sendCText := match sendC with
                  | .ok () => "ok"
                  | .error e => s!"err:{netKind e}"
                eIO (r.put "SendC" sendCText)
                let laterC ← eAsync (Runtime.PinnedConn.readEvent pc' (64 : UInt64))
                eIO (r.put "LaterC" (netEventText laterC))
                pure ())
          let routeText := match routeRes with
            | .ok () => "ok"
            | .error err => s!"error:{errorText err}"
          Runtime.PinnedConn.liftIO (α := Unit) (r.put "RouteC" routeText)
          match routeRes with
          | .ok () => pure ()
          | .error err => throw (.userError s!"SCC1 route body failed: {errorText err}")
          pure (.ok ())
        let res ← connectCapture eC addr body
        match res with
        | .ok (.done ()) => pure ()
        | .ok (.lost err) => throw err
        | .error _ => throw (.userError "SCC1 setup: connectPinned failed")
      catch err =>
        eIO (r.put "FailureVoice" (errorText err))
      let _ ← eIO done.signal
      pure ()
    let _ ← Runtime.Spawn.spawnCallerLane eC actor
    done.wait
    let mut joinText := "ok"
    try
      Sched.Executor.stop eC
      Runtime.Carriers.join carriers
    catch err =>
      joinText := s!"error:{errorText err}"
    r.put "JoinC" joinText
    say (← r.line "record:submittedcancel|case=SCC1" scc1Keys)
    return 0
  catch err =>
    say s!"record:submittedcancel|case=SCC1|setupError={errorKind err}:{errorText err}"
    return 2

-- =====================================================================================================
-- SCC2 — Mailbox owner await and parked selectOwner waiter settlement
-- =====================================================================================================

private def scc2Keys : List String := [
  "FailureVoice", "Join", "OwnerWorker", "OwnerTokenSame", "PreArmedA",
  "CancelA", "CancelWorkerA", "CancelTokenA", "DrainA", "DrainWorkerA", "DrainTokenA",
  "RepeatCancelA", "RepeatDrainA", "Take1A", "Take2A",
  "OfferControlA", "OfferDataA", "TurnControlA", "TurnDataA", "TurnPhaseA", "WakeRefusedA",
  "PostAwaitA", "PostOfferA", "PostTurnA",
  "PreArmedB", "PreWcB", "PrePendB", "PreContB", "CancelB", "DrainB", "PostPendB", "PostWcB",
  "WinnerB", "ContB", "ContWorkerB", "ContTokenB", "TakeB", "SpentRefusalB",
  "RepeatCancelB", "RepeatDrainB", "ContAfterB", "OfferDataB", "TurnDataB"]

private def scc2NewOwnerQueue (e : Runtime.Executor 256) (d c : Nat) :
    Task.EAsync IO.Error (Mpsc × WakeRegistration) := do
  let w ← eIO (SharedWake.new e 0)
  let att ← eIO (SharedWake.attach w)
  let reg ← match att with
    | .attached r => pure r
    | .refused _ => throw (.userError "SCC2 setup: SharedWake.attach refused")
  let q ← eIO (Mpsc.new d c)
  eIO (Mpsc.attachOwner q reg.target)
  pure (q, reg)

private def flushPinnedOwnerLane {cap : Nat} (e : Runtime.Executor cap) :
    Task.EAsync IO.Error Unit := do
  let cell ← eIO (Task.Join.new : IO (Task.Join Unit))
  let push ← eAsync Task.Async.push
  let item := Task.Item.ofAction (do
    let _ ← Task.Join.resolveFirst cell push ()
    pure ())
  let _ ← eBase (lanePush e 0 item)
  let _ ← eAsync (joinAwait cell)
  pure ()

private def scc2Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let hc ← eIO Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let lane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match lane? with | some (_, i) => i | none => 999
  let ownerTokenSame := match lane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  eIO do
    r.put "OwnerWorker" (natText ownerWorker)
    r.put "OwnerTokenSame" (boolText ownerTokenSame)

  -- (A) Mpsc.awaitOwner slot: cancel retires the owner waiter, keeps the retained cancellation value, mailbox
  -- remains reusable with preserved unrelated items.
  let (qA, regA) ← scc2NewOwnerQueue e 8 8
  let slotA ← match ← eAsync (Runtime.Submitted.start (Mpsc.awaitOwner qA)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"SCC2 setup: mail start refused {refusalText err}")
  flushPinnedOwnerLane e
  let preArmedA ← eBase (Mpsc.ownerArmed qA)
  let cancelA ← eAsync (Runtime.Submitted.cancel slotA .sealed)
  let laneCA? ← eAsync Task.Async.currentOwnerLane?
  let cancelWorkerA := match laneCA? with | some (_, i) => i | none => 999
  let cancelTokenA := match laneCA? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let drainA ← eAsync (Runtime.Submitted.drain slotA)
  let laneDA? ← eAsync Task.Async.currentOwnerLane?
  let drainWorkerA := match laneDA? with | some (_, i) => i | none => 999
  let drainTokenA := match laneDA? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let repeatCancelA ← eAsync (Runtime.Submitted.cancel slotA .closed)
  let repeatDrainA ← eAsync (Runtime.Submitted.drain slotA)
  let take1A ← eIO (Runtime.Submitted.take? slotA)
  let take2A ← eIO (Runtime.Submitted.take? slotA)
  let offerControlA ← eBase (Mpsc.tryOfferControl qA (303 : Nat))
  let offerDataA ← eBase (Mpsc.tryOffer qA (404 : Nat))
  let turnA ← eIO (MpscControl.turn (γ := Nat) (α := Nat) qA 4 4 false)
  let _ ← eBase (Mpsc.settleInFlight qA (turnA.control.length + turnA.data.length))
  let wakeRefusedA ← eBase (Mpsc.ownerWakeRefusedCount qA)
  let postOfferA ← eBase (Mpsc.tryOffer qA (606 : Nat))
  let postAwaitA ← eAsync (Mpsc.awaitOwner qA)
  let postTurnA ← eIO (MpscControl.turn (γ := Nat) (α := Nat) qA 4 4 false)
  let _ ← eBase (Mpsc.settleInFlight qA (postTurnA.control.length + postTurnA.data.length))
  eIO do
    r.put "PreArmedA" (boolText preArmedA)
    r.put "CancelA" (armUnitText cancelA)
    r.put "CancelWorkerA" (natText cancelWorkerA)
    r.put "CancelTokenA" (boolText cancelTokenA)
    r.put "DrainA" (armUnitText drainA)
    r.put "DrainWorkerA" (natText drainWorkerA)
    r.put "DrainTokenA" (boolText drainTokenA)
    r.put "RepeatCancelA" (armUnitText repeatCancelA)
    r.put "RepeatDrainA" (armUnitText repeatDrainA)
    r.put "Take1A" (optText readyText take1A)
    r.put "Take2A" (optText readyText take2A)
    r.put "OfferControlA" (offerText offerControlA)
    r.put "OfferDataA" (offerText offerDataA)
    r.put "TurnControlA" (natListText turnA.control)
    r.put "TurnDataA" (natListText turnA.data)
    r.put "TurnPhaseA" (phaseText turnA.phase)
    r.put "WakeRefusedA" (natText wakeRefusedA.toNat)
    r.put "PostAwaitA" (readyText postAwaitA)
    r.put "PostOfferA" (offerText postOfferA)
    r.put "PostTurnA" (natListText postTurnA.data)
    WakeRegistration.close regA
    Mpsc.destroy qA

  -- (B) Mpsc slot beside a parked selectOwner: cancel settles the slot first-wins on the owner lane so the
  -- submitted arm wins with the cancellation value, the timer is withdrawn, and the slot is spent.
  let (qB, regB) ← scc2NewOwnerQueue e 8 8
  let slotB ← match ← eAsync (Runtime.Submitted.start (Mpsc.awaitOwner qB)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"SCC2 setup: mail start refused {refusalText err}")
  flushPinnedOwnerLane e
  let preArmedB ← eBase (Mpsc.ownerArmed qB)
  let gateStartB ← eIO (Task.Join.new : IO (Task.Join Unit))
  let contBCell ← eIO (Std.Mutex.new (0 : Nat))
  let workerBCell ← eIO (Std.Mutex.new (999 : Nat))
  let tokenBCell ← eIO (Std.Mutex.new false)
  let childB ← eAsync (Task.Async.spawn (show Task.Async String from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartB childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotB (fun r => s!"ready:{readyText r}"))
      [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer" ]
    let laneC? ← Task.Async.currentOwnerLane?
    let w := match laneC? with | some (_, i) => i | none => 999
    let same := match laneC? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    aIO do
      workerBCell.atomically do set w
      tokenBCell.atomically do set same
    match res with
    | .ok v =>
        let _ ← aIO (contBCell.atomically do modify (fun n => n + 1))
        pure (s!"ok:{v}")
    | .error err => pure s!"err:{refusalText err}"))
  let _ ← eAsync (joinAwait gateStartB)
  let preWcB ← eIO (Runtime.Submitted.waiterCount slotB)
  let prePendB ← eIO (Runtime.HarnessClock.pending hc)
  let preContB ← eIO (show IO Nat from contBCell.atomically do get)
  let cancelB ← eAsync (Runtime.Submitted.cancel slotB .sealed)
  let drainB ← eAsync (Runtime.Submitted.drain slotB)
  let winnerB ← eAsync (Task.Async.await childB)
  let postPendB ← eIO (Runtime.HarnessClock.pending hc)
  let postWcB ← eIO (Runtime.Submitted.waiterCount slotB)
  let contBNum ← eIO (show IO Nat from contBCell.atomically do get)
  let contWorkerB ← eIO (show IO Nat from workerBCell.atomically do get)
  let contTokenB ← eIO (show IO Bool from tokenBCell.atomically do get)
  let takeB ← eIO (Runtime.Submitted.take? slotB)
  let spentB ← eAsync (Runtime.selectOwner
    (Runtime.SelectArm.submitted slotB (fun r => s!"ready:{readyText r}")) [])
  let repeatCancelB ← eAsync (Runtime.Submitted.cancel slotB .closed)
  let repeatDrainB ← eAsync (Runtime.Submitted.drain slotB)
  let contAfterB ← eIO (show IO Nat from contBCell.atomically do get)
  let offerDataB ← eBase (Mpsc.tryOffer qB (505 : Nat))
  let turnDataB ← eIO (MpscControl.turn (γ := Nat) (α := Nat) qB 4 4 false)
  let _ ← eBase (Mpsc.settleInFlight qB (turnDataB.control.length + turnDataB.data.length))
  eIO do
    r.put "PreArmedB" (boolText preArmedB)
    r.put "PreWcB" (natText preWcB)
    r.put "PrePendB" (natText prePendB)
    r.put "PreContB" (natText preContB)
    r.put "CancelB" (armUnitText cancelB)
    r.put "DrainB" (armUnitText drainB)
    r.put "PostPendB" (natText postPendB)
    r.put "PostWcB" (natText postWcB)
    r.put "WinnerB" winnerB
    r.put "ContB" (natText contBNum)
    r.put "ContWorkerB" (natText contWorkerB)
    r.put "ContTokenB" (boolText contTokenB)
    r.put "TakeB" (optText readyText takeB)
    r.put "SpentRefusalB" (selText spentB)
    r.put "RepeatCancelB" (armUnitText repeatCancelB)
    r.put "RepeatDrainB" (armUnitText repeatDrainB)
    r.put "ContAfterB" (natText contAfterB)
    r.put "OfferDataB" (offerText offerDataB)
    r.put "TurnDataB" (natListText turnDataB.data)
    WakeRegistration.close regB
    Mpsc.destroy qB

private def runSCC2 : IO UInt32 := do
  let r ← Rec.new scc2Keys
  try
    r.put "FailureVoice" "none"
    let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
    let carriers ← Runtime.startCarriers e 2
    let done ← Latch.new
    let actor : Task.EAsync IO.Error Unit := do
      let _ ← try
        scc2Actor r e
      catch err =>
        eIO (r.put "FailureVoice" (errorText err))
      let _ ← eIO done.signal
      pure ()
    let _ ← Runtime.Spawn.spawnCallerLane e actor
    done.wait
    let mut joinText := "ok"
    try
      Runtime.Carriers.stop carriers
      Runtime.Carriers.join carriers
    catch err =>
      joinText := s!"error:{errorText err}"
    r.put "Join" joinText
    say (← r.line "record:submittedcancel|case=SCC2" scc2Keys)
    return 0
  catch err =>
    say s!"record:submittedcancel|case=SCC2|setupError={errorKind err}:{errorText err}"
    return 2

-- =====================================================================================================
-- SCC3 — Typed owner-lane refusals for all three operations
-- =====================================================================================================

private def scc3Keys : List String := [
  "FailureVoice", "Join", "OwnerWorker", "OwnerTokenSame",
  "UnboundCancel", "UnboundDrain", "UnboundCancelAndDrain",
  "NoLaneCancel", "NoLaneDrain", "NoLaneCancelAndDrain",
  "MismatchCancel", "MismatchDrain", "MismatchCancelAndDrain",
  "NoRouteCancel", "NoRouteDrain", "NoRouteCancelAndDrain",
  "WrongCancel", "WrongDrain", "WrongCancelAndDrain",
  "ForeignCancel", "ForeignDrain", "ForeignCancelAndDrain",
  "SynthWc", "WrongWc", "ForeignWc", "RefusalPending", "RefusalExtraOk",
  "SynthTakeBefore", "WrongOwnerCancel", "WrongOwnerDrain", "WrongOwnerTake",
  "ForeignTake", "CtlCancel", "CtlDrain", "CtlTake"]

private def makeForeignSlot : IO (Submitted Nat) := do
  let eB ← Runtime.Executor.newMetered 256 1
  let hcB ← Runtime.HarnessClock.new
  let slotOpt ← Runtime.runVirtual hcB eB (show Task.Async (Option (Submitted Nat)) from do
    let witness ← aIO (Task.Join.new : IO (Task.Join Unit))
    let res ← Runtime.Submitted.start (show Task.Async Nat from do
      let push ← Task.Async.push
      aIO (Task.Join.resolveFirst witness push ())
      pure 5)
    match res with
    | .ok s =>
        let _ ← joinAwait witness
        pure (some s)
    | .error _ => pure none)
  match slotOpt with
  | some s => pure s
  | none => throw (.userError "SCC3 setup: foreign Submitted.start refused on the second executor")

private def scc3RefusalText {α : Type} (extraOk : Std.Mutex Nat)
    (res : Option (Except OwnerArmRefusal α)) : IO String := do
  match res with
  | some (.ok _) => do
      extraOk.atomically do modify (fun n => n + 1)
      pure "ok"
  | some (.error e) => pure s!"err:{refusalText e}"
  | none => pure "parked"

private def scc3ArmText (extraOk : Std.Mutex Nat) :
    Except OwnerArmRefusal Unit → IO String
  | .ok () => do
      extraOk.atomically do modify (fun n => n + 1)
      pure "ok"
  | .error e => pure s!"err:{refusalText e}"

private def scc3NoteLane (extraOk : Std.Mutex Nat) (text : String) : IO String := do
  if text == "ok" then extraOk.atomically do modify (fun n => n + 1)
  pure text

private def scc3RunCtx (extraOk : Std.Mutex Nat) (ctx : Task.Ctx)
    (a : Task.Async (Except OwnerArmRefusal Unit)) : IO String := do
  let res ← runWithCtxVal ctx a
  scc3RefusalText extraOk res

private def scc3Actor (r : Rec) (e : Runtime.Executor 256) (hc : Runtime.HarnessClock)
    (foreignSlot : Submitted Nat) : Task.EAsync IO.Error Unit := do
  let lane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match lane? with | some (_, i) => i | none => 999
  let ownerTokenSame := match lane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let extraOk ← eIO (Std.Mutex.new (0 : Nat))

  -- Pending slots: a control slot owned by the owner lane, a wrong-lane slot owned by worker 0, and the
  -- foreign slot from a separate executor.
  let gateSynth ← eIO (Task.Join.new : IO (Task.Join Unit))
  let slotSynth ← match ← eAsync (Runtime.Submitted.start (show Task.Async Nat from do
      let _ ← joinAwait gateSynth
      pure 10)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"SCC3 setup: Submitted.start refused {refusalText err}")
  let gateWrong ← eIO (Task.Join.new : IO (Task.Join Unit))
  let slotWrong ← match ← eAsync (Runtime.Submitted.start (show Task.Async Nat from do
      let _ ← joinAwait gateWrong
      pure 8)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"SCC3 setup: Submitted.start refused {refusalText err}")
  let cap0 := Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)
  let wrongCap := Sched.Executor.ownerStop e (Sched.Executor.workerId e 1)

  -- Synthetic unbound context: no owner capability.
  let unboundCancel ← eIO do
    let cancel ← Task.Cancel.new
    let ctx := Task.Ctx.unbound cancel (Runtime.sharedPush e)
    scc3RunCtx extraOk ctx (Runtime.Submitted.cancel slotSynth 1)
  let unboundDrain ← eIO do
    let cancel ← Task.Cancel.new
    let ctx := Task.Ctx.unbound cancel (Runtime.sharedPush e)
    scc3RunCtx extraOk ctx (Runtime.Submitted.drain slotSynth)
  let unboundCancelAndDrain ← eIO do
    let cancel ← Task.Cancel.new
    let ctx := Task.Ctx.unbound cancel (Runtime.sharedPush e)
    scc3RunCtx extraOk ctx (Runtime.Submitted.cancelAndDrain slotSynth 1)

  -- Synthetic context carrying the owner stop but no lane identity.
  let noLaneCancel ← eIO do
    let cancel ← Task.Cancel.new
    let ctx := { (Task.Ctx.unbound cancel (Runtime.sharedPush e)) with ownerStop := some cap0 }
    scc3RunCtx extraOk ctx (Runtime.Submitted.cancel slotSynth 1)
  let noLaneDrain ← eIO do
    let cancel ← Task.Cancel.new
    let ctx := { (Task.Ctx.unbound cancel (Runtime.sharedPush e)) with ownerStop := some cap0 }
    scc3RunCtx extraOk ctx (Runtime.Submitted.drain slotSynth)
  let noLaneCancelAndDrain ← eIO do
    let cancel ← Task.Cancel.new
    let ctx := { (Task.Ctx.unbound cancel (Runtime.sharedPush e)) with ownerStop := some cap0 }
    scc3RunCtx extraOk ctx (Runtime.Submitted.cancelAndDrain slotSynth 1)

  -- Capability minted for worker 1 under worker 0's real identity.
  let mismatchCancelR ← eAsync (scopedCtx (fun ctx => { ctx with ownerStop := some wrongCap })
    (Runtime.Submitted.cancel slotSynth 1))
  let mismatchCancel ← eIO (scc3ArmText extraOk mismatchCancelR)
  let mismatchDrainR ← eAsync (scopedCtx (fun ctx => { ctx with ownerStop := some wrongCap })
    (Runtime.Submitted.drain slotSynth))
  let mismatchDrain ← eIO (scc3ArmText extraOk mismatchDrainR)
  let mismatchCancelAndDrainR ← eAsync (scopedCtx (fun ctx => { ctx with ownerStop := some wrongCap })
    (Runtime.Submitted.cancelAndDrain slotSynth 1))
  let mismatchCancelAndDrain ← eIO (scc3ArmText extraOk mismatchCancelAndDrainR)

  -- No recorded owner route.
  let noRouteCancelR ← eAsync (scopedCtx (fun ctx => { ctx with ownerWake := none })
    (Runtime.Submitted.cancel slotSynth 1))
  let noRouteCancel ← eIO (scc3ArmText extraOk noRouteCancelR)
  let noRouteDrainR ← eAsync (scopedCtx (fun ctx => { ctx with ownerWake := none })
    (Runtime.Submitted.drain slotSynth))
  let noRouteDrain ← eIO (scc3ArmText extraOk noRouteDrainR)
  let noRouteCancelAndDrainR ← eAsync (scopedCtx (fun ctx => { ctx with ownerWake := none })
    (Runtime.Submitted.cancelAndDrain slotSynth 1))
  let noRouteCancelAndDrain ← eIO (scc3ArmText extraOk noRouteCancelAndDrainR)

  -- Wrong lane: slot owned by worker 0 invoked from worker 1 through the public fired push.
  let wrongCancelR ← eAsync (runOnLaneE e 1 (Runtime.Submitted.cancel slotWrong 1))
  let wrongCancel ← eIO (scc3NoteLane extraOk (refusalStringOf wrongCancelR))
  let wrongDrainR ← eAsync (runOnLaneE e 1 (Runtime.Submitted.drain slotWrong))
  let wrongDrain ← eIO (scc3NoteLane extraOk (refusalStringOf wrongDrainR))
  let wrongCancelAndDrainR ← eAsync (runOnLaneE e 1 (Runtime.Submitted.cancelAndDrain slotWrong 1))
  let wrongCancelAndDrain ← eIO (scc3NoteLane extraOk (refusalStringOf wrongCancelAndDrainR))

  -- Foreign executor slot on worker 0.
  let foreignCancelR ← eAsync (Runtime.Submitted.cancel foreignSlot 1)
  let foreignCancel ← eIO (scc3ArmText extraOk foreignCancelR)
  let foreignDrainR ← eAsync (Runtime.Submitted.drain foreignSlot)
  let foreignDrain ← eIO (scc3ArmText extraOk foreignDrainR)
  let foreignCancelAndDrainR ← eAsync (Runtime.Submitted.cancelAndDrain foreignSlot 1)
  let foreignCancelAndDrain ← eIO (scc3ArmText extraOk foreignCancelAndDrainR)

  let synthWc ← eIO (Runtime.Submitted.waiterCount slotSynth)
  let wrongWc ← eIO (Runtime.Submitted.waiterCount slotWrong)
  let foreignWc ← eIO (Runtime.Submitted.waiterCount foreignSlot)
  let refusalPending ← eIO (Runtime.HarnessClock.pending hc)
  let extraN ← eIO (show IO Nat from extraOk.atomically do get)
  let synthTakeBefore ← eIO (Runtime.Submitted.take? slotSynth)

  -- Owner cleanup of the refused wrong-lane slot; the foreign slot stays retained; affirmative control on
  -- the synthetic slot proves the owner-lane operations work on the same slot.
  let wrongOwnerCancel ← eAsync (Runtime.Submitted.cancel slotWrong 77)
  let wrongOwnerDrain ← eAsync (Runtime.Submitted.drain slotWrong)
  let wrongOwnerTake ← eIO (Runtime.Submitted.take? slotWrong)
  let foreignTake ← eIO (Runtime.Submitted.take? foreignSlot)
  let ctlCancel ← eAsync (Runtime.Submitted.cancel slotSynth 55)
  let ctlDrain ← eAsync (Runtime.Submitted.drain slotSynth)
  let ctlTake ← eIO (Runtime.Submitted.take? slotSynth)

  eIO do
    r.put "OwnerWorker" (natText ownerWorker)
    r.put "OwnerTokenSame" (boolText ownerTokenSame)
    r.put "UnboundCancel" unboundCancel
    r.put "UnboundDrain" unboundDrain
    r.put "UnboundCancelAndDrain" unboundCancelAndDrain
    r.put "NoLaneCancel" noLaneCancel
    r.put "NoLaneDrain" noLaneDrain
    r.put "NoLaneCancelAndDrain" noLaneCancelAndDrain
    r.put "MismatchCancel" mismatchCancel
    r.put "MismatchDrain" mismatchDrain
    r.put "MismatchCancelAndDrain" mismatchCancelAndDrain
    r.put "NoRouteCancel" noRouteCancel
    r.put "NoRouteDrain" noRouteDrain
    r.put "NoRouteCancelAndDrain" noRouteCancelAndDrain
    r.put "WrongCancel" wrongCancel
    r.put "WrongDrain" wrongDrain
    r.put "WrongCancelAndDrain" wrongCancelAndDrain
    r.put "ForeignCancel" foreignCancel
    r.put "ForeignDrain" foreignDrain
    r.put "ForeignCancelAndDrain" foreignCancelAndDrain
    r.put "SynthWc" (natText synthWc)
    r.put "WrongWc" (natText wrongWc)
    r.put "ForeignWc" (natText foreignWc)
    r.put "RefusalPending" (natText refusalPending)
    r.put "RefusalExtraOk" (natText extraN)
    r.put "SynthTakeBefore" (optText natText synthTakeBefore)
    r.put "WrongOwnerCancel" (armUnitText wrongOwnerCancel)
    r.put "WrongOwnerDrain" (armUnitText wrongOwnerDrain)
    r.put "WrongOwnerTake" (optText natText wrongOwnerTake)
    r.put "ForeignTake" (optText natText foreignTake)
    r.put "CtlCancel" (armUnitText ctlCancel)
    r.put "CtlDrain" (armUnitText ctlDrain)
    r.put "CtlTake" (optText natText ctlTake)

private def runSCC3 : IO UInt32 := do
  let r ← Rec.new scc3Keys
  try
    r.put "FailureVoice" "none"
    let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
    let carriers ← Runtime.startCarriers e 2
    let hc ← Runtime.HarnessClock.new
    let foreignSlot ← makeForeignSlot
    let done ← Latch.new
    let actor : Task.EAsync IO.Error Unit := do
      let _ ← try
        scc3Actor r e hc foreignSlot
      catch err =>
        eIO (r.put "FailureVoice" (errorText err))
      let _ ← eIO done.signal
      pure ()
    let _ ← Runtime.Spawn.spawnCallerLane e actor
    done.wait
    let mut joinText := "ok"
    try
      Runtime.Carriers.stop carriers
      Runtime.Carriers.join carriers
    catch err =>
      joinText := s!"error:{errorText err}"
    r.put "Join" joinText
    say (← r.line "record:submittedcancel|case=SCC3" scc3Keys)
    return 0
  catch err =>
    say s!"record:submittedcancel|case=SCC3|setupError={errorKind err}:{errorText err}"
    return 2

-- =====================================================================================================
-- SCC4 — selectOwner composition plus explicit losing/canceled arm cleanup
-- =====================================================================================================

private def scc4Keys : List String := [
  "FailureVoice",
  "aGateWaitBefore", "aPreWc", "aPrePend", "aWinner", "aCont", "aPendPost", "aWcPost",
  "aTakePending", "aCancelAndDrain", "aCleanWorker", "aCleanTokenSame", "aGateWaitAfter",
  "aTakeAfterCancel", "aTakeAgain", "aLateOpRuns", "aContAfter",
  "bWinner", "bCont", "bPendPost", "bWcPost", "bTakeAfterWin", "bCancelAfterWin",
  "bDrainAfterWin", "bContAfter", "bSpentRefusal", "bTakeAfterCancel",
  "cGateWaitBefore", "cPreWc", "cPrePend", "cPreCont", "cCancelValue", "cCont",
  "cPostWc", "cPostPend", "cTakePending", "cCancel", "cDrain", "cGateWaitAfter",
  "cTakeAfter", "cTakeAgain", "cLateOpRuns", "cContAfter"]

private def runSCC4 : IO UInt32 := do
  let r ← Rec.new scc4Keys
  try
    r.put "FailureVoice" "none"
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let program : Task.Async Unit := do
      -- (A) timer wins over a pending submitted arm; explicit cancelAndDrain settles the losing arm.
      let gateA ← aIO (Task.Join.new : IO (Task.Join Unit))
      let armedA ← aIO (Task.Join.new : IO (Task.Join Unit))
      let opRunsA ← aIO (Std.Mutex.new (0 : Nat))
      let opA : Task.Async Nat := do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst armedA push ())
        let _ ← joinAwait gateA
        aIO (opRunsA.atomically do modify (fun n => n + 1))
        pure 41
      let startA ← Runtime.Submitted.start opA
      let slotA ← match startA with
        | .ok s => pure s
        | .error err =>
            Task.Async.ofIO (throw (IO.userError s!"SCC4 setup: Submitted.start refused {refusalText err}"))
      let _ ← joinAwait armedA
      let aGateWaitBefore ← aIO (Task.Join.waiterCount gateA)
      let gateStartA ← aIO (Task.Join.new : IO (Task.Join Unit))
      let contACell ← aIO (Std.Mutex.new (0 : Nat))
      let nowA ← aIO (Runtime.HarnessClock.now hc)
      let childA ← Task.Async.spawn (show Task.Async String from do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst gateStartA push ())
        let res ← Runtime.selectOwner
          (Runtime.SelectArm.submitted slotA (fun n => s!"submitted:{n}"))
          [ Runtime.SelectArm.timer clock (2 : Std.Time.Millisecond.Offset) "timer",
            Runtime.SelectArm.deadline clock (nowA + 50000000) "deadline" ]
        match res with
        | .ok v =>
            let _ ← aIO (contACell.atomically do modify (fun n => n + 1))
            pure (s!"ok:{v}")
        | .error err => pure s!"err:{refusalText err}")
      let _ ← joinAwait gateStartA
      let aPreWc ← aIO (Runtime.Submitted.waiterCount slotA)
      let aPrePend ← aIO (Runtime.HarnessClock.pending hc)
      let _ ← aIO (Runtime.HarnessClock.advance hc)
      let aWinner ← Task.Async.await childA
      let aCont ← aIO (show IO Nat from contACell.atomically do get)
      let aPendPost ← aIO (Runtime.HarnessClock.pending hc)
      let aWcPost ← aIO (Runtime.Submitted.waiterCount slotA)
      let aTakePending ← aIO (Runtime.Submitted.take? slotA)
      let cancelAndDrainA ← Runtime.Submitted.cancelAndDrain slotA 66
      let laneCA? ← Task.Async.currentOwnerLane?
      let aCleanWorker := match laneCA? with | some (_, i) => i | none => 999
      let aCleanTokenSame := match laneCA? with
        | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
        | none => false
      let aGateWaitAfter ← aIO (Task.Join.waiterCount gateA)
      let aTakeAfterCancel ← aIO (Runtime.Submitted.take? slotA)
      let _ ← resolveJoin gateA ()
      let _ ← yieldOnce
      let aTakeAgain ← aIO (Runtime.Submitted.take? slotA)
      let aLateOpRuns ← aIO (show IO Nat from opRunsA.atomically do get)
      let aContAfter ← aIO (show IO Nat from contACell.atomically do get)
      aIO do
        r.put "aGateWaitBefore" (natText aGateWaitBefore)
        r.put "aPreWc" (natText aPreWc)
        r.put "aPrePend" (natText aPrePend)
        r.put "aWinner" aWinner
        r.put "aCont" (natText aCont)
        r.put "aPendPost" (natText aPendPost)
        r.put "aWcPost" (natText aWcPost)
        r.put "aTakePending" (optText natText aTakePending)
        r.put "aCancelAndDrain" (armUnitText cancelAndDrainA)
        r.put "aCleanWorker" (natText aCleanWorker)
        r.put "aCleanTokenSame" (boolText aCleanTokenSame)
        r.put "aGateWaitAfter" (natText aGateWaitAfter)
        r.put "aTakeAfterCancel" (optText natText aTakeAfterCancel)
        r.put "aTakeAgain" (optText natText aTakeAgain)
        r.put "aLateOpRuns" (natText aLateOpRuns)
        r.put "aContAfter" (natText aContAfter)

      -- (B) completed submitted arm wins ready; consumed once; cancel/drain after the win are inert.
      let witnessB ← aIO (Task.Join.new : IO (Task.Join Unit))
      let opRunsB ← aIO (Std.Mutex.new (0 : Nat))
      let opB : Task.Async Nat := do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessB push ())
        aIO (opRunsB.atomically do modify (fun n => n + 1))
        pure 11
      let startB ← Runtime.Submitted.start opB
      let slotB ← match startB with
        | .ok s => pure s
        | .error err =>
            Task.Async.ofIO (throw (IO.userError s!"SCC4 setup: Submitted.start refused {refusalText err}"))
      let _ ← joinAwait witnessB
      let gateStartB ← aIO (Task.Join.new : IO (Task.Join Unit))
      let contBCell ← aIO (Std.Mutex.new (0 : Nat))
      let nowB ← aIO (Runtime.HarnessClock.now hc)
      let childB ← Task.Async.spawn (show Task.Async String from do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst gateStartB push ())
        let res ← Runtime.selectOwner
          (Runtime.SelectArm.submitted slotB (fun n => s!"submitted:{n}"))
          [ Runtime.SelectArm.timer clock (2 : Std.Time.Millisecond.Offset) "timer",
            Runtime.SelectArm.deadline clock (nowB + 50000000) "deadline" ]
        match res with
        | .ok v =>
            let _ ← aIO (contBCell.atomically do modify (fun n => n + 1))
            pure (s!"ok:{v}")
        | .error err => pure s!"err:{refusalText err}")
      let _ ← joinAwait gateStartB
      let bWinner ← Task.Async.await childB
      let bCont ← aIO (show IO Nat from contBCell.atomically do get)
      let bPendPost ← aIO (Runtime.HarnessClock.pending hc)
      let bWcPost ← aIO (Runtime.Submitted.waiterCount slotB)
      let bTakeAfterWin ← aIO (Runtime.Submitted.take? slotB)
      let bCancel ← Runtime.Submitted.cancel slotB 77
      let bDrain ← Runtime.Submitted.drain slotB
      let bContAfter ← aIO (show IO Nat from contBCell.atomically do get)
      let bSpentRes ← Runtime.selectOwner
        (Runtime.SelectArm.submitted slotB (fun n => s!"submitted:{n}")) []
      let bTakeAfterCancel ← aIO (Runtime.Submitted.take? slotB)
      aIO do
        r.put "bWinner" bWinner
        r.put "bCont" (natText bCont)
        r.put "bPendPost" (natText bPendPost)
        r.put "bWcPost" (natText bWcPost)
        r.put "bTakeAfterWin" (optText natText bTakeAfterWin)
        r.put "bCancelAfterWin" (armUnitText bCancel)
        r.put "bDrainAfterWin" (armUnitText bDrain)
        r.put "bContAfter" (natText bContAfter)
        r.put "bSpentRefusal" (selText bSpentRes)
        r.put "bTakeAfterCancel" (optText natText bTakeAfterCancel)

      -- (C) canceled selecting task runs zero continuations; explicit cancel/drain settles the slot.
      let gateC ← aIO (Task.Join.new : IO (Task.Join Unit))
      let armedC ← aIO (Task.Join.new : IO (Task.Join Unit))
      let opRunsC ← aIO (Std.Mutex.new (0 : Nat))
      let opC : Task.Async Nat := do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst armedC push ())
        let _ ← joinAwait gateC
        aIO (opRunsC.atomically do modify (fun n => n + 1))
        pure 44
      let startC ← Runtime.Submitted.start opC
      let slotC ← match startC with
        | .ok s => pure s
        | .error err =>
            Task.Async.ofIO (throw (IO.userError s!"SCC4 setup: Submitted.start refused {refusalText err}"))
      let _ ← joinAwait armedC
      let cGateWaitBefore ← aIO (Task.Join.waiterCount gateC)
      let gateStartC ← aIO (Task.Join.new : IO (Task.Join Unit))
      let contCCell ← aIO (Std.Mutex.new (0 : Nat))
      let childC ← Task.Async.spawn (show Task.Async String from do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst gateStartC push ())
        let res ← Runtime.selectOwner
          (Runtime.SelectArm.submitted slotC (fun n => s!"submitted:{n}"))
          [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) "timer" ]
        match res with
        | .ok v =>
            let _ ← aIO (contCCell.atomically do modify (fun n => n + 1))
            pure (s!"ok:{v}")
        | .error err => pure s!"err:{refusalText err}")
      let _ ← joinAwait gateStartC
      let cPreWc ← aIO (Runtime.Submitted.waiterCount slotC)
      let cPrePend ← aIO (Runtime.HarnessClock.pending hc)
      let cPreCont ← aIO (show IO Nat from contCCell.atomically do get)
      let pushC ← Task.Async.push
      let _ ← aIO (Task.Task.cancel childC pushC "cancelled")
      let cCancelValue ← Task.Async.await childC
      let cCont ← aIO (show IO Nat from contCCell.atomically do get)
      let cPostWc ← aIO (Runtime.Submitted.waiterCount slotC)
      let cPostPend ← aIO (Runtime.HarnessClock.pending hc)
      let cTakePending ← aIO (Runtime.Submitted.take? slotC)
      let cCancel ← Runtime.Submitted.cancel slotC 88
      let cDrain ← Runtime.Submitted.drain slotC
      let cGateWaitAfter ← aIO (Task.Join.waiterCount gateC)
      let cTakeAfter ← aIO (Runtime.Submitted.take? slotC)
      let _ ← resolveJoin gateC ()
      let _ ← yieldOnce
      let cTakeAgain ← aIO (Runtime.Submitted.take? slotC)
      let cLateOpRuns ← aIO (show IO Nat from opRunsC.atomically do get)
      let cContAfter ← aIO (show IO Nat from contCCell.atomically do get)
      aIO do
        r.put "cGateWaitBefore" (natText cGateWaitBefore)
        r.put "cPreWc" (natText cPreWc)
        r.put "cPrePend" (natText cPrePend)
        r.put "cPreCont" (natText cPreCont)
        r.put "cCancelValue" cCancelValue
        r.put "cCont" (natText cCont)
        r.put "cPostWc" (natText cPostWc)
        r.put "cPostPend" (natText cPostPend)
        r.put "cTakePending" (optText natText cTakePending)
        r.put "cCancel" (armUnitText cCancel)
        r.put "cDrain" (armUnitText cDrain)
        r.put "cGateWaitAfter" (natText cGateWaitAfter)
        r.put "cTakeAfter" (optText natText cTakeAfter)
        r.put "cTakeAgain" (optText natText cTakeAgain)
        r.put "cLateOpRuns" (natText cLateOpRuns)
        r.put "cContAfter" (natText cContAfter)
    Runtime.runVirtual hc e program
    say (← r.line "record:submittedcancel|case=SCC4" scc4Keys)
    return 0
  catch err =>
    say s!"record:submittedcancel|case=SCC4|setupError={errorKind err}:{errorText err}"
    return 2

end SubmittedCancelContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["SCC1", portText] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC1 portText
  | ["SCC2"] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC2
  | ["SCC3"] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC3
  | ["SCC4"] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC4
  | ["SCC5"] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC5
  | ["SCC6", portText] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC6 portText
  | _ =>
      IO.eprintln "usage: submittedCancel <SCC1 <port> | SCC2 | SCC3 | SCC4 | SCC5 | SCC6 <port>>"
      return 2
