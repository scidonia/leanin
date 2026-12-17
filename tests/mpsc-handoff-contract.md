# The bounded MPSC handoff data queue — multi-producer FIFO, batch accounting, and native ownership

This contract pins the public promises of the post-I1 and post-I2 data surface of
`LeanIn.Runtime.LaneHandoff.Mpsc` and its native coordinator support in `c/lane_handoff_mpsc.c`. The public
queue is an opaque wrapper behind a private implementation and exposes only `Mpsc.new`, `Mpsc.tryOffer`,
`Mpsc.takeDataBatch`, `Mpsc.settleInFlight`, `Mpsc.destroy`, the read-only scalar observations `dataCount`,
`controlCount`, and `inFlight` (with the public `OfferOutcome`, `BatchOutcome`, `OwnerReady`, and
`FinishOutcome` types), and the I2 additions `Mpsc.offer`, `Mpsc.attachOwner`, `Mpsc.awaitOwner`,
`Mpsc.ownerArmed`, `Mpsc.ownerWakeRefusedCount`, and `Mpsc.dataWaiterCount`. `takeDataBatch` and `destroy` are
`IO` actions at I2.

Every scenario acts at a public boundary. MH1 compiles and runs a temporary Lean caller importing
`LeanIn.Runtime.LaneHandoff.Mpsc` and exercises multi-producer per-producer FIFO, bounded batches, in-flight
accounting, full refusal, and empty observation. MH2 exercises blocking producer park and cancellation on a
full data queue. MH3 exercises the shared-to-pinned owner wake capability through HCORE `WakeTarget`. MH5
compiles the same public module together with a temporary native probe payload class generated under the
fixture's temporary directory; the probe observes only a payload's own tag, MT flag, reference count, and
finalizer count, never a `SlotTable` internal. No scenario reads source text, a private field, or a native
pointer, and no scenario reaches a network service, a language model, or a live clock.

## Command

Run one scenario from the repository root through the development shell:

```bash
nix develop -c bash tests/mpsc-handoff-contract.sh MH1
nix develop -c bash tests/mpsc-handoff-contract.sh MH2
nix develop -c bash tests/mpsc-handoff-contract.sh MH3
nix develop -c bash tests/mpsc-handoff-contract.sh MH5
nix develop -c bash tests/mpsc-handoff-contract.sh base
nix develop -c bash tests/mpsc-handoff-contract.sh base-i2
```

The setup step builds `LeanIn:static`, `netuv`, `pinned_cell`, `lane_handoff_common`, and `lane_handoff_mpsc`
with the build watchdog. The fixture compiles each temporary Lean caller with `lake env lean --stdin -c` and
links it with

```text
lake env leanc -o <exe> <caller.c> [probe.o] -L .lake/build/lib -lleanin_LeanIn -llane_handoff_mpsc -llane_handoff_common -lpinned_cell -lnetuv -luv
```

`lane_handoff_mpsc` precedes `lane_handoff_common` on the link line. MH5 compiles the probe with
`cc -c -O2 -I"$(lean --print-prefix)/include"` and links its object into the temporary caller. The temporary
Lean caller, the temporary native probe source and object, and every log live under a `mktemp -d` directory
removed on exit; no tracked file is written outside the two contract files. Each invocation runs one caller once
and does not run the wider suite.

### Base absence observations

When `LeanIn/Runtime/LaneHandoff/Mpsc.lean` or `c/lane_handoff_mpsc.c` is absent, for example on the base
revision `76c0340` in an isolated throwaway copy, the fixture runs the full-absence base observation instead of
a scenario for the `base`, `MH1`, and `MH5` selectors. The selector `base` is accepted for this mode; `MH1` and
`MH5` also keep the observation mode when the candidate sources are absent. `MH2` and `MH3` do not use this
full-absence mode; they observe the post-I1 base with `base-i2` below. The fixture builds `LeanIn:static`,
`netuv`, `pinned_cell`, and `lane_handoff_common`, runs the compile and file/grep detectors described in the
base-observation roles, prints the separate `mh|role=...` records, and exits `3`. A check that the candidate
sources are present but report absent, or that the existing-module control fails, is a setup failure (exit `2`),
never a scenario result. In an archive copy without `.git`, set `MH_BASE_COMMIT` to the revision being observed;
otherwise the fixture reads `git rev-parse HEAD`.

When the post-I1 candidate sources are present but the I2 additions are absent, for example on the post-I1
commit `c005f8d` in an isolated throwaway copy, run the separate selector `base-i2`. It records the MH2/MH3
absence evidence on the I1 surface and exits `3`; it is not the `76c0340` full-absence mode. The fixture
requires `LeanIn/Runtime/LaneHandoff/Mpsc.lean` and `c/lane_handoff_mpsc.c` present and
`LeanIn/Runtime/LaneHandoff/MpscControl.lean` absent, builds `LeanIn:static`, `netuv`, `pinned_cell`,
`lane_handoff_common`, and `lane_handoff_mpsc`, runs the post-I1 compile and file/grep detectors in separate
named roles, prints the three `stage=post-i1` role records, and exits `3`. Run it from the repository root of the
isolated archive with `MH_BASE_COMMIT` naming the observed post-I1 revision.

The fixture never stages a cut or manufactures a failure. An absent boundary is reported by the base absence
observation and its contract is accepted only when the same contract runs green on the final bytes.

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds |
| `1` | the selected scenario's own `Then` relation does not hold |
| `2` | a setup failure before the scenario's `Then`: the library, archive, caller, or probe did not build, compile, or link; the caller exited nonzero; a record is absent, repeated, or malformed; a staged premise or same-run positive control did not hold; or the watchdog expired |
| `3` | a base absence observation ran: for `base`/`MH1`/`MH5` on a tree whose candidate sources are absent, the `76c0340` absence-evidence, detector-validity-control, and equivalent-exposure-check records are printed; for `base-i2` on the post-I1 surface, the three `stage=post-i1` role records are printed. No scenario assertion is reported |

Exit `2` is never a check result: the run did not reach the scenario's own `Then`. A compile, link, run,
watchdog, or positive-control failure is named as a setup failure and never reported as an assertion failure.
Exit `3` is a base absence observation (full-absence or post-I1), not a scenario red and not a setup failure.

## Records and parsing

Each scenario caller prints one `mh|scenario=<id>|...|done=1` line. The shell parses the record strictly: a
missing, repeated, empty, or non-decimal field, or a field order other than the scenario's declared shape, is a
setup failure (exit `2`). Compared values are bound to their named record fields; where an outcome is relational
the shell compares the two named fields or parses a positional sequence rather than checking token presence.
Same-run positive controls are checked before the relations that depend on them, including a payload's MT flag
and reference count before and after publication, the finalizer count before and after each release, and the
probe calibration drop.

## Base-observation roles

The base observation runs the same detectors in two separately named roles, plus the equivalent-exposure check:

- **Absence evidence (role 1).** The compile detector (`lake env lean --stdin -c` on a temporary caller
  containing `import LeanIn.Runtime.LaneHandoff.Mpsc` and `import LeanIn.Runtime.LaneHandoff.MpscControl`) is
  refused because the modules are absent; the file detector finds `LeanIn/Runtime/LaneHandoff/Mpsc.lean`,
  `LeanIn/Runtime/LaneHandoff/MpscControl.lean`, and `c/lane_handoff_mpsc.c` absent; `grep` over `LeanIn/` and
  `c/` finds zero matches for `LaneHandoff.Mpsc`, `MpscControl`, and `np_lane_mpsc_`; and `lakefile.lean` has no
  `lane_handoff_mpsc` target.
- **Detector-validity control (role 2).** The same compile detector compiles a temporary caller importing
  `LeanIn.Runtime.LaneHandoff.Core`, `LeanIn.Runtime.PinnedCell`, and `LeanIn.Runtime.Net`; the same file
  detector finds `Core.lean`, `c/lane_handoff_common.c`, and `PinnedCell.lean`; the same grep finds
  `WakeTarget`/`np_lane_slot_` and `PinnedCell`/`np_pinned_cell_`; and `lakefile.lean` has a
  `lane_handoff_common` target. This proves the detector distinguishes absent from present on the base tree.
- **Equivalent exposure under another name.** At the base revision `ParkedLane.Home`/`Ticket` is a bounded
  mailbox with a per-offer ticket and attached lane, not a ticketless MPSC handoff with a separate control
  priority lane; `Task.Sync.Channel` is a bounded async channel with blocking cancel-safe send/recv/close but no
  separate control queue/priority turn/keepalive, no shared-to-pinned strict owner wake capability (its waiter
  route may fall back to the shared route), and no fixed native ring/owner wake arm protocol; `PinnedCell` is a
  private per-worker two-FIFO cell with a non-blocking foreign push and admission close, not a shared
  multi-producer task-park ring with a control lane; `Core.WakeTarget` provides owner-push plus shared fallback
  routing but no queue-owned durable arm/wake and explicitly permits fallback; `Task.Ctx.ownerWake?` is a
  recorded-owner route table only. The fixture records positive grep matches for these existing base surfaces
  and zero matches for `LaneHandoff.Mpsc`, `MpscControl`, and `np_lane_mpsc_`, establishing that no base surface
  exposes the intended boundary under another name. No reconstructed cut or waiver applies; the approved
  contract must be pinned and green on the final bytes.

### Post-I1 base-observation roles (`base-i2`, for MH2/MH3 at `c005f8d`)

- **Absence evidence (role 1).** The same compile detector refuses a temporary caller referencing
  `Mpsc.offer`/`Mpsc.dataWaiterCount` and a second temporary caller referencing `Mpsc.ownerArmed`,
  `Mpsc.ownerWakeRefusedCount`, `Mpsc.attachOwner`, and `Mpsc.awaitOwner`; the file detector finds
  `LeanIn/Runtime/LaneHandoff/Mpsc.lean` and `c/lane_handoff_mpsc.c` present and `MpscControl.lean` absent; and
  `grep` over `LeanIn/` and `c/` finds zero matches for `Mpsc.offer`, `dataWaiterCount`, `Mpsc.attachOwner`,
  `Mpsc.awaitOwner`, `ownerWakeRefusedCount`, and `Mpsc.ownerArmed`, with zero `WakeTarget` uses in `Mpsc.lean`.
  The separate `mh|role=absence-evidence-post-i1|stage=post-i1|...` record carries the refusal and zero-count
  fields.
- **Detector-validity control (role 2).** The same compile detector accepts a caller using the post-I1 surface
  `Mpsc.new`/`Mpsc.tryOffer`/`Mpsc.takeDataBatch`/`Mpsc.settleInFlight`/`Mpsc.dataCount`/`Mpsc.controlCount`/
  `Mpsc.inFlight`/`Mpsc.destroy`; the same file/grep detector finds those definitions, `np_lane_mpsc_`, and the
  `lane_handoff_mpsc` lakefile target. The `mh|role=detector-validity-control-post-i1|stage=post-i1|...` record
  proves the detector distinguishes absent from present on the post-I1 tree.
- **Equivalent exposure under another name.** At `c005f8d`, positive grep matches over `LeanIn/` and `c/`
  confirm the existing `Task.Sync.Channel`, `ParkedLane.Home`/`Ticket`, `PinnedCell`, `Core.WakeTarget`, and
  `Task.Ctx.ownerWake?` surfaces; none provides an equivalent bounded ticketless MPSC blocking producer
  park/cancel or a strict queue-owned durable owner-wake capability (the existing route is fallback-permitting
  and not queue-owned). The same zero counts for the I2 additions establish no base surface exposes the intended
  boundary under another name. The `mh|role=equivalent-exposure-check-post-i1|stage=post-i1|...` record carries
  the positive surface counts and the zero I2-symbol counts. No reconstructed cut or waiver applies; the
  approved contract must be pinned and green on the final bytes.

### MH1 — Multi-producer per-producer FIFO and ticketless hot path

**Actor.** A LeanIn application with four logical producers driven without blocking offers and one owner
consumer.

**Boundary.** The exact post-I1 public surface of `LeanIn.Runtime.LaneHandoff.Mpsc`: `Mpsc.new`,
`Mpsc.tryOffer`, `Mpsc.takeDataBatch`, `Mpsc.settleInFlight`, `Mpsc.dataCount`, `Mpsc.controlCount`,
`Mpsc.inFlight`, and `Mpsc.destroy`. No private state is read. `Mpsc.attachOwner`, `Mpsc.awaitOwner`,
`Mpsc.ownerArmed`, owner push/fallback counters, blocking `offer`, waiter counts, seal/finish/phase, and
`MpscControl` are deferred to I2/I3/I4 and do not appear in MH1 or its caller.

**Given.** `q <- Mpsc.new 16 2` (control ring allocated but untouched); four producers submit identified values
`p*1000 + seq` through `tryOffer`; each producer records the exact sequence it submits; producer P0 submits the
deliberately non-monotonic `[5, 1, 4, 7]`, P1 ascending `[1, 2, 3, 4]`, P2 non-monotonic `[2, 4, 1, 3]`, P3
`[10, 20, 30, 40]`, so a sorted/set renderer cannot pass. The owner consumer drains with `takeDataBatch 8` and
settles with `settleInFlight`.

**When.** In one caller run:

1. All four producers submit their four values in interleaved rounds while the queue has room; capacity 16
   holds all 16 values; `acceptedCount` counts 16.
2. The owner calls `takeDataBatch 8`, records the batch sizes and `inFlight` after the take (8), settles 8
   with `settleInFlight` and records the remaining `inFlight` (0), then calls `takeDataBatch 8` again (second
   batch of 8), records `inFlight` 8, settles 8 (remaining 0), and calls `takeDataBatch 8` once more expecting
   `.empty`.
3. A separate fill/refusal subcase uses `q4 <- Mpsc.new 4 2`, submits four values through `tryOffer`, attempts
   a fifth (expect `.full` and `dataCount` remains 4), drains with `takeDataBatch 8` (exactly 4, `.batch`), then
   expects `.empty`.

**Then.** Parse the one record and assert:

- `acceptedCount = 16`, `drainedTotal = 16`; for each producer `drainedPn` equals `submittedPn`
  position-for-position (including P0 and P2 non-monotonic orders; no cross-producer order is asserted).
- `dataCountAfterDrain = 0`; `controlCount = 0` before and after (the recorded field is the sum of the before
  and after control-ring snapshots, so zero means both snapshots were zero); `batchSizes = 8,8`.
- `inFlightAfterBatch1 = 8`, `inFlightAfterSettle1 = 0`, `inFlightAfterBatch2 = 8`,
  `inFlightAfterSettle2 = 0`; `emptyAfterDrain = empty`.
- Fill subcase: `fillAcceptedCount = 4`, `fullAdmission = full`, `dataCountAfterFullAttempt = 4`,
  `fillBatchCount = 4`, `emptyAfterFillDrain = empty`.
- Ticketless is asserted by the public result/API shape: `tryOffer` returns `OfferOutcome`
  (`.accepted`/`.full`/`.closed`) and no API result/signature exposes a per-item ticket or completion cell to
  await.
- Same-run positive controls for the count/order detector: the non-monotonic producer orders preserved
  exactly, the `full` refusal leaving `dataCount = 4`, and the later `.empty`; a detector that sorts by
  identity, always reports empty, or loses/duplicates an item fails.

**Why.** A bounded multi-producer queue must preserve each producer's own FIFO order while sharing one fixed
capacity, account taken batches in flight until settled, refuse a full offer without losing or replacing a
queued item, and expose no per-item ticket on the offer path.

**Expected record.**

```text
mh|scenario=MH1|submittedP0=...|drainedP0=...|submittedP1=...|drainedP1=...|submittedP2=...|drainedP2=...|submittedP3=...|drainedP3=...|acceptedCount=...|drainedTotal=...|dataCountAfterDrain=...|controlCount=...|batchSizes=...|inFlightAfterBatch1=...|inFlightAfterSettle1=...|inFlightAfterBatch2=...|inFlightAfterSettle2=...|emptyAfterDrain=empty|fillAcceptedCount=...|fullAdmission=full|dataCountAfterFullAttempt=...|fillBatchCount=...|emptyAfterFillDrain=empty|done=1
```

**Base-observation roles.** Absence evidence (role 1) is the compile detector refusing
`import LeanIn.Runtime.LaneHandoff.Mpsc` and `import LeanIn.Runtime.LaneHandoff.MpscControl`, the candidate
sources absent, zero matches for `LaneHandoff.Mpsc`/`MpscControl`/`np_lane_mpsc_`, and no `lane_handoff_mpsc`
lakefile target. Detector-validity control (role 2) is the same compile detector accepting
`Core`/`PinnedCell`/`Net`, the same file detector finding `Core.lean`, `c/lane_handoff_common.c`, and
`PinnedCell.lean`, the same grep finding `WakeTarget`/`np_lane_slot_` and `PinnedCell`/`np_pinned_cell_`, and
`lakefile.lean` carrying `lane_handoff_common`. Equivalent exposure: `ParkedLane.Home`/`Channel`/`PinnedCell`/
`Core.WakeTarget`/`Task.Ctx.ownerWake?` expose no equivalent ticketless bounded MPSC dispatch with a control
lane and strict owner wake.

### MH2 — Blocking producer park and cancellation on full

**Actor.** Producer tasks using `Mpsc.offer` and one owner consumer using `Mpsc.takeDataBatch`,
`Mpsc.settleInFlight`, and `Mpsc.destroy` on a metered executor (owner on worker 0 through
`Runtime.runFresh`; producer tasks on a shared carrier via `Runtime.spawnShared` and
`Runtime.startCarriersFrom`).

**Boundary.** The exact post-I2 public surface: `Mpsc.offer`, `Mpsc.tryOffer`, `Mpsc.takeDataBatch`,
`Mpsc.settleInFlight`, `Mpsc.dataCount`, `Mpsc.inFlight`, `Mpsc.dataWaiterCount`, `Mpsc.destroy`,
`Task.Task.cancel`/`Task.Async`/`Task.Task` settlement, and task-layer `Join`/gate synchronization.
`sealData`, `sealControl`, `finish`, `drainSettled`, `phase`, `MpscControl`, and owner wake/attach calls do not
appear in MH2. Synchronization waits are watchdog-bounded reads of the public `dataWaiterCount` observation and
task handles, never assertion timing.

**Given.** Four independent capacity-2 data queues (`Mpsc.new 2 2`, control untouched) with accepted values;
three parked producer tasks plus one destroy-parked producer.

**When.** In one caller run:

1. **Cancel before admission:** fill `q1` with `10,20`; start `offer q1 30`, wait until
   `dataWaiterCount q1 >= 1` (`cancelParkedCount`), cancel the task, wait for its cancelled settlement; assert
   `dataCount q1 = 2`, drained values are exactly `10,20` (no `30`), `dataWaiterCount q1 = 0`, and settle 2.
2. **Wake on space:** fill `q2` with `40,50`; start `offer q2 60`, wait `dataWaiterCount q2 >= 1`
   (`wakeParkedCount`); owner calls `takeDataBatch q2 1` (takes `40`) and settles 1; await producer task outcome
   `.accepted`; drain remaining `q2` and settle; assert drained sequence is exactly `50,60`,
   `wakeWaiterAfter = 0`.
3. **Sole-wakee cancellation:** fill `q3` capacity 1 with `70`; start `offer q3 80`, wait
   `dataWaiterCount q3 >= 1` (`soleParkedCount`); cancel task, wait cancelled and `dataWaiterCount q3 = 0`;
   owner takes `70` and settles 1; a new `tryOffer q3 90` returns `.accepted` (no stranded slot), drain `q3`
   gives exactly `90`, and the cancelled value `80` is observed absent (`soleCanceledSeen = 0`); settle 1.
4. **Destroy release:** fill `q4` capacity 1 with `100`; start `offer q4 110`, wait `dataWaiterCount q4 >= 1`
   (`destroyParkedCount`); call `Mpsc.destroy q4`, await producer task outcome `.closed`, assert
   `dataWaiterCount q4 = 0`, late `tryOffer q4 120` returns `.closed`, and a repeated `Mpsc.destroy q4` succeeds
   (`destroySecond = ok`) with counts unchanged.

**Then.** Parse the one record and assert:

- Staged premise counts `cancelParkedCount >= 1`, `wakeParkedCount >= 1`, `soleParkedCount >= 1`, and
  `destroyParkedCount >= 1`.
- `cancelOutcome = cancelled`, `cancelDataCount = 2`, `cancelDrained = 10,20`.
- `wakeOutcome = accepted`, `wakeDrained = 50,60`, `wakeWaiterAfter = 0`.
- `soleCancelOutcome = cancelled`, `soleTakeOutcome = batch`, `soleNewOutcome = accepted`,
  `soleDrained = 90`, `soleCanceledSeen = 0`.
- `destroyOutcome = closed`, `destroyWaiterAfter = 0`, `destroyLateOutcome = closed`, `destroySecond = ok`.
- Every accepted value is accounted exactly once, cancelled/refused values never enter, and no slot is stranded
  behind a cancelled sole wakee.

**Why.** A full bounded queue must park the producer computation without blocking its carrier, cancel before
admission without enqueuing, wake and retry after space is freed, leave no stranded slot when the sole wakee is
cancelled, and release a parked producer with typed `.closed` on destroy.

**Expected record.**

```text
mh|scenario=MH2|cancelParkedCount=...|cancelOutcome=cancelled|cancelDataCount=...|cancelDrained=...|wakeParkedCount=...|wakeOutcome=accepted|wakeDrained=...|wakeWaiterAfter=0|soleParkedCount=...|soleCancelOutcome=cancelled|soleTakeOutcome=batch|soleNewOutcome=accepted|soleDrained=...|soleCanceledSeen=0|destroyParkedCount=...|destroyOutcome=closed|destroyWaiterAfter=0|destroyLateOutcome=closed|destroySecond=ok|done=1
```

**Base-observation roles.** On the post-I1 base `c005f8d` via `base-i2`: role-1 absence evidence is the
compile detector refusing a caller referencing `Mpsc.offer`/`Mpsc.dataWaiterCount` and file/grep zero matches
for those symbols; role-2 detector-validity control is the same compile detector accepting the post-I1 surface
(`Mpsc.new`/`tryOffer`/`takeDataBatch`/`settleInFlight`/`dataCount`/`controlCount`/`inFlight`/`destroy`) and
file/grep finding them; equivalent exposure over `Task.Sync.Channel` blocking send/recv, `ParkedLane.Home.offer`
ticket mailbox, `PinnedCell` foreign push, and `Core.WakeTarget` fallback route finds no equivalent bounded
ticketless MPSC blocking producer park/cancel. Green on the post-I2 worktree. Mock shape: none external; gates
are task-layer synchronization.

### MH3 — Shared-to-pinned owner wake through `WakeTarget`, coalescing, and no lost wakeup

**Actor.** One owner task on worker 0 of a metered two-worker executor (root driven by `Runtime.runFresh`,
worker 0 owner lane, shared producer tasks on carrier 1 via `Runtime.spawnShared`/`Runtime.startCarriersFrom`)
plus one shared producer task per subcase.

**Boundary.** The exact post-I2 public surface: `Mpsc.attachOwner`, `Mpsc.awaitOwner`, `Mpsc.tryOffer`,
`Mpsc.offer`, `Mpsc.ownerArmed`, `Mpsc.ownerWakeRefusedCount`, `Mpsc.takeDataBatch`, `Mpsc.settleInFlight`,
`Mpsc.dataCount`, `Mpsc.destroy`, `Runtime.spawnShared`/`Runtime.startCarriersFrom`, `Sched.Executor.stop`,
public `Task.Ctx.ownerWake?`/`executorToken`/`worker?` via `WakeTarget.ofCtx`; a fake `WakeTarget` wrapper
around the real captured owner push and a counting fallback closure; no private fields or thread ids as worker
identity; no seal/finish/phase/`MpscControl`.

**Given.** The owner root captures `WakeTarget.ofCtx ctx` inside its runtime step, requires `ownerPush = some`
and recorded worker 0, keeps the real push as the lane-forwarding route, and attaches a wrapper target whose
push counts/records or delays/refuses items while the fallback increments a counter; producer tasks are
shared/unpinned.

**When.** In one run across dedicated queues:

- **Publication before arm:** `qPre` attaches the counting wrapper; producer offers `101` while
  `ownerArmed qPre = false`; assert permit accepted and wrapper push count 0; owner calls `awaitOwner qPre` and
  gets `.work`, drains `[101]` and settles 1 (same-run control that an armed await produces a push appears
  below).
- **Arm before publication and coalescing:** `qArm` (capacity 4) attaches a delay wrapper; owner calls
  `awaitOwner qArm` on an empty open queue and parks; producer waits until public `ownerArmed qArm = true`,
  offers `201,202,203,204` while the wrapper records the wake item and returns `.accepted` without forwarding;
  assert recorded wrapper push count is exactly 1; producer forwards that recorded item once to the real
  captured owner push; owner resumes `.work`, drains exactly `201,202,203,204` and records actual
  `Ctx.worker? = some 0` and executor-token match with the initial owner token.
- **Destroy wakes armed owner:** `qD` attaches the counting wrapper with immediate real forwarding; owner awaits
  empty open `qD` and parks; producer waits for `ownerArmed qD = true`, calls `Mpsc.destroy qD`; wrapper push
  count increments once; owner `awaitOwner` returns `.closed` and settles no batch.
- **Refused owner route never falls back:** `qR` attaches a wrapper whose push returns `.refused` for every item
  and whose fallback increments; owner awaits empty open `qR` and parks; producer waits for `ownerArmed qR = true`
  and offers `301` (accepted; wake owed); assert wrapper push count 1, fallback count 0,
  `ownerWakeRefusedCount qR = 1`; producer calls public `Sched.Executor.stop e`; owner's parked await settles
  `.closed` through its owner-stop registration.
- **Attach refusals:** `attachOwner` with `WakeTarget.shared` (`ownerPush = none`) throws
  `IO.Error.userError` naming the missing owner route/fallback not stored, and a second `attachOwner` on an
  attached queue throws `IO.Error.userError` naming duplicate attach.

**Then.** Parse the one record and assert: `ownerWorker = 0`, `ownerToken = matched`, `attachRoute = ownerPush`,
`preArmArmedBefore = 0`, `preArmWakeCalls = 0`, `preArmResult = work`, `preArmDrained = 101`;
`armArmedBefore = 1`, `armPushCalls = 1`, `armDrained = 201,202,203,204`, `armOwnerWorker = 0`,
`armOwnerToken = matched`; `destroyWakeCalls = 1`, `destroyOwnerResult = closed`; `refusedWakeCalls = 1`,
`refusedFallbackCalls = 0`, `refusedCount = 1`, `refusedOwnerResult = closed`; `attachSharedRefused = 1`,
`attachSharedNamesRoute = 1`, `attachDuplicateRefused = 1`, `attachDuplicateNamesDuplicate = 1`. Item
multiset/FIFO and owner worker/token hold; no fallback invocation occurs; a refused owner push is recorded, not
silently dropped or routed to shared work.

**Why.** A shared producer must wake the pinned owner through the captured strict `WakeTarget` route with
durable coalescing, no lost wakeup on publication-before-arm or arm-before-publication, one wake obligation per
armed interval, no shared fallback on refusal, and typed attach refusal for missing or duplicate routes.

**Expected record.**

```text
mh|scenario=MH3|ownerWorker=0|ownerToken=matched|attachRoute=ownerPush|preArmArmedBefore=0|preArmWakeCalls=0|preArmResult=work|preArmDrained=101|armArmedBefore=1|armPushCalls=1|armDrained=201,202,203,204|armOwnerWorker=0|armOwnerToken=matched|destroyWakeCalls=1|destroyOwnerResult=closed|refusedWakeCalls=1|refusedFallbackCalls=0|refusedCount=1|refusedOwnerResult=closed|attachSharedRefused=1|attachSharedNamesRoute=1|attachDuplicateRefused=1|attachDuplicateNamesDuplicate=1|done=1
```

**Base-observation roles.** On the post-I1 base `c005f8d` via `base-i2`: role-1 absence evidence is the
compile detector refusing a caller referencing `Mpsc.ownerArmed`/`Mpsc.ownerWakeRefusedCount`/
`Mpsc.attachOwner`/`Mpsc.awaitOwner` and file/grep zero matches for those symbols plus zero `WakeTarget` uses
in `Mpsc.lean`; role-2 detector-validity control is the same compile detector accepting the post-I1 surface and
file/grep finding those I1 operations; equivalent exposure over `Task.Ctx.ownerWake?`/`Core.WakeTarget`
(fallback-permitting route, no queue-owned durable arm/wake), `Task.Sync.Channel` owner wake,
`ParkedLane.Home` lane wake, and `PinnedCell` finds no strict ticketless MPSC owner-wake capability. Green on
the post-I2 worktree. Mock shape: fake owner push/fallback closures wrapping or replacing the real lane route;
the real runtime is used only through public APIs.

### MH5 — Native ownership, MT marking, refusal, take, tombstone, and finalizer

**Actor.** A Lean caller holding a queue and counted native probe payloads created by the temporary native
probe payload class under `$tmp` with tag, MT, reference-count, and finalizer readers and an empty `foreach`.

**Boundary.** The exact post-I1 public surface: `Mpsc.new`, `Mpsc.tryOffer`, `Mpsc.takeDataBatch`,
`Mpsc.settleInFlight`, `Mpsc.destroy`, `Mpsc.dataCount`, `Mpsc.controlCount`, `Mpsc.inFlight`, plus the probe
class's own tag/MT/reference-count/finalizer observations. No `SlotTable` internal is read and no control-queue
operation is called.

**Given.** `probeReset`; control probe tag `900` is non-MT (`mt=0`), reference count `1`, and dropping it raises
the finalizer count by `1`; fresh queue `Mpsc.new 2 2` reads `dataCount=controlCount=inFlight=0`.

**When.** In one caller run with the probe linked:

1. Calibration control payload created, read, and dropped; finalizer delta `1`.
2. Borrowed payload tag `10` (`mtBefore=0`, `rcBefore=1`) offered with `tryOffer` -> `.accepted`, `mtAfter=1`,
   `rcAfter=2` (retained exactly once); the caller's own reference is dropped (finalizer delta `0` while
   queued); `dataCount=1`. `takeDataBatch 8` returns `.batch` with one item tag `10`, `takeMt=1`, `takeRc=1`
   (moved reference, no extra retain), `dataCount=0`, `inFlight=1`; dropping the batch finalizes the payload
   once (delta `1`); `settleInFlight 1` returns `0` (`inFlight=0`).
3. Full refusal: fresh queue `Mpsc.new 1 2`; payload tag `20` accepted (queued); fresh payload tag `30`
   (`mtBefore=0`, `rcBefore=1`) offered -> `.full`; `fullMtAfter` is recorded without requiring `0` (the
   producer pre-marks non-scalar payloads outside the coordinator lock); `fullRcAfter=1` unchanged; the caller
   drop finalizes tag `30` once (delta `1`); `dataCount` remains `1`.
4. Destroy with residual ready data: fresh queue `Mpsc.new 2 2`; tags `40` and `41` offered and caller
   references dropped (finalizer delta `0`), `dataCount=2`; `destroy` drops both residual payloads exactly once
   (finalizer delta `2`); a second `destroy` adds `0`; a late `tryOffer` tag `42` returns `.closed`,
   `rcAfter=1` unchanged, caller drop finalizes once (delta `1`), `dataCount=0`; a late `takeDataBatch 8`
   returns `.closed` (destroyed, not empty); dropping the queue adds no further finalizer delta.
5. In-flight batch survives destroy: fresh queue `Mpsc.new 2 2`; tags `50`/`51` offered; `takeDataBatch 8`
   returns a two-item batch with `inFlight=2` and `dataCount=0`; `destroy` adds `0` finalizer delta (batch items
   untouched); `settleInFlight 2` returns `0`; dropping the batch finalizes both once (delta `2`); dropping the
   queue adds `0`.
6. Shell finalizer without explicit destroy: a local helper creates `Mpsc.new 1 2`, offers probe tag `60`
   (caller reference drops at helper return), and returns without calling `destroy`; dropping the last queue
   value runs the external finalizer, which drops the residual payload once (finalizer delta `1`) and releases
   the child `SlotTable` shells; a second helper/drop check creates and drops an empty queue and confirms no
   further delta.

Concurrency between an active reserved take and destroy is a native construction invariant (deferred drain; no
deterministic public-boundary interleaving is asserted in MH5).

**Then.** Parse the one record and assert (subject to the stated controls; a failed positive control is a setup
failure, exit `2`):

- Calibration and staged premises hold: control tag `900`, MT `0`, finalizer before `0` and after `1`; payload
  initial readers `acceptMtBefore=0`, `acceptRcBefore=1`, `fullRcBefore=1`, `lateRcBefore=1`.
- Fresh queue reads `initDataCount=0`, `initControlCount=0`, `initInFlight=0`.
- Accepted borrowed payload: outcome `accepted`, `acceptMtAfter=1`, `acceptRcBefore=1`, `acceptRcAfter=2`,
  caller drop finalizer delta `0`, `dataCountAfterOffer=1`.
- Taken batch: outcome `batch`, `takeCount=1`, `takeTag=10`, `takeMt=1`, `takeRc=1`, `dataCountAfterTake=0`,
  `inFlightAfterTake=1`; batch drop finalizer delta `1`; `inFlightAfterSettle=0`.
- Full refusal: outcome `full`, `fullRcBefore=1`, `fullRcAfter=1`, `fullDataCount=1`, caller drop finalizer
  delta `1`; `fullMtAfter` is either `0` or `1`.
- Destroy: `destroyDataCountBefore=2`, destroy finalizer delta `2`, second destroy delta `0`; late offer
  outcome `closed`, `lateRcBefore=1`, `lateRcAfter=1`, `lateDataCount=0`, late take outcome `closed`, late
  caller drop finalizer delta `1`, destroy-queue drop delta `0`.
- In-flight batch: `inflightBatchCount=2`, `inFlightAfterBatch=2`, `dataCountAfterBatch=0`; destroy finalizer
  delta `0`; `inFlightAfterBatchSettle=0`; batch drop finalizer delta `2`; queue drop delta `0`.
- Shell finalizer: finalizer delta `1` across the helper and the second empty-queue drop check.

**Why.** A native queue boundary must mark and retain a borrowed payload on success before it becomes visible,
leave a refused borrow's reference untouched, move the owned reference on take without extra counting, release
residual references exactly once on destroy, keep already-taken in-flight payloads owned by the caller, and
release residual references once when the queue shell is finalized without an explicit destroy.

**Expected record.**

```text
mh|scenario=MH5|controlTag=900|controlMt=0|finalizedBeforeControl=...|finalizedAfterControl=...|initDataCount=0|initControlCount=0|initInFlight=0|acceptOutcome=accepted|acceptMtBefore=0|acceptMtAfter=1|acceptRcBefore=1|acceptRcAfter=2|finalizedBeforeCallerDrop=...|finalizedAfterCallerDrop=...|dataCountAfterOffer=1|takeOutcome=batch|takeCount=1|takeTag=10|takeMt=1|takeRc=1|dataCountAfterTake=0|inFlightAfterTake=1|finalizedBeforeBatchDrop=...|finalizedAfterBatchDrop=...|inFlightAfterSettle=0|fullOutcome=full|fullMtAfter=...|fullRcBefore=1|fullRcAfter=1|fullDataCount=1|finalizedBeforeFullDrop=...|finalizedAfterFullDrop=...|destroyDataCountBefore=2|finalizedBeforeDestroy=...|finalizedAfterDestroy=...|finalizedAfterSecondDestroy=...|lateOutcome=closed|lateRcBefore=1|lateRcAfter=1|lateDataCount=0|lateTakeOutcome=closed|finalizedBeforeLateDrop=...|finalizedAfterLateDrop=...|finalizedAfterDestroyQueueDrop=...|inflightBatchCount=2|inFlightAfterBatch=2|dataCountAfterBatch=0|finalizedBeforeBatchDestroy=...|finalizedAfterBatchDestroy=...|inFlightAfterBatchSettle=0|finalizedBeforeBatchDrop2=...|finalizedAfterBatchDrop2=...|finalizedAfterBatchQueueDrop=...|finalizedBeforeFinalizerQueue=...|finalizedAfterFinalizerQueue=...|done=1
```

**Base-observation roles.** Same as MH1: role-1 absence evidence for `Mpsc.lean`, `MpscControl.lean`,
`c/lane_handoff_mpsc.c`, the module/symbol greps, and the lakefile target; role-2 detector-validity control over
`Core`/`PinnedCell`/`Net`, their sources, `WakeTarget`/`np_lane_slot_`/`np_pinned_cell_` greps, and
`lane_handoff_common`; equivalent-exposure check over `ParkedLane.Home`/`Ticket`, `Task.Sync.Channel`,
`PinnedCell`, `Core.WakeTarget`, and `Task.Ctx.ownerWake?` finding no equivalent ticketless bounded MPSC
dispatch with a control lane and strict owner wake.
