module

public import LeanIn.Sched.Executor
public import LeanIn.Sched.LaneProvenance
public import LeanIn.Runtime.Io

public section
/-!
# The runtime's own driver loops

A lane's provenance is installed here, by the concrete loop that runs it: the carrier shift binds the worker it
was launched for, and the caller-thread driver entries bind fixed worker `0`, each for exactly its own loop and
no caller continuation. The `LaneProvenance` binding entries are the only writers of that binding; these entries
are their only callers.

This module is internal. It is not imported by `LeanIn` and `LeanIn.Runtime.Basic` imports it with a plain
`import`, so its names are not on any supported public surface; the public runtime entries in
`LeanIn.Runtime.Basic` delegate to these loops.
-/

namespace LeanIn.Runtime
namespace Driver

/-- **The runtime's complete owner wake: the default context's wheel wake and every registered carrier loop.** A
parked owner sits in one of two places, and the executor holds no handle to either: a carrier loop the shim
registered, which `Io.wakeCarrierLoops` reaches, or the default context a `blockOnIo` driver owns, which that
registry does not contain and whose park only the wheel wake ends. `Executor.setCarrierWake` installs this one
callback, so the close and an accepted foreign commit release every owner park through the same bounded wake
rather than through a second registry.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def wakeOwnerLoops : BaseIO Unit := do
  npUvWheelWake
  Io.wakeCarrierLoops

/-- Run one item on the driver's own thread, reading the driver's clock around it when the executor is
metered and never otherwise. -/
private def fireAt (e : Sched.Executor Task.Item cap) (now : IO Nat) (it : Task.Item) : IO Unit := do
  if e.isMetered then
    let t0 ← now
    it.fire
    let t1 ← now
    e.accrueAt 0 (t1 - t0)
  else it.fire

/-- **Fire a root on the calling thread as worker `0`.** `runFresh` fires its root inline before it drives the
loop, so the binding that makes the root's owner origin genuine has to cover that fire itself.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def fireRoot (e : Sched.Executor Task.Item cap) (it : Task.Item) : IO Unit :=
  LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
    e.fireMetered 0 (fun idx item => item.fireWith idx) it

/-- **A carrier's shift**, bound to the worker it was launched for.

Take or park, until `stopping` is seen with nothing left to take; `fire` is the caller's, because what an item
is and how it runs belong to the layer above. A stop is a *drain*: when the flag is seen, the loop takes and
fires once more until `takeFor` returns `none`, through the same owner-checked pass `Executor.drainAfterStop`
gives the runtime carrier, and only then leaves. That pass is not a courtesy: the empty take that observed the
flag can precede a foreign push's append, and it is what serves an item that push was already accepted for.

The loop's first act is to record this carrier's own TID in its metric, through the runtime binding that names
the lane; there is no other way to write that metric.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def carrierShift (e : Sched.Executor Task.Item cap) (fire : Nat → Task.Item → IO Unit) (i : Nat)
    (lp : Io.CarrierLoop) : IO Unit :=
  let owner := e.workerId i
  LeanIn.Sched.LaneProvenance.withLaneTid e.ownerInstanceId owner.index fun tid => do
    e.recordCarrierTidAt owner.index tid
    let mut go := true
    while go do
      match ← e.takeFor i with
      | some x => e.fireMetered i fire x
      | none   =>
        if ← e.isStopping then
          e.drainAfterStop owner i fire
          go := false
        else
          let drove ← lp.driveOnce true
          match ← e.takeFor i with
          | some x => e.fireMetered i fire x
          | none   =>
            if ← e.isStopping then
              e.drainAfterStop owner i fire
              go := false
            else
              if drove then pure ()
              else
                let _ ← e.park i
                pure ()

/-- **Drive worker `0`'s loop on the caller's thread** until `finished` holds, with a hook for a driver that
has somewhere to advance to, bound to worker `0` for the whole call.

This is the single-carrier claim as code: there is no other thread to hand the wait to, so the caller runs the
item itself and parks in `Executor.workWith` when nothing is ready. That park is the protocol's — the
predicate is re-checked under the same lock a push notifies under — so a completion arriving while this thread
is parked wakes it rather than being lost.

`idle` reaches `Executor.workWith`, which asks it only when the queue is empty while the executor still runs,
so a driver with nothing to advance to behaves exactly as before. `now` is read around each item's run when
the executor is metered, and never otherwise.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def blockOnWith (e : Sched.Executor Task.Item cap) (now : IO Nat) (idle : IO Bool)
    (finished : IO Bool) : IO Unit :=
  LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
    let mut go := true
    while go do
      if ← finished then go := false
      else
        match ← e.workWith idle with
        | some it => fireAt e now it
        | none    =>
          -- The queue is empty *and* the executor is stopping, which for a worker is the end of its shift and
          -- for the driver is not the end of anything. A stopped executor can still hold work in the form of
          -- continuations registered on leaves — those are not in a queue by construction, because an awaited
          -- leaf yields and enqueues nothing — so ending the driver here abandons them, and every task waiting
          -- on one hangs forever.
          --
          -- Waiting instead is the drain the model's shutdown states ("set `stopping`, notify all, drain"): a
          -- completion arrives through a route, which enqueues and notifies, so the wait wakes with work to
          -- take or with the value the caller is waiting for. The bound on a drain that cannot finish is a
          -- deadline, which is the caller's to impose and W7's to make cheap.
          --
          -- **Await the drain on the executor condition, not a timed poll.** A program can finish on another
          -- carrier while this driver is the one waiting; the one completion token `noteFinished` records is
          -- consumed by whichever wait releases first. `finished` is level-triggered and rechecked here, and
          -- when it is false `waitForDrainWork` parks until work, a wake, an owner-poll prompt, the completion
          -- level, or worker `0`'s readiness arrives; `stopping` alone is not its readiness predicate, so an
          -- unfinished drain does not spin.
          unless (← finished) do e.waitForDrainWork

/-- **Drive worker `0`'s loop on the caller's thread, and the I/O loop with it**, bound to worker `0` for the
whole call.

When the queues are empty the driver does not park on the executor's condvar: it takes the loop over
(`Io.takeover`) and *pumps* it (`Io.driveOnce`), so a socket completion or a timer is serviced by the same thread
that runs the continuations it produces — the loop and the handler share one thread, with no handoff to a second
worker. With nothing to drive — no listener, no timer — it falls back to the executor's own park, so a program
that does no I/O behaves exactly as before. The flag is released on the way out so a later entry can start a
pump again.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def blockOnIo (e : Sched.Executor Task.Item cap) (now : IO Nat) (finished : IO Bool) : IO Unit :=
  LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
    -- The default-context driver parks in a loop the CarrierLoop registry does not contain, so this entry
    -- installs the runtime's complete owner wake before it drives: a close or an accepted foreign commit must
    -- reach this park as well as every registered carrier loop's.
    e.setCarrierWake wakeOwnerLoops
    Io.takeover
    try
      let mut go := true
      while go do
        if ← finished then
          -- The program is done, but its last steps may have queued submissions the loop has not yet applied —
          -- a final write or the `Io.close` that ends a connection. Flush them now, but only when a listener is
          -- bound: an accepted connection is owed its bytes or its FIN, and a program with no listener has
          -- nothing the loop owes anyone, so the flush would only build a loop nobody uses.
          if (← Io.hasListener) then
            let _ ← npUvRunNowait
            let _ ← npUvRunNowait
          go := false
        else
          match ← e.takeFor 0 with
          | some it => fireAt e now it
          | none   =>
            -- Always pump when the queues are empty, stopping or not: a stop is a *drain*, and the in-flight
            -- completions that finish it arrive only if the loop is still being driven. Parking on the condvar
            -- here instead is the hang the two-thread shape avoided by keeping its loop thread alive through the
            -- drain. Only when the pump reports the loop stopped or nothing to drive does the driver re-enter
            -- its wait on the executor condition below.
            let drove ← Io.driveOnce true
            if !drove then
              -- **The stopping drain waits on the executor condition, not a timed poll.** `waitForDrainWork`
              -- releases on ready work, a wake token, the completion level, or worker `0`'s readiness, and never
              -- on `stopping` alone; before the close the park is the ordinary unbounded `waitForWork`.
              if ← e.isStopping then e.waitForDrainWork else e.waitForWork
    finally
      Io.releaseDriver

/-- **Drive a caller-owned carrier loop on the calling thread**, bound to worker `0` for the whole call. The
shape of `blockOnIo` with the caller's own loop in place of the default context: while the executor has nothing
to run, drive that loop once; when it has nothing to drive either, park on the executor's own condition
variable. On finish, run the loop's context twice without parking so the last submissions a step queued — a
final write or the close that ends a connection — are applied before the loop is released.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def blockOnCarrierLoop (e : Sched.Executor Task.Item cap) (lp : Io.CarrierLoop) (now : IO Nat)
    (finished : IO Bool) : IO Unit :=
  LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
    -- A carrier parked in its own loop poll is not reached by the executor's condition variable, and an accepted
    -- foreign owner-stop commit now runs this wake after publishing the item. This driver parks the calling
    -- thread in the loop it owns, so it installs the runtime's complete owner wake before the loop is used;
    -- `runFresh` reaches this driver without the shared entry below, and the set is idempotent for `runOn`.
    e.setCarrierWake wakeOwnerLoops
    let mut go := true
    while go do
      if ← finished then
        let _ ← npUvCtxRunNowait lp.nativeHandle
        let _ ← npUvCtxRunNowait lp.nativeHandle
        go := false
      else
        match ← e.takeFor 0 with
        | some it => fireAt e now it
        | none   =>
          let drove ← lp.driveOnce true
          if !drove then
            -- The same stopping drain wait as `blockOnIo`: ready work, a completion wake, an owner-poll prompt
            -- or worker `0`'s readiness releases the park, never `stopping` alone.
            if ← e.isStopping then e.waitForDrainWork else e.waitForWork

end Driver
end LeanIn.Runtime

end
