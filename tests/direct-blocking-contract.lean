module

import LeanIn

/-!
# Direct blocking continuation contract driver

Standalone linked driver for `tests/direct-blocking-contract.md`. It is compiled from stdin by
`tests/direct-blocking-contract.sh` against the built tree, linked into a temporary directory, and prints one
`record:blockingdirect|case=AP6|...` record. The command's `BASE` selector uses temporary compile probes and a
declaration search in the shell and does not invoke this driver.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime
open LeanIn.Sched

namespace DirectBlockingContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def encodeValue (text : String) : String :=
  ((((text.replace "|" "/").replace " " "_").replace "\n" "_").replace "\r" "_").replace "\t" "_"

private def messageText : IO.Error → String
  | .userError message => message
  | other => toString other

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def encodeError (e : IO.Error) : String := encodeValue (messageText e)

private def exceptNatText : Except IO.Error Nat → String
  | .ok v => s!"ok:{v}"
  | .error e => s!"error:{encodeError e}"

private def optExceptNatText : Option (Except IO.Error Nat) → String
  | some r => exceptNatText r
  | none => "absent"

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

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
  | none => throw (IO.userError s!"direct-blocking-contract: record field {k} is undeclared")

private def badFieldChar (c : Char) : Bool :=
  c == '|' || c == '\n' || c == '\r' || c == ' ' || c == '\t'

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    if v.isEmpty then
      throw (IO.userError s!"direct-blocking-contract: record field {k} is empty")
    if v.any badFieldChar then
      throw (IO.userError s!"direct-blocking-contract: record field {k} contains whitespace or a pipe")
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

private def Latch.signalBase (l : Latch) : BaseIO Unit := do
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit := do
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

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
    | none => throw (IO.userError s!"direct-blocking-contract: {tidKey} is not decimal: {tidText}")
  match ← workerOfTid e tid with
  | some w => r.put workerKey (natText w)
  | none =>
      throw (IO.userError
        s!"direct-blocking-contract: no metered worker row matches tid {tid} for {workerKey}")

/-- Run an action and report its IO.Error message (encoded for the record), or `__accepted__` when it did not
throw. A thrown IO.Error from a lifted action must be caught in the IO layer, before the EAsync lift. -/
private def catchAccepted {α : Type} (act : IO α) : IO String := do
  try
    let _ ← act
    pure "__accepted__"
  catch err =>
    pure (encodeError err)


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

/-- Push one marker through the shared route and yield until it fires, so items queued ahead of it on the
shared route have been processed before the scenario reads its observations. -/
private def flushShared (ctx : Task.Ctx) : Task.EAsync IO.Error Unit := do
  let gate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let marker : Task.Item := Task.Item.ofAction do
    let _ ← Task.Join.resolveFirst? gate ctx.resumeShared ()
    pure ()
  let _ ← eBase (ctx.resumeShared marker)
  let _ ← eAsync (joinAwait gate)
  pure ()

/-- Read a counter from a mutex-guarded Nat. -/
private def readNat (m : Std.Mutex Nat) : Task.EAsync IO.Error Nat := eIO (m.atomically do get)

/-- Read a Bool from a mutex-guarded flag. -/
private def readBool (m : Std.Mutex Bool) : Task.EAsync IO.Error Bool := eIO (m.atomically do get)

/-- Read an optional outcome from a mutex-guarded slot. -/
private def readOutcome (m : Std.Mutex (Option (Except IO.Error Nat))) :
    Task.EAsync IO.Error (Option (Except IO.Error Nat)) := eIO (m.atomically do get)

private def incrementNat (m : Std.Mutex Nat) : IO Unit := do
  m.atomically do
    let n ← get
    set (n + 1)

private def incrementNatBase (m : Std.Mutex Nat) : BaseIO Unit := do
  m.atomically do
    let n ← get
    set (n + 1)

/-- The field names of the AP6 record, in exact order. -/
private def ap6Keys : List String := [
  "hooksPendingBefore", "submitSuccessOutcome", "submitSuccessDeliverCount",
  "submitSuccessSameThread", "submitSuccessOffCaller", "submitThrowOutcome",
  "submitThrowDeliverCount", "submitAfterThrowOutcome", "submitAfterThrowDeliverCount",
  "submitRefusalMessage", "submitRefusalActionRuns", "submitRefusalDeliverCount",
  "fifoOrder", "fifoCount", "stdRefusalMessage", "stdRefusalActionRuns",
  "drainOnStopRan", "hooksPendingAfterDirect", "spawnDirectSuccessOutcome",
  "spawnDirectSuccessCount", "spawnDirectOnCarrier", "spawnDirectActionOffCarrier",
  "spawnDirectWorker", "spawnDirectHeldAfter", "spawnDirectInjectAfter",
  "spawnDirectErrorOutcome", "spawnDirectErrorCount", "spawnDirectAfterErrorOutcome",
  "spawnDirectAfterErrorCount", "spawnDirectTotalCount", "spawnDirectRefusalMessage",
  "spawnDirectRefusalActionRuns", "spawnDirectRefusalContinuationCount",
  "cancelSkipTokenSet", "cancelSkipActionRuns", "cancelSkipContinuationCount",
  "cancelSkipMarkerProcessed", "hooksExistingPeak", "hooksExistingOutcome",
  "hooksPendingAfterExisting"]

private def ap6Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let callerTid ← eIO currentTid
  let hooks ← eIO Runtime.Hooks.new
  let hooksPendingBefore ← eIO (Runtime.pending hooks)

  eIO (r.put "hooksPendingBefore" (natText hooksPendingBefore))

  -- -------------------------------------------------------------------------------------------------
  -- Direct submitContinuation accepted success, action throw, after-throw and refusal
  -- -------------------------------------------------------------------------------------------------
  let p1 ← eIO (Runtime.BlockingPool.new 1)

  let successCount ← eIO (Std.Mutex.new (0 : Nat))
  let successOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let successActTid ← eIO (Std.Mutex.new (0 : Nat))
  let successDelTid ← eIO (Std.Mutex.new (0 : Nat))
  let successGate ← eIO Latch.new
  let successAct : IO Nat := do
    successActTid.atomically do set (← IO.getTID).toNat
    pure 7
  let successDeliver : Except IO.Error Nat → BaseIO Unit := fun res => do
    incrementNatBase successCount
    successOutcome.atomically do set (some res)
    successDelTid.atomically do set (← IO.getTID).toNat
    successGate.signalBase
  eIO (Runtime.BlockingPool.submitContinuation p1 successAct successDeliver)
  eIO successGate.wait


  let throwCount ← eIO (Std.Mutex.new (0 : Nat))
  let throwOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let throwGate ← eIO Latch.new
  let throwAct : IO Nat := do
    throw (IO.userError "blocking-direct-action-error")
  let throwDeliver : Except IO.Error Nat → BaseIO Unit := fun res => do
    incrementNatBase throwCount
    throwOutcome.atomically do set (some res)
    throwGate.signalBase
  eIO (Runtime.BlockingPool.submitContinuation p1 throwAct throwDeliver)
  eIO throwGate.wait


  let afterThrowCount ← eIO (Std.Mutex.new (0 : Nat))
  let afterThrowOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let afterThrowGate ← eIO Latch.new
  let afterThrowAct : IO Nat := do
    pure 8
  let afterThrowDeliver : Except IO.Error Nat → BaseIO Unit := fun res => do
    incrementNatBase afterThrowCount
    afterThrowOutcome.atomically do set (some res)
    afterThrowGate.signalBase
  eIO (Runtime.BlockingPool.submitContinuation p1 afterThrowAct afterThrowDeliver)
  eIO afterThrowGate.wait


  eIO (Runtime.BlockingPool.shutdownAndWait p1)

  let sCount ← readNat successCount
  let sOutcome ← readOutcome successOutcome
  let sActTid ← readNat successActTid
  let sDelTid ← readNat successDelTid
  let tCount ← readNat throwCount
  let tOutcome ← readOutcome throwOutcome
  let aCount ← readNat afterThrowCount
  let aOutcome ← readOutcome afterThrowOutcome
  eIO (r.put "submitSuccessOutcome" (optExceptNatText sOutcome))
  eIO (r.put "submitSuccessDeliverCount" (natText sCount))
  eIO (r.put "submitSuccessSameThread" (boolText (sActTid == sDelTid)))
  eIO (r.put "submitSuccessOffCaller"
    (boolText (sActTid != callerTid && sDelTid != callerTid)))
  eIO (r.put "submitThrowOutcome" (optExceptNatText tOutcome))
  eIO (r.put "submitThrowDeliverCount" (natText tCount))
  eIO (r.put "submitAfterThrowOutcome" (optExceptNatText aOutcome))
  eIO (r.put "submitAfterThrowDeliverCount" (natText aCount))


  let pRefuse ← eIO (Runtime.BlockingPool.new 1)
  eIO (Runtime.BlockingPool.shutdown pRefuse)
  let refuseActionRuns ← eIO (Std.Mutex.new (0 : Nat))
  let refuseDeliverCount ← eIO (Std.Mutex.new (0 : Nat))
  let refuseAct : IO Nat := do
    incrementNat refuseActionRuns
    pure 1
  let refuseDeliver : Except IO.Error Nat → BaseIO Unit := fun _ => do
    incrementNatBase refuseDeliverCount
  let submitRefusalMessage ← eIO
    (catchAccepted (Runtime.BlockingPool.submitContinuation pRefuse refuseAct refuseDeliver))
  eIO (Runtime.BlockingPool.shutdownAndWait pRefuse)

  let refActRuns ← readNat refuseActionRuns
  let refDelCount ← readNat refuseDeliverCount
  eIO (r.put "submitRefusalMessage" submitRefusalMessage)
  eIO (r.put "submitRefusalActionRuns" (natText refActRuns))
  eIO (r.put "submitRefusalDeliverCount" (natText refDelCount))

  -- -------------------------------------------------------------------------------------------------
  -- Public BlockingPool FIFO, worker survival, drain-on-stop and standard submit refusal
  -- -------------------------------------------------------------------------------------------------
  let pFifo ← eIO (Runtime.BlockingPool.new 1)
  let orderM ← eIO (Std.Mutex.new "")
  let fifoCountM ← eIO (Std.Mutex.new (0 : Nat))
  let abcGate ← eIO Latch.new
  let dRelease ← eIO Latch.new
  let dDone ← eIO Latch.new
  let dRanM ← eIO (Std.Mutex.new false)
  let appendOrder (ch : String) : IO Unit := do
    orderM.atomically do modify (fun s => s ++ ch)
  let bumpCount : IO Nat := do
    fifoCountM.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1)
  let jobA : IO Unit := do
    appendOrder "a"
    let n ← bumpCount
    if n == 3 then abcGate.signal
  let jobB : IO Unit := do
    appendOrder "b"
    let n ← bumpCount
    if n == 3 then abcGate.signal
  let jobC : IO Unit := do
    appendOrder "c"
    let n ← bumpCount
    if n == 3 then abcGate.signal
  eIO (Runtime.BlockingPool.submit pFifo jobA)
  eIO (Runtime.BlockingPool.submit pFifo jobB)
  eIO (Runtime.BlockingPool.submit pFifo jobC)
  eIO abcGate.wait

  let jobD : IO Unit := do
    dRelease.wait
    appendOrder "d"
    let _ ← bumpCount
    dRanM.atomically do set true
    dDone.signal
  eIO (Runtime.BlockingPool.submit pFifo jobD)
  eIO (Runtime.BlockingPool.shutdown pFifo)

  let stdRefusedRuns ← eIO (Std.Mutex.new (0 : Nat))
  let stdRefusedJob : IO Unit := do
    incrementNat stdRefusedRuns
  let stdRefusalMessage ← eIO (catchAccepted (Runtime.BlockingPool.submit pFifo stdRefusedJob))
  eIO dRelease.signal
  eIO dDone.wait

  eIO (Runtime.BlockingPool.shutdownAndWait pFifo)

  let fifoOrder ← eIO (orderM.atomically do get)
  let fifoCount ← readNat fifoCountM
  let stdRefusedCount ← readNat stdRefusedRuns
  let dRan ← readBool dRanM
  eIO (r.put "fifoOrder" fifoOrder)
  eIO (r.put "fifoCount" (natText fifoCount))
  eIO (r.put "stdRefusalMessage" stdRefusalMessage)
  eIO (r.put "stdRefusalActionRuns" (natText stdRefusedCount))
  eIO (r.put "drainOnStopRan" (boolText dRan))

  -- -------------------------------------------------------------------------------------------------
  -- spawnBlockingDirect success, error, after-error and refusal on the worker-0 actor
  -- -------------------------------------------------------------------------------------------------

  let pDirect ← eIO (Runtime.BlockingPool.new 1)
  let spawnTotalCount ← eIO (Std.Mutex.new (0 : Nat))

  let snCount ← eIO (Std.Mutex.new (0 : Nat))
  let snOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let snActTid ← eIO (Std.Mutex.new (0 : Nat))
  let snContTid ← eIO (Std.Mutex.new (0 : Nat))
  let snRelease ← eIO Latch.new
  let snGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let snAct : IO Nat := do
    snActTid.atomically do set (← IO.getTID).toNat
    snRelease.wait
    pure 31
  let snK : Except IO.Error Nat → Task.Ctx → IO Unit := fun res ctx' => do
    incrementNat snCount
    incrementNat spawnTotalCount
    snOutcome.atomically do set (some res)
    snContTid.atomically do set (← IO.getTID).toNat
    let _ ← Task.Join.resolveFirst? snGate ctx'.resumeShared ()
    pure ()
  eIO (Runtime.spawnBlockingDirect pDirect ctx snAct snK)

  let snapAfterSubmit ← eIO (Sched.Executor.snapshot e)
  eIO (r.put "spawnDirectHeldAfter" (natText snapAfterSubmit.held))
  eIO (r.put "spawnDirectInjectAfter" (natText snapAfterSubmit.inject.length))
  eIO snRelease.signal

  let _ ← eAsync (joinAwait snGate)


  let erCount ← eIO (Std.Mutex.new (0 : Nat))
  let erOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let erGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let erAct : IO Nat := do
    throw (IO.userError "blocking-direct-action-error")
  let erK : Except IO.Error Nat → Task.Ctx → IO Unit := fun res ctx' => do
    incrementNat erCount
    incrementNat spawnTotalCount
    erOutcome.atomically do set (some res)
    let _ ← Task.Join.resolveFirst? erGate ctx'.resumeShared ()
    pure ()
  eIO (Runtime.spawnBlockingDirect pDirect ctx erAct erK)
  let _ ← eAsync (joinAwait erGate)


  let afCount ← eIO (Std.Mutex.new (0 : Nat))
  let afOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let afGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let afAct : IO Nat := do
    pure 32
  let afK : Except IO.Error Nat → Task.Ctx → IO Unit := fun res ctx' => do
    incrementNat afCount
    incrementNat spawnTotalCount
    afOutcome.atomically do set (some res)
    let _ ← Task.Join.resolveFirst? afGate ctx'.resumeShared ()
    pure ()
  eIO (Runtime.spawnBlockingDirect pDirect ctx afAct afK)
  let _ ← eAsync (joinAwait afGate)


  eIO (Runtime.BlockingPool.shutdownAndWait pDirect)

  flushShared ctx


  let snCountV ← readNat snCount
  let snOutcomeV ← readOutcome snOutcome
  let snActTidV ← readNat snActTid
  let snContTidV ← readNat snContTid
  let erCountV ← readNat erCount
  let erOutcomeV ← readOutcome erOutcome
  let afCountV ← readNat afCount
  let afOutcomeV ← readOutcome afOutcome
  let totalCountV ← readNat spawnTotalCount
  eIO (r.put "spawnDirectSuccessOutcome" (optExceptNatText snOutcomeV))
  eIO (r.put "spawnDirectSuccessCount" (natText snCountV))
  eIO (r.put "spawnDirectOnCarrier" (boolText (snContTidV == callerTid)))
  eIO (r.put "spawnDirectActionOffCarrier"
    (boolText (snActTidV != snContTidV && snActTidV != callerTid)))
  eIO (r.put "spawnDirectContTid" (natText snContTidV))
  eIO (r.put "spawnDirectErrorOutcome" (optExceptNatText erOutcomeV))
  eIO (r.put "spawnDirectErrorCount" (natText erCountV))
  eIO (r.put "spawnDirectAfterErrorOutcome" (optExceptNatText afOutcomeV))
  eIO (r.put "spawnDirectAfterErrorCount" (natText afCountV))
  eIO (r.put "spawnDirectTotalCount" (natText totalCountV))


  let pDirectRefuse ← eIO (Runtime.BlockingPool.new 1)
  eIO (Runtime.BlockingPool.shutdown pDirectRefuse)
  let drActRuns ← eIO (Std.Mutex.new (0 : Nat))
  let drContCount ← eIO (Std.Mutex.new (0 : Nat))
  let drAct : IO Nat := do
    incrementNat drActRuns
    pure 1
  let drK : Except IO.Error Nat → Task.Ctx → IO Unit := fun _ _ => do
    incrementNat drContCount
  let spawnDirectRefusalMessage ← eIO
    (catchAccepted (Runtime.spawnBlockingDirect pDirectRefuse ctx drAct drK))
  eIO (Runtime.BlockingPool.shutdownAndWait pDirectRefuse)

  let drActRunsV ← readNat drActRuns
  let drContCountV ← readNat drContCount
  eIO (r.put "spawnDirectRefusalMessage" spawnDirectRefusalMessage)
  eIO (r.put "spawnDirectRefusalActionRuns" (natText drActRunsV))
  eIO (r.put "spawnDirectRefusalContinuationCount" (natText drContCountV))

  -- -------------------------------------------------------------------------------------------------
  -- spawnBlockingDirect cancellation: the waiting token is set so the continuation is skipped
  -- -------------------------------------------------------------------------------------------------

  let pCancel ← eIO (Runtime.BlockingPool.new 1)
  let callerCancel ← eIO Task.Cancel.new
  let callerCtx : Task.Ctx := { ctx with cancel := callerCancel }
  let cancelRelease ← eIO Latch.new
  let cancelActRuns ← eIO (Std.Mutex.new (0 : Nat))
  let cancelContCount ← eIO (Std.Mutex.new (0 : Nat))
  let cancelAct : IO Nat := do
    cancelRelease.wait
    incrementNat cancelActRuns
    pure 33
  let cancelK : Except IO.Error Nat → Task.Ctx → IO Unit := fun _ _ => do
    incrementNat cancelContCount
  eIO (Runtime.spawnBlockingDirect pCancel callerCtx cancelAct cancelK)
  eIO (Task.Cancel.cancel callerCancel)
  let cancelTokenSet ← eBase (Task.Cancel.isSet callerCancel)
  eIO cancelRelease.signal
  eIO (Runtime.BlockingPool.shutdownAndWait pCancel)

  let markerGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let markerRan ← eIO (Std.Mutex.new false)
  let cancelMarker : Task.Item := Task.Item.ofAction do
    markerRan.atomically do set true
    let _ ← Task.Join.resolveFirst? markerGate ctx.resumeShared ()
    pure ()
  let _ ← eBase (ctx.resumeShared cancelMarker)
  let _ ← eAsync (joinAwait markerGate)

  let cancelActRunsV ← readNat cancelActRuns
  let cancelContCountV ← readNat cancelContCount
  let markerRanV ← readBool markerRan
  eIO (r.put "cancelSkipTokenSet" (boolText cancelTokenSet))
  eIO (r.put "cancelSkipActionRuns" (natText cancelActRunsV))
  eIO (r.put "cancelSkipContinuationCount" (natText cancelContCountV))
  eIO (r.put "cancelSkipMarkerProcessed" (boolText markerRanV))

  -- -------------------------------------------------------------------------------------------------
  -- Hooks witness stays zero for the direct path, one peak for the existing spawnBlockingE path
  -- -------------------------------------------------------------------------------------------------
  let hooksPendingAfterDirect ← eIO (Runtime.pending hooks)
  eIO (r.put "hooksPendingAfterDirect" (natText hooksPendingAfterDirect))


  let pHooks ← eIO (Runtime.BlockingPool.new 1)
  let hookRelease ← eIO Latch.new
  let hookOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let hookGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let hookAct : IO Nat := do
    hookRelease.wait
    pure 41
  let hookCont : Except IO.Error Nat → Task.Ctx → IO Unit := fun res ctx' => do
    hookOutcome.atomically do set (some res)
    let _ ← Task.Join.resolveFirst? hookGate ctx'.resumeShared ()
    pure ()
  eIO ((Runtime.spawnBlockingE pHooks hooks hookAct).step hookCont ctx)

  let hooksExistingPeak ← eIO (Runtime.pending hooks)
  eIO (r.put "hooksExistingPeak" (natText hooksExistingPeak))
  eIO hookRelease.signal

  let _ ← eAsync (joinAwait hookGate)

  let hooksPendingAfterExisting ← eIO (Runtime.pending hooks)
  let hookOutcomeV ← readOutcome hookOutcome
  eIO (r.put "hooksExistingOutcome" (optExceptNatText hookOutcomeV))
  eIO (r.put "hooksPendingAfterExisting" (natText hooksPendingAfterExisting))
  eIO (Runtime.BlockingPool.shutdownAndWait pHooks)
  pure ()

private def runAP6 (r : Rec) : IO Unit := do
  runPhase (ap6Actor r) (fun e => do
    mapWorkerField r e "spawnDirectContTid" "spawnDirectWorker")

private def runScenario (id : String) : IO UInt32 := do
  match id with
  | "AP6" =>
      try
        let r ← Rec.new ap6Keys
        runAP6 r
        say (← r.line "record:blockingdirect|case=AP6" ap6Keys)
        return 0
      catch err =>
        IO.eprintln s!"direct-blocking-contract: SETUP ERROR: {errorText err}"
        return 2
  | _ =>
      IO.eprintln s!"usage: directBlockingContract <AP6>"
      return 2

end DirectBlockingContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "AP6" => DirectBlockingContract.runScenario id
      | _ =>
          IO.eprintln s!"usage: directBlockingContract <AP6>"
          return 2
  | _ =>
      IO.eprintln s!"usage: directBlockingContract <AP6>"
      return 2
