module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: callback invocation with arguments (MC6)

A callback invocation supplies an argument; this cut's callback invocation takes no arguments and
must be spelled `await (callback <name>)` only.
-/

namespace McArgs

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcArgsHost (c : Unit) : Unit raises McSessionError := do
  callback reap : Unit := do
    return ()
  await (callback reap extra)
  return ()

end McArgs
