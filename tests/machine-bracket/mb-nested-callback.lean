module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: finalizer nested in a callback body (MB3)

A `finally do` declaration is a top-level item of the enclosing `async def` body; declaring it
inside a `callback` body must be refused with a diagnostic naming the host and the nesting rule.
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

async def MbRefuse.cbNestedHost (c : Unit) : Unit raises MbRefuse.MbError := do
  callback inner : Unit := do
    finally do
      return ()
    return ()
  await (callback inner)
  return ()
