module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Positive control: one top-level finalizer, a finally-free callback, and a local used only in the
body (MB3)

The same host shapes as the refusal probes without the violation: one top-level `finally do`, one
callback whose body has no `finally` declaration, and a local binding used only in the body. It must
elaborate with exit 0 and emit the `.finally.St/.step/.run` family.
-/

namespace MbRefuse

public section

inductive MbError where
  | sessionRefused

instance : LeanIn.Runtime.IntoRaise MbError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise MbError where
  toIOError
    | .sessionRefused => .userError "MbRefuse.MbError.sessionRefused"

end

end MbRefuse

public async def MbRefuse.positiveHost (c : Unit) : Unit raises MbRefuse.MbError := do
  callback helper : Unit := do
    return ()
  finally do
    return ()
  let localVal : Nat := 7
  let _used : Nat := localVal
  await (callback helper)
  return ()

#print MbRefuse.positiveHost.finally.St
#print MbRefuse.positiveHost.finally.step
#print MbRefuse.positiveHost.finally.run
