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

## FFI representation

The native shell is an external Lean object whose class registers a non-null `foreach` reporting both child
`SlotTable`s and whose shell is marked multi-threaded at creation. `new` uses Lean's IO-result envelope; the
other operations publish `BaseIO` results. `UInt64` results are native scalars, nullary result inductives are
unboxed tags, and `BatchOutcome` is boxed, with scalar tags for its nullary constructors. No operation returns
NULL.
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
  (q : @& MpscNative) : BaseIO Unit

@[extern "np_lane_mpsc_data_count"] private opaque dataCountRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_control_count"] private opaque controlCountRaw
  (q : @& MpscNative) : BaseIO UInt64

@[extern "np_lane_mpsc_in_flight"] private opaque inFlightRaw
  (q : @& MpscNative) : BaseIO UInt64

namespace Mpsc

/-- The private implementation record: the native coordinator shell. -/
private structure MpscImpl where
  native : MpscNative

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
  return ofImpl ⟨native⟩

/-- **Borrowed data offer.** Publishes `item` into the shared data ring without consuming the caller's
reference. Every offer pre-marks a non-scalar payload multi-threaded before admission. Accepted retains one
reference and reports `.accepted`; `.full` and `.closed` retain nothing and drop nothing (the caller's
reference count is unchanged, though a refused non-scalar payload may already have its MT bit set by the
pre-mark). There is no per-item ticket.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def tryOffer {α : Type} (q : @& Mpsc) (item : @& α) : BaseIO OfferOutcome := do
  let r ← offerDataRaw (toImpl q).native item
  let tag : UInt64 := r &&& 3
  if tag == 0 then pure .accepted
  else if tag == 1 then pure .full
  else pure .closed

/-- **Bounded owner data take.** Moves up to `max` queued data items out in FIFO order into one batch, or
reports an open-and-empty queue or a closed/drained queue; `max = 0` is `.empty`. A taken batch is charged to
`inFlight` until the owner settles it with `settleInFlight`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def takeDataBatch {α : Type} (q : @& Mpsc) (max : Nat) : BaseIO (BatchOutcome α) :=
  takeDataBatchRaw (toImpl q).native (natToUInt64 max)

/-- Account settled owner processing: subtract `min count inFlight` and return the remaining in-flight count.
Never drops a payload. **Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def settleInFlight (q : @& Mpsc) (count : Nat) : BaseIO UInt64 :=
  settleInFlightRaw (toImpl q).native (natToUInt64 count)

/-- **Idempotent destroy tombstone.** Closes admission and releases residual ready payloads exactly once
outside the coordinator mutex; items already moved into an owner batch belong to the owner and are untouched.
Repeated destroy drops nothing further. **Awaitability:** plumbing — runtime plumbing/registry substrate; not
machine-awaitable. -/
def destroy (q : @& Mpsc) : BaseIO Unit :=
  destroyRaw (toImpl q).native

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

end Mpsc

end LeanIn.Runtime.LaneHandoff
