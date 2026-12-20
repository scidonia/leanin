module

import LeanIn
import LeanIn.Net.Udp

/-!
# Owner-lane wait-any-of arms contract driver

Standalone linked driver for `tests/owner-lane-arms-contract.md`. It is compiled from stdin by
`tests/owner-lane-arms-contract.sh` against the built tree, linked through the tree's static archives, and
prints the baseline header `owner-lane-arms-contract driver` followed by one record or one setup-failure
marker for the selected scenario OA1–OA9.
-/

open LeanIn
open LeanIn.Net
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl
open LeanIn.Sched
open LeanIn.Task

namespace OwnerLaneArmsContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def netText : LeanIn.Net.Error → String
  | .connect m => oneLine m
  | .dns m => oneLine m
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => oneLine m

private def netKind : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def addrHost (a : Std.Net.SocketAddress) : String :=
  match a with
  | .v4 x =>
      let o := x.addr.octets
      s!"{o[0]!}.{o[1]!}.{o[2]!}.{o[3]!}"
  | .v6 x =>
      let segs := x.addr.segments.toArray
      String.intercalate ":" (segs.toList.map toString)

private def addrPort (a : Std.Net.SocketAddress) : Nat :=
  match a with
  | .v4 x => x.port.toNat
  | .v6 x => x.port.toNat

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

private def optNatText : Option Nat → String
  | some n => s!"some:{n}"
  | none => "none"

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

private def selText : Except OwnerArmRefusal String → String
  | .ok v => s!"ok:{v}"
  | .error e => s!"err:{refusalText e}"

private def recvText : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom → String
  | .ok d => s!"ok:{d.payload.size}"
  | .error e => s!"err:{netKind e}"

private def optRecvText (o : Option (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom)) : String :=
  match o with
  | some r => s!"some:{recvText r}"
  | none => "none"

private def readyText : OwnerReady → String
  | .work => "work"
  | .sealed => "sealed"
  | .closed => "closed"

private def phaseText : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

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
  | none => throw (IO.userError s!"owner-lane-arms-contract: record field {k} is undeclared")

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

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eBase {α : Type} (act : BaseIO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def netCapture {α : Type} (a : Task.EAsync LeanIn.Net.Error α) :
    Task.Async (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def scopedCtx {α : Type} (modify : Task.Ctx → Task.Ctx) (a : Task.Async α) :
    Task.Async α :=
  ⟨fun k ctx => a.step (fun v _ => k v ctx) (modify ctx)⟩

private def runWithCtxVal {α : Type} (ctx : Task.Ctx) (a : Task.Async α) : IO (Option α) := do
  let cell ← Std.Mutex.new (none : Option α)
  a.step (fun v _ => cell.atomically do set (some v)) ctx
  cell.atomically do get

private def startSlotText : Except OwnerArmRefusal (Submitted Nat) → String
  | .ok _ => "ok"
  | .error e => s!"err:{refusalText e}"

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

private structure Latch where
  state : Std.Mutex Bool
  cv : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit := do
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit := do
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

-- =====================================================================================================
-- OA1 — Retained submitted-op arms: first-ready typed outcome, loser withdrawal without cancellation,
-- result retention and one-shot consumption.
-- =====================================================================================================

private def oa1Keys : List String := [
  "aPreWc", "aPrePend", "aWinner", "aCont", "aWcPost", "aPendPost", "aTakeAfter",
  "bPreWc", "bPrePend", "bWinner", "bCont", "bPendPost", "bWcPost", "bTakePending",
  "bRearmWinner", "bRearmCont", "bTakeAfterRearm",
  "cPreWc", "cPrePend", "cCancelValue", "cCont", "cWcPost", "cPendPost", "cRearmWinner",
  "dRefusal", "dWcAfter", "dPendAfter", "dPlanWinner", "dPlanWc", "dPlanTake", "dExtra"]

private def oa1Program (r : Rec) : IO Unit := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.Async Unit := do
    -- (a) submitted op completes while parked; submitted arm wins.
    let gateA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let contA ← aIO (Std.Mutex.new (0 : Nat))
    let slotARes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateA
        pure 11)
    let slotA ← match slotARes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA1 setup: Submitted.start refused for episode a"))
    let gateStartA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let nowA ← aIO (Runtime.HarnessClock.now hc)
    let childA ← Task.Async.spawn (show Task.Async String from do
      let childPush ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartA childPush ())
      let res ← Runtime.selectOwner
        (Runtime.SelectArm.submitted slotA (fun n => s!"submitted:{n}"))
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) "timer",
          Runtime.SelectArm.deadline clock (nowA + 10000000) "deadline" ]
      match res with
      | .ok v =>
          let _ ← aIO (contA.atomically do modify (fun n => n + 1))
          pure (s!"ok:{v}")
      | .error err => pure (s!"err:{refusalText err}"))
    let _ ← joinAwait gateStartA
    let aPreWc ← aIO (Runtime.Submitted.waiterCount slotA)
    let aPrePend ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateA ()
    let aWinner ← Task.Async.await childA
    let aWcPost ← aIO (Runtime.Submitted.waiterCount slotA)
    let aPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let aCont ← aIO (show IO Nat from contA.atomically do get)
    let aTakeAfter ← aIO (Runtime.Submitted.take? slotA)
    aIO do
      r.put "aPreWc" (natText aPreWc)
      r.put "aPrePend" (natText aPrePend)
      r.put "aWinner" aWinner
      r.put "aCont" (natText aCont)
      r.put "aWcPost" (natText aWcPost)
      r.put "aPendPost" (natText aPendPost)
      r.put "aTakeAfter" (optText natText aTakeAfter)

    -- (b) timer wins while the submitted op is pending, then the op completes and the same Submitted
    -- is re-armed next turn.
    let gateB ← aIO (Task.Join.new : IO (Task.Join Unit))
    let contB ← aIO (Std.Mutex.new (0 : Nat))
    let slotBRes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateB
        pure 22)
    let slotB ← match slotBRes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA1 setup: Submitted.start refused for episode b"))
    let gateStartB ← aIO (Task.Join.new : IO (Task.Join Unit))
    let nowB ← aIO (Runtime.HarnessClock.now hc)
    let childB ← Task.Async.spawn (show Task.Async String from do
      let childPush ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartB childPush ())
      let res ← Runtime.selectOwner
        (Runtime.SelectArm.submitted slotB (fun n => s!"submitted:{n}"))
        [ Runtime.SelectArm.timer clock (2 : Std.Time.Millisecond.Offset) "timer",
          Runtime.SelectArm.deadline clock (nowB + 50000000) "deadline" ]
      match res with
      | .ok v =>
          let _ ← aIO (contB.atomically do modify (fun n => n + 1))
          pure (s!"ok:{v}")
      | .error err => pure (s!"err:{refusalText err}"))
    let _ ← joinAwait gateStartB
    let bPreWc ← aIO (Runtime.Submitted.waiterCount slotB)
    let bPrePend ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← aIO (Runtime.HarnessClock.advance hc)
    let bWinner ← Task.Async.await childB
    let bPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let bWcPost ← aIO (Runtime.Submitted.waiterCount slotB)
    let bCont ← aIO (show IO Nat from contB.atomically do get)
    let bTakePending ← aIO (Runtime.Submitted.take? slotB)
    let _ ← resolveJoin gateB ()
    let contB2 ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartB2 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childB2 ← Task.Async.spawn (show Task.Async String from do
      let childPush ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartB2 childPush ())
      let res ← Runtime.selectOwner
        (Runtime.SelectArm.submitted slotB (fun n => s!"submitted:{n}")) []
      match res with
      | .ok v =>
          let _ ← aIO (contB2.atomically do modify (fun n => n + 1))
          pure (s!"ok:{v}")
      | .error err => pure (s!"err:{refusalText err}"))
    let _ ← joinAwait gateStartB2
    let bRearmWinner ← Task.Async.await childB2
    let bRearmCont ← aIO (show IO Nat from contB2.atomically do get)
    let bTakeAfterRearm ← aIO (Runtime.Submitted.take? slotB)
    aIO do
      r.put "bPreWc" (natText bPreWc)
      r.put "bPrePend" (natText bPrePend)
      r.put "bWinner" bWinner
      r.put "bCont" (natText bCont)
      r.put "bPendPost" (natText bPendPost)
      r.put "bWcPost" (natText bWcPost)
      r.put "bTakePending" (optText natText bTakePending)
      r.put "bRearmWinner" bRearmWinner
      r.put "bRearmCont" (natText bRearmCont)
      r.put "bTakeAfterRearm" (optText natText bTakeAfterRearm)

    -- (c) cancelling the selecting task while parked.
    let gateC ← aIO (Task.Join.new : IO (Task.Join Unit))
    let contC ← aIO (Std.Mutex.new (0 : Nat))
    let slotCRes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateC
        pure 33)
    let slotC ← match slotCRes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA1 setup: Submitted.start refused for episode c"))
    let gateStartC ← aIO (Task.Join.new : IO (Task.Join Unit))
    let nowC ← aIO (Runtime.HarnessClock.now hc)
    let childC ← Task.Async.spawn (show Task.Async String from do
      let childPush ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartC childPush ())
      let res ← Runtime.selectOwner
        (Runtime.SelectArm.submitted slotC (fun n => s!"submitted:{n}"))
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) "timer",
          Runtime.SelectArm.deadline clock (nowC + 10000000) "deadline" ]
      match res with
      | .ok v =>
          let _ ← aIO (contC.atomically do modify (fun n => n + 1))
          pure (s!"ok:{v}")
      | .error err => pure (s!"err:{refusalText err}"))
    let _ ← joinAwait gateStartC
    let cPreWc ← aIO (Runtime.Submitted.waiterCount slotC)
    let cPrePend ← aIO (Runtime.HarnessClock.pending hc)
    let pushC ← Task.Async.push
    aIO (Task.Task.cancel childC pushC "cancelled")
    let cCancelValue ← Task.Async.await childC
    let cCont ← aIO (show IO Nat from contC.atomically do get)
    let cWcPost ← aIO (Runtime.Submitted.waiterCount slotC)
    let cPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateC ()
    let gateStartC2 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childC2 ← Task.Async.spawn (show Task.Async String from do
      let childPush ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartC2 childPush ())
      let res ← Runtime.selectOwner
        (Runtime.SelectArm.submitted slotC (fun n => s!"submitted:{n}")) []
      match res with
      | .ok v => pure (s!"ok:{v}")
      | .error err => pure (s!"err:{refusalText err}"))
    let _ ← joinAwait gateStartC2
    let cRearmWinner ← Task.Async.await childC2
    aIO do
      r.put "cPreWc" (natText cPreWc)
      r.put "cPrePend" (natText cPrePend)
      r.put "cCancelValue" cCancelValue
      r.put "cCont" (natText cCont)
      r.put "cWcPost" (natText cWcPost)
      r.put "cPendPost" (natText cPendPost)
      r.put "cRearmWinner" cRearmWinner

    -- (d) spent slot: selectOwner refuses, plain select skips it non-destructively.
    let dExtra ← aIO (Std.Mutex.new (0 : Nat))
    let dRes ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotB (fun n => s!"submitted:{n}")) []
    let dRefusal ← match dRes with
      | .ok v =>
          let _ ← aIO (dExtra.atomically do modify (fun n => n + 1))
          pure (s!"ok:{v}")
      | .error err => pure (s!"err:{refusalText err}")
    let dWcAfter ← aIO (Runtime.Submitted.waiterCount slotB)
    let dPendAfter ← aIO (Runtime.HarnessClock.pending hc)
    let cellD ← aIO (Task.Join.resolved (α := String) "cellReady")
    let dPlanWinner ← Runtime.select
      (Runtime.SelectArm.submitted slotB (fun n => s!"submitted:{n}"))
      [ Runtime.SelectArm.cell cellD (fun s => s!"cell:{s}") ]
    let dPlanWc ← aIO (Runtime.Submitted.waiterCount slotB)
    let dPlanTake ← aIO (Runtime.Submitted.take? slotB)
    let dExtraN ← aIO (show IO Nat from dExtra.atomically do get)
    aIO do
      r.put "dRefusal" dRefusal
      r.put "dWcAfter" (natText dWcAfter)
      r.put "dPendAfter" (natText dPendAfter)
      r.put "dPlanWinner" dPlanWinner
      r.put "dPlanWc" (natText dPlanWc)
      r.put "dPlanTake" (optText natText dPlanTake)
      r.put "dExtra" (natText dExtraN)
  Runtime.runVirtual hc e program

-- =====================================================================================================
-- OA2 — Owner-lane placement and typed wrong-lane refusals with no shared fallback.
-- =====================================================================================================

private def oa2Keys : List String := [
  "failureVoice", "ownerWorker", "ownerTokenSame",
  "ctlWinner", "ctlWorker", "ctlTokenSame", "ctlCont",
  "wrongRefusal", "wrongPending", "wrongWcBefore", "wrongWcAfter", "wrongRearmWinner",
  "mismatchRefusal", "mismatchPending",
  "foreignRefusal", "foreignTake",
  "unboundSelect", "unboundStart", "noLaneSelect", "noLaneStart",
  "noRouteSelect", "noRouteStart",
  "refusalPending", "extraOk"]

private def refusalStringOf {α : Type} (r : Except IO.Error (Except OwnerArmRefusal α)) : String :=
  match r with
  | .ok (.ok _) => "ok"
  | .ok (.error e) => s!"err:{refusalText e}"
  | .error e => s!"ioerr:{errorText e}"

private def oa2Actor (r : Rec) (e : Runtime.Executor 256) (hc : Runtime.HarnessClock)
    (foreignSlot : Submitted Nat) : Task.EAsync IO.Error Unit := do
  let clock := Runtime.HarnessClock.clock hc
  let ownerLane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match ownerLane? with
    | some (_, i) => i
    | none => 999
  let ownerTokenSame := match ownerLane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let extraOk ← eIO (Std.Mutex.new (0 : Nat))
  let bumpExtra : IO Unit := extraOk.atomically do modify (fun n => n + 1)

  -- Control: owner-lane selectOwner on a submitted arm succeeds on worker 0.
  let gateCtl ← eAsync (Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit)))
  let ctlCont ← eIO (Std.Mutex.new (0 : Nat))
  let slotCtl ← match ← eAsync (Runtime.Submitted.start (show Task.Async Nat from do
      let _ ← joinAwait gateCtl
      pure 7)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA2 setup: Submitted.start refused {refusalText err}")
  let gateStartCtl ← eAsync (Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit)))
  let ctlWorkerCell ← eIO (Std.Mutex.new (999 : Nat))
  let ctlSameCell ← eIO (Std.Mutex.new false)
  let childCtl ← eAsync (Task.Async.spawn (show Task.Async String from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartCtl childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotCtl (fun n => s!"submitted:{n}")) []
    let lane? ← Task.Async.currentOwnerLane?
    let w := match lane? with | some (_, i) => i | none => 999
    let same := match lane? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    aIO do
      ctlWorkerCell.atomically do set w
      ctlSameCell.atomically do set same
    match res with
    | .ok v =>
        let _ ← aIO (ctlCont.atomically do modify (fun n => n + 1))
        pure (s!"ok:{v}")
    | .error err => pure (s!"err:{refusalText err}")))
  let _ ← eAsync (joinAwait gateStartCtl)
  let _ ← eAsync (resolveJoin gateCtl ())
  let ctlWinner ← eAsync (Task.Async.await childCtl)
  let ctlWorker ← eIO (show IO Nat from ctlWorkerCell.atomically do get)
  let ctlTokenSame ← eIO (show IO Bool from ctlSameCell.atomically do get)
  let ctlContN ← eIO (show IO Nat from ctlCont.atomically do get)

  -- Wrong-lane refusal from worker 1 on a slot owned by worker 0.
  let gateWrong ← eAsync (Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit)))
  let slotWrong ← match ← eAsync (Runtime.Submitted.start (show Task.Async Nat from do
      let _ ← joinAwait gateWrong
      pure 8)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA2 setup: Submitted.start refused {refusalText err}")
  let wrongWcBefore ← eIO (Runtime.Submitted.waiterCount slotWrong)
  let wrongRes ← eAsync (runOnLaneE e 1 (show Task.Async (Except OwnerArmRefusal String) from
    Runtime.selectOwner
      (Runtime.SelectArm.submitted slotWrong (fun n => s!"submitted:{n}"))
      [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer" ]))
  match wrongRes with
  | .ok (.ok _) => eIO bumpExtra
  | _ => pure ()
  let wrongRefusal := refusalStringOf wrongRes
  let wrongPending ← eIO (Runtime.HarnessClock.pending hc)
  let wrongWcAfter ← eIO (Runtime.Submitted.waiterCount slotWrong)
  let gateStartRearm ← eAsync (Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit)))
  let childRearm ← eAsync (Task.Async.spawn (show Task.Async String from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartRearm childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotWrong (fun n => s!"submitted:{n}")) []
    match res with
    | .ok v => pure (s!"ok:{v}")
    | .error err => pure (s!"err:{refusalText err}")))
  let _ ← eAsync (joinAwait gateStartRearm)
  let _ ← eAsync (resolveJoin gateWrong ())
  let wrongRearmWinner ← eAsync (Task.Async.await childRearm)

  -- Owner capability mismatch on worker 0: a capability minted for worker 1 under worker 0's real identity.
  let gateMismatch ← eAsync (Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit)))
  let slotMismatch ← match ← eAsync (Runtime.Submitted.start (show Task.Async Nat from do
      let _ ← joinAwait gateMismatch
      pure 9)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA2 setup: Submitted.start refused {refusalText err}")
  let wrongCap := Sched.Executor.ownerStop e (Sched.Executor.workerId e 1)
  let mismatchRes ← eAsync (scopedCtx (fun ctx => { ctx with ownerStop := some wrongCap })
    (show Task.Async (Except OwnerArmRefusal String) from
      Runtime.selectOwner
        (Runtime.SelectArm.submitted slotMismatch (fun n => s!"submitted:{n}"))
        [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer" ]))
  match mismatchRes with
  | .ok _ => eIO bumpExtra
  | _ => pure ()
  let mismatchRefusal := match mismatchRes with
    | .ok v => s!"ok:{v}"
    | .error err => s!"err:{refusalText err}"
  let mismatchPending ← eIO (Runtime.HarnessClock.pending hc)

  -- Foreign slot from a second executor refused on worker 0, leaving its retained result unconsumed.
  let foreignRes ← eAsync (scopedCtx id
    (show Task.Async (Except OwnerArmRefusal String) from
      Runtime.selectOwner
        (Runtime.SelectArm.submitted foreignSlot (fun n => s!"submitted:{n}"))
        [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer" ]))
  match foreignRes with
  | .ok _ => eIO bumpExtra
  | _ => pure ()
  let foreignRefusal := match foreignRes with
    | .ok v => s!"ok:{v}"
    | .error err => s!"err:{refusalText err}"
  let foreignTake ← eIO (Runtime.Submitted.take? foreignSlot)

  -- Synthetic contexts: no owner capability, no lane identity, no recorded owner route.
  let gateSynth ← eAsync (Task.Async.ofIO (Task.Join.new : IO (Task.Join Unit)))
  let slotSynth ← match ← eAsync (Runtime.Submitted.start (show Task.Async Nat from do
      let _ ← joinAwait gateSynth
      pure 10)) with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA2 setup: Submitted.start refused {refusalText err}")
  let cap0 := Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)
  let unboundSelect ← eIO (do
    let cancel ← Task.Cancel.new
    let ctx := Task.Ctx.unbound cancel (Runtime.sharedPush e)
    match ← runWithCtxVal ctx
      (show Task.Async (Except OwnerArmRefusal String) from
        Runtime.selectOwner
          (Runtime.SelectArm.submitted slotSynth (fun n => s!"submitted:{n}"))
          [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer" ]) with
    | some (.ok v) => pure s!"ok:{v}"
    | some (.error err) => pure s!"err:{refusalText err}"
    | none => pure "parked")
  let unboundStart ← eIO (do
    let cancel ← Task.Cancel.new
    let ctx := Task.Ctx.unbound cancel (Runtime.sharedPush e)
    match ← runWithCtxVal ctx
      (show Task.Async (Except OwnerArmRefusal (Submitted Nat)) from
        Runtime.Submitted.start (show Task.Async Nat from pure 10)) with
    | some res => pure (startSlotText res)
    | none => pure "parked")
  let noLaneSelect ← eIO (do
    let cancel ← Task.Cancel.new
    let ctx := { (Task.Ctx.unbound cancel (Runtime.sharedPush e)) with ownerStop := some cap0 }
    match ← runWithCtxVal ctx
      (show Task.Async (Except OwnerArmRefusal String) from
        Runtime.selectOwner
          (Runtime.SelectArm.submitted slotSynth (fun n => s!"submitted:{n}"))
          [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer" ]) with
    | some (.ok v) => pure s!"ok:{v}"
    | some (.error err) => pure s!"err:{refusalText err}"
    | none => pure "parked")
  let noLaneStart ← eIO (do
    let cancel ← Task.Cancel.new
    let ctx := { (Task.Ctx.unbound cancel (Runtime.sharedPush e)) with ownerStop := some cap0 }
    match ← runWithCtxVal ctx
      (show Task.Async (Except OwnerArmRefusal (Submitted Nat)) from
        Runtime.Submitted.start (show Task.Async Nat from pure 10)) with
    | some res => pure (startSlotText res)
    | none => pure "parked")
  let noRouteSelect ← eAsync (scopedCtx (fun ctx => { ctx with ownerWake := none })
    (show Task.Async (Except OwnerArmRefusal String) from
      Runtime.selectOwner
        (Runtime.SelectArm.submitted slotSynth (fun n => s!"submitted:{n}"))
        [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) "timer" ]))
  match noRouteSelect with
  | .ok _ => eIO bumpExtra
  | _ => pure ()
  let noRouteSelectText := match noRouteSelect with
    | .ok v => s!"ok:{v}"
    | .error err => s!"err:{refusalText err}"
  let noRouteStartRes ← eAsync (scopedCtx (fun ctx => { ctx with ownerWake := none })
    (show Task.Async (Except OwnerArmRefusal (Submitted Nat)) from
      Runtime.Submitted.start (show Task.Async Nat from pure 10)))
  let noRouteStart := match noRouteStartRes with
    | .ok _ => "ok"
    | .error err => s!"err:{refusalText err}"
  let refusalPending ← eIO (Runtime.HarnessClock.pending hc)
  let extraOkN ← eIO (show IO Nat from extraOk.atomically do get)
  eIO do
    r.put "ownerWorker" (natText ownerWorker)
    r.put "ownerTokenSame" (boolText ownerTokenSame)
    r.put "ctlWinner" ctlWinner
    r.put "ctlWorker" (natText ctlWorker)
    r.put "ctlTokenSame" (boolText ctlTokenSame)
    r.put "ctlCont" (natText ctlContN)
    r.put "wrongRefusal" wrongRefusal
    r.put "wrongPending" (natText wrongPending)
    r.put "wrongWcBefore" (natText wrongWcBefore)
    r.put "wrongWcAfter" (natText wrongWcAfter)
    r.put "wrongRearmWinner" wrongRearmWinner
    r.put "mismatchRefusal" mismatchRefusal
    r.put "mismatchPending" (natText mismatchPending)
    r.put "foreignRefusal" foreignRefusal
    r.put "foreignTake" (optText natText foreignTake)
    r.put "unboundSelect" unboundSelect
    r.put "unboundStart" unboundStart
    r.put "noLaneSelect" noLaneSelect
    r.put "noLaneStart" noLaneStart
    r.put "noRouteSelect" noRouteSelectText
    r.put "noRouteStart" noRouteStart
    r.put "refusalPending" (natText refusalPending)
    r.put "extraOk" (natText extraOkN)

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
  | none => throw (.userError "OA2 setup: foreign Submitted.start refused on the second executor")

-- =====================================================================================================
-- OA3 — UDP retained receive wait-any-of and losing-arm no-loss over loopback.
-- =====================================================================================================

private inductive ArmResult where
  | recv (res : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom)
  | timer
  | deadline
  | mail (ready : OwnerReady)
  | num (value : Nat)

private def armText : ArmResult → String
  | .recv (.ok d) => s!"recv:ok:{d.payload.size}"
  | .recv (.error e) => s!"recv:error:{netKind e}"
  | .timer => "timer"
  | .deadline => "deadline"
  | .mail r => s!"mail:{readyText r}"
  | .num n => s!"num:{n}"

private def armRefusalText : Except OwnerArmRefusal ArmResult → String
  | .ok a => s!"ok:{armText a}"
  | .error e => s!"err:{refusalText e}"

private def armErrorKind : Except OwnerArmRefusal ArmResult → String
  | .ok (.recv (.error e)) => netKind e
  | .ok (.recv (.ok _)) => "none"
  | .ok _ => "none"
  | .error _ => "refused"

private def recvFieldNames (p : String) : List String := [
  p ++ "Outcome", p ++ "ErrorKind", p ++ "SentHex", p ++ "SentLen",
  p ++ "PayloadHex", p ++ "PayloadLen", p ++ "SrcHost", p ++ "SrcPort",
  p ++ "SenderHost", p ++ "SenderPort", p ++ "DatagramSize", p ++ "Truncated"]

private def putRecvFields (r : Rec) (p : String) (sent : ByteArray)
    (senderAddr : Std.Net.SocketAddress) (res : Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) :
    IO Unit := do
  r.put (p ++ "SentHex") (hexBytes sent)
  r.put (p ++ "SentLen") (natText sent.size)
  r.put (p ++ "SenderHost") (addrHost senderAddr)
  r.put (p ++ "SenderPort") (natText (addrPort senderAddr))
  match res with
  | .ok d =>
      r.put (p ++ "Outcome") "ok"
      r.put (p ++ "ErrorKind") "none"
      r.put (p ++ "PayloadHex") (if d.payload.isEmpty then "none" else hexBytes d.payload)
      r.put (p ++ "PayloadLen") (natText d.payload.size)
      r.put (p ++ "SrcHost") (addrHost d.source)
      r.put (p ++ "SrcPort") (natText (addrPort d.source))
      r.put (p ++ "DatagramSize") (natText d.datagramSize)
      r.put (p ++ "Truncated") (boolText d.truncated)
  | .error e =>
      r.put (p ++ "Outcome") "error"
      r.put (p ++ "ErrorKind") (netKind e)
      r.put (p ++ "PayloadHex") "none"
      r.put (p ++ "PayloadLen") "0"
      r.put (p ++ "SrcHost") "none"
      r.put (p ++ "SrcPort") "0"
      r.put (p ++ "DatagramSize") "0"
      r.put (p ++ "Truncated") "none"

private def putArmFields (r : Rec) (p : String) (sent : ByteArray)
    (senderAddr : Std.Net.SocketAddress) (res : Except OwnerArmRefusal ArmResult) : IO Unit := do
  match res with
  | .ok (.recv rr) => putRecvFields r p sent senderAddr rr
  | .ok _ => r.put (p ++ "Outcome") "not-recv"
  | .error _ => r.put (p ++ "Outcome") "refused"

private def spawnArmedSelect (gateStart : Task.Join Unit) (cont : Std.Mutex Nat)
    (slotRecv : Submitted (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom))
    (slotMail? : Option (Submitted OwnerReady)) (clock : Runtime.Clock)
    (timerMs : Nat) (atNanos : Nat) :
    Task.Async (Task.Task (Except OwnerArmRefusal ArmResult)) :=
  Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStart childPush ())
    let arms := match slotMail? with
      | some sm =>
          [Runtime.SelectArm.submitted sm ArmResult.mail,
           Runtime.SelectArm.timer clock (Std.Time.Millisecond.Offset.ofNat timerMs) ArmResult.timer,
           Runtime.SelectArm.deadline clock atNanos ArmResult.deadline]
      | none =>
          [Runtime.SelectArm.timer clock (Std.Time.Millisecond.Offset.ofNat timerMs) ArmResult.timer,
           Runtime.SelectArm.deadline clock atNanos ArmResult.deadline]
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotRecv ArmResult.recv) arms
    match res with
    | .ok _ =>
        let _ ← aIO (cont.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res)

private def spawnRearmSelect (gateStart : Task.Join Unit) (cont : Std.Mutex Nat)
    (slotRecv : Submitted (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom)) :
    Task.Async (Task.Task (Except OwnerArmRefusal ArmResult)) :=
  Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStart childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotRecv ArmResult.recv) []
    match res with
    | .ok _ =>
        let _ ← aIO (cont.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res)

private def openPinned (addr : Std.Net.SocketAddress) : Task.EAsync IO.Error Udp.PinnedClient := do
  let r ← eAsync (netCapture (Udp.PinnedClient.open addr))
  match r with
  | .ok pc => pure pc
  | .error e => throw (.userError s!"open: {netKind e}")

private def sendDatagram (sender : Udp.PinnedClient) (payload : ByteArray)
    (target : Std.Net.SocketAddress) : Task.EAsync IO.Error Unit := do
  let r ← eAsync (netCapture (Udp.PinnedClient.sendTo sender payload target))
  match r with
  | .ok () => pure ()
  | .error e => throw (.userError s!"sendTo: {netKind e}")

private def closePinnedQuiet (pc : Udp.PinnedClient) : Task.EAsync IO.Error Unit := do
  let _ ← eAsync (netCapture (Udp.PinnedClient.close pc))
  pure ()

private def controls64 : Udp.RecvFromControls := { maxSize := 64, deadline := none, stop := none }

private def oa3Keys : List String := [
  "failureVoice", "ownerWorker", "ownerTokenSame",
  "aPreWc", "aPrePend", "aWinner", "aCont", "aWcPost", "aPendPost",
  "bPreWc", "bPrePend", "bWinner", "bCont", "bPendPost", "bWcPost",
  "bTakeAfterTimer", "bRearmWinner", "bRearmCont", "bTakeAfterRearm",
  "mPreWc", "mPreMailWc", "mPrePend", "mOfferControl", "mOfferData",
  "mWinner", "mCont", "mPendPost", "mWcPost", "mTakeAfterWinner", "mRearmWinner", "mRearmCont",
  "cWinner", "cCont", "cPendPost", "cWcPost", "cRearmWinner", "cTakeAfterRearm",
  "dPreWc", "dPrePend", "dBusyOutcome", "dBusyKind", "dWinner", "dCont", "dPendPost",
  "dFreshOutcome", "dFreshKind"] ++
  recvFieldNames "aRecv" ++ recvFieldNames "bRearmRecv" ++ recvFieldNames "mRearmRecv" ++
  recvFieldNames "cRearmRecv" ++ recvFieldNames "dRecv" ++ recvFieldNames "dFreshRecv"

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def natListText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

private def oa3Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let hc ← eIO Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let lane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match lane? with | some (_, i) => i | none => 999
  let ownerTokenSame := match lane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let receiverA ← openPinned (Runtime.loopback 0)
  let sender ← openPinned (Runtime.loopback 0)
  let senderAddr ← eIO (Udp.PinnedClient.localAddr sender)
  let rAddrA ← eIO (Udp.PinnedClient.localAddr receiverA)

  -- (a) datagram wins over timer and deadline arms.
  let payloadA : ByteArray := "oa3-alpha-datagram".toUTF8
  let slotARes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiverA clock controls64))
  let slotA ← match slotARes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA3 setup: recv start refused {refusalText err}")
  let contA ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartA ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowA ← eIO (Runtime.HarnessClock.now hc)
  let childA ← eAsync (spawnArmedSelect gateStartA contA slotA none clock 50 (nowA + 100000000))
  let _ ← eAsync (joinAwait gateStartA)
  let aPreWc ← eIO (Runtime.Submitted.waiterCount slotA)
  let aPrePend ← eIO (Runtime.HarnessClock.pending hc)
  sendDatagram sender payloadA rAddrA
  let aRes ← eAsync (Task.Async.await childA)
  let aWcPost ← eIO (Runtime.Submitted.waiterCount slotA)
  let aPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let aContN ← eIO (show IO Nat from contA.atomically do get)
  eIO do
    r.put "aPreWc" (natText aPreWc)
    r.put "aPrePend" (natText aPrePend)
    r.put "aWinner" (armRefusalText aRes)
    r.put "aCont" (natText aContN)
    r.put "aWcPost" (natText aWcPost)
    r.put "aPendPost" (natText aPendPost)
    putArmFields r "aRecv" payloadA senderAddr aRes

  -- (b-timer) timer wins while the receive is in flight; the datagram is recovered on re-arm.
  let payloadB : ByteArray := "oa3-bravo-datagram".toUTF8
  let slotBRes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiverA clock controls64))
  let slotB ← match slotBRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA3 setup: recv start refused {refusalText err}")
  let contB ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartB ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowB ← eIO (Runtime.HarnessClock.now hc)
  let childB ← eAsync (spawnArmedSelect gateStartB contB slotB none clock 2 (nowB + 50000000))
  let _ ← eAsync (joinAwait gateStartB)
  let bPreWc ← eIO (Runtime.Submitted.waiterCount slotB)
  let bPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let _ ← eIO (Runtime.HarnessClock.advance hc)
  let bRes ← eAsync (Task.Async.await childB)
  let bPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let bWcPost ← eIO (Runtime.Submitted.waiterCount slotB)
  let bContN ← eIO (show IO Nat from contB.atomically do get)
  let bTakeAfterTimer ← eIO (Runtime.Submitted.take? slotB)
  sendDatagram sender payloadB rAddrA
  let contB2 ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartB2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childB2 ← eAsync (spawnRearmSelect gateStartB2 contB2 slotB)
  let _ ← eAsync (joinAwait gateStartB2)
  let bRearmRes ← eAsync (Task.Async.await childB2)
  let bRearmContN ← eIO (show IO Nat from contB2.atomically do get)
  let bTakeAfterRearm ← eIO (Runtime.Submitted.take? slotB)
  eIO do
    r.put "bPreWc" (natText bPreWc)
    r.put "bPrePend" (natText bPrePend)
    r.put "bWinner" (armRefusalText bRes)
    r.put "bCont" (natText bContN)
    r.put "bPendPost" (natText bPendPost)
    r.put "bWcPost" (natText bWcPost)
    r.put "bTakeAfterTimer" (optRecvText bTakeAfterTimer)
    r.put "bRearmWinner" (armRefusalText bRearmRes)
    r.put "bRearmCont" (natText bRearmContN)
    r.put "bTakeAfterRearm" (optRecvText bTakeAfterRearm)
    putArmFields r "bRearmRecv" payloadB senderAddr bRearmRes

  -- (b-mail) mailbox wake wins while a fresh receive is in flight; the datagram is recovered on re-arm.
  let receiverM ← openPinned (Runtime.loopback 0)
  let rAddrM ← eIO (Udp.PinnedClient.localAddr receiverM)
  let wakeM ← eIO (SharedWake.new e 0)
  let attachM ← eIO (SharedWake.attach wakeM)
  let regM ← match attachM with
    | .attached reg => pure reg
    | .refused _ => throw (.userError "OA3 setup: SharedWake.attach refused")
  let qM ← eIO (Mpsc.new 8 8)
  eIO (Mpsc.attachOwner qM regM.target)
  let payloadM : ByteArray := "oa3-mail-datagram".toUTF8
  let slotRecvMRes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiverM clock controls64))
  let slotRecvM ← match slotRecvMRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA3 setup: recv start refused {refusalText err}")
  let slotMailMRes ← eAsync (Runtime.Submitted.start (Mpsc.awaitOwner qM))
  let slotMailM ← match slotMailMRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA3 setup: mail start refused {refusalText err}")
  let contM ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartM ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowM ← eIO (Runtime.HarnessClock.now hc)
  let childM ← eAsync (spawnArmedSelect gateStartM contM slotRecvM (some slotMailM) clock 50 (nowM + 100000000))
  let _ ← eAsync (joinAwait gateStartM)
  let mPreWc ← eIO (Runtime.Submitted.waiterCount slotRecvM)
  let mPreMailWc ← eIO (Runtime.Submitted.waiterCount slotMailM)
  let mPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let mOffControl ← eBase (Mpsc.tryOfferControl qM (101 : Nat))
  let mOffData ← eBase (Mpsc.tryOffer qM (201 : Nat))
  let mRes ← eAsync (Task.Async.await childM)
  let mPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let mWcPost ← eIO (Runtime.Submitted.waiterCount slotRecvM)
  let mContN ← eIO (show IO Nat from contM.atomically do get)
  let mTakeAfterWinner ← eIO (Runtime.Submitted.take? slotRecvM)
  sendDatagram sender payloadM rAddrM
  let contM2 ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartM2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childM2 ← eAsync (spawnRearmSelect gateStartM2 contM2 slotRecvM)
  let _ ← eAsync (joinAwait gateStartM2)
  let mRearmRes ← eAsync (Task.Async.await childM2)
  let mRearmContN ← eIO (show IO Nat from contM2.atomically do get)
  eIO do
    r.put "mPreWc" (natText mPreWc)
    r.put "mPreMailWc" (natText mPreMailWc)
    r.put "mPrePend" (natText mPrePend)
    r.put "mOfferControl" (offerText mOffControl)
    r.put "mOfferData" (offerText mOffData)
    r.put "mWinner" (armRefusalText mRes)
    r.put "mCont" (natText mContN)
    r.put "mPendPost" (natText mPendPost)
    r.put "mWcPost" (natText mWcPost)
    r.put "mTakeAfterWinner" (optRecvText mTakeAfterWinner)
    r.put "mRearmWinner" (armRefusalText mRearmRes)
    r.put "mRearmCont" (natText mRearmContN)
    putArmFields r "mRearmRecv" payloadM senderAddr mRearmRes

  -- (c) completed receive is skipped without consumption when an earlier expired deadline wins.
  let receiverC ← openPinned (Runtime.loopback 0)
  let rAddrC ← eIO (Udp.PinnedClient.localAddr receiverC)
  let payloadC : ByteArray := "oa3-charlie-datagram".toUTF8
  let witnessC ← eIO (Task.Join.new : IO (Task.Join Unit))
  let opC : Task.Async (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) := do
    let res ← Udp.PinnedClient.recvFromWith? receiverC clock controls64
    let push ← Task.Async.push
    aIO (Task.Join.resolve witnessC push ())
    pure res
  let slotCRes ← eAsync (Runtime.Submitted.start opC)
  let slotC ← match slotCRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA3 setup: recv start refused {refusalText err}")
  sendDatagram sender payloadC rAddrC
  let _ ← eAsync (joinAwait witnessC)
  let contC ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartC ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childC ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartC childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.deadline clock 0 ArmResult.deadline)
      [ Runtime.SelectArm.submitted slotC ArmResult.recv ]
    match res with
    | .ok _ =>
        let _ ← aIO (contC.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartC)
  let cRes ← eAsync (Task.Async.await childC)
  let cPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let cWcPost ← eIO (Runtime.Submitted.waiterCount slotC)
  let cContN ← eIO (show IO Nat from contC.atomically do get)
  let contC2 ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartC2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childC2 ← eAsync (spawnRearmSelect gateStartC2 contC2 slotC)
  let _ ← eAsync (joinAwait gateStartC2)
  let cRearmRes ← eAsync (Task.Async.await childC2)
  let cTakeAfterRearm ← eIO (Runtime.Submitted.take? slotC)
  eIO do
    r.put "cWinner" (armRefusalText cRes)
    r.put "cCont" (natText cContN)
    r.put "cPendPost" (natText cPendPost)
    r.put "cWcPost" (natText cWcPost)
    r.put "cRearmWinner" (armRefusalText cRearmRes)
    r.put "cTakeAfterRearm" (optRecvText cTakeAfterRearm)
    putArmFields r "cRearmRecv" payloadC senderAddr cRearmRes

  -- (d) concurrent second receive is .busy while the first is in flight; fresh receive after settlement.
  let receiverD ← openPinned (Runtime.loopback 0)
  let rAddrD ← eIO (Udp.PinnedClient.localAddr receiverD)
  let payloadD : ByteArray := "oa3-delta-datagram".toUTF8
  let slotDRes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiverD clock controls64))
  let slotD ← match slotDRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA3 setup: recv start refused {refusalText err}")
  let contD ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartD ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowD ← eIO (Runtime.HarnessClock.now hc)
  let childD ← eAsync (spawnArmedSelect gateStartD contD slotD none clock 50 (nowD + 100000000))
  let _ ← eAsync (joinAwait gateStartD)
  let dPreWc ← eIO (Runtime.Submitted.waiterCount slotD)
  let dPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let busyRes ← eAsync (netCapture (Udp.PinnedClient.recvFromWith? receiverD clock controls64))
  let dBusyOutcome := match busyRes with
    | .ok _ => "ok"
    | .error _ => "error"
  let dBusyKind := match busyRes with
    | .ok _ => "none"
    | .error e => netKind e
  sendDatagram sender payloadD rAddrD
  let dRes ← eAsync (Task.Async.await childD)
  let dPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let dContN ← eIO (show IO Nat from contD.atomically do get)
  let payloadFresh : ByteArray := "oa3-fresh-datagram".toUTF8
  sendDatagram sender payloadFresh rAddrD
  let freshRes ← eAsync (netCapture (Udp.PinnedClient.recvFromWith? receiverD clock controls64))
  let dFreshOutcome := match freshRes with
    | .ok _ => "ok"
    | .error _ => "error"
  let dFreshKind := match freshRes with
    | .ok _ => "none"
    | .error e => netKind e
  eIO do
    r.put "dPreWc" (natText dPreWc)
    r.put "dPrePend" (natText dPrePend)
    r.put "dBusyOutcome" dBusyOutcome
    r.put "dBusyKind" dBusyKind
    r.put "dWinner" (armRefusalText dRes)
    r.put "dCont" (natText dContN)
    r.put "dPendPost" (natText dPendPost)
    r.put "dFreshOutcome" dFreshOutcome
    r.put "dFreshKind" dFreshKind
    putArmFields r "dRecv" payloadD senderAddr dRes
    putRecvFields r "dFreshRecv" payloadFresh senderAddr freshRes

  closePinnedQuiet receiverA
  closePinnedQuiet receiverM
  closePinnedQuiet receiverC
  closePinnedQuiet receiverD
  closePinnedQuiet sender
  eIO do
    WakeRegistration.close regM
    Mpsc.destroy qM
    r.put "ownerWorker" (natText ownerWorker)
    r.put "ownerTokenSame" (boolText ownerTokenSame)

-- =====================================================================================================
-- OA4 — Close, stop, deadline teardown and selecting-task cancel settle exactly once without losing a
-- datagram.
-- =====================================================================================================

private def oa4Keys : List String := [
  "failureVoice", "ownerWorker", "ownerTokenSame",
  "aPreWc", "aPrePend", "aWinner", "aErrorKind", "aCont", "aPendPost", "aWcPost",
  "aTakeAfter", "aCloseFirst", "aCloseAgain", "aSecondSelect",
  "bPreWc", "bPrePend", "bWinner", "bErrorKind", "bCont", "bPendPost", "bWcPost", "bContFinal",
  "cPreWc", "cPrePend", "cWinner", "cErrorKind", "cCont", "cPendPost", "cWcPost",
  "dPreWc", "dPrePend", "dBusyOutcome", "dBusyKind", "dCancelValue", "dCont",
  "dWcPost", "dPendPost", "dRearmWinner", "dRearmCont"] ++
  recvFieldNames "bFreshRecv" ++ recvFieldNames "cFreshRecv" ++ recvFieldNames "dRearmRecv"

private def closeOutcomeText : Except LeanIn.Net.Error Unit → String
  | .ok () => "ok"
  | .error e => s!"error:{netKind e}"

private def oa4Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let hc ← eIO Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let lane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match lane? with | some (_, i) => i | none => 999
  let ownerTokenSame := match lane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let sender ← openPinned (Runtime.loopback 0)
  let senderAddr ← eIO (Udp.PinnedClient.localAddr sender)

  -- (a) close settles a parked wait-any-of once as .error .closed; close is idempotent.
  let receiverA ← openPinned (Runtime.loopback 0)
  let slotARes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiverA clock controls64))
  let slotA ← match slotARes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA4 setup: recv start refused {refusalText err}")
  let contA ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartA ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowA ← eIO (Runtime.HarnessClock.now hc)
  let childA ← eAsync (spawnArmedSelect gateStartA contA slotA none clock 50 (nowA + 100000000))
  let _ ← eAsync (joinAwait gateStartA)
  let aPreWc ← eIO (Runtime.Submitted.waiterCount slotA)
  let aPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let close1 ← eAsync (netCapture (Udp.PinnedClient.close receiverA))
  let aRes ← eAsync (Task.Async.await childA)
  let aPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let aWcPost ← eIO (Runtime.Submitted.waiterCount slotA)
  let aContN ← eIO (show IO Nat from contA.atomically do get)
  let aTakeAfter ← eIO (Runtime.Submitted.take? slotA)
  let close2 ← eAsync (netCapture (Udp.PinnedClient.close receiverA))
  let aSecondRes ← eAsync (Runtime.selectOwner
    (Runtime.SelectArm.submitted slotA ArmResult.recv) [])
  eIO do
    r.put "aPreWc" (natText aPreWc)
    r.put "aPrePend" (natText aPrePend)
    r.put "aWinner" (armRefusalText aRes)
    r.put "aErrorKind" (armErrorKind aRes)
    r.put "aCont" (natText aContN)
    r.put "aPendPost" (natText aPendPost)
    r.put "aWcPost" (natText aWcPost)
    r.put "aTakeAfter" (optRecvText aTakeAfter)
    r.put "aCloseFirst" (closeOutcomeText close1)
    r.put "aCloseAgain" (closeOutcomeText close2)
    r.put "aSecondSelect" (match aSecondRes with
      | .ok v => s!"ok:{armText v}"
      | .error err => s!"err:{refusalText err}")

  -- (b) teardown stop fired after a peer send; reader buffers the datagram and a fresh receive returns it.
  let receiverB ← openPinned (Runtime.loopback 0)
  let rAddrB ← eIO (Udp.PinnedClient.localAddr receiverB)
  let payloadB : ByteArray := "oa4-stop-preserved".toUTF8
  sendDatagram sender payloadB rAddrB
  let stopBCell ← eIO (Task.Join.new : IO (Task.Join Unit))
  let stopBCancel ← eIO Task.Cancel.new
  let stopB : Task.Task Unit := ⟨stopBCell, stopBCancel⟩
  let pushB ← eAsync Task.Async.push
  eIO (Task.Task.cancel stopB pushB ())
  let holdB ← eIO (Task.Join.new : IO (Task.Join Unit))
  let controlsStopB : Udp.RecvFromControls :=
    { maxSize := 64, deadline := none, stop := some stopB }
  let opB : Task.Async (Except LeanIn.Net.Error LeanIn.Net.Udp.RecvFrom) := do
    let res ← Udp.PinnedClient.recvFromWith? receiverB clock controlsStopB
    let _ ← joinAwait holdB
    pure res
  let slotBRes ← eAsync (Runtime.Submitted.start opB)
  let slotB ← match slotBRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA4 setup: recv start refused {refusalText err}")
  let contB ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartB ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowB ← eIO (Runtime.HarnessClock.now hc)
  let childB ← eAsync (spawnArmedSelect gateStartB contB slotB none clock 50 (nowB + 100000000))
  let _ ← eAsync (joinAwait gateStartB)
  let bPreWc ← eIO (Runtime.Submitted.waiterCount slotB)
  let bPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let _ ← eAsync (resolveJoin holdB ())
  let bRes ← eAsync (Task.Async.await childB)
  let bPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let bWcPost ← eIO (Runtime.Submitted.waiterCount slotB)
  let bContN ← eIO (show IO Nat from contB.atomically do get)
  eIO (Task.Task.cancel stopB pushB ())
  let bFreshRes ← eAsync (netCapture (Udp.PinnedClient.recvFromWith? receiverB clock controls64))
  let bContFinal ← eIO (show IO Nat from contB.atomically do get)
  eIO do
    r.put "bPreWc" (natText bPreWc)
    r.put "bPrePend" (natText bPrePend)
    r.put "bWinner" (armRefusalText bRes)
    r.put "bErrorKind" (armErrorKind bRes)
    r.put "bCont" (natText bContN)
    r.put "bPendPost" (natText bPendPost)
    r.put "bWcPost" (natText bWcPost)
    r.put "bContFinal" (natText bContFinal)
    putRecvFields r "bFreshRecv" payloadB senderAddr bFreshRes

  -- (c) receive deadline advanced via HarnessClock.advance settles once as .error .deadline and preserves
  -- the buffered datagram in the capacity-one slot.
  let receiverC ← openPinned (Runtime.loopback 0)
  let rAddrC ← eIO (Udp.PinnedClient.localAddr receiverC)
  let payloadC : ByteArray := "oa4-deadline-preserved".toUTF8
  let controlsDeadlineC : Udp.RecvFromControls :=
    { maxSize := 64, deadline := some (5 : Std.Time.Millisecond.Offset), stop := none }
  let slotCRes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiverC clock controlsDeadlineC))
  let slotC ← match slotCRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA4 setup: recv start refused {refusalText err}")
  let contC ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartC ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowC ← eIO (Runtime.HarnessClock.now hc)
  let childC ← eAsync (spawnArmedSelect gateStartC contC slotC none clock 50 (nowC + 100000000))
  let _ ← eAsync (joinAwait gateStartC)
  let cPreWc ← eIO (Runtime.Submitted.waiterCount slotC)
  let cPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let sendChildC ← eAsync (Task.Async.spawn (show Task.Async Unit from do
    let _ ← Udp.PinnedClient.sendTo sender payloadC rAddrC
    pure ()))
  let _ ← eIO (Runtime.HarnessClock.advance hc)
  let cRes ← eAsync (Task.Async.await childC)
  let _ ← eAsync (Task.Async.await sendChildC)
  let cPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let cWcPost ← eIO (Runtime.Submitted.waiterCount slotC)
  let cContN ← eIO (show IO Nat from contC.atomically do get)
  let cDeadlineWon := match cRes with
    | .ok (.recv (.error .deadline)) => true
    | _ => false
  let cFreshRes ← if cDeadlineWon then
      eAsync (netCapture (Udp.PinnedClient.recvFromWith? receiverC clock controls64))
    else
      pure (.error LeanIn.Net.Error.closed)
  eIO do
    r.put "cPreWc" (natText cPreWc)
    r.put "cPrePend" (natText cPrePend)
    r.put "cWinner" (armRefusalText cRes)
    r.put "cErrorKind" (armErrorKind cRes)
    r.put "cCont" (natText cContN)
    r.put "cPendPost" (natText cPendPost)
    r.put "cWcPost" (natText cWcPost)
    putRecvFields r "cFreshRecv" payloadC senderAddr cFreshRes

  -- (d) cancelling the selecting task leaves the accepted read in flight; its later datagram is recovered.
  let receiverD ← openPinned (Runtime.loopback 0)
  let rAddrD ← eIO (Udp.PinnedClient.localAddr receiverD)
  let payloadD : ByteArray := "oa4-cancel-preserved".toUTF8
  let slotDRes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiverD clock controls64))
  let slotD ← match slotDRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA4 setup: recv start refused {refusalText err}")
  let contD ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartD ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowD ← eIO (Runtime.HarnessClock.now hc)
  let childD ← eAsync (spawnArmedSelect gateStartD contD slotD none clock 50 (nowD + 100000000))
  let _ ← eAsync (joinAwait gateStartD)
  let dPreWc ← eIO (Runtime.Submitted.waiterCount slotD)
  let dPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let busyRes ← eAsync (netCapture (Udp.PinnedClient.recvFromWith? receiverD clock controls64))
  let dBusyOutcome := match busyRes with | .ok _ => "ok" | .error _ => "error"
  let dBusyKind := match busyRes with | .ok _ => "none" | .error err => netKind err
  let pushD ← eAsync Task.Async.push
  eIO (Task.Task.cancel childD pushD (.error (.spentSubmitted "cancelled")))
  let dCancelValue ← eAsync (Task.Async.await childD)
  let dContN ← eIO (show IO Nat from contD.atomically do get)
  let dWcPost ← eIO (Runtime.Submitted.waiterCount slotD)
  let dPendPost ← eIO (Runtime.HarnessClock.pending hc)
  sendDatagram sender payloadD rAddrD
  let contD2 ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartD2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childD2 ← eAsync (spawnRearmSelect gateStartD2 contD2 slotD)
  let _ ← eAsync (joinAwait gateStartD2)
  let dRearmRes ← eAsync (Task.Async.await childD2)
  let dRearmContN ← eIO (show IO Nat from contD2.atomically do get)
  eIO do
    r.put "dPreWc" (natText dPreWc)
    r.put "dPrePend" (natText dPrePend)
    r.put "dBusyOutcome" dBusyOutcome
    r.put "dBusyKind" dBusyKind
    r.put "dCancelValue" (armRefusalText dCancelValue)
    r.put "dCont" (natText dContN)
    r.put "dWcPost" (natText dWcPost)
    r.put "dPendPost" (natText dPendPost)
    r.put "dRearmWinner" (armRefusalText dRearmRes)
    r.put "dRearmCont" (natText dRearmContN)
    putArmFields r "dRearmRecv" payloadD senderAddr dRearmRes

  closePinnedQuiet receiverA
  closePinnedQuiet receiverB
  closePinnedQuiet receiverC
  closePinnedQuiet receiverD
  closePinnedQuiet sender
  eIO do
    r.put "ownerWorker" (natText ownerWorker)
    r.put "ownerTokenSame" (boolText ownerTokenSame)

-- =====================================================================================================
-- OA5 — Mailbox wake and bounded control-priority owner turn.
-- =====================================================================================================

private def oa5Keys : List String := [
  "failureVoice", "ownerWorker", "ownerTokenSame",
  "aPreWc", "aPrePend", "aOwnerArmed", "aOfferControl", "aOfferData", "aWinner", "aCont",
  "aContWorker", "aContTokenSame", "aPendPost", "aWcPost", "aTakeAfter",
  "bPreWc", "bPrePend", "bOwnerArmed", "bWinner", "bCont", "bPendPost", "bWcPost",
  "bTakePending", "bOfferLate", "bRearmWinner", "bRearmCont", "bTurnControl", "bTurnData",
  "cOfferControl", "cOfferData",
  "cT1Control", "cT1Data", "cT1Keepalive", "cT1Phase", "cT1RemainControl", "cT1RemainData",
  "cT1InFlight", "cT1SettleRemain",
  "cT2Control", "cT2Data", "cT2Keepalive", "cT2Phase", "cT2RemainControl", "cT2RemainData",
  "cT2InFlight", "cT2SettleRemain",
  "dSealedWinner", "dSealedCont", "dClosedWinner", "dClosedCont"]

private def newOwnerQueue (e : Runtime.Executor 256) (d c : Nat) :
    Task.EAsync IO.Error (Mpsc × WakeRegistration) := do
  let w ← eIO (SharedWake.new e 0)
  let att ← eIO (SharedWake.attach w)
  let reg ← match att with
    | .attached r => pure r
    | .refused _ => throw (.userError "OA5 setup: SharedWake.attach refused")
  let q ← eIO (Mpsc.new d c)
  eIO (Mpsc.attachOwner q reg.target)
  pure (q, reg)

private def oa5Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let hc ← eIO Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let lane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match lane? with | some (_, i) => i | none => 999
  let ownerTokenSame := match lane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let flushPinned : Task.EAsync IO.Error Unit := do
    let cell ← eIO (Task.Join.new : IO (Task.Join Unit))
    let push ← eAsync Task.Async.push
    let item := Task.Item.ofAction (do
      let _ ← Task.Join.resolveFirst cell push ()
      pure ())
    let _ ← eBase (lanePush e 0 item)
    let _ ← eAsync (joinAwait cell)
    pure ()

  -- (a) control and data items are offered, waking the parked mailbox arm.
  let (qA, regA) ← newOwnerQueue e 8 8
  let slotARes ← eAsync (Runtime.Submitted.start (Mpsc.awaitOwner qA))
  let slotA ← match slotARes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA5 setup: mail start refused {refusalText err}")
  flushPinned
  let contA ← eIO (Std.Mutex.new (0 : Nat))
  let aWorkerCell ← eIO (Std.Mutex.new (999 : Nat))
  let aSameCell ← eIO (Std.Mutex.new false)
  let gateStartA ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowA ← eIO (Runtime.HarnessClock.now hc)
  let childA ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartA childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotA ArmResult.mail)
      [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) ArmResult.timer,
        Runtime.SelectArm.deadline clock (nowA + 100000000) ArmResult.deadline ]
    let lane? ← Task.Async.currentOwnerLane?
    let w := match lane? with | some (_, i) => i | none => 999
    let same := match lane? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    aIO do
      aWorkerCell.atomically do set w
      aSameCell.atomically do set same
    match res with
    | .ok _ =>
        let _ ← aIO (contA.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartA)
  let aPreWc ← eIO (Runtime.Submitted.waiterCount slotA)
  let aPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let aOwnerArmed ← eBase (Mpsc.ownerArmed qA)
  let aOffControl ← eBase (Mpsc.tryOfferControl qA (101 : Nat))
  let aOffData ← eBase (Mpsc.tryOffer qA (201 : Nat))
  let aRes ← eAsync (Task.Async.await childA)
  let aPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let aWcPost ← eIO (Runtime.Submitted.waiterCount slotA)
  let aContN ← eIO (show IO Nat from contA.atomically do get)
  let aContWorker ← eIO (show IO Nat from aWorkerCell.atomically do get)
  let aContTokenSame ← eIO (show IO Bool from aSameCell.atomically do get)
  let aTakeAfter ← eIO (Runtime.Submitted.take? slotA)
  eIO do
    r.put "aPreWc" (natText aPreWc)
    r.put "aPrePend" (natText aPrePend)
    r.put "aOwnerArmed" (boolText aOwnerArmed)
    r.put "aOfferControl" (offerText aOffControl)
    r.put "aOfferData" (offerText aOffData)
    r.put "aWinner" (armRefusalText aRes)
    r.put "aCont" (natText aContN)
    r.put "aContWorker" (natText aContWorker)
    r.put "aContTokenSame" (boolText aContTokenSame)
    r.put "aPendPost" (natText aPendPost)
    r.put "aWcPost" (natText aWcPost)
    r.put "aTakeAfter" (optText readyText aTakeAfter)
  eIO do
    WakeRegistration.close regA
    Mpsc.destroy qA

  -- (b) timer wins while the mailbox await is pending; control arrives later and is retained.
  let (qB, regB) ← newOwnerQueue e 8 8
  let slotBRes ← eAsync (Runtime.Submitted.start (Mpsc.awaitOwner qB))
  let slotB ← match slotBRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA5 setup: mail start refused {refusalText err}")
  flushPinned
  let contB ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartB ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowB ← eIO (Runtime.HarnessClock.now hc)
  let childB ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartB childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotB ArmResult.mail)
      [ Runtime.SelectArm.timer clock (2 : Std.Time.Millisecond.Offset) ArmResult.timer,
        Runtime.SelectArm.deadline clock (nowB + 50000000) ArmResult.deadline ]
    match res with
    | .ok _ =>
        let _ ← aIO (contB.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartB)
  let bPreWc ← eIO (Runtime.Submitted.waiterCount slotB)
  let bPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let bOwnerArmed ← eBase (Mpsc.ownerArmed qB)
  let _ ← eIO (Runtime.HarnessClock.advance hc)
  let bRes ← eAsync (Task.Async.await childB)
  let bPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let bWcPost ← eIO (Runtime.Submitted.waiterCount slotB)
  let bContN ← eIO (show IO Nat from contB.atomically do get)
  let bTakePending ← eIO (Runtime.Submitted.take? slotB)
  let bOffLate ← eBase (Mpsc.tryOfferControl qB (7 : Nat))
  let contB2 ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartB2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childB2 ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartB2 childPush ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotB ArmResult.mail) []
    match res with
    | .ok _ =>
        let _ ← aIO (contB2.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartB2)
  let bRearmRes ← eAsync (Task.Async.await childB2)
  let bRearmContN ← eIO (show IO Nat from contB2.atomically do get)
  let bTurn ← eIO (MpscControl.turn (γ := Nat) (α := Nat) qB 4 4 false)
  let _ ← eBase (Mpsc.settleInFlight qB (bTurn.control.length + bTurn.data.length))
  eIO do
    r.put "bPreWc" (natText bPreWc)
    r.put "bPrePend" (natText bPrePend)
    r.put "bOwnerArmed" (boolText bOwnerArmed)
    r.put "bWinner" (armRefusalText bRes)
    r.put "bCont" (natText bContN)
    r.put "bPendPost" (natText bPendPost)
    r.put "bWcPost" (natText bWcPost)
    r.put "bTakePending" (optText readyText bTakePending)
    r.put "bOfferLate" (offerText bOffLate)
    r.put "bRearmWinner" (armRefusalText bRearmRes)
    r.put "bRearmCont" (natText bRearmContN)
    r.put "bTurnControl" (natListText bTurn.control)
    r.put "bTurnData" (natListText bTurn.data)
  eIO do
    WakeRegistration.close regB
    Mpsc.destroy qB

  -- (c) bounded control-priority turn over two turns: at most maxControl control before maxData data.
  let (qC, regC) ← newOwnerQueue e 16 16
  let cOffControl ← eBase (Mpsc.tryOfferControl qC (1 : Nat))
  let _ ← eBase (Mpsc.tryOfferControl qC (2 : Nat))
  let _ ← eBase (Mpsc.tryOfferControl qC (3 : Nat))
  let cOffData ← eBase (Mpsc.tryOffer qC (10 : Nat))
  let _ ← eBase (Mpsc.tryOffer qC (11 : Nat))
  let _ ← eBase (Mpsc.tryOffer qC (12 : Nat))
  let t1 ← eIO (MpscControl.turn (γ := Nat) (α := Nat) qC 2 2 true)
  let cT1RemainControl ← eBase (Mpsc.controlCount qC)
  let cT1RemainData ← eBase (Mpsc.dataCount qC)
  let cT1InFlight ← eBase (Mpsc.inFlight qC)
  let cT1SettleRemain ← eBase (Mpsc.settleInFlight qC (t1.control.length + t1.data.length))
  let t2 ← eIO (MpscControl.turn (γ := Nat) (α := Nat) qC 2 2 false)
  let cT2RemainControl ← eBase (Mpsc.controlCount qC)
  let cT2RemainData ← eBase (Mpsc.dataCount qC)
  let cT2InFlight ← eBase (Mpsc.inFlight qC)
  let cT2SettleRemain ← eBase (Mpsc.settleInFlight qC (t2.control.length + t2.data.length))
  eIO do
    r.put "cOfferControl" (offerText cOffControl)
    r.put "cOfferData" (offerText cOffData)
    r.put "cT1Control" (natListText t1.control)
    r.put "cT1Data" (natListText t1.data)
    r.put "cT1Keepalive" (boolText t1.keepaliveDue)
    r.put "cT1Phase" (phaseText t1.phase)
    r.put "cT1RemainControl" (natText cT1RemainControl.toNat)
    r.put "cT1RemainData" (natText cT1RemainData.toNat)
    r.put "cT1InFlight" (natText cT1InFlight.toNat)
    r.put "cT1SettleRemain" (natText cT1SettleRemain.toNat)
    r.put "cT2Control" (natListText t2.control)
    r.put "cT2Data" (natListText t2.data)
    r.put "cT2Keepalive" (boolText t2.keepaliveDue)
    r.put "cT2Phase" (phaseText t2.phase)
    r.put "cT2RemainControl" (natText cT2RemainControl.toNat)
    r.put "cT2RemainData" (natText cT2RemainData.toNat)
    r.put "cT2InFlight" (natText cT2InFlight.toNat)
    r.put "cT2SettleRemain" (natText cT2SettleRemain.toNat)
  eIO do
    WakeRegistration.close regC
    Mpsc.destroy qC

  -- (d) sealed and closed OwnerReady episodes.
  let (qS, regS) ← newOwnerQueue e 4 4
  eIO (Mpsc.sealData qS)
  let slotSRes ← eAsync (Runtime.Submitted.start (Mpsc.awaitOwner qS))
  let slotS ← match slotSRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA5 setup: mail start refused {refusalText err}")
  flushPinned
  let contS ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartS ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childS ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartS childPush ())
    let res ← Runtime.selectOwner (Runtime.SelectArm.submitted slotS ArmResult.mail) []
    match res with
    | .ok _ =>
        let _ ← aIO (contS.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartS)
  let dSealedRes ← eAsync (Task.Async.await childS)
  let dSealedCont ← eIO (show IO Nat from contS.atomically do get)
  let (qZ, regZ) ← newOwnerQueue e 4 4
  eIO (Mpsc.destroy qZ)
  let slotZRes ← eAsync (Runtime.Submitted.start (Mpsc.awaitOwner qZ))
  let slotZ ← match slotZRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA5 setup: mail start refused {refusalText err}")
  flushPinned
  let contZ ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartZ ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childZ ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let childPush ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartZ childPush ())
    let res ← Runtime.selectOwner (Runtime.SelectArm.submitted slotZ ArmResult.mail) []
    match res with
    | .ok _ =>
        let _ ← aIO (contZ.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartZ)
  let dClosedRes ← eAsync (Task.Async.await childZ)
  let dClosedCont ← eIO (show IO Nat from contZ.atomically do get)
  eIO do
    r.put "dSealedWinner" (armRefusalText dSealedRes)
    r.put "dSealedCont" (natText dSealedCont)
    r.put "dClosedWinner" (armRefusalText dClosedRes)
    r.put "dClosedCont" (natText dClosedCont)
    WakeRegistration.close regS
    WakeRegistration.close regZ
    Mpsc.destroy qS
    Mpsc.destroy qZ
    r.put "ownerWorker" (natText ownerWorker)
    r.put "ownerTokenSame" (boolText ownerTokenSame)

-- =====================================================================================================
-- OA6 — Absolute deadline readiness, timer retirement, idle park and zero-length edges.
-- =====================================================================================================

private def oa6Keys : List String := [
  "failureVoice", "now0",
  "d1Winner", "d2Winner", "d3Winner", "d4Winner", "d3TakeAfter", "d4TakeAfter",
  "d1Pending", "d2Pending", "d3Pending", "d4Pending", "dAdvanceAfter",
  "bPrePending", "bAfterWaitPending", "bAfterWaitCont", "bAdvance", "bWinner",
  "bCont", "bContPend", "bPendingAfter", "bAdvanceAgain",
  "b2NowAtArm", "b2AtNanos", "b2PrePending", "b2Advance", "b2Winner",
  "b2Cont", "b2NowAfter", "b2PendingAfter", "b2AdvanceAgain",
  "cPrePending", "cCellWc", "cWinner", "cCont", "cContPend",
  "cLateAdvance", "cLateCont", "cPendingAfter",
  "uPreWc", "uPrePend", "uWinner", "uCont", "uPendPost", "uWcPost",
  "uSecondOutcome", "uSecondKind", "uOwnerWorker", "uOwnerTokenSame"] ++
  recvFieldNames "uRecv" ++ recvFieldNames "uSecondRecv"

private def makePrecompletedSlot (value : Nat) : Task.Async (Submitted Nat) := do
  let witness ← aIO (Task.Join.new : IO (Task.Join Unit))
  let res ← Runtime.Submitted.start (show Task.Async Nat from do
    let push ← Task.Async.push
    aIO (Task.Join.resolveFirst witness push ())
    pure value)
  match res with
  | .ok s =>
      let _ ← joinAwait witness
      pure s
  | .error err =>
      Task.Async.ofIO (throw (IO.userError s!"OA6 setup: Submitted.start refused {refusalText err}"))

private def oa6PureProgram (r : Rec) : Task.Async Unit := do
  let hc ← aIO Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let warmCancel ← aIO Task.Cancel.new
  aIO (clock.schedule (1 : Std.Time.Millisecond.Offset) warmCancel (pure ()))
  let _ ← aIO (Runtime.HarnessClock.advance hc)
  let now0 ← aIO (Runtime.HarnessClock.now hc)

  -- (a) immediate readiness of deadline at now and at now - 1, with list order varying.
  let cellR ← aIO (Task.Join.resolved (α := String) "cellReady")
  let r1 ← Runtime.selectOwner
    (Runtime.SelectArm.deadline clock now0 "deadlineNow")
    [ Runtime.SelectArm.cell cellR (fun s => s!"cell:{s}") ]
  let d1Pending ← aIO (Runtime.HarnessClock.pending hc)
  let r2 ← Runtime.selectOwner
    (Runtime.SelectArm.cell cellR (fun s => s!"cell:{s}"))
    [ Runtime.SelectArm.deadline clock (now0 - 1) "deadlinePast" ]
  let d2Pending ← aIO (Runtime.HarnessClock.pending hc)
  let pre1 ← makePrecompletedSlot 41
  let r3 ← Runtime.selectOwner
    (Runtime.SelectArm.deadline clock (now0 - 1) "deadlinePast")
    [ Runtime.SelectArm.submitted pre1 (fun n => s!"submitted:{n}") ]
  let d3Pending ← aIO (Runtime.HarnessClock.pending hc)
  let d3Take ← aIO (Runtime.Submitted.take? pre1)
  let pre2 ← makePrecompletedSlot 42
  let r4 ← Runtime.selectOwner
    (Runtime.SelectArm.submitted pre2 (fun n => s!"submitted:{n}"))
    [ Runtime.SelectArm.deadline clock now0 "deadlineNow" ]
  let d4Pending ← aIO (Runtime.HarnessClock.pending hc)
  let d4Take ← aIO (Runtime.Submitted.take? pre2)
  let dAdv ← aIO (Runtime.HarnessClock.advance hc)
  aIO do
    r.put "now0" (natText now0)
    r.put "d1Winner" (selText r1)
    r.put "d2Winner" (selText r2)
    r.put "d3Winner" (selText r3)
    r.put "d4Winner" (selText r4)
    r.put "d3TakeAfter" (optText natText d3Take)
    r.put "d4TakeAfter" (optText natText d4Take)
    r.put "d1Pending" (natText d1Pending)
    r.put "d2Pending" (natText d2Pending)
    r.put "d3Pending" (natText d3Pending)
    r.put "d4Pending" (natText d4Pending)
    r.put "dAdvanceAfter" (boolText dAdv)

  -- (b) future deadline: parked idle select holds one pending timer; checkpoint then advance fires once.
  let idleCell ← aIO (Task.Join.new : IO (Task.Join Nat))
  let contB ← aIO (Std.Mutex.new (0 : Nat))
  let pendCellB ← aIO (Std.Mutex.new (999 : Nat))
  let gateStartB ← aIO (Task.Join.new : IO (Task.Join Unit))
  let atB := now0 + 10000000
  let childB ← Task.Async.spawn (show Task.Async String from do
    let p ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartB p ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.deadline clock atB "deadline10")
      [ Runtime.SelectArm.cell idleCell (fun _ => "cellIdle") ]
    let pend ← aIO (Runtime.HarnessClock.pending hc)
    aIO (pendCellB.atomically do set pend)
    let _ ← match res with
      | .ok _ => aIO (contB.atomically do modify (fun n => n + 1))
      | .error _ => pure ()
    pure (selText res))
  let _ ← joinAwait gateStartB
  let bPrePending ← aIO (Runtime.HarnessClock.pending hc)
  let checkpoint : Task.Async Unit := do
    let yg ← aIO (Task.Join.new : IO (Task.Join Unit))
    let yc ← Task.Async.spawn (show Task.Async Unit from do
      let p ← Task.Async.push
      aIO (Task.Join.resolveFirst yg p ())
      pure ())
    let _ ← joinAwait yg
    let _ ← Task.Async.await yc
    pure ()
  let _ ← checkpoint
  let _ ← checkpoint
  let _ ← checkpoint
  let bAfterWaitPending ← aIO (Runtime.HarnessClock.pending hc)
  let bAfterWaitCont ← aIO (show IO Nat from contB.atomically do get)
  let bAdv := ← aIO (Runtime.HarnessClock.advance hc)
  let bWinner ← Task.Async.await childB
  let bCont ← aIO (show IO Nat from contB.atomically do get)
  let bContPend ← aIO (show IO Nat from pendCellB.atomically do get)
  let bPendingAfter ← aIO (Runtime.HarnessClock.pending hc)
  let bAdvAgain := ← aIO (Runtime.HarnessClock.advance hc)
  aIO do
    r.put "bPrePending" (natText bPrePending)
    r.put "bAfterWaitPending" (natText bAfterWaitPending)
    r.put "bAfterWaitCont" (natText bAfterWaitCont)
    r.put "bAdvance" (boolText bAdv)
    r.put "bWinner" bWinner
    r.put "bCont" (natText bCont)
    r.put "bContPend" (natText bContPend)
    r.put "bPendingAfter" (natText bPendingAfter)
    r.put "bAdvanceAgain" (boolText bAdvAgain)

  -- (b2) a one-nanosecond remainder arms a 1 ms timer; advance reaches at least the deadline, never earlier.
  let b2Now := ← aIO (Runtime.HarnessClock.now hc)
  let b2At := b2Now + 1
  let contB2 ← aIO (Std.Mutex.new (0 : Nat))
  let gateStartB2 ← aIO (Task.Join.new : IO (Task.Join Unit))
  let childB2 ← Task.Async.spawn (show Task.Async String from do
    let p ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartB2 p ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.deadline clock b2At "deadlineDelta") []
    let _ ← match res with
      | .ok _ => aIO (contB2.atomically do modify (fun n => n + 1))
      | .error _ => pure ()
    pure (selText res))
  let _ ← joinAwait gateStartB2
  let b2PrePending ← aIO (Runtime.HarnessClock.pending hc)
  let b2NowAtArm := ← aIO (Runtime.HarnessClock.now hc)
  let b2Adv := ← aIO (Runtime.HarnessClock.advance hc)
  let b2Winner ← Task.Async.await childB2
  let b2Cont ← aIO (show IO Nat from contB2.atomically do get)
  let b2NowAfter ← aIO (Runtime.HarnessClock.now hc)
  let b2PendingAfter ← aIO (Runtime.HarnessClock.pending hc)
  let b2AdvAgain := ← aIO (Runtime.HarnessClock.advance hc)
  aIO do
    r.put "b2NowAtArm" (natText b2NowAtArm)
    r.put "b2AtNanos" (natText b2At)
    r.put "b2PrePending" (natText b2PrePending)
    r.put "b2Advance" (boolText b2Adv)
    r.put "b2Winner" b2Winner
    r.put "b2Cont" (natText b2Cont)
    r.put "b2NowAfter" (natText b2NowAfter)
    r.put "b2PendingAfter" (natText b2PendingAfter)
    r.put "b2AdvanceAgain" (boolText b2AdvAgain)

  -- (c) another arm wins; the losing future deadline retires synchronously and a later advance is inert.
  let cellC ← aIO (Task.Join.new : IO (Task.Join Nat))
  let contC ← aIO (Std.Mutex.new (0 : Nat))
  let pendCellC ← aIO (Std.Mutex.new (999 : Nat))
  let gateStartC ← aIO (Task.Join.new : IO (Task.Join Unit))
  let nowC ← aIO (Runtime.HarnessClock.now hc)
  let childC ← Task.Async.spawn (show Task.Async String from do
    let p ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartC p ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.cell cellC (fun n => s!"cell:{n}"))
      [ Runtime.SelectArm.deadline clock (nowC + 10000000) "deadlineLate" ]
    let pend ← aIO (Runtime.HarnessClock.pending hc)
    aIO (pendCellC.atomically do set pend)
    let _ ← match res with
      | .ok _ => aIO (contC.atomically do modify (fun n => n + 1))
      | .error _ => pure ()
    pure (selText res))
  let _ ← joinAwait gateStartC
  let cPrePending ← aIO (Runtime.HarnessClock.pending hc)
  let cCellWc ← aIO (Task.Join.waiterCount cellC)
  let _ ← resolveJoin cellC 5
  let cWinner ← Task.Async.await childC
  let cCont ← aIO (show IO Nat from contC.atomically do get)
  let cContPend ← aIO (show IO Nat from pendCellC.atomically do get)
  let cLateAdv := ← aIO (Runtime.HarnessClock.advance hc)
  let cLateCont ← aIO (show IO Nat from contC.atomically do get)
  let cPendingAfter ← aIO (Runtime.HarnessClock.pending hc)
  aIO do
    r.put "cPrePending" (natText cPrePending)
    r.put "cCellWc" (natText cCellWc)
    r.put "cWinner" cWinner
    r.put "cCont" (natText cCont)
    r.put "cContPend" (natText cContPend)
    r.put "cLateAdvance" (boolText cLateAdv)
    r.put "cLateCont" (natText cLateCont)
    r.put "cPendingAfter" (natText cPendingAfter)

private def oa6UdpActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let hc ← eIO Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let lane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match lane? with | some (_, i) => i | none => 999
  let ownerTokenSame := match lane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let receiver ← openPinned (Runtime.loopback 0)
  let sender ← openPinned (Runtime.loopback 0)
  let senderAddr ← eIO (Udp.PinnedClient.localAddr sender)
  let rAddr ← eIO (Udp.PinnedClient.localAddr receiver)
  let payload : ByteArray := "oa6-zero-length-datagram".toUTF8
  let controlsZero : Udp.RecvFromControls := { maxSize := 0, deadline := none, stop := none }
  let slotRes ← eAsync (Runtime.Submitted.start
    (Udp.PinnedClient.recvFromWith? receiver clock controlsZero))
  let slot ← match slotRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA6 setup: recv start refused {refusalText err}")
  let cont ← eIO (Std.Mutex.new (0 : Nat))
  let gateStart ← eIO (Task.Join.new : IO (Task.Join Unit))
  let now ← eIO (Runtime.HarnessClock.now hc)
  let child ← eAsync (spawnArmedSelect gateStart cont slot none clock 50 (now + 100000000))
  let _ ← eAsync (joinAwait gateStart)
  let uPreWc ← eIO (Runtime.Submitted.waiterCount slot)
  let uPrePend ← eIO (Runtime.HarnessClock.pending hc)
  sendDatagram sender payload rAddr
  let uRes ← eAsync (Task.Async.await child)
  let uCont ← eIO (show IO Nat from cont.atomically do get)
  let uPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let uWcPost ← eIO (Runtime.Submitted.waiterCount slot)
  let payload2 : ByteArray := "oa6-after-zero-receive".toUTF8
  sendDatagram sender payload2 rAddr
  let secondRes ← eAsync (netCapture (Udp.PinnedClient.recvFromWith? receiver clock controls64))
  let uSecondOutcome := match secondRes with | .ok _ => "ok" | .error _ => "error"
  let uSecondKind := match secondRes with | .ok _ => "none" | .error err => netKind err
  closePinnedQuiet receiver
  closePinnedQuiet sender
  eIO do
    r.put "uPreWc" (natText uPreWc)
    r.put "uPrePend" (natText uPrePend)
    r.put "uWinner" (armRefusalText uRes)
    r.put "uCont" (natText uCont)
    r.put "uPendPost" (natText uPendPost)
    r.put "uWcPost" (natText uWcPost)
    r.put "uSecondOutcome" uSecondOutcome
    r.put "uSecondKind" uSecondKind
    r.put "uOwnerWorker" (natText ownerWorker)
    r.put "uOwnerTokenSame" (boolText ownerTokenSame)
    putArmFields r "uRecv" payload senderAddr uRes
    putRecvFields r "uSecondRecv" payload2 senderAddr secondRes

-- =====================================================================================================
-- OA7 — Owner-route placement under a foreign/shared resume context and no-shared-fallback on refused
-- owner admission.
-- =====================================================================================================

private def oa7Keys : List String := [
  "failureVoice", "ownerTid", "ownerWorker", "ownerTokenSame",
  "aTimerPreWc", "aTimerPrePend", "aTimerWinner", "aTimerCont",
  "aTimerWorker", "aTimerTokenSame", "aTimerPendPost",
  "aOpWinner", "aOpCont", "aOpWorker", "aOpTokenSame",
  "aOpOpWorker", "aOpOpTokenSame", "aOpChildWorker", "aOpChildTokenSame", "aOpActionTid", "aOpTakeAfter",
  "aRecvPreWc", "aRecvPrePend", "aRecvWinner", "aRecvCont",
  "aRecvWorker", "aRecvTokenSame", "aRecvPendPost",
  "aForeignPushes",
  "bPreWc", "bPrePend", "bWinnerCont", "bCancelValue", "bWcPost", "bPendPost",
  "bForeignPushes", "bRefusedRouteCalls"] ++
  recvFieldNames "aRecv"

private def oa7Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ownerTid ← eIO (do let t ← IO.getTID; pure t.toNat)
  let lane? ← eAsync Task.Async.currentOwnerLane?
  let ownerWorker := match lane? with | some (_, i) => i | none => 999
  let ownerTokenSame := match lane? with
    | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
    | none => false
  let hc ← eIO Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let shared := Runtime.sharedPush e
  let countA ← eIO (AtomicUInt64.new 0)
  let countB ← eIO (AtomicUInt64.new 0)
  let routeCallsB ← eIO (AtomicUInt64.new 0)
  let countingPush (counter : AtomicUInt64) : Task.Item → BaseIO Unit := fun it => do
    let _ ← AtomicUInt64.fetchAddRelaxed counter 1
    shared it
  let refuseRoute : Task.Item → BaseIO Sched.Executor.PinnedAdmission := fun _ => do
    let _ ← AtomicUInt64.fetchAddRelaxed routeCallsB 1
    pure .refused
  let modA : Task.Ctx → Task.Ctx := fun ctx =>
    let cnt := countingPush countA
    { ctx with resume := cnt, routeAt := fun _ => cnt, resumeShared := cnt }
  let modB : Task.Ctx → Task.Ctx := fun ctx =>
    let cnt := countingPush countB
    { ctx with resume := cnt, routeAt := fun _ => cnt, resumeShared := cnt,
               ownerWake := some (fun _ it => refuseRoute it) }

  -- (a1) gated op using ctx.resume and Task.Async.spawn, plus a parked select over its submitted arm.
  let gate1 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let opWorkerCell ← eIO (Std.Mutex.new (999 : Nat))
  let opSameCell ← eIO (Std.Mutex.new false)
  let childWorkerCell ← eIO (Std.Mutex.new (999 : Nat))
  let childSameCell ← eIO (Std.Mutex.new false)
  let actionTidCell ← eIO (Std.Mutex.new (0 : Nat))
  let op1 : Task.Async Nat := do
    let push ← Task.Async.push
    let child ← Task.Async.spawn (show Task.Async String from do
      let cl? ← Task.Async.currentOwnerLane?
      let cw := match cl? with | some (_, i) => i | none => 999
      let cs := match cl? with
        | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
        | none => false
      aIO do
        childWorkerCell.atomically do set cw
        childSameCell.atomically do set cs
      pure "child")
    let _ ← Task.Async.await child
    let actCell ← aIO (Task.Join.new : IO (Task.Join Unit))
    let actItem := Task.Item.ofAction (do
      let t ← IO.getTID
      actionTidCell.atomically do set t.toNat
      let _ ← Task.Join.resolveFirst actCell (lanePush e 0) ()
      pure ())
    push actItem
    let _ ← joinAwait actCell
    let ol? ← Task.Async.currentOwnerLane?
    let ow := match ol? with | some (_, i) => i | none => 999
    let os := match ol? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    aIO do
      opWorkerCell.atomically do set ow
      opSameCell.atomically do set os
    let _ ← joinAwait gate1
    pure 77
  let slot1Res ← eAsync (scopedCtx modA
    (show Task.Async (Except OwnerArmRefusal (Submitted Nat)) from Runtime.Submitted.start op1))
  let slot1 ← match slot1Res with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA7 setup: op Submitted.start refused {refusalText err}")

  -- timer wins under the foreign resume context; slot1 remains unconsumed.
  let timerCont ← eIO (Std.Mutex.new (0 : Nat))
  let timerWorkerCell ← eIO (Std.Mutex.new (999 : Nat))
  let timerSameCell ← eIO (Std.Mutex.new false)
  let gateStartT ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowT ← eIO (Runtime.HarnessClock.now hc)
  let childT ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let p ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartT p ())
    let res ← scopedCtx modA (show Task.Async (Except OwnerArmRefusal ArmResult) from
      Runtime.selectOwner
        (Runtime.SelectArm.submitted slot1 ArmResult.num)
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) ArmResult.timer,
          Runtime.SelectArm.deadline clock (nowT + 50000000) ArmResult.deadline ])
    let cl? ← Task.Async.currentOwnerLane?
    let w := match cl? with | some (_, i) => i | none => 999
    let same := match cl? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    aIO do
      timerWorkerCell.atomically do set w
      timerSameCell.atomically do set same
    match res with
    | .ok _ =>
        let _ ← aIO (timerCont.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartT)
  let aTimerPreWc ← eIO (Runtime.Submitted.waiterCount slot1)
  let aTimerPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let _ ← eIO (Runtime.HarnessClock.advance hc)
  let aTimerRes ← eAsync (Task.Async.await childT)
  let aTimerContN ← eIO (show IO Nat from timerCont.atomically do get)
  let aTimerWorker ← eIO (show IO Nat from timerWorkerCell.atomically do get)
  let aTimerSame ← eIO (show IO Bool from timerSameCell.atomically do get)
  let aTimerPendPost ← eIO (Runtime.HarnessClock.pending hc)

  -- op1 completes and its submitted arm wins under the foreign resume context.
  let opCont ← eIO (Std.Mutex.new (0 : Nat))
  let opContWorkerCell ← eIO (Std.Mutex.new (999 : Nat))
  let opContSameCell ← eIO (Std.Mutex.new false)
  let gateStartOp ← eIO (Task.Join.new : IO (Task.Join Unit))
  let childOp ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let p ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartOp p ())
    let res ← scopedCtx modA (show Task.Async (Except OwnerArmRefusal ArmResult) from
      Runtime.selectOwner (Runtime.SelectArm.submitted slot1 ArmResult.num) [])
    let cl? ← Task.Async.currentOwnerLane?
    let w := match cl? with | some (_, i) => i | none => 999
    let same := match cl? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    aIO do
      opContWorkerCell.atomically do set w
      opContSameCell.atomically do set same
    match res with
    | .ok _ =>
        let _ ← aIO (opCont.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartOp)
  let _ ← eAsync (resolveJoin gate1 ())
  let aOpRes ← eAsync (Task.Async.await childOp)
  let aOpContN ← eIO (show IO Nat from opCont.atomically do get)
  let aOpContWorker ← eIO (show IO Nat from opContWorkerCell.atomically do get)
  let aOpContSame ← eIO (show IO Bool from opContSameCell.atomically do get)
  let aOpOpWorker ← eIO (show IO Nat from opWorkerCell.atomically do get)
  let aOpOpSame ← eIO (show IO Bool from opSameCell.atomically do get)
  let aOpChildWorker ← eIO (show IO Nat from childWorkerCell.atomically do get)
  let aOpChildSame ← eIO (show IO Bool from childSameCell.atomically do get)
  let aOpActionTid ← eIO (show IO Nat from actionTidCell.atomically do get)
  let aOpTake ← eIO (Runtime.Submitted.take? slot1)

  -- recvFromWith? retained-reader op under the foreign resume context.
  let receiver ← openPinned (Runtime.loopback 0)
  let sender ← openPinned (Runtime.loopback 0)
  let senderAddr ← eIO (Udp.PinnedClient.localAddr sender)
  let rAddr ← eIO (Udp.PinnedClient.localAddr receiver)
  let payload : ByteArray := "oa7-recv-reader-op".toUTF8
  let slotRecvRes ← eAsync (scopedCtx modA
    (Runtime.Submitted.start (Udp.PinnedClient.recvFromWith? receiver clock controls64)))
  let slotRecv ← match slotRecvRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA7 setup: recv start refused {refusalText err}")
  let recvCont ← eIO (Std.Mutex.new (0 : Nat))
  let recvWorkerCell ← eIO (Std.Mutex.new (999 : Nat))
  let recvSameCell ← eIO (Std.Mutex.new false)
  let gateStartR ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowR ← eIO (Runtime.HarnessClock.now hc)
  let childR ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let p ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartR p ())
    let res ← scopedCtx modA (show Task.Async (Except OwnerArmRefusal ArmResult) from
      Runtime.selectOwner
        (Runtime.SelectArm.submitted slotRecv ArmResult.recv)
        [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) ArmResult.timer,
          Runtime.SelectArm.deadline clock (nowR + 100000000) ArmResult.deadline ])
    let cl? ← Task.Async.currentOwnerLane?
    let w := match cl? with | some (_, i) => i | none => 999
    let same := match cl? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    aIO do
      recvWorkerCell.atomically do set w
      recvSameCell.atomically do set same
    match res with
    | .ok _ =>
        let _ ← aIO (recvCont.atomically do modify (fun n => n + 1))
        pure res
    | .error _ => pure res))
  let _ ← eAsync (joinAwait gateStartR)
  let aRecvPreWc ← eIO (Runtime.Submitted.waiterCount slotRecv)
  let aRecvPrePend ← eIO (Runtime.HarnessClock.pending hc)
  sendDatagram sender payload rAddr
  let aRecvRes ← eAsync (Task.Async.await childR)
  let aRecvContN ← eIO (show IO Nat from recvCont.atomically do get)
  let aRecvWorker ← eIO (show IO Nat from recvWorkerCell.atomically do get)
  let aRecvSame ← eIO (show IO Bool from recvSameCell.atomically do get)
  let aRecvPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let aCountA ← eBase (AtomicUInt64.loadAcquire countA)
  closePinnedQuiet receiver
  closePinnedQuiet sender

  -- (b) refusing owner route: admission discarded, no shared fallback, no continuation.
  let neverGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let opNever : Task.Async Nat := do
    let _ ← joinAwait neverGate
    pure 88
  let slotNeverRes ← eAsync (scopedCtx modB
    (show Task.Async (Except OwnerArmRefusal (Submitted Nat)) from
      Runtime.Submitted.start opNever))
  let slotNever ← match slotNeverRes with
    | .ok s => pure s
    | .error err => throw (.userError s!"OA7 setup: refusing-route start refused {refusalText err}")
  let contNever ← eIO (Std.Mutex.new (0 : Nat))
  let gateStartB ← eIO (Task.Join.new : IO (Task.Join Unit))
  let nowB ← eIO (Runtime.HarnessClock.now hc)
  let childB ← eAsync (Task.Async.spawn (show Task.Async String from do
    let p ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStartB p ())
    let res ← scopedCtx modB (show Task.Async (Except OwnerArmRefusal ArmResult) from
      Runtime.selectOwner
        (Runtime.SelectArm.submitted slotNever ArmResult.num)
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) ArmResult.timer,
          Runtime.SelectArm.deadline clock (nowB + 10000000) ArmResult.deadline ])
    match res with
    | .ok _ =>
        let _ ← aIO (contNever.atomically do modify (fun n => n + 1))
        pure (armRefusalText res)
    | .error _ => pure (armRefusalText res)))
  let _ ← eAsync (joinAwait gateStartB)
  let bPreWc ← eIO (Runtime.Submitted.waiterCount slotNever)
  let bPrePend ← eIO (Runtime.HarnessClock.pending hc)
  let witnessCancel ← eIO Task.Cancel.new
  let witnessCell ← eIO (Task.Join.new : IO (Task.Join Unit))
  let _ ← eIO (clock.scheduleCancel (Std.Time.Millisecond.Offset.ofNat 7) witnessCancel
    (do
      let _ ← Task.Join.resolveFirst witnessCell (lanePush e 0) ()
      pure ())
    (pure ()))
  let _ ← eIO (Runtime.HarnessClock.advance hc)
  let _ ← eIO (Runtime.HarnessClock.advance hc)
  let _ ← eAsync (joinAwait witnessCell)
  let bWinnerCont ← eIO (show IO Nat from contNever.atomically do get)
  let bCallsV ← eBase (AtomicUInt64.loadAcquire routeCallsB)
  let pushB ← eAsync Task.Async.push
  eIO (Task.Task.cancel childB pushB "cancelled")
  let bCancelValue ← eAsync (Task.Async.await childB)
  let bWcPost ← eIO (Runtime.Submitted.waiterCount slotNever)
  let bPendPost ← eIO (Runtime.HarnessClock.pending hc)
  let bCountB ← eBase (AtomicUInt64.loadAcquire countB)
  eIO do
    r.put "ownerTid" (natText ownerTid)
    r.put "ownerWorker" (natText ownerWorker)
    r.put "ownerTokenSame" (boolText ownerTokenSame)
    r.put "aTimerPreWc" (natText aTimerPreWc)
    r.put "aTimerPrePend" (natText aTimerPrePend)
    r.put "aTimerWinner" (armRefusalText aTimerRes)
    r.put "aTimerCont" (natText aTimerContN)
    r.put "aTimerWorker" (natText aTimerWorker)
    r.put "aTimerTokenSame" (boolText aTimerSame)
    r.put "aTimerPendPost" (natText aTimerPendPost)
    r.put "aOpWinner" (armRefusalText aOpRes)
    r.put "aOpCont" (natText aOpContN)
    r.put "aOpWorker" (natText aOpContWorker)
    r.put "aOpTokenSame" (boolText aOpContSame)
    r.put "aOpOpWorker" (natText aOpOpWorker)
    r.put "aOpOpTokenSame" (boolText aOpOpSame)
    r.put "aOpChildWorker" (natText aOpChildWorker)
    r.put "aOpChildTokenSame" (boolText aOpChildSame)
    r.put "aOpActionTid" (natText aOpActionTid)
    r.put "aOpTakeAfter" (optText natText aOpTake)
    r.put "aRecvPreWc" (natText aRecvPreWc)
    r.put "aRecvPrePend" (natText aRecvPrePend)
    r.put "aRecvWinner" (armRefusalText aRecvRes)
    r.put "aRecvCont" (natText aRecvContN)
    r.put "aRecvWorker" (natText aRecvWorker)
    r.put "aRecvTokenSame" (boolText aRecvSame)
    r.put "aRecvPendPost" (natText aRecvPendPost)
    r.put "aForeignPushes" (natText aCountA.toNat)
    r.put "bPreWc" (natText bPreWc)
    r.put "bPrePend" (natText bPrePend)
    r.put "bWinnerCont" (natText bWinnerCont)
    r.put "bCancelValue" bCancelValue
    r.put "bWcPost" (natText bWcPost)
    r.put "bPendPost" (natText bPendPost)
    r.put "bForeignPushes" (natText bCountB.toNat)
    r.put "bRefusedRouteCalls" (natText bCallsV.toNat)
    putArmFields r "aRecv" payload senderAddr aRecvRes
  pure ()

-- =====================================================================================================
-- OA8 — Competing consumers share one atomic claim across take? and select winners.
-- =====================================================================================================

private def outcomeSpentRefusal (s : String) : Bool := s == "err:spentSubmitted:selectOwner"

private def yieldOnce : Task.Async Unit := do
  let cell ← aIO (Task.Join.new : IO (Task.Join Unit))
  let _ ← Task.Async.spawn (show Task.Async Unit from do
    let push ← Task.Async.push
    aIO (Task.Join.resolveFirst cell push ()))
  joinAwait cell

private def spawnOa8SelectOwner (gateStart : Task.Join Unit) (cont : Std.Mutex Nat)
    (slot : Submitted Nat) (clock : Runtime.Clock) (delayMs : Nat)
    (extra : List (Runtime.SelectArm String)) : Task.Async (Task.Task String) :=
  Task.Async.spawn (show Task.Async String from do
    let push ← Task.Async.push
    aIO (Task.Join.resolveFirst gateStart push ())
    let res ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slot (fun n => s!"submitted:{n}"))
      (Runtime.SelectArm.timer clock (Std.Time.Millisecond.Offset.ofNat delayMs) "timer" :: extra)
    match res with
    | .ok _ =>
        let _ ← aIO (cont.atomically do modify (fun n => n + 1))
        pure (selText res)
    | .error _ => pure (selText res))

private def oa8Keys : List String := [
  "aPreWc", "aPrePend", "aCellWcPre", "aOutcome1", "aOutcome2",
  "aValueDeliveries", "aSpentRefusals", "aOtherOutcomes", "aTakeAfter",
  "aWcPost", "aCellWcPost", "aPendPost",
  "b1PreWc", "b1PrePend", "b1Take", "b1Outcome", "b1Cont", "b1WcPost", "b1PendPost",
  "b2PreWc", "b2PrePend", "b2Take", "b2Outcome", "b2Cont", "b2WcPost", "b2PendPost",
  "cPreWc", "cPrePend", "cTake", "cPendingAfterLost", "cAdvance", "cTimerWinner",
  "cTimerCont", "cWcPost", "cPendPost", "cTakeAfter",
  "dPreWc", "dPrePend", "dCancelledValue", "dCancelledDelivered",
  "dCancelledWcPost", "dCancelledPendPost", "dRearmWinner", "dRearmCont", "dTakeAfter"]

private def oa8Program (r : Rec) : IO Unit := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.Async Unit := do
    -- (a) two parked selectOwners on one retained slot: exactly one value delivery and one typed
    -- .spentSubmitted "selectOwner"; losing selectOwner withdraws its other cell arm and timer.
    let gateA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotARes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateA
        pure 101)
    let slotA ← match slotARes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA8 setup: Submitted.start refused for episode a"))
    let cellGateA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let contA1 ← aIO (Std.Mutex.new (0 : Nat))
    let contA2 ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartA1 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childA1 ← spawnOa8SelectOwner gateStartA1 contA1 slotA clock 5
      [Runtime.SelectArm.cell cellGateA (fun _ => "cell")]
    let _ ← joinAwait gateStartA1
    let gateStartA2 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childA2 ← spawnOa8SelectOwner gateStartA2 contA2 slotA clock 7
      [Runtime.SelectArm.cell cellGateA (fun _ => "cell")]
    let _ ← joinAwait gateStartA2
    let aPreWc ← aIO (Runtime.Submitted.waiterCount slotA)
    let aCellWcPre ← aIO (Task.Join.waiterCount cellGateA)
    let aPrePend ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateA ()
    let aOutcome1 ← Task.Async.await childA1
    let aOutcome2 ← Task.Async.await childA2
    let aCont1 ← aIO (show IO Nat from contA1.atomically do get)
    let aCont2 ← aIO (show IO Nat from contA2.atomically do get)
    let aTakeAfter ← aIO (Runtime.Submitted.take? slotA)
    let aWcPost ← aIO (Runtime.Submitted.waiterCount slotA)
    let aCellWcPost ← aIO (Task.Join.waiterCount cellGateA)
    let aPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let aValueDeliveries := aCont1 + aCont2
    let aSpentRefusals := (if outcomeSpentRefusal aOutcome1 then 1 else 0) +
      (if outcomeSpentRefusal aOutcome2 then 1 else 0)
    let aOtherOutcomes := 2 - aValueDeliveries - aSpentRefusals
    aIO do
      r.put "aPreWc" (natText aPreWc)
      r.put "aPrePend" (natText aPrePend)
      r.put "aCellWcPre" (natText aCellWcPre)
      r.put "aOutcome1" aOutcome1
      r.put "aOutcome2" aOutcome2
      r.put "aValueDeliveries" (natText aValueDeliveries)
      r.put "aSpentRefusals" (natText aSpentRefusals)
      r.put "aOtherOutcomes" (natText aOtherOutcomes)
      r.put "aTakeAfter" (optText natText aTakeAfter)
      r.put "aWcPost" (natText aWcPost)
      r.put "aCellWcPost" (natText aCellWcPost)
      r.put "aPendPost" (natText aPendPost)

    -- (b1) parked selectOwner wins the claim; take? loses and returns none.
    let gateB1 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotB1Res ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateB1
        pure 102)
    let slotB1 ← match slotB1Res with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA8 setup: Submitted.start refused for episode b1"))
    let contB1 ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartB1 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childB1 ← spawnOa8SelectOwner gateStartB1 contB1 slotB1 clock 5 []
    let _ ← joinAwait gateStartB1
    let b1PreWc ← aIO (Runtime.Submitted.waiterCount slotB1)
    let b1PrePend ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateB1 ()
    let b1Take ← aIO (Runtime.Submitted.take? slotB1)
    let b1Outcome ← Task.Async.await childB1
    let b1ContN ← aIO (show IO Nat from contB1.atomically do get)
    let b1WcPost ← aIO (Runtime.Submitted.waiterCount slotB1)
    let b1PendPost ← aIO (Runtime.HarnessClock.pending hc)
    aIO do
      r.put "b1PreWc" (natText b1PreWc)
      r.put "b1PrePend" (natText b1PrePend)
      r.put "b1Take" (optText natText b1Take)
      r.put "b1Outcome" b1Outcome
      r.put "b1Cont" (natText b1ContN)
      r.put "b1WcPost" (natText b1WcPost)
      r.put "b1PendPost" (natText b1PendPost)

    -- (b2) take? wins the claim before the parked selectOwner's waiter runs; the selectOwner withdraws its
    -- arms/timer and settles typed .spentSubmitted "selectOwner".
    let gateB2 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let witnessB2 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotB2Res ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateB2
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessB2 push ())
        pure 103)
    let slotB2 ← match slotB2Res with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA8 setup: Submitted.start refused for episode b2"))
    let contB2 ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartB2 ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childB2 ← spawnOa8SelectOwner gateStartB2 contB2 slotB2 clock 5 []
    let _ ← joinAwait gateStartB2
    let b2PreWc ← aIO (Runtime.Submitted.waiterCount slotB2)
    let b2PrePend ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateB2 ()
    let _ ← joinAwait witnessB2
    let b2Take ← aIO (Runtime.Submitted.take? slotB2)
    let b2Outcome ← Task.Async.await childB2
    let b2ContN ← aIO (show IO Nat from contB2.atomically do get)
    let b2WcPost ← aIO (Runtime.Submitted.waiterCount slotB2)
    let b2PendPost ← aIO (Runtime.HarnessClock.pending hc)
    aIO do
      r.put "b2PreWc" (natText b2PreWc)
      r.put "b2PrePend" (natText b2PrePend)
      r.put "b2Take" (optText natText b2Take)
      r.put "b2Outcome" b2Outcome
      r.put "b2Cont" (natText b2ContN)
      r.put "b2WcPost" (natText b2WcPost)
      r.put "b2PendPost" (natText b2PendPost)

    -- (c) parked plain select over submitted + future timer loses the claim to take? and later wins on the
    -- timer, retiring its waiter/timer and never delivering a duplicate.
    let gateC ← aIO (Task.Join.new : IO (Task.Join Unit))
    let witnessC ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotCRes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateC
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessC push ())
        pure 104)
    let slotC ← match slotCRes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA8 setup: Submitted.start refused for episode c"))
    let contC ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartC ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childC ← Task.Async.spawn (show Task.Async String from do
      let push ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartC push ())
      let res ← Runtime.select
        (Runtime.SelectArm.submitted slotC (fun n => s!"ok:submitted:{n}"))
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) "ok:timer" ]
      let _ ← aIO (contC.atomically do modify (fun n => n + 1))
      pure res)
    let _ ← joinAwait gateStartC
    let cPreWc ← aIO (Runtime.Submitted.waiterCount slotC)
    let cPrePend ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateC ()
    let _ ← joinAwait witnessC
    let cTake ← aIO (Runtime.Submitted.take? slotC)
    let _ ← yieldOnce
    let cPendingAfterLost ← aIO (Runtime.HarnessClock.pending hc)
    let cAdvance ← aIO (Runtime.HarnessClock.advance hc)
    let cTimerWinner ← Task.Async.await childC
    let cTimerContN ← aIO (show IO Nat from contC.atomically do get)
    let cWcPost ← aIO (Runtime.Submitted.waiterCount slotC)
    let cPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let cTakeAfter ← aIO (Runtime.Submitted.take? slotC)
    aIO do
      r.put "cPreWc" (natText cPreWc)
      r.put "cPrePend" (natText cPrePend)
      r.put "cTake" (optText natText cTake)
      r.put "cPendingAfterLost" (natText cPendingAfterLost)
      r.put "cAdvance" (boolText cAdvance)
      r.put "cTimerWinner" cTimerWinner
      r.put "cTimerCont" (natText cTimerContN)
      r.put "cWcPost" (natText cWcPost)
      r.put "cPendPost" (natText cPendPost)
      r.put "cTakeAfter" (optText natText cTakeAfter)

    -- (d) cancelled selecting task never consumes; the value remains available once to a later winner.
    let gateD ← aIO (Task.Join.new : IO (Task.Join Unit))
    let witnessD ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotDRes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateD
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessD push ())
        pure 105)
    let slotD ← match slotDRes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA8 setup: Submitted.start refused for episode d"))
    let contD ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartD ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childD ← spawnOa8SelectOwner gateStartD contD slotD clock 5 []
    let _ ← joinAwait gateStartD
    let dPreWc ← aIO (Runtime.Submitted.waiterCount slotD)
    let dPrePend ← aIO (Runtime.HarnessClock.pending hc)
    let pushD ← Task.Async.push
    aIO (Task.Task.cancel childD pushD "cancelled")
    let dCancelledValue ← Task.Async.await childD
    let dCancelledDelivered ← aIO (show IO Nat from contD.atomically do get)
    let dCancelledWcPost ← aIO (Runtime.Submitted.waiterCount slotD)
    let dCancelledPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateD ()
    let _ ← joinAwait witnessD
    let dRes ← Runtime.selectOwner
      (Runtime.SelectArm.submitted slotD (fun n => s!"submitted:{n}")) []
    let dRearmWinner := selText dRes
    match dRes with
    | .ok _ =>
        let _ ← aIO (contD.atomically do modify (fun n => n + 1))
        pure ()
    | .error _ => pure ()
    let dRearmContN ← aIO (show IO Nat from contD.atomically do get)
    let dTakeAfter ← aIO (Runtime.Submitted.take? slotD)
    aIO do
      r.put "dPreWc" (natText dPreWc)
      r.put "dPrePend" (natText dPrePend)
      r.put "dCancelledValue" dCancelledValue
      r.put "dCancelledDelivered" (natText dCancelledDelivered)
      r.put "dCancelledWcPost" (natText dCancelledWcPost)
      r.put "dCancelledPendPost" (natText dCancelledPendPost)
      r.put "dRearmWinner" dRearmWinner
      r.put "dRearmCont" (natText dRearmContN)
      r.put "dTakeAfter" (optText natText dTakeAfter)
  Runtime.runVirtual hc e program

-- =====================================================================================================
-- OA9 — Claim-before-pendingWin: no deferred losing claim and already-registered ready arms remain
-- eligible.
-- =====================================================================================================

private def oa9Keys : List String := [
  "aPreSlotWc", "aPreCellWc", "aPrePend", "aTake", "aPendAfterLost", "aContBeforeC",
  "aWinner", "aCont", "aPendPost", "aSlotWcPost", "aCellWcPost", "aTakeAfter",
  "bPreTakeA", "bWinner", "bCont", "bPendPost", "bSlotAWcPost", "bSlotBWcPost",
  "bTakeBAfter", "bSlotAWcAfterA", "bTakeA", "bTakeAAfter",
  "cSpentTake", "cWinner", "cCont", "cPendPost", "cSlotDWcPost", "cLaterCellWc",
  "cTakeAfterD", "cTakeAfterC"]

private def oa9Program (r : Rec) : IO Unit := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.Async Unit := do
    -- (a) parked plain select over pending submitted A, pending cell C and a timer: A completes and loses
    -- the claim to take?, yet C stays eligible and wins when it resolves; no duplicate A, waiter/timer
    -- retired.
    let gateA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let witnessA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotARes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateA
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessA push ())
        pure 201)
    let slotA ← match slotARes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA9 setup: Submitted.start refused for episode a"))
    let cellC ← aIO (Task.Join.new : IO (Task.Join Unit))
    let contA ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childA ← Task.Async.spawn (show Task.Async String from do
      let push ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartA push ())
      let res ← Runtime.select
        (Runtime.SelectArm.submitted slotA (fun n => s!"submitted:{n}"))
        [ Runtime.SelectArm.cell cellC (fun _ => "ok:cell:cellReady"),
          Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) "ok:timer" ]
      let _ ← aIO (contA.atomically do modify (fun n => n + 1))
      pure res)
    let _ ← joinAwait gateStartA
    let aPreSlotWc ← aIO (Runtime.Submitted.waiterCount slotA)
    let aPreCellWc ← aIO (Task.Join.waiterCount cellC)
    let aPrePend ← aIO (Runtime.HarnessClock.pending hc)
    let _ ← resolveJoin gateA ()
    let _ ← joinAwait witnessA
    let aTake ← aIO (Runtime.Submitted.take? slotA)
    let _ ← yieldOnce
    let aPendAfterLost ← aIO (Runtime.HarnessClock.pending hc)
    let aContBeforeC ← aIO (show IO Nat from contA.atomically do get)
    let _ ← resolveJoin cellC ()
    let aWinner ← Task.Async.await childA
    let aCont ← aIO (show IO Nat from contA.atomically do get)
    let aPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let aSlotWcPost ← aIO (Runtime.Submitted.waiterCount slotA)
    let aCellWcPost ← aIO (Task.Join.waiterCount cellC)
    let aTakeAfter ← aIO (Runtime.Submitted.take? slotA)
    aIO do
      r.put "aPreSlotWc" (natText aPreSlotWc)
      r.put "aPreCellWc" (natText aPreCellWc)
      r.put "aPrePend" (natText aPrePend)
      r.put "aTake" (optText natText aTake)
      r.put "aPendAfterLost" (natText aPendAfterLost)
      r.put "aContBeforeC" (natText aContBeforeC)
      r.put "aWinner" aWinner
      r.put "aCont" (natText aCont)
      r.put "aPendPost" (natText aPendPost)
      r.put "aSlotWcPost" (natText aSlotWcPost)
      r.put "aCellWcPost" (natText aCellWcPost)
      r.put "aTakeAfter" (optText natText aTakeAfter)

    -- (b) plain select over pending submitted A (first) plus a timer and already-ready submitted B at call:
    -- B claims and wins, withdrawing A's waiter and retiring the timer; A's later completion is ignored
    -- and remains available once through take?.
    let gateBA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let witnessBA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotBARes ← Runtime.Submitted.start (show Task.Async Nat from do
        let _ ← joinAwait gateBA
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessBA push ())
        pure 202)
    let slotBA ← match slotBARes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA9 setup: Submitted.start refused for episode b pending A"))
    let witnessBB ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotBBRes ← Runtime.Submitted.start (show Task.Async Nat from do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessBB push ())
        pure 203)
    let slotBB ← match slotBBRes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA9 setup: Submitted.start refused for episode b ready B"))
    let _ ← joinAwait witnessBB
    let bPreTakeA ← aIO (Runtime.Submitted.take? slotBA)
    let contB ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartB ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childB ← Task.Async.spawn (show Task.Async String from do
      let push ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartB push ())
      let res ← Runtime.select
        (Runtime.SelectArm.submitted slotBA (fun n => s!"ok:submittedA:{n}"))
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) "ok:timerB",
          Runtime.SelectArm.submitted slotBB (fun n => s!"ok:submittedB:{n}") ]
      let _ ← aIO (contB.atomically do modify (fun n => n + 1))
      pure res)
    let _ ← joinAwait gateStartB
    let bWinner ← Task.Async.await childB
    let bCont ← aIO (show IO Nat from contB.atomically do get)
    let bPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let bSlotAWcPost ← aIO (Runtime.Submitted.waiterCount slotBA)
    let bSlotBWcPost ← aIO (Runtime.Submitted.waiterCount slotBB)
    let bTakeBAfter ← aIO (Runtime.Submitted.take? slotBB)
    let _ ← resolveJoin gateBA ()
    let _ ← joinAwait witnessBA
    let bSlotAWcAfterA ← aIO (Runtime.Submitted.waiterCount slotBA)
    let bTakeA ← aIO (Runtime.Submitted.take? slotBA)
    let bTakeAAfter ← aIO (Runtime.Submitted.take? slotBA)
    aIO do
      r.put "bPreTakeA" (optText natText bPreTakeA)
      r.put "bWinner" bWinner
      r.put "bCont" (natText bCont)
      r.put "bPendPost" (natText bPendPost)
      r.put "bSlotAWcPost" (natText bSlotAWcPost)
      r.put "bSlotBWcPost" (natText bSlotBWcPost)
      r.put "bTakeBAfter" (optText natText bTakeBAfter)
      r.put "bSlotAWcAfterA" (natText bSlotAWcAfterA)
      r.put "bTakeA" (optText natText bTakeA)
      r.put "bTakeAAfter" (optText natText bTakeAAfter)

    -- (c) spent submitted arm at the registration barrier is skipped in list order and the next ready
    -- submitted arm claims and wins; the later pending cell and timer are not registered.
    let witnessCA ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotCARes ← Runtime.Submitted.start (show Task.Async Nat from do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessCA push ())
        pure 204)
    let slotCA ← match slotCARes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA9 setup: Submitted.start refused for episode c spent arm"))
    let witnessCB ← aIO (Task.Join.new : IO (Task.Join Unit))
    let slotCBRes ← Runtime.Submitted.start (show Task.Async Nat from do
        let push ← Task.Async.push
        aIO (Task.Join.resolveFirst witnessCB push ())
        pure 205)
    let slotCB ← match slotCBRes with
      | .ok s => pure s
      | .error _ => Task.Async.ofIO (throw (IO.userError "OA9 setup: Submitted.start refused for episode c ready arm"))
    let _ ← joinAwait witnessCA
    let _ ← joinAwait witnessCB
    let cSpentTake ← aIO (Runtime.Submitted.take? slotCA)
    let cellLater ← aIO (Task.Join.new : IO (Task.Join Unit))
    let contC ← aIO (Std.Mutex.new (0 : Nat))
    let gateStartC ← aIO (Task.Join.new : IO (Task.Join Unit))
    let childC ← Task.Async.spawn (show Task.Async String from do
      let push ← Task.Async.push
      aIO (Task.Join.resolveFirst gateStartC push ())
      let res ← Runtime.select
        (Runtime.SelectArm.submitted slotCA (fun n => s!"ok:submittedC:{n}"))
        [ Runtime.SelectArm.submitted slotCB (fun n => s!"ok:submittedD:{n}"),
          Runtime.SelectArm.cell cellLater (fun _ => "ok:cell:cellReady"),
          Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) "ok:timerC" ]
      let _ ← aIO (contC.atomically do modify (fun n => n + 1))
      pure res)
    let _ ← joinAwait gateStartC
    let cWinner ← Task.Async.await childC
    let cCont ← aIO (show IO Nat from contC.atomically do get)
    let cPendPost ← aIO (Runtime.HarnessClock.pending hc)
    let cSlotDWcPost ← aIO (Runtime.Submitted.waiterCount slotCB)
    let cLaterCellWc ← aIO (Task.Join.waiterCount cellLater)
    let cTakeAfterD ← aIO (Runtime.Submitted.take? slotCB)
    let cTakeAfterC ← aIO (Runtime.Submitted.take? slotCA)
    aIO do
      r.put "cSpentTake" (optText natText cSpentTake)
      r.put "cWinner" cWinner
      r.put "cCont" (natText cCont)
      r.put "cPendPost" (natText cPendPost)
      r.put "cSlotDWcPost" (natText cSlotDWcPost)
      r.put "cLaterCellWc" (natText cLaterCellWc)
      r.put "cTakeAfterD" (optText natText cTakeAfterD)
      r.put "cTakeAfterC" (optText natText cTakeAfterC)
  Runtime.runVirtual hc e program

-- =====================================================================================================
-- Entry and dispatch
-- =====================================================================================================

private def runScenario (id : String) : IO UInt32 := do
  match id with
  | "OA1" =>
      let r ← Rec.new oa1Keys
      try
        oa1Program r
        say (← r.line "record:ownerlanearms|case=OA1" oa1Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA1|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA2" =>
      let r ← Rec.new oa2Keys
      try
        r.put "failureVoice" "none"
        let e ← Runtime.Executor.newMetered 256 2
        let carriers ← Runtime.startCarriers e 2
        let hc ← Runtime.HarnessClock.new
        let foreignSlot ← makeForeignSlot
        let done ← Latch.new
        let actor : Task.EAsync IO.Error Unit := do
          let _ ← try
            oa2Actor r e hc foreignSlot
          catch err =>
            eIO (r.put "failureVoice" (errorText err))
          let _ ← eIO done.signal
          pure ()
        let _ ← Runtime.Spawn.spawnCallerLane e actor
        done.wait
        try
          Runtime.Carriers.stop carriers
          Runtime.Carriers.join carriers
        catch err =>
          r.put "failureVoice" (errorText err)
        say (← r.line "record:ownerlanearms|case=OA2" oa2Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA2|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA3" =>
      let r ← Rec.new oa3Keys
      try
        r.put "failureVoice" "none"
        let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
        let carriers ← Runtime.startCarriers e 2
        let done ← Latch.new
        let actor : Task.EAsync IO.Error Unit := do
          let _ ← try
            oa3Actor r e
          catch err =>
            eIO (r.put "failureVoice" (errorText err))
          let _ ← eIO done.signal
          pure ()
        let _ ← Runtime.Spawn.spawnCallerLane e actor
        done.wait
        try
          Runtime.Carriers.stop carriers
          Runtime.Carriers.join carriers
        catch err =>
          r.put "failureVoice" (errorText err)
        say (← r.line "record:ownerlanearms|case=OA3" oa3Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA3|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA4" =>
      let r ← Rec.new oa4Keys
      try
        r.put "failureVoice" "none"
        let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
        let carriers ← Runtime.startCarriers e 2
        let done ← Latch.new
        let actor : Task.EAsync IO.Error Unit := do
          let _ ← try
            oa4Actor r e
          catch err =>
            eIO (r.put "failureVoice" (errorText err))
          let _ ← eIO done.signal
          pure ()
        let _ ← Runtime.Spawn.spawnCallerLane e actor
        done.wait
        try
          Runtime.Carriers.stop carriers
          Runtime.Carriers.join carriers
        catch err =>
          r.put "failureVoice" (errorText err)
        say (← r.line "record:ownerlanearms|case=OA4" oa4Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA4|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA5" =>
      let r ← Rec.new oa5Keys
      try
        r.put "failureVoice" "none"
        let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
        let carriers ← Runtime.startCarriers e 2
        let done ← Latch.new
        let actor : Task.EAsync IO.Error Unit := do
          let _ ← try
            oa5Actor r e
          catch err =>
            eIO (r.put "failureVoice" (errorText err))
          let _ ← eIO done.signal
          pure ()
        let _ ← Runtime.Spawn.spawnCallerLane e actor
        done.wait
        try
          Runtime.Carriers.stop carriers
          Runtime.Carriers.join carriers
        catch err =>
          r.put "failureVoice" (errorText err)
        say (← r.line "record:ownerlanearms|case=OA5" oa5Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA5|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA6" =>
      let r ← Rec.new oa6Keys
      try
        r.put "failureVoice" "none"
        let hcP ← Runtime.HarnessClock.new
        let eP ← Sched.Executor.new LeanIn.Task.Item 256 1
        Runtime.runVirtual hcP eP (oa6PureProgram r)
        let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
        let carriers ← Runtime.startCarriers e 2
        let done ← Latch.new
        let actor : Task.EAsync IO.Error Unit := do
          let _ ← try
            oa6UdpActor r e
          catch err =>
            eIO (r.put "failureVoice" (errorText err))
          let _ ← eIO done.signal
          pure ()
        let _ ← Runtime.Spawn.spawnCallerLane e actor
        done.wait
        try
          Runtime.Carriers.stop carriers
          Runtime.Carriers.join carriers
        catch err =>
          r.put "failureVoice" (errorText err)
        say (← r.line "record:ownerlanearms|case=OA6" oa6Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA6|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA7" =>
      let r ← Rec.new oa7Keys
      try
        r.put "failureVoice" "none"
        let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
        let carriers ← Runtime.startCarriers e 2
        let done ← Latch.new
        let actor : Task.EAsync IO.Error Unit := do
          let _ ← try
            oa7Actor r e
          catch err =>
            eIO (r.put "failureVoice" (errorText err))
          let _ ← eIO done.signal
          pure ()
        let _ ← Runtime.Spawn.spawnCallerLane e actor
        done.wait
        try
          Runtime.Carriers.stop carriers
          Runtime.Carriers.join carriers
        catch err =>
          r.put "failureVoice" (errorText err)
        say (← r.line "record:ownerlanearms|case=OA7" oa7Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA7|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA8" =>
      let r ← Rec.new oa8Keys
      try
        oa8Program r
        say (← r.line "record:ownerlanearms|case=OA8" oa8Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA8|setupError={errorKind err}:{errorText err}")
        return 2
  | "OA9" =>
      let r ← Rec.new oa9Keys
      try
        oa9Program r
        say (← r.line "record:ownerlanearms|case=OA9" oa9Keys)
        return 0
      catch err =>
        say (s!"record:ownerlanearms|case=OA9|setupError={errorKind err}:{errorText err}")
        return 2
  | _ =>
      IO.eprintln s!"usage: ownerLaneArms <OA1|OA2|OA3|OA4|OA5|OA6|OA7|OA8|OA9>"
      return 2

end OwnerLaneArmsContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "OA1" | "OA2" | "OA3" | "OA4" | "OA5" | "OA6" | "OA7" | "OA8" | "OA9" =>
          IO.println "owner-lane-arms-contract driver"
          (← IO.getStdout).flush
          OwnerLaneArmsContract.runScenario id
      | _ =>
          IO.eprintln s!"usage: ownerLaneArms <OA1|OA2|OA3|OA4|OA5|OA6|OA7|OA8|OA9>"
          return 2
  | _ =>
      IO.eprintln s!"usage: ownerLaneArms <OA1|OA2|OA3|OA4|OA5|OA6|OA7|OA8|OA9>"
      return 2
