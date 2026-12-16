module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Acyclic callback chain (MC7)

A host declares `first` before `second`; `first` awaits `(callback second)` without naming `seed`,
while `second` captures the enclosing parameter `seed`. The acyclic chain elaborates because the
callback families are ordered by dependency and the capture set of `first` closes over the captures
of the callback it invokes.
-/

namespace McChain

inductive McSessionError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .sessionRefused => .userError "McSessionError.sessionRefused"

async def mcChainHost (c : Unit) (label : String) (seed : Nat) : Nat raises McSessionError := do
  let _unit := c
  callback first : Nat := do
    let _start : String := label
    let n : Nat := await (callback second)
    let _resumed : Nat := n
    return n + 1
  callback second : Nat := do
    let _start : String := "inner"
    let captured : Nat := seed
    return captured
  let result : Nat := await (callback first)
  let _done : Nat := result
  return result

end McChain
