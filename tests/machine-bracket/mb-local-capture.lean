module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Expected refusal: finalizer capturing an enclosing local (MB3)

A finalizer captures only the carried connection and the enclosing declaration's authored
parameters; using a local binding of the enclosing body in its `finally do` must be refused with a
diagnostic naming the host, the local, and the capture rule.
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

async def MbRefuse.localHost (c : Unit) : Unit raises MbRefuse.MbError := do
  let localVal : Nat := 7
  finally do
    let _seen : Nat := localVal
    return ()
  let _used : Nat := localVal
  return ()
