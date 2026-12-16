module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: invocation of an undeclared callback (MC6)

An invocation of a callback name with no declaration in the enclosing `async def` is refused with
the unknown callback name and the no-declaration relation.
-/

namespace McUnknown

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcUnknownHost (c : Unit) : Unit raises McSessionError := do
  await (callback missing)
  return ()

end McUnknown
