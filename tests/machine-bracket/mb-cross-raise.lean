module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: a finalizer awaiting a different raise family (MB4)

A finalizer shares the enclosing machine family's raise type; a host raising `MbError` whose
finalizer awaits a callee raising `MbOtherError` must be refused with a diagnostic naming the host,
the callee machine, both raise types, and the shared-raise-type rule.
-/

namespace MbRefuse

public section

inductive MbError where
  | sessionRefused

inductive MbOtherError where
  | otherRefused

instance : LeanIn.Runtime.IntoRaise MbError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise MbError where
  toIOError
    | .sessionRefused => .userError "MbRefuse.MbError.sessionRefused"

instance : LeanIn.Runtime.IntoRaise MbOtherError where
  ofIOError _ := .otherRefused

instance : LeanIn.Runtime.OutOfRaise MbOtherError where
  toIOError
    | .otherRefused => .userError "MbRefuse.MbOtherError.otherRefused"

end

end MbRefuse

public async def MbRefuse.otherCallee (c : Unit) : Unit raises MbRefuse.MbOtherError := do
  throw MbRefuse.MbOtherError.otherRefused

public async def MbRefuse.crossHost (c : Unit) : Unit raises MbRefuse.MbError := do
  finally do
    await (MbRefuse.otherCallee.run ())
    return ()
  return ()
