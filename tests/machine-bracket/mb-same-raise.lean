module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Positive control: a finalizer awaiting the same raise family (MB4)

The same shape as `mb-cross-raise.lean` with both host and callee raising `MbError`; elaboration must
exit 0 and emit the host's finalizer family.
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

public async def MbRefuse.sameCallee (c : Unit) : Unit raises MbRefuse.MbError := do
  throw MbRefuse.MbError.sessionRefused

public async def MbRefuse.sameHost (c : Unit) : Unit raises MbRefuse.MbError := do
  finally do
    await (MbRefuse.sameCallee.run ())
    return ()
  return ()

#print MbRefuse.sameHost.finally.St
#print MbRefuse.sameHost.finally.step
#print MbRefuse.sameHost.finally.run
