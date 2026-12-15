# VM raise and abort channels — behaviour check

The VM machine's raise channel is parameterized by the machine's error type `ε`, while its abort channel stays `IO.Error` at every `ε`. A client driver program declares its own `ConverseError` raise type and exercises the public `LeanIn.Runtime.VMOf`/`VM` surface: a typed raise is caught by `tryE`, wrapped by `attempt`, and left uncaught under `VM.run`; an abort bypasses `tryE` and `attempt`, is handled by `tryAbort`/`requestScope`, is tagged `OutcomeOf.aborted` with an `IO.Error` reason, and fails loudly unscoped.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/vm-errors-contract.sh VE1
nix develop -c bash tests/vm-errors-contract.sh VE2
nix develop -c bash tests/vm-errors-contract.sh VE3
```

Exit status: `0` the selected scenario's Then holds; `1` the selected scenario's own Then does not hold; `2` a setup error before the assertion (the library or the interpreter loader did not build, the scratch directory could not be created, the bounded invocation did not finish, or the detector's own controls do not hold).

The probe is `tests/vm-errors-probe.lean`. Its elaboration half is `lake env lean tests/vm-errors-probe.lean` without any loader; the compile refusal is part of the scenario's own boundary. Its behaviour half uses the repository's existing static-archive interpreter loader idiom (`tests/pinned-api-contract.sh`): the fixture builds `LeanIn:static`, `netuv` and `pinned_cell`, links a scratch `lp-loader.so` into a temporary directory outside the tracked tree, and runs `lake env lean --load-dynlib=<tmp>/lp-loader.so --run tests/vm-errors-probe.lean VE<n>`. The scratch library is removed on exit and never committed. The machines use pure `IO` leaves: no socket, no clock, no external system.

Each scenario reads the single `vmerrors|case=VE<n>|...` record line its probe run printed, binds each value to its own named field, and rejects a near miss through a detector exercised inside the same invocation: a well-formed record must be accepted, and records with a wrong field value, a missing, repeated, reordered or extra field, an empty value, or a wrong channel tag must be rejected. A detector that does not hold is a fixture defect (exit 2), never the scenario's Then.

## Scenarios

### VE1 — a typed raise is caught, wrapped by `attempt`, and exits an uncaught `VM.run`

**Actor.** A client driver program, `tests/vm-errors-probe.lean`, written against the public LeanIn surface and declaring its own `ConverseError` raise type.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE1`, which elaborates the probe through `nix develop -c lake env lean tests/vm-errors-probe.lean` (no loader) and then runs the probe through the interpreter loader idiom and asserts on the single record line it printed.

**Given.** A client `ConverseError` type with a `teardownWithOpenStretch` constructor, a client-side `OutOfRaise ConverseError` instance rendering that constructor into an `IO.Error`, and machines whose leaves are pure `IO` refs.

**When.** The probe raises `ConverseError.teardownWithOpenStretch` through `throwE` against a `VMOf ConverseError` machine and catches it with `tryE`, whose handler matches the typed constructor; it wraps an uncaught typed raise in `attempt` and matches the `Except` returned; and it runs a second machine with the same typed raise uncaught under `VM.run`, catching the thrown `IO.Error` at the resume site.

**Then.** The probe prints
`vmerrors|case=VE1|raised=typed|caught=typed|attempt=typed|uncaught=IO.Error:<payload>|ok=yes`
and the fixture reads each field from its own named field: the raised value delivered to the `tryE` handler and the handler's own match both carry the typed constructor (`raised=typed`, `caught=typed`); `attempt` returns `.error` carrying the typed constructor (`attempt=typed`); the uncaught `VM.run` exit throws through `IO.Error` with the typed constructor's name as the payload (`uncaught=IO.Error:ConverseError.teardownWithOpenStretch`); and `ok=yes`.

**Why.** Before this boundary exists, the raise channel is fixed at `IO.Error`, so a client's typed error can neither be raised through `throwE` nor matched by a typed handler; the record line binds the typed raise, the typed catch, the `Except` result and the `OutOfRaise` exit of the same channel.

### VE3 — the abort channel stays `IO.Error` at every raise type

**Actor.** The same client driver program, second case, declaring `ConverseError` as its raise type.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE3`, which elaborates and runs the probe as in VE1 and reads the single `vmerrors|case=VE3|...` record its run printed.

**Given.** A `ConverseError` raise type and its client-side instances, a transport-abort sentinel `IO.Error`, and machines whose leaves are pure `IO` refs.

**When.** The probe runs, under `requestScope`, an abort behind `tryE`, an abort behind `attempt`, a wrapped leaf whose own failure aborts under `abortOnFailure`, a successful wrapped leaf followed by a typed `throwE`, and a direct `tryAbort` over an abort; it also runs an unscoped abort under `VM.run`. It renders the `OutcomeOf ConverseError Unit` tag through a function whose `.aborted` branch feeds the reason through an `IO.Error` parameter and whose `.error` branch matches the client constructor.

**Then.** The probe prints
`vmerrors|case=VE3|abort-bypasses-tryE=yes|abort-bypasses-attempt=yes|transport-aborts=yes|scoped-outcome=aborted:IO.Error|unscoped-loud=yes`
and the fixture reads each field from its own named field: an abort passes `tryE` and `attempt` and is handled by `tryAbort` (`abort-bypasses-tryE=yes`, `abort-bypasses-attempt=yes`); `abortOnFailure` classifies the failure of the operation it wraps while a later typed `throwE` stays in the raise channel as `OutcomeOf.error` carrying the typed constructor (`transport-aborts=yes`); the request-scoped abort is tagged `aborted` with an `IO.Error` reason (`scoped-outcome=aborted:IO.Error`); and the unscoped abort throws its `IO.Error` reason at the resume site (`unscoped-loud=yes`).

**Why.** Parameterizing the raise channel must not collapse it with the abort channel: a transport abort stays an `IO.Error` at every `ε`, never caught by `tryE` or `attempt`, only handled by `tryAbort`/`requestScope`, and still fails loudly unscoped.

### VE2 — the named-constructor census is empty outside `Runtime/VM.lean`

**Actor.** The shell fixture `tests/vm-errors-contract.sh`, acting on the repository tree itself.

**Boundary.** The public source tree: every fully-qualified VM constructor name outside `LeanIn/Runtime/VM.lean`, and the inductive/abbrev duality inside it, backed by a build of the sweep-touched exes (`vmScope`, `controls`, `defuncEcho`, `drainDeadline`, `scopeCancel`, `stopDeadline`). VE2 is the shell-only exception to the probe-record pattern: it runs no probe. The behavioral half is delegated: VE1 green plus `nix develop -c lake build vmScope controls` green plus `tests/vm-scope.sh` green prove the surviving sites resolve and behave.

**Given.** A tree whose `LeanIn/Runtime/VM.lean` carries `inductive VMOf` and `abbrev VM`, with the sweep's sites either repaired (the authorized dot form at `LeanIn/Test/Control.lean:5517`) or dot-constructing through the abbrev (`LeanIn/Exe/VMScope.lean:37-38`, expected zero-edit). At `2383ea7` the tree still has `LeanIn.Runtime.VM.tryE` at `LeanIn/Test/Control.lean:5517`.

**When.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE2` runs, in order, the constructor-name census over `LeanIn/**/*.lean` outside `Runtime/VM.lean`, the dual-path census `grep -rn "inductive VMOf\|abbrev VM\b" LeanIn/Runtime/VM.lean`, the `^inductive VM ` count over `Runtime/VM.lean`, and then builds the sweep-touched exes with `lake build vmScope controls defuncEcho drainDeadline scopeCancel stopDeadline`.

**Then.** The constructor-name census returns zero hits outside `LeanIn/Runtime/VM.lean`, printing every hit's `path:line` on failure; the dual-path census returns exactly two hits — the `VMOf` inductive line and the `VM` abbrev line — and `^inductive VM ` is counted at `0`; the build-evidence half exits `0`. In the same invocation the fixture's own controls accept the known `LeanIn/Test/Control.lean:5517` hit and reject near misses (the repaired dot form, `VMOf.tryE`, a longer constructor prefix, a non-constructor combinator, an empty-prefixed name, and a match inside `Runtime/VM.lean`). A detector control or the build-evidence half failing is a setup error (exit `2`), never the census Then (exit `1`).

**Why.** The parameterization keeps the combinators in `namespace VM` but moves the constructors to `VMOf`; the `VM` abbrev resolves dot-forms under expected type, so a surviving fully-qualified constructor name outside `VM.lean` is a site that cannot elaborate, and a second old-named inductive would be a forbidden dual path. The census is the pinned evidence that the sweep is complete and the single inductive/abbrev pair is the compat surface.

### VE4 — ε reaches the completion record without re-encoding

**Actor.** The probe program, `tests/vm-errors-probe.lean`, third case: a client declaring `raises SessionError` on an `async def` machine.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE4`, which elaborates the probe through `nix develop -c lake env lean tests/vm-errors-probe.lean` (no loader), runs the VE4 case through the interpreter loader idiom, and elaborates the dedicated expected-refusal probe `tests/vm-errors-probe-crossE.lean` through `nix develop -c lake env lean tests/vm-errors-probe-crossE.lean`. The boundary is the generated async-def surface: the public entry `Task.EAsync E R`, the runner's `CompletionOf E R` parameter, `spawn`'s `RawCell (Except E R)`, and a machine-call await between two machines of the same family.

**Given.** A client `SessionError` type with `settlementRefused` and `opFailureMapped` constructors, its `IntoRaise`/`OutOfRaise` instances, a pure `Awaitable Unit Ve4Pending Unit` whose `await` delivers a leaf `IO.Error` to the fail channel, and machines over pure leaves. The cross-raise probe declares `SessionError` and `ConverseError` and two machines whose raise types differ.

**When.** The probe runs a caller `async def ... raises SessionError` that machine-call awaits a same-family callee `async def ... raises SessionError` whose body throws `SessionError.settlementRefused`, driving the caller's generated `CompletionOf SessionError Unit` runner; runs an `async def ... raises SessionError` whose body awaits `LeanIn.Async.Machine.awaitOp () Ve4Pending.leafFailure` and whose `Awaitable` instance delivers the failing `IO.Error` to the generated fail slot; and elaborates a machine declared without `raises` against the public entry ascribed to `LeanIn.Task.EAsync IO.Error Unit`. It also elaborates `tests/vm-errors-probe-crossE.lean`, where a caller raising `SessionError` machine-call awaits a callee raising `ConverseError`.

**Then.** The probe prints
`vmerrors|case=VE4|raises=SessionError|entry=EAsync|callee-raise-crosses=yes|op-fail-mapped=yes|legacy-machine=IO.Error|ok=yes`
and the fixture reads each value from its own named field: the caller's `CompletionOf SessionError Unit` fail slot receives the callee's `SessionError.settlementRefused` constructor unchanged, matched by constructor rather than by string (`callee-raise-crosses=yes`); the awaited operation's leaf `IO.Error` reaches the fail slot mapped once through `IntoRaise.ofIOError` to `SessionError.opFailureMapped` (`op-fail-mapped=yes`); the no-`raises` machine's public entry is `LeanIn.Task.EAsync IO.Error Unit` (`legacy-machine=IO.Error`) and still runs; the caller's public entry is `Task.EAsync SessionError Unit` (`raises=SessionError`, `entry=EAsync`); and `ok=yes`. The cross-raise probe fails to elaborate with a refusal naming both raise types and the one-raise-type-per-family boundary; a passing elaboration fails the Then.

**Why.** The raise type must flow through the completion record unchanged: a typed raise crosses a machine-call await without re-encoding, an `IO.Error` operation failure maps into ε once at the generated fail slot, a legacy machine keeps `IO.Error`, and a cross-family machine-call await is refused loudly rather than silently re-encoded.

## Base observations at 2383ea7

The pre-boundary revision for this slice is `2383ea7`. The observations below were made in a throwaway extraction of that revision (`git archive 2383ea7 | tar -x`), leaving the item worktree untouched.

### VE1 — pre-fix refusal of the typed raise

The equivalent machine written against the old `VM α` surface is `probe-old-a.lean`:

```lean
module
public import LeanIn

open LeanIn

public section

inductive ConverseError where
  | teardownWithOpenStretch

def probeOldA : LeanIn.Runtime.VM Unit :=
  LeanIn.Runtime.VM.tryE
    (LeanIn.Runtime.VM.throwE ConverseError.teardownWithOpenStretch : LeanIn.Runtime.VM Unit)
    (fun _ => LeanIn.Runtime.VM.pure ())

end
```

Command: `nix develop -c lake env lean probe-old-a.lean`

Exit status: `1`. The diagnostic (printed by `lean` on stdout; stderr carried only nix eval-cache link warnings) is:

```
probe-old-a.lean:13:30: error: Application type mismatch: The argument
  ConverseError.teardownWithOpenStretch
has type
  ConverseError
but is expected to have type
  IO.Error
in the application
  Runtime.VM.throwE ConverseError.teardownWithOpenStretch
```

The old `VM` surface's `throwE` accepts only `IO.Error`, so the typed-raise probe does not elaborate and prints no `vmerrors|case=VE1|` record line; VE1's Then therefore fails at the record-line assertion on unfixed production.

### VE3 — the `VMOf`-typed abort boundary is absent

At `2383ea7` the `VMOf` type does not exist under any name. Census in the throwaway extraction:

```sh
grep -c "inductive VMOf" LeanIn/Runtime/VM.lean    # 0 (exit status 1)
grep -rn "VMOf" LeanIn --include='*.lean' | wc -l   # 0
```

Affirmative control for the same search: `grep -c "^inductive VM " LeanIn/Runtime/VM.lean` returns `1`, showing that the detector finds the existence of the old inductive under its old name.

The equivalent abort behaviour exists under the old name and holds at `2383ea7`: `nix develop -c bash tests/vm-scope.sh` exits `0` with

```
vmScope|scope=true|pure=1|throw=1|abort=1|finalizerFailure=1|ok=true
vm-scope: ok
```

and `Control.lean`'s VM abort controls hold at the same revision. VE3 therefore records the `VMOf`-typed abort boundary as a new surface rather than a failure of existing behaviour: no cut is staged, and the contract is pinned green on the final bytes.

### VE2 — the census finds `LeanIn/Test/Control.lean:5517` at base

At `2383ea7`, the constructor census over `LeanIn/**/*.lean` outside `LeanIn/Runtime/VM.lean` returns exactly one hit:

`LeanIn/Test/Control.lean:5517:    (LeanIn.Runtime.VM.tryE (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit) fun _ => return ())`

The corrected dual-path pattern matches no line at base (`Runtime/VM.lean` has `inductive VM`, not `inductive VMOf` or `abbrev VM`), and the old-name count `^inductive VM ` over `LeanIn/Runtime/VM.lean` is `1`. In the throwaway extraction of `2383ea7`, `nix develop -c bash tests/vm-errors-contract.sh VE2` therefore exits `1` with the constructor census assertion naming exactly that hit — the Then fires before the build-evidence half.

### VE4 — pre-fix refusal of a typed `async def` throw

At `2383ea7` the generator hardcodes `Completion`'s fail channel to `IO.Error`, and the `raises` clause does not exist. The equivalent machine written against that surface is `probe-old-b.lean`:

```lean
module

public import LeanIn
public import LeanIn.Async

open LeanIn

public section

inductive ConverseError where
  | teardownWithOpenStretch

async def probeAsyncThrow (u : Unit) : Unit := do
  let unused := u
  throw ConverseError.teardownWithOpenStretch

end
```

Command, from the throwaway extraction of `2383ea7`:

`nix develop -c lake env lean probe-old-b.lean`

Exit status: `1`. Lean's diagnostic (on stdout; stderr carried only nix link warnings) is:

```
probe-old-b.lean:15:8: error: Application type mismatch: The argument
  ConverseError.teardownWithOpenStretch
has type
  ConverseError
but is expected to have type
  IO.Error
in the application
  __asyncDone.fail ConverseError.teardownWithOpenStretch
```

The typed throw reaches the generated completion's `__asyncDone.fail` slot, which accepts only `IO.Error` at base; neither `tests/vm-errors-probe.lean`'s `raises` clause nor `tests/vm-errors-probe-crossE.lean` can elaborate at that revision, so VE4's record line does not exist and its Then fails at the record-line assertion on unfixed production.
