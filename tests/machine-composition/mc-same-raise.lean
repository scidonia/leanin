module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Affirmative control: same-family callbacks elaborate (MC5)

The same two shapes as the refusal probes using only the enclosing raise type `McSessionError`: a
callback awaits a `raises McSessionError` callee and a callback throws a `McSessionError`
constructor. Elaboration must exit 0.
-/

namespace McSame

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcSameCallee (c : Unit) : Unit raises McSessionError := do
  throw McSessionError.sessionRefused

async def mcSameAwaitHost (c : Unit) : Unit raises McSessionError := do
  callback reap : Unit := do
    await (mcSameCallee.run ())
    return ()
  await (callback reap)
  return ()

async def mcSameThrowHost (c : Unit) : Unit raises McSessionError := do
  callback bad : Unit := do
    throw McSessionError.sessionRefused
  await (callback bad)
  return ()

end McSame
