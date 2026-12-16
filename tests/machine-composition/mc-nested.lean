module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: a nested callback declaration (MC6)

A `callback` declaration inside control flow is refused: callback declarations are top-level items
of the enclosing `async def`.
-/

namespace McNested

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcNestedHost (c : Unit) : Unit raises McSessionError := do
  if true then
    callback inner : Unit := do
      return ()
  return ()

end McNested
