module

public import Std

public section
/-!
# The runtime's firing-lane provenance

A step's owner origin is a fact about the thread it is firing on, not a value its context carries. The runtime's
concrete loop entries are the only code that can install that fact: each binds the thread it launches to the
lane it serves, for exactly as long as the loop runs, and removes the binding on the way out.

The binding is one thread-local slot in `c/netuv.c`: the executor instance, the normalized worker index and a
presence flag, stored as fixed-width 64-bit words. No lock and no OS thread id is read by a lookup, a predicate
or a binding change, and thread exit needs no cleanup because a new thread starts unbound. Executor instance
serials and worker counts are small in-process values, far below the 64-bit bound; a `Nat` above it would be
compared through its low 64 bits.

This module is internal. It is not imported by `LeanIn` and is imported only with a plain `import`, so its names
do not appear on any supported public surface. `Executor.recordCarrierTid` reads the binding to report a
carrier's own TID, and `OwnerStop.firesOnRegisteredLane?` reads it to answer one `Option Bool`; neither exposes
the binding itself.
-/

namespace LeanIn.Sched
namespace LaneProvenance

@[extern "np_lane_set"] private opaque npLaneSet (inst index : UInt64) : BaseIO Unit
@[extern "np_lane_clear"] private opaque npLaneClear : BaseIO Unit
@[extern "np_lane_bound"] private opaque npLaneBound : BaseIO Bool
@[extern "np_lane_inst"] private opaque npLaneInst : BaseIO UInt64
@[extern "np_lane_index"] private opaque npLaneIndex : BaseIO UInt64
@[extern "np_lane_is"] private opaque npLaneIs (inst index : UInt64) : BaseIO Bool
@[extern "np_lane_is_instance"] private opaque npLaneIsInstance (inst : UInt64) : BaseIO Bool
@[extern "np_lane_classify"] private opaque npLaneClassify (inst index : UInt64) : BaseIO UInt8

/-- **The calling thread's lane binding compared with one `(instance, worker)` identity**: no binding, a binding
on another executor, a binding on another worker of the same executor, or the exact pair. -/
public inductive LaneClass where
  /-- The calling thread is not bound to a lane. -/
  | unbound
  /-- The calling thread is bound to another executor's lane. -/
  | otherExecutor
  /-- The calling thread is bound to another worker of the same executor. -/
  | otherWorker
  /-- The calling thread is bound to exactly the compared lane. -/
  | exact

/-- **Whether the calling thread is bound to a runtime lane.** -/
public def isBound : BaseIO Bool :=
  npLaneBound

/-- **Whether the calling thread is bound to a lane of executor `inst`**, on any worker. -/
public def isInstance (inst : Nat) : BaseIO Bool :=
  npLaneIsInstance inst.toUInt64

/-- **Whether the calling thread is bound to exactly lane `(inst, index)`.** -/
public def isLane (inst index : Nat) : BaseIO Bool :=
  npLaneIs inst.toUInt64 index.toUInt64

/-- **Classify the calling thread's lane binding against `(inst, index)`** in one thread-local read. -/
public def classify (inst index : Nat) : BaseIO LaneClass := do
  match ← npLaneClassify inst.toUInt64 index.toUInt64 with
  | 0 => pure .unbound
  | 1 => pure .otherExecutor
  | 2 => pure .otherWorker
  | _ => pure .exact

/-- **The lane the calling thread is currently bound to**, as its executor instance and normalized worker index,
or `none` when it is not running a runtime lane. -/
public def currentLane? : BaseIO (Option (Nat × Nat)) := do
  if ← npLaneBound then
    let inst ← npLaneInst
    let index ← npLaneIndex
    pure (some (inst.toNat, index.toNat))
  else
    pure none

/-- **Run `k` while the calling thread is the firing lane `(instance, index)` of a runtime loop**, restoring the
binding the thread had before, and pass `k` the calling thread's own tid read once for the binding. The thread id
recorded is the calling thread's own, read here; there is no thread-id parameter, so this cannot name another
thread, and the binding is restored when `k` returns or throws, so a lane's provenance cannot outlive the loop that
installed it. Only concrete runtime driver entries call this; it is not on any supported public surface. -/
public def withLaneTid (inst index : Nat) (k : UInt64 → IO β) : IO β := do
  let tid ← IO.getTID
  let previousBound ← npLaneBound
  let previousInst ← if previousBound then npLaneInst else pure 0
  let previousIndex ← if previousBound then npLaneIndex else pure 0
  npLaneSet inst.toUInt64 index.toUInt64
  try
    k tid
  finally
    if previousBound then
      npLaneSet previousInst previousIndex
    else
      npLaneClear

/-- **Run `k` while the calling thread is the firing lane `(instance, index)` of a runtime loop**, restoring the
binding the thread had before. Only the calling thread's binding changes, and no thread id is read or passed, so
`k` cannot name another thread; the previous binding is restored when `k` returns or throws, so a lane's
provenance cannot outlive the loop that installed it. Only concrete runtime driver entries call this; it is not
on any supported public surface. -/
public def withLane (inst index : Nat) (k : IO β) : IO β :=
  withLaneTid inst index fun _ => k

end LaneProvenance
end LeanIn.Sched

end
