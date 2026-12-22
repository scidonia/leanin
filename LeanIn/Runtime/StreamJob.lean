module

public import Std
public import LeanIn.Task.Basic
public import LeanIn.Sched.Executor
public import LeanIn.Runtime.LaneHandoff.Core
public import LeanIn.Runtime.LaneHandoff.Mpsc
public import Std.Sync.Mutex

public section
/-!
# Bounded native stream-job queue

`StreamJob α` is a bounded single-producer/single-owner stream-job queue for the fixed topology of one
long-lived streaming source producer feeding one owner-lane consumer. The bounded FIFO ring lives in the
native `c/stream_job.c` coordinator over the HCORE `LaneHandoff.SlotTable` slot-ownership substrate. The
public type is opaque behind a private implementation, so no eliminator reaches the native shell, the wake
route, or any waiter state.

**Capacity and backpressure.** Capacity is fixed and positive and counts accepted-but-unsettled items: every
accepted submission occupies one permit until the owner settles it, so a taken batch still occupies capacity
while it is in flight. `takeBatch` moves up to `max` queued items out in FIFO order without extra reference
counting and charges them to `inFlight`; `settle` subtracts the clamped in-flight count from both `inFlight`
and the accepted count, releasing the same number of permits, and returns the remaining in-flight count.
`takeBatch` itself releases no permit and wakes no producer.

**Ownership.** A borrowed `tryPush` marks a non-scalar payload multi-threaded before admission, retains it
exactly once on acceptance, and leaves the caller's reference untouched on every refusal. `takeBatch` moves
the accepted references into its FIFO list without extra counting. Explicit `cancel`/`destroy` and the shell
finalizer release residual queued payloads exactly once outside the coordinator mutex; a destroy that
overlaps an active batch reservation defers its drain until the reservation completes, so reserved items
stay with the owner.

**Owner handoff and waiters.** `awaitOwner` requires an attached strict owner wake route (`attachOwner`
stores only `ownerPush` and discards the shared fallback) and parks at most one owner waiter. A publication,
seal, or destroy that consumes the native arm bit pushes exactly one wake item through the stored strict
route; a refused owner push is counted and never falls back to shared execution. At most one producer
computation may park on a full queue; a second returns `.busy`. A parked producer is woken after `settle`
releases capacity, or after `close`/`cancel` so it rechecks and returns `.closed` without enqueueing.

**FFI representation.** The native shell is an external Lean object whose class registers a non-null
`foreach` reporting the child `SlotTable` and whose shell is marked multi-threaded at creation. `new` uses
Lean's IO-result envelope and the other private FFI operations publish `BaseIO` results. `UInt64` results
are native scalars, nullary outcome inductives are unboxed tags, and `BatchOutcome` is boxed with scalar tags
for its nullary constructors. No operation returns NULL.
-/

namespace LeanIn.Runtime

namespace StreamJob

/-- Producer submission outcome: accepted, bounded-full, closed/sealed/cancelled, or a second parked producer
refused. -/
inductive PushOutcome where
  | pushed
  | full
  | closed
  | busy
deriving Inhabited, BEq, Repr

/-- Owner await outcome: work is queued, graceful close with no queued work, cancelled/closed, or a second
waiter refused. -/
inductive OwnerReady where
  | work
  | sealed
  | closed
  | busy
deriving Inhabited, BEq, Repr

/-- The native coordinator shell. Its C object owns the child `SlotTable` reference and the coordinator
mutex/state; this Lean type has no constructor or projection. -/
private opaque Native : Type

@[extern "np_stream_job_new"] private opaque nativeNew
  (capacity : UInt64) (slots : @& LaneHandoff.SlotTable) : IO Native

@[extern "np_stream_job_offer"] private opaque offerRaw {α : Type}
  (q : @& Native) (item : @& α) : BaseIO UInt64

@[extern "np_stream_job_take_batch"] private opaque takeBatchRaw {α : Type}
  (q : @& Native) (max : UInt64) : BaseIO (LaneHandoff.BatchOutcome α)

@[extern "np_stream_job_settle"] private opaque settleRaw
  (q : @& Native) (count : UInt64) : BaseIO UInt64

@[extern "np_stream_job_arm"] private opaque armRaw
  (q : @& Native) : BaseIO UInt64

@[extern "np_stream_job_disarm"] private opaque disarmRaw
  (q : @& Native) : BaseIO Unit

@[extern "np_stream_job_seal"] private opaque sealRaw
  (q : @& Native) : BaseIO UInt64

@[extern "np_stream_job_destroy"] private opaque destroyRaw
  (q : @& Native) : BaseIO UInt64

@[extern "np_stream_job_producer_arm"] private opaque producerArmRaw
  (q : @& Native) : BaseIO UInt64

@[extern "np_stream_job_producer_disarm"] private opaque producerDisarmRaw
  (q : @& Native) : BaseIO Unit

@[extern "np_stream_job_take_producer_wake"] private opaque takeProducerWakeRaw
  (q : @& Native) : BaseIO UInt64

@[extern "np_stream_job_phase"] private opaque phaseRaw
  (q : @& Native) : BaseIO UInt64

@[extern "np_stream_job_count"] private opaque countRaw
  (q : @& Native) : BaseIO UInt64

/-- A parked owner await: its fresh `Join` cell, the registering owner context, and its owner-stop and
cancellation registrations. -/
private structure OwnerWaiter where
  wake : LeanIn.Task.Join Unit
  ctx : LeanIn.Task.Ctx
  stopCap : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item) := none
  stopId : Option Nat := none
  watchId : Option Nat := none

/-- A parked producer: its fresh `Join` cell, the registering context whose captured route delivers the
retry, and its cancellation/owner-stop registrations. -/
private structure ProducerWaiter where
  wake : LeanIn.Task.Join Unit
  ctx : LeanIn.Task.Ctx
  stopCap : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item) := none
  stopId : Option Nat := none
  watchId : Option Nat := none

/-- The attached strict owner route, the durable pending bit, the refusal count, and at most one parked owner
waiter. `push` is the only part of the attached `WakeTarget` stored; its shared fallback is discarded. -/
private structure OwnerState where
  push : Option (LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission) := none
  pending : Bool := false
  refused : Nat := 0
  waiter : Option OwnerWaiter := none

/-- At most one parked producer waiter. -/
private structure ProducerState where
  waiter : Option ProducerWaiter := none

/-- The private implementation record: the native coordinator shell plus the two waiter-state mutexes and the
owner wake state. -/
private structure StreamJobImpl (α : Type) where
  native : Native
  owner : Std.Mutex OwnerState
  producer : Std.Mutex ProducerState

/-- The private spec: the public type's representation and its conversions to/from the implementation. -/
private structure StreamJobSpec (α : Type) where
  ty : Type
  ofImpl : StreamJobImpl α → ty
  toImpl : ty → StreamJobImpl α

private def streamJobSpecImpl (α : Type) : StreamJobSpec α where
  ty := StreamJobImpl α
  ofImpl := id
  toImpl := id

private opaque streamJobSpec (α : Type) : StreamJobSpec α := streamJobSpecImpl α

end StreamJob

/-- **A bounded stream-job queue.** A value of this type is opaque: its native coordinator shell, attached
owner route, and waiter state are private, so a holder can submit, take, settle and observe the queue but
cannot construct one, read its fields or pattern-match on it. -/
def StreamJob (α : Type) : Type := (StreamJob.streamJobSpec α).ty

namespace StreamJob

private def ofImpl {α : Type} (i : StreamJobImpl α) : StreamJob α :=
  (streamJobSpec α).ofImpl i

private def toImpl {α : Type} (q : StreamJob α) : StreamJobImpl α :=
  (streamJobSpec α).toImpl q

private def natToUInt64 (n : Nat) : UInt64 :=
  if n > 18446744073709551615 then 18446744073709551615 else n.toUInt64

private def offerOnce {α : Type} (q : @& Native) (item : @& α) :
    BaseIO (PushOutcome × Bool) := do
  let r ← offerRaw q item
  let tag : UInt64 := r &&& 3
  let outcome :=
    if tag == 0 then PushOutcome.pushed
    else if tag == 1 then PushOutcome.full
    else PushOutcome.closed
  return (outcome, (r &&& 4) != 0)

/-- Commit one settlement on the same arbitration `Task.Sync.Channel` uses: the current firing identity alone
decides owner-origin versus foreign delivery, and a caller with no step context is foreign. -/
private def commitSettlement (stepCtx : Option LeanIn.Task.Ctx)
    (cap : LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item) (id : Nat)
    (it : LeanIn.Task.Item) : BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
  match stepCtx with
  | some ctx => do
      match ← LeanIn.Task.Ctx.matchesCurrentOwnerStop ctx cap with
      | some true => LeanIn.Sched.Executor.OwnerStop.commitOwner cap id it
      | some false => LeanIn.Sched.Executor.OwnerStop.commit cap id it
      | none => LeanIn.Sched.Executor.OwnerStop.commit cap id it
  | none => LeanIn.Sched.Executor.OwnerStop.commit cap id it

/-- Unwatch one waiter's cancellation registration, when it registered one. -/
private def unwatchWaiter (ctx : LeanIn.Task.Ctx) : Option Nat → IO Unit
  | some id => LeanIn.Task.Cancel.unwatch ctx.cancel id
  | none => pure ()

/-- Retire one waiter's owner-stop registration, when it registered one. -/
private def retireStopWaiter
    (stopCap : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item))
    (stopId : Option Nat) : IO Unit :=
  match stopCap, stopId with
  | some cap, some id => LeanIn.Sched.Executor.OwnerStop.cancel cap id
  | _, _ => pure ()

/-- Take and clear the single owner waiter matching `pred`, returning it if it was present. -/
private def takeOwnerWaiterWhere {α : Type} (impl : StreamJobImpl α)
    (pred : OwnerWaiter → Bool) : IO (Option OwnerWaiter) :=
  impl.owner.atomically do
    let s ← get
    match s.waiter with
    | some w =>
        if pred w then
          set { s with waiter := none }
          return some w
        else
          return none
    | none => return none

/-- Take the single producer waiter matching `pred`, returning it if it was present. A waiter removed without
a wake disarms the native producer wake bit under the producer lock, so no stale arm remains. -/
private def takeProducerWaiterWhere {α : Type} (impl : StreamJobImpl α)
    (pred : ProducerWaiter → Bool) : IO (Option ProducerWaiter) :=
  impl.producer.atomically do
    let st ← get
    match st.waiter with
    | some w =>
        if pred w then
          set { st with waiter := none }
          let _ ← liftM (producerDisarmRaw impl.native)
          return some w
        else
          return none
    | none => return none

/-- Remove one owner waiter registration by its cancellation watch id and token identity, retiring its
owner-stop registration outside the state lock. -/
private def removeOwnerWaiterByWatch {α : Type} (impl : StreamJobImpl α)
    (token : LeanIn.Task.Cancel) (watchId : Nat) : IO Unit := do
  let removed ← takeOwnerWaiterWhere impl fun w =>
    w.watchId == some watchId &&
      LeanIn.Task.Cancel.id w.ctx.cancel == LeanIn.Task.Cancel.id token
  match removed with
  | some w => retireStopWaiter w.stopCap w.stopId
  | none => pure ()

/-- Remove one owner waiter registration by its owner-stop registration number, unwatching its cancellation
registration outside the state lock (the stop already owns settlement). -/
private def removeOwnerWaiterByStopId {α : Type} (impl : StreamJobImpl α)
    (stopId : Nat) : IO Unit := do
  let removed ← takeOwnerWaiterWhere impl fun w => w.stopId == some stopId
  match removed with
  | some w => unwatchWaiter w.ctx w.watchId
  | none => pure ()

/-- The owner wait-state lock barrier a stop settlement takes before running its public continuation. -/
private def ownerBarrier {α : Type} (impl : StreamJobImpl α) : IO Unit :=
  impl.owner.atomically (pure ())

/-- Remove one producer waiter registration by its cancellation watch id and token identity, retiring its
owner-stop registration outside the state lock. -/
private def removeProducerWaiterByWatch {α : Type} (impl : StreamJobImpl α)
    (token : LeanIn.Task.Cancel) (watchId : Nat) : IO Unit := do
  let removed ← takeProducerWaiterWhere impl fun w =>
    w.watchId == some watchId &&
      LeanIn.Task.Cancel.id w.ctx.cancel == LeanIn.Task.Cancel.id token
  match removed with
  | some w => retireStopWaiter w.stopCap w.stopId
  | none => pure ()

/-- Remove one producer waiter registration by its owner-stop registration number, unwatching its
cancellation registration outside the state lock. -/
private def removeProducerWaiterByStopId {α : Type} (impl : StreamJobImpl α)
    (stopId : Nat) : IO Unit := do
  let removed ← takeProducerWaiterWhere impl fun w => w.stopId == some stopId
  match removed with
  | some w => unwatchWaiter w.ctx w.watchId
  | none => pure ()

/-- The producer wait-state lock barrier a stop settlement takes before running its public continuation. -/
private def producerBarrier {α : Type} (impl : StreamJobImpl α) : IO Unit :=
  impl.producer.atomically (pure ())

/-- The owner wake item's action. It runs on the recorded owner lane: it sets the durable pending bit, takes
the single parked owner waiter, and resolves it through its owner-stop commit or captured owner route, so the
continuation runs on the owner lane. An extra or stale wake only causes a recheck. -/
private def fireOwnerWake {α : Type} (impl : StreamJobImpl α) : IO Unit := do
  let w? ← impl.owner.atomically do
    let s ← get
    let w := s.waiter
    set { s with pending := true, waiter := none }
    return w
  match w? with
  | none => pure ()
  | some w =>
      unwatchWaiter w.ctx w.watchId
      let push : LeanIn.Task.Item → BaseIO Unit :=
        match w.stopCap, w.stopId with
        | some cap, some id =>
            fun it => do
              let _ ← LeanIn.Sched.Executor.OwnerStop.commit cap id it
              pure ()
        | _, _ => w.ctx.resume
      LeanIn.Task.Join.resolveFirst w.wake push ()

/-- Push exactly one wake item through the stored strict owner route, outside every lock. A refused owner
push increments the refusal count and never invokes the discarded fallback. -/
private def pushOwnerWake {α : Type} (impl : StreamJobImpl α) : BaseIO Unit := do
  let push? ← impl.owner.atomically do
    let s ← get
    return s.push
  match push? with
  | none => pure ()
  | some push =>
      let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (fireOwnerWake impl)
      match ← push item with
      | .accepted => pure ()
      | .refused =>
          impl.owner.atomically do
            modify fun s => { s with refused := s.refused + 1 }

/-- Resolve one taken producer waiter's retry through its owner-stop registration when it registered one, and
otherwise through its captured owner route, or its captured shared route when no owner was recorded. A refused
owner route drops nothing: the executor admitted no continuation, and no shared fallback is invoked. -/
private def resolveProducerWaiter (w : ProducerWaiter) : IO Unit := do
  unwatchWaiter w.ctx w.watchId
  let push : LeanIn.Task.Item → BaseIO Unit :=
    match w.stopCap, w.stopId with
    | some cap, some id =>
        fun it => do
          let _ ← LeanIn.Sched.Executor.OwnerStop.commit cap id it
          pure ()
    | _, _ =>
        match w.ctx.ownerWake? with
        | some route =>
            fun it => do
              match ← route it with
              | .accepted => pure ()
              | .refused => pure ()
        | none => w.ctx.resumeShared
  LeanIn.Task.Join.resolveFirst w.wake push ()

/-- Take and clear the single parked producer waiter under its mutex, then wake it outside the lock. -/
private def wakeProducer {α : Type} (impl : StreamJobImpl α) : IO Unit := do
  let w? ← impl.producer.atomically do
    let st ← get
    let w := st.waiter
    set { st with waiter := none }
    return w
  match w? with
  | none => pure ()
  | some w => resolveProducerWaiter w

/-- A parked producer's decision under the producer state lock. -/
private inductive PushDecision where
  | parked
  | cancelled
  | retry
  | resolved (outcome : PushOutcome) (wakeOwed : Bool)

/-- A blocking producer step. The owned value stays with the continuation across retries; only its borrow
enters each admission check, so a cancellation before admission enqueues nothing and an accepted value is
never retracted. On a full queue the step registers a waiter and its cancellation/owner-stop settlement, takes
the producer lock, checks cancellation, and performs the admitted recheck before inserting the single waiter
and parking. A second producer while one is parked returns `.busy` without enqueueing or retaining. -/
private partial def pushStep {α : Type} (impl : StreamJobImpl α) (item : α)
    (k : PushOutcome → LeanIn.Task.Ctx → IO Unit) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  let r ← offerOnce impl.native item
  match r.1 with
  | .pushed =>
      if r.2 then pushOwnerWake impl
      k .pushed ctx
  | .closed => k .closed ctx
  | .busy => k .busy ctx
  | .full =>
      let j ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      match ctx.ownerStop with
      | none =>
          let regRef ← IO.mkRef (none : Option Nat)
          let remove : IO Unit := do
            match ← regRef.get with
            | some id => removeProducerWaiterByWatch impl ctx.cancel id
            | none => pure ()
          match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
          | none => pure ()
          | some watchId =>
              regRef.set (some watchId)
              let decision ← impl.producer.atomically do
                let st ← get
                if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
                  return PushDecision.cancelled
                else
                  let (outcome, wakeOwed) ← liftM (offerOnce impl.native item)
                  match outcome with
                  | .pushed => return PushDecision.resolved .pushed wakeOwed
                  | .closed => return PushDecision.resolved .closed false
                  | .busy => return PushDecision.resolved .busy false
                  | .full =>
                      match st.waiter with
                      | some _ => return PushDecision.resolved .busy false
                      | none =>
                          if ctx.executorToken.isSome then
                            return PushDecision.resolved .closed false
                          else
                            let arm ← liftM (producerArmRaw impl.native)
                            if arm == 1 then
                              return PushDecision.retry
                            else
                              set { st with
                                waiter := some { wake := j, ctx := ctx, watchId := some watchId } }
                              return PushDecision.parked
              match decision with
              | .parked =>
                  LeanIn.Task.Join.onReady j ctx (fun () ctx' => pushStep impl item k ctx')
              | .cancelled =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  pure ()
              | .retry =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  pushStep impl item k ctx
              | .resolved outcome wakeOwed =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  if wakeOwed then pushOwnerWake impl
                  k outcome ctx
      | some cap =>
          let idCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
          let closedItem : LeanIn.Task.Item :=
            LeanIn.Task.Item.ofDeferred ctx fun ctx' => do
              match ← idCell.value? with
              | some id => removeProducerWaiterByStopId impl id
              | none => producerBarrier impl
              k .closed ctx'
          match ← LeanIn.Sched.Executor.OwnerStop.register cap closedItem with
          | none => k .closed ctx
          | some stopId =>
              let _ ← LeanIn.Task.Join.resolveFirst? idCell (fun _ => pure ()) stopId
              LeanIn.Task.Join.onReady j ctx (fun () ctx' => pushStep impl item k ctx')
              let regRef ← IO.mkRef (none : Option Nat)
              let remove : IO Unit := do
                match ← regRef.get with
                | some id => removeProducerWaiterByWatch impl ctx.cancel id
                | none => pure ()
              match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
              | none =>
                  LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                  pure ()
              | some watchId =>
                  regRef.set (some watchId)
                  let decision ← impl.producer.atomically do
                    let st ← get
                    if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
                      return PushDecision.cancelled
                    else
                      match st.waiter with
                      | some _ => return PushDecision.resolved .busy false
                      | none =>
                          let arm ← liftM (producerArmRaw impl.native)
                          if arm == 1 then
                            return PushDecision.retry
                          else
                            set { st with
                              waiter := some { wake := j, ctx := ctx, stopCap := some cap,
                                               stopId := some stopId, watchId := some watchId } }
                            return PushDecision.parked
                  match decision with
                  | .parked => pure ()
                  | .cancelled =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                      pure ()
                  | .resolved outcome wakeOwed =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                      if wakeOwed then pushOwnerWake impl
                      k outcome ctx
                  | .retry =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
                        let _ ← commitSettlement (some ctx) cap stopId it
                        pure ()
                      LeanIn.Task.Join.resolveFirst j push ()

/-- A parked owner-await decision under the owner state lock. `busy` records whether an existing parked
waiter was observed; the arm this call created is kept only when that existing waiter relies on it. -/
private inductive AwaitDecision where
  | parked
  | cancelled
  | pendingSeen
  | busy (hadWaiter : Bool)
  | resolved (result : OwnerReady)

/-- The owner await step. Requires an attached strict owner route, clears a durable pending bit and arms the
native wake bit, classifying a visible work/seal/close result inline. A fresh wait registers the single
owner waiter with cancellation and owner-stop settlement, rechecks pending and cancellation under the owner
lock, and parks until a publication or close consumes the arm and pushes one wake item through the strict
owner route. A second parked owner waiter returns `.busy`; a capability-less executor-token context refuses
`.closed` before parking. -/
private partial def awaitOwnerStep {α : Type} (impl : StreamJobImpl α)
    (k : OwnerReady → LeanIn.Task.Ctx → IO Unit) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  let attached ← impl.owner.atomically do
    let s ← get
    return s.push.isSome
  unless attached do
    throw (IO.userError
      "StreamJob.awaitOwner: no owner wake route is attached; call StreamJob.attachOwner first")
  let pending ← impl.owner.atomically do
    let s ← get
    if s.pending then
      set { s with pending := false }
      return true
    else
      return false
  if pending then
    disarmRaw impl.native
  let armStatus ← armRaw impl.native
  if armStatus == 1 then
    let ph ← phaseRaw impl.native
    if ph == 2 then
      k .closed ctx
    else
      let queued ← countRaw impl.native
      if queued > 0 then k .work ctx else k .sealed ctx
    return ()
  let j ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  match ctx.ownerStop with
  | none =>
      let regRef ← IO.mkRef (none : Option Nat)
      let remove : IO Unit := do
        match ← regRef.get with
        | some id => removeOwnerWaiterByWatch impl ctx.cancel id
        | none => pure ()
      match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
      | none =>
          disarmRaw impl.native
          pure ()
      | some watchId =>
          regRef.set (some watchId)
          let decision ← impl.owner.atomically do
            let s ← get
            if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
              return AwaitDecision.cancelled
            else if s.pending then
              set { s with pending := false }
              return AwaitDecision.pendingSeen
            else if s.waiter.isSome then
              return AwaitDecision.busy true
            else if ctx.executorToken.isSome then
              return AwaitDecision.resolved .closed
            else
              set { s with
                waiter := some { wake := j, ctx := ctx, watchId := some watchId } }
              return AwaitDecision.parked
          match decision with
          | .parked =>
              LeanIn.Task.Join.onReady j ctx (fun () ctx' => awaitOwnerStep impl k ctx')
          | .cancelled =>
              LeanIn.Task.Cancel.unwatch ctx.cancel watchId
              disarmRaw impl.native
              pure ()
          | .pendingSeen =>
              LeanIn.Task.Cancel.unwatch ctx.cancel watchId
              disarmRaw impl.native
              awaitOwnerStep impl k ctx
          | .busy hadWaiter =>
              LeanIn.Task.Cancel.unwatch ctx.cancel watchId
              if armStatus == 0 && !hadWaiter then disarmRaw impl.native
              k .busy ctx
          | .resolved result =>
              LeanIn.Task.Cancel.unwatch ctx.cancel watchId
              disarmRaw impl.native
              k result ctx
  | some cap =>
      let idCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
      let closedItem : LeanIn.Task.Item :=
        LeanIn.Task.Item.ofDeferred ctx fun ctx' => do
          match ← idCell.value? with
          | some id => removeOwnerWaiterByStopId impl id
          | none => ownerBarrier impl
          k .closed ctx'
      match ← LeanIn.Sched.Executor.OwnerStop.register cap closedItem with
      | none =>
          disarmRaw impl.native
          k .closed ctx
      | some stopId =>
          let _ ← LeanIn.Task.Join.resolveFirst? idCell (fun _ => pure ()) stopId
          LeanIn.Task.Join.onReady j ctx (fun () ctx' => awaitOwnerStep impl k ctx')
          let regRef ← IO.mkRef (none : Option Nat)
          let remove : IO Unit := do
            match ← regRef.get with
            | some id => removeOwnerWaiterByWatch impl ctx.cancel id
            | none => pure ()
          match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
          | none =>
              LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
              disarmRaw impl.native
              pure ()
          | some watchId =>
              regRef.set (some watchId)
              let decision ← impl.owner.atomically do
                let s ← get
                if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
                  return AwaitDecision.cancelled
                else if s.pending then
                  set { s with pending := false }
                  return AwaitDecision.pendingSeen
                else if s.waiter.isSome then
                  return AwaitDecision.busy true
                else
                  set { s with
                    waiter := some { wake := j, ctx := ctx, stopCap := some cap,
                                     stopId := some stopId, watchId := some watchId } }
                  return AwaitDecision.parked
              match decision with
              | .parked => pure ()
              | .cancelled =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                  disarmRaw impl.native
                  pure ()
              | .busy hadWaiter =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                  if armStatus == 0 && !hadWaiter then disarmRaw impl.native
                  k .busy ctx
              | .pendingSeen =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  disarmRaw impl.native
                  let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
                    let _ ← commitSettlement (some ctx) cap stopId it
                    pure ()
                  LeanIn.Task.Join.resolveFirst j push ()
              | .resolved result =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                  disarmRaw impl.native
                  k result ctx

/-- **Allocate an empty stream-job queue with the given fixed capacity.**

A capacity of zero or above `UInt64.max` is refused with a typed `IO.Error.userError` naming `StreamJob`
and the capacity, before any slot table or coordinator is allocated. The queue starts open with no accepted
items, no owner route attached, and no parked waiter.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new {α : Type} (capacity : Nat) : IO (StreamJob α) := do
  if capacity == 0 || capacity > 18446744073709551615 then
    throw (IO.userError
      s!"StreamJob: capacity must be between 1 and 18446744073709551615 (got {capacity})")
  let slots ← LaneHandoff.SlotTable.new (natToUInt64 capacity)
  let native ← nativeNew (natToUInt64 capacity) slots
  let owner ← Std.Mutex.new ({} : OwnerState)
  let producer ← Std.Mutex.new ({} : ProducerState)
  return ofImpl ⟨native, owner, producer⟩

/-- **Attach the strict owner wake route.** Stores only `target.ownerPush`; the target's shared fallback is
discarded and never invoked for owner wakes. A target with `ownerPush = none` or a duplicate attach is
refused with a typed `IO.Error.userError` naming the missing route or duplicate attach.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def attachOwner {α : Type} (q : StreamJob α) (target : LaneHandoff.WakeTarget) : IO Unit := do
  match target.ownerPush with
  | none =>
      throw (IO.userError
        "StreamJob.attachOwner: the wake target has no owner route (ownerPush = none); a shared fallback is never stored or invoked")
  | some push =>
      let accepted ← (toImpl q).owner.atomically do
        let s ← get
        match s.push with
        | some _ => return false
        | none =>
            set { s with push := some push }
            return true
      unless accepted do
        throw (IO.userError
          "StreamJob.attachOwner: an owner route is already attached (duplicate attach)")

/-- **Borrowed publication.** Publishes `item` without consuming the caller's reference. A non-scalar payload
is marked multi-threaded before admission; an accepted publication retains it exactly once and reports
`.pushed`, while `.full` and `.closed` retain and drop nothing. Capacity counts accepted-but-unsettled items.
When an accepted publication consumes the armed owner bit, exactly one owner wake item is pushed through the
stored strict route outside the coordinator mutex.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryPush {α : Type} (q : @& StreamJob α) (item : @& α) : IO PushOutcome := do
  let impl := toImpl q
  let (outcome, wakeOwed) ← offerOnce impl.native item
  if wakeOwed then pushOwnerWake impl
  return outcome

/-- **Submit one item, parking the producer computation when the queue is full.**

An accepted admission returns `.pushed`; a closed or sealed queue returns `.closed`. When the queue is full,
the owned `item` stays with the computation across retries and at most one producer computation may park;
a second parked producer returns `.busy` without enqueueing or retaining. Cancellation before admission
enqueues nothing and runs no continuation; a wake after `settle` retries admission; `close` or `cancel`
wakes the single parked producer, which rechecks and returns `.closed` without enqueueing. A capability-less
executor-token context (no owner-stop capability) refuses `.closed` before parking.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def push {α : Type} (q : @& StreamJob α) (item : α) : LeanIn.Task.Async PushOutcome :=
  ⟨fun k ctx => pushStep (toImpl q) item k ctx⟩

/-- **Wait for owner work, a graceful seal, or a close.**

Requires an attached strict owner route; a missing attach throws the typed `IO.Error.userError` before
parking. A second owner waiter while one is parked returns `.busy`. When work is queued the result is
`.work`; a gracefully closed and drained queue returns `.sealed`; a cancelled/destroyed queue returns
`.closed`. Otherwise the single native owner wake bit is armed and one waiter parks; a publication, seal, or
cancel that consumes the arm delivers one wake item through the strict owner route, never a shared fallback
or wake-all. A stale or extra wake only causes a recheck. An owner-stop capability settles the parked await
`.closed`; a capability-less executor-token context (no owner-stop capability) refuses `.closed` before
parking.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitOwner {α : Type} (q : @& StreamJob α) :
    LeanIn.Task.Async OwnerReady :=
  ⟨fun k ctx => awaitOwnerStep (toImpl q) k ctx⟩

/-- **Take up to `max` queued items in FIFO order.** Returns a non-empty `.batch` (moved references, no
extra counting), `.empty` for an open-and-empty queue, or `.closed` for a cancelled queue or a gracefully
closed queue whose queued items are drained; `max = 0` returns `.empty`. Taken items are charged to
`inFlight`; `takeBatch` does not release capacity permits and does not wake a full producer.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def takeBatch {α : Type} (q : @& StreamJob α) (max : Nat) :
    IO (LaneHandoff.BatchOutcome α) := do
  let impl := toImpl q
  takeBatchRaw impl.native (natToUInt64 max)

/-- **Account settled owner work.** Subtracts `min count inFlight` from the in-flight count and from the
accepted-but-unsettled count, releasing the same number of capacity permits, and returns the remaining
in-flight count. Extra count is clamped past zero and no payload is ever dropped. After releasing permits the
single parked producer, if any, is woken outside all locks.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def settle {α : Type} (q : @& StreamJob α) (count : Nat) : IO UInt64 := do
  let impl := toImpl q
  let remaining ← settleRaw impl.native (natToUInt64 count)
  let producerWake ← takeProducerWakeRaw impl.native
  if producerWake != 0 then wakeProducer impl
  return remaining

/-- **Gracefully seal admission.** Idempotent; marks the queue closed to later pushes (which return
`.closed`), wakes the single parked producer once so it returns `.closed` and enqueues nothing, and wakes a
parked owner once (which observes `.work` if queued items remain, else `.sealed`). Accepted queued items
stay drainable and are not dropped or settled automatically; after drain `takeBatch` returns `.closed`.
`close` after `cancel` is a no-op.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close {α : Type} (q : StreamJob α) : IO Unit := do
  let impl := toImpl q
  let wakeOwed ← sealRaw impl.native
  let producerWake ← takeProducerWakeRaw impl.native
  if producerWake != 0 then wakeProducer impl
  if wakeOwed != 0 then pushOwnerWake impl

/-- **Abruptly cancel the queue.** Idempotent claim-once operation: the first call seals admission, drops
every queued payload exactly once outside the coordinator mutex, and wakes the single parked producer and the
single parked owner once with `.closed`. Items already taken stay with the owner and later `settle` is
allowed and clamps. A rejected publication is never enqueued after cancellation; repeated calls drop and
re-wake nothing.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def cancel {α : Type} (q : StreamJob α) : IO Unit := do
  let impl := toImpl q
  let wakeOwed ← destroyRaw impl.native
  let producerWake ← takeProducerWakeRaw impl.native
  if producerWake != 0 then wakeProducer impl
  if wakeOwed != 0 then pushOwnerWake impl

/-- **Abruptly destroy the queue.** Alias of `cancel`: idempotent claim-once cancellation that drops queued
payloads once and wakes the single parked producer and owner with `.closed`. Repeated calls and `destroy`
after `cancel` drop and re-wake nothing.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def destroy {α : Type} (q : StreamJob α) : IO Unit :=
  cancel q

end StreamJob

end LeanIn.Runtime
