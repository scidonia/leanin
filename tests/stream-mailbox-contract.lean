module

import LeanIn

/-!
# Stream mailbox contract driver

Standalone linked driver for `tests/stream-mailbox-contract.md`. It is compiled from stdin by
`tests/stream-mailbox-contract.sh` against the built tree, linked into a temporary directory, and prints one
`record:streammailbox|case=AP7|...` or `record:streammailbox|case=AP8|...` record for the selected scenario.
The command's `BASE` selector uses temporary compile probes and a declaration search in the shell and does not
invoke this driver.
-/

open LeanIn
open LeanIn.Task
open LeanIn.Runtime
open LeanIn.Sched

namespace StreamMailboxContract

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

private def sameError (a b : IO.Error) : Bool :=
  match a, b with
  | .userError x, .userError y => x == y
  | _, _ => false

private def submitText {β : Type} : Runtime.StreamMailbox.SubmitResult β → String
  | .submitted _ => "submitted"
  | .full => "full"
  | .closed => "closed"

private def exceptNatText : Except IO.Error Nat → String
  | .ok v => s!"ok:{v}"
  | .error e => s!"error:{encodeError e}"


private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

private def closedMatches : Option (Except IO.Error Nat) → Bool
  | some (.error e) => sameError e Runtime.StreamMailbox.closedError
  | _ => false

private def batchJobs {α β : Type}
    (out : Runtime.LaneHandoff.BatchOutcome (Runtime.StreamMailbox.Job α β)) :
    List (Runtime.StreamMailbox.Job α β) :=
  match out with
  | .batch jobs => jobs
  | _ => []

private def payloads {β : Type}
    (out : Runtime.LaneHandoff.BatchOutcome (Runtime.StreamMailbox.Job String β)) : List String :=
  (batchJobs out).map Runtime.StreamMailbox.Job.payload

private def batchOrderText {β : Type}
    (out : Runtime.LaneHandoff.BatchOutcome (Runtime.StreamMailbox.Job String β)) : String :=
  match out with
  | .batch _ =>
      let ps := payloads out
      if ps.isEmpty then "empty" else ps.foldl (fun acc s => acc ++ s) ""
  | .empty => "empty"
  | .closed => "closed"

private def batchClosedText {α β : Type}
    (out : Runtime.LaneHandoff.BatchOutcome (Runtime.StreamMailbox.Job α β)) : String :=
  match out with
  | .closed => "closed"
  | .empty => "empty"
  | .batch _ => "batch"

private def batchMaxOk {α β : Type} (max : Nat)
    (out : Runtime.LaneHandoff.BatchOutcome (Runtime.StreamMailbox.Job α β)) : Bool :=
  match out with
  | .batch jobs => jobs.length <= max
  | _ => true

private def singleJob {α β : Type}
    (out : Runtime.LaneHandoff.BatchOutcome (Runtime.StreamMailbox.Job α β)) :
    Option (Runtime.StreamMailbox.Job α β) :=
  match out with
  | .batch [j] => some j
  | _ => none

private def nth? {γ : Type} : List γ → Nat → Option γ
  | [], _ => none
  | x :: _, 0 => some x
  | _ :: xs, n + 1 => nth? xs n

private def ticketRaw {β : Type} (t? : Option (Runtime.StreamMailbox.Ticket β)) :
    IO (Option (Except IO.Error β)) :=
  match t? with
  | some t => Runtime.StreamMailbox.Ticket.value? t
  | none => pure none

private def ticketValue {β : Type} (t? : Option (Runtime.StreamMailbox.Ticket β))
    (render : Except IO.Error β → String) : IO String := do
  match ← ticketRaw t? with
  | none => pure "none"
  | some r => pure s!"some:{render r}"

private def ticketNatValue (t? : Option (Runtime.StreamMailbox.Ticket Nat)) : IO String :=
  ticketValue t? exceptNatText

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
  | none => throw (IO.userError s!"stream-mailbox-contract: record field {k} is undeclared")

private def badFieldChar (c : Char) : Bool :=
  c == '|' || c == '\n' || c == '\r' || c == ' ' || c == '\t'

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    if v.isEmpty then
      throw (IO.userError s!"stream-mailbox-contract: record field {k} is empty")
    if v.any badFieldChar then
      throw (IO.userError s!"stream-mailbox-contract: record field {k} contains whitespace or a pipe")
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


-- =====================================================================================================
-- Owner wake acceptance (shared by AP7 phase 1 and AP8 phase 5)
-- =====================================================================================================

private structure WakeObservation where
  attachOk : Bool
  parked : Bool
  producerSubmitted : String
  ready : Bool

private def observeOwnerWake (e : Runtime.Executor 256) (payload : Nat) :
    Task.EAsync IO.Error WakeObservation := do
  let mb ← eIO (Runtime.StreamMailbox.new (α := Nat) (β := Nat) 1)
  let sw ← eIO (Runtime.SharedWake.new e 0)
  let attachOk ← match ← eIO (Runtime.SharedWake.attach sw) with
    | .attached reg =>
        eIO (try
          Runtime.StreamMailbox.attachOwner mb reg.target
          pure true
        catch _ => pure false)
    | .refused _ => pure false
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let ownerReady ← eIO (Std.Mutex.new false)
  let ownerGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let producerGate ← eIO Latch.new
  let producerResult ← eIO (Std.Mutex.new "none")
  let kOwner : LaneHandoff.OwnerReady → Task.Ctx → IO Unit := fun _ _ => do
    ownerReady.atomically do set true
    let _ ← Task.Join.resolveFirst? ownerGate localPush ()
    pure ()
  let producer : IO Unit := do
    producerGate.wait
    let res ← Runtime.StreamMailbox.trySubmit mb payload
    producerResult.atomically do set (submitText res)
  let producerTask ← eIO (IO.asTask producer _root_.Task.Priority.dedicated)
  let stepErr ← eIO (do
    try
      (Runtime.StreamMailbox.awaitOwner mb).step kOwner ctx
      pure (none : Option IO.Error)
    catch err => pure (some err))
  let readyAfterPark ← eIO (ownerReady.atomically do get)
  let parked := stepErr.isNone && !readyAfterPark
  eIO producerGate.signal
  match ← eIO (IO.wait producerTask) with
  | .ok _ => pure ()
  | .error err =>
      throw (IO.userError s!"stream-mailbox-contract: off-lane producer failed: {errorText err}")
  if stepErr.isNone then
    let _ ← eAsync (joinAwait ownerGate)
    pure ()
  let submitted ← eIO (producerResult.atomically do get)
  let ready ← eIO (ownerReady.atomically do get)
  eIO (Runtime.StreamMailbox.cancel mb)
  eIO (Runtime.SharedWake.close sw)
  pure { attachOk := attachOk, parked := parked, producerSubmitted := submitted, ready := ready }

-- =====================================================================================================
-- AP7 — capacity/FIFO trySubmit, takeBatch max, Job.complete, Ticket await/value and owner wake
-- =====================================================================================================

private def ap7Keys : List String := [
  "ownerAttach", "ownerWakeParked", "ownerWakeProducerSubmitted", "ownerWakeReady",
  "trySubmitA", "trySubmitB", "trySubmitC", "takeBatchOrder", "takeBatchCount",
  "takeBatchMaxRespected", "completeFirst", "completeSecond", "ticketAValue",
  "ticketBValue", "awaitInlineBeforeReturn", "awaitInlineValue", "trySubmitD",
  "awaitDeferredPending", "awaitDeferredDelivered", "ticketDValue", "settleRemaining",
  "trySubmitClosed"]

private def ap7WakeActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let obs ← observeOwnerWake e 1
  eIO (r.put "ownerAttach" (boolText obs.attachOk))
  eIO (r.put "ownerWakeParked" (boolText obs.parked))
  eIO (r.put "ownerWakeProducerSubmitted" obs.producerSubmitted)
  eIO (r.put "ownerWakeReady" (boolText obs.ready))

private def ap7MailboxActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let mb ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 2)
  let sw ← eIO (Runtime.SharedWake.new e 0)
  match ← eIO (Runtime.SharedWake.attach sw) with
  | .attached reg => eIO (Runtime.StreamMailbox.attachOwner mb reg.target)
  | .refused _ => throw (IO.userError "stream-mailbox-contract: strict owner attach refused")
  let resA ← eIO (Runtime.StreamMailbox.trySubmit mb "a")
  eIO (r.put "trySubmitA" (submitText resA))
  let ticketA? := match resA with
    | .submitted t => some t
    | _ => none
  let resB ← eIO (Runtime.StreamMailbox.trySubmit mb "b")
  eIO (r.put "trySubmitB" (submitText resB))
  let ticketB? := match resB with
    | .submitted t => some t
    | _ => none
  let resC ← eIO (Runtime.StreamMailbox.trySubmit mb "c")
  eIO (r.put "trySubmitC" (submitText resC))
  let outA ← eIO (Runtime.StreamMailbox.takeBatch mb 1)
  let outB ← eIO (Runtime.StreamMailbox.takeBatch mb 1)
  eIO (r.put "takeBatchOrder" (batchOrderText outA ++ batchOrderText outB))
  eIO (r.put "takeBatchCount"
    (natText ((payloads outA).length + (payloads outB).length)))
  eIO (r.put "takeBatchMaxRespected"
    (boolText (batchMaxOk 1 outA && batchMaxOk 1 outB)))
  let jobA? := singleJob outA
  let jobB? := singleJob outB
  let first ← match jobA? with
    | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 101))
    | none => pure false
  eIO (r.put "completeFirst" (boolText first))
  let second ← match jobA? with
    | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 102))
    | none => pure false
  eIO (r.put "completeSecond" (boolText second))
  let _ ← match jobB? with
    | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 102))
    | none => pure false
  let vA ← eIO (ticketNatValue ticketA?)
  let vB ← eIO (ticketNatValue ticketB?)
  eIO (r.put "ticketAValue" vA)
  eIO (r.put "ticketBValue" vB)
  let rem1 ← eIO (Runtime.StreamMailbox.settle mb 2)
  -- Inline await on the already settled ticket A.
  let sinkInline ← eIO Sink.new
  let tokenInline ← eIO Task.Cancel.new
  let ctxInline := Task.Ctx.unbound tokenInline (Sink.push sinkInline)
  let inlineCount ← eIO (Std.Mutex.new (0 : Nat))
  let inlineVal ← eIO (Std.Mutex.new "error:absent")
  let kInline : Except IO.Error Nat → Task.Ctx → IO Unit := fun v _ => do
    inlineCount.atomically do modify (fun n => n + 1)
    inlineVal.atomically do set (exceptNatText v)
  match ticketA? with
  | some t => eIO ((Runtime.StreamMailbox.Ticket.await t).step kInline ctxInline)
  | none => pure ()
  let inlineRan ← eIO (inlineCount.atomically do get)
  let inlineValue ← eIO (inlineVal.atomically do get)
  eIO (r.put "awaitInlineBeforeReturn" (boolText (inlineRan == 1)))
  eIO (r.put "awaitInlineValue" inlineValue)
  -- Submit D, take it, register a deferred await, complete it and fire the captured item.
  let resD ← eIO (Runtime.StreamMailbox.trySubmit mb "d")
  eIO (r.put "trySubmitD" (submitText resD))
  let ticketD? := match resD with
    | .submitted t => some t
    | _ => none
  let outD ← eIO (Runtime.StreamMailbox.takeBatch mb 1)
  let jobD? := singleJob outD
  let sinkDef ← eIO Sink.new
  let tokenDef ← eIO Task.Cancel.new
  let ctxDef := Task.Ctx.unbound tokenDef (Sink.push sinkDef)
  let defCount ← eIO (Std.Mutex.new (0 : Nat))
  let defVal ← eIO (Std.Mutex.new "error:absent")
  let kDef : Except IO.Error Nat → Task.Ctx → IO Unit := fun v _ => do
    defCount.atomically do modify (fun n => n + 1)
    defVal.atomically do set (exceptNatText v)
  match ticketD? with
  | some t => eIO ((Runtime.StreamMailbox.Ticket.await t).step kDef ctxDef)
  | none => pure ()
  let pendingCount ← eIO (defCount.atomically do get)
  eIO (r.put "awaitDeferredPending" (boolText (pendingCount == 0)))
  let _ ← match jobD? with
    | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 104))
    | none => pure false
  let itemsDef ← eIO (sinkDef.take)
  eIO (for it in itemsDef.reverse do Task.Item.fireWith it 0)
  let deliveredVal ← eIO (defVal.atomically do get)
  eIO (r.put "awaitDeferredDelivered" deliveredVal)
  let vD ← eIO (ticketNatValue ticketD?)
  eIO (r.put "ticketDValue" vD)
  let rem2 ← eIO (Runtime.StreamMailbox.settle mb 1)
  let remaining :=
    if rem1.toNat < rem2.toNat then rem2.toNat else rem1.toNat
  eIO (r.put "settleRemaining" (natText remaining))
  eIO (Runtime.StreamMailbox.sealData mb)
  let resClosed ← eIO (Runtime.StreamMailbox.trySubmit mb "z")
  eIO (r.put "trySubmitClosed" (submitText resClosed))
  eIO (Runtime.StreamMailbox.cancel mb)
  eIO (Runtime.SharedWake.close sw)

private def runAP7 (r : Rec) : IO Unit := do
  runPhase (ap7WakeActor r)
  runPhase (ap7MailboxActor r)

-- =====================================================================================================
-- AP8 — seal/close drain, cancel/destroy settlement, parked submit and wake refusal controls
-- =====================================================================================================

private def ap8Keys : List String := [
  "sealTrySubmitClosed", "sealQueuedOrder", "sealTicketA", "sealTicketB",
  "sealTakeClosed", "sealCloseIdempotent", "sealSettleRemaining",
  "parkedSubmitResult", "parkedTakeOrder", "parkedSubmitContinuationCount",
  "cancelPendingBefore", "cancelQueuedClosed", "cancelInFlightClosed",
  "cancelClosedErrorMatches", "cancelTicketAwait", "cancelTicketAwaitInline",
  "cancelDeliveredContinuationCount", "cancelDeliveredValue",
  "canceledTokenWaiterDeliveries", "canceledTokenContinuationCount",
  "cancelIdempotent", "postCancelTrySubmit", "postCancelSubmit",
  "completeBeforeCancelFirst", "completeBeforeCancelSecond", "completeBeforeCancelValue",
  "cancelBeforeCompleteReturned", "cancelBeforeCompleteValue",
  "attachMissingOwnerRefused", "attachDuplicateRefused", "ownerWakeAcceptance"]

private def ap8SealActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let mb ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 2)
  let sw ← eIO (Runtime.SharedWake.new e 0)
  match ← eIO (Runtime.SharedWake.attach sw) with
  | .attached reg => eIO (Runtime.StreamMailbox.attachOwner mb reg.target)
  | .refused _ => throw (IO.userError "stream-mailbox-contract: strict owner attach refused")
  let resA ← eIO (Runtime.StreamMailbox.trySubmit mb "a")
  let ticketA? := match resA with
    | .submitted t => some t
    | _ => none
  let resB ← eIO (Runtime.StreamMailbox.trySubmit mb "b")
  let ticketB? := match resB with
    | .submitted t => some t
    | _ => none
  eIO (Runtime.StreamMailbox.sealData mb)
  let resZ ← eIO (Runtime.StreamMailbox.trySubmit mb "z")
  eIO (r.put "sealTrySubmitClosed" (submitText resZ))
  let closeOk ← eIO (try
    Runtime.StreamMailbox.close mb
    pure true
  catch _ => pure false)
  let pendingA ← eIO (ticketNatValue ticketA?)
  let pendingB ← eIO (ticketNatValue ticketB?)
  eIO (r.put "sealCloseIdempotent"
    (boolText (closeOk && pendingA == "none" && pendingB == "none")))
  let out ← eIO (Runtime.StreamMailbox.takeBatch mb 5)
  eIO (r.put "sealQueuedOrder" (batchOrderText out))
  let jobA? := nth? (batchJobs out) 0
  let jobB? := nth? (batchJobs out) 1
  let _ ← match jobA? with
    | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 201))
    | none => pure false
  let _ ← match jobB? with
    | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 202))
    | none => pure false
  let vA ← eIO (ticketNatValue ticketA?)
  let vB ← eIO (ticketNatValue ticketB?)
  eIO (r.put "sealTicketA" vA)
  eIO (r.put "sealTicketB" vB)
  let rem ← eIO (Runtime.StreamMailbox.settle mb 2)
  eIO (r.put "sealSettleRemaining" (natText rem.toNat))
  let outClosed ← eIO (Runtime.StreamMailbox.takeBatch mb 5)
  eIO (r.put "sealTakeClosed" (batchClosedText outClosed))
  eIO (Runtime.StreamMailbox.cancel mb)
  eIO (Runtime.SharedWake.close sw)

private def ap8ParkActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let mb ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 1)
  let sw ← eIO (Runtime.SharedWake.new e 0)
  match ← eIO (Runtime.SharedWake.attach sw) with
  | .attached reg => eIO (Runtime.StreamMailbox.attachOwner mb reg.target)
  | .refused _ => throw (IO.userError "stream-mailbox-contract: strict owner attach refused")
  let resF ← eIO (Runtime.StreamMailbox.trySubmit mb "f")
  let ticketF? := match resF with
    | .submitted t => some t
    | _ => none
  let ctx ← eAsync captureCtx
  let localPush ← eAsync Task.Async.push
  let contCount ← eIO (Std.Mutex.new (0 : Nat))
  let resultText ← eIO (Std.Mutex.new "full")
  let resultGate ← eIO (Task.Join.new : IO (Task.Join Unit))
  let kSubmit : Runtime.StreamMailbox.SubmitResult Nat → Task.Ctx → IO Unit := fun res _ => do
    contCount.atomically do modify (fun n => n + 1)
    resultText.atomically do set (submitText res)
    let _ ← Task.Join.resolveFirst? resultGate localPush ()
    pure ()
  eIO ((Runtime.StreamMailbox.submit mb "parked").step kSubmit ctx)
  eIO (Runtime.StreamMailbox.sealData mb)
  let _ ← eAsync (joinAwait resultGate)
  let ccount ← eIO (contCount.atomically do get)
  let result ← eIO (resultText.atomically do get)
  eIO (r.put "parkedSubmitResult" result)
  eIO (r.put "parkedSubmitContinuationCount" (natText ccount))
  let out ← eIO (Runtime.StreamMailbox.takeBatch mb 5)
  eIO (r.put "parkedTakeOrder" (batchOrderText out))
  let jobF? := singleJob out
  let _ ← match jobF? with
    | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 0))
    | none => pure false
  let _ ← eIO (Runtime.StreamMailbox.settle mb 1)
  let _ ← eIO (ticketNatValue ticketF?)
  eIO (Runtime.StreamMailbox.cancel mb)
  eIO (Runtime.SharedWake.close sw)

private def ap8CancelActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let mb ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 2)
  let sw ← eIO (Runtime.SharedWake.new e 0)
  match ← eIO (Runtime.SharedWake.attach sw) with
  | .attached reg => eIO (Runtime.StreamMailbox.attachOwner mb reg.target)
  | .refused _ => throw (IO.userError "stream-mailbox-contract: strict owner attach refused")
  let res1 ← eIO (Runtime.StreamMailbox.trySubmit mb "q1")
  let t1? := match res1 with
    | .submitted t => some t
    | _ => none
  let res2 ← eIO (Runtime.StreamMailbox.trySubmit mb "q2")
  let t2? := match res2 with
    | .submitted t => some t
    | _ => none
  let _ ← eIO (Runtime.StreamMailbox.takeBatch mb 1)
  let v1Before ← eIO (ticketNatValue t1?)
  let v2Before ← eIO (ticketNatValue t2?)
  eIO (r.put "cancelPendingBefore" (boolText (v1Before == "none" && v2Before == "none")))
  -- Live-token deferred await on the queued ticket t2.
  let sinkLive ← eIO Sink.new
  let tokenLive ← eIO Task.Cancel.new
  let ctxLive := Task.Ctx.unbound tokenLive (Sink.push sinkLive)
  let liveCount ← eIO (Std.Mutex.new (0 : Nat))
  let liveVal ← eIO (Std.Mutex.new "error:absent")
  let kLive : Except IO.Error Nat → Task.Ctx → IO Unit := fun v _ => do
    liveCount.atomically do modify (fun n => n + 1)
    liveVal.atomically do set (exceptNatText v)
  match t2? with
  | some t => eIO ((Runtime.StreamMailbox.Ticket.await t).step kLive ctxLive)
  | none => pure ()
  -- Canceled-token deferred await on the in-flight ticket t1.
  let sinkCan ← eIO Sink.new
  let tokenCan ← eIO Task.Cancel.new
  let ctxCan := Task.Ctx.unbound tokenCan (Sink.push sinkCan)
  let canCount ← eIO (Std.Mutex.new (0 : Nat))
  let canVal ← eIO (Std.Mutex.new "error:absent")
  let kCan : Except IO.Error Nat → Task.Ctx → IO Unit := fun v _ => do
    canCount.atomically do modify (fun n => n + 1)
    canVal.atomically do set (exceptNatText v)
  match t1? with
  | some t => eIO ((Runtime.StreamMailbox.Ticket.await t).step kCan ctxCan)
  | none => pure ()
  eIO (Task.Cancel.cancel tokenCan)
  eIO (Runtime.StreamMailbox.cancel mb)
  let liveItems ← eIO (sinkLive.take)
  eIO (for it in liveItems.reverse do Task.Item.fireWith it 0)
  let liveC ← eIO (liveCount.atomically do get)
  let liveV ← eIO (liveVal.atomically do get)
  eIO (r.put "cancelDeliveredContinuationCount" (natText liveC))
  eIO (r.put "cancelDeliveredValue" liveV)
  let canItems ← eIO (sinkCan.take)
  eIO (for it in canItems.reverse do Task.Item.fireWith it 0)
  let canC ← eIO (canCount.atomically do get)
  let _ ← eIO (canVal.atomically do get)
  eIO (r.put "canceledTokenWaiterDeliveries" (natText canItems.length))
  eIO (r.put "canceledTokenContinuationCount" (natText canC))
  let queuedValue ← eIO (ticketNatValue t2?)
  let inFlightValue ← eIO (ticketNatValue t1?)
  eIO (r.put "cancelQueuedClosed" queuedValue)
  eIO (r.put "cancelInFlightClosed" inFlightValue)
  let rawQueued ← eIO (ticketRaw t2?)
  let rawInFlight ← eIO (ticketRaw t1?)
  eIO (r.put "cancelClosedErrorMatches"
    (boolText (closedMatches rawQueued && closedMatches rawInFlight)))
  -- Inline await on already settled t1.
  let sinkInline ← eIO Sink.new
  let tokenInline ← eIO Task.Cancel.new
  let ctxInline := Task.Ctx.unbound tokenInline (Sink.push sinkInline)
  let inlineCount ← eIO (Std.Mutex.new (0 : Nat))
  let inlineVal ← eIO (Std.Mutex.new "error:absent")
  let kInline : Except IO.Error Nat → Task.Ctx → IO Unit := fun v _ => do
    inlineCount.atomically do modify (fun n => n + 1)
    inlineVal.atomically do set (exceptNatText v)
  match t1? with
  | some t => eIO ((Runtime.StreamMailbox.Ticket.await t).step kInline ctxInline)
  | none => pure ()
  let inlC ← eIO (inlineCount.atomically do get)
  let inlV ← eIO (inlineVal.atomically do get)
  eIO (r.put "cancelTicketAwait" inlV)
  eIO (r.put "cancelTicketAwaitInline" (boolText (inlC == 1)))
  -- Repeated cancel/destroy leaves ticket values unchanged.
  let qBeforeRepeat ← eIO (ticketNatValue t2?)
  let fBeforeRepeat ← eIO (ticketNatValue t1?)
  eIO (Runtime.StreamMailbox.cancel mb)
  eIO (Runtime.StreamMailbox.destroy mb)
  eIO (Runtime.StreamMailbox.cancel mb)
  let qAfterRepeat ← eIO (ticketNatValue t2?)
  let fAfterRepeat ← eIO (ticketNatValue t1?)
  eIO (r.put "cancelIdempotent"
    (boolText (qBeforeRepeat == qAfterRepeat && fBeforeRepeat == fAfterRepeat)))
  let postTry ← eIO (Runtime.StreamMailbox.trySubmit mb "x")
  eIO (r.put "postCancelTrySubmit" (submitText postTry))
  let sinkPost ← eIO Sink.new
  let tokenPost ← eIO Task.Cancel.new
  let ctxPost := Task.Ctx.unbound tokenPost (Sink.push sinkPost)
  let postResult ← eIO (Std.Mutex.new "full")
  let kPost : Runtime.StreamMailbox.SubmitResult Nat → Task.Ctx → IO Unit := fun res _ => do
    postResult.atomically do set (submitText res)
  eIO ((Runtime.StreamMailbox.submit mb "x").step kPost ctxPost)
  let postTxt ← eIO (postResult.atomically do get)
  eIO (r.put "postCancelSubmit" postTxt)
  eIO (Runtime.SharedWake.close sw)

private def ap8FirstWinsActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let sw ← eIO (Runtime.SharedWake.new e 0)
  match ← eIO (Runtime.SharedWake.attach sw) with
  | .attached reg =>
      -- Complete before cancel.
      let mb1 ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 1)
      eIO (Runtime.StreamMailbox.attachOwner mb1 reg.target)
      let res1 ← eIO (Runtime.StreamMailbox.trySubmit mb1 "x")
      let t1? := match res1 with
        | .submitted t => some t
        | _ => none
      let out1 ← eIO (Runtime.StreamMailbox.takeBatch mb1 1)
      let job1? := singleJob out1
      let first ← match job1? with
        | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 301))
        | none => pure false
      eIO (r.put "completeBeforeCancelFirst" (boolText first))
      let second ← match job1? with
        | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 302))
        | none => pure false
      eIO (r.put "completeBeforeCancelSecond" (boolText second))
      eIO (Runtime.StreamMailbox.cancel mb1)
      let v1 ← eIO (ticketNatValue t1?)
      eIO (r.put "completeBeforeCancelValue" v1)
      -- Cancel before complete.
      let mb2 ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 1)
      eIO (Runtime.StreamMailbox.attachOwner mb2 reg.target)
      let res2 ← eIO (Runtime.StreamMailbox.trySubmit mb2 "x")
      let t2? := match res2 with
        | .submitted t => some t
        | _ => none
      let out2 ← eIO (Runtime.StreamMailbox.takeBatch mb2 1)
      let job2? := singleJob out2
      eIO (Runtime.StreamMailbox.cancel mb2)
      let comp ← match job2? with
        | some j => eIO (Runtime.StreamMailbox.Job.complete j (.ok 302))
        | none => pure false
      eIO (r.put "cancelBeforeCompleteReturned" (boolText comp))
      let v2 ← eIO (ticketNatValue t2?)
      eIO (r.put "cancelBeforeCompleteValue" v2)
      eIO (Runtime.StreamMailbox.destroy mb1)
      eIO (Runtime.SharedWake.close sw)
  | .refused _ =>
      throw (IO.userError "stream-mailbox-contract: strict owner attach refused")

private def ap8WakeControlsActor (r : Rec) (e : Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let mbMissing ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 1)
  let missingRefused ← eIO (try
    Runtime.StreamMailbox.attachOwner mbMissing
      (Runtime.LaneHandoff.WakeTarget.shared (fun _ => pure ()))
    pure false
  catch _ => pure true)
  eIO (r.put "attachMissingOwnerRefused" (boolText missingRefused))
  eIO (Runtime.StreamMailbox.cancel mbMissing)
  let swDup ← eIO (Runtime.SharedWake.new e 0)
  let dupAttach ← eIO (Runtime.SharedWake.attach swDup)
  let target ← match dupAttach with
    | .attached reg => pure reg.target
    | .refused _ => throw (IO.userError "stream-mailbox-contract: strict owner attach refused")
  let mbDup ← eIO (Runtime.StreamMailbox.new (α := String) (β := Nat) 1)
  eIO (Runtime.StreamMailbox.attachOwner mbDup target)
  let dupRefused ← eIO (try
    Runtime.StreamMailbox.attachOwner mbDup target
    pure false
  catch _ => pure true)
  eIO (r.put "attachDuplicateRefused" (boolText dupRefused))
  eIO (Runtime.StreamMailbox.cancel mbDup)
  eIO (Runtime.SharedWake.close swDup)
  let obs ← observeOwnerWake e 1
  let acceptance :=
    obs.attachOk && obs.parked && obs.producerSubmitted == "submitted" && obs.ready
  eIO (r.put "ownerWakeAcceptance" (boolText acceptance))

private def runAP8 (r : Rec) : IO Unit := do
  runPhase (ap8SealActor r)
  runPhase (ap8ParkActor r)
  runPhase (ap8CancelActor r)
  runPhase (ap8FirstWinsActor r)
  runPhase (ap8WakeControlsActor r)

private def runScenario (id : String) : IO UInt32 := do
  match id with
  | "AP7" =>
      try
        let r ← Rec.new ap7Keys
        runAP7 r
        say (← r.line "record:streammailbox|case=AP7" ap7Keys)
        return 0
      catch err =>
        IO.eprintln s!"stream-mailbox-contract: SETUP ERROR: {errorText err}"
        return 2
  | "AP8" =>
      try
        let r ← Rec.new ap8Keys
        runAP8 r
        say (← r.line "record:streammailbox|case=AP8" ap8Keys)
        return 0
      catch err =>
        IO.eprintln s!"stream-mailbox-contract: SETUP ERROR: {errorText err}"
        return 2
  | _ =>
      IO.eprintln s!"usage: streamMailboxContract <AP7|AP8>"
      return 2

end StreamMailboxContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id] =>
      match id with
      | "AP7" | "AP8" => StreamMailboxContract.runScenario id
      | _ =>
          IO.eprintln s!"usage: streamMailboxContract <AP7|AP8>"
          return 2
  | _ =>
      IO.eprintln s!"usage: streamMailboxContract <AP7|AP8>"
      return 2
