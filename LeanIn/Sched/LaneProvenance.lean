module

public import Std
public import Std.Sync.Mutex

public section
/-!
# The runtime's firing-lane provenance

A step's owner origin is a fact about the thread it is firing on, not a value its context carries. The runtime's
concrete loop entries are the only code that can install that fact: each binds the thread it launches to the
lane it serves, for exactly as long as the loop runs, and removes the binding on the way out.

This module is internal. It is not imported by `LeanIn` and is imported only with a plain `import`, so its names
do not appear on any supported public surface. `Executor.recordCarrierTid` reads the binding to report a
carrier's own TID, and `OwnerStop.firesOnRegisteredLane?` reads it to answer one `Option Bool`; neither exposes
the binding itself.
-/

namespace LeanIn.Sched
namespace LaneProvenance

/-- One thread's live binding: the thread, the executor instance it is running a lane of, and that lane's
normalized worker index. -/
private structure LaneEntry where
  /-- The bound thread. -/
  tid      : UInt64
  /-- The numeric identity of the executor whose lane the thread runs. -/
  inst     : Nat
  /-- The lane's normalized worker index. -/
  index    : Nat

/-- The live bindings, one per thread at most: a thread runs one lane at a time. -/
private initialize laneEntries : Std.Mutex (List LaneEntry) ← Std.Mutex.new []

/-- **The lane the calling thread is currently bound to**, as its executor instance and normalized worker index,
or `none` when it is not running a runtime lane. -/
public def currentLane? : BaseIO (Option (Nat × Nat)) := do
  let tid ← IO.getTID
  laneEntries.atomically do
    return ((← get).find? (fun e => e.tid == tid)).map (fun e => (e.inst, e.index))

/-- **Run `k` while the calling thread is the firing lane `(instance, index)` of a runtime loop**, restoring the
binding the thread had before, and pass `k` the calling thread's own tid read once for the binding. The thread id
recorded is the calling thread's own, read here; there is no thread-id parameter, so this cannot name another
thread, and the binding is removed when `k` returns, so a lane's provenance cannot outlive the loop that
installed it. Only concrete runtime driver entries call this; it is not on any supported public surface. -/
public def withLaneTid (inst index : Nat) (k : UInt64 → IO β) : IO β := do
  let tid ← IO.getTID
  let previous ← laneEntries.atomically do
    let entries ← get
    let previous := (entries.find? (fun e => e.tid == tid)).map (fun e => (e.inst, e.index))
    -- One current lane per thread: a nested entry restores the outer binding on the way out.
    set (⟨tid, inst, index⟩ :: entries.filter (fun e => e.tid != tid))
    return previous
  try
    k tid
  finally
    laneEntries.atomically do
      let entries := (← get).filter (fun e => e.tid != tid)
      set (match previous with
        | some (inst, index) => (⟨tid, inst, index⟩ : LaneEntry) :: entries
        | none                   => entries)

/-- **Run `k` while the calling thread is the firing lane `(instance, index)` of a runtime loop**, restoring the
binding the thread had before. The thread id recorded is the calling thread's own, read here; there is no
thread-id parameter, so this cannot name another thread, and the binding is removed when `k` returns, so a lane's
provenance cannot outlive the loop that installed it. Only concrete runtime driver entries call this; it is not
on any supported public surface. -/
public def withLane (inst index : Nat) (k : IO β) : IO β :=
  withLaneTid inst index fun _ => k

end LaneProvenance
end LeanIn.Sched

end
