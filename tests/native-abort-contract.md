# Native compiled abort source, observer and acceptance case

A compiled generated parent and a suspending generated child with `ε = IO.Error` distinguish an
ordinary typed raise from a native transport abort. On both the ready and the parked paths, the
parent's typed handler runs once on an ordinary raise and never on a native transport abort; the
designated observer sees the scripted recovery result on a raise and the original `IO.Error` abort
reason on an abort; and a registered cleanup with a successful finalizer runs once before settlement
on both paths. The emitted lowering routes a transport failure from the compiled machine's
`LeanIn.Async.Op.Interface` operation to the state's internal `__asyncAbort` destination, distinct
from `CompletionOf.fail`, and generated `spawn`/`spawnAwait` calls inherit the caller's destination.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/native-abort-contract.sh NA1
nix develop -c bash tests/native-abort-contract.sh NA2
nix develop -c bash tests/native-abort-contract.sh NA3
```

Exit status: `0` the selected scenario's Then holds; `1` the selected scenario's own Then does not
hold; `2` a setup error before the assertion (the library or the interpreter loader did not build,
the scratch directory could not be created, the bounded invocation did not finish, or the detector's
own controls do not hold).

The probes are temporary Lean modules written by the fixture into its own `mktemp` scratch directory
outside the tracked tree and removed on exit; no tracked probe file is added. NA1 elaborates its dump
module with `lake env lean` after a setup-only `lake build LeanIn`. NA2 and NA3 use the repository's
static-archive interpreter loader idiom (`tests/pinned-api-contract.sh`): the fixture builds
`LeanIn:static`, `netuv` and `pinned_cell`, links a scratch `lp-loader.so` into the scratch directory,
and runs `lake env lean --load-dynlib=<tmp>/lp-loader.so --run <tmp>/NativeAbortProbe.lean NA<n>`. The
interpreter loader does not run compiled private `initialize` globals, so the fixture's scratch loader
also runs `runtime_initialize_leanin_LeanIn_Task_Basic` when loaded: `Scope.new` mints a `Task.Cancel`
token whose count allocator is that module's private `initialize` cell, and the public `Scope` API must
operate on its real cell. That C initializer is fixture scaffolding under the scratch directory only;
no tracked file is touched. The scripted `LeanIn.Async.Op.Interface`, `Task.Item` push and
`Runtime.Scope` are in-process fakes; no socket, network, live clock, model or child process is
reached, and the watchdog bounds setup only. Each scenario reads the single structured record line its
probe run printed, binds each value to its own named field, and rejects near misses through a detector
exercised inside the same invocation; a detector that does not hold is a setup error (exit `2`), never
the scenario's Then.

## Scenarios

### NA1 — emitted lowering distinguishes the internal abort destination from `CompletionOf.fail` and wires inherited spawn destinations

**Actor.** A temporary Lean client module written by the shell fixture into its own `mktemp` scratch
directory, elaborated with `lake env lean`; the shell fixture `tests/native-abort-contract.sh` is the
observer.

**Boundary.** One invocation of `nix develop -c bash tests/native-abort-contract.sh NA1`: build
`LeanIn` (setup-only, bounded; timeout or failure exits `2`), write the dump module under `$tmp`,
elaborate it with `lake env lean`, parse the `#print` dump, and assert the structural relations. No
tracked Lean file is added; no socket, clock, network, model or external system is reached.

**Given.** The temporary module declares, with `ε = IO.Error`:
- `nbOpSend` — `async def (c : LeanIn.Async.Op.Interface) : Unit := do let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c "send".toUTF8); match r with | .ok () => return () | .error e => throw e`;
- `nbOpRead` — `async def (c : LeanIn.Async.Op.Interface) : Unit := do let r : LeanIn.Async.Op.ReadResult := await (LeanIn.Async.Op.read c (0 : Std.Time.Millisecond.Offset) (1 : UInt64)); match r with | none => return () | some (.ok _) => return () | some (.error e) => throw e`;
- `nbOpSendAll` — `async def (c : LeanIn.Async.Op.Interface) : Unit := do let r : Except IO.Error Unit := await (LeanIn.Async.Op.sendAll c #["a".toUTF8]); match r with | .ok () => return () | .error e => throw e`;
- `nbTypedThrow` — `async def (u : Unit) : Unit := do try throw (IO.userError "typed") catch e => let _observed := e; return ()` as the typed-route control;
- `nbChild (c : LeanIn.Async.Op.Interface) : Unit := do let r : Except IO.Error Unit := await (LeanIn.Async.Op.send c "child".toUTF8); match r with | .ok () => throw (IO.userError "child-raise") | .error e => throw e`;
- `nbParent (c : LeanIn.Async.Op.Interface) (push : LeanIn.Task.Item → BaseIO Unit) : String := do try let x : Unit := await (nbChild.spawnAwait push c); return "recovered" catch _ => return "recovered"`;
- `nbSpawnParent (c : LeanIn.Async.Op.Interface) (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do let cell := await (nbChild.spawn push c); let _r := await (LeanIn.Runtime.RawCell.await cell); return ()` — the adjacent single-use spawn+join collapsed by the immediate-collapse rule;
- `nbSpawnDelayedParent (c : LeanIn.Async.Op.Interface) (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do let cell := await (nbChild.spawn push c); let _marker := 0; let _r := await (LeanIn.Runtime.RawCell.await cell); return ()` — the non-adjacent single-use spawn+join with an intervening pure statement between spawn and join, which stays on the cell path.

The dump module `#print`s declarations existing at the nominated base (`St`, `step`, `run`,
`runWithAbort`, `spawn`, `spawnAwait`, `CompletionOf`), plus the with-abort spawn runners when the
environment declares them, so it elaborates at the nominated base and prints the base structure as
well as the current structure.

**When.** The fixture elaborates the temporary module and parses the generated declarations.

**Then.**
1. `nbOpSend.step`'s state-0 body calls `LeanIn.Async.Op.send` with a continuation whose `.error e`
   branch applies the state's `__asyncAbort` to `e`; that error branch does not call
   `__asyncDone.fail` and does not jump to a catch state; its `.ok ()` branch continues through the
   generated continuation with the `Except` value preserved. `nbOpRead.step`'s `some (.error e)`
   branch applies `__asyncAbort`, while `none` and `some (.ok …)` continue; `nbOpSendAll.step` has
   the same `.error` → `__asyncAbort` / `.ok` continuation relation.
2. `nbTypedThrow.step`'s `throw` jumps to the catch entry state carrying the error rather than
   applying `__asyncAbort` or calling `__asyncDone.fail` directly; an uncaught typed throw state
   (the child continuation's `.ok ()` arm) delivers `__asyncDone.fail`, not `__asyncAbort`,
   confirming the two channels remain distinct.
3. `nbParent.step`'s state-0 body invokes `nbChild.spawnAwaitWithAbort` (not public
   `nbChild.spawnAwait`) with the connection, the hidden local, the completion record, and the parent
   state's `__asyncAbort` as the final argument. The adjacent single-use `nbSpawnParent.step` invokes
   `nbChild.spawnAwaitWithAbort` with five call arguments (the connection, the hidden local, the
   completion record and the caller's `__asyncAbort` last), with no `nbChild.spawnWithAbort`, no bare
   `nbChild.spawn` and no `AbortDestination.unscoped` in that step. The non-adjacent
   `nbSpawnDelayedParent.step` invokes `nbChild.spawnWithAbort` with four call arguments (the
   connection, the hidden local, and the caller's `__asyncAbort` last), with no
   `nbChild.spawnAwaitWithAbort`, no bare `nbChild.spawn`, no `AbortDestination.unscoped`, and awaits
   the cell handle later in its step.
4. Generated `nbChild.spawnWithAbort` and `nbChild.spawnAwaitWithAbort` each take the hidden
   `(__asyncLocal : LeanIn.Task.Local)` after the connection and a final
   `(__asyncAbort : LeanIn.Async.AbortDestination)` parameter, and start the child through
   `nbChild.runWithAbort` with the hidden local and that abort destination; `nbChild.runWithAbort`
   takes the hidden local after the connection and carries the destination into state 0. Public
   `nbChild.spawn`/`nbChild.spawnAwait` keep their base signatures without an `AbortDestination`
   parameter and delegate to the with-abort variants with an empty `{ }` local after the connection
   and `LeanIn.Async.AbortDestination.unscoped`; public `nbChild.run` still seeds the empty local and
   `AbortDestination.unscoped`.
The dump detector rejects near misses by its own self-controls (missing/renamed `__asyncAbort`
application, error arm calling `__asyncDone.fail` or jumping to catch, public or adjacent
`spawnAwait` instead of `spawnAwaitWithAbort`, the old adjacent `spawnWithAbort` lowering, missing
adjacent or non-adjacent caller abort arguments, unscoped destinations, a non-adjacent wrong runner
or missing later cell await, public spawn/spawnAwait signature changed, with-abort variant not
through `runWithAbort`); detector-control failure is setup exit `2`.

**Why.** A transport failure from the compiled `Op` interface must reach the internal abort
destination without being caught as an ordinary typed failure, and compiled `spawn`/`spawnAwait`
calls must inherit the caller's destination so a child's abort reaches the parent observer when
suspension is involved.

**Reachability: `red`.** **Base observation at `d4c444a5146009633c4a577b19751f73612a0083`.** The
base tree already offers the intended external boundary under existing names:
`LeanIn.Async.Op.Interface`/`Op.read`/`Op.send`/`Op.sendAll`, generated
`run`/`runWithAbort`/`spawn`/`spawnAwait`, `CompletionOf`, `AbortDestination`,
`AbortDestination.unscoped`, and `async def` lowering. The temporary module elaborates and `#print`s
base `St`/`step`/`run`/`runWithAbort`/`spawn`/`spawnAwait`/`CompletionOf`; the `Then` fails at its
own structural assertion because base generated `Op.*` steps pass the resume callback directly with
no `__asyncAbort` application, and base parent steps target public `spawnAwait`/`spawn` (which seed
`AbortDestination.unscoped`) rather than with-abort variants. **Expected failure (red).** Exit `1`,
fixture diagnostic naming the first missing relation (`__asyncAbort` application in an `Op` error
arm and/or `spawnWithAbort`/`spawnAwaitWithAbort` call carrying the caller's `__asyncAbort`); no
`new surface` or `boundary-hang` classification applies because the boundary exists at base.

**Mock/fake shape.** Elaboration-time `#print` dump from a temporary module under the fixture
scratch directory; no runtime effects, network, clock, model or external service; `LeanIn` build is
setup-only under the bounded watchdog.

**Focused command.** `nix develop -c bash tests/native-abort-contract.sh NA1`

### NA2 — ready path ordinary raise versus native transport abort (handler, observer, cleanup)

**Actor.** The compiled generated parent `nbParent` and suspending child `nbChild` with
`ε = IO.Error`, exercised by a temporary Lean probe module staged by `tests/native-abort-contract.sh`
in its scratch directory and run in-process through the static-loader
`lake env lean --load-dynlib=… --run` idiom; the shell fixture is the observer.

**Boundary.** One invocation of `nix develop -c bash tests/native-abort-contract.sh NA2`: build
`LeanIn:static`, `netuv`, `pinned_cell` and the interpreter loader (setup-only, bounded;
failure/timeout exits `2`), write the probe module under `$tmp`, run it with the scenario argument,
and read one `nativeabort|case=NA2|…` record line; assert each relation from its named field. No
network, live clock, model or external system is reached; the watchdog is setup-only.

**Given.** The probe module declares `nbParent`, `nbChild`, a recorder, and a scripted in-process
`LeanIn.Async.Op.Interface` whose `sendFn` implements the ready behavior; `readFn`/`sendAllFn`/
`closeFn` are inert and never reached; a scripted `push : Task.Item → BaseIO Unit` stores the single
queued spawned item; a fresh `Runtime.Scope` and observer callbacks; `nbParent` registers a
successful cleanup via bare `Runtime.Scope.onExit scope (…)` before awaiting `nbChild.spawnAwait`;
its typed `try … catch e =>` records one handler event and returns the fixed scripted recovery
`"scripted-recovery"`; `nbChild` awaits `LeanIn.Async.Op.send c payloadBytes`, on `.ok ()` throws the
shared `payload : IO.Error` (`IO.Error.userError "native-abort-payload"`) and on `.error e` throws
`e`. The observer installs `done`, `fail`, and the `AbortDestination` callback, each calling
`Scope.exit scope` then recording the observed outcome and a settlement marker; cleanup registration
records a cleanup event. Ready `sendFn`: the raise arm invokes `resume (.ok ())` synchronously and
the abort arm invokes `resume (.error payload)` synchronously; no resume is stored.

**When.** The probe runs the same parent/child twice with the same payload: first the ordinary-raise
arm (scripted `.ok ()`), then the native-abort arm (scripted `.error payload`). In each arm it calls
generated `nbParent.runWithAbort` with the observer completion/destination, fires the single queued
child item through the public `Task.Item.fire`, and records the observations.

**Then.** The single record binds fields for both arms and the fixture asserts:
- ordinary raise: parent handler event count is exactly `1`; observer outcome is `done` carrying the
  scripted recovery result `"scripted-recovery"` (not a failure or abort); the caught handler payload
  is the shared payload; cleanup event count is exactly `1` and its event precedes the observer's
  settlement event; no abort destination call.
- native transport abort: parent handler event count is exactly `0`; observer outcome is `aborted`
  carrying the original `IO.Error` reason equal to the shared payload (not `done`, not `failed`); no
  `CompletionOf.fail` or `done` call; cleanup event count is exactly `1` and precedes settlement.
- the ready path stored no parked resume in either arm; both arms ran the same generated parent/child
  and same payload (bound from named record fields, not token presence). The detector has
  self-controls accepting a well-formed record and rejecting near misses (handler=1 on abort,
  handler=0 on raise, recovery on abort, abort reason on raise, cleanup=0/2, cleanup after
  settlement, missing/repeated/reordered/empty fields) and an affirmative control showing both
  expected outcome tags are found in the same run; detector-control failure is setup exit `2`.

**Why.** The outcome requires the typed handler to run once on ordinary raise and never on native
transport abort, the designated observer to see the scripted recovery result versus the original
abort reason, and registered cleanup with a successful finalizer to run once before settlement on the
ready path.

**Reachability: `red`.** **Base observation at `d4c444a5146009633c4a577b19751f73612a0083`.** The
probe elaborates and runs against the existing base surfaces (`Op.Interface`, generated
`runWithAbort`/`spawnAwait`, `CompletionOf`, `AbortDestination`, `Scope`). In the abort arm, base
lowering passes `Op.send`'s `.error payload` to the child continuation (source `.error e => throw e`),
the child throws into the parent's typed handler, and base `spawnAwait` starts the child through
public `run` with `AbortDestination.unscoped`; so the handler count is `1` (expected `0`) and the
observer records the recovery/done outcome rather than `aborted` with the original reason. **Expected
failure (red).** Exit `1`, the fixture's own Then diagnostic naming the abort arm's
handler-count/outcome mismatch; the raise arm's observations and cleanup order are already reachable
at base (they are the in-scenario affirmative controls).

**Mock/fake shape.** In-process scripted `Op.Interface`, scripted `push` storing one `Task.Item`,
fresh `Runtime.Scope`, recorder refs, temporary Lean probe run through the static loader; no external
system, network, live clock or model; watchdog bounds setup only.

**Focused command.** `nix develop -c bash tests/native-abort-contract.sh NA2`

### NA3 — parked path ordinary raise versus native transport abort (handler, observer, cleanup)

**Actor.** The same compiled generated parent and suspending child with `ε = IO.Error` and temporary
Lean probe, driven for the parked path; `tests/native-abort-contract.sh` is the observer.

**Boundary.** One invocation of `nix develop -c bash tests/native-abort-contract.sh NA3`: same
setup/build and scratch probe execution as NA2; read one `nativeabort|case=NA3|…` record line and
assert each named-field relation. No network, live clock, model or external system; watchdog
setup-only.

**Given.** Same parent/child, shared payload, recorder, `Runtime.Scope` cleanup registration and
observer callbacks as NA2. Parked `sendFn` stores its single
`resume : Except IO.Error Unit → IO Unit` in a mutex-protected slot and returns without resuming; the
driver reads the slot only after the fired child step returns. The driver asserts the parked slot is
present before release and absent after release, and that no second resume was stored. After firing
the queued child item, the driver releases the stored resume with `.ok ()` for the ordinary-raise arm
or `.error payload` for the native-abort arm.

**When.** The same probe runs the ordinary-raise arm then the native-abort arm, each with the parked
scripted interface: `runWithAbort` starts the child via `spawnAwait`, the driver fires the queued
item (child parks in `Op.send`), then releases the stored resume with the scripted result, and
records the observations.

**Then.** The record and detector assert the same relations as NA2 on the parked path:
- ordinary raise: handler count exactly `1`; observer `done` with `"scripted-recovery"`; the caught
  handler payload is the shared payload; cleanup count exactly `1` before observer settlement; parked
  slot was present before release, absent after release, stored once, and read once.
- native transport abort: handler count exactly `0`; observer `aborted` with the original shared
  `IO.Error` reason; no `CompletionOf.fail` or `done` call; cleanup count exactly `1` before
  settlement; parked slot was present before release, absent after release, stored once, and read
  once.
- no assertion depends on elapsed time; the parked readiness is the stored slot after the fired child
  step returns, and at most one operation is in flight. Detector self-controls (well-formed accepted;
  near misses rejected as in NA2, plus parked slot missing/released before child fire/read twice) and
  affirmative controls in the same run; detector-control failure is setup exit `2`.

**Why.** A transport abort that lands after the child suspended must still bypass the parent's typed
handler, reach the inherited destination with the original reason on the child's resumed state, and
run the registered cleanup exactly once before settlement, matching the ready path.

**Reachability: `red`.** **Base observation at `d4c444a5146009633c4a577b19751f73612a0083`.** Same
base boundary as NA2: the probe elaborates and runs; after the child parks and the driver releases
the stored resume with `.error payload`, base lowering delivers that `.error` to the child
continuation, which throws into the parent's typed handler (handler count `1`, observer
recovery/done) instead of invoking the inherited abort destination. **Expected failure (red).** Exit
`1`, the fixture's own Then diagnostic naming the parked abort arm's handler-count/outcome mismatch;
the parked raise arm and cleanup ordering are in-scenario affirmative controls.

**Mock/fake shape.** Same in-process probe; `sendFn` stores a single continuation in a mutex/ref
slot; scripted `push` stores one `Task.Item` fired through public `Task.Item.fire`; no timing,
network, clock or external system; setup watchdog only.

**Focused command.** `nix develop -c bash tests/native-abort-contract.sh NA3`
