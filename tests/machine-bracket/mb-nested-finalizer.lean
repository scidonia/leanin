module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: finalizer nested in another finalizer (MB3)

A `finally do` declaration is a top-level item of the enclosing `async def` body; declaring it
inside another `finally do` must be refused with a diagnostic naming the host and the nesting rule.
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

async def MbRefuse.finNestedHost (c : Unit) : Unit raises MbRefuse.MbError := do
  finally do
    finally do
      return ()
    return ()
  return ()
