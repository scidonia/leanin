module

import LeanIn
import LeanIn.Net.Udp

/-!
# Submitted/select-owner cancel lifecycle contract driver

Standalone linked driver for `tests/submitted-cancel-contract.md`. Compiled from stdin by
`tests/submitted-cancel-contract.sh` against the built tree, linked through the tree's static archives, and
printing the baseline header `submitted-cancel-contract driver` followed by one record or one setup-failure
marker for the selected scenario SCC5 or SCC6.
-/

open LeanIn
open LeanIn.Net
open LeanIn.Runtime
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

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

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

end SubmittedCancelContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["SCC5"] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC5
  | ["SCC6", portText] =>
      IO.println "submitted-cancel-contract driver"
      (← IO.getStdout).flush
      SubmittedCancelContract.runSCC6 portText
  | _ =>
      IO.eprintln "usage: submittedCancel <SCC5 | SCC6 <port>>"
      return 2
