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
* `VE7` — the consumer fixture: the same scripted session (submit, settle, parse, drain,
  teardown) replayed in the value-Except form (errors threaded as `Except` values and decoded at
  every boundary) and in the raise form (typed raises caught at the two policy handlers, outcome
  decodes via `attempt`, and the spawn-cell decode), with the probe's own counter recording the
  explicit `.ok`/`.error` match arms each form executes, identical semantic traces, both typed
  refusals caught with their constructors, one recovery, and the transport abort tagged
  `OutcomeOf.aborted` with its `IO.Error` reason.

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

/-- VE5 while-in-try helper: a same-ε callee that raises `settlementRefused`, so a machine-call
await inside a loop fails through that loop's fail slot. -/
async def ve5WhileCallee (u : Unit) : Unit raises SessionError := do
  let unused := u
  throw SessionError.settlementRefused

/-- VE5 while-in-try (throwing loop): the handler-only-live variable `pre` is used only in the
catch handler; the `while` inside the try throws at its body terminal. -/
async def ve5WhileThrow (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  let pre : String := "pre-throw"
  try
    let go : Bool := true
    while go do
      throw SessionError.opFailureMapped
  catch e =>
    match e with
    | SessionError.settlementRefused => (seen.set s!"settled:{pre}")
    | SessionError.opFailureMapped => (seen.set s!"mapped:{pre}")
  return "continued"

/-- VE5 while-in-try (awaiting loop): `pre` is handler-only; the `while` body awaits a failing
machine call, whose fail slot is routed to the handler. -/
async def ve5WhileAwait (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  let pre : String := "pre-await"
  try
    let go : Bool := true
    while go do
      await (ve5WhileCallee.run ())
  catch e =>
    match e with
    | SessionError.settlementRefused => (seen.set s!"settled:{pre}")
    | SessionError.opFailureMapped => (seen.set s!"mapped:{pre}")
  return "continued"

/-- VE5 while-in-try (post-loop rest): `pre` is handler-only; the loop completes and the post-loop
rest inside the try throws under the same failTo route. -/
async def ve5WhileRest (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  let pre : String := "pre-rest"
  try
    let go : Bool := false
    while go do
      pure ()
    throw SessionError.settlementRefused
  catch e =>
    match e with
    | SessionError.settlementRefused => (seen.set s!"settled:{pre}")
    | SessionError.opFailureMapped => (seen.set s!"mapped:{pre}")
  return "continued"

/-- VE5 contrast 1: the handler variable is also live post-try. -/
async def ve5WhileContrastPostTry (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  let pre : String := "pre-post-try"
  try
    let go : Bool := true
    while go do
      throw SessionError.settlementRefused
  catch e =>
    match e with
    | SessionError.settlementRefused => (seen.set s!"settled:{pre}")
    | SessionError.opFailureMapped => (seen.set s!"mapped:{pre}")
  return s!"continued:{pre}"

/-- VE5 contrast 2: throw in the loop body under an `if`; the handler variable is also live
post-try. -/
async def ve5WhileContrastIf (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  let pre : String := "pre-if"
  try
    let go : Bool := true
    while go do
      if go then
        throw SessionError.settlementRefused
      else
        (seen.set "else-branch")
  catch e =>
    match e with
    | SessionError.settlementRefused => (seen.set s!"settled:{pre}")
    | SessionError.opFailureMapped => (seen.set s!"mapped:{pre}")
  return s!"continued:{pre}"

/-- VE5 contrast 3: bare throw at the loop-body terminal; the handler variable is also live
post-try. -/
async def ve5WhileContrastBareThrow (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  let pre : String := "pre-bare"
  try
    let go : Bool := true
    while go do
      throw SessionError.opFailureMapped
  catch e =>
    match e with
    | SessionError.settlementRefused => (seen.set s!"settled:{pre}")
    | SessionError.opFailureMapped => (seen.set s!"mapped:{pre}")
  return s!"continued:{pre}"

/-- VE5 contrast 4: failing machine-call await in the loop; the handler variable is also live
post-try. -/
async def ve5WhileContrastAwait (u : Unit) (seen : IO.Ref String) : String raises SessionError := do
  let pre : String := "pre-contrast-await"
  try
    let go : Bool := true
    while go do
      await (ve5WhileCallee.run ())
  catch e =>
    match e with
    | SessionError.settlementRefused => (seen.set s!"settled:{pre}")
    | SessionError.opFailureMapped => (seen.set s!"mapped:{pre}")
  return s!"continued:{pre}"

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

  let whileThrowSeen ← IO.mkRef ""
  let whileThrowResult ← runCompletion (ve5WhileThrow.run () whileThrowSeen)
  let whileThrowPayload := (← whileThrowSeen.get) == "mapped:pre-throw"
  let whileThrowContinued :=
    match whileThrowResult with
    | .ok "continued" => true
    | _ => false

  let whileAwaitSeen ← IO.mkRef ""
  let whileAwaitResult ← runCompletion (ve5WhileAwait.run () whileAwaitSeen)
  let whileAwaitPayload := (← whileAwaitSeen.get) == "settled:pre-await"
  let whileAwaitContinued :=
    match whileAwaitResult with
    | .ok "continued" => true
    | _ => false

  let whileRestSeen ← IO.mkRef ""
  let whileRestResult ← runCompletion (ve5WhileRest.run () whileRestSeen)
  let whileRestPayload := (← whileRestSeen.get) == "settled:pre-rest"
  let whileRestContinued :=
    match whileRestResult with
    | .ok "continued" => true
    | _ => false

  let postTrySeen ← IO.mkRef ""
  let postTryResult ← runCompletion (ve5WhileContrastPostTry.run () postTrySeen)
  let postTryOk := (← postTrySeen.get) == "settled:pre-post-try" &&
    (match postTryResult with
      | .ok "continued:pre-post-try" => true
      | _ => false)

  let ifSeen ← IO.mkRef ""
  let ifResult ← runCompletion (ve5WhileContrastIf.run () ifSeen)
  let ifOk := (← ifSeen.get) == "settled:pre-if" &&
    (match ifResult with
      | .ok "continued:pre-if" => true
      | _ => false)

  let bareSeen ← IO.mkRef ""
  let bareResult ← runCompletion (ve5WhileContrastBareThrow.run () bareSeen)
  let bareOk := (← bareSeen.get) == "mapped:pre-bare" &&
    (match bareResult with
      | .ok "continued:pre-bare" => true
      | _ => false)

  let contrastAwaitSeen ← IO.mkRef ""
  let contrastAwaitResult ← runCompletion (ve5WhileContrastAwait.run () contrastAwaitSeen)
  let contrastAwaitOk := (← contrastAwaitSeen.get) == "settled:pre-contrast-await" &&
    (match contrastAwaitResult with
      | .ok "continued:pre-contrast-await" => true
      | _ => false)

  let whilePayload :=
    if whileThrowPayload && whileAwaitPayload then "SessionError" else "other"
  let whilePostTry := whileThrowContinued && whileAwaitContinued && whileRestContinued
  let whilePostLoop :=
    if whileRestPayload && whileRestContinued then "SessionError" else "other"
  let whileControls := postTryOk && ifOk && bareOk && contrastAwaitOk
  let whileFieldsOk := whilePayload == "SessionError" && whilePostTry &&
    whilePostLoop == "SessionError" && whileControls

  let ok := caughtField == "SessionError" && handlerContinues && reraiseToOuter &&
    nestedShadow && whileFieldsOk
  let handlerField := yesNo handlerContinues
  let reraiseField := yesNo reraiseToOuter
  let nestedShadowField := yesNo nestedShadow
  let whilePostTryField := yesNo whilePostTry
  let whileControlsField := yesNo whileControls
  IO.println s!"vmerrors|case=VE5|caught={caughtField}|handler-continues={handlerField}|reraise-to-outer={reraiseField}|nested-shadow={nestedShadowField}|while-payload={whilePayload}|while-post-try={whilePostTryField}|while-post-loop={whilePostLoop}|while-controls={whileControlsField}|ok={yesNo ok}"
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

/-- The VE7 scripted session's outcome for one step, carrying the typed vocabulary constructor
the step yields when it refuses. -/
inductive Ve7ScriptedOutcome where
  | ok (value : String)
  | sessionRefusal (err : SessionError)
  | transportAbort
  | teardownRefusal (err : ConverseError)

/-- One scripted step: its name and scripted outcome. -/
structure Ve7ScriptedStep where
  name : String
  outcome : Ve7ScriptedOutcome

/-- The one scripted session: submit, settle, parse, drain, teardown. Both forms replay this
same script; the settlement refusal is `SessionError.settlementRefused` and the teardown refusal
is `ConverseError.teardownWithOpenStretch`. -/
def ve7SessionScript : List Ve7ScriptedStep :=
  [ { name := "submit", outcome := .ok "submitted" }
  , { name := "settle", outcome := .sessionRefusal SessionError.settlementRefused }
  , { name := "parse", outcome := .ok "parsed" }
  , { name := "drain", outcome := .transportAbort }
  , { name := "teardown", outcome := .teardownRefusal ConverseError.teardownWithOpenStretch } ]

/-- VE7 runtime counters: the explicit `.ok`/`.error` match arms executed, their boundary names
in execution order, the typed refusals caught with their constructors, the recoveries handled,
and the transport abort tag observed. -/
structure Ve7Counters where
  arms : IO.Ref Nat
  boundaries : IO.Ref (List String)
  refusals : IO.Ref Nat
  recoveries : IO.Ref Nat
  abortTag : IO.Ref String

def Ve7Counters.new : IO Ve7Counters := do
  pure {
    arms := ← IO.mkRef 0
    boundaries := ← IO.mkRef []
    refusals := ← IO.mkRef 0
    recoveries := ← IO.mkRef 0
    abortTag := ← IO.mkRef "" }

/-- Count one explicit `.ok`/`.error` match arm executed inside a machine, logging its boundary
name in execution order. -/
def Ve7Counters.armVM {ε : Type} [LeanIn.Runtime.IntoRaise ε] (c : Ve7Counters)
    (name : String) : LeanIn.Runtime.VMOf ε Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.arms.modify (· + 1)
    c.boundaries.modify (fun l => l ++ [name])
    kok ()

/-- Count one explicit `.ok`/`.error` match arm executed at the driver boundary. -/
def Ve7Counters.armIO (c : Ve7Counters) (name : String) : IO Unit := do
  c.arms.modify (· + 1)
  c.boundaries.modify (fun l => l ++ [name])

/-- Count a typed refusal caught with its constructor. -/
def Ve7Counters.refusalCaughtVM {ε : Type} [LeanIn.Runtime.IntoRaise ε] (c : Ve7Counters) :
    LeanIn.Runtime.VMOf ε Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.refusals.modify (· + 1)
    kok ()

/-- Count a recovery handled. -/
def Ve7Counters.recoveryHandledVM {ε : Type} [LeanIn.Runtime.IntoRaise ε] (c : Ve7Counters) :
    LeanIn.Runtime.VMOf ε Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.recoveries.modify (· + 1)
    kok ()

/-- Record the transport abort tag observed at the drain boundary. -/
def Ve7Counters.setAbortTagVM {ε : Type} [LeanIn.Runtime.IntoRaise ε] (c : Ve7Counters)
    (tag : String) : LeanIn.Runtime.VMOf ε Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.abortTag.set tag
    kok ()

/-- A pure leaf delivering a value, used by the value-Except form's effects. -/
def ve7Deliver {ε α : Type} [LeanIn.Runtime.IntoRaise ε] (v : α) :
    LeanIn.Runtime.VMOf ε α :=
  LeanIn.Runtime.VM.ioE fun (kok : α → IO Unit) (_ : IO.Error → IO Unit) => kok v

/-- The drain step: a request-scoped transport wrapper whose wrapped leaf's own failure goes to the
abort channel (`abortOnFailure`, exactly as VE3), with no socket or clock. -/
def ve7DrainMachine {ε : Type} [LeanIn.Runtime.IntoRaise ε] (sentinel : IO.Error) :
    LeanIn.Runtime.VMOf ε (LeanIn.Runtime.OutcomeOf ε Unit) :=
  LeanIn.Runtime.VM.requestScope
    (LeanIn.Runtime.VM.abortOnFailure
      (fun (_ : Unit → IO Unit) (fail : IO.Error → IO Unit) => fail sentinel)
      : LeanIn.Runtime.VMOf ε Unit)

/-- Render a drain outcome: the abort arm binds the reason through the `IO.Error` channel, not as a
typed raise arm. -/
def ve7DrainOutcomeTag (sentinel : IO.Error) {ε : Type}
    (outcome : LeanIn.Runtime.OutcomeOf ε Unit) : String :=
  match outcome with
  | .ok _ => "ok"
  | .error _ => "error"
  | .aborted reason =>
      if toString reason == toString sentinel then "aborted:IO.Error" else "aborted:other"

/-- Value-Except form: decode one `Except SessionError` effect result with an explicit `.ok`/
`.error` match (effect decode), dispatch on the decoded result with another explicit
`.ok`/`.error` match (per-step dispatch), and handle a caught constructor. -/
def ve7ValueDecodeStep (counts : Ve7Counters) (stepName : String)
    (effect : LeanIn.Runtime.VMOf SessionError (Except SessionError String)) :
    LeanIn.Runtime.VMOf SessionError (Except SessionError (List String)) := do
  let raw ← effect
  let decoded ←
    match raw with
    | .ok value =>
        do
          counts.armVM (s!"{stepName}-effect-decode")
          LeanIn.Runtime.VMOf.pure (Except.ok value : Except SessionError String)
    | .error err =>
        do
          counts.armVM (s!"{stepName}-effect-decode")
          LeanIn.Runtime.VMOf.pure (Except.error err)
  match decoded with
  | .ok value =>
      do
        counts.armVM (s!"{stepName}-step-dispatch")
        LeanIn.Runtime.VMOf.pure (Except.ok [s!"{stepName}:{value}"])
  | .error err =>
      do
        counts.armVM (s!"{stepName}-step-dispatch")
        match err with
        | SessionError.settlementRefused =>
            do
              counts.refusalCaughtVM
              counts.recoveryHandledVM
              LeanIn.Runtime.VMOf.pure
                (Except.ok [s!"{stepName}:refused:SessionError.settlementRefused:recovered"])
        | SessionError.opFailureMapped =>
            LeanIn.Runtime.VMOf.pure (Except.error SessionError.opFailureMapped)

/-- Value-Except form: one scripted step. Errors thread as `Except SessionError` machine values
for the session steps and as an `Except ConverseError` machine value for the teardown step; every
boundary that can fail contributes explicit `.ok`/`.error` match arms. -/
def ve7ValueStep (counts : Ve7Counters) (sentinel : IO.Error) (step : Ve7ScriptedStep) :
    LeanIn.Runtime.VMOf SessionError (Except SessionError (List String)) :=
  match step.outcome with
  | .ok value =>
      ve7ValueDecodeStep counts step.name
        (ve7Deliver (Except.ok value : Except SessionError String))
  | .sessionRefusal err =>
      ve7ValueDecodeStep counts step.name
        (ve7Deliver (Except.error err : Except SessionError String))
  | .transportAbort =>
      do
        let attempted ← LeanIn.Runtime.VM.attempt
          (ve7DrainMachine (ε := SessionError) sentinel)
        let decoded ←
          match attempted with
          | .ok outcome =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VMOf.pure (Except.ok outcome)
          | .error err =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VMOf.pure (Except.error err)
        match decoded with
        | .ok outcome =>
            do
              counts.armVM (s!"{step.name}-step-dispatch")
              let tag := ve7DrainOutcomeTag sentinel outcome
              counts.setAbortTagVM tag
              LeanIn.Runtime.VMOf.pure (Except.ok [s!"{step.name}:{tag}"])
        | .error err =>
            LeanIn.Runtime.VMOf.pure (Except.error err)
  | .teardownRefusal err =>
      let effect : LeanIn.Runtime.VMOf SessionError (Except ConverseError String) :=
        ve7Deliver (Except.error err : Except ConverseError String)
      do
        let raw ← effect
        let decoded ←
          match raw with
          | .ok value =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VMOf.pure (Except.ok value : Except ConverseError String)
          | .error e =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VMOf.pure (Except.error e)
        match decoded with
        | .ok value =>
            do
              counts.armVM (s!"{step.name}-step-dispatch")
              LeanIn.Runtime.VMOf.pure (Except.ok [s!"{step.name}:{value}"])
        | .error e =>
            do
              counts.armVM (s!"{step.name}-step-dispatch")
              match e with
              | ConverseError.teardownWithOpenStretch =>
                  do
                    counts.refusalCaughtVM
                    LeanIn.Runtime.VMOf.pure
                      (Except.ok [s!"{step.name}:refused:ConverseError.teardownWithOpenStretch"])

/-- Value-Except form: replay the whole scripted session, threading the `Except` results. -/
partial def ve7ValueReplay (counts : Ve7Counters) (sentinel : IO.Error)
    (script : List Ve7ScriptedStep) :
    LeanIn.Runtime.VMOf SessionError (Except SessionError (List String)) :=
  match script with
  | [] => LeanIn.Runtime.VMOf.pure (Except.ok [])
  | step :: rest => do
      let tokens ← ve7ValueStep counts sentinel step
      let restResult ← ve7ValueReplay counts sentinel rest
      match tokens, restResult with
      | .ok first, .ok more => LeanIn.Runtime.VMOf.pure (Except.ok (first ++ more))
      | .ok _, .error err => LeanIn.Runtime.VMOf.pure (Except.error err)
      | .error err, _ => LeanIn.Runtime.VMOf.pure (Except.error err)

/-- Raise form: replay the session steps except teardown, raising `SessionError` natively and
catching the settlement refusal at the `tryE` handler with a constructor match; the drain step's
abort is observed through `requestScope`'s `OutcomeOf.aborted` (with an `attempt` decode at the
outcome boundary), never as a typed-error match arm. -/
partial def ve7RaiseSessionReplay (counts : Ve7Counters) (sentinel : IO.Error)
    (script : List Ve7ScriptedStep) :
    LeanIn.Runtime.VMOf SessionError (List String) :=
  match script with
  | [] => LeanIn.Runtime.VMOf.pure []
  | step :: rest => do
      let tokens ←
        match step.outcome with
        | .ok value => LeanIn.Runtime.VMOf.pure [s!"{step.name}:{value}"]
        | .sessionRefusal err =>
            LeanIn.Runtime.VMOf.tryE
              (LeanIn.Runtime.VMOf.throwE err
                : LeanIn.Runtime.VMOf SessionError (List String))
              (fun caught => do
                let token ←
                  match caught with
                  | SessionError.settlementRefused =>
                      do
                        counts.refusalCaughtVM
                        counts.recoveryHandledVM
                        LeanIn.Runtime.VMOf.pure
                          [s!"{step.name}:refused:SessionError.settlementRefused:recovered"]
                  | SessionError.opFailureMapped =>
                      LeanIn.Runtime.VMOf.pure
                        [s!"{step.name}:refused:SessionError.opFailureMapped"]
                LeanIn.Runtime.VMOf.pure token)
        | .transportAbort =>
            let drain : LeanIn.Runtime.VMOf SessionError
                (LeanIn.Runtime.OutcomeOf SessionError Unit) :=
              ve7DrainMachine (ε := SessionError) sentinel
            let attempted ← LeanIn.Runtime.VM.attempt drain
            let outcome ←
              match attempted with
              | .ok o =>
                  do
                    counts.armVM (s!"{step.name}-attempt-outcome-decode")
                    LeanIn.Runtime.VMOf.pure o
              | .error err =>
                  do
                    counts.armVM (s!"{step.name}-attempt-outcome-decode")
                    LeanIn.Runtime.VMOf.throwE err
            let tag := ve7DrainOutcomeTag sentinel outcome
            counts.setAbortTagVM tag
            LeanIn.Runtime.VMOf.pure [s!"{step.name}:{tag}"]
        | .teardownRefusal _ => LeanIn.Runtime.VMOf.pure []
      let restTokens ← ve7RaiseSessionReplay counts sentinel rest
      LeanIn.Runtime.VMOf.pure (tokens ++ restTokens)

/-- Raise form: the teardown family's machine raises its `ConverseError` refusal and catches it at
a `tryE` handler matching the constructor. -/
def ve7RaiseTeardownMachine (counts : Ve7Counters) (err : ConverseError) :
    LeanIn.Runtime.VMOf ConverseError String :=
  LeanIn.Runtime.VMOf.tryE
    (LeanIn.Runtime.VMOf.throwE err : LeanIn.Runtime.VMOf ConverseError String)
    (fun caught => do
      let token ←
        match caught with
        | ConverseError.teardownWithOpenStretch =>
            do
              counts.refusalCaughtVM
              LeanIn.Runtime.VMOf.pure
                "teardown:refused:ConverseError.teardownWithOpenStretch"
      LeanIn.Runtime.VMOf.pure token)

/-- The script's session steps (everything but teardown). -/
def ve7SessionSteps (script : List Ve7ScriptedStep) : List Ve7ScriptedStep :=
  script.filter fun step =>
    match step.outcome with
    | .teardownRefusal _ => false
    | _ => true

/-- The script's teardown refusal constructor. -/
def ve7TeardownError (script : List Ve7ScriptedStep) : ConverseError :=
  match script.find? (fun step =>
      match step.outcome with
      | .teardownRefusal _ => true
      | _ => false) with
  | some step =>
      match step.outcome with
      | .teardownRefusal err => err
      | _ => ConverseError.teardownWithOpenStretch
  | none => ConverseError.teardownWithOpenStretch

/-- One form's observation of the scripted session. -/
structure Ve7FormResult where
  trace : List String
  arms : Nat
  boundaries : List String
  refusals : Nat
  recoveries : Nat
  abortTag : String

def ve7JoinTrace (tokens : List String) : String :=
  match tokens with
  | [] => ""
  | first :: rest => rest.foldl (fun acc s => acc ++ "|" ++ s) first

/-- Run the value-Except form over the scripted session; the top-level result cell's `Except` is
decoded with an explicit `.ok`/`.error` match. -/
def ve7RunValueForm (script : List Ve7ScriptedStep) (sentinel : IO.Error) :
    IO Ve7FormResult := do
  let counts ← Ve7Counters.new
  let cell ← LeanIn.Runtime.RawCell.new
  LeanIn.Runtime.VM.runToCell (ve7ValueReplay counts sentinel script) cell
  let cellValue ← IO.mkRef (none : Option (Except SessionError (List String)))
  LeanIn.Runtime.RawCell.await cell (fun v => cellValue.set (some v))
  let trace ←
    match ← cellValue.get with
    | some (.ok tokens) =>
        do
          counts.armIO "top-cell-decode"
          pure tokens
    | some (.error _) =>
        do
          counts.armIO "top-cell-decode"
          throw (IO.userError "vmerrors: VE7 value session returned an unhandled Except")
    | none =>
        throw (IO.userError "vmerrors: VE7 value session cell resolved no value")
  pure {
    trace := trace
    arms := ← counts.arms.get
    boundaries := ← counts.boundaries.get
    refusals := ← counts.refusals.get
    recoveries := ← counts.recoveries.get
    abortTag := ← counts.abortTag.get }

/-- Run the raise form over the scripted session: the teardown outcome is decoded from `attempt`
at its outcome boundary, the session outcome is decoded from the spawn cell (`runToCell` resolving
a `RawCell (Except SessionError ...)`), and the drain outcome boundary decode runs inside the
session machine. No `.ok`/`.error` match arm exists anywhere else. -/
def ve7RunRaiseForm (script : List Ve7ScriptedStep) (sentinel : IO.Error) :
    IO Ve7FormResult := do
  let counts ← Ve7Counters.new
  let teardownAttempt ← runObserved
    (LeanIn.Runtime.VM.attempt (ve7RaiseTeardownMachine counts (ve7TeardownError script)))
  let teardownToken ←
    match teardownAttempt with
    | .ok token =>
        do
          counts.armIO "teardown-attempt-outcome-decode"
          pure token
    | .error _ =>
        do
          counts.armIO "teardown-attempt-outcome-decode"
          pure "teardown:unhandled"
  let cell ← LeanIn.Runtime.RawCell.new
  LeanIn.Runtime.VM.runToCell
    (LeanIn.Runtime.VM.attempt
      (ve7RaiseSessionReplay counts sentinel (ve7SessionSteps script))) cell
  let cellValue ← IO.mkRef (none : Option (Except SessionError (List String)))
  LeanIn.Runtime.RawCell.await cell (fun v => cellValue.set (some v))
  let sessionTokens ←
    match ← cellValue.get with
    | some (.ok tokens) =>
        do
          counts.armIO "session-spawn-cell-decode"
          pure tokens
    | some (.error _) =>
        do
          counts.armIO "session-spawn-cell-decode"
          throw (IO.userError "vmerrors: VE7 raise session escaped its catches")
    | none =>
        throw (IO.userError "vmerrors: VE7 raise session cell resolved no value")
  pure {
    trace := sessionTokens ++ [teardownToken]
    arms := ← counts.arms.get
    boundaries := ← counts.boundaries.get
    refusals := ← counts.refusals.get
    recoveries := ← counts.recoveries.get
    abortTag := ← counts.abortTag.get }

/-- VE7: the consumer fixture showing the match-count collapse: the same scripted session in the
value-Except form and the raise form produces identical semantic traces, both typed refusals
caught with their constructors, one recovery handled, one transport abort tagged `aborted` with an
`IO.Error` reason, and strictly fewer explicit `.ok`/`.error` match arms executed by the raise
form. -/
def caseVE7 : IO UInt32 := do
  let sentinel := IO.Error.userError "vmerrors: VE7 transport abort sentinel"
  let script := ve7SessionScript
  let valueResult ← ve7RunValueForm script sentinel
  let raiseResult ← ve7RunRaiseForm script sentinel
  let tracesEqual := valueResult.trace == raiseResult.trace
  let refusalsField :=
    if valueResult.refusals == raiseResult.refusals then
      toString raiseResult.refusals
    else
      s!"{valueResult.refusals}/{raiseResult.refusals}"
  let recoveryField :=
    if valueResult.recoveries == raiseResult.recoveries then
      toString raiseResult.recoveries
    else
      s!"{valueResult.recoveries}/{raiseResult.recoveries}"
  let abortField :=
    if valueResult.abortTag == raiseResult.abortTag then
      valueResult.abortTag
    else
      s!"{valueResult.abortTag}/{raiseResult.abortTag}"
  let ok := raiseResult.arms < valueResult.arms && tracesEqual &&
    valueResult.refusals == 2 && raiseResult.refusals == 2 &&
    valueResult.recoveries == 1 && raiseResult.recoveries == 1 &&
    valueResult.abortTag == "aborted:IO.Error" &&
    raiseResult.abortTag == "aborted:IO.Error"
  for name in valueResult.boundaries do
    IO.println s!"vmerrors-detail|case=VE7|form=value|boundary={name}"
  for name in raiseResult.boundaries do
    IO.println s!"vmerrors-detail|case=VE7|form=raise|boundary={name}"
  IO.println s!"VE7 value-trace={ve7JoinTrace valueResult.trace}"
  IO.println s!"VE7 raise-trace={ve7JoinTrace raiseResult.trace}"
  IO.println s!"vmerrors|case=VE7|value={valueResult.arms}|raise={raiseResult.arms}|traces-equal={yesNo tracesEqual}|refusals-caught={refusalsField}|recovery={recoveryField}|abort={abortField}|ok={yesNo ok}"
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
    | "VE7" => VmErrorsProbe.caseVE7
    | other =>
      IO.eprintln s!"vmerrors: unknown case {other}"
      return 2
  | _ =>
    IO.eprintln "usage: lake env lean --run tests/vm-errors-probe.lean VE1|VE3|VE4|VE5|VE6|VE7"
    return 2
