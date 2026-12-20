module

import LeanIn

/-!
# Await-slot contract driver

Standalone linked driver for `tests/await-slot-contract.md`. It is compiled from stdin by
`tests/await-slot-contract.sh` against the built tree, linked into a temporary directory, and prints one
`record:awaitslot|case=AP2|...` or `record:awaitslot|case=AP3|...` record for the selected scenario. The
command's `BASE` selector uses temporary compile probes and a declaration search in the shell and does not
invoke this driver.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime
open LeanIn.Sched

namespace AwaitSlotContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def encodeField (text : String) : String :=
  ((((text.replace "|" "/").replace " " "_").replace "\n" "_").replace "\r" "_").replace "\t" "_"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def sameError (a b : IO.Error) : Bool :=
  match a, b with
  | .userError x, .userError y => x == y
  | _, _ => false

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

private def optNatText : Option Nat → String
  | some n => s!"some:{n}"
  | none => "none"

private def refusalName : Runtime.AwaitSlotRefusal → String
  | .busy => "busy"
  | .noOwnerCapability => "noOwnerCapability"
  | .closed => "closed"

private def startResultText : Except Runtime.AwaitSlotRefusal Unit → String
  | .ok _ => "ok"
  | .error r => s!"error:{refusalName r}"

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (keys : List String) : IO Rec := do
  pure { m := ← Std.Mutex.new (keys.map fun k => (k, "")) }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do
    return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => pure v
  | none => throw (IO.userError s!"await-slot-contract: record field {k} is undeclared")

private def badFieldChar (c : Char) : Bool :=
  c == '|' || c == '\n' || c == '\r' || c == ' ' || c == '\t'

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    if v.isEmpty then
      throw (IO.userError s!"await-slot-contract: record field {k} is empty")
    if v.any badFieldChar then
      throw (IO.userError s!"await-slot-contract: record field {k} contains whitespace or a pipe")
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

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

private structure Sink where
  items : Std.Mutex (List Task.Item)

private def Sink.new : IO Sink := do
  return { items := ← Std.Mutex.new ([] : List Task.Item) }

private def Sink.push (s : Sink) (it : Task.Item) : BaseIO Unit :=
  s.items.atomically do set (it :: (← get))

private def Sink.take (s : Sink) : IO (List Task.Item) :=
  s.items.atomically do
    let xs ← get
    set ([] : List Task.Item)
    return xs

private def Sink.fireAll (s : Sink) : IO Unit := do
  let xs ← s.take
  for it in xs.reverse do
    Task.Item.fireWith it 0

private def aIO {α : Type} (act : IO α) : Task.Async α := Task.Async.ofIO act

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eBase {α : Type} (act : BaseIO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def joinAwait {α : Type} (cell : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some v => k v ctx
    | none => Task.Join.onReady cell ctx k⟩

private def captureCtx : Task.Async Task.Ctx := ⟨fun k ctx => k ctx ctx⟩

private structure OpCapture (α : Type) where
  cell : Std.Mutex (Option ((α → Task.Ctx → IO Unit) × Task.Ctx))

private def OpCapture.new {α : Type} : IO (OpCapture α) := do
  return { cell := ← Std.Mutex.new (none : Option ((α → Task.Ctx → IO Unit) × Task.Ctx)) }

private def OpCapture.op {α : Type} (c : OpCapture α) : Task.Async α :=
  ⟨fun k ctx => c.cell.atomically do set (some (k, ctx))⟩

private def OpCapture.take {α : Type} (c : OpCapture α) :
    IO ((α → Task.Ctx → IO Unit) × Task.Ctx) := do
  match ← c.cell.atomically do get with
  | some p => pure p
  | none => throw (IO.userError "await-slot-contract: operation did not suspend and capture its continuation")

private def workerOfTid (e : Runtime.Executor 256) (tid : Nat) : IO (Option Nat) := do
  match ← Sched.Executor.metrics e with
  | none => pure none
  | some rows =>
      let rec find (i : Nat) : List Sched.CarrierCounters → Option Nat
        | [] => none
        | c :: rest => if c.tid.toNat == tid then some i else find (i + 1) rest
      pure (find 0 rows)

private def mapWorkerField (r : Rec) (e : Runtime.Executor 256)
    (tidKey workerKey : String) : IO Unit := do
  let tidText ← r.finding tidKey
  let tid ← match tidText.toNat? with
    | some n => pure n
    | none => throw (IO.userError s!"await-slot-contract: {tidKey} is not decimal: {tidText}")
  match ← workerOfTid e tid with
  | some w => r.put workerKey (natText w)
  | none => throw (IO.userError s!"await-slot-contract: no metered worker row matches tid {tid} for {workerKey}")

private def runPhase (body : Runtime.Executor 256 → Task.EAsync IO.Error Unit)
    (after : Runtime.Executor 256 → IO Unit) : IO Unit := do
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Latch.new
  let failure ← Std.Mutex.new (none : Option String)
  let actor : Task.EAsync IO.Error Unit := do
    let _ ← try
      body e
    catch err =>
      eIO (failure.atomically do set (some (errorText err)))
    eIO done.signal
    pure ()
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  let fail? ← failure.atomically do get
  let joinErr ←
    try
      Runtime.Carriers.stop carriers
      Runtime.Carriers.join carriers
      pure (none : Option IO.Error)
    catch err =>
      pure (some err)
  match fail? with
  | some f => throw (IO.userError f)
  | none =>
      match joinErr with
      | some err => throw err
      | none => after e

-- =====================================================================================================
-- AP2 — Slot lifecycle, cancellation, AwaitSlot sequential reuse, owner-lane delivery, typed refusals
-- =====================================================================================================

private def ap2Keys : List String := [
  "slotInitial", "slotDeferredPending", "slotResetWhilePending", "slotCompleteFirst",
  "slotValueFirst", "slotDeliveredCount", "slotDeliveredValue", "slotCompleteSecond",
  "slotValueSecond", "slotInlineBeforeReturn", "slotInlineValue", "slotResetAfterValue",
  "slotResetValueAfter", "slotResetEmpty", "slotCancelPending", "slotCancelRemoved",
  "slotCancelAwaitCount", "slotCanceledCompleteFirst", "slotCanceledDelivered",
  "awaitFirstStart", "awaitBusyResult", "awaitBusySecondOpRuns", "awaitFirstValue",
  "awaitFirstContinuationCount", "awaitFirstContinuationWorker", "awaitSecondStart",
  "awaitSecondValue", "awaitSecondContinuationCount", "awaitSecondContinuationWorker",
  "awaitNoOwnerResult", "awaitNoOwnerOpRuns", "awaitPostRefusalStart",
  "awaitPostRefusalContinuationCount", "awaitPostRefusalValue"]

private def ap2SlotPhase (r : Rec) : IO Unit := do
  -- Phase 1: initial value, deferred await, first-wins complete, inline await, reset.
  let s1 ← Task.Slot.new (α := Nat)
  let init ← Task.Slot.value? s1
  r.put "slotInitial" (optNatText init)
  let sink1 ← Sink.new
  let count1 ← Std.Mutex.new (0 : Nat)
  let val1 ← Std.Mutex.new (none : Option Nat)
  let token1 ← Task.Cancel.new
  let ctx1 := Task.Ctx.unbound token1 (Sink.push sink1)
  let k1 : Nat → Task.Ctx → IO Unit := fun v _ => do
    count1.atomically do modify (fun n => n + 1)
    val1.atomically do set (some v)
  (Task.Slot.await s1).step k1 ctx1
  let count1Pending ← count1.atomically do get
  r.put "slotDeferredPending" (boolText (count1Pending == 0))
  let resetWhile ← Task.Slot.reset s1
  r.put "slotResetWhilePending" (boolText resetWhile)
  let complete1 ← Task.Slot.complete s1 7
  r.put "slotCompleteFirst" (boolText complete1)
  let value1 ← Task.Slot.value? s1
  r.put "slotValueFirst" (optNatText value1)
  Sink.fireAll sink1
  let deliveredCount ← count1.atomically do get
  let deliveredVal ← val1.atomically do get
  r.put "slotDeliveredCount" (natText deliveredCount)
  r.put "slotDeliveredValue" (natText (deliveredVal.getD 0))
  let complete2 ← Task.Slot.complete s1 8
  r.put "slotCompleteSecond" (boolText complete2)
  let value2 ← Task.Slot.value? s1
  r.put "slotValueSecond" (optNatText value2)
  let sinkInline ← Sink.new
  let tokenInline ← Task.Cancel.new
  let ctxInline := Task.Ctx.unbound tokenInline (Sink.push sinkInline)
  let inlineRan ← Std.Mutex.new false
  let inlineVal ← Std.Mutex.new (0 : Nat)
  let kInline : Nat → Task.Ctx → IO Unit := fun v _ => do
    inlineRan.atomically do set true
    inlineVal.atomically do set v
  (Task.Slot.await s1).step kInline ctxInline
  let inlineRanAfter ← inlineRan.atomically do get
  let inlineValAfter ← inlineVal.atomically do get
  r.put "slotInlineBeforeReturn" (boolText inlineRanAfter)
  r.put "slotInlineValue" (natText inlineValAfter)
  let resetAfter ← Task.Slot.reset s1
  r.put "slotResetAfterValue" (boolText resetAfter)
  let valueAfterReset ← Task.Slot.value? s1
  r.put "slotResetValueAfter" (optNatText valueAfterReset)
  let resetEmpty ← Task.Slot.reset s1
  r.put "slotResetEmpty" (boolText resetEmpty)
  -- Phase 2: cancellation of a pending waiter.
  let s2 ← Task.Slot.new (α := Nat)
  let sink2 ← Sink.new
  let count2 ← Std.Mutex.new (0 : Nat)
  let token2 ← Task.Cancel.new
  let ctx2 := Task.Ctx.unbound token2 (Sink.push sink2)
  let k2 : Nat → Task.Ctx → IO Unit := fun _ _ => do
    count2.atomically do modify (fun n => n + 1)
  (Task.Slot.await s2).step k2 ctx2
  let pending2 ← count2.atomically do get
  r.put "slotCancelPending" (boolText (pending2 == 0))
  Task.Cancel.cancel token2
  let resetCanceled ← Task.Slot.reset s2
  r.put "slotCancelRemoved" (boolText resetCanceled)
  let cancelWaitCount ← count2.atomically do get
  r.put "slotCancelAwaitCount" (natText cancelWaitCount)
  let completeCanceled ← Task.Slot.complete s2 8
  r.put "slotCanceledCompleteFirst" (boolText completeCanceled)
  Sink.fireAll sink2
  let canceledDeliveredCount ← count2.atomically do get
  r.put "slotCanceledDelivered" (boolText (canceledDeliveredCount > 0))

private def ap2Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let slot ← eIO (Runtime.AwaitSlot.new (α := Nat))
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  -- First start, busy refusal, foreign completion from a dedicated no-lane thread.
  let count1 ← eIO (Std.Mutex.new (0 : Nat))
  let val1 ← eIO (Std.Mutex.new (0 : Nat))
  let tid1 ← eIO (Std.Mutex.new (0 : Nat))
  let gate1 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let cap1 ← eIO (OpCapture.new (α := Nat))
  let k1 : Nat → IO Unit := fun v => do
    count1.atomically do modify (fun n => n + 1)
    val1.atomically do set v
    let tid := (← IO.getTID).toNat
    tid1.atomically do set tid
    let _ ← Task.Join.resolveFirst? gate1 localPush ()
    pure ()
  let res1 ← eIO (Runtime.AwaitSlot.start slot ctx cap1.op k1 (fun _ => pure ()))
  eIO (r.put "awaitFirstStart" (startResultText res1))
  let busyRuns ← eIO (Std.Mutex.new false)
  let opBusy : Task.Async Nat := ⟨fun k opCtx => do
    busyRuns.atomically do set true
    k 0 opCtx⟩
  let busyRes ← eIO (Runtime.AwaitSlot.start slot ctx opBusy (fun _ => pure ()) (fun _ => pure ()))
  eIO (r.put "awaitBusyResult" (startResultText busyRes))
  let busyRan ← eIO (busyRuns.atomically do get)
  eIO (r.put "awaitBusySecondOpRuns" (boolText busyRan))
  let (kOp1, opCtx1) ← eIO (cap1.take)
  let dedicated ← eIO (IO.asTask (show IO Unit from kOp1 41 opCtx1) _root_.Task.Priority.dedicated)
  let _ ← eAsync (joinAwait gate1)
  match ← eIO (IO.wait dedicated) with
  | .ok _ => pure ()
  | .error err => throw (IO.userError s!"await-slot-contract: dedicated completion thread failed: {errorText err}")
  let c1 ← eIO (count1.atomically do get)
  let v1 ← eIO (val1.atomically do get)
  let t1 ← eIO (tid1.atomically do get)
  eIO (r.put "awaitFirstValue" (natText v1))
  eIO (r.put "awaitFirstContinuationCount" (natText c1))
  eIO (r.put "awaitFirstContinuationTid" (natText t1))
  -- Second start on the same slot; continuation runs on the owner lane from a queued item.
  let count2 ← eIO (Std.Mutex.new (0 : Nat))
  let val2 ← eIO (Std.Mutex.new (0 : Nat))
  let tid2 ← eIO (Std.Mutex.new (0 : Nat))
  let gate2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let cap2 ← eIO (OpCapture.new (α := Nat))
  let k2 : Nat → IO Unit := fun v => do
    count2.atomically do modify (fun n => n + 1)
    val2.atomically do set v
    let tid := (← IO.getTID).toNat
    tid2.atomically do set tid
    let _ ← Task.Join.resolveFirst? gate2 localPush ()
    pure ()
  let res2 ← eIO (Runtime.AwaitSlot.start slot ctx cap2.op k2 (fun _ => pure ()))
  eIO (r.put "awaitSecondStart" (startResultText res2))
  let (kOp2, opCtx2) ← eIO (cap2.take)
  let _ ← eIO (kOp2 42 opCtx2)
  let _ ← eAsync (joinAwait gate2)
  let c2 ← eIO (count2.atomically do get)
  let v2 ← eIO (val2.atomically do get)
  let t2 ← eIO (tid2.atomically do get)
  eIO (r.put "awaitSecondValue" (natText v2))
  eIO (r.put "awaitSecondContinuationCount" (natText c2))
  eIO (r.put "awaitSecondContinuationTid" (natText t2))
  -- No-owner-capability refusal, then reuse.
  let noOwnerRuns ← eIO (Std.Mutex.new false)
  let noOwnerCtx := { ctx with ownerStop := none }
  let opNoOwner : Task.Async Nat := ⟨fun k opCtx => do
    noOwnerRuns.atomically do set true
    k 0 opCtx⟩
  let noOwnerRes ← eIO (Runtime.AwaitSlot.start slot noOwnerCtx opNoOwner
    (fun _ => pure ()) (fun _ => pure ()))
  eIO (r.put "awaitNoOwnerResult" (startResultText noOwnerRes))
  let noOwnerRan ← eIO (noOwnerRuns.atomically do get)
  eIO (r.put "awaitNoOwnerOpRuns" (boolText noOwnerRan))
  let count3 ← eIO (Std.Mutex.new (0 : Nat))
  let val3 ← eIO (Std.Mutex.new (0 : Nat))
  let gate3 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let cap3 ← eIO (OpCapture.new (α := Nat))
  let k3 : Nat → IO Unit := fun v => do
    count3.atomically do modify (fun n => n + 1)
    val3.atomically do set v
    let _ ← Task.Join.resolveFirst? gate3 localPush ()
    pure ()
  let res3 ← eIO (Runtime.AwaitSlot.start slot ctx cap3.op k3 (fun _ => pure ()))
  eIO (r.put "awaitPostRefusalStart" (startResultText res3))
  let (kOp3, opCtx3) ← eIO (cap3.take)
  let _ ← eIO (kOp3 43 opCtx3)
  let _ ← eAsync (joinAwait gate3)
  let c3 ← eIO (count3.atomically do get)
  let v3 ← eIO (val3.atomically do get)
  eIO (r.put "awaitPostRefusalContinuationCount" (natText c3))
  eIO (r.put "awaitPostRefusalValue" (natText v3))

private def runAP2 (r : Rec) : IO Unit := do
  ap2SlotPhase r
  runPhase (ap2Actor r) (fun e => do
    mapWorkerField r e "awaitFirstContinuationTid" "awaitFirstContinuationWorker"
    mapWorkerField r e "awaitSecondContinuationTid" "awaitSecondContinuationWorker")

-- =====================================================================================================
-- AP3 — Stop settlement once, refused completion/retired behavior, caller-token cancel, sync throw cleanup
-- =====================================================================================================

private def ap3Keys : List String := [
  "stopStart", "stopContinuationCount", "stopAbortCount", "stopAbortIsClosedError",
  "stopAbortMessage", "stopAbortWorker", "stopPostStart", "stopPostStartOpRuns",
  "stopRepeatAbortCount", "refusedStart", "refusedStopPublished", "refusedCompletionCalled",
  "refusedPostCompletionStart", "refusedContinuationCount", "refusedAbortCount",
  "refusedAbortIsClosedError", "refusedAbortWorker", "refusedPostAbortStart", "cancelStart",
  "cancelCallerTokenSet", "cancelCompletionCalled", "cancelContinuationCount", "cancelAbortCount",
  "cancelPostCompletionStart", "cancelPostContinuationCount", "cancelPostContinuationWorker",
  "cancelPostValue", "throwStartThrew", "throwMessage", "throwAbortCount", "throwPostStart",
  "throwPostContinuationCount", "throwPostContinuationWorker", "throwPostValue"]

private def ap3StopActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let slot ← eIO (Runtime.AwaitSlot.new (α := Nat))
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let contCount ← eIO (Std.Mutex.new (0 : Nat))
  let abortCount ← eIO (Std.Mutex.new (0 : Nat))
  let abortClosed ← eIO (Std.Mutex.new false)
  let abortMsg ← eIO (Std.Mutex.new "")
  let abortTid ← eIO (Std.Mutex.new (0 : Nat))
  let gate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let abortCb : IO.Error → IO Unit := fun err => do
    abortCount.atomically do modify (fun n => n + 1)
    abortClosed.atomically do set (sameError err Runtime.AwaitSlot.closedError)
    abortMsg.atomically do set (encodeField (errorText err))
    let tid := (← IO.getTID).toNat
    abortTid.atomically do set tid
    let _ ← Task.Join.resolveFirst? gate localPush ()
    pure ()
  let op : Task.Async Nat := ⟨fun _ _ => pure ()⟩
  let k : Nat → IO Unit := fun _ => do
    contCount.atomically do modify (fun n => n + 1)
  let res ← eIO (Runtime.AwaitSlot.start slot ctx op k abortCb)
  eIO (r.put "stopStart" (startResultText res))
  eIO (Sched.Executor.stop e)
  let _ ← eAsync (joinAwait gate)
  let ccount ← eIO (contCount.atomically do get)
  let acount ← eIO (abortCount.atomically do get)
  let aclosed ← eIO (abortClosed.atomically do get)
  let amsg ← eIO (abortMsg.atomically do get)
  let atid ← eIO (abortTid.atomically do get)
  eIO (r.put "stopContinuationCount" (natText ccount))
  eIO (r.put "stopAbortCount" (natText acount))
  eIO (r.put "stopAbortIsClosedError" (boolText aclosed))
  eIO (r.put "stopAbortMessage" amsg)
  eIO (r.put "stopAbortTid" (natText atid))
  let postRuns ← eIO (Std.Mutex.new false)
  let opPost : Task.Async Nat := ⟨fun k opCtx => do
    postRuns.atomically do set true
    k 0 opCtx⟩
  let postRes ← eIO (Runtime.AwaitSlot.start slot ctx opPost (fun _ => pure ()) (fun _ => pure ()))
  eIO (r.put "stopPostStart" (startResultText postRes))
  let postRan ← eIO (postRuns.atomically do get)
  eIO (r.put "stopPostStartOpRuns" (boolText postRan))
  eIO (Sched.Executor.stop e)
  let gate2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let marker : Task.Item := Task.Item.ofAction do
    let _ ← Task.Join.resolveFirst? gate2 localPush ()
    pure ()
  let _ ← eBase (localPush marker)
  let _ ← eAsync (joinAwait gate2)
  let repeatAbort ← eIO (abortCount.atomically do get)
  eIO (r.put "stopRepeatAbortCount" (natText repeatAbort))

private def ap3RefusedActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let slot ← eIO (Runtime.AwaitSlot.new (α := Nat))
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let contCount ← eIO (Std.Mutex.new (0 : Nat))
  let abortCount ← eIO (Std.Mutex.new (0 : Nat))
  let abortClosed ← eIO (Std.Mutex.new false)
  let abortTid ← eIO (Std.Mutex.new (0 : Nat))
  let gate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let abortCb : IO.Error → IO Unit := fun err => do
    abortCount.atomically do modify (fun n => n + 1)
    abortClosed.atomically do set (sameError err Runtime.AwaitSlot.closedError)
    let tid := (← IO.getTID).toNat
    abortTid.atomically do set tid
    let _ ← Task.Join.resolveFirst? gate localPush ()
    pure ()
  let cap ← eIO (OpCapture.new (α := Nat))
  let k : Nat → IO Unit := fun _ => do
    contCount.atomically do modify (fun n => n + 1)
  let res ← eIO (Runtime.AwaitSlot.start slot ctx cap.op k abortCb)
  eIO (r.put "refusedStart" (startResultText res))
  eIO (Sched.Executor.stop e)
  let stopping ← eIO (Sched.Executor.isStopping e)
  eIO (r.put "refusedStopPublished" (boolText stopping))
  let (kOp, opCtx) ← eIO (cap.take)
  let _ ← eIO (kOp 99 opCtx)
  eIO (r.put "refusedCompletionCalled" "yes")
  let postRuns ← eIO (Std.Mutex.new false)
  let opPost : Task.Async Nat := ⟨fun k opCtx => do
    postRuns.atomically do set true
    k 0 opCtx⟩
  let postRes ← eIO (Runtime.AwaitSlot.start slot ctx opPost (fun _ => pure ()) (fun _ => pure ()))
  eIO (r.put "refusedPostCompletionStart" (startResultText postRes))
  let _ ← eAsync (joinAwait gate)
  let ccount ← eIO (contCount.atomically do get)
  let acount ← eIO (abortCount.atomically do get)
  let aclosed ← eIO (abortClosed.atomically do get)
  let atid ← eIO (abortTid.atomically do get)
  eIO (r.put "refusedContinuationCount" (natText ccount))
  eIO (r.put "refusedAbortCount" (natText acount))
  eIO (r.put "refusedAbortIsClosedError" (boolText aclosed))
  eIO (r.put "refusedAbortTid" (natText atid))
  let postRes2 ← eIO (Runtime.AwaitSlot.start slot ctx opPost (fun _ => pure ()) (fun _ => pure ()))
  eIO (r.put "refusedPostAbortStart" (startResultText postRes2))

private def ap3CancelActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let slot ← eIO (Runtime.AwaitSlot.new (α := Nat))
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let callerToken ← eIO Task.Cancel.new
  let callerCtx := { ctx with cancel := callerToken }
  let contCount ← eIO (Std.Mutex.new (0 : Nat))
  let abortCount ← eIO (Std.Mutex.new (0 : Nat))
  let cap ← eIO (OpCapture.new (α := Nat))
  let k : Nat → IO Unit := fun _ => do
    contCount.atomically do modify (fun n => n + 1)
  let abortCb : IO.Error → IO Unit := fun _ => do
    abortCount.atomically do modify (fun n => n + 1)
  let res ← eIO (Runtime.AwaitSlot.start slot callerCtx cap.op k abortCb)
  eIO (r.put "cancelStart" (startResultText res))
  let _ ← eBase (Task.Cancel.set callerToken)
  let tokenSet ← eBase (Task.Cancel.isSet callerToken)
  eIO (r.put "cancelCallerTokenSet" (boolText tokenSet))
  let (kOp, opCtx) ← eIO (cap.take)
  let _ ← eIO (kOp 41 opCtx)
  eIO (r.put "cancelCompletionCalled" "yes")
  let gateMarker ← eIO (Task.Join.new : IO (Task.Join Unit))
  let marker : Task.Item := Task.Item.ofAction do
    let _ ← Task.Join.resolveFirst? gateMarker localPush ()
    pure ()
  let _ ← eBase (ctx.resumeShared marker)
  let _ ← eAsync (joinAwait gateMarker)
  let ccount ← eIO (contCount.atomically do get)
  let acount ← eIO (abortCount.atomically do get)
  eIO (r.put "cancelContinuationCount" (natText ccount))
  eIO (r.put "cancelAbortCount" (natText acount))
  let ctxPost ← eAsync captureCtx
  let postCount ← eIO (Std.Mutex.new (0 : Nat))
  let postVal ← eIO (Std.Mutex.new (0 : Nat))
  let postTid ← eIO (Std.Mutex.new (0 : Nat))
  let gatePost ← eIO (Task.Join.new : IO (Task.Join Unit))
  let capPost ← eIO (OpCapture.new (α := Nat))
  let kPost : Nat → IO Unit := fun v => do
    postCount.atomically do modify (fun n => n + 1)
    postVal.atomically do set v
    let tid := (← IO.getTID).toNat
    postTid.atomically do set tid
    let _ ← Task.Join.resolveFirst? gatePost localPush ()
    pure ()
  let postRes ← eIO (Runtime.AwaitSlot.start slot ctxPost capPost.op kPost (fun _ => pure ()))
  eIO (r.put "cancelPostCompletionStart" (startResultText postRes))
  let (kPostOp, postCtx) ← eIO (capPost.take)
  let _ ← eIO (kPostOp 44 postCtx)
  let _ ← eAsync (joinAwait gatePost)
  let pc ← eIO (postCount.atomically do get)
  let pv ← eIO (postVal.atomically do get)
  let pt ← eIO (postTid.atomically do get)
  eIO (r.put "cancelPostContinuationCount" (natText pc))
  eIO (r.put "cancelPostContinuationTid" (natText pt))
  eIO (r.put "cancelPostValue" (natText pv))

private def ap3ThrowActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let slot ← eIO (Runtime.AwaitSlot.new (α := Nat))
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let abortCount ← eIO (Std.Mutex.new (0 : Nat))
  let abortCb : IO.Error → IO Unit := fun _ => do
    abortCount.atomically do modify (fun n => n + 1)
  let opThrow : Task.Async Nat := ⟨fun _ _ => throw (IO.Error.userError "await-slot-sync-throw")⟩
  let caught : Except String String ← eIO (do
    try
      let r0 ← Runtime.AwaitSlot.start slot ctx opThrow (fun _ => pure ()) abortCb
      pure (.error (startResultText r0))
    catch err =>
      pure (.ok (errorText err)))
  match caught with
  | .ok msg =>
      eIO (r.put "throwStartThrew" "yes")
      eIO (r.put "throwMessage" (encodeField msg))
  | .error tag =>
      eIO (r.put "throwStartThrew" "no")
      eIO (r.put "throwMessage" (encodeField tag))
  let acount ← eIO (abortCount.atomically do get)
  eIO (r.put "throwAbortCount" (natText acount))
  let postCount ← eIO (Std.Mutex.new (0 : Nat))
  let postVal ← eIO (Std.Mutex.new (0 : Nat))
  let postTid ← eIO (Std.Mutex.new (0 : Nat))
  let gatePost ← eIO (Task.Join.new : IO (Task.Join Unit))
  let capPost ← eIO (OpCapture.new (α := Nat))
  let kPost : Nat → IO Unit := fun v => do
    postCount.atomically do modify (fun n => n + 1)
    postVal.atomically do set v
    let tid := (← IO.getTID).toNat
    postTid.atomically do set tid
    let _ ← Task.Join.resolveFirst? gatePost localPush ()
    pure ()
  let postRes ← eIO (Runtime.AwaitSlot.start slot ctx capPost.op kPost (fun _ => pure ()))
  eIO (r.put "throwPostStart" (startResultText postRes))
  let (kPostOp, postCtx) ← eIO (capPost.take)
  let _ ← eIO (kPostOp 45 postCtx)
  let _ ← eAsync (joinAwait gatePost)
  let pc ← eIO (postCount.atomically do get)
  let pv ← eIO (postVal.atomically do get)
  let pt ← eIO (postTid.atomically do get)
  eIO (r.put "throwPostContinuationCount" (natText pc))
  eIO (r.put "throwPostContinuationTid" (natText pt))
  eIO (r.put "throwPostValue" (natText pv))

private def runAP3 (r : Rec) : IO Unit := do
  runPhase (ap3StopActor r) (fun e => mapWorkerField r e "stopAbortTid" "stopAbortWorker")
  runPhase (ap3RefusedActor r) (fun e => mapWorkerField r e "refusedAbortTid" "refusedAbortWorker")
  runPhase (ap3CancelActor r) (fun e =>
    mapWorkerField r e "cancelPostContinuationTid" "cancelPostContinuationWorker")
  runPhase (ap3ThrowActor r) (fun e =>
    mapWorkerField r e "throwPostContinuationTid" "throwPostContinuationWorker")

private def runScenario (id : String) : IO UInt32 := do
  match id with
  | "AP2" =>
      try
        let r ← Rec.new ap2Keys
        runAP2 r
        say (← r.line "record:awaitslot|case=AP2" ap2Keys)
        return 0
      catch err =>
        IO.eprintln s!"await-slot-contract: SETUP ERROR: {errorText err}"
        return 2
  | "AP3" =>
      try
        let r ← Rec.new ap3Keys
        runAP3 r
        say (← r.line "record:awaitslot|case=AP3" ap3Keys)
        return 0
      catch err =>
        IO.eprintln s!"await-slot-contract: SETUP ERROR: {errorText err}"
        return 2
  | _ =>
      IO.eprintln s!"usage: awaitSlotContract <AP2|AP3>"
      return 2

end AwaitSlotContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "AP2" | "AP3" => AwaitSlotContract.runScenario id
      | _ =>
          IO.eprintln s!"usage: awaitSlotContract <AP2|AP3>"
          return 2
  | _ =>
      IO.eprintln s!"usage: awaitSlotContract <AP2|AP3>"
      return 2
