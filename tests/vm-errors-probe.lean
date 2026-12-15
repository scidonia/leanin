module

public import LeanIn

open LeanIn

/-!
# VM error-channel behaviour probe

A client driver program for `tests/vm-errors-contract.sh`. It declares its own typed raise
(`ConverseError`) and drives the public raise and abort surfaces of `LeanIn.Runtime.VMOf`/`VM`:

* `VE1` — a typed raise through `throwE` caught by `tryE`, wrapped by `attempt`, and left
  uncaught under `VM.run`, where the runner's `OutOfRaise` mapping makes it an `IO.Error` at the
  resume site.
* `VE3` — the abort channel stays `IO.Error` at every raise type: an abort bypasses `tryE` and
  `attempt`, is handled by `tryAbort`/`requestScope`, is tagged `OutcomeOf.aborted` with its
  `IO.Error` reason, and fails loudly unscoped.
* `VE4` — ε reaches the completion record without re-encoding: a same-family machine-call await
  delivers the callee's typed `SessionError` constructor into the caller's `CompletionOf` fail
  slot, an operation await maps a leaf `IO.Error` once through `IntoRaise.ofIOError`, and a legacy
  no-`raises` machine keeps the `Task.EAsync IO.Error` entry.

The machines have no transport or timer leaves; nothing here reaches a socket, a clock or another
external system. Each record line's fields are the probe's own observations, printed as
`vmerrors|case=<id>|...`.
-/

namespace VmErrorsProbe

/-- The client raise vocabulary: a teardown refusal while a stretch is still open. -/
inductive ConverseError where
  | teardownWithOpenStretch

/-- A client-side `IntoRaise` instance: raw `IO.Error` failures entering this machine's raise
channel map to the client's refusal. No machine in this probe has a raw effect leaf, so no mapping
occurs at run time. -/
instance : LeanIn.Runtime.IntoRaise ConverseError where
  ofIOError _ := .teardownWithOpenStretch

/-- A client-side `OutOfRaise` instance, the exit side of the same channel: an uncaught typed raise
at a top-level runner becomes an `IO.Error` whose message names the typed constructor. -/
instance : LeanIn.Runtime.OutOfRaise ConverseError where
  toIOError
    | .teardownWithOpenStretch => .userError "ConverseError.teardownWithOpenStretch"

/-- Run a pure-leaf machine to its value through the public runner, storing the value through a
public `VM.ioE` leaf so the observation uses no raw cell. -/
def runObserved {ε α : Type} [LeanIn.Runtime.IntoRaise ε] [LeanIn.Runtime.OutOfRaise ε]
    (m : LeanIn.Runtime.VMOf ε α) : IO α := do
  let out ← IO.mkRef (none : Option α)
  let probe : LeanIn.Runtime.VMOf ε Unit := do
    let v ← m
    LeanIn.Runtime.VM.ioE (fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
      out.set (some v)
      kok ())
  LeanIn.Runtime.VM.run probe
  match ← out.get with
  | some v => return v
  | none => throw (IO.userError "vmerrors: the machine stored no value")

/-- Run a machine under the public request scope and return its tagged outcome. -/
def runScoped {ε α : Type} [LeanIn.Runtime.IntoRaise ε] [LeanIn.Runtime.OutOfRaise ε]
    (m : LeanIn.Runtime.VMOf ε α) : IO (LeanIn.Runtime.OutcomeOf ε α) :=
  runObserved (LeanIn.Runtime.VM.requestScope m)

/-- Name the abort reason's channel; its parameter type is the production rule's `IO.Error`. -/
def ioErrorChannel (_ : IO.Error) : String := "IO.Error"

/-- Render a tagged outcome for the typed raise family. The `.error` branch matches the client
constructor and the `.aborted` branch feeds its reason through `ioErrorChannel`, so the rendering
binds each channel to the type the production rule gives it. -/
def outcomeTag : LeanIn.Runtime.OutcomeOf ConverseError Unit → String
  | .ok _ => "ok"
  | .error ConverseError.teardownWithOpenStretch => "error:ConverseError"
  | .aborted reason => s!"aborted:{(ioErrorChannel reason)}"

/-- Render a Boolean observation as the record's `yes`/`no` token. -/
def yesNo (b : Bool) : String := if b then "yes" else "no"

/-- VE1: typed raise and catch through the raise channel. -/
def caseVE1 : IO UInt32 := do
  -- Raise through `throwE` and catch with `tryE`; the handler receives the typed error value and
  -- matches it to produce the caught token.
  let caughtMachine : LeanIn.Runtime.VMOf ConverseError (ConverseError × String) :=
    LeanIn.Runtime.VMOf.tryE
      (LeanIn.Runtime.VMOf.throwE ConverseError.teardownWithOpenStretch)
      (fun e => match e with
        | ConverseError.teardownWithOpenStretch =>
          LeanIn.Runtime.VMOf.pure (e, "typed"))
  let (raisedValue, caughtField) ← runObserved caughtMachine
  let raisedField :=
    match raisedValue with
    | ConverseError.teardownWithOpenStretch => "typed"
  -- Wrap an uncaught typed raise in `attempt` and match the `Except` it returns.
  let attemptMachine :
      LeanIn.Runtime.VMOf ConverseError (Except ConverseError Unit) :=
    LeanIn.Runtime.VM.attempt
      (LeanIn.Runtime.VMOf.throwE ConverseError.teardownWithOpenStretch
        : LeanIn.Runtime.VMOf ConverseError Unit)
  let attemptField :=
    match ← runObserved attemptMachine with
    | .error ConverseError.teardownWithOpenStretch => "typed"
    | .ok () => "ok"
  -- A second machine leaves the same typed raise uncaught under `VM.run`; the runner throws the
  -- `OutOfRaise` rendering as an `IO.Error` where the machine resumes.
  let uncaughtMachine : LeanIn.Runtime.VMOf ConverseError Unit :=
    LeanIn.Runtime.VMOf.throwE ConverseError.teardownWithOpenStretch
  let caught ← IO.mkRef (none : Option String)
  try
    LeanIn.Runtime.VM.run uncaughtMachine
  catch e =>
    caught.set (some (toString e))
  let uncaughtField :=
    match ← caught.get with
    | some message => s!"IO.Error:{message}"
    | none => "IO.Error:<swallowed>"
  let ok := raisedField == "typed" && caughtField == "typed" && attemptField == "typed" &&
    uncaughtField == "IO.Error:ConverseError.teardownWithOpenStretch"
  IO.println s!"vmerrors|case=VE1|raised={raisedField}|caught={caughtField}|attempt={attemptField}|uncaught={uncaughtField}|ok={yesNo ok}"
  (← IO.getStdout).flush
  return 0

/-- VE3: the abort channel stays `IO.Error` at every raise type. -/
def caseVE3 : IO UInt32 := do
  let sentinel := IO.Error.userError "vmerrors: transport abort sentinel"
  let sentinelText := toString sentinel
  let abortUnit : LeanIn.Runtime.VMOf ConverseError Unit :=
    LeanIn.Runtime.VM.abort sentinel

  -- An abort under `requestScope` bypasses `tryE`; only `tryAbort` (which `requestScope` uses)
  -- handles it.
  let tryEScope ← runScoped
    (LeanIn.Runtime.VMOf.tryE abortUnit
      (fun _ => LeanIn.Runtime.VMOf.pure ()))
  let bypassedTryE :=
    match tryEScope with
    | .aborted r => toString r == sentinelText
    | _ => false
  let tryAbortDirect ← runObserved
    (LeanIn.Runtime.VM.tryAbort
      (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VMOf ConverseError String)
      (fun r =>
        LeanIn.Runtime.VMOf.pure
          (if toString r == sentinelText then "handled" else "wrong")))

  -- An abort behind `attempt` is still an abort, not an `Except` value.
  let attemptScope ← runScoped
    (LeanIn.Runtime.VM.attempt
      (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VMOf ConverseError Unit))
  let bypassedAttempt :=
    match attemptScope with
    | .aborted r => toString r == sentinelText
    | _ => false

  -- `abortOnFailure` classifies only its own operation: a failing wrapped leaf aborts, while a
  -- typed `throwE` after a successful wrapped leaf stays in the raise channel as `.error`.
  let transportScope ← runScoped
    (LeanIn.Runtime.VM.abortOnFailure
      (fun (_ : Unit → IO Unit) (fail : IO.Error → IO Unit) => fail sentinel)
      : LeanIn.Runtime.VMOf ConverseError Unit)
  let transportAborted :=
    match transportScope with
    | .aborted r => toString r == sentinelText
    | _ => false
  let afterLeaf : LeanIn.Runtime.VMOf ConverseError Unit := do
    discard (LeanIn.Runtime.VM.abortOnFailure
      (fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => kok ())
      : LeanIn.Runtime.VMOf ConverseError Unit)
    LeanIn.Runtime.VMOf.throwE ConverseError.teardownWithOpenStretch
  let afterLeafOutcome ← runScoped afterLeaf
  let typedRaiseKept :=
    match afterLeafOutcome with
    | .error ConverseError.teardownWithOpenStretch => true
    | _ => false

  -- The scoped outcome's `.aborted` tag carries an `IO.Error` reason.
  let scopedAbort ← runScoped abortUnit
  let scopedOutcome := outcomeTag scopedAbort

  -- An unscoped abort fails loudly with its `IO.Error` reason at the resume site.
  let unscopedCaught ← IO.mkRef (none : Option String)
  try
    LeanIn.Runtime.VM.run abortUnit
  catch e =>
    unscopedCaught.set (some (toString e))
  let unscopedLoud :=
    match ← unscopedCaught.get with
    | some message => message == sentinelText
    | none => false

  let abortBypassesTryE := yesNo (bypassedTryE && tryAbortDirect == "handled")
  let abortBypassesAttempt := yesNo bypassedAttempt
  let transportAborts := yesNo (transportAborted && typedRaiseKept)
  let unscopedField := yesNo unscopedLoud
  IO.println s!"vmerrors|case=VE3|abort-bypasses-tryE={abortBypassesTryE}|abort-bypasses-attempt={abortBypassesAttempt}|transport-aborts={transportAborts}|scoped-outcome={scopedOutcome}|unscoped-loud={unscopedField}"
  (← IO.getStdout).flush
  return 0

/-- The completion-record raise vocabulary: a client raise type distinct from `ConverseError`. -/
inductive SessionError where
  | settlementRefused
  | opFailureMapped

/-- Mapping raw `IO.Error` failures into `SessionError` marks the mapped constructor, so the probe
can tell the generated fail slot mapped an operation failure once through `IntoRaise.ofIOError`. -/
instance : LeanIn.Runtime.IntoRaise SessionError where
  ofIOError _ := .opFailureMapped

/-- The exit side of `SessionError`: render each constructor for a top-level runner. -/
instance : LeanIn.Runtime.OutOfRaise SessionError where
  toIOError
    | .settlementRefused => .userError "SessionError.settlementRefused"
    | .opFailureMapped => .userError "SessionError.opFailureMapped"

/-- A pure pending operation awaited through `Machine.awaitOp`; its failure is a raw `IO.Error`
delivered to the machine's generated fail slot, with no socket or clock. -/
inductive Ve4Pending where
  | leafFailure

/-- A pure `Awaitable` instance for `Ve4Pending`: the leaf failure reaches the machine through the
await's fail channel. -/
instance : LeanIn.Async.Machine.Awaitable Unit Ve4Pending Unit where
  await _ _ _ fail := fail (IO.userError "vmerrors: leaf-delivered IO.Error")

/-- A typed callee: throws its family's `SessionError` constructor. -/
async def ve4Callee (c : Unit) : Unit raises SessionError := do
  throw SessionError.settlementRefused

/-- A typed caller: awaits the same-ε callee by machine call, so the callee's fail slot flows into
the caller's `CompletionOf SessionError Unit` fail slot without re-encoding. -/
async def ve4Caller (c : Unit) : Unit raises SessionError := do
  await (ve4Callee.run ())
  return ()

/-- An operation await in the `SessionError` family: the leaf `IO.Error` failure enters the
generated fail slot and maps once through `IntoRaise.ofIOError`. -/
async def ve4OpMachine (c : Unit) : Unit raises SessionError := do
  await (LeanIn.Async.Machine.awaitOp () Ve4Pending.leafFailure)
  return ()

/-- A legacy machine with no `raises` clause: its public entry remains
`Task.EAsync IO.Error Unit`. -/
async def ve4Legacy (c : Unit) : Unit := do
  return ()

/-- Compile assertions for the generated surfaces named by the VE4 boundary: public entries,
`CompletionOf E R` runner parameter, and `spawn`'s `RawCell (Except E R)`. -/
def ve4CallerEntry : LeanIn.Task.EAsync SessionError Unit := ve4Caller ()
def ve4LegacyEntry : LeanIn.Task.EAsync IO.Error Unit := ve4Legacy ()
def ve4RunnerSurface : Unit → LeanIn.Async.CompletionOf SessionError Unit → IO Unit :=
  ve4Caller.run
def ve4SpawnSurface : (LeanIn.Task.Item → BaseIO Unit) → Unit →
    IO (LeanIn.Runtime.RawCell (Except SessionError Unit)) := ve4Caller.spawn

/-- Run a generated runner entry through its `CompletionOf ε α` parameter and return whichever
completion channel fired. -/
def runCompletion {ε α : Type} (start : LeanIn.Async.CompletionOf ε α → IO Unit) :
    IO (Except ε α) := do
  let out ← IO.mkRef (none : Option (Except ε α))
  start { done := fun v => out.set (some (.ok v)), fail := fun e => out.set (some (.error e)) }
  match ← out.get with
  | some r => return r
  | none => throw (IO.userError "vmerrors: the machine resolved neither completion channel")

/-- Read the entry family from a public `Task.EAsync` entry's own type. -/
def sessionErrorFamily (_ : LeanIn.Task.EAsync SessionError Unit) : String := "SessionError"

/-- Read the entry shape from a public `Task.EAsync` entry's own type. -/
def taskEntryTag {ε α : Type} (_ : LeanIn.Task.EAsync ε α) : String := "EAsync"

/-- Read the legacy surface's raise type from its public `Task.EAsync` entry's own type. -/
def legacyFamily (_ : LeanIn.Task.EAsync IO.Error Unit) : String := "IO.Error"

/-- VE4: ε reaches the completion record without re-encoding. -/
def caseVE4 : IO UInt32 := do
  -- (a) Same-family machine-call await: the caller's completion fail slot receives the callee's
  -- typed constructor unchanged.
  let calleeResult ← runCompletion (ve4Caller.run ())
  let calleeCrosses :=
    match calleeResult with
    | .error SessionError.settlementRefused => true
    | _ => false
  -- (b) Operation await whose leaf IO.Error enters the generated fail slot and maps once through
  -- IntoRaise.ofIOError into the machine's SessionError.
  let opResult ← runCompletion (ve4OpMachine.run ())
  let opFailMapped :=
    match opResult with
    | .error SessionError.opFailureMapped => true
    | _ => false
  -- (c) Legacy no-raises machine stays at the IO.Error surface; its run still completes.
  let legacyResult ← runCompletion (ve4Legacy.run ())
  let legacyRan :=
    match legacyResult with
    | .ok () => true
    | _ => false
  let raisesField := sessionErrorFamily (ve4Caller ())
  let entryField := taskEntryTag (ve4Caller ())
  let legacyField := legacyFamily (ve4Legacy ())
  let ok := calleeCrosses && opFailMapped && legacyRan &&
    raisesField == "SessionError" && entryField == "EAsync" && legacyField == "IO.Error"
  let calleeField := yesNo calleeCrosses
  let opField := yesNo opFailMapped
  IO.println s!"vmerrors|case=VE4|raises={raisesField}|entry={entryField}|callee-raise-crosses={calleeField}|op-fail-mapped={opField}|legacy-machine={legacyField}|ok={yesNo ok}"
  (← IO.getStdout).flush
  return 0

/-- VE5 caught path: a typed throw inside the try extent is caught with its constructor observed
and the post-try continuation runs. -/
async def ve5Caught (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  try
    throw SessionError.settlementRefused
  catch e =>
    match e with
    | SessionError.settlementRefused =>
      (seen.set "SessionError")
    | SessionError.opFailureMapped =>
      (seen.set "opFailureMapped")
  let after : String := "continued"
  return after

/-- VE5 success path: the try body completes without throwing and the post-try continuation runs. -/
async def ve5SuccessContinue (u : Unit) (catchFired : IO.Ref Bool) : String raises SessionError := do
  try
    let bodyDone : String := "body"
  catch _ =>
    (catchFired.set true)
  let after : String := "continued"
  return after

/-- VE5 wildcard catch: the `catch _ =>` spelling catches a typed throw and continues after the try. -/
async def ve5Wildcard (u : Unit) : String raises SessionError := do
  try
    throw SessionError.settlementRefused
  catch _ =>
    let handled : String := "wildcard-handled"
  let after : String := "continued"
  return after

/-- VE5 re-raise: a throw in the catch handler leaves through the machine's failure terminal. -/
async def ve5Reraise (u : Unit) : String raises SessionError := do
  try
    throw SessionError.settlementRefused
  catch e =>
    match e with
    | SessionError.settlementRefused => throw SessionError.opFailureMapped
    | SessionError.opFailureMapped => throw SessionError.settlementRefused

/-- VE5 nested trys: a match arm gives the syntactic boundary between the inner catch and the
outer catch, so the inner catch shadows the outer and the outer catches the inner handler's
re-raise. -/
async def ve5Nested (u : Unit) : String raises SessionError := do
  let flag : Bool := true
  try
    match flag with
    | true =>
      try
        throw SessionError.settlementRefused
      catch e =>
        match e with
        | SessionError.settlementRefused => throw SessionError.opFailureMapped
        | SessionError.opFailureMapped => throw SessionError.settlementRefused
    | false =>
      throw SessionError.opFailureMapped
  catch e =>
    match e with
    | SessionError.opFailureMapped => return "outer-caught-opFailureMapped"
    | SessionError.settlementRefused => return "outer-caught-settlementRefused"

/-- VE5 shadow: an outer variable shares the caught binder's name and survives the try. -/
async def ve5Shadow (u : Unit) (caught : IO.Ref String) : String raises SessionError := do
  let e : String := "outer-shadow"
  try
    throw SessionError.settlementRefused
  catch e =>
    match e with
    | SessionError.settlementRefused => (caught.set "SessionError")
    | SessionError.opFailureMapped => (caught.set "opFailureMapped")
  return e

/-- VE5: `async def` try/catch compiles and catches. -/
def caseVE5 : IO UInt32 := do
  let seen ← IO.mkRef ""
  let caughtResult ← runCompletion (ve5Caught.run () seen)
  let caughtField :=
    match ← seen.get with
    | "SessionError" => "SessionError"
    | _ => "other"
  let caughtContinued :=
    match caughtResult with
    | .ok "continued" => true
    | _ => false

  let catchFired ← IO.mkRef false
  let successResult ← runCompletion (ve5SuccessContinue.run () catchFired)
  let successContinued :=
    match successResult with
    | .ok "continued" => true
    | _ => false
  let successNoCatch := !(← catchFired.get)

  let wildcardResult ← runCompletion (ve5Wildcard.run ())
  let wildcardContinued :=
    match wildcardResult with
    | .ok "continued" => true
    | _ => false

  let reraiseResult ← runCompletion (ve5Reraise.run ())
  let reraiseTerminal :=
    match reraiseResult with
    | .error SessionError.opFailureMapped => true
    | _ => false

  let nestedResult ← runCompletion (ve5Nested.run ())
  let nestedOuter :=
    match nestedResult with
    | .ok "outer-caught-opFailureMapped" => true
    | _ => false

  let shadowCaught ← IO.mkRef ""
  let shadowResult ← runCompletion (ve5Shadow.run () shadowCaught)
  let shadowOuter :=
    match shadowResult with
    | .ok "outer-shadow" => true
    | _ => false
  let shadowCaughtSeen :=
    match ← shadowCaught.get with
    | "SessionError" => true
    | _ => false

  let handlerContinues :=
    caughtContinued && successContinued && successNoCatch && wildcardContinued
  let reraiseToOuter := reraiseTerminal && nestedOuter
  let nestedShadow := nestedOuter && shadowOuter && shadowCaughtSeen
  let ok := caughtField == "SessionError" && handlerContinues && reraiseToOuter &&
    nestedShadow
  let handlerField := yesNo handlerContinues
  let reraiseField := yesNo reraiseToOuter
  let nestedShadowField := yesNo nestedShadow
  IO.println s!"vmerrors|case=VE5|caught={caughtField}|handler-continues={handlerField}|reraise-to-outer={reraiseField}|nested-shadow={nestedShadowField}|ok={yesNo ok}"
  (← IO.getStdout).flush
  return 0

/-- VE6 close-tail machine: the try extent contains a `closeRaw` await followed by a close-tail
throw; the enclosed catch would return if it fired. -/
async def ve6CloseTail (c : LeanIn.Runtime.Conn) : String raises SessionError := do
  try
    let accepted : Bool := await (LeanIn.Runtime.Io.closeRaw c)
    if accepted then
      throw SessionError.settlementRefused
    else
      throw SessionError.opFailureMapped
  catch e =>
    match e with
    | SessionError.settlementRefused => return "catch-fired:settlementRefused"
    | SessionError.opFailureMapped => return "catch-fired:opFailureMapped"

/-- VE6 affirmative control: a try around an ordinary typed throw fires its catch. -/
async def ve6OrdinaryControl (u : Unit) : String raises SessionError := do
  try
    throw SessionError.settlementRefused
  catch _ =>
    return "control-catch-fired"

/-- VE6 execution half: one real `closeRaw` on a Pipe.pair-adopted Conn under a loop started by
`Runtime.withCarrierLoop`, observing the close-tail throw at the machine's fail slot while the
enclosing catch does not fire; the ordinary control runs through the same completion observer. -/
def caseVE6 : IO UInt32 := do
  let controlResult ← runCompletion (ve6OrdinaryControl.run ())
  let controlCatchFired :=
    match controlResult with
    | .ok "control-catch-fired" => true
    | _ => false

  let outcome ← LeanIn.Runtime.withCarrierLoop fun lp => do
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let (left, right) ← LeanIn.Net.Pipe.pair
    let adopted ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Pipe.End.adopt left lp)
    match adopted with
    | .error err =>
      LeanIn.Net.Pipe.End.dispose right
      throw err
    | .ok conn =>
      let result ← runCompletion (ve6CloseTail.run conn)
      LeanIn.Net.Pipe.End.dispose right
      pure result

  let closeTailTerminal :=
    match outcome with
    | .error SessionError.settlementRefused => true
    | .error SessionError.opFailureMapped => true
    | _ => false
  let catchDidNotFire :=
    match outcome with
    | .error _ => true
    | _ => false
  let closeTailField := if closeTailTerminal then "terminal" else "not-terminal"
  let catchNotFiredField := yesNo catchDidNotFire
  let controlField := yesNo controlCatchFired
  let ok := closeTailTerminal && catchDidNotFire && controlCatchFired
  IO.println s!"vmerrors|case=VE6|close-tail-throw={closeTailField}|catch-did-not-fire={catchNotFiredField}|control-catch-fired={controlField}|ok={yesNo ok}"
  (← IO.getStdout).flush
  return 0

end VmErrorsProbe

public def main (args : List String) : IO UInt32 := do
  match args with
  | [caseId] =>
    match caseId with
    | "VE1" => VmErrorsProbe.caseVE1
    | "VE3" => VmErrorsProbe.caseVE3
    | "VE4" => VmErrorsProbe.caseVE4
    | "VE5" => VmErrorsProbe.caseVE5
    | "VE6" => VmErrorsProbe.caseVE6
    | other =>
      IO.eprintln s!"vmerrors: unknown case {other}"
      return 2
  | _ =>
    IO.eprintln "usage: lake env lean --run tests/vm-errors-probe.lean VE1|VE3|VE4|VE5|VE6"
    return 2
