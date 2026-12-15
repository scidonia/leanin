module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: a machine-call await across raise types

A machine family has one raise type. This probe declares a caller raising `SessionError` that awaits
a callee raising `ConverseError`; elaboration must fail with a diagnostic naming both raise types and
the one-raise-type-per-family boundary. `tests/vm-errors-contract.sh VE4` asserts that refusal; a
passing elaboration of this file fails the scenario.
-/

namespace VmErrorsProbeCrossE

inductive SessionError where
  | settlementRefused

inductive ConverseError where
  | teardownWithOpenStretch

async def crossCallee (c : Unit) : Unit raises ConverseError := do
  throw ConverseError.teardownWithOpenStretch

async def crossCaller (c : Unit) : Unit raises SessionError := do
  await (crossCallee.run ())
  return ()

end VmErrorsProbeCrossE
