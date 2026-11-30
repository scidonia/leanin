module

public import LeanIn.Task.Basic
public import LeanIn.Sched.Executor


public section
/-!
# Awaiting a pending computation from a compiled machine

A compiled `async` body is a plain `IO` step, so it has no firing `Ctx` of its own. Everything the effect set
already accepts is expressed as a raw operation whose completion the runtime delivers, or as another compiled
machine's `run` with the caller's continuation as its last argument. A pending `Task.Async` owned by another
package — a NATS publish, a request/reply, a flush — has neither shape, and the classifier rejects it with
`async: unsupported effect`.

`awaitOp` is the one public form that closes that gap. It takes the executor's inject and the pending
computation, starts the computation as one step under a fresh cancellation token, and resumes the machine with
the computation's own result. The routes on that step are the inject: a machine body has no worker of its own
to be local to, and `Ctx.resume` must name a queue that may be pushed from the thread delivering a
continuation. Synchronous completions resume in-step; a suspension delivers its continuation through the same
inject.

The generated machine lowers `await (LeanIn.Async.awaitOp push op)` to
`LeanIn.Async.awaitOp push op cont`. The resume value is `op`'s result type, which the compiler does not know
from the effect, so a binding that lives into the next state is ascribed:

```lean
async def fetch (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (op : LeanIn.Task.EAsync IO.Error ByteArray) : ByteArray := do
  let answer : Except IO.Error ByteArray := await (LeanIn.Async.awaitOp push op)
  match answer with
  | .ok bytes => return bytes
  | .error e => throw e
```

Cancellation is the operation's own: the stop handle a transport operation takes is what a caller resolves.
This form creates the computation's token, but nothing outside can reach it, and it does not cancel a
computation that ignores its stop handle.

The computation runs with an **empty ambient `Local`**. A machine body has no firing context of its own, so a
request id, deadline or trace a caller installed on the computation that started the machine is not visible
inside the operation. An operation that needs one takes it as a parameter, which is also how the transport
operations take their stop handle.
-/

namespace LeanIn.Async

/-- **Suspend a compiled machine on a pending computation.** `push` is the executor's inject (the shared
route): the computation starts under a fresh token and every continuation it leaves is delivered through that
inject. `op` is any `Task.Async α`, including a `Task.EAsync ε α` (which is `Task.Async (Except ε α)`), and
`resume` receives its result unchanged. -/
def awaitOp {α : Type} (push : LeanIn.Task.Item → BaseIO Unit)
    (op : LeanIn.Task.Async α) (resume : α → IO Unit) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  -- The machine body has no firing worker, so no route can be local: the inject is the one queue that accepts
  -- a push from whatever thread delivers a continuation. `routeAt` answers the same function for the same
  -- reason — nothing here reads a worker index.
  let ctx : LeanIn.Task.Ctx :=
    { cancel := cancel
      resume := push
      routeAt := fun _ => push
      resumeShared := push
      «local» := {} }
  op.step (fun v _ => resume v) ctx

end LeanIn.Async

end
