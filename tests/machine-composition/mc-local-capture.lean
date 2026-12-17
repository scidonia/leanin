module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: callback capturing an enclosing local (MC6)

A callback captures a local binding of the enclosing host rather than an authored parameter; this
cut captures only the enclosing declaration's authored parameters.
-/

namespace McLocalCapture

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcLocalCaptureHost (c : Unit) : Unit raises McSessionError := do
  let localNote : Nat := 7
  callback useLocal : Unit := do
    let _seen := localNote
    return ()
  await (callback useLocal)
  return ()

end McLocalCapture
