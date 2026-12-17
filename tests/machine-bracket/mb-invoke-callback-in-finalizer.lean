module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: a finalizer invoking an enclosing callback (MB4)

A finalizer compiles to its own machine family and does not invoke enclosing callbacks; awaiting
`(callback work)` inside `finally do` must be refused with a diagnostic naming the host, the
callback, and the machine-family boundary.
-/

namespace MbRefuse

inductive MbError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise MbError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise MbError where
  toIOError
    | .sessionRefused => .userError "MbRefuse.MbError.sessionRefused"

end MbRefuse

async def MbRefuse.invokeHost (c : Unit) : Unit raises MbRefuse.MbError := do
  callback work : Unit := do
    return ()
  finally do
    await (callback work)
    return ()
  await (callback work)
  return ()
