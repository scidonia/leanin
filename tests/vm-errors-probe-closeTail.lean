module

public import LeanIn
public import LeanIn.Async

open LeanIn

/-!
# Close-tail terminality probe (VE6)

Generated-declaration dump for the `doTry` close-tail interaction. Two machines share the same
generator and invocation:

* `ve6DumpCloseTail` — a try extent whose body awaits `LeanIn.Runtime.Io.closeRaw` and then has a
  close-tail `throw`. The close tail emits `__asyncDone.fail` directly; the catch entry state is
  present in the generated `step` match but unreached from that branch.
* `ve6DumpOrdinary` — the affirmative control: a try around an ordinary (non-close-tail) typed
  `throw`, whose branch jumps to the catch entry state.

The probe also compile-asserts the unchanged refusal for a `try` inside a close tail.

Nothing here reaches a socket, a clock or another external system; the dump is elaboration output.
-/

public section

namespace VmErrorsProbeCloseTail

/-- The raise type of the dump machines. -/
inductive SessionError where
  | settlementRefused
  | opFailureMapped

instance : LeanIn.Runtime.IntoRaise SessionError where
  ofIOError _ := .opFailureMapped

instance : LeanIn.Runtime.OutOfRaise SessionError where
  toIOError
    | .settlementRefused => .userError "SessionError.settlementRefused"
    | .opFailureMapped => .userError "SessionError.opFailureMapped"

/-- A close-tail machine: the try extent contains a `closeRaw` await followed by a close-tail
throw, with a catch handler that would return if it fired. -/
async def ve6DumpCloseTail (c : LeanIn.Runtime.Conn) : Unit raises SessionError := do
  try
    let accepted : Bool := await (LeanIn.Runtime.Io.closeRaw c)
    if accepted then
      throw SessionError.settlementRefused
    else
      throw SessionError.opFailureMapped
  catch e =>
    let _observed := e
    return ()

/-- The affirmative control: a try around an ordinary typed throw. -/
async def ve6DumpOrdinary (u : Unit) : Unit raises SessionError := do
  let _unused := u
  try
    throw SessionError.settlementRefused
  catch e =>
    let _observed := e
    return ()

end VmErrorsProbeCloseTail

end

#print VmErrorsProbeCloseTail.ve6DumpCloseTail.step
#print VmErrorsProbeCloseTail.ve6DumpOrdinary.step._unsafe_rec

/--
error: async: only pure statements or a completion may follow `closeRaw`
-/
#guard_msgs in
async def ve6TryInsideTail (c : LeanIn.Runtime.Conn) : Unit raises SessionError := do
  let accepted : Bool := await (LeanIn.Runtime.Io.closeRaw c)
  try
    return ()
  catch _ =>
    return ()
