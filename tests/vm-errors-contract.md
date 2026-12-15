# VM raise and abort channels — behaviour check

The VM machine's raise channel is parameterized by the machine's error type `ε`, while its abort channel stays `IO.Error` at every `ε`. A client driver program declares its own `ConverseError` raise type and exercises the public `LeanIn.Runtime.VMOf`/`VM` surface: a typed raise is caught by `tryE`, wrapped by `attempt`, and left uncaught under `VM.run`; an abort bypasses `tryE` and `attempt`, is handled by `tryAbort`/`requestScope`, is tagged `OutcomeOf.aborted` with an `IO.Error` reason, and fails loudly unscoped.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/vm-errors-contract.sh VE1
nix develop -c bash tests/vm-errors-contract.sh VE2
nix develop -c bash tests/vm-errors-contract.sh VE3
nix develop -c bash tests/vm-errors-contract.sh VE5
nix develop -c bash tests/vm-errors-contract.sh VE6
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

### VE5 — `async def` try/catch compiles and catches

**Actor.** The probe program, `tests/vm-errors-probe.lean`, fourth case: `async def ... raises SessionError` machines whose bodies contain `try ... catch e => ...`.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE5`, which elaborates the probe through `nix develop -c lake env lean tests/vm-errors-probe.lean` (no loader), runs the VE5 case through the interpreter loader idiom, and asserts on the single record line it printed. The boundary is elaboration and execution of the compiled machine form: the handler entry state, the fail-slot/`throw_` re-routing within the try extent, and the post-try continuation.

**Given.** The client `SessionError` type with `settlementRefused` and `opFailureMapped` constructors and its `IntoRaise`/`OutOfRaise` instances, plus pure `async def ... raises SessionError` machines over `IO` refs and pure values.

**When.** The probe runs six `SessionError` machines whose bodies use `try`/`catch`: one throws `SessionError.settlementRefused` inside the try extent and matches the caught constructor in a `catch e =>` handler before continuing; one completes its try body normally and continues after the try; one throws inside the try extent and catches with the `catch _ =>` spelling before continuing; one throws from a `catch e =>` handler; one nests a `try` inside a `try` with the inner `try` in a match arm as the syntactic boundary, so the inner catch shadows the outer while the outer catches the inner handler's re-raise; and one has an outer variable named `e` that shares the caught binder's name and is returned after the try.

**Then.** The probe prints
`vmerrors|case=VE5|caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|ok=yes`
and the fixture reads each value from its own named field: a typed throw inside the try extent is caught with its constructor observed (`caught=SessionError`); the post-try continuation runs on both the caught and the success path, and `catch _ =>` catches before continuing (`handler-continues=yes`); a throw in the handler re-raises to the outer fail channel, observed at both the machine's failure terminal and the outer catch of the nested trys (`reraise-to-outer=yes`); the nested inner catch shadows the outer while the outer still catches the inner handler's re-raise, and an outer variable sharing the caught binder's name survives the try with the caught constructor still observed in the handler (`nested-shadow=yes`); and `ok=yes`.

**Why.** `try`/`catch` must lower to the existing three-continuation machine form rather than interpret-time `tryE` alone: the handler must see the typed error, re-routing must stay within the extent so handler throws escalate, nested trys must shadow, and the caught binder must be alpha-renamed so an outer same-named variable is not clobbered.

### VE6 — a `throw` in a `close` tail is terminal under a try scope

**Actor.** The probe program, fifth case in `tests/vm-errors-probe.lean`, together with the generated-declaration dump probe `tests/vm-errors-probe-closeTail.lean`.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE6`, which first elaborates `tests/vm-errors-probe-closeTail.lean` through `nix develop -c lake env lean tests/vm-errors-probe-closeTail.lean` (no loader) and asserts from the generated `step` bodies, then compiles and links `tests/vm-errors-probe.lean` as a native caller (the same probe file; `withCarrierLoop` needs a real carrier loop, and the interpreter loader does not run the compiled `private initialize` globals behind `CarrierLoop`) and runs its VE6 case over two generated machines. The boundary is elaboration and execution of the close-tail interaction: `closeTail`'s inline terminal emission versus the enclosing try's fail re-routing.

**Given.** The dump probe defines `ve6DumpCloseTail` (try extent whose body awaits `LeanIn.Runtime.Io.closeRaw` and then throws in either close-tail branch, with a catch handler) and `ve6DumpOrdinary` (try around an ordinary typed throw), both raising `SessionError`; it also guards elaboration of a machine whose close tail contains a `try` with the unchanged refusal. The execution probe defines `ve6CloseTail` (same close-tail shape) and `ve6OrdinaryControl` (ordinary typed throw under try).

**When.** The dump probe prints both generated `step` bodies, and the fixture asserts the relations: the close-tail branch delivers `__asyncDone.fail` with the typed constructor directly on both tail branches while the catch entry state is present in the `step` match but unreached from that branch; the ordinary-throw control's branch jumps to the catch entry state carrying the typed error rather than failing directly; and a `try` inside a close tail is refused with `async: only pure statements or a completion may follow 'closeRaw'`. The VE6 case then runs `ve6CloseTail` on a `LeanIn.Net.Pipe.pair` end adopted with `Pipe.End.adopt` on a `Runtime.withCarrierLoop`-started carrier loop and observes its completion fail slot while the enclosing catch does not fire; the same completion observer runs the ordinary control in the same invocation.

**Then.** The generated-declaration dump carries the close-tail direct-fail/ordinary-jump relation, and the probe prints
`vmerrors|case=VE6|close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes`
and the fixture reads each value from its own named field: the close-tail throw reaches the machine's failure terminal (`close-tail-throw=terminal`), the enclosing catch does not fire (`catch-did-not-fire=yes`), and the affirmative control's try around an ordinary typed throw does fire its catch (`control-catch-fired=yes`), so the detector distinguishes the two in the same run; and `ok=yes`.

**Why.** A `throw` in a `close` tail was terminal before this item and must stay terminal under a new enclosing `try`: catching it would be a semantics change and would break the no-suspension invariant after `closeRaw`, while a `try` placed inside the tail remains refused.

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

### VE5 — pre-fix refusal of an `async def` try/catch

At `2383ea7`, `parseItem` has no `doTry` alternative (`LeanIn/Async.lean:223-250`), so an `async def` body containing `try ... catch` is refused at its do-item fallback. The probe `probe-old-c.lean` carries the module and `public section` header (plan D4) and the same machine body:

```lean
module

public import LeanIn
public import LeanIn.Async

open LeanIn

public section

inductive ConverseError where
  | teardownWithOpenStretch

async def probeOldC (u : Unit) : Unit := do
  let unused := u
  try
    throw ConverseError.teardownWithOpenStretch
  catch e =>
    let other := e
    return ()

end
```

Command, from the fresh throwaway extraction of `2383ea7`:

`nix develop -c lake env lean probe-old-c.lean`

Exit status: `1`. Lean's diagnostic (on stdout; stderr carried only nix eval-cache link warnings) is:

```
probe-old-c.lean:13:0: error: async: unsupported do-item: (Term.doTry
 "try"
 (Term.doSeqIndent [(Term.doSeqItem (Term.doExpr (Term.app `throw [`ConverseError.teardownWithOpenStretch])) [])])
 [(Term.doCatch
   "catch"
   `e
   []
   "=>"
   (Term.doSeqIndent
    [(Term.doSeqItem
      (Term.doLet "let" [] (Term.letConfig []) (Term.letDecl (Term.letIdDecl (Term.letId `other) [] [] ":=" `e)))
      [])
     (Term.doSeqItem
      (Term.doReturn "return" [(Term.tuple (Term.hygienicLParen "(" (hygieneInfo `[anonymous])) [] ")")])
      [])]))]
 [])
```

The refusal matches `async: unsupported do-item: (Term.doTry ...)`; no `vmerrors|case=VE5|` record line exists, so VE5's Then fails at the record-line assertion on unfixed production.

### VE6 — the try-scoped close-tail boundary is absent

At `2383ea7` the try-scoped close-tail boundary does not exist under any name. Census in the fresh throwaway extraction:

```sh
status=0; grep -rnE 'doTry|CatchRoute|failTo' LeanIn/Async.lean || status=$?
# no output; status=1 (absent)
grep -c 'closeTail' LeanIn/Async.lean
# 8 (affirmative control: the same detector finds the existing close-tail generator)
```

Two base facts establish the absence. First, `try` does not parse in an `async def` at base — the VE5 refusal above is the base observation. Second, `closeTail` at base already compiles a tail `throw` directly to the completion's fail channel with no catch structure (`LeanIn/Async.lean:912-921`, the `[.throw_ e]` branch at `918-921` emits `($(mkIdent done)).fail $(⟨e⟩)`), so there is no enclosing catch to route around. The close-tail machine written without `try` against that surface is `probe-old-closeTail.lean`:

```lean
module

public import LeanIn
public import LeanIn.Async

open LeanIn

public section

async def probeBaseCloseTail (c : LeanIn.Runtime.Conn) : Unit := do
  let accepted : Bool := await (LeanIn.Runtime.Io.closeRaw c)
  if accepted then
    throw (IO.userError "close-tail terminal")
  else
    throw (IO.userError "close-tail refused")

end

#print probeBaseCloseTail.step
```

Command, from the fresh throwaway extraction of `2383ea7`:

`nix develop -c lake env lean probe-old-closeTail.lean`

Exit status: `0`. The generated `step` body printed on stdout (stderr carried only nix eval-cache link warnings) is:

```
def probeBaseCloseTail.step : Runtime.Conn → probeBaseCloseTail.St → IO Unit :=
fun c st =>
  match st with
  | probeBaseCloseTail.St.s0 __asyncDone => do
    let accepted ← Runtime.Io.closeRaw c
    if accepted = true then do
        __asyncDone.fail (IO.userError "close-tail terminal")
        pure ()
      else do
        __asyncDone.fail (IO.userError "close-tail refused")
        pure ()
```

The base dump shows the close-tail branch delivering `__asyncDone.fail` directly with only the entry state `s0` and no catch state anywhere in the generated step. No cut is constructed; VE6 records the try-scoped close-tail boundary as a new surface, and its contract is pinned green on the final bytes.
