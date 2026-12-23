module

import LeanIn

/-!
# Blocking cancellation contract driver

Standalone linked driver for `tests/blocking-cancel-contract.md`. It is compiled from stdin by
`tests/blocking-cancel-contract.sh` against the built tree, linked into a temporary directory, and prints one
`record:blockingcancel|case=<BCn>|...` record. The `PARSER`, `BASE` and `BC9` selectors run in the shell and do
not invoke this driver.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime
open LeanIn.Sched

namespace BlockingCancelContract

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

private def blockingNatText : Except BlockingError Nat → String
  | .ok v => s!"ok:{v}"
  | .error .interrupted => "error:interrupted"
  | .error (.io e) => s!"error:io:{encodeError e}"

private def interruptText : InterruptResult → String
  | .accepted => "accepted"
  | .alreadyRequested => "alreadyRequested"
  | .settled => "settled"

private def optNatText : Option Nat → String
  | some _ => "some"
  | none => "none"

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
  | none => throw (IO.userError s!"blocking-cancel-contract: record field {k} is undeclared")

private def badFieldChar (c : Char) : Bool :=
  c == '|' || c == '\n' || c == '\r' || c == ' ' || c == '\t'

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    if v.isEmpty then
      throw (IO.userError s!"blocking-cancel-contract: record field {k} is empty")
    if v.any badFieldChar then
      throw (IO.userError s!"blocking-cancel-contract: record field {k} contains whitespace or a pipe")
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
    | none => throw (IO.userError s!"blocking-cancel-contract: {tidKey} is not decimal: {tidText}")
  match ← workerOfTid e tid with
  | some w => r.put workerKey (natText w)
  | none =>
      throw (IO.userError
        s!"blocking-cancel-contract: no metered worker row matches tid {tid} for {workerKey}")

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

private def flushShared (ctx : Task.Ctx) : Task.EAsync IO.Error Unit := do
  let gate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let marker : Task.Item := Task.Item.ofAction do
    let _ ← Task.Join.resolveFirst? gate ctx.resumeShared ()
    pure ()
  let _ ← eBase (ctx.resumeShared marker)
  let _ ← eAsync (joinAwait gate)
  pure ()

private def readNat (m : Std.Mutex Nat) : Task.EAsync IO.Error Nat := eIO (m.atomically do get)

private def readBool (m : Std.Mutex Bool) : Task.EAsync IO.Error Bool := eIO (m.atomically do get)

private def readOutcomeNat (m : Std.Mutex (Option (Except IO.Error Nat))) :
    Task.EAsync IO.Error (Option (Except IO.Error Nat)) := eIO (m.atomically do get)

private def optExceptNatText : Option (Except IO.Error Nat) → String
  | some r => exceptNatText r
  | none => "absent"

private def incrementNat (m : Std.Mutex Nat) : IO Unit := do
  m.atomically do
    let n ← get
    set (n + 1)

private def incrementNatBase (m : Std.Mutex Nat) : BaseIO Unit := do
  m.atomically do
    let n ← get
    set (n + 1)

private def recordTid (m : Std.Mutex Nat) : IO Unit := do
  m.atomically do set (← IO.getTID).toNat

private def submitTokenJob {α : Type} (p : BlockingPool) (hooks : Hooks) (tok : BlockingToken)
    (act : BlockingToken → IO α) (gate : Task.Join (Except BlockingError α))
    (ctx : Task.Ctx) (onDeliver : IO Unit := pure ()) : Task.EAsync IO.Error Unit :=
  eIO ((spawnBlockingEWithToken p hooks tok act).step
    (fun r ctx' => do
      onDeliver
      let _ ← Task.Join.resolveFirst? gate ctx'.resumeShared r
      pure ()) ctx)

private def submitIOJob {α : Type} (p : BlockingPool) (hooks : Hooks) (act : IO α)
    (gate : Task.Join (Except IO.Error α)) (ctx : Task.Ctx) : Task.EAsync IO.Error Unit :=
  eIO ((spawnBlockingE p hooks act).step
    (fun r ctx' => do
      let _ ← Task.Join.resolveFirst? gate ctx'.resumeShared r
      pure ()) ctx)

private def submitPlainJob {α : Type} (p : BlockingPool) (hooks : Hooks) (act : IO α)
    (gate : Task.Join α) (ctx : Task.Ctx) : Task.EAsync IO.Error Unit :=
  eIO ((spawnBlocking p hooks act).step
    (fun v ctx' => do
      let _ ← Task.Join.resolveFirst? gate ctx'.resumeShared v
      pure ()) ctx)

private def submitPanickingTokenJob {α : Type} (p : BlockingPool) (hooks : Hooks)
    (tok : BlockingToken) (act : BlockingToken → IO α) (gate : Task.Join α)
    (ctx : Task.Ctx) : Task.EAsync IO.Error Unit :=
  eIO ((spawnBlockingWithToken p hooks tok act).step
    (fun v ctx' => do
      let _ ← Task.Join.resolveFirst? gate ctx'.resumeShared v
      pure ()) ctx)

-- -------------------------------------------------------------------------------------------------
-- BC1
-- -------------------------------------------------------------------------------------------------

private def bc1Keys : List String := [
  "interruptResult", "requestThread", "watchThread", "wakeCount", "actStarted", "actCompleted",
  "checkpointObserved", "jobOutcome", "deliveryCount", "isInterruptedAfterSettle", "secondRequest"]

private def bc1Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let callerTid ← eIO currentTid
  let hooks ← eIO Runtime.Hooks.new
  let p ← eIO (Runtime.BlockingPool.new 1)
  let tok ← eIO BlockingToken.new
  let release ← eIO Latch.new
  let wakeCount ← eIO (Std.Mutex.new (0 : Nat))
  let wakeTid ← eIO (Std.Mutex.new (0 : Nat))
  let actStarted ← eIO (Std.Mutex.new (0 : Nat))
  let actCompleted ← eIO (Std.Mutex.new (0 : Nat))
  let checkpoint ← eIO (Std.Mutex.new false)
  let deliveryCount ← eIO (Std.Mutex.new (0 : Nat))
  let startGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let outcomeGate ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let _ ← eIO (BlockingToken.watchInterrupt tok (do
    incrementNat wakeCount
    recordTid wakeTid
    release.signal))
  let act : BlockingToken → IO Nat := fun t => do
    let _ ← Task.Join.resolveFirst? startGate ctx.resumeShared ()
    incrementNat actStarted
    release.wait
    let interrupted ← BlockingToken.isInterrupted t
    checkpoint.atomically do set interrupted
    incrementNat actCompleted
    pure 7
  let _ ← submitTokenJob p hooks tok act outcomeGate ctx (incrementNat deliveryCount)
  let _ ← eAsync (joinAwait startGate)
  let requestTid ← eIO currentTid
  let interruptRes ← eIO (BlockingToken.requestInterrupt tok)
  let outcome ← eAsync (joinAwait outcomeGate)
  let actStartedV ← readNat actStarted
  let actCompletedV ← readNat actCompleted
  let checkpointV ← readBool checkpoint
  let wakeCountV ← readNat wakeCount
  let wakeTidV ← readNat wakeTid
  let deliveryCountV ← readNat deliveryCount
  let afterSettle ← eBase (BlockingToken.isInterrupted tok)
  let second ← eIO (BlockingToken.requestInterrupt tok)
  let _ ← eIO (Runtime.BlockingPool.shutdownAndWait p)
  eIO (r.put "interruptResult" (interruptText interruptRes))
  eIO (r.put "requestThread" (if requestTid == callerTid then "caller" else "other"))
  eIO (r.put "watchThread" (if wakeTidV == callerTid then "caller" else "other"))
  eIO (r.put "wakeCount" (natText wakeCountV))
  eIO (r.put "actStarted" (natText actStartedV))
  eIO (r.put "actCompleted" (natText actCompletedV))
  eIO (r.put "checkpointObserved" (boolText checkpointV))
  eIO (r.put "jobOutcome" (blockingNatText outcome))
  eIO (r.put "deliveryCount" (natText deliveryCountV))
  eIO (r.put "isInterruptedAfterSettle" (boolText afterSettle))
  eIO (r.put "secondRequest" (interruptText second))

-- -------------------------------------------------------------------------------------------------
-- BC2
-- -------------------------------------------------------------------------------------------------

private def bc2Keys : List String := [
  "interruptOkOutcome", "interruptErrOutcome", "secondRequestBeforeSettle",
  "completionWinsOutcome", "completionWinsRequest", "completionWinsInterrupted",
  "errorWinsOutcome", "errorWinsRequest"]

private def bc2Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let hooks ← eIO Runtime.Hooks.new
  -- (a) interrupt requested while both gated
  let pOk ← eIO (Runtime.BlockingPool.new 1)
  let pErr ← eIO (Runtime.BlockingPool.new 1)
  let tOk ← eIO BlockingToken.new
  let tErr ← eIO BlockingToken.new
  let startOk ← eIO (Task.Join.new : IO (Task.Join Unit))
  let startErr ← eIO (Task.Join.new : IO (Task.Join Unit))
  let relOk ← eIO Latch.new
  let relErr ← eIO Latch.new
  let gateOk ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let gateErr ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let actOk : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? startOk ctx.resumeShared ()
    relOk.wait
    pure 7
  let actErr : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? startErr ctx.resumeShared ()
    relErr.wait
    throw (IO.userError "blocking-cancel-action-error")
  let _ ← submitTokenJob pOk hooks tOk actOk gateOk ctx
  let _ ← submitTokenJob pErr hooks tErr actErr gateErr ctx
  let _ ← eAsync (joinAwait startOk)
  let _ ← eAsync (joinAwait startErr)
  let _ ← eIO (BlockingToken.requestInterrupt tOk)
  let _ ← eIO (BlockingToken.requestInterrupt tErr)
  let second ← eIO (BlockingToken.requestInterrupt tOk)
  eIO relOk.signal
  eIO relErr.signal
  let okOutcome ← eAsync (joinAwait gateOk)
  let errOutcome ← eAsync (joinAwait gateErr)
  eIO (Runtime.BlockingPool.shutdownAndWait pOk)
  eIO (Runtime.BlockingPool.shutdownAndWait pErr)
  -- (b) completion before interrupt
  let pB ← eIO (Runtime.BlockingPool.new 1)
  let tB ← eIO BlockingToken.new
  let startB ← eIO (Task.Join.new : IO (Task.Join Unit))
  let relB ← eIO Latch.new
  let gateB ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let actB : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? startB ctx.resumeShared ()
    relB.wait
    pure 9
  let _ ← submitTokenJob pB hooks tB actB gateB ctx
  let _ ← eAsync (joinAwait startB)
  eIO relB.signal
  let bOutcome ← eAsync (joinAwait gateB)
  let bRequest ← eIO (BlockingToken.requestInterrupt tB)
  let bInterrupted ← eBase (BlockingToken.isInterrupted tB)
  eIO (Runtime.BlockingPool.shutdownAndWait pB)
  -- (c) action error before interrupt
  let pC ← eIO (Runtime.BlockingPool.new 1)
  let tC ← eIO BlockingToken.new
  let startC ← eIO (Task.Join.new : IO (Task.Join Unit))
  let relC ← eIO Latch.new
  let gateC ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let actC : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? startC ctx.resumeShared ()
    relC.wait
    throw (IO.userError "blocking-cancel-action-error")
  let _ ← submitTokenJob pC hooks tC actC gateC ctx
  let _ ← eAsync (joinAwait startC)
  eIO relC.signal
  let cOutcome ← eAsync (joinAwait gateC)
  let cRequest ← eIO (BlockingToken.requestInterrupt tC)
  eIO (Runtime.BlockingPool.shutdownAndWait pC)
  eIO (r.put "interruptOkOutcome" (blockingNatText okOutcome))
  eIO (r.put "interruptErrOutcome" (blockingNatText errOutcome))
  eIO (r.put "secondRequestBeforeSettle" (interruptText second))
  eIO (r.put "completionWinsOutcome" (blockingNatText bOutcome))
  eIO (r.put "completionWinsRequest" (interruptText bRequest))
  eIO (r.put "completionWinsInterrupted" (boolText bInterrupted))
  eIO (r.put "errorWinsOutcome" (blockingNatText cOutcome))
  eIO (r.put "errorWinsRequest" (interruptText cRequest))

-- -------------------------------------------------------------------------------------------------
-- BC3
-- -------------------------------------------------------------------------------------------------

private def bc3Keys : List String := [
  "firstOutcome", "queuedRequest", "queuedActRuns", "queuedOutcome", "queuedDeliveryCount",
  "controlOutcome"]

private def bc3Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let hooks ← eIO Runtime.Hooks.new
  let p ← eIO (Runtime.BlockingPool.new 1)
  let t1 ← eIO BlockingToken.new
  let start1 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let rel1 ← eIO Latch.new
  let gate1 ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let act1 : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? start1 ctx.resumeShared ()
    rel1.wait
    pure 1
  let _ ← submitTokenJob p hooks t1 act1 gate1 ctx
  let _ ← eAsync (joinAwait start1)
  let t2 ← eIO BlockingToken.new
  let queuedActRuns ← eIO (Std.Mutex.new (0 : Nat))
  let queuedDeliveryCount ← eIO (Std.Mutex.new (0 : Nat))
  let gate2 ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let act2 : BlockingToken → IO Nat := fun _ => do
    incrementNat queuedActRuns
    pure 9
  let _ ← submitTokenJob p hooks t2 act2 gate2 ctx (incrementNat queuedDeliveryCount)
  let queuedRequest ← eIO (BlockingToken.requestInterrupt t2)
  eIO rel1.signal
  let firstOutcome ← eAsync (joinAwait gate1)
  let queuedOutcome ← eAsync (joinAwait gate2)
  let tC ← eIO BlockingToken.new
  let gateC ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let _ ← submitTokenJob p hooks tC (fun _ => pure 2) gateC ctx
  let controlOutcome ← eAsync (joinAwait gateC)
  eIO (Runtime.BlockingPool.shutdownAndWait p)
  let queuedActRunsV ← readNat queuedActRuns
  let queuedDeliveryCountV ← readNat queuedDeliveryCount
  eIO (r.put "firstOutcome" (blockingNatText firstOutcome))
  eIO (r.put "queuedRequest" (interruptText queuedRequest))
  eIO (r.put "queuedActRuns" (natText queuedActRunsV))
  eIO (r.put "queuedOutcome" (blockingNatText queuedOutcome))
  eIO (r.put "queuedDeliveryCount" (natText queuedDeliveryCountV))
  eIO (r.put "controlOutcome" (blockingNatText controlOutcome))

-- -------------------------------------------------------------------------------------------------
-- BC4
-- -------------------------------------------------------------------------------------------------

private def bc4Keys : List String := [
  "watchBeforeId", "watchRunsOnce", "watchThreadIsCaller", "watchSeesInterrupted",
  "repeatRequest", "watchRunsAfterRepeat", "watchAfterInterruptResult", "watchAfterInterruptRuns",
  "unwatchedRuns", "unwatchIdempotentDelta", "watchSettledResult", "watchSettledRuns",
  "watchSettledInterruptedResult", "watchSettledInterruptedRuns"]

private def bc4Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let callerTid ← eIO currentTid
  let hooks ← eIO Runtime.Hooks.new
  let t ← eIO BlockingToken.new
  let aRuns ← eIO (Std.Mutex.new (0 : Nat))
  let bRuns ← eIO (Std.Mutex.new (0 : Nat))
  let bTid ← eIO (Std.Mutex.new (0 : Nat))
  let bSaw ← eIO (Std.Mutex.new false)
  let inlineRuns ← eIO (Std.Mutex.new (0 : Nat))
  let idA? ← eIO (BlockingToken.watchInterrupt t (incrementNat aRuns))
  let idB? ← eIO (BlockingToken.watchInterrupt t (do
    incrementNat bRuns
    recordTid bTid
    let b ← BlockingToken.isInterrupted t
    bSaw.atomically do set b))
  match idA? with
  | some id => eIO (BlockingToken.unwatchInterrupt t id)
  | none => pure ()
  let _ ← eIO (BlockingToken.requestInterrupt t)
  let repeatRes ← eIO (BlockingToken.requestInterrupt t)
  let bRunsAfterRepeat ← readNat bRuns
  let idAfter? ← eIO (BlockingToken.watchInterrupt t (incrementNat inlineRuns))
  let bBefore ← readNat bRuns
  match idB? with
  | some id => eIO (BlockingToken.unwatchInterrupt t id)
  | none => pure ()
  match idA? with
  | some id => eIO (BlockingToken.unwatchInterrupt t id)
  | none => pure ()
  let bAfter ← readNat bRuns
  let aRunsV ← readNat aRuns
  let bTidV ← readNat bTid
  let bSawV ← readBool bSaw
  let inlineRunsV ← readNat inlineRuns
  let watchBeforeText :=
    match idA?, idB? with
    | some _, some _ => "some"
    | _, _ => "none"
  let unwatchDelta := if bAfter >= bBefore then bAfter - bBefore else 0
  -- T2: settled without interrupt
  let pJobs ← eIO (Runtime.BlockingPool.new 1)
  let t2 ← eIO BlockingToken.new
  let gate2 ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let _ ← submitTokenJob pJobs hooks t2 (fun _ => pure 1) gate2 ctx
  let _ ← eAsync (joinAwait gate2)
  let settledRuns ← eIO (Std.Mutex.new (0 : Nat))
  let watchSettled? ← eIO (BlockingToken.watchInterrupt t2 (incrementNat settledRuns))
  -- T3: settled with interrupt
  let t3 ← eIO BlockingToken.new
  let start3 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let rel3 ← eIO Latch.new
  let gate3 ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let act3 : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? start3 ctx.resumeShared ()
    rel3.wait
    pure 3
  let _ ← submitTokenJob pJobs hooks t3 act3 gate3 ctx
  let _ ← eAsync (joinAwait start3)
  let req3 ← eIO (BlockingToken.requestInterrupt t3)
  eIO rel3.signal
  let o3 ← eAsync (joinAwait gate3)
  let settledIntrRuns ← eIO (Std.Mutex.new (0 : Nat))
  let watchSettledIntr? ← eIO (BlockingToken.watchInterrupt t3 (incrementNat settledIntrRuns))
  let _ ← eIO (Runtime.BlockingPool.shutdownAndWait pJobs)
  let settledRunsV ← readNat settledRuns
  let settledIntrRunsV ← readNat settledIntrRuns
  -- suppress unused warnings for outcomes used only to synchronize settlement
  let _ := (req3, o3)
  eIO (r.put "watchBeforeId" watchBeforeText)
  eIO (r.put "watchRunsOnce" (natText bRunsAfterRepeat))
  eIO (r.put "watchThreadIsCaller" (boolText (bTidV == callerTid)))
  eIO (r.put "watchSeesInterrupted" (boolText bSawV))
  eIO (r.put "repeatRequest" (interruptText repeatRes))
  eIO (r.put "watchRunsAfterRepeat" (natText bRunsAfterRepeat))
  eIO (r.put "watchAfterInterruptResult" (optNatText idAfter?))
  eIO (r.put "watchAfterInterruptRuns" (natText inlineRunsV))
  eIO (r.put "unwatchedRuns" (natText aRunsV))
  eIO (r.put "unwatchIdempotentDelta" (natText unwatchDelta))
  eIO (r.put "watchSettledResult" (optNatText watchSettled?))
  eIO (r.put "watchSettledRuns" (natText settledRunsV))
  eIO (r.put "watchSettledInterruptedResult" (optNatText watchSettledIntr?))
  eIO (r.put "watchSettledInterruptedRuns" (natText settledIntrRunsV))

-- -------------------------------------------------------------------------------------------------
-- BC5
-- -------------------------------------------------------------------------------------------------

private def bc5Keys : List String := [
  "eSuccessOutcome", "eThrowOutcome", "eInterruptedOutcome", "hooksPeak", "hooksAfter",
  "successDeliveryCount", "actionOffCarrier", "continuationOnCarrier", "continuationWorker",
  "refusalMessage", "refusalActionRuns", "refusalPendingAfter", "panickingSuccess"]

private def bc5Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let callerTid ← eIO currentTid
  let hooks ← eIO Runtime.Hooks.new
  let p1 ← eIO (Runtime.BlockingPool.new 1)
  -- success gated
  let tS ← eIO BlockingToken.new
  let startS ← eIO (Task.Join.new : IO (Task.Join Unit))
  let relS ← eIO Latch.new
  let gateS ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let actTid ← eIO (Std.Mutex.new (0 : Nat))
  let contTid ← eIO (Std.Mutex.new (0 : Nat))
  let successDeliveryCount ← eIO (Std.Mutex.new (0 : Nat))
  let actSuccess : BlockingToken → IO Nat := fun _ => do
    recordTid actTid
    let _ ← Task.Join.resolveFirst? startS ctx.resumeShared ()
    relS.wait
    pure 11
  let _ ← submitTokenJob p1 hooks tS actSuccess gateS ctx (do
    incrementNat successDeliveryCount
    recordTid contTid)
  let _ ← eAsync (joinAwait startS)
  let hooksPeak ← eIO (Runtime.pending hooks)
  eIO relS.signal
  let sOutcome ← eAsync (joinAwait gateS)
  -- throw
  let tT ← eIO BlockingToken.new
  let gateT ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let _ ← submitTokenJob p1 hooks tT
    (fun _ => do throw (IO.userError "blocking-cancel-action-error")) gateT ctx
  let tOutcome ← eAsync (joinAwait gateT)
  -- interrupted gated
  let tI ← eIO BlockingToken.new
  let startI ← eIO (Task.Join.new : IO (Task.Join Unit))
  let relI ← eIO Latch.new
  let gateI ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let actI : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? startI ctx.resumeShared ()
    relI.wait
    pure 99
  let _ ← submitTokenJob p1 hooks tI actI gateI ctx
  let _ ← eAsync (joinAwait startI)
  let _ ← eIO (BlockingToken.requestInterrupt tI)
  eIO relI.signal
  let iOutcome ← eAsync (joinAwait gateI)
  eIO (Runtime.BlockingPool.shutdownAndWait p1)
  -- panicking helper success
  let pP ← eIO (Runtime.BlockingPool.new 1)
  let tP ← eIO BlockingToken.new
  let gateP ← eIO (Task.Join.new : IO (Task.Join Nat))
  let _ ← submitPanickingTokenJob pP hooks tP (fun _ => pure 12) gateP ctx
  let vP ← eAsync (joinAwait gateP)
  eIO (Runtime.BlockingPool.shutdownAndWait pP)
  -- refusal on shut-down pool
  let pRef ← eIO (Runtime.BlockingPool.new 1)
  eIO (Runtime.BlockingPool.shutdown pRef)
  let tRef ← eIO BlockingToken.new
  let refusalActionRuns ← eIO (Std.Mutex.new (0 : Nat))
  let gateRef ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let actRef : BlockingToken → IO Nat := fun _ => do
    incrementNat refusalActionRuns
    pure 1
  let refusalMessage ← eIO (catchAccepted
    ((spawnBlockingEWithToken pRef hooks tRef actRef).step
      (fun res ctx' => do
        let _ ← Task.Join.resolveFirst? gateRef ctx'.resumeShared res
        pure ()) ctx))
  eIO (Runtime.BlockingPool.shutdownAndWait pRef)
  let refusalPendingAfter ← eIO (Runtime.pending hooks)
  let hooksAfter ← eIO (Runtime.pending hooks)
  let successDeliveryV ← readNat successDeliveryCount
  let actTidV ← readNat actTid
  let contTidV ← readNat contTid
  let refusalActionRunsV ← readNat refusalActionRuns
  eIO (r.put "eSuccessOutcome" (blockingNatText sOutcome))
  eIO (r.put "eThrowOutcome" (blockingNatText tOutcome))
  eIO (r.put "eInterruptedOutcome" (blockingNatText iOutcome))
  eIO (r.put "hooksPeak" (natText hooksPeak))
  eIO (r.put "hooksAfter" (natText hooksAfter))
  eIO (r.put "successDeliveryCount" (natText successDeliveryV))
  eIO (r.put "actionOffCarrier" (boolText (actTidV != callerTid)))
  eIO (r.put "continuationOnCarrier" (boolText (contTidV == callerTid)))
  eIO (r.put "contTid" (natText contTidV))
  eIO (r.put "refusalMessage" refusalMessage)
  eIO (r.put "refusalActionRuns" (natText refusalActionRunsV))
  eIO (r.put "refusalPendingAfter" (natText refusalPendingAfter))
  eIO (r.put "panickingSuccess" (natText vP))

-- -------------------------------------------------------------------------------------------------
-- BC6
-- -------------------------------------------------------------------------------------------------

private def bc6Keys : List String := [
  "preCancelWatch", "requestBeforeRelease", "isInterruptedAfterCancel",
  "handleSettledBeforeRelease", "actionReleased", "actionCompleted", "requestAfterRelease",
  "shutdownReturned", "continuationSkipped", "normalCompletionInterrupted",
  "normalCompletionRequest"]

private def bc6Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let hooks ← eIO Runtime.Hooks.new
  let p ← eIO (Runtime.BlockingPool.new 1)
  let tok ← eIO BlockingToken.new
  let watchCount ← eIO (Std.Mutex.new (0 : Nat))
  let _ ← eIO (BlockingToken.watchInterrupt tok (incrementNat watchCount))
  let continuationCounter ← eIO (Std.Mutex.new (0 : Nat))
  let actionCompleted ← eIO (Std.Mutex.new (0 : Nat))
  let actionReleased ← eIO (Std.Mutex.new false)
  let startGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let rel ← eIO Latch.new
  let actionDone ← eIO (Task.Join.new : IO (Task.Join Unit))
  let act : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? startGate ctx.resumeShared ()
    rel.wait
    incrementNat actionCompleted
    let _ ← Task.Join.resolveFirst? actionDone ctx.resumeShared ()
    pure 8
  let jobAsync : Task.Async (Except BlockingError Nat) := do
    let res ← (spawnBlockingEWithToken p hooks tok act : Task.Async (Except BlockingError Nat))
    let _ ← (Task.Async.ofIO (incrementNat continuationCounter) : Task.Async Unit)
    pure res
  let handle ← eAsync (Task.Async.spawn jobAsync)
  let _ ← eAsync (joinAwait startGate)
  let cancelValue : Except BlockingError Nat := .error .interrupted
  eIO (Runtime.Leaf.cancel hooks handle ctx.resumeShared cancelValue)
  let preCancelWatch ← readNat watchCount
  let isInterruptedAfterCancel ← eBase (BlockingToken.isInterrupted tok)
  let cellValue? ← eIO (Task.Join.value? handle.cell)
  let handleSettled := cellValue?.isSome
  let requestBefore ← eIO (BlockingToken.requestInterrupt tok)
  eIO rel.signal
  eIO (actionReleased.atomically do set true)
  let _ ← eAsync (joinAwait actionDone)
  let actionCompletedV ← readNat actionCompleted
  let actionReleasedV ← readBool actionReleased
  let shutdownReturned ← eIO (do
    Runtime.BlockingPool.shutdownAndWait p
    pure true)
  let requestAfter ← eIO (BlockingToken.requestInterrupt tok)
  let contCount ← readNat continuationCounter
  -- normal completion control
  let pN ← eIO (Runtime.BlockingPool.new 1)
  let tokN ← eIO BlockingToken.new
  let gateN ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let _ ← submitTokenJob pN hooks tokN (fun _ => pure 3) gateN ctx
  let _ ← eAsync (joinAwait gateN)
  let normalInterrupted ← eBase (BlockingToken.isInterrupted tokN)
  let normalRequest ← eIO (BlockingToken.requestInterrupt tokN)
  eIO (Runtime.BlockingPool.shutdownAndWait pN)
  eIO (r.put "preCancelWatch" (natText preCancelWatch))
  eIO (r.put "requestBeforeRelease" (interruptText requestBefore))
  eIO (r.put "isInterruptedAfterCancel" (boolText isInterruptedAfterCancel))
  eIO (r.put "handleSettledBeforeRelease" (boolText handleSettled))
  eIO (r.put "actionReleased" (boolText actionReleasedV))
  eIO (r.put "actionCompleted" (natText actionCompletedV))
  eIO (r.put "requestAfterRelease" (interruptText requestAfter))
  eIO (r.put "shutdownReturned" (boolText shutdownReturned))
  eIO (r.put "continuationSkipped" (boolText (contCount == 0)))
  eIO (r.put "normalCompletionInterrupted" (boolText normalInterrupted))
  eIO (r.put "normalCompletionRequest" (interruptText normalRequest))

-- -------------------------------------------------------------------------------------------------
-- BC7
-- -------------------------------------------------------------------------------------------------

private def bc7Keys : List String := [
  "hooksPendingBefore", "spawnBlockingEOutcome", "spawnBlockingOutcome", "hooksExistingPeak",
  "submitOutcome", "submitThrowOutcome", "submitRefusalMessage", "fifoOrder",
  "drainOnStopRan", "directOutcome", "directContinuationCount",
  "directCancelSkipContinuationCount", "directHooksPending", "tokenCoexistOutcome",
  "hooksPendingAfter"]

private def bc7Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let hooks ← eIO Runtime.Hooks.new
  let hooksPendingBefore ← eIO (Runtime.pending hooks)
  -- spawnBlockingE ok 41 with pending peak
  let pE ← eIO (Runtime.BlockingPool.new 1)
  let startE ← eIO (Task.Join.new : IO (Task.Join Unit))
  let relE ← eIO Latch.new
  let gateE ← eIO (Task.Join.new : IO (Task.Join (Except IO.Error Nat)))
  let actE : IO Nat := do
    let _ ← Task.Join.resolveFirst? startE ctx.resumeShared ()
    relE.wait
    pure 41
  let _ ← submitIOJob pE hooks actE gateE ctx
  let _ ← eAsync (joinAwait startE)
  let hooksExistingPeak ← eIO (Runtime.pending hooks)
  eIO relE.signal
  let eOutcome ← eAsync (joinAwait gateE)
  eIO (Runtime.BlockingPool.shutdownAndWait pE)
  -- spawnBlocking ok 42
  let pB ← eIO (Runtime.BlockingPool.new 1)
  let gateB ← eIO (Task.Join.new : IO (Task.Join Nat))
  let actB : IO Nat := pure 42
  let _ ← submitPlainJob pB hooks actB gateB ctx
  let bOutcome ← eAsync (joinAwait gateB)
  eIO (Runtime.BlockingPool.shutdownAndWait pB)
  -- submitContinuation ok/throw/refusal
  let pSub ← eIO (Runtime.BlockingPool.new 1)
  let subGate ← eIO Latch.new
  let subOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let subAct : IO Nat := pure 7
  let subDeliver : Except IO.Error Nat → BaseIO Unit := fun res => do
    subOutcome.atomically do set (some res)
    subGate.signalBase
  eIO (Runtime.BlockingPool.submitContinuation pSub subAct subDeliver)
  eIO subGate.wait
  let throwGate ← eIO Latch.new
  let throwOutcome ← eIO (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let throwAct : IO Nat := do throw (IO.userError "blocking-direct-action-error")
  let throwDeliver : Except IO.Error Nat → BaseIO Unit := fun res => do
    throwOutcome.atomically do set (some res)
    throwGate.signalBase
  eIO (Runtime.BlockingPool.submitContinuation pSub throwAct throwDeliver)
  eIO throwGate.wait
  eIO (Runtime.BlockingPool.shutdown pSub)
  let refuseAct : IO Nat := pure 1
  let refuseDeliver : Except IO.Error Nat → BaseIO Unit := fun _ => pure ()
  let submitRefusalMessage ← eIO (catchAccepted
    (Runtime.BlockingPool.submitContinuation pSub refuseAct refuseDeliver))
  eIO (Runtime.BlockingPool.shutdownAndWait pSub)
  let subOutV ← readOutcomeNat subOutcome
  let throwOutV ← readOutcomeNat throwOutcome
  -- FIFO order abc, drain on stop
  let pFifo ← eIO (Runtime.BlockingPool.new 1)
  let order ← eIO (Std.Mutex.new "")
  let fifoCount ← eIO (Std.Mutex.new (0 : Nat))
  let abcGate ← eIO Latch.new
  let append (ch : String) : IO Unit := do
    order.atomically do modify (fun s => s ++ ch)
    let n ← fifoCount.atomically do
      let n ← get
      set (n + 1)
      pure (n + 1)
    if n == 3 then abcGate.signal
  let jobA : IO Unit := append "a"
  let jobB : IO Unit := append "b"
  let jobC : IO Unit := append "c"
  eIO (Runtime.BlockingPool.submit pFifo jobA)
  eIO (Runtime.BlockingPool.submit pFifo jobB)
  eIO (Runtime.BlockingPool.submit pFifo jobC)
  eIO abcGate.wait
  let dRelease ← eIO Latch.new
  let dDone ← eIO Latch.new
  let dRan ← eIO (Std.Mutex.new false)
  let jobD : IO Unit := do
    dRelease.wait
    dRan.atomically do set true
    dDone.signal
  eIO (Runtime.BlockingPool.submit pFifo jobD)
  eIO (Runtime.BlockingPool.shutdown pFifo)
  eIO dRelease.signal
  eIO dDone.wait
  eIO (Runtime.BlockingPool.shutdownAndWait pFifo)
  let fifoOrder ← eIO (order.atomically do get)
  let dRanV ← readBool dRan
  -- spawnBlockingDirect ok 31
  let pDirect ← eIO (Runtime.BlockingPool.new 1)
  let directGate ← eIO (Task.Join.new : IO (Task.Join (Except IO.Error Nat)))
  let directCount ← eIO (Std.Mutex.new (0 : Nat))
  let directK : Except IO.Error Nat → Task.Ctx → IO Unit := fun res ctx' => do
    incrementNat directCount
    let _ ← Task.Join.resolveFirst? directGate ctx'.resumeShared res
    pure ()
  eIO (Runtime.spawnBlockingDirect pDirect ctx (pure 31) directK)
  let directOutcome ← eAsync (joinAwait directGate)
  -- direct cancellation skip control
  let pCancel ← eIO (Runtime.BlockingPool.new 1)
  let callerCancel ← eIO Task.Cancel.new
  let callerCtx : Task.Ctx := { ctx with cancel := callerCancel }
  let cancelRelease ← eIO Latch.new
  let cancelContCount ← eIO (Std.Mutex.new (0 : Nat))
  let cancelAct : IO Nat := do
    cancelRelease.wait
    pure 33
  let cancelK : Except IO.Error Nat → Task.Ctx → IO Unit := fun _ _ => do
    incrementNat cancelContCount
  eIO (Runtime.spawnBlockingDirect pCancel callerCtx cancelAct cancelK)
  eIO (Task.Cancel.cancel callerCancel)
  eIO cancelRelease.signal
  eIO (Runtime.BlockingPool.shutdownAndWait pCancel)
  flushShared ctx
  let directCountV ← readNat directCount
  let cancelContCountV ← readNat cancelContCount
  let directHooksPending ← eIO (Runtime.pending hooks)
  -- token job on same pool
  let tCo ← eIO BlockingToken.new
  let coGate ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let _ ← submitTokenJob pDirect hooks tCo (fun _ => pure 5) coGate ctx
  let coOutcome ← eAsync (joinAwait coGate)
  eIO (Runtime.BlockingPool.shutdownAndWait pDirect)
  let hooksPendingAfter ← eIO (Runtime.pending hooks)
  eIO (r.put "hooksPendingBefore" (natText hooksPendingBefore))
  eIO (r.put "spawnBlockingEOutcome" (exceptNatText eOutcome))
  eIO (r.put "spawnBlockingOutcome" (s!"ok:{bOutcome}"))
  eIO (r.put "hooksExistingPeak" (natText hooksExistingPeak))
  eIO (r.put "submitOutcome" (optExceptNatText subOutV))
  eIO (r.put "submitThrowOutcome" (optExceptNatText throwOutV))
  eIO (r.put "submitRefusalMessage" submitRefusalMessage)
  eIO (r.put "fifoOrder" fifoOrder)
  eIO (r.put "drainOnStopRan" (boolText dRanV))
  eIO (r.put "directOutcome" (exceptNatText directOutcome))
  eIO (r.put "directContinuationCount" (natText directCountV))
  eIO (r.put "directCancelSkipContinuationCount" (natText cancelContCountV))
  eIO (r.put "directHooksPending" (natText directHooksPending))
  eIO (r.put "tokenCoexistOutcome" (blockingNatText coOutcome))
  eIO (r.put "hooksPendingAfter" (natText hooksPendingAfter))

-- -------------------------------------------------------------------------------------------------
-- BC8
-- -------------------------------------------------------------------------------------------------

private def bc8Keys : List String := [
  "shutdownDoesNotInterrupt", "shutdownThenRequest", "queuedDuringShutdownActRuns",
  "queuedDuringShutdownOutcome", "runningOutcomeAfterRelease", "shutdownReturned",
  "tokenAfterSettleRequest", "tokenAfterSettleIsInterrupted", "watchAfterSettle",
  "watchAfterSettleRuns"]

private def bc8Actor (r : Rec) (_e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let ctx ← eAsync captureCtx
  let hooks ← eIO Runtime.Hooks.new
  let p ← eIO (Runtime.BlockingPool.new 1)
  let t1 ← eIO BlockingToken.new
  let t2 ← eIO BlockingToken.new
  let start1 ← eIO (Task.Join.new : IO (Task.Join Unit))
  let rel1 ← eIO Latch.new
  let runGate ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let queuedActRuns ← eIO (Std.Mutex.new (0 : Nat))
  let queuedGate ← eIO (Task.Join.new : IO (Task.Join (Except BlockingError Nat)))
  let act1 : BlockingToken → IO Nat := fun _ => do
    let _ ← Task.Join.resolveFirst? start1 ctx.resumeShared ()
    rel1.wait
    pure 1
  let _ ← submitTokenJob p hooks t1 act1 runGate ctx
  let _ ← eAsync (joinAwait start1)
  let act2 : BlockingToken → IO Nat := fun _ => do
    incrementNat queuedActRuns
    pure 2
  let _ ← submitTokenJob p hooks t2 act2 queuedGate ctx
  let _ ← eIO (BlockingToken.requestInterrupt t2)
  eIO (Runtime.BlockingPool.shutdown p)
  let shutdownDoesNotInterrupt ← eBase (BlockingToken.isInterrupted t1)
  let shutdownThenRequest ← eIO (BlockingToken.requestInterrupt t1)
  eIO rel1.signal
  let runningOutcome ← eAsync (joinAwait runGate)
  let queuedOutcome ← eAsync (joinAwait queuedGate)
  eIO (Runtime.BlockingPool.shutdownAndWait p)
  let shutdownReturned := true
  let afterRequest ← eIO (BlockingToken.requestInterrupt t1)
  let afterInterrupted ← eBase (BlockingToken.isInterrupted t1)
  let watchRuns ← eIO (Std.Mutex.new (0 : Nat))
  let watchAfter? ← eIO (BlockingToken.watchInterrupt t1 (incrementNat watchRuns))
  let queuedActRunsV ← readNat queuedActRuns
  let watchRunsV ← readNat watchRuns
  eIO (r.put "shutdownDoesNotInterrupt" (boolText shutdownDoesNotInterrupt))
  eIO (r.put "shutdownThenRequest" (interruptText shutdownThenRequest))
  eIO (r.put "queuedDuringShutdownActRuns" (natText queuedActRunsV))
  eIO (r.put "queuedDuringShutdownOutcome" (blockingNatText queuedOutcome))
  eIO (r.put "runningOutcomeAfterRelease" (blockingNatText runningOutcome))
  eIO (r.put "shutdownReturned" (boolText shutdownReturned))
  eIO (r.put "tokenAfterSettleRequest" (interruptText afterRequest))
  eIO (r.put "tokenAfterSettleIsInterrupted" (boolText afterInterrupted))
  eIO (r.put "watchAfterSettle" (optNatText watchAfter?))
  eIO (r.put "watchAfterSettleRuns" (natText watchRunsV))

private def keysFor (id : String) : Option (List String) :=
  match id with
  | "BC1" => some bc1Keys
  | "BC2" => some bc2Keys
  | "BC3" => some bc3Keys
  | "BC4" => some bc4Keys
  | "BC5" => some bc5Keys
  | "BC6" => some bc6Keys
  | "BC7" => some bc7Keys
  | "BC8" => some bc8Keys
  | _ => none

private def runScenario (id : String) : IO UInt32 := do
  match keysFor id with
  | none =>
      IO.eprintln s!"usage: blockingCancelContract BC1|BC2|BC3|BC4|BC5|BC6|BC7|BC8"
      return 2
  | some keys =>
      try
        let r ← Rec.new keys
        let body : Runtime.Executor 256 → Task.EAsync IO.Error Unit :=
          match id with
          | "BC1" => bc1Actor r
          | "BC2" => bc2Actor r
          | "BC3" => bc3Actor r
          | "BC4" => bc4Actor r
          | "BC5" => bc5Actor r
          | "BC6" => bc6Actor r
          | "BC7" => bc7Actor r
          | "BC8" => bc8Actor r
          | _ => fun _ => pure ()
        runPhase body (fun e => do
          if id == "BC5" then
            mapWorkerField r e "contTid" "continuationWorker"
          else pure ())
        say (← r.line s!"record:blockingcancel|case={id}" keys)
        return 0
      catch err =>
        IO.eprintln s!"blocking-cancel-contract: SETUP ERROR: {errorText err}"
        return 2

end BlockingCancelContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] => BlockingCancelContract.runScenario id
  | _ =>
      IO.eprintln s!"usage: blockingCancelContract BC1|BC2|BC3|BC4|BC5|BC6|BC7|BC8"
      return 2
