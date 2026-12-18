module

public import LeanIn
public import LeanIn.Async

public section
/-!
# An external package's machine handlers

Nothing in this file lives inside the `LeanIn` library. It imports the public modules and declares result-bearing
`async def` machines, which is the authoring surface a consumer package — the NATS service package — uses.

`echoHandler` covers the two suspensions an external handler needs: a timer from the runtime's clock seam, and a
pending computation owned by this package (`op`), awaited through `LeanIn.Async.awaitOp` with the executor's
inject. `outerHandler` awaits `echoHandler.run`, which is the generated runner of a machine declared in another
module. `spawnOuter` takes the generated `spawn` handle and joins it.

Failure behavior is the compiled one: `return` delivers the value on the machine's `Completion`, an uncaught
`throw` delivers `.error`, and a path that never reaches a terminal leaves the completion unresolved.
-/

open LeanIn

/-- Await a timer, then a pending operation, and return the payload with the operation's answer appended. The
bound operation result is ascribed because the `awaitOp` effect carries only the author's parameter type. -/
async def echoHandler (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (delay : Std.Time.Millisecond.Offset)
    (op : LeanIn.Task.Async (Except IO.Error ByteArray)) (payload : ByteArray) : ByteArray := do
  let slept : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule delay)
  let answer : Except IO.Error ByteArray := await (LeanIn.Async.awaitOp push op)
  match answer with
  | .ok bytes => return payload ++ bytes
  | .error e => throw e

/-- A machine declared outside the library awaiting another one through its generated `run`. -/
async def outerHandler (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (delay : Std.Time.Millisecond.Offset)
    (op : LeanIn.Task.Async (Except IO.Error ByteArray)) (payload : ByteArray) : ByteArray := do
  let inner : ByteArray := await (echoHandler.run () push clock delay op payload)
  return inner ++ "!".toUTF8

/-- The adjacent single-use spawn and join: the source spells `echoHandler.spawn` then `RawCell.await`; the
compiler lowers the pair to the `spawnAwaitWithAbort` direct continuation with no completion cell; the
explicit cell and result ascriptions still compile and are checked at elaboration. -/
async def spawnOuter (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (delay : Std.Time.Millisecond.Offset)
    (op : LeanIn.Task.Async (Except IO.Error ByteArray)) (payload : ByteArray) : ByteArray := do
  let h : LeanIn.Runtime.RawCell (Except IO.Error ByteArray) :=
    await (echoHandler.spawn push () push clock delay op payload)
  let answer : Except IO.Error ByteArray := await (LeanIn.Runtime.RawCell.await h)
  match answer with
  | .ok bytes => return bytes
  | .error e => throw e

/-- An external service handler: awaits a harness-clock timer, then returns the payload with a suffix. -/
async def serviceEcho (u : Unit) (clock : LeanIn.Runtime.Clock) (payload : ByteArray) : ByteArray := do
  let _slept : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 5)
  return payload ++ "!".toUTF8

/-- An external machine that fails: the completion's failure channel carries the error. -/
async def failingHandler (u : Unit) : ByteArray := do
  let unused := u
  throw (IO.userError "handler-package: sentinel failure")

/-- A caller of the failing machine: the callee's failure reaches this machine's own failure channel. -/
async def outerFailing (u : Unit) : ByteArray := do
  let inner : ByteArray := await (failingHandler.run ())
  return inner
