# Submitted/select-owner cancel lifecycle contract

The lifecycle contract covers a retained `Submitted` submission, its owner-lane opt-in cancel/withdraw/drain
surface (`Submitted.cancel`/`drain`/`cancelAndDrain`), the owner-lane `selectOwner` wait over submitted and timer
arms, and the teardown delivery of an unconsumed pending read or a parked stop-drain waiter. SCC1–SCC4 pin the
public cancel/withdraw/drain surface, its owner-lane refusals, mailbox/select settlement and select composition
with explicit losing-arm cleanup; SCC5 pins teardown-safe pinned delivery and SCC6 pins stop-drain waiter
delivery.

**Limits and non-claims.** No public lossless-cancelable receive promise is made: a native read already accepted
by the loop cannot be recalled, and an explicit close, stop or withdrawal makes late completion inert only for
the Lean registration it withdraws. Cancellation and withdrawal are opt-in through `Submitted.cancel`/`drain`/
`cancelAndDrain`: a losing or unselected `selectOwner` arm does not cancel a submitted operation automatically,
and callers cancel and drain arms they hold on the owner lane before route return or connection shutdown. No
C-source, weak-memory, FFI or source-level end-to-end IO proof is claimed.
No new compiler form, classifier-recognized name, `Awaitable` instance, awaitability class or `select!` behavior
is added. No fairness or timing claim is stated beyond the list-order tie among already-ready arms and the
first-ready rule. A scenario reaches no external or off-host network service or peer, language model or live
clock — only a same-host `127.0.0.1` loopback TCP peer for its connection — and never uses a watchdog timeout as
its `Then` or as its red.

## Interface boundary

SCC1–SCC6 drive only public operations: `Runtime.withCarrierLoop`, `Runtime.servePinned`,
`Runtime.Executor`/`newMetered`/`startCarriers`/`Carriers.stop`/`Carriers.join`, `Runtime.runVirtual`,
`Runtime.Spawn.spawnCallerLane`, `Runtime.fired`, `Runtime.sharedPush`, `Sched.Executor.stop`/`new`/
`ownerStop`/`workerId`/`ownerToken`/`tryPushPinnedRaw`/`OwnerToken.same`,
`Sched.Executor.foreignMakerRefusalMessage`/`foreignMakerRefusalExitCode`, `Runtime.Hooks`, `Runtime.loopback`,
`Runtime.PinnedConn` (`route`, `readEvent`, `sendAsync`, `liftIO`), `Runtime.connectPinned`,
`Submitted.start`/`take?`/`waiterCount`/`cancel`/`drain`/`cancelAndDrain`,
`SelectArm.submitted`/`.timer`/`.deadline`, `selectOwner`, `OwnerArmRefusal`, `Runtime.HarnessClock`
(`new`/`clock`/`now`/`pending`/`advance`),
`Mpsc.new`/`attachOwner`/`awaitOwner`/`tryOffer`/`tryOfferControl`/`ownerArmed`/`ownerWakeRefusedCount`/
`settleInFlight`/`destroy`, `MpscControl.turn`, `SharedWake.new`/`attach`, `WakeRegistration.close`,
`Task.Cancel.new`, `Task.Task.cancel`, `Task.Item.ofAction`/`ofIndexed`/`sendable`,
`Task.Async.spawn`/`await`/`ofIO`/`currentOwnerLane?`/`push`, public `Task.Ctx.unbound`/record updates and
`Task.Join`/`Task.Async`/`Task.EAsync` cells and gates. No scenario inspects private fields, eliminates the
opaque `Submitted`, or uses a private test hook.

Every scenario drives this boundary through the standalone linked driver in `tests/submitted-cancel-contract.lean`,
built and run by `tests/submitted-cancel-contract.sh`.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/submitted-cancel-contract.sh SCC1
nix develop -c bash tests/submitted-cancel-contract.sh SCC2
nix develop -c bash tests/submitted-cancel-contract.sh SCC3
nix develop -c bash tests/submitted-cancel-contract.sh SCC4
nix develop -c bash tests/submitted-cancel-contract.sh SCC5
nix develop -c bash tests/submitted-cancel-contract.sh SCC6
```

The fixture builds `LeanIn:static`, the core exported archive (`@leanin-core/LeanInCore:static.export`) and the
native archives (`netuv`, `pinned_cell`, `lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`,
`sync_core`), compiles `tests/submitted-cancel-contract.lean` from stdin with `lake env lean --stdin -c` into a
temporary directory, and links it there with `lake env leanc` against the tree's static libraries. It tracks no
executable and adds no Lake target. A same-host loopback Python peer is staged only for the selected scenario's
connection. The selector names the scenario; no argument or an unknown selector is a setup error. The driver
reports observations; every claim is asserted in the shell at its own named assertion. A scenario result that
does not hold fails the selected scenario's `Then` (exit `1`); only a missing, repeated or malformed record or
field, a non-running executable, a failed build or run, a missing peer record or port, a setup failure marker, or
a watchdog expiry is a setup condition (exit `2`).

## Output grammar

The driver writes the baseline header `submitted-cancel-contract driver` and, for the selected scenario, one
record or one setup failure marker, plus SCC5's `scc5|stage|...` and `scc5|ready=...` observation lines. It emits
no stage markers for SCC1–SCC4 or SCC6.

- **Baseline header.** Every valid invocation prints the exact line `submitted-cancel-contract driver` before
  any observation. A run that omits it is a setup error.
- **Record.** Exactly `record:submittedcancel|case=<scenario>|<key>=<value>|...`: one line, fields joined by `|`
  with no trailing `|`, each `<key>` present once in the fixture's documented order, each value nonempty and
  free of `|` and of a newline. The shell selects lines with the exact prefix
  `record:submittedcancel|case=<scenario>|`, excluding `|setupError=` and `|stage=`. Zero records or more than one
  is a setup condition (`2`).
- **Setup failure marker.** Exactly `record:submittedcancel|case=<scenario>|setupError=<text>` when the driver
  could not complete the scenario (for example a caught program or carrier error). It is not a record — no
  `Then` was observed — so the fixture reports setup (`2`) and prints the marker.
- **Parsed fields.** `record_is` checks the exact field names in order with nonempty values; `field` binds one
  key's value only when it is present once and nonempty; `require_nat_field` rejects a non-decimal value in a
  `Nat` field. Every relational assertion binds parsed fields to their own named observations, never token
  presence in concatenated text. A same-run detector-validity control rejects a reordered record, a repeated
  field, a missing field, an empty field value, a repeated/absent/empty field lookup, and a non-decimal Nat
  string.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields or the observed process/peer outcome: a typed result, count, worker index, waiter count, timer pending count or connection state did not hold |
| 2 | a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing baseline header, missing/repeated/malformed record, field absent/repeated/reordered/empty/malformed, non-decimal value in a Nat field, missing peer record or port, setup failure marker, or external watchdog expiry |

The watchdog bounds the invocation only; it neither reads a clock towards any relation nor supplies a `Then`.
The fixture derives `Executor.foreignMakerRefusalMessage` and `Executor.foreignMakerRefusalExitCode` from the
tree under test by evaluating them, never by retyping their text.

## Shared mock shape and determinism

No external or off-host system is reached: no network service or peer beyond a same-host `127.0.0.1` loopback
TCP connection, no language model, no live clock, and no filesystem outside the temporary driver build tree.
SCC5 and SCC6 use one same-host loopback TCP pair on `127.0.0.1` (an ephemeral local Python peer process that
accepts or connects and holds the connection open sending no bytes), fresh metered executors, and explicit
`Task.Join` witness cells and gates. SCC5's loopback peer is started by
the fixture only after the driver announces its bound address; SCC6's peer listens on an ephemeral port and
publishes it before the driver dials. Timer arms use fresh `Runtime.HarnessClock` instances; SCC5, SCC6 and
SCC2's select timer never advance theirs, while SCC4 advances its fresh `HarnessClock` once to fire its
relative timer deterministically. No assertion reads a live clock or elapsed time. Deterministic
synchronization uses explicit public
`Task.Join` gates and witness cells resolved by the child operation before entering the parked select, so no
`Then` depends on a poll, elapsed time or which thread wins a race.
SCC1 episodes A and B, SCC4's three episodes and SCC3's foreign slot run as pure task-layer programs under
`Runtime.runVirtual` on a fresh single-worker executor with a fresh `HarnessClock` and explicit `Task.Join`
gates/witness cells. SCC1 episode C runs on a real one-carrier metered executor with its owner-lane actor and
one same-host loopback peer that accepts, waits for one trigger byte, sends one byte and then waits for EOF.
SCC2 and SCC3 run their owner-lane actor on a fresh two-worker metered executor with carriers
(`Runtime.startCarriers e 2`, `Runtime.Spawn.spawnCallerLane e actor`); SCC2 uses strict
`SharedWake.new e 0` + `SharedWake.attach` + `Mpsc.new 8 8` + `Mpsc.attachOwner` queues and public
`MpscControl.turn` drains; SCC3 uses public `Task.Ctx.unbound`/record updates and `Runtime.fired` with
`Sched.Executor.tryPushPinnedRaw` for the worker-1 wrong-lane path. SCC4 uses a fresh single-worker executor
with `HarnessClock` advances. No assertion reads a live clock or elapsed time.

## Shared base observation (Reachability: new surface) for SCC1–SCC4

The nominated base is `ed7cc1ee598508c60358b662ebe120fd9ebfa516`. All scenarios SCC1–SCC4 classify as `new
surface` at that revision: the intended external boundary (`Submitted.cancel`, `Submitted.drain`,
`Submitted.cancelAndDrain` on the opaque `Submitted` token) is genuinely absent under any name. No pre-fix
assertion red and no reconstructed cut is staged; the approved contract is pinned green on the final bytes. The
base observation is taken from an isolated checkout extracted with

```
git archive ed7cc1ee598508c60358b662ebe120fd9ebfa516 | tar -x -C <fresh temporary directory outside the repository>
```

with the base modules built in that copy (`lake build LeanIn.Runtime.VM LeanIn.Runtime.Net` and
`lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv`), the probe interpreter library linked there
(`cc -shared -fPIC -o base-loader.so .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export
.lake/build/lib/libnetuv.a -luv`), and the same dev-shell `lake env lean` used with
`--load-dynlib=base-loader.so --stdin -c`. It carries two separately named roles on the same detectors:

- **Absence evidence (compile probe).** The probe importing `LeanIn.Runtime.VM` and `LeanIn.Runtime.Net` with
  `#check LeanIn.Runtime.Submitted.cancel`, `.drain` and `.cancelAndDrain` ran as
  `lake env lean --load-dynlib=/tmp/s316-base-ed7cc1e/base-loader.so --stdin -c ProbeAbsence.c
  < ProbeAbsence.lean` and exited `1` with three separate errors:
  `<stdin>:4:7: error(lean.unknownIdentifier): Unknown constant \`LeanIn.Runtime.Submitted.cancel\``,
  `<stdin>:5:7: error(lean.unknownIdentifier): Unknown constant \`LeanIn.Runtime.Submitted.drain\`` and
  `<stdin>:6:7: error(lean.unknownIdentifier): Unknown constant \`LeanIn.Runtime.Submitted.cancelAndDrain\``.
  No declaration with any of those names resolves at the base.
- **Absence evidence (declaration search).** Literal `grep -nE
  'Submitted\.cancel|Submitted\.drain|Submitted\.cancelAndDrain|def cancelAndDrain'` over base
  `LeanIn/Runtime/VM.lean` exited `1` with no matches, and `grep -rnE` with the same pattern over base
  `tests/` also exited `1` with no matches: `0` hits in both.
- **Detector-validity control (same compile probe, separately named).** The same probe, imports and loader on
  the same base checkout ran as `lake env lean --load-dynlib=/tmp/s316-base-ed7cc1e/base-loader.so --stdin -c
  ProbeControl.c < ProbeControl.lean` and exited `0`, resolving existing declarations
  `LeanIn.Runtime.Submitted.start`, `LeanIn.Runtime.Submitted.take?`,
  `LeanIn.Runtime.Submitted.waiterCount`, `LeanIn.Runtime.selectOwner` and
  `LeanIn.Runtime.SelectArm.submitted`. This control is not evidence for the absence role.
- **Detector-validity control (same declaration search, separately named).** The same literal search over the
  base source finds existing anchors in base `LeanIn/Runtime/VM.lean`: `def start` at line `367`, `def take?`
  at line `402`, `def waiterCount` at line `409`, the `SelectArm` constructor `| submitted` at line `463`,
  and `def selectOwner` at line `810`. This control is not evidence for the absence role.
- **Equivalent-exposure check.** No base public operation accepts a `Submitted` token and withdraws or settles
  it under another name: `Task.Task.cancel`/`Task.cancelCore` take a `Task α` handle (cell plus token),
  `Pinned.cancel`/`Pinned.cancelShared` take `PinnedTask`/`PinnedEntry`, `selectOwner` withdraws only its own
  select registrations and consumes a winning submitted arm, `take?` only consumes, and base `Submitted`
  exposes no cancel, drain or drain-like operation.

## SCC1 — Pending op cancellation, withdrawal, first-wins/no-loss and later read

**Actor.** An owner-lane actor on a fresh single-worker executor under `Runtime.runVirtual` for episodes A and
B, plus a real one-carrier metered executor owner-lane actor on a same-host loopback `PinnedConn` for episode C.

**Boundary.** `Submitted.start`/`cancel`/`drain`/`take?`/`waiterCount`, `PinnedConn.readEvent`/`sendAsync`,
`Task.Join.waiterCount`, and public owner-lane observation.

**Given.** A gated `Task.Async Nat` whose body resolves an armed witness before parking on a fresh `Task.Join`
gate, a completed `Task.Async Nat` whose body resolves a completion witness and returns `7`, and a loopback
peer that writes `connected=1`, waits for one trigger byte, writes `triggered=1`, sends one byte `Z`, writes
`sent=1`, then waits for EOF and writes `eof=1`.

**When.** (A) `Submitted.start` starts the gated op; the owner waits for its armed witness and records the gate
waiter count, cancels with `99`, records the cancel worker/token and post-cancel gate waiter count, drains,
repeats cancel `100` and drain, takes once and again, resolves the gate, and records late op runs and slot
waiter count. (B) `Submitted.start` starts the completed op; the owner waits for its completion witness so the
value settles first, cancels with `88`, drains, repeats cancel/drain, takes once and again. (C) The body starts
`Submitted.start (PinnedConn.readEvent pc)`, waits for a read-step witness, cancels with `.error .cancelled`,
drains, takes the cancellation value once, sends one trigger byte with `PinnedConn.sendAsync`, then performs a
fresh direct `PinnedConn.readEvent` and records the readable byte count.

**Then.** The driver record is exactly
`record:submittedcancel|case=SCC1|FailureVoice=none|StartA=ok|GateWaitA=1|CancelA=ok|CancelWorkerA=0|CancelTokenA=yes|GateWaitAfterA=0|DrainA=ok|DrainWorkerA=0|DrainTokenA=yes|RepeatCancelA=ok|RepeatDrainA=ok|Take1A=some:99|Take2A=none|LateOpRunsA=0|SlotWcA=0|CancelB=ok|DrainB=ok|RepeatCancelB=ok|RepeatDrainB=ok|Take1B=some:7|Take2B=none|OpRunsB=1|StartC=ok|WitnessC=yes|EarlyC=no|CancelC=ok|DrainC=ok|Take1C=some:cancelled|Take2C=none|SendC=ok|LaterC=readable:1|RouteC=ok|JoinC=ok`.
The shell asserts every named field and the peer's `connected=1`, `triggered=1`, `sent=1`, `eof=1`.

**Base observation.** `new surface` at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`; see the shared base
observation above. **Mock shape.** Fresh unadvanced `Runtime.HarnessClock`, fresh single-worker executor and
explicit `Task.Join` gates/witnesses for episodes A and B; episode C uses one real carrier, the same-host
`127.0.0.1` loopback peer started by the fixture, and an explicit read-step witness, with no elapsed-time wait.

**Paths and focused command.** Doc `tests/submitted-cancel-contract.md`; fixture
`tests/submitted-cancel-contract.sh`; driver `tests/submitted-cancel-contract.lean`; command
`nix develop -c bash tests/submitted-cancel-contract.sh SCC1`.

## SCC2 — Mailbox owner await and parked selectOwner waiter settlement

**Actor.** A real two-worker metered executor owner-lane actor (`Runtime.Executor.newMetered 256 2`,
`Runtime.startCarriers e 2`, `Runtime.Spawn.spawnCallerLane e actor`) with a fresh `HarnessClock`.

**Boundary.** Strict `SharedWake.new e 0`/`attach`, `Mpsc.new 8 8`/`Mpsc.attachOwner`, `Mpsc.awaitOwner`,
`Mpsc.tryOffer`/`tryOfferControl`, `Mpsc.ownerArmed`/`ownerWakeRefusedCount`, `MpscControl.turn`,
`Submitted.start`/`cancel`/`drain`/`take?`/`waiterCount`, and `selectOwner` over a submitted mailbox arm plus a
timer.

**Given.** Two fresh owner-attached `Mpsc` queues with strict wake registrations, explicit `Task.Join` start
gates, and a fresh `HarnessClock` for the select timer. The scenario does not assert the native Mpsc arm bit
after cancellation; it asserts observable mailbox reuse and preserved items instead.

**When.** (A) `Submitted.start (Mpsc.awaitOwner qA)` is flushed onto the lane and armed; the owner cancels with
`.sealed`, captures worker/token, drains, repeats cancel `.closed`/drain, takes once and again, offers control
`303` and data `404`, turns them out with `MpscControl.turn 4 4 false`, settles in-flight, records
`WakeRefusedA`, offers data `606`, runs a fresh `Mpsc.awaitOwner qA` to observe `work`, and turns out `606`. (B)
`Submitted.start (Mpsc.awaitOwner qB)` is flushed and armed; a spawned select child parks over the submitted arm
(rendering `ready:<OwnerReady>`) and a 50ms timer; the owner records pre-winner waiter/timer/continuation
counts, cancels the slot with `.sealed`, drains, awaits the child winner, records post-winner counts and take,
checks the spent-slot refusal, repeats cancel/drain, records the unchanged continuation count, offers data `505`
and turns it out.

**Then.** The driver record is exactly
`record:submittedcancel|case=SCC2|FailureVoice=none|Join=ok|OwnerWorker=0|OwnerTokenSame=yes|PreArmedA=yes|CancelA=ok|CancelWorkerA=0|CancelTokenA=yes|DrainA=ok|DrainWorkerA=0|DrainTokenA=yes|RepeatCancelA=ok|RepeatDrainA=ok|Take1A=some:sealed|Take2A=none|OfferControlA=accepted|OfferDataA=accepted|TurnControlA=303|TurnDataA=404|TurnPhaseA=open|WakeRefusedA=0|PostAwaitA=work|PostOfferA=accepted|PostTurnA=606|PreArmedB=yes|PreWcB=1|PrePendB=1|PreContB=0|CancelB=ok|DrainB=ok|PostPendB=0|PostWcB=0|WinnerB=ok:ready:sealed|ContB=1|ContWorkerB=0|ContTokenB=yes|TakeB=none|SpentRefusalB=err:spentSubmitted:selectOwner|RepeatCancelB=ok|RepeatDrainB=ok|ContAfterB=1|OfferDataB=accepted|TurnDataB=505`.

**Base observation.** `new surface` at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`; see the shared base
observation above. **Mock shape.** No network or loopback; a fresh `HarnessClock` for the select timer; explicit
`Task.Join` start gate and witness cells; `MpscControl.turn` drains content; no live clock.

**Paths and focused command.** Doc `tests/submitted-cancel-contract.md`; fixture
`tests/submitted-cancel-contract.sh`; driver `tests/submitted-cancel-contract.lean`; command
`nix develop -c bash tests/submitted-cancel-contract.sh SCC2`.

## SCC3 — Typed owner-lane refusals for all three operations

**Actor.** A real two-worker metered executor owner-lane actor (`Runtime.Executor.newMetered 256 2`,
`Runtime.startCarriers e 2`, `Runtime.Spawn.spawnCallerLane e actor`), a separate foreign slot from a fresh
single-worker executor under `Runtime.runVirtual` with a fresh `HarnessClock` (completed value `5`), worker-1
execution through public `Runtime.fired` + `Sched.Executor.tryPushPinnedRaw`, and synthetic contexts built from
public `Task.Ctx.unbound` and public `Ctx` record updates.

**Boundary.** `Submitted.start`/`cancel`/`drain`/`cancelAndDrain`/`take?`/`waiterCount` and the typed
`OwnerArmRefusal` values for all three new operations.

**Given.** A pending synthetic slot on the owner lane, a pending worker-0 slot for the wrong-lane path, the
foreign executor slot completed with `5`, and a fresh unadvanced `HarnessClock`.

**When.** The owner runs `cancel`/`drain`/`cancelAndDrain` in each refusal context against the pending synthetic
slot: an unbound `Ctx`, a context with owner-stop capability but no lane identity, a capability minted for
worker 1 on worker 0, and a context with `ownerWake := none`; then the same three operations on the worker-0
slot from worker 1 through `Runtime.fired`; and on the foreign slot from worker 0. It records the exact values,
waiter counts, pending timer count, a counter of any refused call that returned `ok`, the still-pending take,
owner cleanup of the wrong-lane slot with `77`, the foreign slot's retained value, and an affirmative owner-lane
control on the synthetic slot with `55`.

**Then.** The driver record is exactly
`record:submittedcancel|case=SCC3|FailureVoice=none|Join=ok|OwnerWorker=0|OwnerTokenSame=yes|UnboundCancel=err:noOwnerCapability:Submitted.cancel|UnboundDrain=err:noOwnerCapability:Submitted.drain|UnboundCancelAndDrain=err:noOwnerCapability:Submitted.cancelAndDrain|NoLaneCancel=err:noLaneIdentity:Submitted.cancel|NoLaneDrain=err:noLaneIdentity:Submitted.drain|NoLaneCancelAndDrain=err:noLaneIdentity:Submitted.cancelAndDrain|MismatchCancel=err:ownerCapabilityMismatch:Submitted.cancel:0|MismatchDrain=err:ownerCapabilityMismatch:Submitted.drain:0|MismatchCancelAndDrain=err:ownerCapabilityMismatch:Submitted.cancelAndDrain:0|NoRouteCancel=err:noOwnerRoute:Submitted.cancel|NoRouteDrain=err:noOwnerRoute:Submitted.drain|NoRouteCancelAndDrain=err:noOwnerRoute:Submitted.cancelAndDrain|WrongCancel=err:wrongLane:Submitted.cancel:1:0|WrongDrain=err:wrongLane:Submitted.drain:1:0|WrongCancelAndDrain=err:wrongLane:Submitted.cancelAndDrain:1:0|ForeignCancel=err:foreignSubmitted:Submitted.cancel:0:0|ForeignDrain=err:foreignSubmitted:Submitted.drain:0:0|ForeignCancelAndDrain=err:foreignSubmitted:Submitted.cancelAndDrain:0:0|SynthWc=0|WrongWc=0|ForeignWc=0|RefusalPending=0|RefusalExtraOk=0|SynthTakeBefore=none|WrongOwnerCancel=ok|WrongOwnerDrain=ok|WrongOwnerTake=some:77|ForeignTake=some:5|CtlCancel=ok|CtlDrain=ok|CtlTake=some:55`.

**Base observation.** `new surface` at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`; see the shared base
observation above. **Mock shape.** No network; real owner actor on a two-worker executor; foreign slot on an
isolated `runVirtual` executor; synthetic contexts built from public `Ctx`; explicit `Task.Join` gates; fresh
unadvanced `HarnessClock` with pending checked `0`.

**Paths and focused command.** Doc `tests/submitted-cancel-contract.md`; fixture
`tests/submitted-cancel-contract.sh`; driver `tests/submitted-cancel-contract.lean`; command
`nix develop -c bash tests/submitted-cancel-contract.sh SCC3`.

## SCC4 — `selectOwner` composition plus explicit losing/canceled arm cleanup

**Actor.** A task-layer owner-lane program under `Runtime.runVirtual` on a fresh single-worker executor with a
fresh `HarnessClock`.

**Boundary.** `Submitted.start`/`cancel`/`cancelAndDrain`/`drain`/`take?`/`waiterCount`,
`SelectArm.submitted`/`.timer`/`.deadline`, `selectOwner`, `Task.Task.cancel`, and explicit losing-arm cleanup.

**Given.** Three pending/completed gated ops with armed/completion witnesses, a fresh `HarnessClock`, and
spawned select children whose start gates order the parent's pre-winner observations after arm registration.

**When.** (A) A timer wins over a pending submitted arm beside a future deadline; the parent advances once,
records the timer winner and retired loser counts, then explicitly `cancelAndDrain`s the losing slot with `66`,
records worker/token and gate waiter withdrawal, takes the cancellation value, resolves the op gate, and records
late op runs and continuation count. (B) A completed submitted arm wins a ready select over timer and deadline
arms, is consumed once, then `cancel`/`drain` after the win are inert and the spent-slot refusal is recorded.
(C) A selecting child is canceled with public `Task.Task.cancel child push "cancelled"`; the owner records the
cancelled value, zero continuations and withdrawn waiter/timer counts, then explicitly cancels with `88` and
drains the slot, takes once, resolves the op gate, and records late runs and continuation count.

**Then.** The driver record is exactly
`record:submittedcancel|case=SCC4|FailureVoice=none|aGateWaitBefore=1|aPreWc=1|aPrePend=2|aWinner=ok:timer|aCont=1|aPendPost=0|aWcPost=0|aTakePending=none|aCancelAndDrain=ok|aCleanWorker=0|aCleanTokenSame=yes|aGateWaitAfter=0|aTakeAfterCancel=some:66|aTakeAgain=none|aLateOpRuns=0|aContAfter=1|bWinner=ok:submitted:11|bCont=1|bPendPost=0|bWcPost=0|bTakeAfterWin=none|bCancelAfterWin=ok|bDrainAfterWin=ok|bContAfter=1|bSpentRefusal=err:spentSubmitted:selectOwner|bTakeAfterCancel=none|cGateWaitBefore=1|cPreWc=1|cPrePend=1|cPreCont=0|cCancelValue=cancelled|cCont=0|cPostWc=0|cPostPend=0|cTakePending=none|cCancel=ok|cDrain=ok|cGateWaitAfter=0|cTakeAfter=some:88|cTakeAgain=none|cLateOpRuns=0|cContAfter=0`.

**Base observation.** `new surface` at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`; see the shared base
observation above. **Mock shape.** Fresh single-worker executor under `Runtime.runVirtual`, fresh `HarnessClock`,
explicit `Task.Join` gates and witness cells; no network and no live clock.

**Paths and focused command.** Doc `tests/submitted-cancel-contract.md`; fixture
`tests/submitted-cancel-contract.sh`; driver `tests/submitted-cancel-contract.lean`; command
`nix develop -c bash tests/submitted-cancel-contract.sh SCC4`.

## SCC5 — Shutdown teardown of an unconsumed submitted readEvent does not terminate with the owner-only push refusal

**Actor.** A compiled Lean application caller on `Runtime.withCarrierLoop` and `Runtime.servePinned` with one
same-host loopback peer that holds its connection open and sends nothing, plus a fresh metered one-worker
executor.

**Boundary.** `Runtime.withCarrierLoop`, `Runtime.servePinned`, `PinnedConn.route`, `PinnedConn.readEvent`,
`Submitted.start`, the loop's `shutdownAndFree` teardown, the process exit status and stderr bytes, and the
public `Executor.foreignMakerRefusalMessage`/`Executor.foreignMakerRefusalExitCode` constants.

**Given.** A loop created by `Runtime.withCarrierLoop`, a fresh metered executor, a fresh `Runtime.Hooks`, one
listener bound on `127.0.0.1` port `0` with `count? = some 1`, the announced address, and the loopback peer that
connects and sends nothing.

**When.** The admitted pinned body runs on the connection's owner lane, starts `Submitted.start
(PinnedConn.readEvent pc)` and drops the returned token without consuming it. A same-run read-step witness set
inside the read operation's own step records that the operation's step ran after `Submitted.start` and entered
the native `readEvent` step before the body returns; the witness labels the read-step entry and does not claim
the native read reached an internal armed point. The body then returns, the serving call closes the connection
and returns its route outcome, and `withCarrierLoop` runs `CarrierLoop.shutdownAndFree` on the calling thread.

**Then.** The process exits `0`, its stderr is empty (no `Executor.foreignMakerRefusalMessage`), its observations
show the body ran once, `Submitted.start` returned `ok` with the read operation's step witness fired and the read
did not settle early, the route body and serving call returned `ok`, the with-loop call returned `ok`, and the
loopback peer observed the connection close. The driver record is exactly
`record:submittedcancel|case=SCC5|AnnounceCalls=1|BodyRuns=1|Route=ok|Armed=yes|Early=no|ReadStep=yes|Serve=ok|Loop=ok`.

**Base observation (`red`) at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`.** The existing boundary
(`servePinned`/`withCarrierLoop`/`Submitted.start`/`PinnedConn.readEvent`) exists. On the same fixture at that
revision, the body arms the live owner read and `servePinned` returns `ok`; then `withCarrierLoop`'s
`shutdownAndFree` drains the still-live direct read on the unbound calling thread, `Conn.deliverOn` calls
`pinnedOwnerPush`, and `Executor.pushPinnedOwnerRaw` calls the foreign-maker refusal: the process exits `1`
with stderr exactly `Executor.foreignMakerRefusalMessage` followed by a newline, and prints no final record. The
fixture's `Then` fails at the process exit/no-route-return assertion (exit `1`); the stage lines show the body,
read-step witness, route body and serve result were all reached before teardown.

**Why.** A body that returns after arming a pending owner read must not turn a normal loop teardown into a
process-level refusal; the teardown delivery must be admission-safe and leave no owner-only push from an unbound
or post-drain teardown thread.

```sh
nix develop -c bash tests/submitted-cancel-contract.sh SCC5
```

## SCC6 — Stop-drain delivery serves a parked select waiter over a submitted pending read

**Actor.** A compiled Lean application caller on a fresh metered one-carrier executor (`Runtime.startCarriers e
1`) with one same-host loopback connection, an owner-lane actor spawned through `Runtime.Spawn.spawnCallerLane`,
and a main-thread observer that stops the executor and joins the carriers.

**Boundary.** `Runtime.connectPinned`, `PinnedConn.route`/`PinnedConn.readEvent`, `Submitted.start`/
`Submitted.waiterCount`, `SelectArm.submitted`/`.timer`, `selectOwner`, `Runtime.HarnessClock`,
`Sched.Executor.stop`, `Runtime.Carriers.join`, and public `Task.Join` result and count cells.

**Given.** One loopback connection owned by worker `0`, a fresh `HarnessClock`, a pending submitted
`PinnedConn.readEvent` arm, and a clock whose public `scheduleCancel` wrapper resolves a witness when the select
registers its timer arm.

**When.** The actor starts the submitted read under `Submitted.start`, waits for the read-step witness, spawns a
select child that calls `selectOwner` over the submitted arm and a timer arm, waits for the timer-registration
witness (which orders the parked select after both arm registrations), records the pre-stop observations, signals
the main thread, and parks. The read-step witness is set inside the read operation's own step, so the pre-stop
`PreWitness` record names read-step entry, not an internal native armed point. The main thread then calls
`Sched.Executor.stop e` and `Runtime.Carriers.join carriers`, and reads the public select-result cell,
continuation count and worker, submitted waiter count and pending timer count after the join (no elapsed-time
wait).

**Then.** Before the stop the recorded observations are affirmative: the read-step witness fired (`PreWitness`
`yes`), submitted waiter count `1`, pending timer `1`, zero continuations and an empty result cell. After the stop
and join, the select's result cell holds the stop-settled outcome `ok:closed`, the select continuation ran exactly
once on worker `0`, the submitted waiter count is `0`, the pending timer count is `0`, and `Carriers.join`
returned `ok`. The driver record is exactly
`record:submittedcancel|case=SCC6|PreWitness=yes|PreWc=1|PrePend=1|PreCont=0|PreResult=none|PostResult=ok:closed|PostCont=1|PostWorker=0|PostWc=0|PostPend=0|Join=ok`.

**Base observation (`red`) at `ed7cc1ee598508c60358b662ebe120fd9ebfa516`.** The existing boundary
(`Submitted.start`/`selectOwner`/`Executor.stop`/`Carriers.join`) exists. On the same fixture at that revision,
stop publishes `stopping`, the stop-hook closed item settles the submitted read's cell, and the owner-wake route
built from `tryPushPinnedRaw` refuses onto the closed cell after `stopping` and drops the waiter push. After
`Carriers.join` returns, the select result cell is empty (`PostResult=none`) and the continuation count is `0`
(`PostCont=0`), while the pre-stop affirmatives held. The fixture's `Then` fails on `PostResult` (exit `1`), not
on a timeout; `Carriers.join` returns even though the waiter continuation was lost.

**Why.** A stop is a drain: a waiter over an owner-lane submitted read that the stop section settles must still
be delivered to its owner lane so its continuation runs before the drain ends, rather than being dropped by a
push refused onto the closed cell. The deterministic proxy observes the empty result cell after `join` instead
of waiting for a hang.

```sh
nix develop -c bash tests/submitted-cancel-contract.sh SCC6
```
