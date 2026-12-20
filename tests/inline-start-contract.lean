module

import LeanIn

/-!
# Inline-start contract driver

Standalone linked driver for `tests/inline-start-contract.md`. It is compiled from stdin by
`tests/inline-start-contract.sh` against the built tree, linked into a temporary directory, and prints one
`record:inlinestart|case=AP4|...` or `record:inlinestart|case=AP5|...` record for the selected scenario. The
command's `BASE` selector uses temporary compile probes and a declaration search in the shell and does not
invoke this driver.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime
open LeanIn.Sched

namespace InlineStartContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def encodeField (text : String) : String :=
  ((((text.replace "|" "/").replace " " "_").replace "\n" "_").replace "\r" "_").replace "\t" "_"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

private def optNatText : Option Nat → String
  | some n => s!"some:{n}"
  | none => "none"

private def startOutcomeText {α : Type} : Runtime.InlineStart α → String
  | .completed _ => "completed"
  | .deferred _ => "deferred"

private def startValueNat : Runtime.InlineStart Nat → Nat
  | .completed v => v
  | .deferred _ => 0

private def currentTid : IO Nat := do
  return (← IO.getTID).toNat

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
  | none => throw (IO.userError s!"inline-start-contract: record field {k} is undeclared")

private def badFieldChar (c : Char) : Bool :=
  c == '|' || c == '\n' || c == '\r' || c == ' ' || c == '\t'

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    if v.isEmpty then
      throw (IO.userError s!"inline-start-contract: record field {k} is empty")
    if v.any badFieldChar then
      throw (IO.userError s!"inline-start-contract: record field {k} contains whitespace or a pipe")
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

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eBase {α : Type} (act : BaseIO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α := Task.EAsync.ofAsync a

private def joinAwait {α : Type} (cell : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some v => k v ctx
    | none => Task.Join.onReady cell ctx k⟩

private def captureCtx : Task.Async Task.Ctx := ⟨fun k ctx => k ctx ctx⟩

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
    | none => throw (IO.userError s!"inline-start-contract: {tidKey} is not decimal: {tidText}")
  match ← workerOfTid e tid with
  | some w => r.put workerKey (natText w)
  | none => throw (IO.userError s!"inline-start-contract: no metered worker row matches tid {tid} for {workerKey}")

private def runPhase (body : Runtime.Executor 256 → Task.EAsync IO.Error Unit)
    (after : Runtime.Executor 256 → IO Unit) : IO Unit := do
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let carriers ← Runtime.startCarriers e 1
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
-- AP4 — Inline synchronous completion through both startInline and startInlineWithCancel
-- =====================================================================================================

private def ap4Keys : List String := [
  "withCancelOutcome", "withCancelValue", "withCancelPreReturn", "withCancelOnCaller",
  "withCancelWorker", "withCancelTokenPassed", "withCancelHeldBefore", "withCancelHeldAfter",
  "withCancelInjectAfter", "tokenSetBefore", "tokenSetAfter", "tokenReuseOutcome",
  "tokenReuseValue", "tokenReuseOnCaller", "tokenCancelableAfter", "startInlineOutcome",
  "startInlineValue", "startInlinePreReturn", "startInlineOnCaller", "startInlineWorker",
  "startInlineTokenFresh", "startInlineHeldBefore", "startInlineHeldAfter",
  "startInlineInjectAfter"]

private def ap4Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let callerTid ← eIO currentTid
  let suppliedCancel ← eIO Task.Cancel.new
  let s0 ← eIO (Sched.Executor.snapshot e)
  let tokenSetBefore ← eBase (Task.Cancel.isSet suppliedCancel)
  -- Caller-supplied token, first synchronous call.
  let bodyTid11 ← eIO (Std.Mutex.new (0 : Nat))
  let tokenPassed11 ← eIO (Std.Mutex.new false)
  let postMarker11 ← eIO (Std.Mutex.new false)
  let a11 : Task.Async Nat := ⟨fun k bodyCtx => do
    let tid := (← IO.getTID).toNat
    bodyTid11.atomically do set tid
    tokenPassed11.atomically do
      set (Task.Cancel.id bodyCtx.cancel == Task.Cancel.id suppliedCancel)
    k 11 bodyCtx
    postMarker11.atomically do set true⟩
  let res11 ← eIO (Runtime.startInlineWithCancel ctx suppliedCancel a11)
  let s1 ← eIO (Sched.Executor.snapshot e)
  let post11 ← eIO (postMarker11.atomically do get)
  let tid11 ← eIO (bodyTid11.atomically do get)
  let passed11 ← eIO (tokenPassed11.atomically do get)
  let tokenSetAfter ← eBase (Task.Cancel.isSet suppliedCancel)
  let preReturn11 := match res11 with
    | .completed v => post11 && v == 11
    | .deferred _ => false
  eIO (r.put "withCancelOutcome" (startOutcomeText res11))
  eIO (r.put "withCancelValue" (natText (startValueNat res11)))
  eIO (r.put "withCancelPreReturn" (boolText preReturn11))
  eIO (r.put "withCancelOnCaller" (boolText (tid11 == callerTid)))
  eIO (r.put "withCancelTid" (natText tid11))
  eIO (r.put "withCancelTokenPassed" (boolText passed11))
  eIO (r.put "withCancelHeldBefore" (natText s0.held))
  eIO (r.put "withCancelHeldAfter" (natText s1.held))
  eIO (r.put "withCancelInjectAfter" (natText s1.inject.length))
  eIO (r.put "tokenSetBefore" (boolText tokenSetBefore))
  eIO (r.put "tokenSetAfter" (boolText tokenSetAfter))
  -- Reuse the same supplied token in a second synchronous call.
  let bodyTid12 ← eIO (Std.Mutex.new (0 : Nat))
  let postMarker12 ← eIO (Std.Mutex.new false)
  let a12 : Task.Async Nat := ⟨fun k bodyCtx => do
    let tid := (← IO.getTID).toNat
    bodyTid12.atomically do set tid
    k 12 bodyCtx
    postMarker12.atomically do set true⟩
  let res12 ← eIO (Runtime.startInlineWithCancel ctx suppliedCancel a12)
  let tid12 ← eIO (bodyTid12.atomically do get)
  let post12 ← eIO (postMarker12.atomically do get)
  eIO (r.put "tokenReuseOutcome" (startOutcomeText res12))
  eIO (r.put "tokenReuseValue" (natText (startValueNat res12)))
  eIO (r.put "tokenReuseOnCaller" (boolText ((tid12 == callerTid) && post12)))
  eIO (Task.Cancel.cancel suppliedCancel)
  let cancelable ← eBase (Task.Cancel.isSet suppliedCancel)
  eIO (r.put "tokenCancelableAfter" (boolText cancelable))
  -- Fresh-token startInline synchronous call.
  let s2 ← eIO (Sched.Executor.snapshot e)
  let bodyTid13 ← eIO (Std.Mutex.new (0 : Nat))
  let postMarker13 ← eIO (Std.Mutex.new false)
  let freshToken13 ← eIO (Std.Mutex.new false)
  let a13 : Task.Async Nat := ⟨fun k bodyCtx => do
    let tid := (← IO.getTID).toNat
    bodyTid13.atomically do set tid
    freshToken13.atomically do
      set (Task.Cancel.id bodyCtx.cancel != Task.Cancel.id ctx.cancel)
    k 13 bodyCtx
    postMarker13.atomically do set true⟩
  let res13 ← eIO (Runtime.startInline ctx a13)
  let s3 ← eIO (Sched.Executor.snapshot e)
  let post13 ← eIO (postMarker13.atomically do get)
  let tid13 ← eIO (bodyTid13.atomically do get)
  let fresh13 ← eIO (freshToken13.atomically do get)
  let preReturn13 := match res13 with
    | .completed v => post13 && v == 13
    | .deferred _ => false
  eIO (r.put "startInlineOutcome" (startOutcomeText res13))
  eIO (r.put "startInlineValue" (natText (startValueNat res13)))
  eIO (r.put "startInlinePreReturn" (boolText preReturn13))
  eIO (r.put "startInlineOnCaller" (boolText (tid13 == callerTid)))
  eIO (r.put "startInlineTid" (natText tid13))
  eIO (r.put "startInlineTokenFresh" (boolText fresh13))
  eIO (r.put "startInlineHeldBefore" (natText s2.held))
  eIO (r.put "startInlineHeldAfter" (natText s3.held))
  eIO (r.put "startInlineInjectAfter" (natText s3.inject.length))

private def runAP4 (r : Rec) : IO Unit := do
  runPhase (ap4Actor r) (fun e => do
    mapWorkerField r e "withCancelTid" "withCancelWorker"
    mapWorkerField r e "startInlineTid" "startInlineWorker")

-- =====================================================================================================
-- AP5 — Inline suspension returns a standard handle; route completion and supplied-token cancellation
-- =====================================================================================================

private def ap5Keys : List String := [
  "deferredOutcome", "deferredHandlePending", "deferredHeldBefore", "deferredHeldAfter",
  "deferredInjectAfter", "deferredFreshToken", "deferredCompleteValue", "deferredCellValue",
  "deferredCompletionWorker", "cancelStartOutcome", "cancelHandlePending", "cancelHeldAfter",
  "cancelInjectAfter", "cancelSuppliedTokenPaired", "cancelSuppliedTokenSetBefore",
  "cancelCleanupRegistered", "cancelSuppliedTokenSetAfter", "cancelGateReleased", "cancelValue",
  "cancelCellValue", "cancelCleanupCount", "cancelCleanupBeforeSettle", "cancelBodyAfterCount",
  "cancelSecondCellValue", "cancelSecondCleanupCount", "cancelSettledOnce", "cancelWorker"]

private def ap5Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  -- Normal-route completion through a fresh-token handle.
  let g1 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let g1Token ← eIO Task.Cancel.new
  let g1Handle : Task.Task Unit := ⟨g1, g1Token⟩
  let bodyDone1 ← eIO (Std.Mutex.new (0 : Nat))
  let a21 : Task.Async Nat := ⟨fun k bodyCtx =>
    (Task.Async.await g1Handle).step (fun _ c2 => do
      bodyDone1.atomically do modify (fun n => n + 1)
      k 21 c2) bodyCtx⟩
  let s0 ← eIO (Sched.Executor.snapshot e)
  let res1 ← eIO (Runtime.startInline ctx a21)
  let s1 ← eIO (Sched.Executor.snapshot e)
  eIO (r.put "deferredOutcome" (startOutcomeText res1))
  match res1 with
  | .deferred h1 =>
      let pending1 ← eIO (do
        match ← Task.Join.value? h1.cell with
        | none => pure true
        | some _ => pure false)
      let fresh1 := Task.Cancel.id h1.token != Task.Cancel.id ctx.cancel
      eIO (r.put "deferredHandlePending" (boolText pending1))
      eIO (r.put "deferredHeldBefore" (natText s0.held))
      eIO (r.put "deferredHeldAfter" (natText s1.held))
      eIO (r.put "deferredInjectAfter" (natText s1.inject.length))
      eIO (r.put "deferredFreshToken" (boolText fresh1))
      let _ ← eIO (Task.Join.resolveFirst? g1 localPush ())
      let v1 ← eAsync (Task.Async.await h1)
      let cell1 ← eIO (Task.Join.value? h1.cell)
      let tid1 ← eIO currentTid
      eIO (r.put "deferredCompleteValue" (natText v1))
      eIO (r.put "deferredCellValue" (optNatText cell1))
      eIO (r.put "deferredCompletionTid" (natText tid1))
  | .completed v =>
      eIO (r.put "deferredHandlePending" "no")
      eIO (r.put "deferredHeldBefore" (natText s0.held))
      eIO (r.put "deferredHeldAfter" (natText s1.held))
      eIO (r.put "deferredInjectAfter" (natText s1.inject.length))
      eIO (r.put "deferredFreshToken" "no")
      eIO (r.put "deferredCompleteValue" (natText v))
      eIO (r.put "deferredCellValue" "none")
      let tid1 ← eIO currentTid
      eIO (r.put "deferredCompletionTid" (natText tid1))
  -- Supplied-token suspension with registered cleanup and cancellation.
  let g2 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let g2Token ← eIO Task.Cancel.new
  let g2Handle : Task.Task Unit := ⟨g2, g2Token⟩
  let suppliedCancel ← eIO Task.Cancel.new
  let bodyAfter ← eIO (Std.Mutex.new (0 : Nat))
  let a2 : Task.Async Nat := ⟨fun k bodyCtx =>
    (Task.Async.await g2Handle).step (fun _ c2 => do
      bodyAfter.atomically do modify (fun n => n + 1)
      k 100 c2) bodyCtx⟩
  let res2 ← eIO (Runtime.startInlineWithCancel ctx suppliedCancel a2)
  let s2 ← eIO (Sched.Executor.snapshot e)
  let h2 : Task.Task Nat ← eIO (match res2 with
    | .deferred h => pure h
    | .completed _ => do
        let cell ← (Task.Join.new : IO (Task.Join Nat))
        pure (⟨cell, suppliedCancel⟩ : Task.Task Nat))
  let pending2 ← eIO (do
    match ← Task.Join.value? h2.cell with
    | none => pure true
    | some _ => pure false)
  let paired2 := Task.Cancel.id h2.token == Task.Cancel.id suppliedCancel
  let setBefore2 ← eBase (Task.Cancel.isSet suppliedCancel)
  eIO (r.put "cancelStartOutcome" (startOutcomeText res2))
  eIO (r.put "cancelHandlePending" (boolText pending2))
  eIO (r.put "cancelHeldAfter" (natText s2.held))
  eIO (r.put "cancelInjectAfter" (natText s2.inject.length))
  eIO (r.put "cancelSuppliedTokenPaired" (boolText paired2))
  eIO (r.put "cancelSuppliedTokenSetBefore" (boolText setBefore2))
  let cleanupCount ← eIO (Std.Mutex.new (0 : Nat))
  let cleanupAsync : Task.Async Unit := ⟨fun k c => do
    cleanupCount.atomically do modify (fun n => n + 1)
    k () c⟩
  let registeredRef ← eIO (Std.Mutex.new false)
  eIO ((Task.onCancel h2 cleanupAsync).step
    (fun b _ => registeredRef.atomically do set b) ctx)
  let registered ← eIO (registeredRef.atomically do get)
  eIO (r.put "cancelCleanupRegistered" (boolText registered))
  eIO (Task.cancel h2 localPush 99)
  let setAfter2 ← eBase (Task.Cancel.isSet suppliedCancel)
  eIO (r.put "cancelSuppliedTokenSetAfter" (boolText setAfter2))
  let released ← eIO (Task.Join.resolveFirst? g2 localPush ())
  eIO (r.put "cancelGateReleased" (boolText released))
  let v2 ← eAsync (Task.Async.await h2)
  let cell2 ← eIO (Task.Join.value? h2.cell)
  let clean1 ← eIO (cleanupCount.atomically do get)
  let body1 ← eIO (bodyAfter.atomically do get)
  let tid2 ← eIO currentTid
  eIO (r.put "cancelValue" (natText v2))
  eIO (r.put "cancelCellValue" (optNatText cell2))
  eIO (r.put "cancelCleanupCount" (natText clean1))
  eIO (r.put "cancelCleanupBeforeSettle" (boolText (clean1 == 1)))
  eIO (r.put "cancelBodyAfterCount" (natText body1))
  eIO (r.put "cancelTid" (natText tid2))
  eIO (Task.cancel h2 localPush 100)
  let markerGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let marker : Task.Item := Task.Item.ofAction do
    let _ ← Task.Join.resolveFirst? markerGate localPush ()
    pure ()
  let _ ← eBase (localPush marker)
  let _ ← eAsync (joinAwait markerGate)
  let cell3 ← eIO (Task.Join.value? h2.cell)
  let clean2 ← eIO (cleanupCount.atomically do get)
  eIO (r.put "cancelSecondCellValue" (optNatText cell3))
  eIO (r.put "cancelSecondCleanupCount" (natText clean2))
  eIO (r.put "cancelSettledOnce" (boolText ((cell3 == some 99) && (clean2 == 1))))

private def runAP5 (r : Rec) : IO Unit := do
  runPhase (ap5Actor r) (fun e => do
    mapWorkerField r e "deferredCompletionTid" "deferredCompletionWorker"
    mapWorkerField r e "cancelTid" "cancelWorker")

private def runScenario (id : String) : IO UInt32 := do
  match id with
  | "AP4" =>
      try
        let r ← Rec.new ap4Keys
        runAP4 r
        say (← r.line "record:inlinestart|case=AP4" ap4Keys)
        return 0
      catch err =>
        IO.eprintln s!"inline-start-contract: SETUP ERROR: {errorText err}"
        return 2
  | "AP5" =>
      try
        let r ← Rec.new ap5Keys
        runAP5 r
        say (← r.line "record:inlinestart|case=AP5" ap5Keys)
        return 0
      catch err =>
        IO.eprintln s!"inline-start-contract: SETUP ERROR: {errorText err}"
        return 2
  | _ =>
      IO.eprintln s!"usage: inlineStartContract <AP4|AP5>"
      return 2

end InlineStartContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "AP4" | "AP5" => InlineStartContract.runScenario id
      | _ =>
          IO.eprintln s!"usage: inlineStartContract <AP4|AP5>"
          return 2
  | _ =>
      IO.eprintln s!"usage: inlineStartContract <AP4|AP5>"
      return 2
