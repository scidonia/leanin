# Machine bracket/finalizer behaviour check

An `async def` body may declare one top-level `finally do <body>` item. It compiles to a separate
finalizer machine family (`<name>.finally.St`, `<name>.finally.step`, `<name>.finally.run`) whose
state carries only the used authored parameters (plus the direct `Unit → IO Unit`,
`ε → IO Unit` and `AbortDestination` continuations, not a fresh `CompletionOf` cell); the carried
connection and unused parameters stay out of state and the captured parameters stay in authored
order. Generated `run`, `runWithAbort`, `spawnWithAbort` and `spawnAwaitWithAbort` wrap completion,
typed failure and transport abort through `finallyDirect`; the public entry registers counted cleanup
through `finallyEntry` (shared route) or `finallyEntryPinned` (`PinnedConn` owner lane); declarations
without a `finally` item keep the unchanged emitted family shape. A finalizer shares the enclosing
machine family's raise type, cannot declare or invoke callbacks, captures no enclosing locals, and
duplicate or nested declarations are refused with named diagnostics.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/machine-bracket-contract.sh MB1
nix develop -c bash tests/machine-bracket-contract.sh MB2
nix develop -c bash tests/machine-bracket-contract.sh MB3
nix develop -c bash tests/machine-bracket-contract.sh MB4
nix develop -c bash tests/machine-bracket-contract.sh MB5
nix develop -c bash tests/machine-bracket-contract.sh MB6
nix develop -c bash tests/machine-bracket-contract.sh MB7
nix develop -c bash tests/machine-bracket-contract.sh MB8
nix develop -c bash tests/machine-bracket-contract.sh MB9
nix develop -c bash tests/machine-bracket-contract.sh MB10
nix develop -c bash tests/machine-bracket-contract.sh MB11
nix develop -c bash tests/machine-bracket-contract.sh MB12
nix develop -c bash tests/machine-bracket-contract.sh MB13
nix develop -c bash tests/machine-bracket-contract.sh MB14
nix develop -c bash tests/machine-bracket-contract.sh MB15
nix develop -c bash tests/machine-bracket-contract.sh MB16
nix develop -c bash tests/machine-bracket-contract.sh MB17
```

Exit status: `0` the selected scenario's Then holds; `1` the selected scenario's own Then does not
hold; `2` a setup error before the assertion (the library or executable did not build, a bounded
invocation did not finish, a probe could not be elaborated for a setup cause, the scratch directory
could not be created, or a detector's own controls do not hold).

## Setup, probes and driver boundary

`MB1`–`MB4` build `LeanIn` only (`lake build LeanIn`) and elaborate tracked probe modules with
`lake env lean`. `MB5`–`MB15` build `controls` and `tracePair` (`lake build controls tracePair`).
`MB16` builds `tracePair` (`lake build tracePair`) and elaborates `tests/machine-bracket/mb-tracepairing.lean`
with `lake env lean`; `MB17` builds `LeanIn.Net.Process` (`lake build LeanIn.Net.Process`) and elaborates
`tests/machine-bracket/mb-process.lean` with `lake env lean`.
Every subject invocation is bounded by the fixture watchdog (`MCBRACKET_WATCHDOG`, default 120 s;
builds use `MCBRACKET_BUILD_WATCHDOG`, default 1800 s). Scratch files live in the fixture's
`mktemp -d` directory and are removed on exit.

Tracked probes under `tests/machine-bracket/`:

- `mb-dump.lean` — finalizer, pinned-body and no-finally host declaration dumps (`#print`).
- `mb-helper.lean` — compiled-environment report for `LeanIn.Async.finallyDirect`,
  `LeanIn.Async.finallyEntry`, `LeanIn.Async.finallyEntryPinned`,
  `LeanIn.Task.Async.finallyWith` and the `LeanIn.Task.Async.«finally»` factoring relation.
- Refusal probes: `mb-duplicate.lean`, `mb-nested-control.lean`, `mb-nested-callback.lean`,
  `mb-nested-finalizer.lean`, `mb-local-capture.lean`, `mb-callback-in-finalizer.lean`,
  `mb-invoke-callback-in-finalizer.lean`, `mb-cross-raise.lean`.
- Positive controls: `mb-positive.lean`, `mb-same-raise.lean`.
- `mb-tracepairing.lean` — compiled-environment report for `LeanIn.Test.TracePairing`: the generated
  `Shapes.shapeFinalizer.finally.St/.step/.run` family, the `Shapes.shapeFinalizer` entry and its
  `Task.EAsync` type, the `runWithAbort` wiring to `finallyDirect` and `finally.run`, the absence of
  every `ShapeFinalizerMachine` constant, and the `runFinalizerCompiled` body reference counts.
- `mb-process.lean` — compiled-environment report for `LeanIn.Net.Process`: the generated private
  `reapMachine.St/.step/.run/.runWithAbort` family, the absence of the old CPS `reap` constant, and
  the `withSpawn`/`withSpawnPinned` body reference counts for `finallyWith`, `reapMachine.runWithAbort`,
  `Task.Async.«finally»` and `reap`.

The runtime driver boundary is:

```sh
.lake/build/bin/controls --machine-bracket <case> --side <compiled|reference>
```

Each recorded arm prints `mcbracket-step|case=<case>|step=<label>|value=<value>` and increments the
arm count; the finisher prints `mcbracket-summary|case=<case>|arms=<n>`. The side is never printed.
Paired cases are `success`, `body-raise`, `body-abort`, `finalizer-failure`,
`body-raise-finalizer-failure`, `cancellation`, `cancellation-finalizer-failure`. Compiled-only
cases are `close-tail`, `shared-route`, `pinned-owner`, `cancel-before-registration`,
`cancel-during-cleanup`. Compiled-only cases with `--side reference`, unknown cases, and missing or
malformed arguments exit `2` with empty stdout and the stderr usage line
`controls --machine-bracket <case> --side <compiled|reference>`.

Paired scenarios use the public `tracePair` executable (`tests/trace-harness-contract.md`):

```sh
tracePair record --scenario MBn --base b9ec88b8493b9e88fd1b176dc33f65e44a869aac \
  --out <scratch record> --column "arms=mcbracket-summary|case=<case>|:arms" \
  -- .lake/build/bin/controls --machine-bracket <case> --side compiled
tracePair pair --record <scratch record> --scenario MBn \
  -- .lake/build/bin/controls --machine-bracket <case> --side reference
```

The record header binds `scenario=MBn`,
`base=b9ec88b8493b9e88fd1b176dc33f65e44a869aac`, `exit=0`, `bytes-out` equal to the expected
transcript byte length and `bytes-err=0`; the declared column binds `label=arms`,
`where=mcbracket-summary|case=<case>|:arms` and `value=<arms>`; `record` exits `0` quiet on stdout;
`pair` exits `0` with exactly one stdout line
`trace-pair|verdict=match|scenario=MBn|base=b9ec88b8493b9e88fd1b176dc33f65e44a869aac` and empty
stderr.

The driver's effects are purely in-process scripted effects (`MbRecorder` over `IO.println`, typed
`MbSessionError` with `IntoRaise`/`OutOfRaise`, scripted `Task.Join` gates, scripted
`Op.Interface` send/close outcomes, fresh `Task.Cancel`/`Task.Task`, and a fresh single-carrier
executor `LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1`) on the compiled side, and hand-written
reference CPS over the same arms and gates on the reference side. The sole socket is MB13's
driver-local `loopback 0` group route (one loopback connection, ephemeral port). No live external
network, model, clock or external filesystem is reached. The reference cancellation side uses
`LeanIn.Task.Async.«finally»`'s existing counted cleanup over the same scripted arms.

Every scenario runs its detectors' self-controls in the same invocation: a canonical well-formed
transcript, diagnostic, dump or helper report is accepted and near misses (missing/reordered arms,
wrong values, wrong arm counts, side tokens, extra/missing outcome, wrong headers/columns/verdicts,
wrong diagnostic names or classes, wrong continuation types, swapped parameter relations, missing or
private helpers, duplicated finalizer arms, order inversions) are rejected. A detector-control
failure is a setup error (exit `2`), never the scenario's Then.

## Base observations

Nominated base: `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`. MB1–MB15 are `new surface` at this base:
the intended boundaries are genuinely absent under any name, no pre-fix assertion red is manufactured,
and no cut is staged. The approved contract is pinned and green on the final bytes.

`MB16` and `MB17` are nominated against the pre-item revision
`b7cfb40917ef569156ecec3b3e04bf3fdfeef562` and classified `red` there; no cut is staged. At `b7cfb40`,
`LeanIn/Test/TracePairing.lean` still carries `namespace ShapeFinalizerMachine` with `inductive State`,
`partial def step` and `def run`, and `runFinalizerCompiled` builds a local
`let prog : LeanIn.Task.EAsync IO.Error Unit` over `ShapeFinalizerMachine.run`, with no
`Shapes.shapeFinalizer` declaration and no `.finally.St/.step/.run` family. `LeanIn/Net/Process.lean`
still declares the private CPS `def reap`, and `withSpawn`/`withSpawnPinned` build
`Task.Async.«finally» (bracketBody …) (reap slot pubCell)`, with no `reapMachine` family. Both probes
elaborate at `b7cfb40` because they inspect the compiled environment by name traversal rather than
referencing absent identifiers in source; each scenario's own Then fails there (exit `1`) with the
family absent, the old stand-in/CPS reap present and the driver/bracket on the hand-written program.
An elaboration failure or exit `2` at that revision is not a valid red.

Absence evidence observed on an isolated `git archive b9ec88b8493b9e88fd1b176dc33f65e44a869aac`
copy:

- `grep -c` on base `LeanIn/Async.lean` returns `0` for `asyncFinallyDecl`, `finallyDirect`,
  `finallyEntry`, `finallyEntryPinned`, `finally do`, `finally.St` and `splitFinally`.
- `grep -c finallyWith` on base `LeanIn/Task/Basic.lean` returns `0`.
- Base `LeanIn/Test/Control.lean` and `LeanIn/Exe/Controls.lean` each return `0` for
  `machineBracket`, `machine-bracket`, `mcbracket`, `mbHost` and `MbSessionError`.
- Base `tests/` has no `machine-bracket` file; `grep -rnF` over base `LeanIn/` returns `0` matching
  lines and `0` matching files for `finally.St`, `finally do`, ``nested `finally` ``, `finalizer
  family` and `finallyEntry`.

Detector-validity control (separate role, same detector, byte-pinned existing operation at base):

- On the same base files, `asyncCallbackDecl` matches `1` line
  (`LeanIn/Async.lean:344`), `callback` matches `166` lines, and `Async.«finally»` matches `4` lines
  in `LeanIn/Task/Basic.lean` including `def Async.«finally»` at line 2008.
- `machineComposition` matches `1` line in each of base `LeanIn/Test/Control.lean` (`:13219`) and
  `LeanIn/Exe/Controls.lean` (`:29`), with `machine-composition` matching `17` and `2` lines; the
  base `tests/` tree contains `14` `machine-composition` files and `2` `machine-inlining` files;
  `tests/machine-composition/mc-dump.lean` exists.
- The base `tests/machine-composition/mc-dump.lean` elaborates through the same `lake env lean`
  structural dump path and emits the generated callback family; base `mc-nested.lean` and
  `mc-cross-raise-await.lean` elaborate through the same diagnostic parser and emit their named
  callback refusals.

Equivalent-exposure check: base offers task-layer `Async.«finally»`/`Pinned.finally` (CPS
combinators over `Task.Async` values) and `--machine-composition` callback pairing, but offers no
compiled `finally do` declaration syntax, no `<parent>.finally.St/.step/.run` family, no
`finallyWith`/`finallyDirect`/`finallyEntry`/`finallyEntryPinned` helper, no `--machine-bracket`
driver dispatch and no `machine-bracket` fixture under any other name. The task-layer wrapper is a
different boundary from the compiled declaration/emission and bracket driver these scenarios drive.

## Scenarios

### MB1 — Generated finalizer family: captured parameters in authored order, direct continuations, no CompletionOf cell

**Actor.** A client Lean module `tests/machine-bracket/mb-dump.lean` declaring a typed error family
and an `async def` host with a top-level `finally do` item, elaborated by `lake env lean`; the shell
fixture is the observer.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB1`
(setup-only `lake build LeanIn`; probe elaborated with `lake env lean`).

**Given.** `mb-dump.lean` declares `MbDump.MbError` with `IntoRaise`/`OutOfRaise`,
`MbDump.MbRecorder` with no-op `note : String → IO Unit`, and `MbDump.finHost (c : Unit) (alpha :
Nat) (unused : String) (beta : Bool) (rec : MbRecorder) (push : LeanIn.Task.Item → BaseIO Unit) :
Nat raises MbError` with a top-level `finally do` capturing `alpha`, `beta`, `rec` and `push` and
returning `alpha` from the body.

**When.** The fixture elaborates the module and parses the emitted `MbDump.finHost.finally` blocks
into headers, constructors, fields, parameters, binders and application structure.

**Then.** Parsed structure holds: `MbDump.finHost.finally.St` has constructor `s0` whose fields are,
in order, `alpha : Nat`, `beta : Bool`, `rec : MbDump.MbRecorder`,
`push : Task.Item → BaseIO Unit`, `__asyncDone : Unit → IO Unit`,
`__asyncFail : MbDump.MbError → IO Unit`, `__asyncAbort : Async.AbortDestination`; the connection
`c` and unused parameter `unused` do not appear as state fields. `MbDump.finHost.finally.step` has
`[IntoRaise MbDump.MbError] [OutOfRaise MbDump.MbError] (c : Unit)
(__asyncLocal : Task.Local) : ... St → IO Unit`, applies `__asyncDone ()` directly on its return
branch and `__asyncFail MbDump.MbError.finalizerRefused` directly on its throw branch, with no
`.done`/`.fail` field access.
`MbDump.finHost.finally.run` carries the same instances and parameters `(c : Unit)
(__asyncLocal : Task.Local) (alpha : Nat) (beta : Bool) (rec : MbDump.MbRecorder) (push :
Task.Item → BaseIO Unit) (__asyncDone : Unit → IO Unit) (__asyncFail : MbDump.MbError → IO Unit)
(__asyncAbort : Async.AbortDestination) : IO Unit`, and applies `finally.step c __asyncLocal
(finally.St.s0 alpha beta rec push __asyncDone __asyncFail __asyncAbort)`. No finalizer declaration
contains `CompletionOf`, `RawCell` or `Task.EAsync`.

The fixture's structural detector accepts a canonical dump and rejects a field reorder, a missing
capture, inclusion of `c`/`unused`, a `CompletionOf`/`RawCell`/`Task.EAsync` occurrence, `.done`/
`.fail` field application, a missing direct continuation, a wrong continuation type (`Nat → IO Unit`)
and a `run` missing a field or applying state-0 arguments out of order.

**Why.** A compiled finalizer must be its own kept machine family whose state carries only the used
authored captures in authored order and whose terminal channels are direct continuations, not a
fresh `CompletionOf` cell.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base `LeanIn/Async.lean` has zero `asyncFinallyDecl`,
`finally do`, `finally.St` and `splitFinally` occurrences; no `<parent>.finally.St/.step/.run`
declaration exists. Detector-validity control: the same base search finds `asyncCallbackDecl` at
`LeanIn/Async.lean:344` and base `tests/machine-composition/mc-dump.lean` elaborates through the
same `lake env lean` structural dump path. Equivalent-exposure check: base has the task-layer CPS
`Async.«finally»` wrapper but no compiled `finally` syntax or family emission.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB1`.

### MB2 — Finalizer wiring in generated entries and helpers, with the no-finally unchanged control

**Actor.** A client Lean module `tests/machine-bracket/mb-dump.lean` (finalizer host, `PinnedConn`
host and no-finally plain host) plus the environment probe `tests/machine-bracket/mb-helper.lean`,
elaborated by `lake env lean`; the shell fixture is the observer.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB2`
(setup-only `lake build LeanIn`; both probes elaborated with `lake env lean`).

**Given.** `mb-dump.lean` additionally declares `MbDump.pinHost (c : LeanIn.Runtime.PinnedConn)
(alpha : Nat) (rec : MbRecorder) (push : Task.Item → BaseIO Unit) : Nat raises MbError` with a
top-level `finally do`, and `MbDump.plainHost (c : Unit) (alpha : Nat) (unused : String) (beta :
Bool) (rec : MbRecorder) (push : Task.Item → BaseIO Unit) : Nat raises MbError` identical in shape
without any `finally` item. `mb-helper.lean` inspects the compiled environment at
`OLeanLevel.private` (the module system imports non-`@[expose]` definition bodies as axioms) for the
public helpers and the task-layer factoring relation.

**When.** The fixture elaborates `mb-dump.lean` and `mb-helper.lean` and parses their emitted
structural blocks and helper records.

**Then.** Parsed structure holds for `MbDump.finHost`: `runWithAbort` takes `(c)
(__asyncLocal : Task.Local) params (__asyncDone : CompletionOf MbError Nat)
(__asyncAbort : AbortDestination) : IO Unit` and its body is `Async.finallyDirect` applied to a body
lambda applying `MbDump.finHost.step c __asyncLocal
(MbDump.finHost.St.s0 alpha unused beta rec push __asyncBodyDone __asyncBodyAbort)`, a finalizer
lambda applying `MbDump.finHost.finally.run c __asyncLocal alpha beta rec push __asyncFinDone
__asyncFinFail __asyncFinAbort`, then `__asyncDone` and `__asyncAbort`; `run` calls `runWithAbort c
{ } alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped`; `spawnWithAbort` and
`spawnAwaitWithAbort` call `runWithAbort c __asyncLocal` with their completion cell/destination and
no direct finalizer call; `spawn`/`spawnAwait` call their `WithAbort` variants with an empty local
after the connection and `Async.AbortDestination.unscoped`; the public entry `MbDump.finHost` is a
`Task.EAsync` whose body calls `Async.finallyEntry` passing `ctx.local` as the hidden local to the
step and finalizer lambdas; `MbDump.pinHost`'s entry body calls `Async.finallyEntryPinned` with `c`
as first argument and `AbortDestination.unscoped`; `finHost.step` contains no call to
`finally.run` or `finallyDirect`.

For `MbDump.plainHost`: no `MbDump.plainHost.finally` declarations exist; no plainHost block
references `finallyDirect`, `finallyEntry`, `finallyEntryPinned` or `.finally.`; `plainHost.St.s0`
keeps the base-emitted captured fields; `plainHost.run` applies `plainHost.step c { }
(plainHost.St.s0 alpha unused beta rec push __asyncDone Async.AbortDestination.unscoped)` directly;
`plainHost.runWithAbort` applies `plainHost.step c __asyncLocal (plainHost.St.s0 alpha unused beta
rec push __asyncDone __asyncAbort)` directly; `plainHost.spawnWithAbort` and
`plainHost.spawnAwaitWithAbort` call `plainHost.runWithAbort c __asyncLocal`; the public entry body
calls `plainHost.runWithAbort c ctx.local alpha unused beta rec push { done := ..., fail := ... }
Async.AbortDestination.unscoped`.

Helper records bind `LeanIn.Async.finallyDirect`, `LeanIn.Async.finallyEntry`,
`LeanIn.Async.finallyEntryPinned` and `LeanIn.Task.Async.finallyWith` as present, public, kind
`defn`, with their declared parameter/return relations: `finallyDirect` takes a body completion
function `(CompletionOf ε α → AbortDestination → IO Unit)`, a finalizer continuation function
`((Unit → IO Unit) → (ε → IO Unit) → AbortDestination → IO Unit)`, a `CompletionOf ε α` and an
`AbortDestination` and returns `IO Unit`; `finallyEntry` takes body, finalizer, continuation
`(Except ε α → Task.Ctx → IO Unit)`, `AbortDestination` and `Task.Ctx` and returns `IO Unit`;
`finallyEntryPinned` takes a leading `PinnedConn` plus the same body/finalizer/continuation/abort/ctx
and returns `IO Unit`; `finallyWith` takes `(body : Task.Async α)`, a finalizer dispatch thunk
`((handoff : Except IO.Error Unit → IO Unit) → Ctx → Cancel → IO Unit)`, and the optional
ordinary-completion failure sink `(onOrdinaryFailure : Option (α → IO.Error → α) := none)`, printed
as `optParam (Option (α → IO.Error → α)) none`, and returns `Task.Async α`.
The `LeanIn.Task.Async.«finally»` value references `LeanIn.Task.Async.finallyWith`.

The fixture's structural detector accepts a canonical dump/report and rejects a finalizer host whose
`run` bypasses `runWithAbort`, a `runWithAbort` not calling `finallyDirect`, a finalizer lambda
pointing at the wrong family or capture order, a pinned host using `finallyEntry` instead of
`finallyEntryPinned`, a non-pinned host using `finallyEntryPinned`, a plain host carrying `.finally`
or departing direct step/runWithAbort shape, a missing or private helper, a helper with swapped
parameter relation, a `finallyWith` missing its optional failure-sink parameter, and an
`Async.«finally»` value not referencing `finallyWith`.

**Why.** Generated `run`/`runWithAbort`/`spawnWithAbort`/`spawnAwaitWithAbort`/entry wrappers must
route through the direct and counted-cleanup helpers, while declarations without `finally` keep the
unchanged family shape; helper factoring must remain a public, usable boundary.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base `LeanIn/Async.lean` has zero `finallyDirect`,
`finallyEntry`, `finallyEntryPinned`, `finally do`, `finally.St` and `splitFinally` lines, and base
`LeanIn/Task/Basic.lean` has zero `finallyWith` lines. Detector-validity control: the same base search
finds `asyncCallbackDecl` at `LeanIn/Async.lean:344` and `def Async.«finally»` at
`LeanIn/Task/Basic.lean:2008`; base `tests/machine-composition/mc-dump.lean` exists
(`git cat-file -e` exit 0) and elaborates through the same structural dump path. Equivalent-exposure
check: base compiles callbacks and CPS `Async.«finally»` but no compiled finalizer declaration or
`finallyDirect`/`finallyEntry*`/`finallyWith` helper.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB2`.

### MB3 — Finalizer placement and capture refusals: duplicate, nested and local-capture declarations are refused with named diagnostics

**Actor.** Expected-refusal Lean modules under `tests/machine-bracket/` (`mb-duplicate.lean`,
`mb-nested-control.lean`, `mb-nested-callback.lean`, `mb-nested-finalizer.lean`,
`mb-local-capture.lean`) and the positive control `mb-positive.lean`, each elaborated with
`lake env lean`; the shell fixture observes exit status and diagnostics.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB3`, which
elaborates each probe in the same run (setup-only `lake build LeanIn`).

**Given.** Each refusal probe declares a typed error family and one violation, with hosts named
`MbRefuse.dupHost`, `MbRefuse.nestedHost`, `MbRefuse.cbNestedHost`, `MbRefuse.finNestedHost` and
`MbRefuse.localHost`. `mb-positive.lean` declares `MbRefuse.positiveHost` with one top-level
finalizer, one `finally`-free callback and a local binding used only in the body.

**When.** The fixture runs `lake env lean` on each probe, capturing exit status and combined
diagnostics; the refusal detector parses the diagnostic sentence and binds the host, local and
declaration names.

**Then.** Each refusal probe exits nonzero and its output carries exactly the named relation:

- `mb-duplicate.lean`: `error: async: duplicate finalizer in `async def` `MbRefuse.dupHost` — an
  `async def` may declare at most one top-level `finally` item`
- `mb-nested-control.lean`: `error: async: nested `finally` in `async def` `MbRefuse.nestedHost` — a
  `finally` declaration is a top-level item of the enclosing `async def` body; it cannot appear
  inside control flow, a callback or another finalizer`
- `mb-nested-callback.lean`: the same nested-finalizer diagnostic with host `MbRefuse.cbNestedHost`
- `mb-nested-finalizer.lean`: the same nested-finalizer diagnostic with host `MbRefuse.finNestedHost`
- `mb-local-capture.lean`: `error: async: finalizer in `async def` `MbRefuse.localHost` captures
  enclosing local `localVal` — a finalizer captures only the carried connection and the enclosing
  declaration's authored parameters`

`mb-positive.lean` exits `0` and emits the `MbRefuse.positiveHost.finally.St/.step/.run` family.
The detector rejects wrong host/local names, a different diagnostic class, truncated text, and a
refusal probe that exits `0`; the positive family detector rejects a missing block.

**Why.** Exactly one top-level finalizer per `async def` is the supported declaration form, and
nested, duplicate and local-capture uses must fail at elaboration with a diagnostic that names the
offending declaration and binding.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base `LeanIn/Async.lean` has zero `asyncFinallyDecl`,
``nested `finally` ``, `finally do` and `duplicate finalizer` lines. Detector-validity control: base
`LeanIn/Async.lean:344` carries the callback declaration syntax, base `tests/machine-composition/`
callback refusal probes (`mc-nested.lean` etc.) elaborate through the same `lake env lean` diagnostic
parser and yield named callback diagnostics at base. Equivalent-exposure check: base has callback
declaration refusals and task-layer `Async.«finally»` but no compiled `finally` declaration or
finalizer refusal vocabulary.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB3`.

### MB4 — Finalizer callback and raise-family refusals

**Actor.** Expected-refusal Lean modules `tests/machine-bracket/mb-callback-in-finalizer.lean`,
`mb-invoke-callback-in-finalizer.lean`, `mb-cross-raise.lean`, and the positive same-family control
`mb-same-raise.lean`, elaborated with `lake env lean`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB4`
(setup-only `lake build LeanIn`).

**Given.** `mb-callback-in-finalizer.lean` declares `callback inner : Unit := do ...` inside the
host's `finally do` in `MbRefuse.cbInFinHost`; `mb-invoke-callback-in-finalizer.lean` declares a
top-level `callback work : Unit` and its host's finalizer awaits `(callback work)` in
`MbRefuse.invokeHost`; `mb-cross-raise.lean` declares `MbOtherError` with `IntoRaise`/`OutOfRaise`,
a callee `MbRefuse.otherCallee ... : Unit raises MbOtherError`, and a host
`MbRefuse.crossHost` that raises `MbError` while its finalizer awaits `MbRefuse.otherCallee.run`;
`mb-same-raise.lean` declares the same finalizer await against a callee raising `MbError`.

**When.** The fixture elaborates each module with `lake env lean`, capturing exit status and
diagnostics, and parses the named diagnostic sentence.

**Then.** Each refusal probe exits nonzero with the named relation:

- `mb-callback-in-finalizer.lean`: `error: async: callback `inner` cannot be declared inside the
  `finally` of `async def` `MbRefuse.cbInFinHost` — a finalizer cannot declare callbacks; declare
  `callback inner` at the enclosing body's top level`
- `mb-invoke-callback-in-finalizer.lean`: `error: async: finalizer in `async def`
  `MbRefuse.invokeHost` cannot invoke callback `work` — a finalizer compiles to its own machine
  family and does not invoke enclosing callbacks`
- `mb-cross-raise.lean`: `error: async: finalizer in `async def` `MbRefuse.crossHost` awaits machine
  `MbRefuse.otherCallee.run` with a different raise type: the enclosing declaration raises
  `MbRefuse.MbError` while the callee raises `MbRefuse.MbOtherError` — a finalizer shares the
  enclosing machine family's raise type and a differing raise type is refused`

`mb-same-raise.lean` exits `0` and emits the `MbRefuse.sameHost.finally.St/.step/.run` family. The
detector rejects wrong callback/host names, missing callee names, swapped raise types, truncated
text, a different diagnostic class, and a refusal probe exiting `0`.

**Why.** A finalizer is its own machine family: it cannot declare or invoke enclosing callbacks and
shares the enclosing raise type, so cross-raise awaits are refused at elaboration.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base `LeanIn/Async.lean` has zero `cannot be declared
inside`, `cannot invoke callback` (finalizer form), `finalizer in`, `asyncFinallyDecl` and `finally
do` lines. Detector-validity control: base `LeanIn/Async.lean:344` declares `asyncCallbackDecl` and
base `tests/machine-composition/mc-cross-raise-await.lean` yields its named callback cross-family
diagnostic through the same `lake env lean` parser (the same-family control there elaborates).
Equivalent-exposure check: base has callback and cross-raise refusals but no finalizer form.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB4`.

### MB5 — Lifecycle success pairs with the reference CPS form

**Actor.** The compiled `async def` host `mbHost` with a top-level finalizer and body `success`
mode over the in-process scripted `MbRecorder`/executor, paired against hand-written reference CPS
by the public `tracePair` executable.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB5`; setup
builds `controls` and `tracePair`; the fixture runs `tracePair record` on `controls --machine-bracket
success --side compiled`, then `tracePair pair` on `controls --machine-bracket success --side
reference`, with `--column arms=mcbracket-summary|case=success|:arms` on the record.

**Given.** Fresh single-carrier executor, clean scripted `Op.Interface`, `MbRecorder`,
`mbImmediateGate`; body records `body-start|begin` and `body-effect|work` then returns; finalizer
records `finalizer-start|run`, `finalizer-effect|clean` then returns; reference side observes body
outcome, runs finalizer, delivers body success.

**When.** The compiled side runs `success` through `Runtime.run` (entry uses `finallyEntry` ->
ordinary completion claims cleanup and awaits finalizer); the reference side runs the same arms in
hand-written CPS.

**Then.** Recorded compiled transcript is byte-equal to:

```text
mcbracket-step|case=success|step=body-start|value=begin
mcbracket-step|case=success|step=body-effect|value=work
mcbracket-step|case=success|step=finalizer-start|value=run
mcbracket-step|case=success|step=finalizer-effect|value=clean
mcbracket-step|case=success|step=outcome|value=ok
mcbracket-summary|case=success|arms=5
```

The record header binds `scenario=MB5`, `base=b9ec88b8493b9e88fd1b176dc33f65e44a869aac`, `exit=0`,
`bytes-out` equal to the transcript byte length and `bytes-err=0`; the declared column binds
`label=arms`, `where=mcbracket-summary|case=success|:arms`, `value=5`; record exits `0` quiet on
stdout; `pair` exits `0` with exactly one `trace-pair|verdict=match|scenario=MB5|base=...` line and
empty stderr. Detectors reject missing/reordered body or finalizer arms, wrong values, wrong arm
counts, extra/missing outcome, wrong metadata and side tokens.

**Why.** Ordinary completion must run the finalizer after the body effect and before delivering the
body outcome, matching the reference CPS trace byte-for-byte with equal arm counts.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base `Control.lean`/`Exe/Controls.lean` have zero
`machineBracket`, `machine-bracket`, `mcbracket`, `mbHost` and `MbSessionError` lines, base
`Async.lean` has zero compiled-finalizer syntax/family lines, and base `tests/` has zero
`machine-bracket` files. Detector-validity control: the same base search finds `machineComposition`
at `Control.lean:13219`/`Exe/Controls.lean:29`, 14 `machine-composition` files under base `tests/`,
and `asyncCallbackDecl` at `LeanIn/Async.lean:344`. Equivalent-exposure check: base
`--machine-composition` offers callback pairing cases, not a bracket lifecycle case; task-layer
`Async.«finally»` is CPS only.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB5`.

### MB6 — Body typed failure runs the finalizer and pairs with the reference CPS form

**Actor.** The compiled `async def` host `mbHost` in `body-raise` mode and the reference CPS
bracket, paired through `tracePair`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB6`; same
record/pair recipe with scenario `MB6`, case `body-raise`, column
`arms=mcbracket-summary|case=body-raise|:arms`.

**Given.** Body records `body-start|begin`, `body-effect|work` then throws
`MbSessionError.bodyRefused`; finalizer records `finalizer-start|run`, `finalizer-effect|clean` then
returns.

**When.** Compiled `mbHost` runs through `Runtime.run`; its body typed failure routes through the
cleanup path to the finalizer, then the preserved body failure is delivered; reference side observes
the body error, runs the finalizer, and rethrows the body error after finalizer success.

**Then.** Compiled transcript is byte-equal to:

```text
mcbracket-step|case=body-raise|step=body-start|value=begin
mcbracket-step|case=body-raise|step=body-effect|value=work
mcbracket-step|case=body-raise|step=finalizer-start|value=run
mcbracket-step|case=body-raise|step=finalizer-effect|value=clean
mcbracket-step|case=body-raise|step=outcome|value=error:bodyRefused
mcbracket-summary|case=body-raise|arms=5
```

Record header/column/pair verdict bind `scenario=MB6`, base, `exit=0`, `bytes-out` = transcript
length, `bytes-err=0`, `arms=5`, `verdict=match`, with empty stderr and quiet record stdout. Detectors
reject missing finalizer arms, outcome `ok`, reordered arms, wrong arm count, side token and wrong
metadata.

**Why.** A body typed failure must still run the finalizer through counted cleanup and deliver the
body's typed failure when the finalizer succeeds, identical to reference CPS.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: same base absence of `--machine-bracket` dispatch and
compiled `finally` syntax/family as MB5. Detector-validity control: base `machineComposition` at
`Control.lean:13219`/`Exe/Controls.lean:29`, 14 `machine-composition` base test files, and
`asyncCallbackDecl` at `LeanIn/Async.lean:344`. Equivalent-exposure check: base
`--machine-composition` pairs callback failures (`reap-teardown`) but no bracket body-raise case.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB6`.

### MB7 — Body transport abort runs the finalizer and reaches the abort destination, paired with reference CPS

**Actor.** The compiled `mbHost.runWithAbort` with `mbAbortOps` and a recording abort destination,
paired against the hand-written reference CPS body/finalizer/abort order by `tracePair`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB7`;
`tracePair record` on `controls --machine-bracket body-abort --side compiled` and `pair` on `--side
reference` with `--column arms=mcbracket-summary|case=body-abort|:arms`.

**Given.** `mbAbortOps.sendFn`/`sendAllFn` return `(.error (.userError "body-abort"))`; body records
`body-start|begin`, `body-effect|abort`, then awaits `Op.send`; finalizer records
`finalizer-start|run`, `finalizer-effect|clean` then returns; compiled side supplies a recording abort
callback that records `abort-observed` with `mbIOErrorText reason` then delivers ok; reference side
runs body, finalizer, then records `abort-observed|body-abort` and outcome `ok`.

**When.** Compiled `runWithAbort` wraps body/fail/abort through `finallyDirect`; the transport
failure invokes the abort channel, which starts the finalizer, preserves the abort on clean finalizer
handoff, and calls the abort destination; reference side runs the same order in CPS.

**Then.** Compiled transcript is byte-equal to:

```text
mcbracket-step|case=body-abort|step=body-start|value=begin
mcbracket-step|case=body-abort|step=body-effect|value=abort
mcbracket-step|case=body-abort|step=finalizer-start|value=run
mcbracket-step|case=body-abort|step=finalizer-effect|value=clean
mcbracket-step|case=body-abort|step=abort-observed|value=body-abort
mcbracket-step|case=body-abort|step=outcome|value=ok
mcbracket-summary|case=body-abort|arms=6
```

Record header/column/pair verdict bind `scenario=MB7`, base, `exit=0`, `bytes-out` = transcript
length, `bytes-err=0`, `arms=6`, `verdict=match`; record quiet, stderr empty. Detectors reject
`abort-observed` before finalizer arms, missing/extra abort arm, wrong reason text, wrong outcome,
wrong arms and wrong metadata.

**Why.** A body transport abort must run the finalizer before invoking the caller's abort
destination, preserving the abort reason, and match the reference CPS order exactly.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`, `mbHost`,
`MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity control: base
`machineComposition` at `Control.lean:13219`/`Exe/Controls.lean:29`, 17/2 `machine-composition` lines,
14 base `machine-composition` files, `asyncCallbackDecl` at `LeanIn/Async.lean:344`.
Equivalent-exposure check: base `--machine-composition` has callback cases but no transport-abort
bracket case.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB7`.

### MB8 — Finalizer typed failure wins over body completion, paired with reference CPS

**Actor.** The compiled `mbHost` in `finalizer-failure` mode and reference CPS bracket, paired
through `tracePair`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB8`;
record/pair on case `finalizer-failure` with scenario `MB8` and column
`arms=mcbracket-summary|case=finalizer-failure|:arms`.

**Given.** Body records `body-start|begin`, `body-effect|work` then returns; finalizer records
`finalizer-start|run`, `finalizer-effect|teardown` then throws `MbSessionError.teardownRefused`.

**When.** Compiled `mbHost` ordinary completion claims cleanup and awaits the finalizer; finalizer
typed failure wins and delivers `error:teardownRefused`; reference side observes finalizer failure
and throws it over the body success.

**Then.** Compiled transcript is byte-equal to:

```text
mcbracket-step|case=finalizer-failure|step=body-start|value=begin
mcbracket-step|case=finalizer-failure|step=body-effect|value=work
mcbracket-step|case=finalizer-failure|step=finalizer-start|value=run
mcbracket-step|case=finalizer-failure|step=finalizer-effect|value=teardown
mcbracket-step|case=finalizer-failure|step=outcome|value=error:teardownRefused
mcbracket-summary|case=finalizer-failure|arms=5
```

Record header/column/pair verdict bind `scenario=MB8`, base, `exit=0`, `bytes-out`, `bytes-err=0`,
`arms=5`, `verdict=match`; record quiet, stderr empty. Detectors reject `outcome|value=ok`, missing
teardown arm, wrong error constructor, wrong arms and wrong metadata.

**Why.** A finalizer typed failure must be surfaced on the fail channel and win over the body value,
matching reference CPS precedence.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`, `mbHost`,
`MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity control: base
`machineComposition` at `Control.lean:13219`/`Exe/Controls.lean:29`, 14 base `machine-composition`
files, `asyncCallbackDecl` at `LeanIn/Async.lean:344`. Equivalent-exposure check: base
`--machine-composition` pairs callback teardown failure, not a bracket finalizer failure.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB8`.

### MB9 — Body typed failure with finalizer typed failure: finalizer failure wins, paired with reference CPS

**Actor.** The compiled `mbHost` in `body-raise-finalizer-failure` mode and reference CPS bracket,
paired through `tracePair`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB9`;
record/pair on case `body-raise-finalizer-failure` with scenario `MB9` and column
`arms=mcbracket-summary|case=body-raise-finalizer-failure|:arms`.

**Given.** Body records `body-start|begin`, `body-effect|work` then throws
`MbSessionError.bodyRefused`; finalizer records `finalizer-start|run`, `finalizer-effect|teardown`
then throws `MbSessionError.teardownRefused`.

**When.** Compiled cleanup path runs the finalizer after the body typed failure; the finalizer's
typed failure wins over the body's typed failure; reference side runs body, finalizer, then matches
finalizer failure first.

**Then.** Compiled transcript is byte-equal to:

```text
mcbracket-step|case=body-raise-finalizer-failure|step=body-start|value=begin
mcbracket-step|case=body-raise-finalizer-failure|step=body-effect|value=work
mcbracket-step|case=body-raise-finalizer-failure|step=finalizer-start|value=run
mcbracket-step|case=body-raise-finalizer-failure|step=finalizer-effect|value=teardown
mcbracket-step|case=body-raise-finalizer-failure|step=outcome|value=error:teardownRefused
mcbracket-summary|case=body-raise-finalizer-failure|arms=5
```

Record header/column/pair verdict bind `scenario=MB9`, base, `exit=0`, `bytes-out`, `bytes-err=0`,
`arms=5`, `verdict=match`; record quiet, stderr empty. Detectors reject `error:bodyRefused`, missing
finalizer arms, wrong arms and wrong metadata.

**Why.** When both body and finalizer throw typed failures, the finalizer failure must win and
surface on the fail channel, matching reference CPS precedence.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`, `mbHost`,
`MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity control: base
`machineComposition` at `Control.lean:13219`/`Exe/Controls.lean:29`, 14 base `machine-composition`
files, `asyncCallbackDecl` at `LeanIn/Async.lean:344`. Equivalent-exposure check: base
`--machine-composition` has callback failure pairing without a bracket finalizer.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB9`.

### MB10 — Cancellation after registration runs the finalizer once before settlement and publishes finalizer failure on the cleanup channel, paired with reference CPS

**Actor.** The compiled `mbHost` child spawned on a fresh executor, cancelled after its body parks
on a scripted gate (registration precedes the first step), paired with the reference CPS cancellation
wrapper `mbRefCancelComp` built over `Task.Async.«finally»`; both for `cancellation` and
`cancellation-finalizer-failure` modes through `tracePair`.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB10`; two
record/pair recipes: scenario `MB10`, case `cancellation` and case `cancellation-finalizer-failure`,
each with `--column arms=mcbracket-summary|case=<case>|:arms`, record on `--side compiled` and pair
on `--side reference`.

**Given.** `readyCell` and `gateCell` joins; `gate := mbGateOp readyCell gateCell` records body
start then resolves `readyCell` and parks on `gateCell`; driver spawns the child, awaits
`readyCell`, cancels the child with `.error MbSessionError.sessionRefused` via `Task.Task.cancel`,
awaits `child.cell`, records `child-outcome`, then awaits `Task.awaitCleanup child` and records
`cleanup-outcome`. In `cancellation-finalizer-failure` the finalizer records
`finalizer-effect|teardown` then throws `MbSessionError.teardownRefused` (reference finalizer throws
`IO.Error.userError "MbSessionError.teardownRefused"`).

**When.** Cancellation reaches the registered cleanup; the finalizer runs exactly once under the
fresh cleanup token before the child cell settles with the cancellation outcome, and the
cleanup-result channel publishes the finalizer's outcome; the driver records outcomes after awaiting
the child cell and cleanup cell.

**Then.** For `cancellation`, compiled transcript is byte-equal to:

```text
mcbracket-step|case=cancellation|step=body-start|value=begin
mcbracket-step|case=cancellation|step=finalizer-start|value=run
mcbracket-step|case=cancellation|step=finalizer-effect|value=clean
mcbracket-step|case=cancellation|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancellation|step=cleanup-outcome|value=ok
mcbracket-summary|case=cancellation|arms=5
```

For `cancellation-finalizer-failure`, compiled transcript is byte-equal to:

```text
mcbracket-step|case=cancellation-finalizer-failure|step=body-start|value=begin
mcbracket-step|case=cancellation-finalizer-failure|step=finalizer-start|value=run
mcbracket-step|case=cancellation-finalizer-failure|step=finalizer-effect|value=teardown
mcbracket-step|case=cancellation-finalizer-failure|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancellation-finalizer-failure|step=cleanup-outcome|value=error:MbSessionError.teardownRefused
mcbracket-summary|case=cancellation-finalizer-failure|arms=5
```

For each case, the record header binds `scenario=MB10`, base, `exit=0`, `bytes-out`, `bytes-err=0`;
the column binds `label=arms`, `where=mcbracket-summary|case=<case>|:arms`, `value=5`; record exits
`0` quiet; `pair` exits `0` with exactly one `trace-pair|verdict=match|scenario=MB10|base=...` line
and empty stderr. Detectors reject finalizer arms after `child-outcome`, duplicate finalizer arms,
`child-outcome|value=ok`, `cleanup-outcome|value=ok` in the failing-finalizer case, wrong error text,
wrong arms and wrong metadata, and bind the order relation that finalizer arms precede
`child-outcome`.

**Why.** Cancellation after registration must run the finalizer exactly once before settlement,
preserve the cancellation outcome on the child cell, and publish a finalizer failure on the
cleanup-result channel rather than replacing the cancellation outcome, identically to task-layer
counted cleanup.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base `Control.lean`/`Exe/Controls.lean` have zero
`machineBracket`, `machine-bracket`, `mcbracket`, `mbHost`, `MbSessionError` lines and base
`Async.lean` has zero compiled-finalizer syntax/family lines. Detector-validity control: base
`LeanIn/Task/Basic.lean` contains `def Async.«finally»` at line 2008 (4 `Async.«finally»` lines),
pinned by existing CF/MA contracts, and base `machineComposition` at
`Control.lean:13219`/`Exe/Controls.lean:29` with 14 base `machine-composition` files.
Equivalent-exposure check: base offers task-layer counted cleanup through `Async.«finally»` (used by
the reference side) but no compiled `finally do` host or `--machine-bracket` dispatch.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB10`.

### MB11 — Close-tail throw stays terminal and uncaught, and finalizer failure wins; compiled-only side rejects reference

**Actor.** The compiled `mbHost` in `close-tail` mode and the `controls --machine-bracket` dispatch;
the shell fixture compares stdout bytes and parses arms.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB11`, which
runs `controls --machine-bracket close-tail --side compiled` directly (setup builds `controls`),
then checks the compiled-only rejection invocations.

**Given.** `mbOpsInterface.closeFn` resolves successfully; the host body records `body-start|begin`,
`body-effect|work`, awaits `Op.close c` then throws `MbSessionError.bodyRefused` in the close tail
inside a `try ... catch e` whose handler records `catch-fired|yes`; the finalizer records
`finalizer-start|run`, `finalizer-effect|teardown` then throws `MbSessionError.teardownRefused`.

**When.** The compiled close-tail throw remains terminal and bypasses the enclosing `try` handler;
the finalizer runs with the resulting body failure and its own typed failure wins on the fail
channel; the driver delivers the outcome.

**Then.** `close-tail --side compiled` exits `0` with empty stderr and stdout byte-equal to:

```text
mcbracket-step|case=close-tail|step=body-start|value=begin
mcbracket-step|case=close-tail|step=body-effect|value=work
mcbracket-step|case=close-tail|step=finalizer-start|value=run
mcbracket-step|case=close-tail|step=finalizer-effect|value=teardown
mcbracket-step|case=close-tail|step=outcome|value=error:teardownRefused
mcbracket-summary|case=close-tail|arms=5
```

with no `catch-fired` arm anywhere, summary parsed as `case=close-tail`, `arms=5`, and body arms
before finalizer arms. The fixture's `catch-fired` marker detector detects `catch-fired|value=yes` in
a synthetic near-miss transcript and rejects that near-miss before the canonical transcript's absence
is classified. Each compiled-only case (`close-tail`, `shared-route`, `pinned-owner`,
`cancel-before-registration`, `cancel-during-cleanup`) with `--side reference` exits `2`, prints
empty stdout, and prints the usage line on stderr; an unknown case and missing/malformed arguments
exit `2` with empty stdout and the usage line.

**Why.** A close-tail throw stays terminal and uncaught by an enclosing `try`, the finalizer still
runs, and a finalizer failure wins over the body's close-tail failure; compiled-only driver cases
must refuse the reference side.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`, `mbHost`,
`MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity control: base
`machineComposition` at `Control.lean:13219`/`Exe/Controls.lean:29` and 17/2 machine-composition
lines supply the same driver dispatch/usage detector on an existing mode; `asyncCallbackDecl` at
`LeanIn/Async.lean:344` supplies the compiled syntax control. Equivalent-exposure check: base
`--machine-composition` has callback cases but no close-tail bracket case.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB11`.

### MB12 — Shared-route dispatch takes the captured shared route

**Actor.** The compiled `mbHost` in `shared-route` mode driven directly through `act.step` on a
synthetic `Task.Ctx` whose `resume`/`routeAt` are a recording local push and whose `resumeShared` is
a recording shared push; the shell fixture compares bytes and parses arms.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB12`,
running `controls --machine-bracket shared-route --side compiled` (setup builds `controls`).

**Given.** `mkPush "shared"` and `mkPush "local"` each append their tag to an `events` list then
fire the item; `ctx := { Ctx.unbound token shared with resume := localPush, routeAt := fun _ =>
localPush, resumeShared := shared }`; `act := mbHost mbOpsInterface "shared-route" rec shared
mbImmediateGate`; `act.step` records `outcome` from the result then `route` from the observed events
(`"shared"` only if events are exactly `["shared"]`, else the joined tags). The finalizer entry
registers counted cleanup and dispatches the finalizer's first item on the captured shared route.

**When.** The entry registers cleanup, the body returns, ordinary completion claims the slot and
awaits the cleanup cell; the finalizer item is dispatched on `ctx.resumeShared` only, its steps run,
and `step` records outcome and route.

**Then.** `shared-route --side compiled` exits `0` with empty stderr and stdout byte-equal to:

```text
mcbracket-step|case=shared-route|step=body-start|value=begin
mcbracket-step|case=shared-route|step=body-effect|value=work
mcbracket-step|case=shared-route|step=finalizer-start|value=run
mcbracket-step|case=shared-route|step=finalizer-effect|value=clean
mcbracket-step|case=shared-route|step=outcome|value=ok
mcbracket-step|case=shared-route|step=route|value=shared
mcbracket-summary|case=shared-route|arms=6
```

Parsed `route|value=shared` establishes the recorded dispatch list is exactly `["shared"]` (no local
tag and no repeated dispatch); body/finalizer arms appear once in order; arms=6. Detectors reject
`route|value=local`, `route|value=shared,shared`, missing/duplicate finalizer arm, wrong outcome,
wrong arms and reordered route arm.

**Why.** Shared finalizer dispatch must push its first item on the captured shared route with a fresh
cleanup context, not on the local/owner-only route.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`, `mbHost`,
`MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity control: base
`machineComposition` at `Control.lean:13219`/`Exe/Controls.lean:29`, 17/2 lines, 14 base
`machine-composition` files, `asyncCallbackDecl` at `LeanIn/Async.lean:344`. Equivalent-exposure
check: base task-layer `Async.«finally»` dispatches its finalizer on the captured `ctx.resumeShared`
(pinned by CF contracts), but the compiled `finally do` host and `--machine-bracket` driver are
absent.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB12`.

### MB13 — Pinned-body finalizer and body user effects run on the connection owner lane

**Actor.** The compiled `mbPinnedHost` (`c : LeanIn.Runtime.PinnedConn` with top-level `finally do`)
placed on worker 0 of a group route through `Pinned.placeOn 0 .strict`, handling one loopback
connection on a fresh single-carrier executor; the shell fixture compares bytes and parses arms.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB13`,
running `controls --machine-bracket pinned-owner --side compiled` (setup builds `controls`; bounded
by the fixture watchdog).

**Given.** The driver's handler obtains `ownerTid` through `ownerIO pc` and records
`owner-lane|handler` through `ownerIO pc`; `mbPinnedHost pc rec ownerTid push` runs via
`Pinned.handle (Pinned.placeOn 0 .strict ...)`; the body after `body-start` records `body-on-owner`
comparing `IO.getTID` to `ownerTid` (`yes`/`no`), then `body-effect|work`; the finalizer after
`finalizer-start` records `finalizer-on-owner` comparing `IO.getTID` to `ownerTid`, then
`finalizer-effect|clean`; the handler records `outcome|ok` on `ownerIO pc` after `Pinned.handle`
returns.

**When.** The host's entry uses `finallyEntryPinned`, placing the finalizer through
`(PinnedConn.route c).admissionPush`/`opCtx` on the owner lane; the pinned-body lowering routes body
and finalizer post-await user effects onto the owner lane; the driver runs body to completion and
cleanup.

**Then.** `pinned-owner --side compiled` exits `0` with empty stderr and stdout byte-equal to:

```text
mcbracket-step|case=pinned-owner|step=owner-lane|value=handler
mcbracket-step|case=pinned-owner|step=body-start|value=begin
mcbracket-step|case=pinned-owner|step=body-on-owner|value=yes
mcbracket-step|case=pinned-owner|step=body-effect|value=work
mcbracket-step|case=pinned-owner|step=finalizer-start|value=run
mcbracket-step|case=pinned-owner|step=finalizer-on-owner|value=yes
mcbracket-step|case=pinned-owner|step=finalizer-effect|value=clean
mcbracket-step|case=pinned-owner|step=outcome|value=ok
mcbracket-summary|case=pinned-owner|arms=8
```

Parsed relations hold: `owner-lane|value=handler` is the affirmative control that the handler runs
on the owner lane; `body-on-owner|value=yes` and `finalizer-on-owner|value=yes` bind the recorded
thread identity of body and finalizer user effects to the owner thread; arms=8; finalizer arms follow
body arms. Detectors reject `body-on-owner|value=no`, `finalizer-on-owner|value=no`, missing
`owner-lane`, `outcome|value=error`, reordered/missing arms and wrong arms. The scenario's limit is
recorded: it verifies body/finalizer user effects on the owner lane through the real group
route/Pinned placement, not that off-lane internal delivery is impossible.

**Why.** A pinned-body machine must dispatch its finalizer through the connection owner lane and run
post-await user effects of the body and finalizer on that lane.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`,
`mbHost`/`mbPinnedHost`, `MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity
control: base `machineComposition` at `Control.lean:13219`/`Exe/Controls.lean:29`, 14 base
`machine-composition` files, existing pinned-lane/MA contracts at base supply the same owner-lane
observation instrument, and `asyncCallbackDecl` at `LeanIn/Async.lean:344` supplies compiled syntax.
Equivalent-exposure check: base task-layer `Pinned.finally` and pinned-body machine await routing
exist (pinned by MA contracts), but no compiled `finally do` host, no `finallyEntryPinned` helper and
no `--machine-bracket pinned-owner` driver case exist under any name.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB13`.

### MB14 — Cancellation before registration runs no finalizer

**Actor.** The compiled `mbHost` child spawned on a fresh single-carrier executor and cancelled
before its first step fires, driven by `controls --machine-bracket cancel-before-registration --side
compiled`; the shell fixture compares bytes and parses arms.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB14`,
running `controls --machine-bracket cancel-before-registration --side compiled` directly and then
its same-run affirmative control.

**Given.** Fresh executor, `mbImmediateGate`, `MbRecorder`; the child awaits no gate before body
start; the driver spawns the child, immediately cancels the child token with `.error
MbSessionError.sessionRefused` before the child's first step runs, then awaits `child.cell` and
`Task.awaitCleanup child`, recording `child-outcome` and `cleanup-outcome`. Because the entry's
counted-cleanup registration happens in the child's first step, cancellation before that step
installs and runs no finalizer.

**When.** The child is cancelled before its first step fires; `Task.Task.cancel` settles the child
with the cancellation outcome and no registered cleanup runs; the driver records the cell outcome
and cleanup channel.

**Then.** `cancel-before-registration --side compiled` exits `0` with empty stderr and stdout
byte-equal to:

```text
mcbracket-step|case=cancel-before-registration|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancel-before-registration|step=cleanup-outcome|value=ok
mcbracket-summary|case=cancel-before-registration|arms=2
```

No `body-start`, `body-effect`, `finalizer-start` or `finalizer-effect` arm appears; arms=2; child
outcome is `error:sessionRefused` and cleanup outcome is `ok`. Before classifying the absence the
fixture runs `controls --machine-bracket cancellation --side compiled` and the same marker detector
must find `body-start|value=begin` and `finalizer-start|value=run` in that transcript; near-miss
transcripts carrying them for `cancel-before-registration` are rejected, as are wrong child/cleanup
outcomes and wrong arms.

**Why.** Counted-cleanup registration precedes the body's first step, so a cancellation that arrives
before the first step runs no finalizer and opens no cleanup slot.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`,
`mbHost`/`MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity control: base
`LeanIn/Task/Basic.lean` carries `def Async.«finally»` at line 2008 (4 `Async.«finally»` lines) and
base `machineComposition` at `Control.lean:13219`/`Exe/Controls.lean:29` supplies the driver-dispatch
detector; existing CF cancellation contracts pin the task-layer protocol at base.
Equivalent-exposure check: base task-layer counted cleanup exists, but no compiled `finally do` host
or `--machine-bracket` cancellation driver exists under any name.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB14`.

### MB15 — Cancellation during ordinary cleanup never re-runs the finalizer

**Actor.** The compiled `mbHost` child in `cancel-during-cleanup` mode with the ordinary completion
slot claimed and its finalizer parked on a scripted gate; the driver cancels the child while the
finalizer is parked, then releases the gate; `controls --machine-bracket cancel-during-cleanup --side
compiled` is driven and the fixture compares bytes and parses arms.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB15`,
running `controls --machine-bracket cancel-during-cleanup --side compiled` directly (setup builds
`controls`).

**Given.** `readyCell`/`gateCell`; body records `body-start|begin`, `body-effect|work`, returns;
ordinary completion claims cleanup and dispatches the finalizer, which records
`finalizer-start|run`, awaits `gate` (resolving `readyCell` then parking on `gateCell`), then records
`finalizer-effect|clean` and returns. The driver awaits `readyCell`, cancels the child with `.error
MbSessionError.sessionRefused`, resolves `gateCell`, then awaits `child.cell` and
`Task.awaitCleanup child`, recording `child-outcome` and `cleanup-outcome`.

**When.** Cancellation arrives while the finalizer is parked inside ordinary cleanup; the
already-claimed cleanup slot is not run a second time; the released gate lets the finalizer finish
once, and the child cell settles with the cancellation outcome while cleanup reports ok.

**Then.** `cancel-during-cleanup --side compiled` exits `0` with empty stderr and stdout byte-equal
to:

```text
mcbracket-step|case=cancel-during-cleanup|step=body-start|value=begin
mcbracket-step|case=cancel-during-cleanup|step=body-effect|value=work
mcbracket-step|case=cancel-during-cleanup|step=finalizer-start|value=run
mcbracket-step|case=cancel-during-cleanup|step=finalizer-effect|value=clean
mcbracket-step|case=cancel-during-cleanup|step=child-outcome|value=error:sessionRefused
mcbracket-step|case=cancel-during-cleanup|step=cleanup-outcome|value=ok
mcbracket-summary|case=cancel-during-cleanup|arms=6
```

Parsed relations: `finalizer-start` and `finalizer-effect` occur exactly once each;
`finalizer-effect|value=clean` precedes `child-outcome|value=error:sessionRefused`; child outcome is
`error:sessionRefused` and cleanup outcome is `ok`; arms=6. The exact-count detector accepts the
one-occurrence canonical transcript and rejects near-miss transcripts with a second
`finalizer-start`/`finalizer-effect` pair (the duplicate detector finds duplicates when present); it
also rejects reordered arms, cleanup error and wrong arms.

**Why.** Cancellation during ordinary cleanup must not run the finalizer a second time; the finalizer
completes once before the child settles with the preserved cancellation outcome.

**Reachability.** `new surface` at base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac`.

**Base observation.** Absence evidence: base has zero `--machine-bracket`/`machineBracket`,
`mbHost`/`MbSessionError` and compiled-finalizer syntax/family lines. Detector-validity control: base
`LeanIn/Task/Basic.lean` carries `def Async.«finally»` at line 2008 and existing CF contracts pin
task-layer cancellation-during-cleanup behavior at base; base `machineComposition` at
`Control.lean:13219`/`Exe/Controls.lean:29` supplies the driver-dispatch detector.
Equivalent-exposure check: base task-layer counted cleanup exists but no compiled `finally do` host
or `--machine-bracket` dispatch exists under any name.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB15`.

### MB16 — TracePairing finalizer shape is real compiled finalizer output; old stand-in absent

**Actor.** A client Lean probe module `tests/machine-bracket/mb-tracepairing.lean` (importing the
compiled `LeanIn.Test.TracePairing` module and `Lean`) elaborated with `lake env lean`; the shell
fixture is the observer.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB16`
(setup builds `tracePair`, which builds `LeanIn.Test.TracePairing` and its dependencies; probe
elaborated with `lake env lean`). This is a pure compiled-environment structural check: the probe
executes no shape, spawns no process, opens no socket and reads no clock.

**Given.** The compiled environment loaded at `OLeanLevel.private` (as in `mb-helper.lean`, so
definition bodies are visible) for `LeanIn.Test.TracePairing`. `LeanIn/Test/TracePairing.lean` declares
`async def shapeFinalizer (u : Unit) (push : Task.Item → BaseIO Unit) (rec : Recorder) (raise : Bool)
(finLabel : String) : Unit` with a top-level `finally do`; `runFinalizerCompiled` drives the compiled
entry on one executor. The probe emits parsed records naming constants, kind, visibility and reference
counts (never raw token presence alone).

**When.** The probe traverses the compiled environment's constants for the generated family names and
the old stand-in namespace, and counts constant references in the driver and `runWithAbort` bodies;
the fixture parses the records and checks the relations.

**Then.** Parsed records hold:
1. Generated finalizer family present: constants whose names end
   `Shapes.shapeFinalizer.finally.St` (inductive), `Shapes.shapeFinalizer.finally.step` (defn) and
   `Shapes.shapeFinalizer.finally.run` (defn) exist in `LeanIn.Test.TracePairing`, the compiled entry
   `Shapes.shapeFinalizer` exists as a `Task.EAsync`-typed declaration, and
   `Shapes.shapeFinalizer.runWithAbort` exists and its body references `LeanIn.Async.finallyDirect`
   and the generated `Shapes.shapeFinalizer.finally.run` (the wiring relation, not just a family name).
   Names are bound to the full `LeanIn.Test.TracePairing.Shapes` path, with the expected declaration
   kinds and public visibility.
2. Old stand-in absent: no constant in the `LeanIn.Test.TracePairing` environment has a name component
   `ShapeFinalizerMachine` (zero constants under `Shapes.ShapeFinalizerMachine.State`/`.step`/`.run` or
   any renamed equivalent), so the old hand-written stand-in API is gone.
3. Driver uses the compiled entry: the `runFinalizerCompiled` definition body references the compiled
   `Shapes.shapeFinalizer` entry (count ≥ 1) and references `ShapeFinalizerMachine` zero times.
4. Detector self-control: a canonical environment report with the three family constants, no stand-in
   and the expected wiring/reference relations is accepted; near misses (missing `finally.St`, a
   missing `finally.step`/`finally.run`, missing `runWithAbort`, wrong kind for a member, a private
   family member, a family name not bound to the full module path, any `ShapeFinalizerMachine`
   constant present, a non-`Task.EAsync` entry type, `runWithAbort` not referencing
   `finallyDirect`/`finally.run`, or the driver not referencing `shapeFinalizer` or referencing the
   stand-in) are rejected; a detector-control failure exits `2`.

**Why.** `tracePair shape --shape finalizer` trace bytes and arm counts (`TH12`) cannot distinguish
real compiler output from a hand-written machine-shaped stand-in. C6 requires the compiled side to be
real compiled finalizer output and the stand-in/local program to be removed; MB16 pins that
provenance structurally.

**Reachability.** `red` at the nominated pre-item revision
`b7cfb40917ef569156ecec3b3e04bf3fdfeef562`.

**Base observation.** At `b7cfb40`, `LeanIn/Test/TracePairing.lean` carries `namespace
ShapeFinalizerMachine` with `inductive State`, `partial def step` and `def run`, and
`runFinalizerCompiled` builds a local `let prog : LeanIn.Task.EAsync IO.Error Unit := ⟨fun k ctx =>
ShapeFinalizerMachine.run …⟩`; there is no `Shapes.shapeFinalizer` declaration and no
`.finally.St/.step/.run` family. The probe elaborates at `b7cfb40` because it inspects the environment
by name traversal rather than referencing absent identifiers in source; its own Then exits `1` with
the family absent, the stand-in present and the driver on the hand-written program. No cut is staged;
exit `2` or elaboration failure is not a valid red.

**Mock/fake shape.** None. Pure compiled-environment inspection under `lake env lean`; no live
network, model, clock or external filesystem is reached.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB16`.

### MB17 — `Process` bracket uses the compiled reap machine through `finallyWith`; old CPS reap absent

**Actor.** A client Lean probe module `tests/machine-bracket/mb-process.lean` (importing the compiled
`LeanIn.Net.Process` module and `Lean`) elaborated with `lake env lean`; the shell fixture is the
observer.

**Boundary.** One invocation of `nix develop -c bash tests/machine-bracket-contract.sh MB17`
(setup builds `LeanIn.Net.Process`; probe elaborated with `lake env lean`). Pure compiled-environment
structural check; no executable under test, socket, clock or network.

**Given.** The compiled environment loaded at `OLeanLevel.private` for `LeanIn.Net.Process`.
`LeanIn/Net/Process.lean` declares `private async def reapMachine (c : Unit) (slot : IO.Ref (Option
Process)) (pubCell : Task.Join (Option (Task.Task LaunchValue))) (push : Task.Item → BaseIO Unit) :
Unit`; `withSpawn` and `withSpawnPinned` build `Async.finallyWith (bracketBody ...) (fun handoff
cleanupCtx _fresh => reapMachine.runWithAbort () cleanupCtx.«local» slot pubCell
cleanupCtx.resumeShared { done := ..., fail := ... } (fun e => ...))`. The probe emits parsed records
naming constants, kind, visibility and reference counts.

**When.** The probe enumerates `LeanIn.Net.Process` environment constants for the compiled
`reapMachine` family and the old CPS `reap`, and counts references inside the `withSpawn` and
`withSpawnPinned` definition bodies; the fixture parses and checks the relations.

**Then.** Parsed records hold:
1. Compiled family present: the generated machine family for the private `reapMachine` declaration
   exists in `LeanIn.Net.Process` — `reapMachine.St` (inductive), `reapMachine.step` (opaque, the
   compiled private partial step), `reapMachine.run` and `reapMachine.runWithAbort` (defn), bound to
   the declaration's private generated names (`_private.LeanIn.Net.Process.*reapMachine.<suffix>`,
   private visibility); the `runWithAbort` type returns `IO Unit` and is not a CPS `Task.Async` value.
2. Old CPS finalizer absent: no constant in `LeanIn.Net.Process` whose name's final component is
   `reap` (the old `private def reap ... : Task.Async Unit`) exists; the old CPS `asThrowing` helper
   need not be asserted.
3. Dispatch wiring: each of `withSpawn` and `withSpawnPinned` references
   `LeanIn.Task.Async.finallyWith` at least once and references the generated
   `reapMachine.runWithAbort` at least once, and references `LeanIn.Task.Async.«finally»` zero times
   and a `reap` constant zero times (the body wiring relation, not just presence of a sibling name).
4. Detector self-control: a canonical report with the `reapMachine` family, no `reap` constant and
   the expected reference counts is accepted; near misses (missing `.St`/`.step`/`.run`/`.runWithAbort`,
   wrong kind, public or non-private family name, old `reap` present, `runWithAbort` typed as a CPS
   `Task.Async` value, `withSpawn` or `withSpawnPinned` using `Task.Async.«finally»` or `reap` or
   missing `finallyWith`/`reapMachine.runWithAbort`, or an absent body binding) are rejected; a
   detector-control failure exits `2`.

**Why.** SS1–SS4 pin only user-visible `Process.withSpawn`/`withSpawnPinned` behavior, and
`LeanIn/Net/Process.lean` is outside the census detector scope; without a structural pin a revert to
the CPS `reap` + `Async.«finally»` bracket would stay green while violating C5. MB17 pins the compiled
migration and its `finallyWith` cleanup dispatch.

**Reachability.** `red` at the nominated pre-item revision
`b7cfb40917ef569156ecec3b3e04bf3fdfeef562`.

**Base observation.** At `b7cfb40`, `LeanIn/Net/Process.lean` declares the private CPS `def reap` (the
`Async.Unit` finalizer that awaits the publication join, cancels and awaits the internal task, reads
the slot and throws teardown failure), `withSpawn` and `withSpawnPinned` build `Task.Async.«finally»
(bracketBody …) (reap slot pubCell)`, and no `reapMachine` family exists. The probe elaborates at
`b7cfb40` by environment traversal; its own Then exits `1` with the family absent, the CPS `reap`
present, and `withSpawn`/`withSpawnPinned` referencing `Task.Async.«finally»` with zero
`finallyWith`/`reapMachine.runWithAbort` references. No cut is staged; exit `2` or elaboration failure
is not a valid red.

**Mock/fake shape.** None. Pure compiled-environment inspection under `lake env lean`.

**Focused command.** `nix develop -c bash tests/machine-bracket-contract.sh MB17`.
