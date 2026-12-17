module

public import Std
public import LeanIn.Task.Basic
public import LeanIn.Sched.Executor
public import LeanIn.Runtime.LaneHandoff.Core

public section
/-!
# Bounded multi-producer/single-consumer lane handoff

A shared bounded data queue from many unpinned producer computations to one owner consumer, beside an
independent bounded control queue. Both queues are fixed-capacity native rings over the HCORE `SlotTable`
slot-ownership substrate, behind one short coordinator mutex; they share only the coordinator lock, the owner
wake bit, and lifecycle. The public type is opaque behind a private implementation, so no eliminator reaches
the native shell or any mutable coordinator state.

Every accepted item owns exactly one counted reference, marked multi-threaded before publication. A borrowed
offer pre-marks a non-scalar payload multi-threaded before admission, retains once on acceptance, and on
refusal retains and drops nothing (its reference count is unchanged, though the pre-mark may already have set
its MT bit); an owner batch takes the accepted reference into its FIFO list without extra counting;
`settleInFlight` only accounts processing and never drops a payload. Explicit `destroy` and the shell finalizer
release residual ready payloads exactly once outside the coordinator mutex.

A blocking producer parks its computation, never a carrier: on a full ring it registers a fresh `Join` and
cancellation watch beside the queue's own waiter-list mutex, performs one final admission check under that
mutex, and inserts itself only while the ring is still full. A take or destroy first completes its coordinator
transition and then takes the waiter list, so a space or close wake cannot overtake the park decision. The
owned value stays with the producer across retries; cancellation before admission enqueues nothing, and an
accepted value is never retracted.

The owner wake is a durable coalesced arm/wake protocol over the coordinator mutex: `awaitOwner` arms the
native bit only when the queue is empty and open, and a publication or destroy that consumes the arm bit owes
exactly one wake item through the captured strict owner route. The route carries no shared fallback; a refused
owner push is recorded and never falls back to an arbitrary worker.

## FFI representation

The native shell is an external Lean object whose class registers a non-null `foreach` reporting both child
`SlotTable`s and whose shell is marked multi-threaded at creation. `new` uses Lean's IO-result envelope and the
other private FFI operations publish `BaseIO` results; the public operations that wake parked waiters return
`IO`. `UInt64` results are native scalars, nullary result inductives are unboxed tags, and `BatchOutcome` is
boxed, with scalar tags for its nullary constructors. No operation returns NULL.
-/

namespace LeanIn.Runtime.LaneHandoff

/-- Why the attached owner should run a turn: work is visible, an admission cut is sealed, or the queue is
closed. -/
inductive OwnerReady where
  | work
  | sealed
  | closed
deriving Inhabited, BEq, Repr

/-- Result of one bounded owner data take: a non-empty FIFO batch, an open-and-empty queue, or a closed/drained
queue. -/
inductive BatchOutcome (α : Type) where
  | batch (items : List α)
  | empty
  | closed

instance {α : Type} : Inhabited (BatchOutcome α) := ⟨.empty⟩

/-- Result of attempting to finish the queue: settled and closed, an admission cut still open, or accepted
items or in-flight owner work still outstanding. -/
inductive FinishOutcome where
  | settled
  | notSealed
  | blocked
deriving Inhabited, BEq, Repr

/-- The native coordinator shell. Its C object owns the two HCORE `SlotTable` references and the coordinator
mutex/state; this Lean type has no constructor or projection. -/
private opaque MpscNative : Type

@[extern "np_lane_mpsc_new"] private opaque nativeNew
  (dataCapacity controlCapacity : UInt64) (dataSlots controlSlots : @& SlotTable) : IO MpscNative

@[extern "np_lane_mpsc_offer_data"] private opaque offerDataRaw {α : Type}
  (q : @& MpscNative) (item : @& α) : BaseIO UInt64

@[extern "np_lane_mpsc_take_data_batch"] private opaque takeDataBatchRaw {α : Type}
  (q : @& MpscNative) (max : UInt64) : BaseIO (BatchOutcome α)

@[extern "np_lane_mpsc_settle_in_flight"] private opaque settleInFlightRaw
  (q : @& MpscNative) (count : UInt64) : BaseIO UInt64

@[extern "np_lane_mpsc_destroy"] private opaque destroyRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_arm"] private opaque armRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_disarm"] private opaque disarmRaw
  (q : @& MpscNative) : BaseIO Unit

@[extern "np_lane_mpsc_data_count"] private opaque dataCountRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_control_count"] private opaque controlCountRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_in_flight"] private opaque inFlightRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_armed"] private opaque armedRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_destroyed"] private opaque destroyedRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_data_offer_probe"] private opaque dataOfferProbeRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_offer_control"] private opaque offerControlRaw {γ : Type}
  (q : @& MpscNative) (item : @& γ) : BaseIO UInt64

private instance {γ : Type} : Inhabited (TakeOutcome γ) := ⟨.empty⟩

@[extern "np_lane_mpsc_take_control"] private opaque takeControlRaw {γ : Type}
  (q : @& MpscNative) : BaseIO (TakeOutcome γ)

@[extern "np_lane_mpsc_seal_data"] private opaque sealDataRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_seal_control"] private opaque sealControlRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_finish"] private opaque finishRaw
  (q : @& MpscNative) : BaseIO FinishOutcome

@[extern "np_lane_mpsc_drain_settled"] private opaque drainSettledRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_phase"] private opaque phaseRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_control_offer_probe"] private opaque controlOfferProbeRaw
  (q : @& MpscNative) : BaseIO UInt64

namespace Mpsc

/-- A parked data producer: its fresh `Join` cell, the registering context whose captured route delivers the
retry, and the cancellation/owner-stop registrations that remove or settle it. -/
private structure DataWaiter where
  wake : LeanIn.Task.Join Unit
  ctx : LeanIn.Task.Ctx
  stopCap : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item) := none
  stopId : Option Nat := none
  watchId : Option Nat := none

private structure DataWaiterState where
  waiters : List DataWaiter

/-- A parked control producer: the same fresh `Join`, registering context, and cancellation/owner-stop
registrations as a parked data producer, beside the independent control waiter list. -/
private structure ControlWaiter where
  wake : LeanIn.Task.Join Unit
  ctx : LeanIn.Task.Ctx
  stopCap : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item) := none
  stopId : Option Nat := none
  watchId : Option Nat := none

private structure ControlWaiterState where
  waiters : List ControlWaiter

/-- A parked owner await: its fresh `Join` cell, the registering owner context, and its owner-stop settlement. -/
private structure OwnerWaiter where
  wake : LeanIn.Task.Join Unit
  ctx : LeanIn.Task.Ctx
  stopCap : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item) := none
  stopId : Option Nat := none
  watchId : Option Nat := none

/-- The attached strict owner route, the durable pending bit, the refusal count, and parked owner waiters.
`push` is the only part of the attached `WakeTarget` stored; its shared fallback is discarded. -/
private structure OwnerState where
  push : Option (LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission) := none
  pending : Bool := false
  refused : Nat := 0
  waiters : List OwnerWaiter := []

/-- The private implementation record: the native coordinator shell plus the per-queue waiter-list mutexes and
owner wake state. -/
private structure MpscImpl where
  native : MpscNative
  owner : Std.Mutex OwnerState
  dataWaiters : Std.Mutex DataWaiterState
  controlWaiters : Std.Mutex ControlWaiterState

/-- The private spec: the public type's representation and its conversions to/from the implementation. -/
private structure Spec where
  ty : Type
  ofImpl : MpscImpl → ty
  toImpl : ty → MpscImpl

private def specImpl : Spec where
  ty := MpscImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Mpsc

/-- **A bounded multi-producer/single-consumer handoff.** An opaque wrapper around the private native
coordinator shell: no constructor, field, eliminator, or recursor exposes the shell, its wake route, or any
waiter state. -/
def Mpsc : Type := (Mpsc.spec).ty

namespace Mpsc

/-- Wrap a private implementation; private, so this file is its only caller. -/
private def ofImpl (impl : MpscImpl) : Mpsc := (Mpsc.spec).ofImpl impl

/-- Unwrap a value for the operations in this file. -/
private def toImpl (q : Mpsc) : MpscImpl := (Mpsc.spec).toImpl q

private def natToUInt64 (n : Nat) : UInt64 :=
  if n > 18446744073709551615 then 18446744073709551615 else n.toUInt64

private def offerDataOnce {α : Type} (q : @& MpscNative) (item : @& α) :
    BaseIO (OfferOutcome × Bool) := do
  let r ← offerDataRaw q item
  let tag : UInt64 := r &&& 3
  let outcome :=
    if tag == 0 then OfferOutcome.accepted
    else if tag == 1 then OfferOutcome.full
    else OfferOutcome.closed
  return (outcome, (r &&& 4) != 0)

private def offerControlOnce {γ : Type} (q : @& MpscNative) (item : @& γ) :
    BaseIO (OfferOutcome × Bool) := do
  let r ← offerControlRaw q item
  let tag : UInt64 := r &&& 3
  let outcome :=
    if tag == 0 then OfferOutcome.accepted
    else if tag == 1 then OfferOutcome.full
    else OfferOutcome.closed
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

/-- Deliver one taken data waiter's retry through its owner-keyed close hook when it registered one, and
otherwise through its captured owner route, or its captured shared route when no owner was recorded. A refused
owner route drops nothing: the executor admitted no continuation, and no shared fallback is invoked. -/
private def wakeDataWaiter (w : DataWaiter) : IO Unit := do
  match w.watchId with
  | some id => LeanIn.Task.Cancel.unwatch w.ctx.cancel id
  | none => pure ()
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

/-- Take and clear the data waiter list under its own mutex, then wake every taken waiter outside the lock. -/
private def wakeDataWaitersAll (impl : MpscImpl) : IO Unit := do
  let ws ← impl.dataWaiters.atomically do
    let st ← get
    set ({ waiters := [] } : DataWaiterState)
    return st.waiters
  for w in ws do
    wakeDataWaiter w

/-- Retire the owner-stop registrations of removed parked waiters, outside every waiter/state lock. -/
private def retireDataWaiters (removed : List DataWaiter) : IO Unit := do
  for w in removed do
    match w.stopCap, w.stopId with
    | some cap, some stopId => LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
    | _, _ => pure ()

/-- Remove one data waiter registration by its cancellation watch id and token identity, returning the
removed waiters and retiring their owner-stop registrations outside the state lock. -/
private def removeDataWaiterByWatch (impl : MpscImpl) (token : LeanIn.Task.Cancel)
    (watchId : Nat) : IO Unit := do
  let removed ← impl.dataWaiters.atomically do
    let st ← get
    let isMine (w : DataWaiter) : Bool :=
      w.watchId == some watchId &&
        LeanIn.Task.Cancel.id w.ctx.cancel == LeanIn.Task.Cancel.id token
    let removed := st.waiters.filter isMine
    if !removed.isEmpty then
      set { st with waiters := st.waiters.filter fun w => !isMine w }
    return removed
  retireDataWaiters removed

/-- Unwatch the cancellation registrations of removed parked waiters outside every waiter/state lock. -/
private def unwatchDataWaiters (removed : List DataWaiter) : IO Unit := do
  for w in removed do
    match w.watchId with
    | some id => LeanIn.Task.Cancel.unwatch w.ctx.cancel id
    | none => pure ()

/-- Remove one data waiter registration by its owner-stop registration number, returning the removed waiter
and unwatching its cancellation registration outside the state lock (the stop already owns settlement). -/
private def removeDataWaiterByStopId (impl : MpscImpl) (stopId : Nat) : IO Unit := do
  let removed ← impl.dataWaiters.atomically do
    let st ← get
    let isMine (w : DataWaiter) : Bool := w.stopId == some stopId
    let removed := st.waiters.filter isMine
    if !removed.isEmpty then
      set { st with waiters := st.waiters.filter fun w => !isMine w }
    return removed
  unwatchDataWaiters removed

/-- The data waiter-list lock barrier a stop settlement takes before running its public continuation. -/
private def dataBarrier (impl : MpscImpl) : IO Unit :=
  impl.dataWaiters.atomically (pure ())

/-- Deliver one taken control waiter's retry through its owner-keyed close hook when it registered one, and
otherwise through its captured owner route, or its captured shared route when no owner was recorded. -/
private def wakeControlWaiter (w : ControlWaiter) : IO Unit := do
  match w.watchId with
  | some id => LeanIn.Task.Cancel.unwatch w.ctx.cancel id
  | none => pure ()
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

/-- Take and clear the control waiter list under its own mutex, then wake every taken waiter outside the lock. -/
private def wakeControlWaitersAll (impl : MpscImpl) : IO Unit := do
  let ws ← impl.controlWaiters.atomically do
    let st ← get
    set ({ waiters := [] } : ControlWaiterState)
    return st.waiters
  for w in ws do
    wakeControlWaiter w

/-- Retire the owner-stop registrations of removed parked control waiters, outside every waiter/state lock. -/
private def retireControlWaiters (removed : List ControlWaiter) : IO Unit := do
  for w in removed do
    match w.stopCap, w.stopId with
    | some cap, some stopId => LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
    | _, _ => pure ()

/-- Remove one control waiter registration by its cancellation watch id and token identity, returning the
removed waiters and retiring their owner-stop registrations outside the state lock. -/
private def removeControlWaiterByWatch (impl : MpscImpl) (token : LeanIn.Task.Cancel)
    (watchId : Nat) : IO Unit := do
  let removed ← impl.controlWaiters.atomically do
    let st ← get
    let isMine (w : ControlWaiter) : Bool :=
      w.watchId == some watchId &&
        LeanIn.Task.Cancel.id w.ctx.cancel == LeanIn.Task.Cancel.id token
    let removed := st.waiters.filter isMine
    if !removed.isEmpty then
      set { st with waiters := st.waiters.filter fun w => !isMine w }
    return removed
  retireControlWaiters removed

/-- Unwatch the cancellation registrations of removed parked control waiters outside every waiter/state lock. -/
private def unwatchControlWaiters (removed : List ControlWaiter) : IO Unit := do
  for w in removed do
    match w.watchId with
    | some id => LeanIn.Task.Cancel.unwatch w.ctx.cancel id
    | none => pure ()

/-- Remove one control waiter registration by its owner-stop registration number, returning the removed
waiter and unwatching its cancellation registration outside the state lock (the stop already owns
settlement). -/
private def removeControlWaiterByStopId (impl : MpscImpl) (stopId : Nat) : IO Unit := do
  let removed ← impl.controlWaiters.atomically do
    let st ← get
    let isMine (w : ControlWaiter) : Bool := w.stopId == some stopId
    let removed := st.waiters.filter isMine
    if !removed.isEmpty then
      set { st with waiters := st.waiters.filter fun w => !isMine w }
    return removed
  unwatchControlWaiters removed

/-- The control waiter-list lock barrier a stop settlement takes before running its public continuation. -/
private def controlBarrier (impl : MpscImpl) : IO Unit :=
  impl.controlWaiters.atomically (pure ())

/-- Retire the owner-stop registrations of removed parked owner waiters, outside every owner/state lock. -/
private def retireOwnerWaiters (removed : List OwnerWaiter) : IO Unit := do
  for w in removed do
    match w.stopCap, w.stopId with
    | some cap, some stopId => LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
    | _, _ => pure ()

/-- Remove one owner waiter registration by its cancellation watch id and token identity, returning the
removed waiters and retiring their owner-stop registrations outside the state lock. -/
private def removeOwnerWaiterByWatch (impl : MpscImpl) (token : LeanIn.Task.Cancel)
    (watchId : Nat) : IO Unit := do
  let removed ← impl.owner.atomically do
    let s ← get
    let isMine (w : OwnerWaiter) : Bool :=
      w.watchId == some watchId &&
        LeanIn.Task.Cancel.id w.ctx.cancel == LeanIn.Task.Cancel.id token
    let removed := s.waiters.filter isMine
    if !removed.isEmpty then
      set { s with waiters := s.waiters.filter fun w => !isMine w }
    return removed
  retireOwnerWaiters removed

/-- Unwatch the cancellation registrations of removed parked owner waiters outside every owner/state lock. -/
private def unwatchOwnerWaiters (removed : List OwnerWaiter) : IO Unit := do
  for w in removed do
    match w.watchId with
    | some id => LeanIn.Task.Cancel.unwatch w.ctx.cancel id
    | none => pure ()

/-- Remove one owner waiter registration by its owner-stop registration number, returning the removed waiter
and unwatching its cancellation registration outside the state lock (the stop already owns settlement). -/
private def removeOwnerWaiterByStopId (impl : MpscImpl) (stopId : Nat) : IO Unit := do
  let removed ← impl.owner.atomically do
    let s ← get
    let isMine (w : OwnerWaiter) : Bool := w.stopId == some stopId
    let removed := s.waiters.filter isMine
    if !removed.isEmpty then
      set { s with waiters := s.waiters.filter fun w => !isMine w }
    return removed
  unwatchOwnerWaiters removed

/-- The owner wait-state lock barrier a stop settlement takes before running its public continuation. -/
private def ownerBarrier (impl : MpscImpl) : IO Unit :=
  impl.owner.atomically (pure ())

/-- The owner wake item's action. It runs on the recorded owner lane: it sets the durable pending bit, takes
all parked owner waiters, and resolves each through the waiter's captured lane route or its owner-stop
registration, so the continuation runs on the owner lane. An extra or stale wake only causes a recheck. -/
private def fireOwnerWake (impl : MpscImpl) : IO Unit := do
  let ws ← impl.owner.atomically do
    let s ← get
    set { s with pending := true, waiters := [] }
    return s.waiters
  for w in ws do
    match w.watchId with
    | some id => LeanIn.Task.Cancel.unwatch w.ctx.cancel id
    | none => pure ()
    let push : LeanIn.Task.Item → BaseIO Unit :=
      match w.stopCap, w.stopId with
      | some cap, some id =>
          fun it => do
            let _ ← LeanIn.Sched.Executor.OwnerStop.commit cap id it
            pure ()
      | _, _ => w.ctx.resume
    LeanIn.Task.Join.resolveFirst w.wake push ()

/-- Push exactly one wake item through the stored strict owner route, outside every lock. A refused owner push
increments the refusal count and never invokes the discarded fallback. -/
private def pushOwnerWake (impl : MpscImpl) : BaseIO Unit := do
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

/-- A blocking data-producer offer step. The owned value stays with the continuation across retries; only its
borrow enters each admission check, so a cancellation before admission enqueues nothing and an accepted value is
never retracted. On a full ring the step registers a waiter and its cancellation/owner-stop settlement, then
performs one final admission check (or read-only probe followed by a committed retry when an owner-stop hook
arbitrates) under the waiter-list mutex before inserting the waiter and parking. -/
private inductive OfferDecision where
  | parked
  | cancelled
  | retry
  | resolved (outcome : OfferOutcome) (wakeOwed : Bool)

private partial def offerStep {α : Type} (impl : MpscImpl) (item : α)
    (k : OfferOutcome → LeanIn.Task.Ctx → IO Unit) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  let r ← offerDataOnce impl.native item
  match r.1 with
  | .accepted =>
      if r.2 then pushOwnerWake impl
      k .accepted ctx
  | .closed => k .closed ctx
  | .full =>
      let j ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      match ctx.ownerStop with
      | none =>
          let regRef ← IO.mkRef (none : Option Nat)
          let remove : IO Unit := do
            match ← regRef.get with
            | some id => removeDataWaiterByWatch impl ctx.cancel id
            | none => pure ()
          match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
          | none => pure ()
          | some watchId =>
              regRef.set (some watchId)
              let decision ← impl.dataWaiters.atomically do
                let st ← get
                if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
                  return OfferDecision.cancelled
                else
                  let (outcome, wakeOwed) ← liftM (offerDataOnce impl.native item)
                  match outcome with
                  | .accepted => return OfferDecision.resolved .accepted wakeOwed
                  | .closed => return OfferDecision.resolved .closed false
                  | .full =>
                      if ctx.executorToken.isSome then
                        return OfferDecision.resolved .closed false
                      else
                        set { st with
                          waiters := { wake := j, ctx := ctx, watchId := some watchId } :: st.waiters }
                        return OfferDecision.parked
              match decision with
              | .parked =>
                  LeanIn.Task.Join.onReady j ctx (fun () ctx' => offerStep impl item k ctx')
              | .cancelled =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  pure ()
              | .retry => pure ()
              | .resolved outcome wakeOwed =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  if wakeOwed then pushOwnerWake impl
                  k outcome ctx
      | some cap =>
          let idCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
          let closedItem : LeanIn.Task.Item :=
            LeanIn.Task.Item.ofDeferred ctx fun ctx' => do
              match ← idCell.value? with
              | some id => removeDataWaiterByStopId impl id
              | none => dataBarrier impl
              k .closed ctx'
          match ← LeanIn.Sched.Executor.OwnerStop.register cap closedItem with
          | none => k .closed ctx
          | some stopId =>
              let _ ← LeanIn.Task.Join.resolveFirst? idCell (fun _ => pure ()) stopId
              LeanIn.Task.Join.onReady j ctx (fun () ctx' => offerStep impl item k ctx')
              let regRef ← IO.mkRef (none : Option Nat)
              let remove : IO Unit := do
                match ← regRef.get with
                | some id => removeDataWaiterByWatch impl ctx.cancel id
                | none => pure ()
              match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
              | none =>
                  LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                  pure ()
              | some watchId =>
                  regRef.set (some watchId)
                  let decision ← impl.dataWaiters.atomically do
                    let st ← get
                    if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
                      return OfferDecision.cancelled
                    else
                      let probe ← liftM (dataOfferProbeRaw impl.native)
                      if probe == 0 || probe == 2 then
                        -- A close is settled by the committed retry's own admission check, and room is admitted
                        -- by that retry so stop arbitration retires the registration before the value enters
                        -- the queue. Only a still-full ring parks here.
                        return OfferDecision.retry
                      else
                        set { st with
                          waiters := { wake := j, ctx := ctx, stopCap := some cap,
                                       stopId := some stopId, watchId := some watchId } :: st.waiters }
                        return OfferDecision.parked
                  match decision with
                  | .parked => pure ()
                  | .cancelled =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                      pure ()
                  | .resolved outcome wakeOwed =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      if wakeOwed then pushOwnerWake impl
                      k outcome ctx
                  | .retry =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
                        let _ ← commitSettlement (some ctx) cap stopId it
                        pure ()
                      LeanIn.Task.Join.resolveFirst j push ()

/-- A blocking control-producer offer step: mirrors the data producer park path against the independent control
ring, its own waiter list, and its own admission probe. -/
private partial def offerControlStep {γ : Type} (impl : MpscImpl) (item : γ)
    (k : OfferOutcome → LeanIn.Task.Ctx → IO Unit) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  let r ← offerControlOnce impl.native item
  match r.1 with
  | .accepted =>
      if r.2 then pushOwnerWake impl
      k .accepted ctx
  | .closed => k .closed ctx
  | .full =>
      let j ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      match ctx.ownerStop with
      | none =>
          let regRef ← IO.mkRef (none : Option Nat)
          let remove : IO Unit := do
            match ← regRef.get with
            | some id => removeControlWaiterByWatch impl ctx.cancel id
            | none => pure ()
          match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
          | none => pure ()
          | some watchId =>
              regRef.set (some watchId)
              let decision ← impl.controlWaiters.atomically do
                let st ← get
                if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
                  return OfferDecision.cancelled
                else
                  let (outcome, wakeOwed) ← liftM (offerControlOnce impl.native item)
                  match outcome with
                  | .accepted => return OfferDecision.resolved .accepted wakeOwed
                  | .closed => return OfferDecision.resolved .closed false
                  | .full =>
                      if ctx.executorToken.isSome then
                        return OfferDecision.resolved .closed false
                      else
                        set { st with
                          waiters := { wake := j, ctx := ctx, watchId := some watchId } :: st.waiters }
                        return OfferDecision.parked
              match decision with
              | .parked =>
                  LeanIn.Task.Join.onReady j ctx (fun () ctx' => offerControlStep impl item k ctx')
              | .cancelled =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  pure ()
              | .retry => pure ()
              | .resolved outcome wakeOwed =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  if wakeOwed then pushOwnerWake impl
                  k outcome ctx
      | some cap =>
          let idCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Nat))
          let closedItem : LeanIn.Task.Item :=
            LeanIn.Task.Item.ofDeferred ctx fun ctx' => do
              match ← idCell.value? with
              | some id => removeControlWaiterByStopId impl id
              | none => controlBarrier impl
              k .closed ctx'
          match ← LeanIn.Sched.Executor.OwnerStop.register cap closedItem with
          | none => k .closed ctx
          | some stopId =>
              let _ ← LeanIn.Task.Join.resolveFirst? idCell (fun _ => pure ()) stopId
              LeanIn.Task.Join.onReady j ctx (fun () ctx' => offerControlStep impl item k ctx')
              let regRef ← IO.mkRef (none : Option Nat)
              let remove : IO Unit := do
                match ← regRef.get with
                | some id => removeControlWaiterByWatch impl ctx.cancel id
                | none => pure ()
              match ← LeanIn.Task.Cancel.watch ctx.cancel remove with
              | none =>
                  LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                  pure ()
              | some watchId =>
                  regRef.set (some watchId)
                  let decision ← impl.controlWaiters.atomically do
                    let st ← get
                    if ← liftM (LeanIn.Task.Cancel.isSet ctx.cancel : BaseIO Bool) then
                      return OfferDecision.cancelled
                    else
                      let probe ← liftM (controlOfferProbeRaw impl.native)
                      if probe == 0 || probe == 2 then
                        return OfferDecision.retry
                      else
                        set { st with
                          waiters := { wake := j, ctx := ctx, stopCap := some cap,
                                       stopId := some stopId, watchId := some watchId } :: st.waiters }
                        return OfferDecision.parked
                  match decision with
                  | .parked => pure ()
                  | .cancelled =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                      pure ()
                  | .resolved outcome wakeOwed =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      if wakeOwed then pushOwnerWake impl
                      k outcome ctx
                  | .retry =>
                      LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                      let push : LeanIn.Task.Item → BaseIO Unit := fun it => do
                        let _ ← commitSettlement (some ctx) cap stopId it
                        pure ()
                      LeanIn.Task.Join.resolveFirst j push ()

/-- A parked owner-await decision under the owner state lock. -/
private inductive AwaitDecision where
  | parked
  | cancelled
  | pendingSeen
  | resolved (result : OwnerReady)

/-- **Wait for quarter-scale owner work.** Checks the durable pending bit, arms the native wake bit when the
queue is empty and open, and parks the owner computation until a publication or destroy consumes that arm and
pushes exactly one wake item through the attached strict owner route. An owner-stop capability pre-registers a
`.closed` settlement before parking; a capability-less context that carries an executor token refuses `.closed`
before parking. -/
private partial def awaitOwnerStep (impl : MpscImpl)
    (k : OwnerReady → LeanIn.Task.Ctx → IO Unit) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  let attached ← impl.owner.atomically do
    let s ← get
    return s.push.isSome
  unless attached do
    throw (IO.userError
      "LaneHandoff.Mpsc.awaitOwner: no owner wake route is attached; call Mpsc.attachOwner first")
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
      let dc ← dataCountRaw impl.native
      let cc ← controlCountRaw impl.native
      if dc + cc > 0 then
        k .work ctx
      else
        k .sealed ctx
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
            else if ctx.executorToken.isSome then
              return AwaitDecision.resolved .closed
            else
              set { s with
                waiters := { wake := j, ctx := ctx, watchId := some watchId } :: s.waiters }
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
                else
                  set { s with
                    waiters := { wake := j, ctx := ctx, stopCap := some cap,
                                 stopId := some stopId, watchId := some watchId } :: s.waiters }
                  return AwaitDecision.parked
              match decision with
              | .parked => pure ()
              | .cancelled =>
                  LeanIn.Task.Cancel.unwatch ctx.cancel watchId
                  LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
                  disarmRaw impl.native
                  pure ()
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

/-- Allocate a queue whose data and control rings have the given capacities. Both capacities must be in
`1..UInt64.max`; zero or an out-of-range capacity is refused with a typed `IO.Error.userError` naming the
capacity, before either native slot table or the coordinator is allocated.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new (dataCapacity controlCapacity : Nat) : IO Mpsc := do
  if dataCapacity == 0 || dataCapacity > 18446744073709551615 then
    throw (IO.userError s!"LaneHandoff.Mpsc: data capacity must be between 1 and 18446744073709551615 (got {dataCapacity})")
  if controlCapacity == 0 || controlCapacity > 18446744073709551615 then
    throw (IO.userError s!"LaneHandoff.Mpsc: control capacity must be between 1 and 18446744073709551615 (got {controlCapacity})")
  let dataSlots ← SlotTable.new dataCapacity.toUInt64
  let controlSlots ← SlotTable.new controlCapacity.toUInt64
  let native ← nativeNew dataCapacity.toUInt64 controlCapacity.toUInt64 dataSlots controlSlots
  let owner ← Std.Mutex.new
    ({ push := none, pending := false, refused := 0, waiters := [] } : OwnerState)
  let dataWaiters ← Std.Mutex.new ({ waiters := [] } : DataWaiterState)
  let controlWaiters ← Std.Mutex.new ({ waiters := [] } : ControlWaiterState)
  return ofImpl ⟨native, owner, dataWaiters, controlWaiters⟩

/-- **Attach the strict owner wake route.** Accepts only a `WakeTarget` with `ownerPush = some push`; a target
with no owner route or a second attach is refused with a typed `IO.Error.userError` naming the missing owner
route or duplicate attach. The target's shared fallback is never stored or invoked.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def attachOwner (q : @& Mpsc) (target : WakeTarget) : IO Unit := do
  match target.ownerPush with
  | none =>
      throw (IO.userError
        "LaneHandoff.Mpsc.attachOwner: the wake target has no owner route (ownerPush = none); a shared fallback is never stored or invoked")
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
          "LaneHandoff.Mpsc.attachOwner: an owner route is already attached (duplicate attach)")

/-- **Borrowed data offer.** Publishes `item` into the shared data ring without consuming the caller's
reference. Every offer pre-marks a non-scalar payload multi-threaded before admission. Accepted retains one
reference and reports `.accepted`; `.full` and `.closed` retain nothing and drop nothing (the caller's
reference count is unchanged, though a refused non-scalar payload may already have its MT bit set by the
pre-mark). There is no per-item ticket. When an accepted offer consumes the owner arm bit, exactly one wake
item is pushed through the attached strict owner route outside the coordinator mutex.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def tryOffer {α : Type} (q : @& Mpsc) (item : @& α) : BaseIO OfferOutcome := do
  let impl := toImpl q
  let (outcome, wakeOwed) ← offerDataOnce impl.native item
  if wakeOwed then pushOwnerWake impl
  return outcome

/-- **Borrowed control offer.** Publishes `item` into the independent control ring without consuming the
caller's reference, with the same ownership, multi-threaded pre-mark, refusal, and owner-wake rules as
`tryOffer`; control capacity and its admission cut are independent of the data ring. There is no per-item
ticket. **Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def tryOfferControl {γ : Type} (q : @& Mpsc) (item : @& γ) : BaseIO OfferOutcome := do
  let impl := toImpl q
  let (outcome, wakeOwed) ← offerControlOnce impl.native item
  if wakeOwed then pushOwnerWake impl
  return outcome

/-- **Blocking data offer.** On a full queue the producer computation parks, never a carrier, beside the
queue's data waiter list; the owned `item` stays with the computation across retries. Cancellation before
admission enqueues nothing and settles the producer cancelled; a wake after space is freed retries the
admission check; destroying the queue wakes every parked producer with `.closed` and enqueues nothing. With an
owner-stop capability the `.closed` settlement is pre-registered and every retry commits through it; a
capability-less context that carries an executor token refuses `.closed` before parking.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def offer {α : Type} (q : @& Mpsc) (item : α) : Task.Async OfferOutcome :=
  ⟨fun k ctx => offerStep (toImpl q) item k ctx⟩

/-- **Blocking control offer.** On a full control ring the producer computation parks beside the independent
control waiter list, never a carrier; the owned `item` stays with the computation across retries. Cancellation
before admission enqueues nothing; sealing or destroying the queue wakes every parked control producer with
`.closed` and enqueues nothing; a freed control slot wakes parked producers to retry. The data ring is
unaffected. **Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def offerControl {γ : Type} (q : @& Mpsc) (item : γ) : Task.Async OfferOutcome :=
  ⟨fun k ctx => offerControlStep (toImpl q) item k ctx⟩

/-- **Wait for owner work, a seal, or close.** On the attached owner lane, checks the durable pending bit,
arms the native wake bit only when the queue is visibly empty and open, and parks the owner computation until
a publication or destroy consumes that arm and pushes one wake item through the strict owner route. A stale or
extra wake only causes a recheck; an attached owner push that refuses records a refusal and never falls back
to shared execution. With an owner-stop capability the parked await is settled `.closed` on its owner lane when
the executor stops; a capability-less context with an executor token refuses `.closed` before parking.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitOwner (q : @& Mpsc) : Task.Async OwnerReady :=
  ⟨fun k ctx => awaitOwnerStep (toImpl q) k ctx⟩

/-- **Bounded owner data take.** Moves up to `max` queued data items out in FIFO order into one batch, or
reports an open-and-empty queue or a closed/drained queue; `max = 0` is `.empty`. A taken batch is charged to
`inFlight` until the owner settles it with `settleInFlight`. A take that frees space (or observes the closed
queue) wakes every parked data producer outside the waiter-list and coordinator locks.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def takeDataBatch {α : Type} (q : @& Mpsc) (max : Nat) : IO (BatchOutcome α) := do
  let impl := toImpl q
  let result ← takeDataBatchRaw impl.native (natToUInt64 max)
  match result with
  | .batch _ => wakeDataWaitersAll impl
  | .closed => wakeDataWaitersAll impl
  | .empty => pure ()
  return result

/-- **Owner control take.** Moves one queued control item out in FIFO order into `.item`, reporting an
open-and-empty control ring as `.empty` or a sealed/destroyed-and-empty control ring as `.closed`. A taken item
is charged to `inFlight` until settled with `settleInFlight`. A take that frees space (or observes the closed
control ring) wakes every parked control producer outside the waiter-list and coordinator locks.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def takeControl {γ : Type} (q : @& Mpsc) : IO (TakeOutcome γ) := do
  let impl := toImpl q
  let result ← takeControlRaw impl.native
  match result with
  | .item _ => wakeControlWaitersAll impl
  | .closed => wakeControlWaitersAll impl
  | .empty => pure ()
  return result

/-- Account settled owner processing: subtract `min count inFlight` and return the remaining in-flight count.
Never drops a payload. **Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def settleInFlight (q : @& Mpsc) (count : Nat) : BaseIO UInt64 :=
  settleInFlightRaw (toImpl q).native (natToUInt64 count)

/-- **Idempotent destroy tombstone.** Closes admission and releases residual ready payloads exactly once
outside the coordinator mutex; items already moved into an owner batch belong to the owner and are untouched.
Repeated destroy drops nothing further. Every parked data producer is woken with typed `.closed` and enqueues
nothing. **Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def destroy (q : @& Mpsc) : IO Unit := do
  let impl := toImpl q
  let wakeOwed ← destroyRaw impl.native
  wakeDataWaitersAll impl
  wakeControlWaitersAll impl
  if wakeOwed != 0 then pushOwnerWake impl

/-- **Seal data admission.** Makes later data offers return `.closed` while accepted data remains drainable, and
wakes every parked data producer so it settles `.closed`. Consumes an armed owner wake bit and pushes one wake
item through the attached strict owner route when owed, so a parked owner observes the seal. Idempotent; the
control ring remains open. **Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def sealData (q : @& Mpsc) : IO Unit := do
  let impl := toImpl q
  let wakeOwed ← sealDataRaw impl.native
  wakeDataWaitersAll impl
  if wakeOwed != 0 then pushOwnerWake impl

/-- **Seal control admission.** Makes later control offers return `.closed` while accepted control items remain
drainable, and wakes every parked control producer so it settles `.closed`. Consumes an armed owner wake bit
and pushes one wake item through the attached strict owner route when owed. Idempotent; the data ring's cut is
independent. **Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def sealControl (q : @& Mpsc) : IO Unit := do
  let impl := toImpl q
  let wakeOwed ← sealControlRaw impl.native
  wakeControlWaitersAll impl
  if wakeOwed != 0 then pushOwnerWake impl

/-- **Finish the queue.** Returns `.settled` and moves the phase to `.closed` only when both admission cuts are
sealed and the data count, control count, and in-flight count are all zero; returns `.notSealed` while any cut
is open and `.blocked` while accepted items or in-flight owner work remain. Repeated finish after closed is
`.settled`. **Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def finish (q : @& Mpsc) : BaseIO FinishOutcome :=
  finishRaw (toImpl q).native

/-- Whether both admission cuts are sealed with the data count, control count, and in-flight count all zero:
the same predicate as a settled `finish`, without closing the queue.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def drainSettled (q : @& Mpsc) : BaseIO Bool := do
  let r ← drainSettledRaw (toImpl q).native
  return r != 0

/-- The current close phase: `.open` before either cut is sealed, `.closing` once either cut is sealed and the
queue is not finished, and `.closed` after a settled `finish` or `destroy`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def phase (q : @& Mpsc) : BaseIO ClosePhase := do
  let r ← phaseRaw (toImpl q).native
  return if r == 0 then .open else if r == 1 then .closing else .closed

/-- The number of items currently queued in the data ring: an observational snapshot, never a payload read.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def dataCount (q : @& Mpsc) : BaseIO UInt64 :=
  dataCountRaw (toImpl q).native

/-- The number of items currently queued in the control ring: an observational snapshot, never a payload read.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def controlCount (q : @& Mpsc) : BaseIO UInt64 :=
  controlCountRaw (toImpl q).native

/-- The number of owner-taken items not yet settled with `settleInFlight`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def inFlight (q : @& Mpsc) : BaseIO UInt64 :=
  inFlightRaw (toImpl q).native

/-- Whether the native owner wake arm bit is currently set.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def ownerArmed (q : @& Mpsc) : BaseIO Bool := do
  let a ← armedRaw (toImpl q).native
  return a != 0

/-- The number of attached-owner wake pushes that the recorded owner route refused.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def ownerWakeRefusedCount (q : @& Mpsc) : BaseIO UInt64 := do
  let n ← (toImpl q).owner.atomically do
    let s ← get
    return s.refused
  return n.toUInt64

/-- The number of data producers currently parked on a full data ring.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def dataWaiterCount (q : @& Mpsc) : BaseIO UInt64 := do
  let n ← (toImpl q).dataWaiters.atomically do
    let st ← get
    return st.waiters.length
  return n.toUInt64

/-- The number of control producers currently parked on a full control ring.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def controlWaiterCount (q : @& Mpsc) : BaseIO UInt64 := do
  let n ← (toImpl q).controlWaiters.atomically do
    let st ← get
    return st.waiters.length
  return n.toUInt64

end Mpsc

end LeanIn.Runtime.LaneHandoff
