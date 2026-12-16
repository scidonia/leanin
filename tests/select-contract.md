# The native heterogeneous select contract

`LeanIn.Runtime.select` is a native first-ready select over heterogeneous completion-cell arms and one-shot
timer arms mapped into a common result type. A `SelectArm` is either a `Task.Join` completion cell with a
mapping from its value to the result, or a `Clock` timer with a delay and the value it produces on fire. The
select spawns no child task per arm: it registers one shared first-wins claim, takes the first ready arm, and
withdraws every losing cell waiter entry and every losing timer wheel entry synchronously before the winning
continuation runs. Among cell arms already resolved at the call, list order wins; while waiting, the first
completion to claim wins, and a timer arm becomes ready only when its executor-delivered fire runs. The select
withdraws only its own registrations: it does not cancel a cell producer, and a losing cell's later value stays
available through `Join.value?` and another awaiter. Cancelling the selecting task withdraws all its cell
waiters and timers and runs no continuation. `LeanIn.Task.Join.waiterCount` is the read-only public observable
of the waiter entries currently registered on a cell. Existing `Task.select`, `select!`, `selectRaw`,
`timerRaw`, `deadlineCell` and the `LeanIn/Async.lean` classifier names are unchanged.

This page pins five public-boundary scenarios over the `controls --select-contract <scenario>` record mode:
SL1 — three-arm heterogeneous select binds the winning arm's mapped value; SL2 — timer-as-effect fires as
winner and retires synchronously as loser; SL3 — atomic loser-waiter retirement and cancellation withdrawal;
SL4 — homogeneous select-cancels-nothing remains unchanged and the new select cancels no producer; and SL5 —
a `ParkedLane` step runs the three-arm select and reaps idle arms.

## Interface boundary

The public surface under test is:

```lean
namespace LeanIn.Runtime
inductive SelectArm (ρ : Type) where
  | cell {α : Type} (cell : Task.Join α) (onValue : α → ρ)
  | timer (clock : Clock) (delay : Std.Time.Millisecond.Offset) (onFire : ρ)

def select {ρ : Type} (arm : SelectArm ρ) (arms : List (SelectArm ρ)) : Task.Async ρ
end

namespace LeanIn.Task
def Join.waiterCount {α : Type} (j : Join α) : IO Nat
end
```

Every scenario drives this boundary through the public `controls` executable's
`--select-contract <scenario>` mode. The control uses only public operations: `Runtime.select`, the
`SelectArm` constructors, `Task.Join.new`, `Join.resolved`, `Join.value?`, `Join.resolve`, `Join.resolveFirst`,
`Join.waiterCount`, `Join.onReady`, `Task.Async.spawn`/`await`/`ofIO`, `Task.Task.cancel`/`Task.Cancel`, `Task.select`,
`Task.EAsync.ofAsync`, `Runtime.HarnessClock.*`, and `Runtime.ParkedLane.*` (`Home.new`, `Home.offer`,
`Ticket.await`, `attach`, `Lane.awaitExit`, `Step.exit`, `Step.continue`). No scenario reads private fields, uses
`casesOn`/`recOn` on an opaque type, or depends on a test-only seam in the library. SL5 uses the public
two-worker metered executor (`Runtime.Executor.newMetered`, `Runtime.startCarriersFrom`, `Runtime.runFresh`)
and places its controller actor on worker 1's pinned lane through the same public executor primitive the
parked-lane controls use.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/select-contract.sh SL1
nix develop -c bash tests/select-contract.sh SL2
nix develop -c bash tests/select-contract.sh SL3
nix develop -c bash tests/select-contract.sh SL4
nix develop -c bash tests/select-contract.sh SL5
```

The fixture builds the `controls` executable as setup (`lake build controls`) and runs
`lake exe controls --select-contract <scenario>` under an external watchdog. The selector names the scenario;
no argument or an unknown selector is a setup error. The control reports observations: once it has produced
its scenario record it exits successfully, and every claim about those observations is asserted in the shell
at its own named assertion. An outcome that does not hold therefore fails the selected scenario's `Then`
(exit `1`); only a missing, repeated or malformed record or field, a non-running executable, a failed build
or run, or a watchdog expiry is a setup condition (exit `2`).

## Output grammar

The control writes the baseline header and, for the selected scenario, one record or one setup failure marker.
It emits no stage markers.

- **Baseline header.** Every invocation prints the exact line `controls for the bridge axioms` before any
  observation. A run that omits it did not reach the control mode and is a setup error.
- **Record.** Exactly `record:selectcontract|case=<scenario>|<key>=<value>|...`: one line, fields joined by
  `|` with no trailing `|`, each `<key>` present exactly once, and each value free of `|` and of a newline
  (setup error text replaces `|` with `/` and a newline with a space). It is printed only after every
  observation it names has been taken. It is the only line the driver selects: the line carrying
  `record:selectcontract|case=<scenario>|`, with defensive filters for `|setupError=` and `|stage=`. Zero
  records, or more than one, is a setup condition (`2`), never a `Then` that failed or held.
- **Setup failure marker.** Exactly `record:selectcontract|case=<scenario>|setupError=<text>` when the
  control could not complete the scenario (for example a caught program error or a carrier join error). It is
  not a record — no `Then` was observed — so the driver reports setup (`2`) and prints the marker, never a red
  or a pass. The marker shares the record prefix, so the driver detects it before selecting a record and also
  excludes it from the record lines.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields: a tag, value, waiter count, timer pending count, continuation count, ticket, exit text or relation did not equal its expected value |
| 2 | a setup condition before the assertion: the target did not build or run, the baseline header or record is missing, repeated or malformed, a field is absent, repeated, empty or not a decimal count where one is defined, the selector is unknown, or the external watchdog expired |

Exit `2` is never a check result: the run did not reach the assertion. The watchdog bounds the invocation only;
it neither reads a clock towards any relation nor supplies a `Then`.

## Shared base observation (Reachability: new surface)

The base revision is `b5d23e7d5781085198bfaa452b1230e7310e7d54`. The intended external boundary above is
genuinely absent at that base under any name. The base observation was taken from an isolated checkout
extracted with
`git archive b5d23e7d5781085198bfaa452b1230e7310e7d54 | tar -x -C <fresh temporary directory outside the repository>`,
with the base modules' own interpreter loader built in that copy for the compile probe. It carries two
separately named roles on the same detector:

- **Absence evidence (compile probe).** In the isolated base checkout, a probe importing
  `LeanIn.Runtime.VM` and `LeanIn.Task.Basic` and checking `LeanIn.Runtime.SelectArm`,
  `LeanIn.Runtime.select` and `LeanIn.Task.Join.waiterCount` exits `1` and reports
  `Unknown identifier`/`Unknown constant` for each of the three names. No declaration with those names
  resolves at that base.
- **Absence evidence (declaration search).** Over the base `LeanIn/Runtime/VM.lean` and
  `LeanIn/Task/Basic.lean`, literal searches for `SelectArm`, `LeanIn.Runtime.select`, `def select` in
  `Runtime/VM.lean`, `waiterCount`, and `Join.waiterCount` return `0` hits. Over base
  `LeanIn/Test/Control.lean`, searches for `--select-contract` and `selectcontract` return `0` hits.
- **Detector-validity control (same compile probe, separately named).** The same probe and import path on the
  same base run resolve existing declarations with exit `0`: `#check LeanIn.Runtime.selectRaw`,
  `#check LeanIn.Runtime.timerRaw`, `#check LeanIn.Task.Join.onReady`, `#check LeanIn.Task.Join.value?`, and
  `#check LeanIn.Task.select`. This control is not evidence for the absence role.
- **Detector-validity control (same declaration search, separately named).** The same literal declaration
  search over the base source finds `def selectRaw` at `LeanIn/Runtime/VM.lean:142`, `def timerRaw` at
  `LeanIn/Runtime/VM.lean:171`, `def deadlineCell` at `LeanIn/Runtime/VM.lean:204`, `def Join.onReady` at
  `LeanIn/Task/Basic.lean:1623`, `def Join.value?` at `LeanIn/Task/Basic.lean:1841`, and the homogeneous
  `def select` at `LeanIn/Task/Basic.lean:2062`. It also finds existing control modes
  `--transport-slot-contract` and `--parked-lane` in base `LeanIn/Test/Control.lean`. This control is not
  evidence for the absence role.
- **Equivalent-exposure check.** No base public boundary exposes the intended outcome under another name:
  `LeanIn.Task.select` is homogeneous over `Task α` handles, returns `(Nat × α)`, and leaves every loser
  registered and awaitable; `select!` is a macro that spawns branches through `Async.spawn` and calls
  `Task.select`, cancelling nothing; `LeanIn.Runtime.selectRaw` races exactly two `RawCell`s of one type and
  leaves the loser's waiter registered; `LeanIn.Runtime.timerRaw` only resolves a supplied `RawCell` at a
  deadline and returns its retirement action; `LeanIn.Runtime.deadlineCell` races a body completion against a
  deadline into an `Option` cell and does not withdraw arbitrary losing cell waiters or expose a timer as a
  select arm; `LeanIn.Runtime.Leaf.race` races task handles and cancels tasks, not cell/timer arms;
  `LeanIn.Task.Join.onReady` has no count accessor and no explicit synchronous arm withdrawal. No base verb
  combines heterogeneous completion cells, timer-as-effect, atomic synchronous loser retirement, and a
  read-only retained-waiter observable. No reconstructed cut is used; the scenarios above are asserted
  directly against the public boundary.

## Shared mock shape

No external system is reached: no network service, socket, language model, live clock, real sleep or
filesystem outside the control's own in-process state. Every scenario uses a fresh `Runtime.HarnessClock` and
`HarnessClock.clock`; timer arms are exercised only through explicit `HarnessClock.advance`. SL1–SL4 run
through `Runtime.runVirtual` on a fresh single-carrier `Sched.Executor.new LeanIn.Task.Item 256 1`. SL5 runs
on a fresh two-worker metered executor `Runtime.Executor.newMetered 256 2` with worker-1 carriers started by
`Runtime.startCarriersFrom e 1 1`; the owner program runs through `Runtime.runFresh` on worker 0's lane and
the controller actor is placed on worker 1's pinned lane. Cells are public `Task.Join` cells resolved
explicitly by the program or controller; deterministic synchronization gates are explicit resolved `Join`
cells; SL5's parked fence is a bounded poll of public `HarnessClock.pending` and `Join.waiterCount` (at most
2,000,000 rounds), and its bound turns a stall into a setup error rather than a `Then`. No assertion depends
on elapsed time. Every scenario carries an affirmative control in the same run: pre-winner waiter counts `1`
and timer pending `1` while a select is parked, and a cell's `Join.value? = none` before resolution with its
exact payload after resolution. The absence and bound assertions (waiter count `0`, timer pending `0`, no
second continuation, no late fire) therefore have same-run positive readings as their control.

## SL1 — three-arm heterogeneous select binds the winning arm's mapped value

**Actor.** A public Task/Async program driven by the `controls` executable under `Runtime.runVirtual` with a
fresh `HarnessClock` and one carrier.

**Boundary.** Public `LeanIn.Runtime.SelectArm` (`.cell`, `.timer`) and `LeanIn.Runtime.select`, observed
through `controls --select-contract SL1`.

**Given.** A `Task.Join ByteArray` read cell, a `Task.Join Nat` wake cell, a fresh `HarnessClock` and `Clock`,
and a result inductive with `.read ByteArray`, `.wake Nat`, `.idle`; each arm maps its own value type into
that common result. A fresh `Join Unit` gate is resolved immediately before the child enters select so the
parent observes the parked checkpoint deterministically. The control's only tasks are the program and the
child driver; select spawns no per-arm child task.

**When.** (a) A select with a pre-resolved wake cell (`7`), an unresolved read cell and a timer arm at a
future harness offset; (b) a three-arm select parked with all arms pending, then the parent resolves the wake
cell with `42`; (c) a three-arm select whose read and wake cells are pending and whose timer arm is armed,
then the parent advances the harness clock.

**Then.** Exactly one `record:selectcontract|case=SL1|...` record exists, its fields are exactly the named
SL1 fields in order, and every clause holds from its parsed named fields:

- Already-ready later wake arm wins with its mapped value: `readyTag=wake`, `readyValue=7`; the earlier read
  registration is retired and no timer wheel entry remains: `readyReadWaiters=0`, `readyPending=0`.
- Parked select: the affirmative pre-winner reading is `parkedPreReadWaiters=1`,
  `parkedPreWakeWaiters=1`, `parkedPrePending=1`; after wake resolution the continuation checkpoint reads
  `parkedTag=wake`, `parkedValue=42`, `parkedReadWaiters=0`, `parkedWakeWaiters=0`, `parkedPending=0`.
- Timer winner: the affirmative pre-winner reading is `timerPreReadWaiters=1`,
  `timerPreWakeWaiters=1`, `timerPrePending=1`; `timerAdvance=yes`; the select returns the timer's own value
  `timerTag=idle`, `timerValue=idle`; at its continuation checkpoint `timerReadWaiters=0`,
  `timerWakeWaiters=0`, `timerPending=0`.

The winning tag and value are parsed as separate fields and bound to the resolved cell's own value and type.

**Why.** The caller needs heterogeneous arms of different payload types mapped into one result, with the
first-ready arm's own value preserved and its losing registrations already retired when the continuation runs.

**Base observation.** New surface at base `b5d23e7d`; see the shared base observation above.

## SL2 — timer-as-effect fires as winner and retires synchronously as loser

**Actor.** The same public program and harness actor as SL1.

**Boundary.** Public `SelectArm.timer` and `Runtime.select` with `HarnessClock`, observed through
`controls --select-contract SL2`.

**Given.** A fresh `HarnessClock`; a `Task.Join Nat` cell; a timer arm with delay `5` virtual milliseconds
and value `.idle`; a child select parked behind a deterministic `Join Unit` gate; control references
recording observations at the continuation checkpoint immediately after `select` returns. The select's
result type is `.cell Nat`, `.read Nat`, `.wake Nat` or `.idle`.

**When.** (a) Park the timer-winner select, checkpoint `HarnessClock.pending` and the cell's `waiterCount`
while parked, then call `HarnessClock.advance`; (b) start a fresh select with an unresolved cell and a pending
timer, checkpoint pending `1`, then resolve the cell so the cell wins; after the continuation checkpoint,
call `HarnessClock.advance` and sample whether an idle-timer continuation ran.

**Then.** Exactly one `record:selectcontract|case=SL2|...` record exists, its fields are exactly the named
SL2 fields in order, and every clause holds:

- Timer winner: before advance the affirmative controls hold: `timerPrePending=1`, `timerPreCellWaiters=1`;
  `timerAdvance=yes` returns true and the select returns the timer's own value `timerTag=idle`,
  `timerValue=idle`; at the continuation checkpoint the cell waiter count is `timerPostCellWaiters=0` and
  `timerPostPending=0`, and after the advance `timerPostAdvancePending=0`.
- Cell winner: the affirmative pre-winner reading is `cellPrePending=1`, `cellPreCellWaiters=1`; the cell
  value wins: `cellTag=cell`, `cellValue=11`; at the continuation checkpoint
  `cellPostCellWaiters=0` and `cellPostPending=0` (the losing wheel entry was retired synchronously before the
  continuation); a subsequent `HarnessClock.advance` returns `cellLateAdvance=no`, the idle-arm continuation
  count stays `cellIdleContinuations=0` (no late fire), and `cellLatePending=0`.

**Why.** A timer arm's loser must not linger on the wheel or fire after the winner continuation, and its
winner must deliver the timer arm's mapped value when the harness advances.

**Base observation.** New surface at base `b5d23e7d`; see the shared base observation above.

## SL3 — atomic loser-waiter retirement at winner selection is observable without private state

**Actor.** The same public program and harness actor, with two `Task.Join` cell arms and a timer arm.

**Boundary.** Public `Runtime.select`, `Task.Join.waiterCount`, `Join.value?`, `Task.Task.cancel`/`Task.Cancel`,
observed through `controls --select-contract SL3`.

**Given.** Two unresolved `Task.Join Nat` cells (read and wake) mapped to `.read`/`.wake`, an armed timer arm
with value `.idle`, a child select parked behind a deterministic gate, and references recording waiter counts
and timer pending at the continuation checkpoint.

**When.** (a) Park the three-arm select; take the pre-winner checkpoint; resolve the read cell with `17`;
after the child continuation checkpoint, resolve the wake cell with `23`. (b) Park a fresh select on the same
kind of arms; checkpoint, then cancel the spawned selecting task via public `Task.Task.cancel`; await the
child to settlement and take the post-cancel checkpoint.

**Then.** Exactly one `record:selectcontract|case=SL3|...` record exists, its fields are exactly the named
SL3 fields in order, and every clause holds:

- Read winner: the affirmative pre-winner checkpoint records `readWinPreReadWaiters=1`,
  `readWinPreWakeWaiters=1`, `readWinPrePending=1`; the select returns `readWinTag=read`, `readWinValue=17`;
  the continuation-entry checkpoint records `readWinReadWaiters=0`, `readWinWakeWaiters=0`,
  `readWinPending=0` (both waiters and the timer retired before/at continuation); the total selector
  continuation count is `readWinContinuations=1` even after the later wake resolution; and the losing wake
  cell retains its value: `readWinWakeValue=some:23` (the producer was not cancelled).
- Cancellation: the affirmative pre-cancel checkpoint records `cancelPreReadWaiters=1`,
  `cancelPreWakeWaiters=1`, `cancelPrePending=1`; cancellation runs no continuation
  (`cancelContinuations=0`); after settlement both cell waiter counts and the timer pending count are `0`:
  `cancelReadWaiters=0`, `cancelWakeWaiters=0`, `cancelPending=0`.

**Why.** Loser registration retirement must be synchronous and observable at the public boundary, and
cancellation must not leave registrations or a continuation behind.

**Base observation.** New surface at base `b5d23e7d`; see the shared base observation above.

## SL4 — homogeneous select-cancels-nothing remains unchanged; new select cancels no producer

**Actor.** The same public program and harness actor, exercising the existing homogeneous selection surface
alongside the new select.

**Boundary.** Public `LeanIn.Task.select`, new `LeanIn.Runtime.select`, `Task.Join.value?`/`waiterCount`, and
the existing `Task.Async` handle/await operations, observed through `controls --select-contract SL4`. The
existing `tests/executor-contract.sh SC16` and `tests/awaitable-contract.sh` SE1/SE2 contracts separately pin
the homogeneous `Task.select` and `select!` behaviors and are unchanged.

**Given.** Two unresolved `Task.Join Nat` handles (`cell1`, `cell2`) for homogeneous `Task.select`; a fresh
read cell and a pre-resolved wake cell (`7`) for the new select; public `Task.Cancel` tokens wrapped into
`Task.Task Nat` handles.

**When.** (a) Call `Task.select` on the two handles; resolve the second cell (`20`) first; after select
returns `(1, 20)`, resolve the first cell (`10`) and await the first handle; (b) call `Runtime.select` with an
unresolved read cell and the pre-resolved wake cell (`7`); after wake wins, resolve the read cell with `17`,
read its value and await it through a `Task.Task Nat` handle.

**Then.** Exactly one `record:selectcontract|case=SL4|...` record exists, its fields are exactly the named
SL4 fields in order, and every clause holds:

- Homogeneous select: it returns the resolved second handle's index and value `homIndex=1`, `homValue=20`;
  the losing first handle remains awaitable and yields `homLoserValue=10` (the loser was not cancelled).
- New select: it returns `newTag=wake`, `newValue=7`; the read registration is withdrawn
  (`newReadWaiters=0`), and the read cell's value remains available and awaitable as `newReadValue=some:17`,
  `newReadAwait=17` (the new select withdrew only its own registration and did not cancel the producer).

The preservation clauses are same-run controls, not a replacement for the new-API assertion.

**Why.** Adding native selection must not change the existing homogeneous cancels-nothing contract or cancel a
cell's producer.

**Base observation.** New surface at base `b5d23e7d`; see the shared base observation above.

## SL5 — a ParkedLane step runs the three-arm select and reaps idle arms

**Actor.** An owner program on worker 0's lane of a fresh two-worker metered executor through
`Runtime.runFresh`, with an attached `ParkedLane` step and a controller actor on worker 1's pinned lane
driving a fresh `HarnessClock`.

**Boundary.** Public `ParkedLane.attach`/`Home.new`/`Home.offer`/`Ticket.await`/`Lane.awaitExit` and public
`Runtime.select` with a read cell, a wake cell, and a timer arm, observed through `controls --select-contract
SL5`.

**Given.** A capacity-1 `ParkedLane.Home Nat Nat`; a step that executes `Runtime.select` over a `Join Nat` read
cell, a `Join Nat` wake cell, and a `HarnessClock` timer arm (delay `10` virtual milliseconds, value `.idle`),
records post-select waiter counts, pending count and the winner at its continuation checkpoint, and returns
`Step.exit 900 900` on the idle item; a controller actor placed on worker 1 that polls the bounded public
fence until the parked step's timer is pending and both cell waiter counts are `1`, records those counts,
calls `HarnessClock.advance`, and records the advance result and post-advance pending count.

**When.** Offer one item, let the attached step enter its three-arm select, wait for the controller's bounded
parked fence and advance, and await the ticket and lane exit.

**Then.** Exactly one `record:selectcontract|case=SL5|...` record exists, its fields are exactly the named
SL5 fields in order, and every clause holds:

- Pre-advance fence: `fenceFound=yes`, `fenceRounds` is a decimal count at least `1`, and the affirmative
  readings are `prePending=1`, `preReadWaiters=1`, `preWakeWaiters=1`.
- Advance: the controller's advance fires the idle timer winner: `advance=yes`; afterward
  `postAdvancePending=0`.
- Continuation checkpoint: the step's continuation sees the winner and idle reaping with loser registrations
  retired before it: `checkpointWinner=idle`, `checkpointValue=idle`, `checkpointReadWaiters=0`,
  `checkpointWakeWaiters=0`, `checkpointPending=0`.
- Ticket and exit: `ticket=900`, `exit=done:900` (the `Step.exit` value and the typed `Exit.done` value).
- No remaining registration: `finalReadWaiters=0`, `finalWakeWaiters=0`, `finalPending=0` for a later re-arm.

**Why.** The loop shape's `Task.EAsync` step must compose the three-arm select and idle reaping without
changing `ParkedLane`'s attach, ticket or typed-exit contract.

**Base observation.** New surface at base `b5d23e7d`; see the shared base observation above.

## Limits

- **No stage markers.** The select control reports only the baseline header and its single record (or its
  setup marker); the driver relies on neither progress markers nor intermediate output.
- **Watchdog is setup only.** A bounded wait that expires produces no record and is reported as exit `2`,
  never as a failed or passing `Then`.
- **No elapsed-time assertion.** The harness clock is the only clock, timers fire only on explicit advance,
  and synchronization uses explicit `Join` gates or a bounded public fence.
- **Public observables only.** Waiter retention is observed through `Join.waiterCount`, cell payloads through
  `Join.value?`/the result value, timer presence through `HarnessClock.pending`, and cancellation through
  continuation counts and observer cells; no private state or test-only source seam is read.
