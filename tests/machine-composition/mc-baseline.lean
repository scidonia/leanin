module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Affirmative control: an acyclic top-level callback elaborates (MC6)

A host with one top-level acyclic callback invoked via `await (callback <name>)` elaborates cleanly
in the same invocation as the refusal probes.
-/

namespace McBaseline

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcBaselineHost (c : Unit) : Unit raises McSessionError := do
  callback greet : Unit := do
    return ()
  await (callback greet)
  return ()

end McBaseline
