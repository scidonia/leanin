module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: cyclic callback invocation (MC6)

Two callbacks invoking each other are refused: a callback cannot invoke itself directly or through
another callback.
-/

namespace McCycle

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcCycleHost (c : Unit) : Unit raises McSessionError := do
  callback first : Unit := do
    await (callback second)
    return ()
  callback second : Unit := do
    await (callback first)
    return ()
  await (callback first)
  return ()

end McCycle
