module

public import Std.Time
public import Std.Async.Basic
public import LeanIn.Async.Machine


public section
/-!
# The `Std.Async` driver for a compiled machine

A compiled machine suspends by submitting an operation to `LeanIn.Async.Op.Interface` and continues through
the callback it is given. This module supplies the second backend for that interface: `Ops` states the four
operations as `Std.Async` computations, `Ops.interface` adapts them to the machine's callback shape, and
`drive` runs a machine's generated entry and hands back a computation that completes with the machine's
result or failure.

**The neutral representation.** The machine this drives is `LeanIn.Async.MachineEntry`: the interface
and `Completion`, with no LeanIn runtime type in it. Nothing in this module imports `LeanIn.Runtime`,
`LeanIn.Task` or the scheduler, and the interface it builds is the same one `LeanIn.Async.Op.leanIn` builds
over a LeanIn connection.

**Where each step runs.** The machine's first step runs while the driver computation's `BaseIO` part runs.
An `Std.Async.Async` represented as `.pure` resumes the machine inline; a task-backed `.ofTask` resumes it in a
task chained to that computation, after it resolves. The driver neither
starts nor polls the stock loop; the caller runs the returned computation, for example with
`Std.Async.Async.block`.

**The close channel.** The interface's close reports only whether the connection was released, so `Ops.close`
carries no separate error value: a failed close reports `false` to the machine, which then raises its close
failure. A backend that needs the native error at the caller keeps it where it creates the close computation.

**Awaiting a pending computation.** A compiled body's `await (LeanIn.Async.Machine.awaitOp push op)` is
resolved by the `LeanIn.Async.Machine.Awaitable` instance declared here: the route is `Unit` (the stock
runtime needs no inject) and the computation is a `Std.Async.Async`, so the suspension runs on the stock
runtime and the machine's continuation receives its `Except IO.Error` result to match on. The generic
`LeanIn.Async.Machine.Awaitable (LeanIn.Async.Machine.ContextRoute L Unit)` instance ignores the local value,
so compiled lowering to `Machine.awaitOp (Machine.ContextRoute.mk __asyncLocal push) op` resolves for any `L`
without a LeanIn `Task` import. A step that throws after the await goes to the machine's failure channel.

**A continuation that throws.** The interface's callbacks return `IO Unit`, so a machine step that throws has
no channel of its own. `Ops.interface` delivers it to the sink its caller supplies, and `drive` supplies the
machine's `Completion.fail`, so such a step fails the driver computation instead of being dropped by the task
that ran it. Only the first completion resolution is kept.
-/
namespace LeanIn.Async.StdAsync

open LeanIn.Async.Op

/-- The four operations a compiled machine submits, as `Std.Async` computations. An `Async` failure is the
operation's failure; an `Ops` implementation owns how a read's duration and a close are realized over its
source. -/
structure Ops where
  /-- Read up to `maxBytes`, waiting at most `duration`; `none` reports a stall, `some (.ok none)` an end of
  stream, `some (.ok (some bytes))` data, and `some (.error e)` a read failure. -/
  read : Std.Time.Millisecond.Offset → UInt64 → Std.Async.Async ReadResult
  /-- Write one chunk. -/
  send : ByteArray → Std.Async.Async Unit
  /-- Write the chunks in order. -/
  sendAll : Array ByteArray → Std.Async.Async Unit
  /-- Release the connection; a failure reports `false` to the machine's close. -/
  close : Std.Async.Async Unit

/-- Start `a` and run `ok` or `err` when it resolves. A computation already resolved as a value runs the
callback in-step; one handed back as a task runs it in a task chained to that one. -/
private def attach {α : Type} (a : Std.Async.Async α) (ok : α → IO Unit)
    (err : IO.Error → IO Unit) : IO Unit := do
  match ← Std.Async.BaseAsync.toRawBaseIO a with
  | .pure (.ok v) => ok v
  | .pure (.error e) => err e
  | .ofTask t =>
    IO.chainTask t fun r =>
      match r with
      | .ok v => ok v
      | .error e => err e

/-- Run `act`, delivering a thrown `IO.Error` to `onError`. -/
private def guarded (onError : IO.Error → IO Unit) (act : IO Unit) : IO Unit :=
  try act catch e => onError e

/-- Start a `Std.Async` computation and deliver its `Except IO.Error` result to `resume`; a throw from
`resume` goes to `fail`. The instance below and any caller awaiting a stock computation share this one
resumption shape. -/
def awaitResult {α : Type} (a : Std.Async.Async α) (resume : Except IO.Error α → IO Unit)
    (fail : IO.Error → IO Unit) : IO Unit :=
  attach a (fun v => guarded fail (resume (.ok v))) (fun e => guarded fail (resume (.error e)))

/-- The `Std.Async` backend of the neutral awaiting form: the route is `Unit` — the stock runtime needs no
inject — and the pending computation is a `Std.Async.Async`. Its `Except IO.Error` result is delivered to the
machine unchanged, and a continuation that throws goes to the machine's failure channel. -/
instance {α : Type} :
    LeanIn.Async.Machine.Awaitable Unit (Std.Async.Async α) (Except IO.Error α) where
  await := fun _ a resume fail => awaitResult a resume fail

/-- The `Std.Async` backend for a context route: generic over the local type `L` and ignoring it, because the
stock runtime has no ambient context. The underlying route is `Unit` and the computation's `Except IO.Error`
result is delivered unchanged through `awaitResult`. This module stays free of `LeanIn.Task`/runtime imports. -/
instance {L : Type} {α : Type} :
    LeanIn.Async.Machine.Awaitable (LeanIn.Async.Machine.ContextRoute L Unit)
      (Std.Async.Async α) (Except IO.Error α) where
  await := fun _ a resume fail => awaitResult a resume fail

/-- **The machine's interface over `Std.Async` operations.** `onError` receives an error thrown by the
machine's continuation, which the interface's callback shape has no channel for. -/
def Ops.interface (ops : Ops) (onError : IO.Error → IO Unit) : Interface where
  readFn := fun d n resume =>
    attach (ops.read d n) (fun r => guarded onError (resume r))
      (fun e => guarded onError (resume (some (.error e))))
  sendFn := fun bytes resume =>
    attach (ops.send bytes) (fun _ => guarded onError (resume (.ok ())))
      (fun e => guarded onError (resume (.error e)))
  sendAllFn := fun chunks resume =>
    attach (ops.sendAll chunks) (fun _ => guarded onError (resume (.ok ())))
      (fun e => guarded onError (resume (.error e)))
  closeFn := fun resume =>
    attach (ops.close) (fun _ => guarded onError (resume true))
      (fun _ => guarded onError (resume false))

/-- **Drive a compiled machine on the stock runtime.** `start` is the machine's generated entry with its own
parameters applied; the returned computation completes with the machine's result or failure. -/
def drive {α : Type} (ops : Ops) (start : MachineEntry α) : Std.Async.Async α := do
  -- `Option` is what makes the promise constructible for any result type: `Promise.new` needs a `Nonempty`
  -- instance, and `Except IO.Error α` has none in general while `Option _` always does.
  let p ← (IO.Promise.new : BaseIO (IO.Promise (Option (Except IO.Error α))))
  let fail : IO.Error → IO Unit := fun e => p.resolve (some (.error e))
  let started ← (start (ops.interface fail)
    { done := fun v => p.resolve (some (.ok v)), fail := fail }).toBaseIO
  match started with
  | .error e => Std.Async.Async.ofExcept (.error e)
  | .ok () =>
    let resolved : Task (Except IO.Error α) :=
      (p.result?).map (sync := true) (fun
        | some (some (.ok v)) => .ok v
        | some (some (.error e)) => .error e
        | none | some none =>
          .error (IO.userError "LeanIn.Async.StdAsync.drive: the machine's completion was dropped"))
    Std.Async.Async.ofAsyncTask resolved

end LeanIn.Async.StdAsync

end
