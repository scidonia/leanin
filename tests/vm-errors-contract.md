# VM raise and abort channels — behaviour check

The VM machine's raise channel is parameterized by the machine's error type `ε`, while its abort channel stays `IO.Error` at every `ε`. A client driver program declares its own `ConverseError` raise type and exercises the public `LeanIn.Runtime.VMOf`/`VM` surface: a typed raise is caught by `tryE`, wrapped by `attempt`, and left uncaught under `VM.run`; an abort bypasses `tryE` and `attempt`, is handled by `tryAbort`/`requestScope`, is tagged `OutcomeOf.aborted` with an `IO.Error` reason, and fails loudly unscoped.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/vm-errors-contract.sh VE1
nix develop -c bash tests/vm-errors-contract.sh VE2
nix develop -c bash tests/vm-errors-contract.sh VE3
nix develop -c bash tests/vm-errors-contract.sh VE5
nix develop -c bash tests/vm-errors-contract.sh VE6
nix develop -c bash tests/vm-errors-contract.sh VE7
nix develop -c bash tests/vm-errors-contract.sh VE8
nix develop -c bash tests/vm-errors-contract.sh VE9
nix develop -c bash tests/vm-errors-contract.sh VE10
nix develop -c bash tests/vm-errors-contract.sh VE11
```

Exit status: `0` the selected scenario's Then holds; `1` the selected scenario's own Then does not hold; `2` a setup error before the assertion (the library or the interpreter loader did not build, the scratch directory could not be created, the bounded invocation did not finish, or the detector's own controls do not hold).

The probe is `tests/vm-errors-probe.lean`. Its elaboration half is `lake env lean tests/vm-errors-probe.lean` without any loader; the compile refusal is part of the scenario's own boundary. Its behaviour half uses the repository's existing static-archive interpreter loader idiom (`tests/pinned-api-contract.sh`): the fixture builds `LeanIn:static`, `netuv` and `pinned_cell`, links a scratch `lp-loader.so` into a temporary directory outside the tracked tree, and runs `lake env lean --load-dynlib=<tmp>/lp-loader.so --run tests/vm-errors-probe.lean VE<n>`. The scratch library is removed on exit and never committed. The machines use pure `IO` leaves: no socket, no clock, no external system.

Each scenario reads the single `vmerrors|case=VE<n>|...` record line its probe run printed, binds each value to its own named field, and rejects a near miss through a detector exercised inside the same invocation: a well-formed record must be accepted, and records with a wrong field value, a missing, repeated, reordered or extra field, an empty value, or a wrong channel tag must be rejected. VE8–VE10 instead drive the public `controls --vm-errors-raise-pair <case> --side <compiled|reference>` mode through `tracePair record` and `tracePair pair`, asserting the recorded transcript, the declared `arms` column, empty stderr and the single pair verdict line. A detector that does not hold is a fixture defect (exit 2), never the scenario's Then.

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

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE5`, which elaborates the probe through `nix develop -c lake env lean tests/vm-errors-probe.lean` (no loader), runs the VE5 case through the interpreter loader idiom, and asserts on the single record line it printed. The boundary is elaboration and execution of the compiled machine form: the handler entry state, the fail-slot/`throw_` re-routing within the try extent, the loop-head and post-loop-rest states inside the extent, and the post-try continuation.

**Given.** The client `SessionError` type with `settlementRefused` and `opFailureMapped` constructors and its `IntoRaise`/`OutOfRaise` instances, plus pure `async def ... raises SessionError` machines over `IO` refs and pure values.

**When.** The probe runs six base `SessionError` machines whose bodies use `try`/`catch`: one throws `SessionError.settlementRefused` inside the try extent and matches the caught constructor in a `catch e =>` handler before continuing; one completes its try body normally and continues after the try; one throws inside the try extent and catches with the `catch _ =>` spelling before continuing; one throws from a `catch e =>` handler; one nests a `try` inside a `try` with the inner `try` in a match arm as the syntactic boundary, so the inner catch shadows the outer while the outer catches the inner handler's re-raise; and one has an outer variable named `e` that shares the caught binder's name and is returned after the try. It also runs seven while-in-try machines: a throwing loop, an awaiting loop whose body awaits a same-family callee raising `SessionError.settlementRefused`, and a post-loop-rest throw, each with a variable used **only** in its catch handler; plus the four contrast shapes whose handler variable is also live post-try (a throwing loop, a throw in the loop body under an `if`, a bare throw at the loop-body terminal, and a failing machine-call await in the loop).

**Then.** The probe prints
`vmerrors|case=VE5|caught=SessionError|handler-continues=yes|reraise-to-outer=yes|nested-shadow=yes|while-payload=SessionError|while-post-try=yes|while-post-loop=SessionError|while-controls=yes|ok=yes`
and the fixture reads each value from its own named field: a typed throw inside the try extent is caught with its constructor observed (`caught=SessionError`); the post-try continuation runs on both the caught and the success path, and `catch _ =>` catches before continuing (`handler-continues=yes`); a throw in the handler re-raises to the outer fail channel, observed at both the machine's failure terminal and the outer catch of the nested trys (`reraise-to-outer=yes`); the nested inner catch shadows the outer while the outer still catches the inner handler's re-raise, and an outer variable sharing the caught binder's name survives the try with the caught constructor still observed in the handler (`nested-shadow=yes`); a handler-only-live variable under a try with a throwing and an awaiting loop compiles, the handler receives the right payload constructor-observed with the handler's variable carried on the loop-head state (`while-payload=SessionError`), the post-try continuation runs after those loop-body failures and after the post-loop-rest throw (`while-post-try=yes`), a handler-only-live variable survives the post-loop rest under the same route with the right payload observed (`while-post-loop=SessionError`), the four contrast shapes all observe their expected handler payload and post-try continuation (`while-controls=yes`); and `ok=yes`.

**Why.** `try`/`catch` must lower to the existing three-continuation machine form rather than interpret-time `tryE` alone: the handler must see the typed error, re-routing must stay within the extent so handler throws escalate, nested trys must shadow, and the caught binder must be alpha-renamed so an outer same-named variable is not clobbered. The while-in-try shapes pin the same extent-routing promise for loop bodies and post-loop rests inside the extent, with contrast shapes as affirmative controls.

### VE6 — a `throw` in a `close` tail is terminal under a try scope

**Actor.** The probe program, fifth case in `tests/vm-errors-probe.lean`, together with the generated-declaration dump probe `tests/vm-errors-probe-closeTail.lean`.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE6`, which first elaborates `tests/vm-errors-probe-closeTail.lean` through `nix develop -c lake env lean tests/vm-errors-probe-closeTail.lean` (no loader) and asserts from the generated `step` bodies, then compiles and links `tests/vm-errors-probe.lean` as a native caller (the same probe file; `withCarrierLoop` needs a real carrier loop, and the interpreter loader does not run the compiled `private initialize` globals behind `CarrierLoop`) and runs its VE6 case over two generated machines. The boundary is elaboration and execution of the close-tail interaction: `closeTail`'s inline terminal emission versus the enclosing try's fail re-routing.

**Given.** The dump probe defines `ve6DumpCloseTail` (try extent whose body awaits `LeanIn.Runtime.Io.closeRaw` and then throws in either close-tail branch, with a catch handler) and `ve6DumpOrdinary` (try around an ordinary typed throw), both raising `SessionError`; it also guards elaboration of a machine whose close tail contains a `try` with the unchanged refusal. The execution probe defines `ve6CloseTail` (same close-tail shape) and `ve6OrdinaryControl` (ordinary typed throw under try).

**When.** The dump probe prints both generated `step` bodies, and the fixture asserts the relations: the close-tail branch delivers `__asyncDone.fail` with the typed constructor directly on both tail branches while the catch entry state is present in the `step` match but unreached from that branch; the ordinary-throw control's branch jumps to the catch entry state carrying the typed error rather than failing directly; and a `try` inside a close tail is refused with `async: only pure statements or a completion may follow 'closeRaw'`. The VE6 case then runs `ve6CloseTail` on a `LeanIn.Net.Pipe.pair` end adopted with `Pipe.End.adopt` on a `Runtime.withCarrierLoop`-started carrier loop and observes its completion fail slot while the enclosing catch does not fire; the same completion observer runs the ordinary control in the same invocation.

**Then.** The generated-declaration dump carries the close-tail direct-fail/ordinary-jump relation, and the probe prints
`vmerrors|case=VE6|close-tail-throw=terminal|catch-did-not-fire=yes|control-catch-fired=yes|ok=yes`
and the fixture reads each value from its own named field: the close-tail throw reaches the machine's failure terminal (`close-tail-throw=terminal`), the enclosing catch does not fire (`catch-did-not-fire=yes`), and the affirmative control's try around an ordinary typed throw does fire its catch (`control-catch-fired=yes`), so the detector distinguishes the two in the same run; and `ok=yes`.

**Why.** A `throw` in a `close` tail was terminal before this item and must stay terminal under a new enclosing `try`: catching it would be a semantics change and would break the no-suspension invariant after `closeRaw`, while a `try` placed inside the tail remains refused.

### VE7 — the consumer fixture shows the match-count collapse

**Actor.** The driver program `tests/vm-errors-probe.lean`, acting as the downstream consumer's typed-error driver: it declares the two typed vocabularies (`SessionError` with its settlement-refusal constructor `settlementRefused`, reused from VE4/VE5, and `ConverseError` with its teardown-refusal constructor `teardownWithOpenStretch`, reused from VE1/VE3) and one scripted session (submit, settle, parse, drain, teardown) over pure `VMOf` leaves.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE7`, which elaborates the probe through `nix develop -c lake env lean tests/vm-errors-probe.lean` (no loader), runs its VE7 case through the interpreter loader idiom, and asserts on the single `vmerrors|case=VE7|...` record line the probe printed together with the probe's own detail lines naming the counted boundaries and the two semantic traces.

**Given.** The existing `SessionError` (`settlementRefused`, `opFailureMapped`) and `ConverseError` (`teardownWithOpenStretch`) types with their client-side `IntoRaise`/`OutOfRaise` instances; one scripted session value `ve7SessionScript` = submit `ok "submitted"`, settle `SessionError.settlementRefused`, parse `ok "parsed"`, drain transport abort, teardown `ConverseError.teardownWithOpenStretch`; a transport-abort sentinel `IO.Error` delivered through `abortOnFailure`'s classification (`requestScope` around a wrapped leaf whose own failure aborts), with no socket and no clock; and a runtime counter in the probe recording each explicit `.ok`/`.error` match arm the form actually executes, its boundary name, each typed refusal caught with its constructor, each recovery handled, and the drain abort tag.

**When.** The probe replays the same scripted session twice. In the **value-Except form**, each session step is a pure-leaf machine delivering an `Except SessionError` value (the teardown step delivers an `Except ConverseError` value), and the driver decodes every effect result with an explicit `.ok`/`.error` match, dispatches on the decoded `Except` with an explicit `.ok`/`.error` match, matches the caught constructor, handles the settlement recovery, decodes the drain attempt result, and finally decodes the top-level result cell's `Except` with an explicit `.ok`/`.error` match. In the **raise form**, the session machine raises `SessionError` natively through `throwE` and catches the settlement refusal at a `tryE` handler matching its constructor (performing the one recovery), the teardown family's `VMOf ConverseError` machine raises `ConverseError.teardownWithOpenStretch` natively and catches it at its own `tryE` handler matching the constructor, the drain step's transport abort arrives as `OutcomeOf.aborted` with its `IO.Error` reason (no typed-error match arm; the `.ok`/`.error` decode exists only around the `attempt` at the drain outcome boundary), the teardown result is decoded from `attempt` at its outcome boundary, and the session result is decoded from a spawn cell (`runToCell` resolving a `RawCell (Except SessionError ...)`) — those three are the only executed `.ok`/`.error` arms. The two forms' semantic traces are compared as ordered token lists.

**Then.** The probe prints one `vmerrors-detail|case=VE7|form=value|boundary=<name>` line per executed value-form arm, one `vmerrors-detail|case=VE7|form=raise|boundary=<name>` line per executed raise-form arm, the two semantic trace lines, and
`vmerrors|case=VE7|value=<n>|raise=<n>|traces-equal=yes|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes`
where both numbers are the probe's own executed-arm counts (the value-Except form's counted boundaries are the five effect decodes, the five per-step dispatches, and the top-level cell decode; the raise form's are the drain attempt-outcome decode, the teardown attempt-outcome decode, and the session spawn-cell decode). The fixture reads each field from its own named field and asserts that `raise < value` strictly with both positive counts, `traces-equal=yes`, `refusals-caught=2` (settlement and teardown, each matched by its constructor), `recovery=1`, and `abort=aborted:IO.Error`; it also checks that the number of boundary detail lines per form equals the record's count for that form, that the expected boundary names are present, and that the probe's printed value-form and raise-form traces are identical and nonempty (the expected tokens are `submit:submitted`, `settle:refused:SessionError.settlementRefused:recovered`, `parse:parsed`, `drain:aborted:IO.Error`, `teardown:refused:ConverseError.teardownWithOpenStretch`).

**Why.** The consumer's motivating claim is that the raise channel removes the defunctionalized `Except` plumbing: the same typed-error driver needs strictly fewer explicit `.ok`/`.error` match arms when errors raise and are caught at policy boundaries than when every effect threads an `Except` value, while the typed refusals, recovery, transport-abort tag, and semantic trace are unchanged. The counts are read from the probe's own runtime record, not grepped from source, so the collapse relation is bound to what actually ran.

### VE8 — compiled and reference traces pair for handler selection

**Actor.** The shell fixture `tests/vm-errors-contract.sh`, driving the public `.lake/build/bin/controls` executable through the public `.lake/build/bin/tracePair` record/pair instrument.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE8`, which builds `controls` and `tracePair` as setup (`lake build controls tracePair`; timeout or build failure exits `2`) and runs `tracePair record` on the compiled side then `tracePair pair` on the reference side for `--vm-errors-raise-pair handler-selection`.

**Given.** Fresh deterministic in-process scripted arms inside `controls`, sharing one `VePairRecorder` across the compiled `async def ... raises VePairError` machine and the hand-written reference CPS form; the record artifact lives under the fixture's scratch directory; no socket, live clock, model or external system is reached; the fixture watchdog is setup-only.

**When.** The fixture records the compiled side with
`.lake/build/bin/tracePair record --scenario VE8 --base c121fa5926b935b466d2160f9a281941951feb81 --out <tmp>/VE8.trace --column 'arms=vmerrorpair-summary|case=handler-selection|:arms' -- .lake/build/bin/controls --vm-errors-raise-pair handler-selection --side compiled`,
then pairs the reference side with
`.lake/build/bin/tracePair pair --record <tmp>/VE8.trace -- .lake/build/bin/controls --vm-errors-raise-pair handler-selection --side reference`.

**Then.** The record artifact header binds `scenario=VE8`, `base=c121fa5926b935b466d2160f9a281941951feb81`, `exit=0`, `bytes-out` equal to the expected transcript byte length and `bytes-err=0`; the declared `arms` column is `arms=vmerrorpair-summary|case=handler-selection|:arms` with value `5`; the recorded compiled transcript is byte-equal to

```text
vmerrorpair-step|case=handler-selection|step=outer-start|value=begin
vmerrorpair-step|case=handler-selection|step=inner-body|value=before-throw
vmerrorpair-step|case=handler-selection|step=inner-catch|value=handlerSelection
vmerrorpair-step|case=handler-selection|step=after-inner|value=continued
vmerrorpair-step|case=handler-selection|step=after-outer|value=done
vmerrorpair-summary|case=handler-selection|arms=5
```

so the inner typed handler observes and matches `handlerSelection`, the post-try continuation continues, the outer handler does not fire (`outer-catch|value=unexpected` is absent) and the recorded stderr is empty. `tracePair record` exits `0` and is quiet on stdout; `tracePair pair` exits `0` with exactly one stdout line `trace-pair|verdict=match|scenario=VE8|base=c121fa5926b935b466d2160f9a281941951feb81` bound by its named fields and empty stderr. The fixture's transcript, header, arms-column and verdict detectors accept the expected values in the same invocation and reject near misses: wrong arms, an extra `outer-catch|value=unexpected` line, a missing `inner-catch` line, a missing summary, a wrong caught constructor value, and header/column/verdict near misses. A detector control failure is a setup error (exit `2`), never the scenario's Then (exit `1`).

**Why.** A compiled nested `try`/`catch` must select the inner typed handler with the same handler matching, post-try continuation and outer-handler non-execution as the reference CPS oracle; pairing both sides through `tracePair` binds the full trace and arm count rather than checking tokens in one side's output.

**Reachability: `new surface`.** Base observation at `c121fa5926b935b466d2160f9a281941951feb81` in `## Base observations at c121fa59` below: the intended public pairing mode and `vmerrorpair`/`VePairRecorder` vocabulary are absent under any name, the base invocation falls through to the bridge-axiom controls without printing a `vmerrorpair` line, and no equivalent nested-handler-selection pairing exposure exists (`tracePair shape --shape trycatch` covers only one simple try/catch; VE5 is compiled-only). No cut is staged; the approved contract is pinned green on the final bytes.

**Mock/fake shape.** In-process scripted arms inside `controls`, a local temp record artifact under the fixture scratch directory, and `tracePair record`/`pair` invocations; no socket, clock, network, model or external system.

**Focused command.** `nix develop -c bash tests/vm-errors-contract.sh VE8`

### VE9 — compiled and reference traces pair for rethrow

**Actor.** The shell fixture `tests/vm-errors-contract.sh`, driving the public `.lake/build/bin/controls` executable through the public `.lake/build/bin/tracePair` record/pair instrument.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE9`, which builds `controls` and `tracePair` as setup and runs `tracePair record` on the compiled side then `tracePair pair` on the reference side for `--vm-errors-raise-pair rethrow`.

**Given.** Fresh deterministic in-process scripted arms inside `controls`, sharing one `VePairRecorder` across the compiled `async def ... raises VePairError` rethrow machine and the hand-written reference CPS form; no socket, live clock, model or external system is reached; the fixture watchdog is setup-only.

**When.** The fixture records the compiled side with
`.lake/build/bin/tracePair record --scenario VE9 --base c121fa5926b935b466d2160f9a281941951feb81 --out <tmp>/VE9.trace --column 'arms=vmerrorpair-summary|case=rethrow|:arms' -- .lake/build/bin/controls --vm-errors-raise-pair rethrow --side compiled`,
then pairs the reference side with
`.lake/build/bin/tracePair pair --record <tmp>/VE9.trace -- .lake/build/bin/controls --vm-errors-raise-pair rethrow --side reference`.

**Then.** The record artifact header binds `scenario=VE9`, `base=c121fa5926b935b466d2160f9a281941951feb81`, `exit=0`, the expected transcript byte length and `bytes-err=0`; the declared `arms` column is `arms=vmerrorpair-summary|case=rethrow|:arms` with value `5`; the recorded compiled transcript is byte-equal to

```text
vmerrorpair-step|case=rethrow|step=outer-start|value=begin
vmerrorpair-step|case=rethrow|step=inner-body|value=before-rethrow
vmerrorpair-step|case=rethrow|step=inner-catch|value=rethrowInner
vmerrorpair-step|case=rethrow|step=outer-catch|value=rethrowOuter
vmerrorpair-step|case=rethrow|step=after-try|value=continued
vmerrorpair-summary|case=rethrow|arms=5
```

so the inner handler rethrows a different typed constructor (`rethrowOuter`), the outer typed handler catches and matches it, the post-try continuation continues and stderr is empty. `tracePair record` exits `0` and is quiet on stdout; `tracePair pair` exits `0` with exactly one stdout line `trace-pair|verdict=match|scenario=VE9|base=c121fa5926b935b466d2160f9a281941951feb81` bound by its named fields and empty stderr. The fixture's transcript, header, arms-column and verdict detectors accept the expected values in the same invocation and reject near misses: a missing `outer-catch` line, a wrong arm count, a wrong outer-catch constructor value, a missing post-try continuation, and header/column/verdict near misses. A detector control failure is a setup error (exit `2`), never the scenario's Then (exit `1`).

**Why.** A throw from inside a typed catch handler must rethrow to the enclosing typed handler with the same constructor identity and continuation as the reference CPS oracle; pairing both sides binds the full trace and arm count.

**Reachability: `new surface`.** Base observation at `c121fa5926b935b466d2160f9a281941951feb81` in `## Base observations at c121fa59` below: the pairing mode and `vmerrorpair`/`VePairRecorder` vocabulary are absent under any name, the base invocation falls through to the bridge-axiom controls without a `vmerrorpair` line, and no equivalent rethrow pairing exposure exists. No cut is staged; the approved contract is pinned green on the final bytes.

**Mock/fake shape.** In-process scripted arms inside `controls`, a local temp record artifact under the fixture scratch directory, and `tracePair record`/`pair` invocations; no socket, clock, network, model or external system.

**Focused command.** `nix develop -c bash tests/vm-errors-contract.sh VE9`

### VE10 — compiled and reference traces pair for close-tail terminality

**Actor.** The shell fixture `tests/vm-errors-contract.sh`, driving the public `.lake/build/bin/controls` executable through the public `.lake/build/bin/tracePair` record/pair instrument.

**Boundary.** One invocation of `nix develop -c bash tests/vm-errors-contract.sh VE10`, which builds `controls` and `tracePair` as setup and runs `tracePair record` on the compiled side then `tracePair pair` on the reference side for `--vm-errors-raise-pair close-tail`.

**Given.** Fresh deterministic in-process scripted arms inside `controls`, sharing one `VePairRecorder` across the compiled `async def ... raises VePairError` close-tail machine and the hand-written reference CPS form. The compiled side adopts a local `LeanIn.Net.Pipe.pair` end on a `LeanIn.Runtime.withCarrierLoop` carrier loop; the reference CPS places the tail throw outside any catch handler; both sides include the same ordinary throw/catch control arm in the same run; no external network, live clock or model is reached; the fixture watchdog is setup-only.

**When.** The fixture records the compiled side with
`.lake/build/bin/tracePair record --scenario VE10 --base c121fa5926b935b466d2160f9a281941951feb81 --out <tmp>/VE10.trace --column 'arms=vmerrorpair-summary|case=close-tail|:arms' -- .lake/build/bin/controls --vm-errors-raise-pair close-tail --side compiled`,
then pairs the reference side with
`.lake/build/bin/tracePair pair --record <tmp>/VE10.trace -- .lake/build/bin/controls --vm-errors-raise-pair close-tail --side reference`.

**Then.** The record artifact header binds `scenario=VE10`, `base=c121fa5926b935b466d2160f9a281941951feb81`, `exit=0`, the expected transcript byte length and `bytes-err=0`; the declared `arms` column is `arms=vmerrorpair-summary|case=close-tail|:arms` with value `4`; the recorded compiled transcript is byte-equal to

```text
vmerrorpair-step|case=close-tail|step=control-body|value=before-throw
vmerrorpair-step|case=close-tail|step=control-catch|value=ordinaryCatch
vmerrorpair-step|case=close-tail|step=close-start|value=begin
vmerrorpair-step|case=close-tail|step=terminal|value=closeTail
vmerrorpair-summary|case=close-tail|arms=4
```

so the ordinary typed throw/catch control fires its catch (`control-catch|value=ordinaryCatch` present in the same run), the post-close tail throw reaches the terminal typed failure (`terminal|value=closeTail`), the enclosing catch does not fire (`catch-fired` absent) and stderr is empty. `tracePair record` exits `0` and is quiet on stdout; `tracePair pair` exits `0` with exactly one stdout line `trace-pair|verdict=match|scenario=VE10|base=c121fa5926b935b466d2160f9a281941951feb81` bound by its named fields and empty stderr. The fixture's transcript, header, arms-column and verdict detectors accept the expected values in the same invocation and reject near misses: an added `catch-fired` branch, a missing `control-catch` affirmative control, a missing `terminal` line, a wrong arm count, and header/column/verdict near misses. A detector control failure is a setup error (exit `2`), never the scenario's Then (exit `1`).

**Why.** A `throw` after `closeRaw` must stay terminal rather than be caught by an enclosing `try`, and the same run pairs that terminal outcome against the reference CPS model while its ordinary catch control demonstrates the detector still observes a firing handler.

**Reachability: `new surface`.** Base observation at `c121fa5926b935b466d2160f9a281941951feb81` in `## Base observations at c121fa59` below: the pairing mode and `vmerrorpair`/`VePairRecorder` vocabulary are absent under any name, the base invocation falls through to the bridge-axiom controls without a `vmerrorpair` line, and no equivalent close-tail pairing exposure exists (`tracePair shape --shape trycatch` covers only one simple try/catch; VE6 is compiled-only). No cut is staged; the approved contract is pinned green on the final bytes.

**Mock/fake shape.** In-process scripted arms inside `controls`, a local `Pipe.pair` under `withCarrierLoop` for the compiled close-tail, a temp record artifact under the fixture scratch directory, and `tracePair record`/`pair` invocations; no socket, clock, network, model or external system.

**Focused command.** `nix develop -c bash tests/vm-errors-contract.sh VE10`

### VE11 — every generated state threads the distinct internal abort destination

**Actor.** A client driver module written into the fixture's own scratch directory (`$tmp/VmErrorsProbeVE11.lean` plus the surface and visibility companion modules), elaborated through `nix develop -c lake env lean`; it declares its own `SessionError` raise type with `IntoRaise`/`OutOfRaise` instances and `async def` machines at the public/generated boundary. The shell fixture `tests/vm-errors-contract.sh` is the observer.

**Boundary.** One invocation `nix develop -c bash tests/vm-errors-contract.sh VE11` from the repository root: build the LeanIn library (`lake build LeanIn`, setup-only under the build watchdog; timeout or failure exits `2`), write the temporary Lean module(s) under the fixture's own `mktemp` scratch directory outside the tracked tree, elaborate them with `lake env lean` (no loader, no network, no clock, no model), capture the generated-declaration `#print` dump and the surface-elaboration result, and assert the parsed structure. No tracked probe files are added and no non-owned file is edited.

**Given.** The temporary dump module declares `SessionError` (constructors `failed` and `other`) with its `IntoRaise`/`OutOfRaise` instances and:
- `ve11Callee (c : Unit) : Unit raises SessionError` — a direct typed `throw SessionError.failed`;
- `ve11Caller (c : Unit) : Unit raises SessionError` — `try await (ve11Callee.run c); return () catch e => let _observed := e; return ()`;
- `ve11ThrowInTry (u : Unit) : Unit raises SessionError` — `try throw SessionError.failed catch e => let _observed := e; return ()`;
- `ve11CloseTail (c : LeanIn.Runtime.Conn) : Unit raises SessionError` — `try let accepted : Bool := await (LeanIn.Runtime.Io.closeRaw c); if accepted then throw SessionError.failed else throw SessionError.other catch e => let _observed := e; return ()`;
- a `private async def ve11Private (c : Unit) : Unit raises SessionError` for the visibility half.

The dump module only `#print`s declarations existing at base (`St`, `step` and its `_unsafe_rec` companion where `step` is partial, `run`, and `LeanIn.Async.CompletionOf`) so it elaborates at pre-item base `c121fa59` and prints the base structure. A companion surface module (run after the dump assertion holds) names and ascribes `LeanIn.Async.AbortDestination`, `AbortDestination.unscoped`, `ve11Caller.run` and `ve11Caller.runWithAbort`; a visibility module imports the dump module to check public `runWithAbort` access and the expected unknown-identifier refusal for `ve11Private.runWithAbort`.

**When.** The fixture first runs its detector self-controls, then elaborates the dump module and parses the generated declarations, then elaborates the surface and visibility modules.

**Then.** The fixture asserts these parsed/generated structure relations (not mere token presence):
1. `LeanIn.Async.AbortDestination` is the abbrev `IO.Error → IO Unit`, and `AbortDestination.unscoped : AbortDestination` elaborates.
2. `#print LeanIn.Async.CompletionOf` has exactly two fields in order: `done : α → IO Unit`, `fail : ε → IO Unit`; no abort field.
3. Every generated state constructor of every fixture machine carries exactly one `__asyncDone : LeanIn.Async.CompletionOf SessionError Unit` and one `__asyncAbort : LeanIn.Async.AbortDestination` field with those names and types; every generated `step` takes the hidden `(__asyncLocal : LeanIn.Task.Local)` after the connection, and state patterns/jumps bind and pass both the completion and abort fields in the constructor's field order while threading the hidden local.
4. Public `ve11Caller.run` (and the other fixture machines' `run`) keeps the completion parameter `(__asyncDone : LeanIn.Async.CompletionOf SessionError Unit) : IO Unit` with no `AbortDestination` parameter, calls `step` with an empty `{ }` local after the connection, and its state-0 construction passes `__asyncDone` and `LeanIn.Async.AbortDestination.unscoped` in state 0's field order (the final two arguments for these machines' state 0).
5. Generated `ve11Caller.runWithAbort` (and each fixture machine's) exists with `[LeanIn.Runtime.IntoRaise SessionError] [LeanIn.Runtime.OutOfRaise SessionError]`, type `(c : Unit) (__asyncLocal : LeanIn.Task.Local) (__asyncDone : CompletionOf SessionError Unit) (__asyncAbort : LeanIn.Async.AbortDestination) : IO Unit`, and the authored declaration's visibility: public for the `public section` machines (accessible from the importing temp module), and hidden for `ve11Private` (its reference refused with an unknown-identifier diagnostic). Its body starts `step` with the supplied hidden local and passes `__asyncDone` then `__asyncAbort` to state 0 in state 0's field order.
6. `ve11Caller.step` state 0's direct machine-call branch invokes `VmErrorsProbeVE11.ve11Callee.runWithAbort` — not `ve11Callee.run` — passing the connection, the caller's `__asyncLocal` hidden local, the caller's typed completion record `({ done := …, fail := … } : LeanIn.Async.CompletionOf SessionError _)` whose fail slot routes to the catch entry state carrying the typed error and the caller's local, and the caller state's `__asyncAbort` as the final argument bound to the callee's `AbortDestination` parameter; the abort argument is the state pattern's `__asyncAbort`, not `AbortDestination.unscoped`.
7. `ve11ThrowInTry.step` state 0's typed throw jumps to the catch entry state carrying `SessionError.failed`; it does not emit `__asyncDone.fail` directly.
8. `ve11CloseTail.step`'s two close-tail branches still deliver `__asyncDone.fail SessionError.failed` and `__asyncDone.fail SessionError.other` directly (no catch jump, no `__asyncAbort` delivery), with the catch entry state present in the step match but unreached from both close-tail branches.
9. The transport-free VE11 fixture machines' emitted lowering carries no native abort source or observer: in their generated `step`/`run`/`runWithAbort` declarations `__asyncAbort` is only a threaded field/parameter and a value passed to a callee's `runWithAbort`, never applied/invoked as a function and never used in a fail path. VE11 asserts the emitted structure of its own fixture machines only; VE3 covers the model abort channel, and `tests/native-abort-contract.md` (NA1) covers the native abort source and observer.

The dump detector's own controls accept a canonical well-formed synthetic dump and reject near misses: missing/wrong `__asyncAbort` field, wrong field type/order, `CompletionOf` with a third field or swapped fields, `ve11Callee.run` instead of `runWithAbort`, `runWithAbort` called without the hidden local or the caller's `__asyncAbort` or with `AbortDestination.unscoped`, a `step` declaration without the hidden local, `run` without the unscoped seed, `__asyncAbort` applied in a step, and close-tail jumping to catch or failing without the typed error. A detector control failure is a setup error (exit `2`), never the scenario's Then (exit `1`).

**Why.** A transport abort's reason is an `IO.Error` at every machine raise type, distinct from the typed `completion.fail` channel; the generated lowering must thread that destination through every state, inherit it across a direct machine call, keep typed raises on the catch-state route, keep close-tail throws terminal, and leave the public runner's completion signature unchanged.

**Reachability: `red`.** Base observation at pre-item base `c121fa5926b935b466d2160f9a281941951feb81`: the elaboration boundary exists at base (async-def lowering, typed raises, try/catch, close-tail and machine-call await all exist after M1); the base dump module elaborates and prints generated `St`/`step`/`run` with `__asyncDone : CompletionOf SessionError Unit` and a call to `ve11Callee.run`, but with no `__asyncAbort` field, no `AbortDestination`/`runWithAbort` declaration and no unscoped seed. Expected failure: VE11's own structural assertion (exit `1`, message `VE11 Then:` naming the missing `__asyncAbort : LeanIn.Async.AbortDestination` state field, the direct call to `ve11Callee.run` instead of `ve11Callee.runWithAbort`, and the absent unscoped seed; the surface module would also refuse `Unknown identifier LeanIn.Async.AbortDestination` / `runWithAbort`). Not `new surface`, because the boundary exists at base under the same generated declaration names; no staged cut.

**Mock/fake shape.** No external system, network, live clock or model; pure elaboration dump from the temporary Lean module under the fixture's own scratch directory; `lake build LeanIn` is setup-only under the watchdog (timeout/failure exits `2`); the scratch directory is removed on exit; no non-owned file is edited.

**Focused command.** `nix develop -c bash tests/vm-errors-contract.sh VE11`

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

#### VE5 while-in-try pin — red at 00d19d2

The while-in-try pin was added after the S4 slice (`00d19d2`). At `00d19d2` the `doTry` compiler exists, but the `.while_` compile case filters its loop-head scope by `threaded || used` only, without `liveNames`' `routed` check, and the post-loop-rest scope has the same filter shape; a variable used **only** in the catch handler is therefore missing from the loop-head or rest state when the handler's fail route jumps there. In a fresh throwaway extraction of `00d19d2` (`git archive 00d19d2 | tar -x -C <tmp>`) with the updated probe copied in, the handler-only-live while-in-try machines fail elaboration at the generator's `Unknown identifier` refusal, while the four contrast shapes (whose variable is also live post-try) and the other VE5 machines still elaborate. Command, from the throwaway extraction:

`nix develop -c bash tests/vm-errors-contract.sh VE5`

Exit status: `1`. The updated probe does not elaborate, so no `vmerrors|case=VE5|` record line exists and VE5's Then fails at the elaboration/record assertion; the diagnostic is recorded below from `nix develop -c lake env lean tests/vm-errors-probe.lean` in the same extraction.

Command, from the same throwaway extraction of `00d19d2`:

`nix develop -c lake env lean tests/vm-errors-probe.lean`

Exit status: `1`. The error diagnostics (on stdout; stderr carried only a nix eval-cache link warning) are:

```
tests/vm-errors-probe.lean:394:0: error(lean.unknownIdentifier): Unknown identifier `pre`
tests/vm-errors-probe.lean:408:0: error(lean.unknownIdentifier): Unknown identifier `pre`
tests/vm-errors-probe.lean:422:0: error(lean.unknownIdentifier): Unknown identifier `pre`
```

The three errors are the generator's `Unknown identifier` refusal at the declaration lines of the handler-only-live throwing-loop, awaiting-loop and post-loop-rest machines (`ve5WhileThrow`, `ve5WhileAwait`, `ve5WhileRest`); the four contrast shapes (whose handler variable is also live post-try) and the other VE5 machines elaborate with only unused-variable warnings. The contract fixture's `elaborate_probe` therefore exits `1` with `VE5 Then: the probe did not elaborate against the public VMOf surface`, and no `vmerrors|case=VE5|` record line is printed.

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

### VE7 — pre-fix refusal of the typed-error driver fixture

At `2383ea7` the parameterization does not exist: `VMOf` is absent under any name (VE3's base observation) and `VM.throwE` accepts only `IO.Error` (VE1's recorded refusal `The argument ConverseError.teardownWithOpenStretch has type ConverseError but is expected to have type IO.Error`).

The value-Except twin written against the old `VM α` surface is `probe-old-d.lean` (value-Except driver only, module + public section header):

```lean
module

public import LeanIn

open LeanIn

public section

namespace VmErrorsProbeOldD

/-- The client raise vocabulary: a settlement refusal and the mapped op failure. -/
inductive SessionError where
  | settlementRefused
  | opFailureMapped

/-- The teardown refusal vocabulary. -/
inductive ConverseError where
  | teardownWithOpenStretch

/-- One scripted step outcome. -/
inductive Ve7ScriptedOutcome where
  | ok (value : String)
  | sessionRefusal (err : SessionError)
  | transportAbort
  | teardownRefusal (err : ConverseError)

structure Ve7ScriptedStep where
  name : String
  outcome : Ve7ScriptedOutcome

/-- The same scripted session as the final probe's value-Except form. -/
def ve7SessionScript : List Ve7ScriptedStep :=
  [ { name := "submit", outcome := .ok "submitted" }
  , { name := "settle", outcome := .sessionRefusal SessionError.settlementRefused }
  , { name := "parse", outcome := .ok "parsed" }
  , { name := "drain", outcome := .transportAbort }
  , { name := "teardown", outcome := .teardownRefusal ConverseError.teardownWithOpenStretch } ]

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

def Ve7Counters.armVM (c : Ve7Counters) (name : String) : LeanIn.Runtime.VM Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.arms.modify (· + 1)
    c.boundaries.modify (fun l => l ++ [name])
    kok ()

def Ve7Counters.armIO (c : Ve7Counters) (name : String) : IO Unit := do
  c.arms.modify (· + 1)
  c.boundaries.modify (fun l => l ++ [name])

def Ve7Counters.refusalCaughtVM (c : Ve7Counters) : LeanIn.Runtime.VM Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.refusals.modify (· + 1)
    kok ()

def Ve7Counters.recoveryHandledVM (c : Ve7Counters) : LeanIn.Runtime.VM Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.recoveries.modify (· + 1)
    kok ()

def Ve7Counters.setAbortTagVM (c : Ve7Counters) (tag : String) : LeanIn.Runtime.VM Unit :=
  LeanIn.Runtime.VM.ioE fun (kok : Unit → IO Unit) (_ : IO.Error → IO Unit) => do
    c.abortTag.set tag
    kok ()

def ve7Deliver (v : α) : LeanIn.Runtime.VM α :=
  LeanIn.Runtime.VM.ioE fun (kok : α → IO Unit) (_ : IO.Error → IO Unit) => kok v

/-- The old `VM` raise channel is `IO.Error`; the value-form driver translates a failed attempt into
its own typed vocabulary on the value channel, as the raise channel does at the new surface. -/
def ve7MapIOError (_ : IO.Error) : SessionError := SessionError.opFailureMapped

def ve7DrainMachine (sentinel : IO.Error) :
    LeanIn.Runtime.VM (LeanIn.Runtime.Outcome Unit) :=
  LeanIn.Runtime.VM.requestScope
    (LeanIn.Runtime.VM.abortOnFailure
      (fun (_ : Unit → IO Unit) (fail : IO.Error → IO Unit) => fail sentinel))

def ve7DrainOutcomeTag (sentinel : IO.Error) (outcome : LeanIn.Runtime.Outcome Unit) : String :=
  match outcome with
  | .ok _ => "ok"
  | .error _ => "error"
  | .aborted reason =>
      if toString reason == toString sentinel then "aborted:IO.Error" else "aborted:other"

def ve7ValueDecodeStep (counts : Ve7Counters) (stepName : String)
    (effect : LeanIn.Runtime.VM (Except SessionError String)) :
    LeanIn.Runtime.VM (Except SessionError (List String)) := do
  let raw ← effect
  let decoded ←
    match raw with
    | .ok value =>
        do
          counts.armVM (s!"{stepName}-effect-decode")
          LeanIn.Runtime.VM.pure (Except.ok value : Except SessionError String)
    | .error err =>
        do
          counts.armVM (s!"{stepName}-effect-decode")
          LeanIn.Runtime.VM.pure (Except.error err)
  match decoded with
  | .ok value =>
      do
        counts.armVM (s!"{stepName}-step-dispatch")
        LeanIn.Runtime.VM.pure (Except.ok [s!"{stepName}:{value}"])
  | .error err =>
      do
        counts.armVM (s!"{stepName}-step-dispatch")
        match err with
        | SessionError.settlementRefused =>
            do
              counts.refusalCaughtVM
              counts.recoveryHandledVM
              LeanIn.Runtime.VM.pure
                (Except.ok [s!"{stepName}:refused:SessionError.settlementRefused:recovered"])
        | SessionError.opFailureMapped =>
            LeanIn.Runtime.VM.pure (Except.error SessionError.opFailureMapped)

def ve7ValueStep (counts : Ve7Counters) (sentinel : IO.Error) (step : Ve7ScriptedStep) :
    LeanIn.Runtime.VM (Except SessionError (List String)) :=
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
          (ve7DrainMachine sentinel)
        let decoded ←
          match attempted with
          | .ok outcome =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VM.pure (Except.ok outcome)
          | .error err =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VM.pure (Except.error (ve7MapIOError err))
        match decoded with
        | .ok outcome =>
            do
              counts.armVM (s!"{step.name}-step-dispatch")
              let tag := ve7DrainOutcomeTag sentinel outcome
              counts.setAbortTagVM tag
              LeanIn.Runtime.VM.pure (Except.ok [s!"{step.name}:{tag}"])
        | .error err =>
            LeanIn.Runtime.VM.pure (Except.error err)
  | .teardownRefusal err =>
      let effect : LeanIn.Runtime.VM (Except ConverseError String) :=
        ve7Deliver (Except.error err : Except ConverseError String)
      do
        let raw ← effect
        let decoded ←
          match raw with
          | .ok value =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VM.pure (Except.ok value : Except ConverseError String)
          | .error e =>
              do
                counts.armVM (s!"{step.name}-effect-decode")
                LeanIn.Runtime.VM.pure (Except.error e)
        match decoded with
        | .ok value =>
            do
              counts.armVM (s!"{step.name}-step-dispatch")
              LeanIn.Runtime.VM.pure (Except.ok [s!"{step.name}:{value}"])
        | .error e =>
            do
              counts.armVM (s!"{step.name}-step-dispatch")
              match e with
              | ConverseError.teardownWithOpenStretch =>
                  do
                    counts.refusalCaughtVM
                    LeanIn.Runtime.VM.pure
                      (Except.ok [s!"{step.name}:refused:ConverseError.teardownWithOpenStretch"])

partial def ve7ValueReplay (counts : Ve7Counters) (sentinel : IO.Error)
    (script : List Ve7ScriptedStep) :
    LeanIn.Runtime.VM (Except SessionError (List String)) :=
  match script with
  | [] => LeanIn.Runtime.VM.pure (Except.ok [])
  | step :: rest => do
      let tokens ← ve7ValueStep counts sentinel step
      let restResult ← ve7ValueReplay counts sentinel rest
      match tokens, restResult with
      | .ok first, .ok more => LeanIn.Runtime.VM.pure (Except.ok (first ++ more))
      | .ok _, .error err => LeanIn.Runtime.VM.pure (Except.error err)
      | .error err, _ => LeanIn.Runtime.VM.pure (Except.error err)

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
          throw (IO.userError "vmerrors-old-d: VE7 value session returned an unhandled Except")
    | none =>
        throw (IO.userError "vmerrors-old-d: VE7 value session cell resolved no value")
  pure {
    trace := trace
    arms := ← counts.arms.get
    boundaries := ← counts.boundaries.get
    refusals := ← counts.refusals.get
    recoveries := ← counts.recoveries.get
    abortTag := ← counts.abortTag.get }

end VmErrorsProbeOldD

open VmErrorsProbeOldD

/-- Baseline value-Except twin against the old `VM α` surface. -/
public def main : IO UInt32 := do
  let sentinel := IO.Error.userError "vmerrors: VE7 transport abort sentinel"
  let result ← ve7RunValueForm ve7SessionScript sentinel
  for name in result.boundaries do
    IO.println s!"vmerrors-detail|case=VE7-old-d|form=value|boundary={name}"
  IO.println s!"VE7-old-d value-trace={ve7JoinTrace result.trace}"
  let ok := result.refusals == 2 && result.recoveries == 1 && result.abortTag == "aborted:IO.Error"
  IO.println s!"vmerrors|case=VE7-old-d|value={result.arms}|refusals-caught={result.refusals}|recovery={result.recoveries}|abort={result.abortTag}|ok={if ok then "yes" else "no"}"
  (← IO.getStdout).flush
  return 0
```

Elaboration command, from a fresh throwaway extraction of `2383ea7`: `nix develop -c lake env lean probe-old-d.lean`

Exit status: `0`.

Execution in the same throwaway extraction through the repository's static-archive interpreter loader idiom (`nix develop -c lake build LeanIn:static netuv pinned_cell` and `cc -shared -fPIC -o <tmp>/lp-loader.so -Wl,--whole-archive .lake/build/lib/libleanin_LeanIn.a -Wl,--no-whole-archive .lake/build/lib/libnetuv.a .lake/build/lib/libpinned_cell.a -luv`): `nix develop -c lake env lean --load-dynlib=<tmp>/lp-loader.so --run probe-old-d.lean`

Exit status: `0`. The output (after Lean's version banner) is:

```
vmerrors-detail|case=VE7-old-d|form=value|boundary=submit-effect-decode
vmerrors-detail|case=VE7-old-d|form=value|boundary=submit-step-dispatch
vmerrors-detail|case=VE7-old-d|form=value|boundary=settle-effect-decode
vmerrors-detail|case=VE7-old-d|form=value|boundary=settle-step-dispatch
vmerrors-detail|case=VE7-old-d|form=value|boundary=parse-effect-decode
vmerrors-detail|case=VE7-old-d|form=value|boundary=parse-step-dispatch
vmerrors-detail|case=VE7-old-d|form=value|boundary=drain-effect-decode
vmerrors-detail|case=VE7-old-d|form=value|boundary=drain-step-dispatch
vmerrors-detail|case=VE7-old-d|form=value|boundary=teardown-effect-decode
vmerrors-detail|case=VE7-old-d|form=value|boundary=teardown-step-dispatch
vmerrors-detail|case=VE7-old-d|form=value|boundary=top-cell-decode
VE7-old-d value-trace=submit:submitted|settle:refused:SessionError.settlementRefused:recovered|parse:parsed|drain:aborted:IO.Error|teardown:refused:ConverseError.teardownWithOpenStretch
vmerrors|case=VE7-old-d|value=11|refusals-caught=2|recovery=1|abort=aborted:IO.Error|ok=yes
```

The value-Except baseline at `2383ea7` is `value=11` executed `.ok`/`.error` match arms, with the same trace, two refusals caught, one recovery and `aborted:IO.Error` that the final probe's value form reports.

The full final probe (`tests/vm-errors-probe.lean`, copied into the throwaway as `probe-full.lean`) does not elaborate at `2383ea7`. Command: `nix develop -c lake env lean probe-full.lean`

Exit status: `1`. Lean's diagnostics begin with the absent parameterization surface (`LeanIn.Runtime.IntoRaise`, `LeanIn.Runtime.OutOfRaise`, `LeanIn.Runtime.OutcomeOf`, `LeanIn.Runtime.VMOf` are unknown identifiers); the VE7 region's first diagnostics are:

```
probe-full.lean:555:34: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.IntoRaise`
probe-full.lean:568:44: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.IntoRaise`
probe-full.lean:575:46: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.IntoRaise`
probe-full.lean:582:42: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.IntoRaise`
probe-full.lean:589:29: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.IntoRaise`
probe-full.lean:595:32: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.IntoRaise`
probe-full.lean:605:15: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.OutcomeOf`
probe-full.lean:616:14: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.VMOf`
probe-full.lean:617:4: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.VMOf`
```

The same elaboration also reports the VE4/VE5 cases' base refusals (`async: unsupported do-item: (Term.doTry ...)` for the VE5 machines) and a cascading `Application type mismatch` at the raise form's result cell (`Except IO.Error ?m.12` against `Except SessionError (List String)`). No `vmerrors|case=VE7|` record line, boundary detail line or trace line is printed, so VE7's Then fails at the record-line assertion on unfixed production (neither count nor trace equality exists before the boundary).

## Base observations at c121fa59

### VE11 — the base dump elaborates and fails the structural assertion

Fresh throwaway extraction of the pre-item base `c121fa5926b935b466d2160f9a281941951feb81` outside the repository (leaving the item worktree untouched):

```sh
base=$(mktemp -d /tmp/ve11-base.XXXXXX)
git -C /home/maren/.omp/wt/dag-0.20.0-9440fe8-run/worktrees/M2 archive c121fa5926b935b466d2160f9a281941951feb81 | tar -x -C "$base"
cp /home/maren/.omp/wt/dag-0.20.0-9440fe8-run/worktrees/M2/tests/vm-errors-contract.sh "$base/tests/vm-errors-contract.sh"
cd "$base"
nix develop -c bash tests/vm-errors-contract.sh VE11
```

Exit status: `1`. The temporary dump module elaborated at base (it printed every `St`/`step`/`run` and `LeanIn.Async.CompletionOf` declaration; there is no `setup error:` and no elaboration failure), the detector's self-controls held, and VE11's own structural assertion fired at `VE11 Then:`. The complete output was:

```text
"/nix/store/.links/17p45ksdx8h39gg1911gifc45p04y8d9l0zjfnnykyjf52as4n1j" has maximum number of links
leanin: Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)
VE11 control: the detector accepted a well-formed generated dump and rejected 15 near misses: missing, mistyped or reordered abort-destination field, out-of-order state pattern bind, a third or swapped CompletionOf field, ve11Callee.run instead of runWithAbort, a runWithAbort call omitting the hidden local or substituting the caller abort, a step declaration omitting the hidden local, a public run without the unscoped seed, an applied __asyncAbort in a step, and close-tail branches jumping to catch or failing without the typed error
VE11 Then: the generated declarations do not carry the distinct abort-destination relations
  missing __asyncAbort : LeanIn.Async.AbortDestination state field
  direct call to ve11Callee.run instead of ve11Callee.runWithAbort
  absent AbortDestination.unscoped seed in public run
  generated declaration dump:
  structure LeanIn.Async.CompletionOf (ε α : Type) : Type
number of parameters: 2
fields:
  LeanIn.Async.CompletionOf.done : α → IO Unit
  LeanIn.Async.CompletionOf.fail : ε → IO Unit
constructor:
  LeanIn.Async.CompletionOf.mk {ε α : Type} (done : α → IO Unit) (fail : ε → IO Unit) : LeanIn.Async.CompletionOf ε α
inductive VmErrorsProbeVE11.ve11Callee.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11Callee.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit →
  VmErrorsProbeVE11.ve11Callee.St
def VmErrorsProbeVE11.ve11Callee.step : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → VmErrorsProbeVE11.ve11Callee.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c st =>
  match st with
  | VmErrorsProbeVE11.ve11Callee.St.s0 __asyncDone => do
    __asyncDone.fail VmErrorsProbeVE11.SessionError.failed
    pure ()
def VmErrorsProbeVE11.ve11Callee.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11Callee.step c (VmErrorsProbeVE11.ve11Callee.St.s0 __asyncDone)
inductive VmErrorsProbeVE11.ve11Caller.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11Caller.St.s1 : VmErrorsProbeVE11.SessionError →
  LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → VmErrorsProbeVE11.ve11Caller.St
VmErrorsProbeVE11.ve11Caller.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit →
  VmErrorsProbeVE11.ve11Caller.St
opaque VmErrorsProbeVE11.ve11Caller.step : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → VmErrorsProbeVE11.ve11Caller.St → IO Unit
partial def VmErrorsProbeVE11.ve11Caller.step._unsafe_rec : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → VmErrorsProbeVE11.ve11Caller.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c st =>
  match st with
  | VmErrorsProbeVE11.ve11Caller.St.s1 __asyncErr1 __asyncDone =>
    let _observed := __asyncErr1;
    do
    __asyncDone.done ()
    pure ()
  | VmErrorsProbeVE11.ve11Caller.St.s0 __asyncDone =>
    VmErrorsProbeVE11.ve11Callee.run c
      {
        done := fun v => do
          __asyncDone.done ()
          pure (),
        fail := fun __asyncFail1 =>
          VmErrorsProbeVE11.ve11Caller.step._unsafe_rec c
            (VmErrorsProbeVE11.ve11Caller.St.s1 __asyncFail1 __asyncDone) }
def VmErrorsProbeVE11.ve11Caller.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11Caller.step c (VmErrorsProbeVE11.ve11Caller.St.s0 __asyncDone)
inductive VmErrorsProbeVE11.ve11ThrowInTry.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11ThrowInTry.St.s1 : VmErrorsProbeVE11.SessionError →
  LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → VmErrorsProbeVE11.ve11ThrowInTry.St
VmErrorsProbeVE11.ve11ThrowInTry.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit →
  VmErrorsProbeVE11.ve11ThrowInTry.St
opaque VmErrorsProbeVE11.ve11ThrowInTry.step : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → VmErrorsProbeVE11.ve11ThrowInTry.St → IO Unit
partial def VmErrorsProbeVE11.ve11ThrowInTry.step._unsafe_rec : [LeanIn.Runtime.IntoRaise
      VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → VmErrorsProbeVE11.ve11ThrowInTry.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    u st =>
  match st with
  | VmErrorsProbeVE11.ve11ThrowInTry.St.s1 __asyncErr1 __asyncDone =>
    let _observed := __asyncErr1;
    do
    __asyncDone.done ()
    pure ()
  | VmErrorsProbeVE11.ve11ThrowInTry.St.s0 __asyncDone =>
    VmErrorsProbeVE11.ve11ThrowInTry.step._unsafe_rec u
      (VmErrorsProbeVE11.ve11ThrowInTry.St.s1 VmErrorsProbeVE11.SessionError.failed __asyncDone)
def VmErrorsProbeVE11.ve11ThrowInTry.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    u __asyncDone =>
  VmErrorsProbeVE11.ve11ThrowInTry.step u (VmErrorsProbeVE11.ve11ThrowInTry.St.s0 __asyncDone)
inductive VmErrorsProbeVE11.ve11CloseTail.St : Type
number of parameters: 0
constructors:
VmErrorsProbeVE11.ve11CloseTail.St.s1 : VmErrorsProbeVE11.SessionError →
  LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → VmErrorsProbeVE11.ve11CloseTail.St
VmErrorsProbeVE11.ve11CloseTail.St.s0 : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit →
  VmErrorsProbeVE11.ve11CloseTail.St
def VmErrorsProbeVE11.ve11CloseTail.step : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    LeanIn.Runtime.Conn → VmErrorsProbeVE11.ve11CloseTail.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c st =>
  match st with
  | VmErrorsProbeVE11.ve11CloseTail.St.s1 __asyncErr1 __asyncDone =>
    have _observed := __asyncErr1;
    do
    __asyncDone.done ()
    pure ()
  | VmErrorsProbeVE11.ve11CloseTail.St.s0 __asyncDone => do
    let accepted ← LeanIn.Runtime.Io.closeRaw c
    if accepted = true then do
        __asyncDone.fail VmErrorsProbeVE11.SessionError.failed
        pure ()
      else do
        __asyncDone.fail VmErrorsProbeVE11.SessionError.other
        pure ()
def VmErrorsProbeVE11.ve11CloseTail.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    LeanIn.Runtime.Conn → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11CloseTail.step c (VmErrorsProbeVE11.ve11CloseTail.St.s0 __asyncDone)
private inductive VmErrorsProbeVE11.ve11Private.St : Type
number of parameters: 0
constructors:
_private.VmErrorsProbeVE11.0.VmErrorsProbeVE11.ve11Private.St.s0 : LeanIn.Async.CompletionOf
    VmErrorsProbeVE11.SessionError Unit →
  VmErrorsProbeVE11.ve11Private.St
private def VmErrorsProbeVE11.ve11Private.step : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] → Unit → VmErrorsProbeVE11.ve11Private.St → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c st =>
  match st with
  | VmErrorsProbeVE11.ve11Private.St.s0 __asyncDone => do
    __asyncDone.fail VmErrorsProbeVE11.SessionError.failed
    pure ()
private def VmErrorsProbeVE11.ve11Private.run : [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] →
  [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError] →
    Unit → LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit → IO Unit :=
fun [LeanIn.Runtime.IntoRaise VmErrorsProbeVE11.SessionError] [LeanIn.Runtime.OutOfRaise VmErrorsProbeVE11.SessionError]
    c __asyncDone =>
  VmErrorsProbeVE11.ve11Private.step c (VmErrorsProbeVE11.ve11Private.St.s0 __asyncDone)
```

The base constructors carry only `__asyncDone : LeanIn.Async.CompletionOf VmErrorsProbeVE11.SessionError Unit` (and the catch state's `VmErrorsProbeVE11.SessionError`), the caller step invokes `VmErrorsProbeVE11.ve11Callee.run c` with no abort argument, and every public `run` constructs state 0 with only `__asyncDone` and no `AbortDestination.unscoped` seed. The surface module was not reached because the dump assertion fails first; at base it would also refuse `LeanIn.Async.AbortDestination`, `AbortDestination.unscoped`, and `runWithAbort` as unknown identifiers. Reachability observed: `red`; classification: assertion red at VE11's own Then; no staged cut.

### VE8–VE10 — the raise-pair public mode is absent at base

Fresh throwaway extraction of the pre-item base `c121fa5926b935b466d2160f9a281941951feb81` outside the repository (leaving the item worktree untouched):

```sh
tmpbase=$(mktemp -d /tmp/ve8-base.XXXXXX)
git -C /home/maren/.omp/wt/dag-0.20.0-9440fe8-run/worktrees/M2 archive c121fa5926b935b466d2160f9a281941951feb81 | tar -x -C "$tmpbase"
cd "$tmpbase"
```

The archive and extraction both exited `0`.

#### Absence evidence

Search for the intended mode and vocabulary under any name at base:

```sh
grep -rnE -- '--vm-errors-raise-pair|vmerrorpair|VePairRecorder' LeanIn tests; echo "status=$?"
```

Exit status `1` from `grep`, no output; the count is `0`:

```sh
grep -rnE -- '--vm-errors-raise-pair|vmerrorpair|VePairRecorder' LeanIn tests | wc -l; echo "status=${PIPESTATUS[0]}"
```

```text
0
status=1
```

There is no `--vm-errors-raise-pair` dispatch, no `vmerrorpair` record vocabulary and no `VePairRecorder` at base under any name.

#### Detector-validity control on the same search detector

The same `grep -rnE` detector over the same extraction finds existing controls modes and the `tracePair` shape list:

```sh
grep -rnE -- '--pinned-lane-bench|--self-stdio|--loop-boundary' LeanIn/Exe/Controls.lean; echo "status=$?"
```

```text
LeanIn/Exe/Controls.lean:14:/-- Entry point for the `controls` executable: `--pinned-lane-bench` runs the pinned lane's measurement
LeanIn/Exe/Controls.lean:15:driver (`nix develop -c lake exe controls --pinned-lane-bench`), `--self-stdio <id>` runs the self-stdio
LeanIn/Exe/Controls.lean:19:  | "--pinned-lane-bench" :: rest => LeanIn.Exe.PinnedLaneBench.run rest
LeanIn/Exe/Controls.lean:20:  | "--self-stdio" :: rest => LeanIn.Exe.SelfStdioDriver.run rest
LeanIn/Exe/Controls.lean:21:  | "--loop-boundary" :: rest => LeanIn.Exe.LoopBoundaryDriver.run rest
status=0
```

```sh
grep -nE 'shapeNames|trycatch' LeanIn/Test/TracePairing.lean; echo "status=$?"
```

```text
670:def shapeNames : List String :=
671:  ["linear", "result", "trycatch", "machinecall", "spawnawait", "finalizer", "timer"]
674:def isKnownShape (name : String) : Bool := shapeNames.contains name
736:    throw (IO.userError "trycatch-boom")
800:    throw (IO.userError "trycatch-boom")
1002:  | "trycatch" =>
status=0
```

The base tools built with `timeout 1800 nix develop -c lake build controls tracePair`, exit status `0` (`Build completed successfully (135 jobs).`).

#### Invocation detector at base and its validity control

Invoking the new mode against the base `controls` binary:

```sh
timeout 180 .lake/build/bin/controls --vm-errors-raise-pair handler-selection --side compiled >base-mode.out 2>base-mode.err; echo "rc=$?"
head -n 8 base-mode.out; echo '...'; tail -n 8 base-mode.out
echo '---stderr---'; cat base-mode.err
echo "stdout_bytes=$(wc -c <base-mode.out) stderr_bytes=$(wc -c <base-mode.err)"; grep -c 'vmerrorpair' base-mode.out || true
```

Output:

```text
rc=0
controls for the bridge axioms
  A3 (release without ownership) is not tested — see the header.

  A7  10000 reads, 0 regressions, 10000 advances : monotone = true
  A6  caller tid=812565  task tid=812566  distinct = true (a new OS thread)
  A6  value written before the spawn, read in the task : 42 (happens-before = true)
  A6  IO.wait returned the task's result : joinable = true
  PW  witness before resolve : waiting  (not finished = true)
...
  A4  after the predicate becomes true      : finished
vmabort|abort-bypasses-attempt=yes|abort-bypasses-tryE=yes|transport-aborts=yes|later-throw-ordinary=yes|unscoped-abort-loud=yes|scoped-runners-complete=yes
timeoutOverlap|childStarted=true|timerAdvancedFromChild=true|childReturned=true|harnessAt=10000000|outcome=none|failureDetectedWhenPresent=true
  A1  4 threads x 500000 increments = 2000000 expected
  A1  unguarded → 2000000  (no loss observed this run — a race need not manifest)
  A1  guarded   → 2000000  exact = true  (affirmative control)

  done
---stderr---
stdout_bytes=1851 stderr_bytes=0
0
```

The base `controls` binary ignores `--vm-errors-raise-pair` and falls through to the bridge-axiom suite (`LeanIn/Exe/Controls.lean:18-22` has only the three named modes and `_ => LeanIn.Test.main args`): no `vmerrorpair` line is printed and no exit-2 refusal is produced for the new mode.

Validity control on the same invocation route at base:

```sh
timeout 60 .lake/build/bin/tracePair shape --shape trycatch --side compiled; echo "rc=$?"
timeout 60 .lake/build/bin/tracePair shape --shape trycatch --side cps; echo "rc=$?"
timeout 60 .lake/build/bin/controls --executor-single; echo "rc=$?"
```

```text
rc=0
shape-step|name=trycatch|step=body|value=attempt
shape-step|name=trycatch|step=catch|value=trycatch-boom
shape-summary|name=trycatch|arms=2
rc=0
shape-step|name=trycatch|step=body|value=attempt
shape-step|name=trycatch|step=catch|value=trycatch-boom
shape-summary|name=trycatch|arms=2
rc=0
controls for the bridge axioms
exec|single|caller=812594|body=812594|sibling=812594|waker=812595|result=7|order=await-registered,sibling-done,gate-released,await-completed
```

Both existing invocations exit `0` and emit their declared record lines, so the invocation detector observes existing operations while the new mode is silently unrecognized.

#### Equivalent-exposure check

`tracePair shape --shape trycatch` covers only one simple single-level typed `IO.Error` throw/catch (`shapeTryCatch` / `shapeTryCatchRef` in `LeanIn/Test/TracePairing.lean`), and both of its sides produce the same two-step trace with `arms=2` shown above. The base shape list is exactly `["linear", "result", "trycatch", "machinecall", "spawnawait", "finalizer", "timer"]` (`LeanIn/Test/TracePairing.lean:671`); `grep -niE 'nested|rethrow|close.?tail|ve5|ve6' LeanIn/Test/TracePairing.lean` at base exits `1` with no matches, so no shape covers nested handler selection, rethrow or close-tail.

VE5 and VE6 are compiled-only probes at base, not paired reference traces or arm-count comparisons: `grep -nE 'reference|EAsync|--side|tracePair|vm-errors-raise-pair' tests/vm-errors-probe.lean` matches only `Task.EAsync` type spellings in the VE4 entry-shape checks (no `reference`, `--side`, `tracePair` or `vm-errors-raise-pair`), and the VE5/VE6 machines (`ve5Caught`, `ve5Nested`, `ve5Reraise`, `ve5WhileCatch` and `ve6CloseTail`) are `async def ... raises SessionError` compiled machines run through `runCompletion`. The base contract script also has no `reference`, `--side`, `tracePair` or `vm-errors-raise-pair` occurrence (`grep` matches only `EAsync` spellings in VE4). Therefore no equivalent exposure of paired handler-selection, rethrow or close-tail traces and arm counts exists under another name at `c121fa5926b935b466d2160f9a281941951feb81`. Reachability observed for VE8–VE10: `new surface`; no cut is staged; the approved contracts are pinned green on the final bytes.
