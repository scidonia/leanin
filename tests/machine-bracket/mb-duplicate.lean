module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: duplicate finalizer declarations (MB3)

An `async def` body may declare at most one top-level `finally do` item; this host declares two and
must be refused with a diagnostic naming the host and the duplicate-finalizer rule.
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

async def MbRefuse.dupHost (c : Unit) : Unit raises MbRefuse.MbError := do
  finally do
    return ()
  finally do
    return ()
  return ()
