module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Net

public section
/-!
# Serving on several carriers

The listener is bound inside the program `runCarriersWait` runs, so the bind lands on a carrier and that
carrier's own shim context owns the listener and its accepted connections. `runCarriersWait` starts `p`
executor carriers for workers `0 … p-1`; each carrier adopts, drives and frees its own shim loop context, so a
timer or signal a step arms on that carrier is delivered by that carrier's loop. The program's root goes on the
shared inject and any free carrier takes it.

**Where a connection runs.** Its submissions stay bound to the listener's context, so an operation from a
handler on another worker still reaches the loop that accepted it. The body captures its shared executor route
in its first step, and asynchronous completions use that route so the suspended body resumes on a carrier
rather than on the loop's callback thread. The accept chain stays on the carrier that ran it; the
handler is a carrier step, not a loop thread. The pool is widened; a single connection's protocol state machine
is not split across two loops.

The completion wait polls rather than parking on the carriers' condition variable: a push uses `notifyOne`, and
a caller competing for that wake can leave the intended carrier asleep. It polls the carriers as well, so a
carrier that ends before the program finishes ends the wait, and its failure is raised by the join.
-/

namespace LeanIn.Runtime

/-- Spawn a computation on the shared inject, so a carrier other than the spawning one may take it. The
completion also takes the shared route: the awaiter may be on another carrier (or parked on a handle), and a
local completion would strand it there. -/
def spawnShared (e : Executor cap) (a : Task.Async α) : IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let it := Task.Item.ofIndexed (some cancel)
    (fired cancel e a (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resumeShared v))
  e.pushInject (Task.Item.sendable it)
  return ⟨cell, cancel⟩

/-- The accept loop with shared dispatch: an accepted connection is served through `Conn.serveBody` and
spawned on the shared inject. The loop itself stays on the carrier that ran its first step. -/
partial def serveForeverShared (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let c ← Listener.accept l hooks
  let _ ← monadLift (spawnShared e (Conn.serveBody body c))
  serveForeverShared hooks e l body

/-- Serve exactly `n` connections with shared dispatch, then await all of them. -/
def serveNJoinShared (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener) (n : Nat)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for _ in List.range n do
    let c ← Listener.accept l hooks
    let h ← monadLift (spawnShared e (Conn.serveBody body c))
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

/-- **Run `a` on `p` carriers and wait for it.** The caller does not park on the carriers' condition
variable: it polls the program's completion cell, so a `notifyOne` meant for a worker cannot be taken by the
caller. The poll also watches the carriers themselves (`Carriers.anyFinished`), so a carrier that ends before the
program completes — an exception escaping its shift — ends the wait instead of leaving the caller polling for a
completion that cannot arrive. The carriers are stopped and joined on every exit after they start, and a worker's
own failure is raised by the join rather than reported as a clean run; a carrier that left without a result
surfaces as the existing no-result error. -/
def runCarriersWait (e : Executor cap) (p : Nat) (a : Task.Async α) : IO (Carriers cap × α) := do
  if p == 0 then throw (.userError "Runtime.runCarriersWait: at least one carrier is required")
  let c ← startCarriersFrom e 0 p
  -- Everything after startup — allocating the completion cell, clearing the flag, building and pushing the root's
  -- item, the wait, and reading the result — is under one cleanup: any failure stops the carriers it started and
  -- joins them before it is propagated. `Carriers.join` awaits every thread before raising, so a failure does not
  -- skip the carriers after the one that reported it.
  try
    let done ← Std.Mutex.new (none : Option α)
    e.clearFinished
    let cancel ← Task.Cancel.new
    let finish : α → Task.Ctx → IO Unit := fun v _ => do
      let (_, failure) ← Task.Cancel.settle cancel .completed
      done.atomically do set (some v)
      e.noteFinished
      if let some e := failure then throw e
    let it := Task.Item.ofIndexed (some cancel) (fired cancel e a finish)
    e.pushInject (Task.Item.sendable it)
    -- **Stop waiting when the program finishes, or when a carrier leaves.** Polling only the program's own cell
    -- would wait forever if a carrier raised: the exception ends that thread and nothing then delivers the
    -- completion. The cadence is `Executor.waitFinished`'s — one millisecond between reads, and no wait on `e.cv`,
    -- because a push wakes one waiter and the caller competing for that wake would leave a carrier asleep.
    let mut waiting := true
    while waiting do
      let finished ← done.atomically do return (← get).isSome
      if finished then waiting := false
      else if ← c.anyFinished then waiting := false
      else IO.sleep 1
    -- Read the result after the wait only: a completion recorded while a carrier is leaving is still returned,
    -- and a carrier that left without one surfaces as the existing no-result error.
    match ← done.atomically do return (← get) with
    | some v => return (c, v)
    | none => throw (.userError "runCarriersWait: no result")
  finally
    -- A stop that throws must not skip the join: joining is what awaits every carrier and surfaces a worker's
    -- failure, so it is attempted unconditionally.
    try
      c.stop
    finally
      c.join

end LeanIn.Runtime
end
