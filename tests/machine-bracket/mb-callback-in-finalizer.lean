module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: a callback declared inside a finalizer (MB4)

A finalizer cannot declare callbacks; `callback inner` inside `finally do` must be refused with a
diagnostic naming the callback, the host, and the enclosing-top-level rule.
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

async def MbRefuse.cbInFinHost (c : Unit) : Unit raises MbRefuse.MbError := do
  finally do
    callback inner : Unit := do
      return ()
    return ()
  return ()
