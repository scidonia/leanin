module

import Std
import LeanIn

/-!
# Native sync stress — public Task.Sync operations only

Multi-carrier and off-carrier stress checks over the public `Task.Sync` API: bounded channel delivery under
concurrent producers and receivers, semaphore and mutex permit conservation, cancelled waiters across the
before-park/parked/wake-race paths, idempotent close with drain and parked-waiter settlement, and owner-stop
settlement. Fixtures use fresh executors and carriers, public contexts, recording push routes and
synchronized gates; no external service, clock or network is reached and watchdogs bound hangs only.
-/

namespace NativeSyncStress

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256
private abbrev Atomic := LeanIn.Task.Async
private abbrev Item := LeanIn.Task.Item
private abbrev Ctx := LeanIn.Task.Ctx
private abbrev Cancel := LeanIn.Task.Cancel
private abbrev Channel (α : Type) := LeanIn.Task.Sync.Channel α
private abbrev SendRes := LeanIn.Task.Sync.SendResult
private abbrev RecvRes (α : Type) := LeanIn.Task.Sync.RecvResult α
private abbrev Semaphore := LeanIn.Task.Sync.Semaphore
private abbrev Mutex := LeanIn.Task.Sync.Mutex

private def noPush : Item → BaseIO Unit := fun _ => pure ()

private def lift {α : Type} (act : IO α) : Atomic α := LeanIn.Task.Async.ofIO act

private def pubSendText : SendRes → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def pubRecvText {α : Type} (r : RecvRes α) : String :=
  match r with
  | .value _ => "value"
  | .empty => "empty"
  | .closed => "closed"

private def pubRecvTextNat (r : RecvRes Nat) : String :=
  match r with
  | .value v => s!"value:{v}"
  | .empty => "empty"
  | .closed => "closed"

private def pubRecvTextString (r : RecvRes String) : String :=
  match r with
  | .value v => s!"value:{v}"
  | .empty => "empty"
  | .closed => "closed"

private def listText (xs : List String) : String :=
  if xs.isEmpty then "none" else String.intercalate "," xs

private structure Event where
  state : Std.Mutex Bool
  cv : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private structure Counter where
  m : Std.Mutex Nat

private def Counter.new : IO Counter := do return { m := ← Std.Mutex.new 0 }
private def Counter.inc (c : Counter) : IO Unit := c.m.atomically do set ((← get) + 1)
private def Counter.value (c : Counter) : IO Nat := c.m.atomically do pure (← get)

private structure Countdown where
  left : Std.Mutex Nat
  done : Event

private def Countdown.new (n : Nat) : IO Countdown := do
  return { left := ← Std.Mutex.new n, done := ← Event.new }

private def Countdown.one (c : Countdown) : IO Unit := do
  let last ← c.left.atomically do
    let v ← get
    set (v - 1)
    return v == 1
  if last then Event.signal c.done

private structure DoneLog where
  m : Std.Mutex (List String)

private def DoneLog.new : IO DoneLog := do return { m := ← Std.Mutex.new ([] : List String) }
private def DoneLog.add (d : DoneLog) (s : String) : IO Unit :=
  d.m.atomically do modify (fun xs => xs ++ [s])
private def DoneLog.entries (d : DoneLog) : IO (List String) := d.m.atomically do pure (← get)

private structure Stats where
  m : Std.Mutex (List String)

private def Stats.new : IO Stats := do return { m := ← Std.Mutex.new ([] : List String) }
private def Stats.add (s : Stats) (entry : String) : IO Unit :=
  s.m.atomically do modify (fun xs => xs ++ [entry])
private def Stats.entries (s : Stats) : IO (List String) := s.m.atomically do pure (← get)

private structure ValueLog where
  m : Std.Mutex (List Nat)

private def ValueLog.new : IO ValueLog := do return { m := ← Std.Mutex.new ([] : List Nat) }
private def ValueLog.add (v : ValueLog) (x : Nat) : IO Unit :=
  v.m.atomically do modify (fun xs => x :: xs)
private def ValueLog.entries (v : ValueLog) : IO (List Nat) := v.m.atomically do pure (← get)

private structure PermStats where
  m : Std.Mutex (Nat × Nat × Nat)

private def PermStats.new : IO PermStats := do
  return { m := ← Std.Mutex.new (0, 0, 0) }

private def PermStats.enter (p : PermStats) : IO Unit :=
  p.m.atomically do
    let (active, mx, total) ← get
    let a := active + 1
    set (a, Nat.max mx a, total + 1)

private def PermStats.leave (p : PermStats) : IO Unit :=
  p.m.atomically do
    let (active, mx, total) ← get
    set (active - 1, mx, total)

private def PermStats.read (p : PermStats) : IO (Nat × Nat × Nat) :=
  p.m.atomically do pure (← get)

private structure RouteLog where
  m : Std.Mutex (List Item)

private def RouteLog.new : IO RouteLog := do return { m := ← Std.Mutex.new ([] : List Item) }
private def RouteLog.push (log : RouteLog) : Item → BaseIO Unit :=
  fun it => log.m.atomically do modify (fun xs => xs ++ [it])
private def RouteLog.count (log : RouteLog) : IO Nat := log.m.atomically do pure (← get).length
private def RouteLog.take (log : RouteLog) : IO (List Item) :=
  log.m.atomically do
    let xs ← get
    set ([] : List Item)
    pure xs

private def fireItems (xs : List Item) : IO Unit := do
  for it in xs do it.fire

private def actorItem {α : Type} (cancel : Cancel) (e : Ex) (a : Atomic α)
    (done : α → Ctx → IO Unit) : Item :=
  LeanIn.Task.Item.ofIndexed (some cancel) (fun i => LeanIn.Runtime.fired cancel e a done i)

private def actionItem (act : IO Unit) : Item := LeanIn.Task.Item.ofAction act

-- Channel pressure: concurrent producers and receivers, no lost or duplicated delivery -----------------

private partial def producerLoop (ch : Channel Nat) (next count : Nat) (fail : Stats) : Atomic Unit := do
  if count == 0 then pure ()
  else do
    let r ← LeanIn.Task.Sync.Channel.send ch next
    match r with
    | .sent => producerLoop ch (next + 1) (count - 1) fail
    | .closed => do
        let _ ← lift (fail.add "send:closed")
        pure ()
    | .full => do
        let _ ← lift (fail.add "send:full")
        pure ()

private partial def receiverLoop (ch : Channel Nat) (vals : ValueLog) (fail : Stats) : Atomic Unit := do
  let r ← LeanIn.Task.Sync.Channel.recv ch
  match r with
  | .value v => do
      let _ ← lift (vals.add v)
      receiverLoop ch vals fail
  | .closed => pure ()
  | .empty => do
      let _ ← lift (fail.add "recv:empty")
      pure ()

private def phaseChannelPressure : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 4
  let carriers ← LeanIn.Runtime.startCarriers e 4
  try
    let ch ← LeanIn.Task.Sync.Channel.new Nat 4
    let vals ← ValueLog.new
    let fail ← Stats.new
    let prodDone ← Countdown.new 2
    let recvDone ← Countdown.new 2
    let c0 ← LeanIn.Task.Cancel.new
    let c1 ← LeanIn.Task.Cancel.new
    let c2 ← LeanIn.Task.Cancel.new
    let c3 ← LeanIn.Task.Cancel.new
    e.pushPinnedRaw 0 (actorItem c0 e (producerLoop ch 0 60 fail)
      (fun _ _ => Countdown.one prodDone))
    e.pushPinnedRaw 1 (actorItem c1 e (producerLoop ch 1000 60 fail)
      (fun _ _ => Countdown.one prodDone))
    e.pushPinnedRaw 2 (actorItem c2 e (receiverLoop ch vals fail)
      (fun _ _ => Countdown.one recvDone))
    e.pushPinnedRaw 3 (actorItem c3 e (receiverLoop ch vals fail)
      (fun _ _ => Countdown.one recvDone))
    Event.wait prodDone.done
    LeanIn.Task.Sync.Channel.close ch
    LeanIn.Task.Sync.Channel.close ch
    Event.wait recvDone.done
    let received ← vals.entries
    let failures ← fail.entries
    let expected : List Nat := (List.range 60) ++ ((List.range 60).map (fun i => 1000 + i))
    let badExpected := expected.filter (fun v => (received.filter (fun x => x == v)).length != 1) |>.length
    let extra := received.filter (fun x => !(expected.contains x)) |>.length
    say (s!"stress|case=channelPressure|receivedCount={received.length}" ++
      s!"|expectedCount={expected.length}|badExpected={badExpected}|extra={extra}" ++
      s!"|failures={listText failures}|closeCalls=2|done=1")
  finally
    carriers.stop
    carriers.join

-- Semaphore permit conservation under concurrent holders ----------------------------------------------

private partial def semWorker (sem : Semaphore) (stats : PermStats) (iterations : Nat) : Atomic Unit := do
  if iterations == 0 then pure ()
  else do
    let _ ← LeanIn.Task.Sync.Semaphore.acquire sem
    let _ ← lift (stats.enter)
    let _ ← lift (stats.leave)
    let push ← LeanIn.Task.Async.push
    let _ ← lift (LeanIn.Task.Sync.Semaphore.release sem push)
    semWorker sem stats (iterations - 1)

private def phaseSemaphorePermits : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 4
  let carriers ← LeanIn.Runtime.startCarriers e 4
  try
    let sem ← LeanIn.Task.Sync.Semaphore.new 2
    let stats ← PermStats.new
    let doneCd ← Countdown.new 4
    let c0 ← LeanIn.Task.Cancel.new
    let c1 ← LeanIn.Task.Cancel.new
    let c2 ← LeanIn.Task.Cancel.new
    let c3 ← LeanIn.Task.Cancel.new
    e.pushPinnedRaw 0 (actorItem c0 e (semWorker sem stats 40)
      (fun _ _ => Countdown.one doneCd))
    e.pushPinnedRaw 1 (actorItem c1 e (semWorker sem stats 40)
      (fun _ _ => Countdown.one doneCd))
    e.pushPinnedRaw 2 (actorItem c2 e (semWorker sem stats 40)
      (fun _ _ => Countdown.one doneCd))
    e.pushPinnedRaw 3 (actorItem c3 e (semWorker sem stats 40)
      (fun _ _ => Countdown.one doneCd))
    Event.wait doneCd.done
    let (active, mx, total) ← stats.read
    let a1 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    let a2 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    let a3 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    if a1 then LeanIn.Task.Sync.Semaphore.release sem noPush
    if a2 then LeanIn.Task.Sync.Semaphore.release sem noPush
    say (s!"stress|case=semaphorePermits|active={active}|maxActive={mx}" ++
      s!"|total={total}|acquire1={if a1 then 1 else 0}" ++
      s!"|acquire2={if a2 then 1 else 0}|acquire3={if a3 then 1 else 0}|done=1")
  finally
    carriers.stop
    carriers.join

-- Mutex single-holder conservation under concurrent holders -------------------------------------------

private partial def mutexWorker (m : Mutex) (stats : PermStats) (iterations : Nat) : Atomic Unit := do
  if iterations == 0 then pure ()
  else do
    let _ ← LeanIn.Task.Sync.Mutex.lock m
    let _ ← lift (stats.enter)
    let _ ← lift (stats.leave)
    let push ← LeanIn.Task.Async.push
    let _ ← lift (LeanIn.Task.Sync.Mutex.unlock m push)
    mutexWorker m stats (iterations - 1)

private def phaseMutexOwnership : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 4
  let carriers ← LeanIn.Runtime.startCarriers e 4
  try
    let m ← LeanIn.Task.Sync.Mutex.new
    let stats ← PermStats.new
    let doneCd ← Countdown.new 4
    let c0 ← LeanIn.Task.Cancel.new
    let c1 ← LeanIn.Task.Cancel.new
    let c2 ← LeanIn.Task.Cancel.new
    let c3 ← LeanIn.Task.Cancel.new
    e.pushPinnedRaw 0 (actorItem c0 e (mutexWorker m stats 40)
      (fun _ _ => Countdown.one doneCd))
    e.pushPinnedRaw 1 (actorItem c1 e (mutexWorker m stats 40)
      (fun _ _ => Countdown.one doneCd))
    e.pushPinnedRaw 2 (actorItem c2 e (mutexWorker m stats 40)
      (fun _ _ => Countdown.one doneCd))
    e.pushPinnedRaw 3 (actorItem c3 e (mutexWorker m stats 40)
      (fun _ _ => Countdown.one doneCd))
    Event.wait doneCd.done
    let (active, mx, total) ← stats.read
    let t1 ← LeanIn.Task.Sync.Mutex.tryLock m
    let t2 ← LeanIn.Task.Sync.Mutex.tryLock m
    if t1 then LeanIn.Task.Sync.Mutex.unlock m noPush
    say (s!"stress|case=mutexOwnership|active={active}|maxActive={mx}" ++
      s!"|total={total}|tryLock1={if t1 then 1 else 0}" ++
      s!"|tryLock2={if t2 then 1 else 0}|done=1")
  finally
    carriers.stop
    carriers.join

-- Cancelled waiters consume nothing across before-park, parked and wake-race paths --------------------

private structure CancelObs where
  stepDone : Nat
  doneAfter : Nat
  permitTaken : Nat
  secondAcquire : Nat
  wakerCount : Nat

private def cancelRound (mode : Nat) : IO CancelObs := do
  let sem ← LeanIn.Task.Sync.Semaphore.new 0
  let token ← LeanIn.Task.Cancel.new
  let count ← Counter.new
  let doneLog ← DoneLog.new
  let waiterLog ← RouteLog.new
  let wakerLog ← RouteLog.new
  let ctx : Ctx := LeanIn.Task.Ctx.unbound token waiterLog.push
  let done : Unit → Ctx → IO Unit := fun _ _ => do
    count.inc
    doneLog.add "acquired"
  if mode == 0 then token.cancel
  (LeanIn.Task.Sync.Semaphore.acquire sem).step done ctx
  let stepDone ← count.value
  if mode == 1 then token.cancel
  if mode == 2 then
    LeanIn.Task.Sync.Semaphore.release sem wakerLog.push
  else
    LeanIn.Task.Sync.Semaphore.release sem wakerLog.push
  let wakerCount ← wakerLog.count
  let items ← wakerLog.take
  if mode == 2 then token.cancel
  fireItems items
  let doneAfter ← count.value
  let take1 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
  let take2 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
  pure { stepDone := stepDone, doneAfter := doneAfter,
         permitTaken := if take1 then 1 else 0,
         secondAcquire := if take2 then 1 else 0,
         wakerCount := wakerCount }

private partial def runCancelRounds (mode rounds : Nat) (stepT doneT takenT secondT wakerT : Nat) :
    IO (Nat × Nat × Nat × Nat × Nat) := do
  if rounds == 0 then
    pure (stepT, doneT, takenT, secondT, wakerT)
  else do
    let o ← cancelRound mode
    runCancelRounds mode (rounds - 1) (stepT + o.stepDone) (doneT + o.doneAfter)
      (takenT + o.permitTaken) (secondT + o.secondAcquire) (wakerT + o.wakerCount)

private def phaseCancellation : IO Unit := do
  let (beforeStep, beforeDone, beforeTaken, beforeSecond, beforeWaker) ←
    runCancelRounds 0 8 0 0 0 0 0
  let (parkedStep, parkedDone, parkedTaken, parkedSecond, parkedWaker) ←
    runCancelRounds 1 8 0 0 0 0 0
  let (raceStep, raceDone, raceTaken, raceSecond, raceWaker) ←
    runCancelRounds 2 8 0 0 0 0 0
  say (s!"stress|case=cancellation|beforeParkRounds=8" ++
    s!"|beforeParkStepDone={beforeStep}|beforeParkDone={beforeDone}" ++
    s!"|beforeParkTaken={beforeTaken}|beforeParkSecond={beforeSecond}" ++
    s!"|beforeParkWaker={beforeWaker}" ++
    s!"|parkedRounds=8|parkedStepDone={parkedStep}|parkedDone={parkedDone}" ++
    s!"|parkedTaken={parkedTaken}|parkedSecond={parkedSecond}" ++
    s!"|parkedWaker={parkedWaker}" ++
    s!"|wakeRaceRounds=8|wakeRaceStepDone={raceStep}|wakeRaceDone={raceDone}" ++
    s!"|wakeRaceTaken={raceTaken}|wakeRaceSecond={raceSecond}" ++
    s!"|wakeRaceWaker={raceWaker}|done=1")

-- Close: idempotent, drains buffered values and settles parked waiters ---------------------------------

private partial def drainNatTry (ch : Channel Nat) (acc : List Nat) : IO (List Nat × String) := do
  let r ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  match r with
  | .value v => drainNatTry ch (v :: acc)
  | .empty => pure (acc.reverse, "empty")
  | .closed => pure (acc.reverse, "closed")

private def natListText (xs : List Nat) : String :=
  String.intercalate "," (xs.map toString)

private def phaseCloseDrain : IO Unit := do
  let ch ← LeanIn.Task.Sync.Channel.new Nat 4
  let _ ← LeanIn.Task.Sync.Channel.trySend ch 1 noPush
  let _ ← LeanIn.Task.Sync.Channel.trySend ch 2 noPush
  let _ ← LeanIn.Task.Sync.Channel.trySend ch 3 noPush
  LeanIn.Task.Sync.Channel.close ch
  LeanIn.Task.Sync.Channel.close ch
  let late ← LeanIn.Task.Sync.Channel.trySend ch 4 noPush
  let (vals, terminal) ← drainNatTry ch []
  let extra ← LeanIn.Task.Sync.Channel.tryRecv ch noPush

  let chR ← LeanIn.Task.Sync.Channel.new String 1
  let tokenR ← LeanIn.Task.Cancel.new
  let recvLog ← RouteLog.new
  let recvDoneLog ← DoneLog.new
  let recvDone : RecvRes String → Ctx → IO Unit := fun r _ => recvDoneLog.add (pubRecvTextString r)
  (LeanIn.Task.Sync.Channel.recv chR).step recvDone
    (LeanIn.Task.Ctx.unbound tokenR recvLog.push)
  let chS ← LeanIn.Task.Sync.Channel.new String 1
  let seedRes ← LeanIn.Task.Sync.Channel.trySend chS "seed" noPush
  let tokenS ← LeanIn.Task.Cancel.new
  let sendLog ← RouteLog.new
  let sendDoneLog ← DoneLog.new
  let sendDone : SendRes → Ctx → IO Unit := fun r _ => sendDoneLog.add (pubSendText r)
  (LeanIn.Task.Sync.Channel.send chS "late").step sendDone
    (LeanIn.Task.Ctx.unbound tokenS sendLog.push)
  let recvBeforeClose ← recvDoneLog.entries
  let sendBeforeClose ← sendDoneLog.entries
  LeanIn.Task.Sync.Channel.close chR
  LeanIn.Task.Sync.Channel.close chR
  LeanIn.Task.Sync.Channel.close chS
  LeanIn.Task.Sync.Channel.close chS
  let recvRoute ← recvLog.count
  let sendRoute ← sendLog.count
  let recvBeforeFire ← recvDoneLog.entries
  let sendBeforeFire ← sendDoneLog.entries
  let recvItems ← recvLog.take
  let sendItems ← sendLog.take
  fireItems recvItems
  fireItems sendItems
  let recvAfter ← recvDoneLog.entries
  let sendAfter ← sendDoneLog.entries
  let buffered1 ← LeanIn.Task.Sync.Channel.tryRecv chS noPush
  let buffered2 ← LeanIn.Task.Sync.Channel.tryRecv chS noPush
  say (s!"stress|case=closeDrain|drain={natListText vals}|terminal={terminal}" ++
    s!"|lateSend={pubSendText late}|extraRecv={pubRecvTextNat extra}" ++
    s!"|receiverBeforeClose={listText recvBeforeClose}" ++
    s!"|senderBeforeClose={listText sendBeforeClose}" ++
    s!"|receiverRoute={recvRoute}|senderRoute={sendRoute}" ++
    s!"|receiverBeforeFire={listText recvBeforeFire}" ++
    s!"|senderBeforeFire={listText sendBeforeFire}" ++
    s!"|receiverAfter={listText recvAfter}|senderAfter={listText sendAfter}" ++
    s!"|senderSeed={pubSendText seedRes}|buffered1={pubRecvTextString buffered1}" ++
    s!"|buffered2={pubRecvTextString buffered2}|done=1")

-- Owner stop settles every parked waiter exactly once -------------------------------------------------

private def phaseOwnerStop : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriersFrom e 1 1
  let mut joined := false
  try
    let doneLog ← DoneLog.new
    let waits ← Countdown.new 5
    let parkedBarrier ← Event.new
    let holdRelease ← Event.new
    let pushShared := LeanIn.Runtime.sharedPush e
    let doneRecv (label : String) (counter : Counter) : RecvRes String → Ctx → IO Unit :=
      fun r _ => do
        counter.inc
        doneLog.add s!"{label}:{pubRecvTextString r}"
        Countdown.one waits
    let doneSend (label : String) (counter : Counter) : SendRes → Ctx → IO Unit :=
      fun r _ => do
        counter.inc
        doneLog.add s!"{label}:{pubSendText r}"
        Countdown.one waits

    let chAccepted ← LeanIn.Task.Sync.Channel.new String 1
    let chRecv1 ← LeanIn.Task.Sync.Channel.new String 1
    let chRecv2 ← LeanIn.Task.Sync.Channel.new String 1
    let chSend1 ← LeanIn.Task.Sync.Channel.new String 1
    let chSend2 ← LeanIn.Task.Sync.Channel.new String 1
    let _ ← LeanIn.Task.Sync.Channel.trySend chSend1 "seed1" noPush
    let _ ← LeanIn.Task.Sync.Channel.trySend chSend2 "seed2" noPush
    let cAcc ← LeanIn.Task.Cancel.new
    let cRecv1 ← LeanIn.Task.Cancel.new
    let cRecv2 ← LeanIn.Task.Cancel.new
    let cSend1 ← LeanIn.Task.Cancel.new
    let cSend2 ← LeanIn.Task.Cancel.new
    let nAcc ← Counter.new
    let nRecv1 ← Counter.new
    let nRecv2 ← Counter.new
    let nSend1 ← Counter.new
    let nSend2 ← Counter.new
    e.pushPinnedRaw 1 (actorItem cAcc e (LeanIn.Task.Sync.Channel.recv chAccepted)
      (doneRecv "acceptedRecv" nAcc))
    e.pushPinnedRaw 1 (actorItem cRecv1 e (LeanIn.Task.Sync.Channel.recv chRecv1)
      (doneRecv "closedRecv1" nRecv1))
    e.pushPinnedRaw 1 (actorItem cRecv2 e (LeanIn.Task.Sync.Channel.recv chRecv2)
      (doneRecv "closedRecv2" nRecv2))
    e.pushPinnedRaw 1 (actorItem cSend1 e (LeanIn.Task.Sync.Channel.send chSend1 "blocked1")
      (doneSend "closedSend1" nSend1))
    e.pushPinnedRaw 1 (actorItem cSend2 e (LeanIn.Task.Sync.Channel.send chSend2 "blocked2")
      (doneSend "closedSend2" nSend2))
    e.pushPinnedRaw 1 (actionItem (do
      Event.signal parkedBarrier
      Event.wait holdRelease))
    Event.wait parkedBarrier
    let acceptedSend ← LeanIn.Task.Sync.Channel.trySend chAccepted "accepted" pushShared
    e.stop
    Event.signal holdRelease
    Event.wait waits.done
    carriers.join
    joined := true
    let entries ← doneLog.entries
    let cAccV ← nAcc.value
    let cRecv1V ← nRecv1.value
    let cRecv2V ← nRecv2.value
    let cSend1V ← nSend1.value
    let cSend2V ← nSend2.value
    say (s!"stress|case=ownerStop|acceptedSend={pubSendText acceptedSend}" ++
      s!"|entriesCount={entries.length}|entries={listText entries}" ++
      s!"|acceptedCount={cAccV}|recv1Count={cRecv1V}|recv2Count={cRecv2V}" ++
      s!"|send1Count={cSend1V}|send2Count={cSend2V}|done=1")
  finally
    if !joined then
      carriers.stop
      carriers.join

public def main : IO UInt32 := do
  try
    phaseChannelPressure
    phaseSemaphorePermits
    phaseMutexOwnership
    phaseCancellation
    phaseCloseDrain
    phaseOwnerStop
    return 0
  catch err =>
    IO.eprintln s!"native-sync stress setup failure: {err}"
    return 2

end NativeSyncStress

public def main : IO UInt32 := NativeSyncStress.main
