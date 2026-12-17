module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Machine-bracket declaration dump probe (MB1, MB2)

Elaborates three `async def` hosts: `MbDump.finHost` with a top-level `finally do` item capturing
`alpha`, `beta`, `rec` and `push` in authored order while `unused` and the carried connection `c`
stay uncaptured; `MbDump.pinHost` carried by `LeanIn.Runtime.PinnedConn` with a top-level finalizer;
and `MbDump.plainHost` with the same shape and no `finally` item. Emits `#print` dumps of the
generated finalizer family and the host families. Nothing here runs a machine; the dump is
elaboration output only.
-/

namespace MbDump

public section

/-- The raise vocabulary of the dump hosts. -/
inductive MbError where
  | finalizerRefused

instance : LeanIn.Runtime.IntoRaise MbError where
  ofIOError _ := .finalizerRefused

instance : LeanIn.Runtime.OutOfRaise MbError where
  toIOError
    | .finalizerRefused => .userError "MbDump.MbError.finalizerRefused"

/-- A scripted effect recorder placeholder for the dump hosts; not executed by this probe. -/
structure MbRecorder where
  label : String

/-- One scripted effect: elaborates as an `IO Unit` leaf. -/
def MbRecorder.note (_ : MbRecorder) (_ : String) : IO Unit := pure ()

/-- A finalizer host whose finalizer captures `alpha`, `beta`, `rec` and `push` in authored order;
the carried connection `c` and the authored parameter `unused` are not captured. -/
async def finHost (c : Unit) (alpha : Nat) (unused : String) (beta : Bool)
    (rec : MbRecorder) (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises MbError := do
  finally do
    let _fs : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "finalizer")))
    if alpha == 0 then
      throw MbError.finalizerRefused
    else
      if beta then
        return ()
      else
        return ()
  let _bs : Unit := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.note "body")))
  return alpha

/-- A pinned-body finalizer host: the carried connection is a `PinnedConn` and the finalizer captures
`alpha`, `rec` and `push`. -/
async def pinHost (c : LeanIn.Runtime.PinnedConn) (alpha : Nat) (rec : MbRecorder)
    (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises MbError := do
  finally do
    let _fs : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "pinned-finalizer")))
    if alpha == 0 then
      throw MbError.finalizerRefused
    else
      return ()
  let _bs : Unit := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.note "pinned-body")))
  return alpha

/-- A no-finally control host identical in shape to `finHost` without a `finally` item. -/
async def plainHost (c : Unit) (alpha : Nat) (unused : String) (beta : Bool)
    (rec : MbRecorder) (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises MbError := do
  let _bs : Unit := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.note "plain-body")))
  if beta then
    return alpha
  else
    return alpha

end

end MbDump

#print MbDump.finHost.finally.St
#print MbDump.finHost.finally.step
#print MbDump.finHost.finally.run
#print MbDump.finHost.St
#print MbDump.finHost.step
#print MbDump.finHost.run
#print MbDump.finHost.runWithAbort
#print MbDump.finHost.spawnWithAbort
#print MbDump.finHost.spawnAwaitWithAbort
#print MbDump.finHost.spawn
#print MbDump.finHost.spawnAwait
#print MbDump.finHost
#print MbDump.pinHost.finally.St
#print MbDump.pinHost.finally.step
#print MbDump.pinHost.finally.run
#print MbDump.pinHost.St
#print MbDump.pinHost.step
#print MbDump.pinHost.run
#print MbDump.pinHost.runWithAbort
#print MbDump.pinHost.spawnWithAbort
#print MbDump.pinHost.spawnAwaitWithAbort
#print MbDump.pinHost.spawn
#print MbDump.pinHost.spawnAwait
#print MbDump.pinHost
#print MbDump.plainHost.St
#print MbDump.plainHost.step
#print MbDump.plainHost.run
#print MbDump.plainHost.runWithAbort
#print MbDump.plainHost.spawnWithAbort
#print MbDump.plainHost.spawnAwaitWithAbort
#print MbDump.plainHost.spawn
#print MbDump.plainHost.spawnAwait
#print MbDump.plainHost
