module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: a callback awaiting a different raise family (MC5)

A callback has no raise clause and shares the enclosing machine family's raise type. This probe
declares an enclosing host raising `McSessionError` whose callback awaits a callee raising
`McConverseError`; elaboration must fail with a diagnostic naming the callback, the enclosing
declaration, the callee's machine-run name, both raise types, and the one-raise-type-per-family
boundary.
-/

namespace McCm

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

async def mcCrossCallee (c : Unit) : Unit raises McConverseError := do
  throw McConverseError.teardownRefused

async def mcCrossHost (c : Unit) : Unit raises McSessionError := do
  callback reap : Unit := do
    await (mcCrossCallee.run ())
    return ()
  await (callback reap)
  return ()

end McCm
