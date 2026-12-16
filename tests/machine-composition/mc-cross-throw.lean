module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: a callback throwing a different raise type (MC5)

A callback body throws a value of a type other than the enclosing declaration's raise type
`McSessionError`; elaboration must fail with a type-mismatch diagnostic relating the thrown
`McConverseError` value to the expected enclosing fail channel.
-/

namespace McCt

inductive McSessionError where
  | sessionRefused

inductive McConverseError where
  | teardownRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

instance : LeanIn.Runtime.IntoRaise McConverseError where
  ofIOError _ := .teardownRefused

instance : LeanIn.Runtime.OutOfRaise McConverseError where
  toIOError
    | .teardownRefused => .userError "McConverseError.teardownRefused"

async def mcThrowHost (c : Unit) : Unit raises McSessionError := do
  callback bad : Unit := do
    throw McConverseError.teardownRefused
  await (callback bad)
  return ()

end McCt
