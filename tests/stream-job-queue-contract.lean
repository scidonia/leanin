module

import LeanIn

/-!
# Stream-job queue contract driver

Standalone linked driver for `tests/stream-job-queue-contract.md`. It is compiled from stdin by
`tests/stream-job-queue-contract.sh` against the built tree, linked into a temporary directory, and prints one
`record:streamjob|case=SJ<n>|...` record for the selected scenario or one `record:streamjobmeasure|...` record for
`MEASURE`. The command's `BASE` selector uses temporary compile probes and a declaration search in the shell and
does not invoke this driver.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime
open LeanIn.Sched

namespace StreamJobQueueContract

-- =====================================================================================================
-- Shared helpers
-- =====================================================================================================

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

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

private def pushText : Runtime.StreamJob.PushOutcome → String
  | .pushed => "pushed"
  | .full => "full"
  | .closed => "closed"
  | .busy => "busy"

private def readyText : Runtime.StreamJob.OwnerReady → String
  | .work => "work"
  | .sealed => "sealed"
  | .closed => "closed"
  | .busy => "busy"

private def offerText : LaneHandoff.OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def submitText {β : Type} : Runtime.StreamMailbox.SubmitResult β → String
  | .submitted _ => "submitted"
  | .full => "full"
  | .closed => "closed"

private def sendText : Task.Sync.SendResult → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def recvText : Task.Sync.RecvResult String → String
  | .value v => v
  | .empty => "empty"
  | .closed => "closed"

private def batchTag {α : Type} : LaneHandoff.BatchOutcome α → String
  | .batch _ => "batch"
  | .empty => "empty"
  | .closed => "closed"

private def batchItems {α : Type} : LaneHandoff.BatchOutcome α → List α
  | .batch xs => xs
  | _ => []

private def batchLen {α : Type} (out : LaneHandoff.BatchOutcome α) : Nat :=
  (batchItems out).length

private def batchMaxOk {α : Type} (max : Nat) (out : LaneHandoff.BatchOutcome α) : Bool :=
  match out with
  | .batch xs => xs.length <= max
  | _ => true

private def orderText {α : Type} (render : α → String) (out : LaneHandoff.BatchOutcome α) : String :=
  match out with
  | .batch xs =>
      if xs.isEmpty then "empty" else String.intercalate "," (xs.map render)
  | .empty => "empty"
  | .closed => "closed"

private def tagsText (xs : List UInt64) : String :=
  if xs.isEmpty then "empty" else String.intercalate "," (xs.map toString)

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
  | none => throw (IO.userError s!"stream-job-contract: record field {k} is undeclared")

private def badFieldChar (c : Char) : Bool :=
  c == '|' || c == '\n' || c == '\r' || c == ' ' || c == '\t'

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    if v.isEmpty then
      throw (IO.userError s!"stream-job-contract: record field {k} is empty")
    if v.any badFieldChar then
      throw (IO.userError s!"stream-job-contract: record field {k} contains whitespace or a pipe")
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

private def fireItems (xs : List Task.Item) : IO Unit := do
  for it in xs.reverse do Task.Item.fireWith it 0

private structure RouteLog where
  pushes : Std.Mutex Nat
  fallbacks : Std.Mutex Nat

private def RouteLog.new : IO RouteLog := do
  pure { pushes := ← Std.Mutex.new 0, fallbacks := ← Std.Mutex.new 0 }

private def RouteLog.recordPush (l : RouteLog) : BaseIO Unit :=
  l.pushes.atomically do modify (fun n => n + 1)

private def RouteLog.recordFallback (l : RouteLog) : BaseIO Unit :=
  l.fallbacks.atomically do modify (fun n => n + 1)

private def RouteLog.pushCount (l : RouteLog) : IO Nat :=
  l.pushes.atomically do get

private def RouteLog.fallbackCount (l : RouteLog) : IO Nat :=
  l.fallbacks.atomically do get

private def acceptingTarget (log : RouteLog) : LaneHandoff.WakeTarget :=
  LaneHandoff.WakeTarget.owner
    (fun _ => do
      log.recordPush
      pure .accepted)
    (fun _ => log.recordFallback)

private def refusingTarget (log : RouteLog) : LaneHandoff.WakeTarget :=
  LaneHandoff.WakeTarget.owner
    (fun _ => do
      log.recordPush
      pure .refused)
    (fun _ => log.recordFallback)

private def sinkTarget (log : RouteLog) (sink : Sink) : LaneHandoff.WakeTarget :=
  LaneHandoff.WakeTarget.owner
    (fun it => do
      log.recordPush
      Sink.push sink it
      pure .accepted)
    (fun _ => log.recordFallback)

private def routedTarget (log : RouteLog) (reg : Runtime.WakeRegistration) : LaneHandoff.WakeTarget :=
  LaneHandoff.WakeTarget.owner
    (fun it => do
      log.recordPush
      match reg.target.ownerPush with
      | some push => push it
      | none => pure .refused)
    (fun _ => log.recordFallback)

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def joinAwait {α : Type} (cell : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some v => k v ctx
    | none => Task.Join.onReady cell ctx k⟩

private def captureCtx : Task.Async Task.Ctx := ⟨fun k ctx => k ctx ctx⟩

private def runPhase (body : Runtime.Executor 256 → Task.EAsync IO.Error Unit) : IO Unit := do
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
      | none => pure ()

private def runSimple (id : String) (keys : List String) (body : Rec → IO Unit) : IO UInt32 := do
  try
    let r ← Rec.new keys
    body r
    say (← r.line s!"record:streamjob|case={id}" keys)
    return 0
  catch err =>
    IO.eprintln s!"stream-job-contract: SETUP ERROR: {errorText err}"
    return 2

-- =====================================================================================================
-- SJ1 — capacity, FIFO batches, backpressure and settle accounting
-- =====================================================================================================

private def sj1Keys : List String := [
  "capacityAcceptedA", "capacityAcceptedB", "fullRefusedC", "refusedPayloadReadable",
  "takeFirstOrder", "takeFirstCount", "takeFirstMaxRespected", "fullWhileInFlight",
  "parkedBeforeSettle", "settleOneRemaining", "producerOutcome", "producerContinuationCount",
  "takeRestOrder", "takeRestCount", "settleTwoRemaining", "emptyAfterDrain",
  "postCloseTake", "postCloseTryPush", "settleClampRemaining"]

private def runSJ1 (r : Rec) : IO Unit := do
  let q ← StreamJob.new (α := String) 2
  let payloadA := "a"
  let payloadB := "b"
  let payloadC := "c"
  let oA ← StreamJob.tryPush q payloadA
  r.put "capacityAcceptedA" (pushText oA)
  let oB ← StreamJob.tryPush q payloadB
  r.put "capacityAcceptedB" (pushText oB)
  let oC ← StreamJob.tryPush q payloadC
  r.put "fullRefusedC" (pushText oC)
  r.put "refusedPayloadReadable" (boolText (payloadC == "c"))
  let out1 ← StreamJob.takeBatch q 1
  r.put "takeFirstOrder" (orderText id out1)
  r.put "takeFirstCount" (natText (batchLen out1))
  r.put "takeFirstMaxRespected" (boolText (batchMaxOk 1 out1))
  let oC2 ← StreamJob.tryPush q payloadC
  r.put "fullWhileInFlight" (pushText oC2)
  let sink ← Sink.new
  let token ← Task.Cancel.new
  let ctx := Task.Ctx.unbound token (Sink.push sink)
  let contCount ← Std.Mutex.new (0 : Nat)
  let contOutcome ← Std.Mutex.new "none"
  let k : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun o _ => do
    contCount.atomically do modify (fun n => n + 1)
    contOutcome.atomically do set (pushText o)
  (StreamJob.push q payloadC).step k ctx
  let before ← contCount.atomically do get
  r.put "parkedBeforeSettle" (boolText (before == 0))
  let rem1 ← StreamJob.settle q 1
  r.put "settleOneRemaining" (natText rem1.toNat)
  let items1 ← sink.take
  fireItems items1
  let cnt1 ← contCount.atomically do get
  let out1p ← contOutcome.atomically do get
  r.put "producerOutcome" out1p
  r.put "producerContinuationCount" (natText cnt1)
  let rest ← StreamJob.takeBatch q 5
  r.put "takeRestOrder" (orderText id rest)
  r.put "takeRestCount" (natText (batchLen rest))
  let rem2 ← StreamJob.settle q 2
  r.put "settleTwoRemaining" (natText rem2.toNat)
  let empty ← StreamJob.takeBatch q 5
  r.put "emptyAfterDrain" (batchTag empty)
  StreamJob.close q
  let postTake ← StreamJob.takeBatch q 5
  r.put "postCloseTake" (batchTag postTake)
  let postTry ← StreamJob.tryPush q "z"
  r.put "postCloseTryPush" (pushText postTry)
  let remClamp ← StreamJob.settle q 99
  r.put "settleClampRemaining" (natText remClamp.toNat)

-- =====================================================================================================
-- SJ2 — owner-lane handoff, strict route and targeted single waiter
-- =====================================================================================================

private def sj2Keys : List String := [
  "attachMissingRefused", "attachDuplicateRefused", "ownerAttach", "ownerWakeParked",
  "secondWaiterOutcome", "secondWaiterContinuationCount", "producerOutcome",
  "ownerWakePushes", "ownerWakeReady", "ownerContinuationCount",
  "noWaiterPushOutcome", "noWaiterWakeDelta", "drainedOrder", "freshAwaitParked",
  "ownerLanePushOutcome", "freshAwaitReady", "freshAwaitContinuationCount",
  "refusedRouteWakeAttempts", "refusedRouteFallbackCalls", "refusedRouteContinuations",
  "foreignNoWaiterOutcome", "foreignNoWaiterWakePushes"]

private def sj2Actor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let qMiss ← eIO (StreamJob.new (α := String) 1)
  let missRefused ← eIO (try
    StreamJob.attachOwner qMiss (LaneHandoff.WakeTarget.shared (fun _ => pure ()))
    pure false
  catch _ => pure true)
  eIO (r.put "attachMissingRefused" (boolText missRefused))
  eIO (StreamJob.cancel qMiss)
  let swDup ← eIO (Runtime.SharedWake.new e 0)
  let dupTarget ← match ← eIO (Runtime.SharedWake.attach swDup) with
    | .attached reg => pure reg.target
    | .refused _ => throw (IO.userError "stream-job-contract: strict owner attach refused")
  let qDup ← eIO (StreamJob.new (α := String) 1)
  eIO (StreamJob.attachOwner qDup dupTarget)
  let dupRefused ← eIO (try
    StreamJob.attachOwner qDup dupTarget
    pure false
  catch _ => pure true)
  eIO (r.put "attachDuplicateRefused" (boolText dupRefused))
  eIO (StreamJob.cancel qDup)
  eIO (Runtime.SharedWake.close swDup)

  let q ← eIO (StreamJob.new (α := String) 2)
  let log ← eIO RouteLog.new
  let sw ← eIO (Runtime.SharedWake.new e 0)
  match ← eIO (Runtime.SharedWake.attach sw) with
  | .attached reg => eIO (StreamJob.attachOwner q (routedTarget log reg))
  | .refused _ => throw (IO.userError "stream-job-contract: strict owner attach refused")
  eIO (r.put "ownerAttach" "yes")

  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let readyCount ← eIO (Std.Mutex.new (0 : Nat))
  let readyValue ← eIO (Std.Mutex.new "none")
  let readyFlag ← eIO (Std.Mutex.new false)
  let ownerGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let kOwner : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun res _ => do
    readyCount.atomically do modify (fun n => n + 1)
    readyValue.atomically do set (readyText res)
    readyFlag.atomically do set true
    let _ ← Task.Join.resolveFirst? ownerGate localPush ()
    pure ()
  eIO ((StreamJob.awaitOwner q).step kOwner ctx)
  let readyAfterPark ← eIO (readyFlag.atomically do get)
  eIO (r.put "ownerWakeParked" (boolText (!readyAfterPark)))

  let sink2 ← eIO Sink.new
  let token2 ← eIO Task.Cancel.new
  let ctx2 := Task.Ctx.unbound token2 (Sink.push sink2)
  let secondCount ← eIO (Std.Mutex.new (0 : Nat))
  let secondValue ← eIO (Std.Mutex.new "none")
  let kSecond : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun res _ => do
    secondCount.atomically do modify (fun n => n + 1)
    secondValue.atomically do set (readyText res)
  eIO ((StreamJob.awaitOwner q).step kSecond ctx2)
  let sc ← eIO (secondCount.atomically do get)
  let sv ← eIO (secondValue.atomically do get)
  eIO (r.put "secondWaiterOutcome" sv)
  eIO (r.put "secondWaiterContinuationCount" (natText sc))

  let latch ← eIO Latch.new
  let prodResult ← eIO (Std.Mutex.new "none")
  let producer : IO Unit := do
    latch.wait
    let o ← StreamJob.tryPush q "p"
    prodResult.atomically do set (pushText o)
  let producerTask ← eIO (IO.asTask producer _root_.Task.Priority.dedicated)
  eIO latch.signal
  match ← eIO (IO.wait producerTask) with
  | .ok _ => pure ()
  | .error err =>
      throw (IO.userError s!"stream-job-contract: off-lane producer failed: {errorText err}")
  let prodOutcome ← eIO (prodResult.atomically do get)
  eIO (r.put "producerOutcome" prodOutcome)
  let wakesAfterProducer ← eIO (log.pushCount)
  eIO (r.put "ownerWakePushes" (natText wakesAfterProducer))
  let _ ← eAsync (joinAwait ownerGate)
  let oc ← eIO (readyCount.atomically do get)
  let ov ← eIO (readyValue.atomically do get)
  eIO (r.put "ownerWakeReady" ov)
  eIO (r.put "ownerContinuationCount" (natText oc))

  let beforeNoWaiter ← eIO (log.pushCount)
  let nwOut ← eIO (StreamJob.tryPush q "p2")
  let afterNoWaiter ← eIO (log.pushCount)
  eIO (r.put "noWaiterPushOutcome" (pushText nwOut))
  eIO (r.put "noWaiterWakeDelta" (natText (afterNoWaiter - beforeNoWaiter)))
  let drained ← eIO (StreamJob.takeBatch q 5)
  eIO (r.put "drainedOrder" (orderText id drained))
  let _ ← eIO (StreamJob.settle q (batchLen drained))

  let freshCount ← eIO (Std.Mutex.new (0 : Nat))
  let freshValue ← eIO (Std.Mutex.new "none")
  let freshFlag ← eIO (Std.Mutex.new false)
  let freshGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let kFresh : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun res _ => do
    freshCount.atomically do modify (fun n => n + 1)
    freshValue.atomically do set (readyText res)
    freshFlag.atomically do set true
    let _ ← Task.Join.resolveFirst? freshGate localPush ()
    pure ()
  eIO ((StreamJob.awaitOwner q).step kFresh ctx)
  let freshAfterPark ← eIO (freshFlag.atomically do get)
  eIO (r.put "freshAwaitParked" (boolText (!freshAfterPark)))
  let olPush ← eIO (StreamJob.tryPush q "q")
  eIO (r.put "ownerLanePushOutcome" (pushText olPush))
  let _ ← eAsync (joinAwait freshGate)
  let fc ← eIO (freshCount.atomically do get)
  let fv ← eIO (freshValue.atomically do get)
  eIO (r.put "freshAwaitReady" fv)
  eIO (r.put "freshAwaitContinuationCount" (natText fc))

  let logR ← eIO RouteLog.new
  let qR ← eIO (StreamJob.new (α := String) 1)
  eIO (StreamJob.attachOwner qR (refusingTarget logR))
  let sinkR ← eIO Sink.new
  let tokenR ← eIO Task.Cancel.new
  let ctxR := Task.Ctx.unbound tokenR (Sink.push sinkR)
  let kR : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun _ _ => pure ()
  eIO ((StreamJob.awaitOwner qR).step kR ctxR)
  let _ ← eIO (StreamJob.tryPush qR "x")
  let att ← eIO (logR.pushCount)
  let fb ← eIO (logR.fallbackCount)
  let itemsR ← eIO (sinkR.take)
  eIO (r.put "refusedRouteWakeAttempts" (natText att))
  eIO (r.put "refusedRouteFallbackCalls" (natText fb))
  eIO (r.put "refusedRouteContinuations" (natText itemsR.length))
  eIO (StreamJob.cancel qR)

  let logN ← eIO RouteLog.new
  let qN ← eIO (StreamJob.new (α := String) 1)
  eIO (StreamJob.attachOwner qN (acceptingTarget logN))
  let fnOut ← eIO (StreamJob.tryPush qN "y")
  let fnWakes ← eIO (logN.pushCount)
  eIO (r.put "foreignNoWaiterOutcome" (pushText fnOut))
  eIO (r.put "foreignNoWaiterWakePushes" (natText fnWakes))
  eIO (StreamJob.cancel qN)
  eIO (StreamJob.cancel q)
  eIO (Runtime.SharedWake.close sw)

-- =====================================================================================================
-- SJ3 — close/seal drain, cancel/destroy, first-wins and idempotence
-- =====================================================================================================

private def sj3Keys : List String := [
  "closePostTryPush", "closeParkedProducerOutcome", "closeParkedProducerContinuationCount",
  "closeOwnerWhileQueued", "closeTakeOrder", "closeTakeCount", "closeOwnerAfterDrain",
  "closeIdempotentTake", "closeParkedOwnerOutcome", "closeParkedOwnerContinuationCount",
  "closedThenCancelOwnerBefore", "closedThenCancelTake", "closedThenCancelOwner",
  "closedThenCancelProducerContinuationCount", "closedThenCancelCloseIdempotentTake",
  "closedThenCancelSettleRemaining", "cancelProducerOutcome", "cancelProducerContinuationCount",
  "cancelOwnerOutcome", "cancelOwnerContinuationCount", "cancelInflightReadable",
  "cancelInflightSettleRemaining", "cancelTakeClosed", "cancelRepeatProducerDelta",
  "cancelRepeatOwnerDelta", "cancelRepeatRouteItems", "cancelRepeatOwnerSinkItems",
  "closeAfterCancelNoop", "postCancelTryPush", "postCancelPush",
  "postCancelPushContinuationCount", "postCancelAwait", "postCancelAwaitContinuationCount"]

private def runSJ3 (r : Rec) : IO Unit := do
  -- Phase A: graceful close drains accepted items, wakes parked producer and refuses later pushes.
  let q1 ← StreamJob.new (α := String) 2
  let log1 ← RouteLog.new
  StreamJob.attachOwner q1 (acceptingTarget log1)
  let _ ← StreamJob.tryPush q1 "a"
  let _ ← StreamJob.tryPush q1 "b"
  let sinkP1 ← Sink.new
  let tokenP1 ← Task.Cancel.new
  let ctxP1 := Task.Ctx.unbound tokenP1 (Sink.push sinkP1)
  let prodCount1 ← Std.Mutex.new (0 : Nat)
  let prodOut1 ← Std.Mutex.new "none"
  let kP1 : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun o _ => do
    prodCount1.atomically do modify (fun n => n + 1)
    prodOut1.atomically do set (pushText o)
  (StreamJob.push q1 "p").step kP1 ctxP1
  StreamJob.close q1
  let postTry1 ← StreamJob.tryPush q1 "z"
  r.put "closePostTryPush" (pushText postTry1)
  fireItems (← sinkP1.take)
  r.put "closeParkedProducerOutcome" (← prodOut1.atomically do get)
  r.put "closeParkedProducerContinuationCount" (natText (← prodCount1.atomically do get))
  let sinkO1 ← Sink.new
  let tokenO1 ← Task.Cancel.new
  let ctxO1 := Task.Ctx.unbound tokenO1 (Sink.push sinkO1)
  let ownerCount1 ← Std.Mutex.new (0 : Nat)
  let ownerOut1 ← Std.Mutex.new "none"
  let kO1 : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun o _ => do
    ownerCount1.atomically do modify (fun n => n + 1)
    ownerOut1.atomically do set (readyText o)
  (StreamJob.awaitOwner q1).step kO1 ctxO1
  r.put "closeOwnerWhileQueued" (← ownerOut1.atomically do get)
  let taken1 ← StreamJob.takeBatch q1 5
  r.put "closeTakeOrder" (orderText id taken1)
  r.put "closeTakeCount" (natText (batchLen taken1))
  let _ ← StreamJob.settle q1 (batchLen taken1)
  (StreamJob.awaitOwner q1).step kO1 ctxO1
  r.put "closeOwnerAfterDrain" (← ownerOut1.atomically do get)
  StreamJob.close q1
  let afterSecondClose ← StreamJob.takeBatch q1 5
  r.put "closeIdempotentTake" (batchTag afterSecondClose)

  -- Phase B: close wakes a parked owner with .sealed.
  let q4 ← StreamJob.new (α := String) 1
  let log4 ← RouteLog.new
  let routeSink4 ← Sink.new
  StreamJob.attachOwner q4 (sinkTarget log4 routeSink4)
  let ownerSink4 ← Sink.new
  let token4 ← Task.Cancel.new
  let ctx4 := Task.Ctx.unbound token4 (Sink.push ownerSink4)
  let ownerCount4 ← Std.Mutex.new (0 : Nat)
  let ownerOut4 ← Std.Mutex.new "none"
  let kO4 : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun o _ => do
    ownerCount4.atomically do modify (fun n => n + 1)
    ownerOut4.atomically do set (readyText o)
  (StreamJob.awaitOwner q4).step kO4 ctx4
  StreamJob.close q4
  fireItems (← routeSink4.take)
  fireItems (← ownerSink4.take)
  r.put "closeParkedOwnerOutcome" (← ownerOut4.atomically do get)
  r.put "closeParkedOwnerContinuationCount" (natText (← ownerCount4.atomically do get))

  -- Phase C: close then cancel drops queued items and settles the owner .closed.
  let q2 ← StreamJob.new (α := String) 2
  let log2 ← RouteLog.new
  StreamJob.attachOwner q2 (acceptingTarget log2)
  let _ ← StreamJob.tryPush q2 "a"
  let _ ← StreamJob.tryPush q2 "b"
  let sinkP2 ← Sink.new
  let tokenP2 ← Task.Cancel.new
  let ctxP2 := Task.Ctx.unbound tokenP2 (Sink.push sinkP2)
  let prodCount2 ← Std.Mutex.new (0 : Nat)
  let kP2 : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun _ _ => do
    prodCount2.atomically do modify (fun n => n + 1)
  (StreamJob.push q2 "p").step kP2 ctxP2
  StreamJob.close q2
  fireItems (← sinkP2.take)
  let sinkO2 ← Sink.new
  let tokenO2 ← Task.Cancel.new
  let ctxO2 := Task.Ctx.unbound tokenO2 (Sink.push sinkO2)
  let ownerCount2 ← Std.Mutex.new (0 : Nat)
  let ownerOut2 ← Std.Mutex.new "none"
  let kO2 : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun o _ => do
    ownerCount2.atomically do modify (fun n => n + 1)
    ownerOut2.atomically do set (readyText o)
  (StreamJob.awaitOwner q2).step kO2 ctxO2
  r.put "closedThenCancelOwnerBefore" (← ownerOut2.atomically do get)
  StreamJob.cancel q2
  r.put "closedThenCancelTake" (batchTag (← StreamJob.takeBatch q2 5))
  (StreamJob.awaitOwner q2).step kO2 ctxO2
  r.put "closedThenCancelOwner" (← ownerOut2.atomically do get)
  r.put "closedThenCancelProducerContinuationCount"
    (natText (← prodCount2.atomically do get))
  StreamJob.close q2
  r.put "closedThenCancelCloseIdempotentTake" (batchTag (← StreamJob.takeBatch q2 5))
  let rem2 ← StreamJob.settle q2 99
  r.put "closedThenCancelSettleRemaining" (natText rem2.toNat)

  -- Phase D: cancel wakes parked producer/owner once, drops queued once, preserves in-flight.
  let q3 ← StreamJob.new (α := String) 1
  let log3 ← RouteLog.new
  let routeSink3 ← Sink.new
  StreamJob.attachOwner q3 (sinkTarget log3 routeSink3)
  let _ ← StreamJob.tryPush q3 "a"
  let sinkP3 ← Sink.new
  let tokenP3 ← Task.Cancel.new
  let ctxP3 := Task.Ctx.unbound tokenP3 (Sink.push sinkP3)
  let prodCount3 ← Std.Mutex.new (0 : Nat)
  let prodOut3 ← Std.Mutex.new "none"
  let kP3 : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun o _ => do
    prodCount3.atomically do modify (fun n => n + 1)
    prodOut3.atomically do set (pushText o)
  (StreamJob.push q3 "p").step kP3 ctxP3
  let taken3 ← StreamJob.takeBatch q3 1
  let inflightBefore := match batchItems taken3 with
    | [x] => x
    | _ => ""
  let ownerSink3 ← Sink.new
  let tokenO3 ← Task.Cancel.new
  let ctxO3 := Task.Ctx.unbound tokenO3 (Sink.push ownerSink3)
  let ownerCount3 ← Std.Mutex.new (0 : Nat)
  let ownerOut3 ← Std.Mutex.new "none"
  let kO3 : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun o _ => do
    ownerCount3.atomically do modify (fun n => n + 1)
    ownerOut3.atomically do set (readyText o)
  (StreamJob.awaitOwner q3).step kO3 ctxO3
  StreamJob.cancel q3
  fireItems (← sinkP3.take)
  fireItems (← routeSink3.take)
  fireItems (← ownerSink3.take)
  r.put "cancelProducerOutcome" (← prodOut3.atomically do get)
  r.put "cancelProducerContinuationCount" (natText (← prodCount3.atomically do get))
  r.put "cancelOwnerOutcome" (← ownerOut3.atomically do get)
  r.put "cancelOwnerContinuationCount" (natText (← ownerCount3.atomically do get))
  r.put "cancelInflightReadable" (boolText (inflightBefore == "a"))
  let rem3 ← StreamJob.settle q3 1
  r.put "cancelInflightSettleRemaining" (natText rem3.toNat)
  r.put "cancelTakeClosed" (batchTag (← StreamJob.takeBatch q3 5))
  let prodBeforeRepeat ← prodCount3.atomically do get
  let ownerBeforeRepeat ← ownerCount3.atomically do get
  StreamJob.cancel q3
  StreamJob.destroy q3
  StreamJob.cancel q3
  let routeItems3 ← routeSink3.take
  let ownerItems3 ← ownerSink3.take
  let extraRoute := routeItems3.length
  let extraOwnerSink := ownerItems3.length
  let prodAfterRepeat ← prodCount3.atomically do get
  let ownerAfterRepeat ← ownerCount3.atomically do get
  r.put "cancelRepeatProducerDelta" (natText (prodAfterRepeat - prodBeforeRepeat))
  r.put "cancelRepeatOwnerDelta" (natText (ownerAfterRepeat - ownerBeforeRepeat))
  r.put "cancelRepeatRouteItems" (natText extraRoute)
  r.put "cancelRepeatOwnerSinkItems" (natText extraOwnerSink)
  StreamJob.close q3
  let closeAfterCancelTake ← StreamJob.takeBatch q3 5
  let prodAfterClose ← prodCount3.atomically do get
  let ownerAfterClose ← ownerCount3.atomically do get
  r.put "closeAfterCancelNoop"
    (boolText (batchTag closeAfterCancelTake == "closed" &&
      prodAfterClose == prodAfterRepeat && ownerAfterClose == ownerAfterRepeat))
  let postTry ← StreamJob.tryPush q3 "x"
  r.put "postCancelTryPush" (pushText postTry)
  let sinkPostP ← Sink.new
  let tokenPostP ← Task.Cancel.new
  let ctxPostP := Task.Ctx.unbound tokenPostP (Sink.push sinkPostP)
  let postPCount ← Std.Mutex.new (0 : Nat)
  let postPOut ← Std.Mutex.new "none"
  let kPostP : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun o _ => do
    postPCount.atomically do modify (fun n => n + 1)
    postPOut.atomically do set (pushText o)
  (StreamJob.push q3 "x").step kPostP ctxPostP
  r.put "postCancelPush" (← postPOut.atomically do get)
  r.put "postCancelPushContinuationCount" (natText (← postPCount.atomically do get))
  let postACount ← Std.Mutex.new (0 : Nat)
  let postAOut ← Std.Mutex.new "none"
  let kPostA : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun o _ => do
    postACount.atomically do modify (fun n => n + 1)
    postAOut.atomically do set (readyText o)
  (StreamJob.awaitOwner q3).step kPostA ctxPostP
  r.put "postCancelAwait" (← postAOut.atomically do get)
  r.put "postCancelAwaitContinuationCount" (natText (← postACount.atomically do get))

-- =====================================================================================================
-- SJ4 — cancellation/watch/stop and no-lost-wake deterministic ordering
-- =====================================================================================================

private def sj4Keys : List String := [
  "canceledParkedBefore", "canceledProducerDeliveries", "canceledProducerContinuationCount",
  "canceledTakeOrder", "canceledSettleRemaining", "ownerTokenAwait", "ownerTokenContinuationCount",
  "ownerTokenWakePushes", "ownerTokenPostPush", "producerTokenOutcome",
  "producerTokenContinuationCount", "producerTokenTakeOrder", "settleBeforeParkOutcome",
  "settleBeforeParkContinuationCount", "settleBeforeParkOrder", "parkThenSettleProducerOutcome",
  "parkThenSettleContinuationCount", "parkThenSettleWakeItems", "pushWinsOutcome",
  "pushWinsOrder", "pushWinsAfterClose", "closeWinsTryPush", "closeWinsPush",
  "closeWinsPushContinuationCount", "closeWinsTake", "repeatedCloseOutcome",
  "repeatedCloseOwnerContinuationCount", "repeatedCloseExtraRouteItems",
  "repeatedCancelOwnerContinuationCount", "repeatedCancelExtraWakeItems",
  "ownerStopParked", "ownerStopOutcome", "ownerStopContinuationCount"]

private def sj4StopActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let q ← eIO (StreamJob.new (α := String) 1)
  let sw ← eIO (Runtime.SharedWake.new e 0)
  match ← eIO (Runtime.SharedWake.attach sw) with
  | .attached reg => eIO (StreamJob.attachOwner q reg.target)
  | .refused _ => throw (IO.userError "stream-job-contract: strict owner attach refused")
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let contCount ← eIO (Std.Mutex.new (0 : Nat))
  let contValue ← eIO (Std.Mutex.new "none")
  let gate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let k : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun res _ => do
    contCount.atomically do modify (fun n => n + 1)
    contValue.atomically do set (readyText res)
    let _ ← Task.Join.resolveFirst? gate localPush ()
    pure ()
  eIO ((StreamJob.awaitOwner q).step k ctx)
  let afterStep ← eIO (contCount.atomically do get)
  eIO (r.put "ownerStopParked" (boolText (afterStep == 0)))
  eIO (Sched.Executor.stop e)
  let _ ← eAsync (joinAwait gate)
  let c ← eIO (contCount.atomically do get)
  let v ← eIO (contValue.atomically do get)
  eIO (r.put "ownerStopOutcome" v)
  eIO (r.put "ownerStopContinuationCount" (natText c))
  eIO (StreamJob.cancel q)
  eIO (Runtime.SharedWake.close sw)

private def runSJ4 (r : Rec) : IO Unit := do
  -- Parked producer canceled through its token before admission.
  let q1 ← StreamJob.new (α := String) 1
  let _ ← StreamJob.tryPush q1 "a"
  let sink1 ← Sink.new
  let token1 ← Task.Cancel.new
  let ctx1 := Task.Ctx.unbound token1 (Sink.push sink1)
  let contCount1 ← Std.Mutex.new (0 : Nat)
  let k1 : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun _ _ => do
    contCount1.atomically do modify (fun n => n + 1)
  (StreamJob.push q1 "b").step k1 ctx1
  let parkedBefore ← contCount1.atomically do get
  r.put "canceledParkedBefore" (boolText (parkedBefore == 0))
  Task.Cancel.cancel token1
  let items1 ← sink1.take
  let c1 ← contCount1.atomically do get
  r.put "canceledProducerDeliveries" (natText items1.length)
  r.put "canceledProducerContinuationCount" (natText c1)
  let taken1 ← StreamJob.takeBatch q1 5
  r.put "canceledTakeOrder" (orderText id taken1)
  let rem1 ← StreamJob.settle q1 1
  r.put "canceledSettleRemaining" (natText rem1.toNat)

  -- Capability-less executor-token controls refuse .closed before parking.
  let eTok ← Runtime.Executor.newMetered 256 1
  let tok := LeanIn.Sched.Executor.ownerToken eTok
  let qO ← StreamJob.new (α := String) 1
  let logO ← RouteLog.new
  StreamJob.attachOwner qO (acceptingTarget logO)
  let sinkO ← Sink.new
  let tokenO ← Task.Cancel.new
  let ctxO : Task.Ctx :=
    { Task.Ctx.unbound tokenO (Sink.push sinkO) with executorToken := some tok }
  let oCount ← Std.Mutex.new (0 : Nat)
  let oValue ← Std.Mutex.new "none"
  let kO : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun res _ => do
    oCount.atomically do modify (fun n => n + 1)
    oValue.atomically do set (readyText res)
  (StreamJob.awaitOwner qO).step kO ctxO
  r.put "ownerTokenAwait" (← oValue.atomically do get)
  r.put "ownerTokenContinuationCount" (natText (← oCount.atomically do get))
  let wakeBefore ← logO.pushCount
  let postO ← StreamJob.tryPush qO "z"
  let wakeAfter ← logO.pushCount
  r.put "ownerTokenWakePushes" (natText (wakeAfter - wakeBefore))
  r.put "ownerTokenPostPush" (pushText postO)
  StreamJob.cancel qO

  let qP ← StreamJob.new (α := String) 1
  let _ ← StreamJob.tryPush qP "a"
  let sinkP ← Sink.new
  let tokenP ← Task.Cancel.new
  let ctxP : Task.Ctx :=
    { Task.Ctx.unbound tokenP (Sink.push sinkP) with executorToken := some tok }
  let pCount ← Std.Mutex.new (0 : Nat)
  let pValue ← Std.Mutex.new "none"
  let kP : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
    pCount.atomically do modify (fun n => n + 1)
    pValue.atomically do set (pushText res)
  (StreamJob.push qP "b").step kP ctxP
  r.put "producerTokenOutcome" (← pValue.atomically do get)
  r.put "producerTokenContinuationCount" (natText (← pCount.atomically do get))
  let takenP ← StreamJob.takeBatch qP 5
  r.put "producerTokenTakeOrder" (orderText id takenP)
  let _ ← StreamJob.settle qP (batchLen takenP)

  -- Settle before park admits inline; park then repeated settle yields one wake.
  let qA ← StreamJob.new (α := String) 1
  let _ ← StreamJob.tryPush qA "a"
  let takenA0 ← StreamJob.takeBatch qA 1
  let _ ← StreamJob.settle qA (batchLen takenA0)
  let sinkA ← Sink.new
  let tokenA ← Task.Cancel.new
  let ctxA := Task.Ctx.unbound tokenA (Sink.push sinkA)
  let aCount ← Std.Mutex.new (0 : Nat)
  let aValue ← Std.Mutex.new "none"
  let kA : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
    aCount.atomically do modify (fun n => n + 1)
    aValue.atomically do set (pushText res)
  (StreamJob.push qA "b").step kA ctxA
  r.put "settleBeforeParkOutcome" (← aValue.atomically do get)
  r.put "settleBeforeParkContinuationCount" (natText (← aCount.atomically do get))
  let takenA ← StreamJob.takeBatch qA 5
  r.put "settleBeforeParkOrder" (orderText id takenA)
  let _ ← StreamJob.settle qA (batchLen takenA)

  let qB ← StreamJob.new (α := String) 1
  let _ ← StreamJob.tryPush qB "a"
  let takenB0 ← StreamJob.takeBatch qB 1
  let sinkB ← Sink.new
  let tokenB ← Task.Cancel.new
  let ctxB := Task.Ctx.unbound tokenB (Sink.push sinkB)
  let bCount ← Std.Mutex.new (0 : Nat)
  let bValue ← Std.Mutex.new "none"
  let kB : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
    bCount.atomically do modify (fun n => n + 1)
    bValue.atomically do set (pushText res)
  (StreamJob.push qB "b").step kB ctxB
  let _ ← StreamJob.settle qB 1
  let _ ← StreamJob.settle qB 0
  let _ ← StreamJob.settle qB 1
  let itemsB ← sinkB.take
  fireItems itemsB
  r.put "parkThenSettleProducerOutcome" (← bValue.atomically do get)
  r.put "parkThenSettleContinuationCount" (natText (← bCount.atomically do get))
  r.put "parkThenSettleWakeItems" (natText itemsB.length)
  let takenB ← StreamJob.takeBatch qB 5
  let _ ← StreamJob.settle qB (batchLen takenB)
  let _ := batchLen takenB0
  let _ := batchLen takenA0

  -- Deterministic push-wins and close-wins arms.
  let qW ← StreamJob.new (α := String) 1
  let wPush ← StreamJob.tryPush qW "x"
  r.put "pushWinsOutcome" (pushText wPush)
  StreamJob.close qW
  let wTake ← StreamJob.takeBatch qW 5
  r.put "pushWinsOrder" (orderText id wTake)
  let wAfter ← StreamJob.tryPush qW "y"
  r.put "pushWinsAfterClose" (pushText wAfter)
  let _ ← StreamJob.settle qW (batchLen wTake)

  let qC ← StreamJob.new (α := String) 1
  StreamJob.close qC
  let cTry ← StreamJob.tryPush qC "y"
  r.put "closeWinsTryPush" (pushText cTry)
  let sinkC ← Sink.new
  let tokenC ← Task.Cancel.new
  let ctxC := Task.Ctx.unbound tokenC (Sink.push sinkC)
  let cCount ← Std.Mutex.new (0 : Nat)
  let cValue ← Std.Mutex.new "none"
  let kC : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
    cCount.atomically do modify (fun n => n + 1)
    cValue.atomically do set (pushText res)
  (StreamJob.push qC "y").step kC ctxC
  r.put "closeWinsPush" (← cValue.atomically do get)
  r.put "closeWinsPushContinuationCount" (natText (← cCount.atomically do get))
  r.put "closeWinsTake" (batchTag (← StreamJob.takeBatch qC 5))

  -- Repeated close/cancel do not duplicate owner wakes.
  let qR ← StreamJob.new (α := String) 1
  let logR ← RouteLog.new
  let routeSinkR ← Sink.new
  StreamJob.attachOwner qR (sinkTarget logR routeSinkR)
  let ownerSinkR ← Sink.new
  let tokenR ← Task.Cancel.new
  let ctxR := Task.Ctx.unbound tokenR (Sink.push ownerSinkR)
  let rCount ← Std.Mutex.new (0 : Nat)
  let rValue ← Std.Mutex.new "none"
  let kR : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun res _ => do
    rCount.atomically do modify (fun n => n + 1)
    rValue.atomically do set (readyText res)
  (StreamJob.awaitOwner qR).step kR ctxR
  StreamJob.close qR
  fireItems (← routeSinkR.take)
  fireItems (← ownerSinkR.take)
  r.put "repeatedCloseOutcome" (← rValue.atomically do get)
  r.put "repeatedCloseOwnerContinuationCount" (natText (← rCount.atomically do get))
  StreamJob.close qR
  let closeRouteItems ← routeSinkR.take
  let extraRouteClose := closeRouteItems.length
  StreamJob.cancel qR
  let cancelRouteItems ← routeSinkR.take
  let cancelOwnerItems ← ownerSinkR.take
  let extraRouteCancel := cancelRouteItems.length
  let extraOwnerCancel := cancelOwnerItems.length
  r.put "repeatedCloseExtraRouteItems" (natText extraRouteClose)
  r.put "repeatedCancelOwnerContinuationCount" (natText (← rCount.atomically do get))
  r.put "repeatedCancelExtraWakeItems" (natText (extraRouteCancel + extraOwnerCancel))

  -- Parked owner await settled .closed when the owner executor stops.
  runPhase (sj4StopActor r)

-- =====================================================================================================
-- SJ5 — unsupported shapes and preserved fallback controls
-- =====================================================================================================

private def sj5Keys : List String := [
  "capacityZeroTypedRefusal", "capacityOverflowTypedRefusal", "busyPushOutcome",
  "busyPushContinuationCount", "busyNoDeliveryItems", "firstProducerOutcome",
  "firstProducerContinuationCount", "busyTakeOrder", "missingOwnerRefused",
  "duplicateOwnerRefused", "mailboxSubmit", "mailboxFull", "mailboxTakeOrder",
  "mailboxPostCancel", "channelSend", "channelRecv", "channelClosedSend",
  "channelClosedRecv", "poolRan", "mpscOfferA", "mpscOfferB", "mpscTakeOrder"]

private def typedCapacityRefusal (capacityText : String) : IO.Error → Bool
  | .userError msg => msg.contains "StreamJob" && msg.contains capacityText
  | _ => false

private def runSJ5 (r : Rec) : IO Unit := do
  let zeroOk ← try
    let _ ← StreamJob.new (α := String) 0
    pure false
  catch err => pure (typedCapacityRefusal "0" err)
  r.put "capacityZeroTypedRefusal" (boolText zeroOk)
  let overOk ← try
    let _ ← StreamJob.new (α := String) 18446744073709551616
    pure false
  catch err => pure (typedCapacityRefusal "18446744073709551616" err)
  r.put "capacityOverflowTypedRefusal" (boolText overOk)

  -- Second full producer returns .busy without enqueueing; first parked producer wakes.
  let q ← StreamJob.new (α := String) 1
  let _ ← StreamJob.tryPush q "a"
  let sink1 ← Sink.new
  let token1 ← Task.Cancel.new
  let ctx1 := Task.Ctx.unbound token1 (Sink.push sink1)
  let count1 ← Std.Mutex.new (0 : Nat)
  let value1 ← Std.Mutex.new "none"
  let k1 : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
    count1.atomically do modify (fun n => n + 1)
    value1.atomically do set (pushText res)
  (StreamJob.push q "b").step k1 ctx1
  let sink2 ← Sink.new
  let token2 ← Task.Cancel.new
  let ctx2 := Task.Ctx.unbound token2 (Sink.push sink2)
  let count2 ← Std.Mutex.new (0 : Nat)
  let value2 ← Std.Mutex.new "none"
  let k2 : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
    count2.atomically do modify (fun n => n + 1)
    value2.atomically do set (pushText res)
  (StreamJob.push q "c").step k2 ctx2
  r.put "busyPushOutcome" (← value2.atomically do get)
  r.put "busyPushContinuationCount" (natText (← count2.atomically do get))
  let busyItems ← sink2.take
  r.put "busyNoDeliveryItems" (natText busyItems.length)
  let takenA ← StreamJob.takeBatch q 1
  let _ ← StreamJob.settle q (batchLen takenA)
  fireItems (← sink1.take)
  r.put "firstProducerOutcome" (← value1.atomically do get)
  r.put "firstProducerContinuationCount" (natText (← count1.atomically do get))
  let takenB ← StreamJob.takeBatch q 5
  r.put "busyTakeOrder" (orderText id takenB)
  let _ ← StreamJob.settle q (batchLen takenB)

  -- Missing and duplicate strict owner routes.
  let qMiss ← StreamJob.new (α := String) 1
  let missRefused ← try
    StreamJob.attachOwner qMiss (LaneHandoff.WakeTarget.shared (fun _ => pure ()))
    pure false
  catch _ => pure true
  r.put "missingOwnerRefused" (boolText missRefused)
  StreamJob.cancel qMiss
  let qDup ← StreamJob.new (α := String) 1
  let target := LaneHandoff.WakeTarget.owner (fun _ => pure .accepted) (fun _ => pure ())
  StreamJob.attachOwner qDup target
  let dupRefused ← try
    StreamJob.attachOwner qDup target
    pure false
  catch _ => pure true
  r.put "duplicateOwnerRefused" (boolText dupRefused)
  StreamJob.cancel qDup

  -- StreamMailbox fallback control.
  let mb ← Runtime.StreamMailbox.new (α := String) (β := Nat) 1
  let mbA ← Runtime.StreamMailbox.trySubmit mb "a"
  r.put "mailboxSubmit" (submitText mbA)
  let mbB ← Runtime.StreamMailbox.trySubmit mb "b"
  r.put "mailboxFull" (submitText mbB)
  let mbOut ← Runtime.StreamMailbox.takeBatch mb 5
  let jobs := batchItems mbOut
  r.put "mailboxTakeOrder"
    (orderText (fun j => Runtime.StreamMailbox.Job.payload j) mbOut)
  for j in jobs do
    let _ ← Runtime.StreamMailbox.Job.complete j (.ok 1)
  let _ ← Runtime.StreamMailbox.settle mb jobs.length
  Runtime.StreamMailbox.cancel mb
  let mbC ← Runtime.StreamMailbox.trySubmit mb "z"
  r.put "mailboxPostCancel" (submitText mbC)

  -- Task.Sync.Channel fallback control.
  let ch ← LeanIn.Task.Sync.Channel.new (α := String) 1
  let tokenS ← Task.Cancel.new
  let sinkS ← Sink.new
  let ctxS := Task.Ctx.unbound tokenS (Sink.push sinkS)
  let sendCell ← Std.Mutex.new "none"
  let kSend : LeanIn.Task.Sync.SendResult → Task.Ctx → IO Unit := fun res _ => do
    sendCell.atomically do set (sendText res)
  (LeanIn.Task.Sync.Channel.send ch "a").step kSend ctxS
  r.put "channelSend" (← sendCell.atomically do get)
  let recvCell ← Std.Mutex.new "none"
  let kRecv : LeanIn.Task.Sync.RecvResult String → Task.Ctx → IO Unit := fun res _ => do
    recvCell.atomically do set (recvText res)
  (LeanIn.Task.Sync.Channel.recv ch).step kRecv ctxS
  r.put "channelRecv" (← recvCell.atomically do get)
  LeanIn.Task.Sync.Channel.close ch
  (LeanIn.Task.Sync.Channel.send ch "b").step kSend ctxS
  r.put "channelClosedSend" (← sendCell.atomically do get)
  (LeanIn.Task.Sync.Channel.recv ch).step kRecv ctxS
  r.put "channelClosedRecv" (← recvCell.atomically do get)

  -- BlockingPool fallback control.
  let pool ← Runtime.BlockingPool.new 1
  let ran ← Latch.new
  Runtime.BlockingPool.submit pool ran.signal
  ran.wait
  Runtime.BlockingPool.shutdownAndWait pool
  r.put "poolRan" "yes"

  -- Raw Mpsc fallback control.
  let mq ← LaneHandoff.Mpsc.new 1 1
  let mOfferA ← LaneHandoff.Mpsc.tryOffer mq "a"
  r.put "mpscOfferA" (offerText mOfferA)
  let mOfferB ← LaneHandoff.Mpsc.tryOffer mq "b"
  r.put "mpscOfferB" (offerText mOfferB)
  let mTake ← LaneHandoff.Mpsc.takeDataBatch (α := String) mq 5
  r.put "mpscTakeOrder" (orderText id mTake)
  let _ ← LaneHandoff.Mpsc.settleInFlight mq (batchLen mTake)
  LaneHandoff.Mpsc.destroy mq

-- =====================================================================================================
-- SJ6 — no-leak/no-loss deterministic ownership stress (temporary external-class probe payload)
-- =====================================================================================================

opaque Payload : Type

@[extern "sj_probe_new"] private opaque probeNew (tag : UInt64) : IO Payload
@[extern "sj_probe_tag"] private opaque probeTag (p : @& Payload) : BaseIO UInt64
@[extern "sj_probe_rc"] private opaque probeRc (p : @& Payload) : BaseIO UInt64
@[extern "sj_probe_finalized"] private opaque probeFinalized : BaseIO UInt64
@[extern "sj_probe_reset"] private opaque probeReset : BaseIO Unit

@[noinline] private def borrowPush (q : @& StreamJob Payload) (tag : UInt64) :
    IO (String × UInt64 × UInt64) := do
  let p ← probeNew tag
  let rcBefore ← probeRc p
  let out ← StreamJob.tryPush q p
  let rcAfter ← probeRc p
  pure (pushText out, rcBefore, rcAfter)

@[noinline] private def takeTagsDrop (q : @& StreamJob Payload) (max : Nat) :
    IO (List UInt64 × UInt64) := do
  let out ← StreamJob.takeBatch (α := Payload) q max
  match out with
  | .batch items =>
      let tags ← items.mapM (fun p => probeTag p)
      let n := items.length.toUInt64
      pure (tags, n)
  | _ => pure ([], 0)

private structure StressResult where
  capOk : Bool
  maxOutstanding : Nat
  observed : List UInt64
  remaining : Nat

@[noinline] private def stressDrive (q : @& StreamJob Payload) (count : Nat) : IO StressResult := do
  let mut next := 0
  let mut outstanding := 0
  let mut maxOutstanding := 0
  let mut observed : List UInt64 := []
  let mut capOk := true
  while next < count do
    let p ← probeNew next.toUInt64
    let mut admitted := false
    while !admitted do
      let out ← StreamJob.tryPush q p
      match out with
      | .pushed =>
          if outstanding >= 4 then capOk := false
          outstanding := outstanding + 1
          if outstanding > maxOutstanding then maxOutstanding := outstanding
          next := next + 1
          admitted := true
      | .full =>
          if outstanding < 4 then capOk := false
          let (tags, cnt) ← takeTagsDrop q 4
          let _ ← StreamJob.settle q cnt.toNat
          observed := observed ++ tags
          outstanding := outstanding - cnt.toNat
      | _ => throw (IO.userError "stream-job-contract: unexpected push outcome during stress")
  while outstanding > 0 do
    let (tags, cnt) ← takeTagsDrop q 4
    if cnt == 0 then
      throw (IO.userError "stream-job-contract: stress drain yielded no items while outstanding remains")
    let _ ← StreamJob.settle q cnt.toNat
    observed := observed ++ tags
    outstanding := outstanding - cnt.toNat
  let remaining ← StreamJob.settle q 99
  pure { capOk := capOk, maxOutstanding := maxOutstanding, observed := observed,
         remaining := remaining.toNat }

@[noinline] private def cancelPhase : IO (UInt64 × UInt64 × UInt64) := do
  let q ← StreamJob.new (α := Payload) 4
  for i in List.range 4 do
    let _ ← borrowPush q (10 + i).toUInt64
    pure ()
  let before ← probeFinalized
  StreamJob.cancel q
  let afterCancel ← probeFinalized
  StreamJob.destroy q
  StreamJob.cancel q
  let afterRepeat ← probeFinalized
  pure (before, afterCancel, afterRepeat)

@[noinline] private def destroyPhase : IO (UInt64 × UInt64) := do
  let q ← StreamJob.new (α := Payload) 4
  for i in List.range 2 do
    let _ ← borrowPush q (20 + i).toUInt64
    pure ()
  let before ← probeFinalized
  StreamJob.destroy q
  let afterDestroy ← probeFinalized
  pure (before, afterDestroy)

private def sj6Keys : List String := [
  "borrowedAcceptedOutcome", "borrowedRcBefore", "borrowedRcAfter",
  "finalizedAfterAccepted", "borrowedRefusedOutcome", "refusedRcBefore",
  "refusedRcAfter", "finalizedAfterRefused", "borrowedTakeTags", "finalizedAfterTake",
  "stressCount", "stressFifoExactOnce", "stressMaxOutstanding", "stressCapRespected",
  "stressInflightFinal", "stressFinalized", "foreignParked", "foreignProducerOutcome",
  "foreignProducerContinuationCount", "foreignFirstOrder", "foreignSecondOrder",
  "foreignFinalized", "cancelBeforeDrop", "cancelAfterCancel", "cancelRepeatDelta",
  "cancelFinalizerDelta", "destroyBeforeDrop", "destroyAfterDestroy", "destroyFinalizerDelta"]

private def runSJ6 (r : Rec) : IO Unit := do
  -- Borrowed acceptance retains once, refusals touch nothing, taken payloads drop once.
  probeReset
  let q ← StreamJob.new (α := Payload) 1
  let (o0, r0, r1) ← borrowPush q 0
  let finAccepted ← probeFinalized
  let (o1, r2, r3) ← borrowPush q 1
  let finRefused ← probeFinalized
  r.put "borrowedAcceptedOutcome" o0
  r.put "borrowedRcBefore" (natText r0.toNat)
  r.put "borrowedRcAfter" (natText r1.toNat)
  r.put "finalizedAfterAccepted" (natText finAccepted.toNat)
  r.put "borrowedRefusedOutcome" o1
  r.put "refusedRcBefore" (natText r2.toNat)
  r.put "refusedRcAfter" (natText r3.toNat)
  r.put "finalizedAfterRefused" (natText finRefused.toNat)
  let (tags, cnt) ← takeTagsDrop q 1
  let _ ← StreamJob.settle q cnt.toNat
  r.put "borrowedTakeTags" (tagsText tags)
  r.put "finalizedAfterTake" (natText (← probeFinalized).toNat)
  StreamJob.cancel q

  -- Deterministic no-loss/no-leak FIFO stress at capacity 4 over 32 unique ids.
  probeReset
  let qS ← StreamJob.new (α := Payload) 4
  let stress ← stressDrive qS 32
  let expected := (List.range 32).map (fun i => i.toUInt64)
  r.put "stressCount" "32"
  r.put "stressFifoExactOnce" (boolText (stress.observed == expected))
  r.put "stressMaxOutstanding" (natText stress.maxOutstanding)
  r.put "stressCapRespected" (boolText stress.capOk)
  r.put "stressInflightFinal" (natText stress.remaining)
  r.put "stressFinalized" (natText (← probeFinalized).toNat)
  StreamJob.cancel qS

  -- Gated off-lane producer parks, owner wakes it and drains every id exactly once.
  probeReset
  let qF ← StreamJob.new (α := Payload) 4
  for i in List.range 4 do
    let _ ← borrowPush qF i.toUInt64
    pure ()
  let sinkF ← Sink.new
  let tokenF ← Task.Cancel.new
  let ctxF := Task.Ctx.unbound tokenF (Sink.push sinkF)
  let contCountF ← Std.Mutex.new (0 : Nat)
  let contValueF ← Std.Mutex.new "none"
  let kF : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
    contCountF.atomically do modify (fun n => n + 1)
    contValueF.atomically do set (pushText res)
  let parkedFlag ← Std.Mutex.new false
  let latch ← Latch.new
  let producer : IO Unit := do
    let p ← probeNew 4
    (StreamJob.push qF p).step kF ctxF
    let c ← contCountF.atomically do get
    parkedFlag.atomically do set (c == 0)
    latch.signal
  let task ← IO.asTask producer _root_.Task.Priority.dedicated
  latch.wait
  match ← IO.wait task with
  | .ok _ => pure ()
  | .error err =>
      throw (IO.userError s!"stream-job-contract: gated producer failed: {errorText err}")
  r.put "foreignParked" (boolText (← parkedFlag.atomically do get))
  let (firstTags, firstCnt) ← takeTagsDrop qF 4
  let _ ← StreamJob.settle qF firstCnt.toNat
  fireItems (← sinkF.take)
  r.put "foreignProducerOutcome" (← contValueF.atomically do get)
  r.put "foreignProducerContinuationCount" (natText (← contCountF.atomically do get))
  r.put "foreignFirstOrder" (tagsText firstTags)
  let (secondTags, secondCnt) ← takeTagsDrop qF 5
  let _ ← StreamJob.settle qF secondCnt.toNat
  r.put "foreignSecondOrder" (tagsText secondTags)
  r.put "foreignFinalized" (natText (← probeFinalized).toNat)

  -- Cancel drops queued residuals once; repeated destroy/cancel and shell finalizer drop nothing more.
  probeReset
  let (cancelBefore, cancelAfter, cancelRepeat) ← cancelPhase
  let cancelAfterFinalizer ← probeFinalized
  r.put "cancelBeforeDrop" (natText cancelBefore.toNat)
  r.put "cancelAfterCancel" (natText cancelAfter.toNat)
  r.put "cancelRepeatDelta" (natText (cancelRepeat - cancelAfter).toNat)
  r.put "cancelFinalizerDelta" (natText (cancelAfterFinalizer - cancelRepeat).toNat)

  -- Destroy drops queued residuals once; shell finalizer after destroy double-drops nothing.
  probeReset
  let (destroyBefore, destroyAfter) ← destroyPhase
  let destroyAfterFinalizer ← probeFinalized
  r.put "destroyBeforeDrop" (natText destroyBefore.toNat)
  r.put "destroyAfterDestroy" (natText destroyAfter.toNat)
  r.put "destroyFinalizerDelta" (natText (destroyAfterFinalizer - destroyAfter).toNat)

-- =====================================================================================================
-- SJ7 — Join-free owner wake, strict route and deterministic call-count arm
-- =====================================================================================================

private def sj7PublicKeys : List String := [
  "ownerAttach", "ownerPushOutcome", "ownerWakeParked", "ownerWakePushes",
  "ownerWakeReady", "ownerContinuationCount", "fallbackCalls",
  "noWaiterPushOutcome", "noWaiterWakeDelta"]

private def runSJ7Public (r : Rec) : IO Unit := do
  let q ← StreamJob.new (α := String) 2
  let log ← RouteLog.new
  let routeSink ← Sink.new
  StreamJob.attachOwner q (sinkTarget log routeSink)
  r.put "ownerAttach" "yes"
  let ownerSink ← Sink.new
  let token ← Task.Cancel.new
  let ctx := Task.Ctx.unbound token (Sink.push ownerSink)
  let contCount ← Std.Mutex.new (0 : Nat)
  let contValue ← Std.Mutex.new "none"
  let kOwner : Runtime.StreamJob.OwnerReady → Task.Ctx → IO Unit := fun res _ => do
    contCount.atomically do modify (fun n => n + 1)
    contValue.atomically do set (readyText res)
  (StreamJob.awaitOwner q).step kOwner ctx
  let parkedBefore ← contCount.atomically do get
  r.put "ownerWakeParked" (boolText (parkedBefore == 0))
  let pushOut ← StreamJob.tryPush q "p"
  r.put "ownerPushOutcome" (pushText pushOut)
  r.put "ownerWakePushes" (natText (← log.pushCount))
  fireItems (← routeSink.take)
  fireItems (← ownerSink.take)
  r.put "ownerWakeReady" (← contValue.atomically do get)
  r.put "ownerContinuationCount" (natText (← contCount.atomically do get))
  r.put "fallbackCalls" (natText (← log.fallbackCount))
  let beforeNoWaiter ← log.pushCount
  let noWaiterOut ← StreamJob.tryPush q "p2"
  let afterNoWaiter ← log.pushCount
  r.put "noWaiterPushOutcome" (pushText noWaiterOut)
  r.put "noWaiterWakeDelta" (natText (afterNoWaiter - beforeNoWaiter))
  StreamJob.cancel q

private def runSJ7Control : IO UInt32 := do
  try
    let token ← Task.Cancel.new
    let sink ← Sink.new
    let ctx := Task.Ctx.unbound token (Sink.push sink)
    let cell ← (Task.Join.new : IO (Task.Join Unit))
    let contCount ← Std.Mutex.new (0 : Nat)
    let k : Unit → Task.Ctx → IO Unit := fun _ _ => do
      contCount.atomically do modify (fun n => n + 1)
    Task.Join.onReady cell ctx k
    let _ ← Task.Cancel.watch token (pure ())
    Task.Join.resolveFirst cell (Sink.push sink) ()
    fireItems (← sink.take)
    let c ← contCount.atomically do get
    unless c == 1 do
      throw (IO.userError s!"stream-job-contract: SJ7 positive control ran {c} continuations, expected 1")
    say "record:streamjobcontrol|case=SJ7CONTROL|done=1"
    return 0
  catch err =>
    IO.eprintln s!"stream-job-contract: SETUP ERROR: {errorText err}"
    return 2

-- =====================================================================================================
-- MEASURE — paired observation arms (no threshold or ratio asserted)
-- =====================================================================================================

@[extern "sjmeasure_reset"] private opaque measureReset : BaseIO Unit
@[extern "sjmeasure_allocs"] private opaque measureAllocs : BaseIO UInt64
@[extern "sjmeasure_locks"] private opaque measureLocks : BaseIO UInt64

private def measureIterations : Nat := 64

private def measureArm (arm : String) : IO String := do
  let mut items : Nat := 0
  let mut wakeRetries : Nat := 0
  let mut allocs : UInt64 := 0
  let mut locks : UInt64 := 0
  match arm with
  | "streamjob-nopark" =>
      let q ← StreamJob.new (α := Nat) 8
      measureReset
      let mut idx := 0
      for _ in List.range 8 do
        for _ in List.range 8 do
          let o ← StreamJob.tryPush q idx
          match o with
          | .pushed =>
              items := items + 1
              idx := idx + 1
          | _ => throw (IO.userError "stream-job-contract: measure streamjob-nopark push refused")
        let out ← StreamJob.takeBatch q 8
        match out with
        | .batch xs =>
            let n := xs.length
            let _ ← StreamJob.settle q n
            pure ()
        | _ => throw (IO.userError "stream-job-contract: measure streamjob-nopark take was not a batch")
      allocs ← measureAllocs
      locks ← measureLocks
      StreamJob.cancel q
  | "streamjob-park" =>
      let q ← StreamJob.new (α := Nat) 1
      let _ ← StreamJob.tryPush q 0
      let taken0 ← StreamJob.takeBatch q 1
      let _ := batchLen taken0
      let sink ← Sink.new
      let token ← Task.Cancel.new
      let ctx := Task.Ctx.unbound token (Sink.push sink)
      let contCount ← Std.Mutex.new (0 : Nat)
      let contValue ← Std.Mutex.new "none"
      let k : Runtime.StreamJob.PushOutcome → Task.Ctx → IO Unit := fun res _ => do
        contCount.atomically do modify (fun n => n + 1)
        contValue.atomically do set (pushText res)
      measureReset
      for i in List.range measureIterations do
        let before ← contCount.atomically do get
        (StreamJob.push q (i + 1)).step k ctx
        let _ ← StreamJob.settle q 1
        fireItems (← sink.take)
        let after ← contCount.atomically do get
        if after == before + 1 then
          wakeRetries := wakeRetries + 1
          items := items + 1
          if (← contValue.atomically do get) == "pushed" then pure () else
            throw (IO.userError "stream-job-contract: measure streamjob-park producer did not push")
        else
          throw (IO.userError "stream-job-contract: measure streamjob-park producer did not wake")
        let out ← StreamJob.takeBatch q 1
        match out with
        | .batch _ => pure ()
        | _ => throw (IO.userError "stream-job-contract: measure streamjob-park take was not a batch")
      allocs ← measureAllocs
      locks ← measureLocks
      StreamJob.cancel q
  | "streammailbox-nopark" =>
      let q ← Runtime.StreamMailbox.new (α := Nat) (β := Nat) 8
      measureReset
      let mut idx := 0
      for _ in List.range 8 do
        for _ in List.range 8 do
          let res ← Runtime.StreamMailbox.trySubmit q idx
          match res with
          | .submitted _ =>
              items := items + 1
              idx := idx + 1
          | _ => throw (IO.userError "stream-job-contract: measure mailbox-nopark submit refused")
        let out ← Runtime.StreamMailbox.takeBatch q 8
        match out with
        | .batch xs =>
            let n := xs.length
            let _ ← Runtime.StreamMailbox.settle q n
            pure ()
        | _ => throw (IO.userError "stream-job-contract: measure mailbox-nopark take was not a batch")
      allocs ← measureAllocs
      locks ← measureLocks
      Runtime.StreamMailbox.cancel q
  | "streammailbox-park" =>
      let q ← Runtime.StreamMailbox.new (α := Nat) (β := Nat) 1
      let _ ← Runtime.StreamMailbox.trySubmit q 0
      let sink ← Sink.new
      let token ← Task.Cancel.new
      let ctx := Task.Ctx.unbound token (Sink.push sink)
      let contCount ← Std.Mutex.new (0 : Nat)
      let contValue ← Std.Mutex.new "none"
      let k : Runtime.StreamMailbox.SubmitResult Nat → Task.Ctx → IO Unit := fun res _ => do
        contCount.atomically do modify (fun n => n + 1)
        contValue.atomically do set (submitText res)
      measureReset
      for i in List.range measureIterations do
        let before ← contCount.atomically do get
        (Runtime.StreamMailbox.submit q (i + 1)).step k ctx
        let out ← Runtime.StreamMailbox.takeBatch q 1
        match out with
        | .batch xs => let _ ← Runtime.StreamMailbox.settle q xs.length; pure ()
        | _ => throw (IO.userError "stream-job-contract: measure mailbox-park take was not a batch")
        fireItems (← sink.take)
        let after ← contCount.atomically do get
        if after == before + 1 then
          wakeRetries := wakeRetries + 1
          items := items + 1
          if (← contValue.atomically do get) == "submitted" then pure () else
            throw (IO.userError "stream-job-contract: measure mailbox-park producer did not submit")
        else
          throw (IO.userError "stream-job-contract: measure mailbox-park producer did not wake")
      allocs ← measureAllocs
      locks ← measureLocks
      Runtime.StreamMailbox.cancel q
  | "mpsc-nopark" =>
      let q ← LaneHandoff.Mpsc.new 8 1
      measureReset
      let mut idx := 0
      for _ in List.range 8 do
        for _ in List.range 8 do
          let o ← LaneHandoff.Mpsc.tryOffer q idx
          match o with
          | .accepted =>
              items := items + 1
              idx := idx + 1
          | _ => throw (IO.userError "stream-job-contract: measure mpsc-nopark offer refused")
        let out ← LaneHandoff.Mpsc.takeDataBatch (α := Nat) q 8
        match out with
        | .batch xs =>
            let _ ← LaneHandoff.Mpsc.settleInFlight q xs.length
            pure ()
        | _ => throw (IO.userError "stream-job-contract: measure mpsc-nopark take was not a batch")
      allocs ← measureAllocs
      locks ← measureLocks
      LaneHandoff.Mpsc.destroy q
  | "mpsc-park" =>
      let q ← LaneHandoff.Mpsc.new 1 1
      let _ ← LaneHandoff.Mpsc.tryOffer q (0 : Nat)
      let sink ← Sink.new
      let token ← Task.Cancel.new
      let ctx := Task.Ctx.unbound token (Sink.push sink)
      let contCount ← Std.Mutex.new (0 : Nat)
      let contValue ← Std.Mutex.new "none"
      let k : LaneHandoff.OfferOutcome → Task.Ctx → IO Unit := fun res _ => do
        contCount.atomically do modify (fun n => n + 1)
        contValue.atomically do set (offerText res)
      measureReset
      for i in List.range measureIterations do
        let before ← contCount.atomically do get
        (LaneHandoff.Mpsc.offer q (i + 1)).step k ctx
        let out ← LaneHandoff.Mpsc.takeDataBatch (α := Nat) q 1
        match out with
        | .batch xs => let _ ← LaneHandoff.Mpsc.settleInFlight q xs.length; pure ()
        | _ => throw (IO.userError "stream-job-contract: measure mpsc-park take was not a batch")
        fireItems (← sink.take)
        let after ← contCount.atomically do get
        if after == before + 1 then
          wakeRetries := wakeRetries + 1
          items := items + 1
          if (← contValue.atomically do get) == "accepted" then pure () else
            throw (IO.userError "stream-job-contract: measure mpsc-park producer did not offer")
        else
          throw (IO.userError "stream-job-contract: measure mpsc-park producer did not wake")
      allocs ← measureAllocs
      locks ← measureLocks
      LaneHandoff.Mpsc.destroy q
  | _ =>
      throw (IO.userError s!"stream-job-contract: unknown measure arm {arm}")
  pure s!"record:streamjobmeasure|arm={arm}|iterations={measureIterations}|items={items}|producerWakeRetries={wakeRetries}|ownerWakePushes=0|fallbackCalls=0|allocs={allocs.toNat}|pthreadLocks={locks.toNat}|done=1"

-- =====================================================================================================
-- Entry point
-- =====================================================================================================

private def runScenario (id : String) : IO UInt32 := do
  match id with
  | "SJ1" => runSimple "SJ1" sj1Keys runSJ1
  | "SJ2" =>
      try
        let r ← Rec.new sj2Keys
        runPhase (sj2Actor r)
        say (← r.line "record:streamjob|case=SJ2" sj2Keys)
        return 0
      catch err =>
        IO.eprintln s!"stream-job-contract: SETUP ERROR: {errorText err}"
        return 2
  | "SJ3" => runSimple "SJ3" sj3Keys runSJ3
  | "SJ4" => runSimple "SJ4" sj4Keys runSJ4
  | "SJ5" => runSimple "SJ5" sj5Keys runSJ5
  | "SJ6" => runSimple "SJ6" sj6Keys runSJ6
  | "SJ7" => runSimple "SJ7" sj7PublicKeys runSJ7Public
  | "SJ7CONTROL" => runSJ7Control
  | _ =>
      IO.eprintln s!"usage: streamJobContract <SJ1|SJ2|SJ3|SJ4|SJ5|SJ6|SJ7|SJ7CONTROL|MEASURE <arm>>"
      return 2

end StreamJobQueueContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "SJ1" | "SJ2" | "SJ3" | "SJ4" | "SJ5" | "SJ6" | "SJ7" | "SJ7CONTROL" =>
          StreamJobQueueContract.runScenario id
      | _ =>
          IO.eprintln s!"usage: streamJobContract <SJ1|SJ2|SJ3|SJ4|SJ5|SJ6|SJ7|SJ7CONTROL|MEASURE <arm>>"
          return 2
  | ["MEASURE", arm] =>
      try
        StreamJobQueueContract.say (← StreamJobQueueContract.measureArm arm)
        return 0
      catch err =>
        IO.eprintln s!"stream-job-contract: SETUP ERROR: {StreamJobQueueContract.errorText err}"
        return 2
  | _ =>
      IO.eprintln s!"usage: streamJobContract <SJ1|SJ2|SJ3|SJ4|SJ5|SJ6|SJ7|SJ7CONTROL|MEASURE <arm>>"
      return 2
