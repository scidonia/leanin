module

public import Std
public import LeanIn.Async.Op


public section
/-!
# The runtime-neutral representation of a compiled machine

A compiled `async` machine's generated states are resumed through two things: the effect interface it
suspends on, and the completion it ends through. This module states both in terms a backend can use without
naming the LeanIn runtime, so a second backend — `LeanIn.Async.StdAsync` — drives the same generated
`run` while remembering nothing of `LeanIn.Runtime`, `LeanIn.Task` or the scheduler.

A compiled body can also await a pending computation. `Machine.awaitOp` is that awaiting form stated
neutrally: the route and the pending computation are the backend's, selected by an `Awaitable` instance, so
the same body can be driven by the LeanIn executor or by `Std.Async`. The LeanIn instance is the existing
`LeanIn.Async.awaitOp`; `LeanIn.Async.StdAsync` supplies the stock-runtime instance.

The LeanIn adapter stays where it was: `LeanIn.Async.Op.leanIn` builds the interface over a
`LeanIn.Runtime.Conn`, and `LeanIn.Async.awaitOp` starts a LeanIn `Task.Async` from the executor's inject.
-/

namespace LeanIn.Async

/-- The two terminal channels of a compiled machine: a successful result and an ordinary failure. The
callback syntax exposes this continuation directly; a result-bearing `async def` hides it behind the public
entry its backend generates. -/
structure Completion (α : Type) where
  /-- Deliver the machine's result. -/
  done : α → IO Unit
  /-- Deliver the machine's ordinary failure. -/
  fail : IO.Error → IO Unit

/-- A compiled machine's neutral entry: the connection is the effect interface and the machine ends through
`Completion`. A generated `run` with its own parameters applied has this shape when the declaration's
connection parameter is `LeanIn.Async.Op.Interface`. -/
abbrev MachineEntry (α : Type) := Op.Interface → Completion α → IO Unit

namespace Machine

/-- **A backend's awaiting capability.** `ρ` is the route a backend needs to start a pending computation, `op`
is that computation, and `α` is the result the machine's continuation receives. The instance for a route and
computation chooses the backend, so the compiled body names neither the LeanIn executor nor `Std.Async`. -/
class Awaitable (ρ : Type) (op : Type) (α : outParam Type) where
  /-- Start `op` under the route, deliver its result to `resume`, and deliver a failure that has no result value
  to `fail` — the machine's failure channel. A backend whose computation carries its failure in the value
  (`Task.EAsync`, `Std.Async.Async`) resumes with that value; `fail` is for a continuation that throws, and a
  backend may keep its own propagation instead (the LeanIn instance does). -/
  await : ρ → op → (α → IO Unit) → (IO.Error → IO Unit) → IO Unit

/-- **The backend-neutral awaiting form.** A compiled body writes
`await (LeanIn.Async.Machine.awaitOp push op)`; the generator appends the machine's continuation and its
failure channel, and the `Awaitable` instance for the route and computation starts it. The continuation
receives the computation's own result type unchanged — an `EAsync`'s `Except` stays in the value, and
`Std.Async.Async`'s failure, which is its value's `Except`, does too. -/
def awaitOp {ρ op α : Type} [Awaitable ρ op α] (push : ρ) (op : op) (resume : α → IO Unit)
    (fail : IO.Error → IO Unit) : IO Unit :=
  Awaitable.await push op resume fail

end Machine

end LeanIn.Async
