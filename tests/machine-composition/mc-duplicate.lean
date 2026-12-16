module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: duplicate callback names (MC6)

Two callbacks with the same name in one `async def` are refused: callback names must be unique in
the enclosing `async def`.
-/

namespace McDuplicate

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcDuplicateHost (c : Unit) : Unit raises McSessionError := do
  callback reap : Unit := do
    return ()
  callback reap : Unit := do
    return ()
  await (callback reap)
  return ()

end McDuplicate
