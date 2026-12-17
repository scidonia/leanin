module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Machine-composition declaration dump probe (MC3)

Elaborates an `async def` host declaring one completion callback `callback inspect : Nat`, with
captured enclosing parameters, an unused parameter and the carried connection, and emits `#print`
dumps of the generated callback family and host family. Nothing here runs a machine; the dump is
elaboration output only.
-/

namespace McDump

public section

/-- The raise vocabulary of the dump host. -/
inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

/-- A scripted effect recorder placeholder for the dump host; not executed by this probe. -/
structure McRecorder where
  label : String

/-- One scripted effect: elaborates as an `IO Unit` leaf. -/
def McRecorder.note (_ : McRecorder) (_ : String) : IO Unit := pure ()

/-- A host with one declared callback that captures `alpha`, `beta`, `rec` and `push`; the carried
connection `c` and the authored parameter `unused` are not captured. -/
async def mcHost (c : Unit) (alpha : Nat) (unused : String) (beta : Bool)
    (rec : McRecorder) (push : LeanIn.Task.Item → BaseIO Unit) : Nat raises McSessionError := do
  callback inspect : Nat := do
    let _marked : Unit := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (rec.note "inspect")))
    if beta then
      return alpha
    else
      throw McSessionError.sessionRefused
  let v : Nat := await (callback inspect)
  return v

end

end McDump

#print McDump.mcHost.inspect.St
#print McDump.mcHost.inspect.step
#print McDump.mcHost.inspect.run
#print McDump.mcHost.St
#print McDump.mcHost.step
#print McDump.mcHost.run
#print LeanIn.Async.CompletionOf
