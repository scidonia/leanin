# The bounded MPSC handoff data queue — multi-producer FIFO, batch accounting, and native ownership

This contract pins the public promises of the post-I1, post-I2, and post-I3 surface of
`LeanIn.Runtime.LaneHandoff.Mpsc` and its native coordinator support in `c/lane_handoff_mpsc.c`. The public
queue is an opaque wrapper behind a private implementation and exposes `Mpsc.new`, `Mpsc.tryOffer`,
`Mpsc.offer`, `Mpsc.tryOfferControl`, `Mpsc.offerControl`, `Mpsc.takeDataBatch`, `Mpsc.takeControl`,
`Mpsc.settleInFlight`, `Mpsc.attachOwner`, `Mpsc.awaitOwner`, `Mpsc.sealData`, `Mpsc.sealControl`, `Mpsc.finish`,
`Mpsc.drainSettled`, `Mpsc.phase`, `Mpsc.destroy`, the read-only scalar observations `dataCount`, `controlCount`,
`inFlight`, `ownerArmed`, `ownerWakeRefusedCount`, `dataWaiterCount`, and `controlWaiterCount`, and the public
`OfferOutcome`, `BatchOutcome`, `OwnerReady`, `FinishOutcome`, `TakeOutcome`, and `ClosePhase` types.
`takeDataBatch`, `takeControl`, `destroy`, `sealData`, and `sealControl` are `IO` actions; `tryOffer` and
`tryOfferControl` are `BaseIO`; `offer`, `offerControl`, and `awaitOwner` are `Task.Async`.

Every scenario acts at a public boundary. MH1 compiles and runs a temporary Lean caller importing
`LeanIn.Runtime.LaneHandoff.Mpsc` and exercises multi-producer per-producer FIFO, bounded batches, in-flight
accounting, full refusal, and empty observation. MH2 exercises blocking producer park and cancellation on a
full data queue. MH3 exercises the shared-to-pinned owner wake capability through HCORE `WakeTarget`. MH4
exercises typed close, independent data/control seals, parked producer release, accepted-item draining with
in-flight accounting, finish/phase/drain-settled observations, destroy release of a parked control producer, and
finish-after-destroy blocked until an outstanding in-flight batch is settled. MH5 compiles the same public
module together with a temporary native probe payload class generated
under the fixture's temporary directory; the probe observes only a payload's own tag, MT flag, reference count,
and finalizer count, never a `SlotTable` internal. MH6 is the preservation control: a compiled Lean consumer
importing only `LeanIn.Runtime.Net` and `LeanIn.Task.Sync` exercises `ParkedLane.Home` and `Task.Sync.Channel`
at their public boundary on the base and final trees. MH8 exercises two parked owner waiters on a capacity-1
queue through a strict owner route: one accepted offer pushes one wake item, both continuations run `.work`,
a later offer adds no route push, a refusing route records refusal with no fallback and no continuation, and
fresh-process callgrind counts assert no Join wake machinery beside the two cancellation watches, validated by
a public `Task.Join`/`Task.Cancel` positive control. MHB1 drives `tests/mpsc-handoff/bench.sh`, strictly
validates and forwards the paired `BENCH-RECORD` rows for the six canonical arms and repeats, and prints the
benchmark summary. No scenario reads source text, a private field, or a native pointer, and no scenario reaches
a network service, a language model, or a live clock; the benchmark reads `IO.monoNanosNow` only for its
measurements and never asserts a timing threshold.

## Command

Run one scenario from the repository root through the development shell:

```bash
nix develop -c bash tests/mpsc-handoff-contract.sh MH1
nix develop -c bash tests/mpsc-handoff-contract.sh MH2
nix develop -c bash tests/mpsc-handoff-contract.sh MH3
nix develop -c bash tests/mpsc-handoff-contract.sh MH4
nix develop -c bash tests/mpsc-handoff-contract.sh MH5
nix develop -c bash tests/mpsc-handoff-contract.sh MH6
nix develop -c bash tests/mpsc-handoff-contract.sh MH8
nix develop -c bash tests/mpsc-handoff-contract.sh MHB1
nix develop -c bash tests/mpsc-handoff-contract.sh base
nix develop -c bash tests/mpsc-handoff-contract.sh base-i2
nix develop -c bash tests/mpsc-handoff-contract.sh base-i3
```

The setup step builds `LeanIn:static`, `netuv`, `pinned_cell`, `lane_handoff_common`, and `lane_handoff_mpsc`
with the build watchdog. The fixture compiles each temporary Lean caller with `lake env lean --stdin -c` and
links it with

```text
lake env leanc -o <exe> <caller.c> [probe.o] -L .lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export .lake/build/lib/liblane_handoff_mpsc.a .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv
```

`lane_handoff_mpsc` precedes `lane_handoff_common` on the link line; on a tree whose candidate Mpsc sources are
absent the fixture builds the existing targets and links the MH6 caller without `-llane_handoff_mpsc`. MH5
compiles the probe with `cc -c -O2 -I"$(lean --print-prefix)/include"` and links its object into the temporary
caller. MHB1 invokes `bash tests/mpsc-handoff/bench.sh` once with the default knobs and validates its
`6*3` rows (the driver itself compiles a temporary Lean benchmark driver under its own `mktemp -d`). The
temporary Lean caller, the temporary native probe source and object, and every log live under a `mktemp -d`
directory removed on exit; no tracked file is written outside the contract files and fixture directory. Each
invocation runs one caller or the one benchmark and does not run the wider suite; MH8 runs its caller in
separate fresh processes for its measured arm, refusing-route arm, and positive-control mode.

### Base absence observations

When `LeanIn/Runtime/LaneHandoff/Mpsc.lean` or `c/lane_handoff_mpsc.c` is absent, for example on the base
revision `76c0340` in an isolated throwaway copy, the fixture runs the full-absence base observation instead of
a scenario for the `base`, `MH1`, `MH5`, and `MHB1` selectors. The selector `base` is accepted for this mode;
`MH1`, `MH5`, and `MHB1` also keep the observation mode when the candidate sources are absent, and role 1 also
checks that `tests/mpsc-handoff/bench.sh` and `tests/mpsc-handoff/bench.md` are absent (`benchShPresent=0`,
`benchMdPresent=0`). `MH6` does **not** use the full-absence mode: on a tree with candidate sources absent it
builds the existing targets (`LeanIn:static netuv pinned_cell lane_handoff_common`), links the MH6 preservation
caller without `-llane_handoff_mpsc`, runs it, and exits `0`/`1`/`2` on its unchanged-behaviour record. `MH2`,
`MH3`, `MH4`, and `MH8` are setup errors on a source-absent tree; the first three require `base-i2`/`base-i3`
below and `MH8` requires a tree with the candidate sources present. The fixture
builds `LeanIn:static`, `netuv`, `pinned_cell`, and `lane_handoff_common`, runs the compile and file/grep
detectors described in the base-observation roles, prints the separate `mh|role=...` records, and exits `3`. A
check that the candidate sources are present but report absent, or that the existing-module control fails, is a
setup failure (exit `2`), never a scenario result. In an archive copy without `.git`, set `MH_BASE_COMMIT` to the
revision being observed; otherwise the fixture reads `git rev-parse HEAD`.

When the post-I1 candidate sources are present but the I2 additions are absent, for example on the post-I1
commit `c005f8d` in an isolated throwaway copy, run the separate selector `base-i2`. It records the MH2/MH3
absence evidence on the I1 surface and exits `3`; it is not the `76c0340` full-absence mode. The fixture
requires `LeanIn/Runtime/LaneHandoff/Mpsc.lean` and `c/lane_handoff_mpsc.c` present and
`LeanIn/Runtime/LaneHandoff/MpscControl.lean` absent, builds `LeanIn:static`, `netuv`, `pinned_cell`,
`lane_handoff_common`, and `lane_handoff_mpsc`, runs the post-I1 compile and file/grep detectors in separate
named roles, prints the three
`stage=post-i1` role records, and exits `3`. Run it from the repository root of the isolated archive with
`MH_BASE_COMMIT` naming the observed post-I1 revision.

When the post-I2 candidate sources are present but the I3 additions are absent, for example on the post-I2
commit `e18424d` in an isolated throwaway copy, run the separate selector `base-i3`. It records the MH4 absence
evidence on the I2 surface and exits `3`; it is not the `76c0340` full-absence mode or the `c005f8d` `base-i2`
mode. The fixture requires `LeanIn/Runtime/LaneHandoff/Mpsc.lean` and `c/lane_handoff_mpsc.c` present and
`LeanIn/Runtime/LaneHandoff/MpscControl.lean` absent, builds `LeanIn:static`, `netuv`, `pinned_cell`,
`lane_handoff_common`, and `lane_handoff_mpsc`, runs the post-I2 compile and file/grep detectors in separate
named roles, prints the three `stage=post-i2` role records, and exits `3`. Run it from the repository root of
the isolated archive with `MH_BASE_COMMIT` naming the observed post-I2 revision.

The fixture never stages a cut or manufactures a failure. An absent boundary is reported by the base absence
observation and its contract is accepted only when the same contract runs green on the final bytes. When the
candidate sources are present, `MH1`–`MH6`, `MH8`, and `MHB1` dispatch normally, and the base selectors are setup errors
unless run on their named isolated base trees (`base-i2` at `c005f8d`, `base-i3` at `e18424d`).

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds |
| `1` | the selected scenario's own `Then` relation does not hold |
| `2` | a setup failure before the scenario's `Then`: the library, archive, caller, or probe did not build, compile, or link; the caller exited nonzero; a record is absent, repeated, or malformed; a staged premise or same-run positive control did not hold; or the watchdog expired |
| `3` | a base absence observation ran: for `base`/`MH1`/`MH5`/`MHB1` on a tree whose candidate sources are absent, the `76c0340` absence-evidence, detector-validity-control, and equivalent-exposure-check records are printed; for `base-i2` on the post-I1 surface, the three `stage=post-i1` role records are printed; for `base-i3` on the post-I2 surface, the three `stage=post-i2` role records are printed. No scenario assertion is reported |

Exit `2` is never a check result: the run did not reach the scenario's own `Then`. A compile, link, run,
watchdog, or positive-control failure is named as a setup failure and never reported as an assertion failure.
Exit `3` is a base absence observation (full-absence, post-I1, or post-I2), not a scenario red and not a setup failure.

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
  `LeanIn/Runtime/LaneHandoff/MpscControl.lean`, and `c/lane_handoff_mpsc.c` absent and
  `tests/mpsc-handoff/bench.sh` and `tests/mpsc-handoff/bench.md` absent (`benchShPresent=0`,
  `benchMdPresent=0`); `grep` over `LeanIn/` and `c/` finds zero matches for `LaneHandoff.Mpsc`, `MpscControl`,
  and `np_lane_mpsc_`; and `lakefile.lean` has no `lane_handoff_mpsc` target.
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

### Post-I2 base-observation roles (`base-i3`, for MH4 at `e18424d`)

- **Absence evidence (role 1).** The same compile detector refuses a temporary caller referencing
  `Mpsc.sealData`, `Mpsc.sealControl`, `Mpsc.finish`, `Mpsc.drainSettled`, `Mpsc.phase`,
  `Mpsc.tryOfferControl`, `Mpsc.offerControl`, `Mpsc.takeControl`, and `Mpsc.controlWaiterCount`; the file
  detector finds `LeanIn/Runtime/LaneHandoff/Mpsc.lean` and `c/lane_handoff_mpsc.c` present and
  `LeanIn/Runtime/LaneHandoff/MpscControl.lean` absent; and `grep` over `LeanIn/` and `c/` finds zero matches
  for those I3 symbols and zero `MpscControl`. The separate
  `mh|role=absence-evidence-post-i2|stage=post-i2|...` record carries the refusal and zero-count fields.
- **Detector-validity control (role 2).** The same compile detector accepts a caller using the post-I2 surface
  `Mpsc.new`/`Mpsc.tryOffer`/`Mpsc.offer`/`Mpsc.attachOwner`/`Mpsc.awaitOwner`/`Mpsc.takeDataBatch`/
  `Mpsc.settleInFlight`/`Mpsc.destroy`/`dataCount`/`controlCount`/`inFlight`/`ownerArmed`/
  `ownerWakeRefusedCount`/`dataWaiterCount`; the same file/grep detector finds those definitions,
  `np_lane_mpsc_`, and the `lane_handoff_mpsc` lakefile target. The
  `mh|role=detector-validity-control-post-i2|stage=post-i2|...` record proves the detector distinguishes
  absent from present on the post-I2 tree.
- **Equivalent exposure under another name.** At `e18424d`, positive grep matches over `LeanIn/` and `c/`
  confirm the existing `Task.Sync.Channel` close/drain surface, `ParkedLane.Home`/`Ticket`, `PinnedCell`,
  `Core.WakeTarget`, and `Task.Ctx.ownerWake?` surfaces; none provides an equivalent independent bounded MPSC
  control queue with separate data/control admission cuts, `ClosePhase`, `FinishOutcome`, and drain-settled
  close boundary. The same zero counts for the I3 symbols and `MpscControl` establish no base surface exposes
  the intended boundary under another name. The `mh|role=equivalent-exposure-check-post-i2|stage=post-i2|...`
  record carries the positive surface counts and the zero I3-symbol counts. No reconstructed cut or waiver
  applies; the approved contract must be pinned and green on the final bytes.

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

### MH4 — Typed close, drain-before-exit, and accepted-item settlement

**Actor.** Data and control producers plus one owner consumer/awaiter on a metered two-worker executor (owner
on worker 0 through `Runtime.runFresh`; shared producer tasks on carrier 1 through `Runtime.spawnShared` and
`Runtime.startCarriersFrom`).

**Boundary.** The exact post-I3 public surface: `Mpsc.new`, `Mpsc.tryOffer`, `Mpsc.tryOfferControl`,
`Mpsc.offer`, `Mpsc.offerControl`, `Mpsc.takeDataBatch`, `Mpsc.takeControl`, `Mpsc.settleInFlight`,
`Mpsc.sealData`, `Mpsc.sealControl`, `Mpsc.finish`, `Mpsc.drainSettled`, `Mpsc.phase`,
`Mpsc.attachOwner`/`Mpsc.awaitOwner` (for the phase-transition check), `Mpsc.destroy`, `Mpsc.dataCount`,
`Mpsc.controlCount`, `Mpsc.inFlight`, `Mpsc.dataWaiterCount`, `Mpsc.controlWaiterCount`, and
`ClosePhase`/`FinishOutcome`/`TakeOutcome`/`BatchOutcome`/`OfferOutcome`/`OwnerReady`. No `MpscControl`
(priority turn/keepalive is I4) and no owner-wake/refusal assertions appear. No timing is asserted; waits are
watchdog-bounded public-observation/task-handle polling.

**Given.** `q <- Mpsc.new 2 2` with a dummy strict owner route attached (its push is never expected to be
invoked in this scenario's await checks), data capacity 2 and control capacity 2 independent; a separate
destroy queue `qD <- Mpsc.new 1 1`; and a separate in-flight destroy queue `qI <- Mpsc.new 2 2`.

**When.** In one caller run:

1. `phase q` returns `.open`; fill data with `10,20` via `tryOffer` and control with `100,200` via
   `tryOfferControl` (`dataCount=controlCount=2`); a third data `tryOffer 30` returns `.full` and a third
   control `tryOfferControl 300` returns `.full` with counts unchanged.
2. Start a parked data producer `offer q 30` and a parked control producer `offerControl q 300`; wait
   `dataWaiterCount q >= 1` (`dataParkedCount`) and `controlWaiterCount q >= 1` (`controlParkedCount`).
3. `sealData q`: `phase q = .closing`; the parked data producer wakes and settles `.closed`
   (`dataSealParkedOutcome=closed`), `dataCount` remains 2, `dataWaiterCount q = 0`, and the parked control
   producer remains parked (`controlWaiterAfterDataSeal=1`); a new `tryOffer q 30` returns `.closed`;
   `finish q` returns `.notSealed`; `awaitOwner q` returns `.work`.
4. `sealControl q`: `phase q = .closing`; the parked control producer wakes and settles `.closed`
   (`controlSealParkedOutcome=closed`), `controlWaiterCount q = 0`, and accepted control items remain queued;
   a new `tryOfferControl q 400` returns `.closed`; `drainSettled q = false`; `finish q` returns `.blocked`.
5. Drain with typed observations: `takeDataBatch q 1` returns `10` (`firstDataBatch=10`), settle 1;
   `takeDataBatch q 1` returns `20` (`secondDataBatch=20`), settle 1; `takeControl q` returns `.item 100`
   (`firstControlItem=100`), settle 1; `takeControl q` returns `.item 200` (`secondControlItem=200`), leaving
   `inFlight=1`; assert `drainSettled q = false` while in-flight (`drainSettledWithInFlight=false`) and
   `finish q = .blocked` (`finishWithInFlight=blocked`); settle 1 (`inFlight=0`), then `drainSettled q = true`
   (`drainSettledFinal=true`).
6. Before finish, with both cuts sealed, queues empty, in-flight 0, and not yet closed: `awaitOwner q` returns
   `.sealed` (`awaitBeforeFinish=sealed`). Then `finish q` returns `.settled` (`finishFinal=settled`),
   `phase q = .closed` (`phaseFinal=closed`), repeated `finish q` returns `.settled` (`finishRepeat=settled`),
   `awaitOwner q` returns `.closed` (`awaitAfterFinish=closed`), and late `tryOffer q 50`/`tryOfferControl q 500`
   return `.closed` (`lateDataOutcome=closed`, `lateControlOutcome=closed`).
7. Destroy release for control: in `qD`, offer control `700`, park `offerControl qD 800`, wait
   `controlWaiterCount qD >= 1` (`destroyControlParkedCount`); call `Mpsc.destroy qD`; the parked control
   producer settles `.closed` (`destroyControlOutcome=closed`), `controlWaiterCount qD = 0`,
   `phase qD = .closed` (`destroyPhase=closed`), late `tryOfferControl qD 900` returns `.closed`
   (`destroyLateOutcome=closed`), and a repeated `Mpsc.destroy qD` succeeds (`destroySecond=ok`).
8. Finish with an outstanding in-flight batch after destroy: in `qI`, offer data `10,20`; `takeDataBatch qI 2`
   returns `.batch [10,20]` with `inFlight=2` and `dataCount=0`; call `Mpsc.destroy qI`; assert
   `phase qI = .closed` (`destroyInflightPhase=closed`), `drainSettled qI = false`
   (`drainSettledAfterDestroyInFlight=false`), and `finish qI` returns `.blocked`
   (`finishAfterDestroyInFlight=blocked`) while the batch is still in flight; settle 2 (`inFlight=0`), then
   `drainSettled qI = true` (`drainSettledAfterDestroySettled=true`), `finish qI` returns `.settled`
   (`finishAfterDestroySettled=settled`), repeated `finish qI` returns `.settled`
   (`finishAfterDestroyRepeat=settled`), and phase remains `.closed`.

**Then.** Parse the one record and assert: staged premise counts `dataParkedCount >= 1`,
`controlParkedCount >= 1`, `destroyControlParkedCount >= 1`; `initPhase = open`, `dataCountInitial = 2`,
`controlCountInitial = 2`, `dataFullOutcome = full`, `controlFullOutcome = full`; `sealDataPhase = closing`,
`dataSealParkedOutcome = closed`, `dataWaiterAfterSeal = 0`, `controlWaiterAfterDataSeal = 1`,
`dataAfterSealOutcome = closed`, `finishAfterDataSeal = notSealed`, `awaitAfterDataSeal = work`;
`sealControlPhase = closing`, `controlSealParkedOutcome = closed`, `controlWaiterAfterSeal = 0`,
`controlAfterSealOutcome = closed`, `drainSettledAfterBothSeal = false`, `finishAfterBothSeal = blocked`;
`firstDataBatch = 10`, `secondDataBatch = 20`, `firstControlItem = 100`, `secondControlItem = 200`,
`drainSettledWithInFlight = false`, `finishWithInFlight = blocked`, `drainSettledFinal = true`;
`awaitBeforeFinish = sealed`, `finishFinal = settled`, `phaseFinal = closed`, `finishRepeat = settled`,
`awaitAfterFinish = closed`, `lateDataOutcome = closed`, `lateControlOutcome = closed`; and
`destroyControlOutcome = closed`, `controlWaiterAfterDestroy = 0`, `destroyPhase = closed`,
`destroyLateOutcome = closed`, `destroySecond = ok`; and `destroyInflightPhase = closed`,
`drainSettledAfterDestroyInFlight = false`, `finishAfterDestroyInFlight = blocked`,
`drainSettledAfterDestroySettled = true`, `finishAfterDestroySettled = settled`,
`finishAfterDestroyRepeat = settled`. Every accepted data/control item drains exactly once before final
settlement; refused offers never appear; `drainSettled = true` and `finish = .settled` hold only after both
seals, control empty, data empty, and `inFlight = 0` — including on the destroyed path — each with earlier
positive nonzero/in-flight controls.

**Why.** Accepted items must remain drainable after their admission cut is sealed; both independent seals must
release their own parked producers with `.closed`; `drainSettled`/`finish` must refuse while any accepted item
or in-flight owner batch remains; repeated finish and await must be typed and idempotent; and destroying a queue
must release its parked control producers, report closed phase, refuse late control offers, and still block
finish until an outstanding in-flight batch is settled.

**Expected record.**

```text
mh|scenario=MH4|initPhase=open|dataCountInitial=...|controlCountInitial=...|dataFullOutcome=full|controlFullOutcome=full|dataParkedCount=...|controlParkedCount=...|sealDataPhase=closing|dataSealParkedOutcome=closed|dataWaiterAfterSeal=0|controlWaiterAfterDataSeal=1|dataAfterSealOutcome=closed|finishAfterDataSeal=notSealed|awaitAfterDataSeal=work|sealControlPhase=closing|controlSealParkedOutcome=closed|controlWaiterAfterSeal=0|controlAfterSealOutcome=closed|drainSettledAfterBothSeal=false|finishAfterBothSeal=blocked|firstDataBatch=...|secondDataBatch=...|firstControlItem=...|secondControlItem=...|drainSettledWithInFlight=false|finishWithInFlight=blocked|drainSettledFinal=true|awaitBeforeFinish=sealed|finishFinal=settled|phaseFinal=closed|finishRepeat=settled|awaitAfterFinish=closed|lateDataOutcome=closed|lateControlOutcome=closed|destroyControlParkedCount=...|destroyControlOutcome=closed|controlWaiterAfterDestroy=0|destroyPhase=closed|destroyLateOutcome=closed|destroySecond=ok|destroyInflightPhase=closed|drainSettledAfterDestroyInFlight=false|finishAfterDestroyInFlight=blocked|drainSettledAfterDestroySettled=true|finishAfterDestroySettled=settled|finishAfterDestroyRepeat=settled|done=1
```

**Base-observation roles.** On the post-I2 base `e18424d` via `base-i3`: role-1 absence evidence is the
compile detector refusing a caller referencing `Mpsc.sealData`/`Mpsc.sealControl`/`Mpsc.finish`/
`Mpsc.drainSettled`/`Mpsc.phase`/`Mpsc.tryOfferControl`/`Mpsc.offerControl`/`Mpsc.takeControl`/
`Mpsc.controlWaiterCount`, file/grep zero matches for those symbols and `MpscControl`, and `MpscControl.lean`
absent; role-2 detector-validity control is the same compile detector accepting the post-I2 surface
(`Mpsc.new`/`tryOffer`/`offer`/`attachOwner`/`awaitOwner`/`takeDataBatch`/`settleInFlight`/`destroy`/counts and
observations) and file/grep finding those definitions, `np_lane_mpsc_`, and the `lane_handoff_mpsc` lakefile
target; equivalent exposure over `Task.Sync.Channel` close/drain, `ParkedLane.Home`/`Ticket`, `PinnedCell`,
`Core.WakeTarget`, and `Task.Ctx.ownerWake?` finds no equivalent independent bounded MPSC control
queue/seal/phase/drain-settled boundary. Green on the post-I3 worktree. Mock shape: none external; a dummy
strict owner route for `attachOwner`/`awaitOwner`, with no fallback/wake assertion here.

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

### MH6 — `ParkedLane.Home` and `Task.Sync.Channel` unchanged

**Actor.** A compiled Lean consumer importing only `LeanIn.Runtime.Net` and `LeanIn.Task.Sync` (no
`Mpsc`, `MpscControl`, or `Core` import).

**Boundary.** The public `Task.Sync.Channel.new`/`trySend`/`tryRecv`/`close` and
`ParkedLane.Home.new`/`tryOffer`/`close` operations, with no Mpsc surface involved.

**Given.** `home <- ParkedLane.Home.new 2`; `ch <- Task.Sync.Channel.new Nat 1`; the no-push route
`fun _ => pure ()`.

**When.** In one caller run: `home.tryOffer 5`; `home.close`; `home.tryOffer 6`; `ch.trySend 5 noPush`;
`ch.tryRecv noPush`; `ch.tryRecv noPush` (empty); `ch.close`; `ch.trySend 6 noPush`; `ch.tryRecv noPush`.

**Then.** Parse the one record and assert `homeOffer1=offered`, `homeOffer2=closed`, `channelSend=sent`,
`channelRecvClass=value`, `channelRecvValue=5`, `channelRecvEmpty=empty`, `channelSendClosed=closed`,
`channelRecvClosed=closed` — the same outcomes as HCORE C5. Values are bound to their named record fields and
enumerated before the exact comparison.

**Why.** The MPSC work must leave the existing public `ParkedLane.Home` mailbox/ticket/lane behaviour and
`Task.Sync.Channel` bounded send/recv/close behaviour unchanged.

**Base observation and classification.** `focused alternative`: the boundary exists at base `76c0340` and is
already green; the criterion asserts preservation of existing semantics, so no pre-fix failure is possible or
meaningful, and there is no scenario red. The focused check is this same pinned scenario run green against an
isolated `76c0340` archive (fixture bytes copied in; source unchanged, existing targets built, caller linked
without `-llane_handoff_mpsc`) and against the final tree. On a candidate-present tree the same caller runs with
the candidate archive linked.

**Mock shape.** None.

**Expected record.**

```text
mh|scenario=MH6|homeOffer1=offered|homeOffer2=closed|channelSend=sent|channelRecvClass=value|channelRecvValue=5|channelRecvEmpty=empty|channelSendClosed=closed|channelRecvClosed=closed|done=1
```

### MH8 — Two owner waiters, strict route wake, refusal, and Join-free deterministic counts

**Actor.** A public caller acting on the main test thread with two synthetic `Task.Ctx.unbound` contexts, each
carrying its own public `Task.Cancel.new` token and continuation sink; a fresh-process fixture-owned
positive-control mode using public `Task.Join.new`, `Task.Join.onReady`, `Task.Join.resolveFirst`, and
`Task.Cancel.watch`; callgrind function-call counts collected by the fixture for the same executable bytes.

**Boundary.** Public `Mpsc.new`, `Mpsc.attachOwner` with a strict `LaneHandoff.WakeTarget.owner` route,
`Mpsc.awaitOwner` (`Task.Async.step`), `Mpsc.tryOffer`, `Mpsc.takeDataBatch`, `Mpsc.settleInFlight`,
`Mpsc.ownerWakeRefusedCount`, `Mpsc.destroy`, and public `Task.Item.fireWith`, `Task.Cancel.new`, and
`Task.Ctx.unbound` (whose synthetic contexts carry no `ownerStop` capability); no private field, ring, waiter
list, or native pointer is read, and the measured arm creates no `Task.Join` of its own and no executor spawn.
The strict route is a fixture `RouteLog`/`Sink` pair whose owner push records and accepts items while its
fallback increments a separate counter. External deterministic measurement is `valgrind --tool=callgrind`
symbol counting with the symbols `lp_leanin_LeanIn_Task_Join_new___redArg`/`...Join_new`,
`lp_leanin_LeanIn_Task_Join_onReady___redArg`/`...Join_onReady`,
`lp_leanin_LeanIn_Task_Join_resolveFirst_x3f___redArg`/`...Join_resolveFirst_x3f`, and
`lp_leanin_LeanIn_Task_Cancel_watch`/`...Cancel_watch___redArg`.

**Given.** A capacity-1 data and capacity-1 control `Mpsc.new 1 1` queue with an attached strict owner route;
two `Task.Ctx.unbound` contexts with distinct tokens and sinks, both with no `ownerStop`; both continuation
closures initially unrun. The refusing-route arm uses a separate capacity-1 queue whose owner push returns
`.refused` and whose fallback counts calls.

**When.** In the measured fresh process: step `Mpsc.awaitOwner q` with each continuation and context, leaving
both parked; one accepted `Mpsc.tryOffer q 7`; fire the one route wake item and then both delivered
continuation items from the two sinks; drain the accepted item with `takeDataBatch`/`settleInFlight`; offer
`Mpsc.tryOffer q 8` with no waiter parked; destroy the queue. In the refusing-route fresh process: attach the
refusing route, park one owner waiter, perform one accepted `tryOffer`, observe the refused count, fallback
count, and continuation count, cancel the token, and destroy the queue. In the positive-control fresh process:
create a `Task.Join`, register one waiter with `onReady`, register one explicit `Task.Cancel.watch`, resolve
with `resolveFirst`, and fire the delivered item. Each fresh process runs once under the fixture watchdog; the
measured and positive-control processes run under callgrind.

**Then.** Parse the one `mh|scenario=MH8|...|done=1` record, the one `mh|scenario=MH8REFUSE|...|done=1`
record, and the one `mh|scenario=MH8CONTROL|done=1` control line. Assert the public behavior fields exactly:
`ownerAttach=yes`, `syntheticOwnerStop=none`, `twoOwnerWaitersParked=yes`, `ownerOfferOutcome=accepted`,
`ownerWakePushes=1`, `ownerWakeReady0=work`, `ownerWakeReady1=work`, `ownerContinuationCount=2`,
`fallbackCalls=0`, `noWaiterOfferOutcome=accepted`, `noWaiterWakeDelta=0`; and the refusal arm:
`ownerAttach=yes`, `waiterParked=yes`, `offerOutcome=accepted`, `routePushes=1`, `refusedCount=1`,
`fallbackCalls=0`, `continuationCount=0`. Assert the positive-control counts are each at least `1`
(`controlJoinNew>=1`, `controlJoinOnReady>=1`, `controlJoinResolveFirst>=1`, `controlCancelWatch>=1`), then
the measured two-waiter no-stop counts exactly: `joinNew=0`, `joinOnReady=0`, `joinResolveFirst=0`,
`cancelWatch=2`. Destroy/seal/close and cancel preservation remain covered by `MH3`/`MH4`/`OA5`/`OA7` reruns,
not re-asserted here. Owner-origin versus foreign `commitSettlement` is not observable in this synthetic
no-stop context (no `ownerStop` or executor capability) and is recorded as an observable limit, covered by
`MH3`/`OA5`/`OA7`/`SJ4` reruns.

**Why.** The owner-wake path must wake every parked owner waiter through one strict route push per arm without
allocating a Join cell or second cancellation watch per waiter, and must refuse without fallback and without
admitting a continuation. The public behavior fields bind every outcome to its named record field, and the
callgrind counts prove the Join-free and single-watch property deterministically in a fresh process whose
symbol matcher is validated on the public `Task.Join`/`Task.Cancel` positive control.

**Base observation and classification.** `red` at the nominated base
`07efc11c34d0b58a8ae90d50e45141516629be51`: the public `Mpsc` boundary exists at that revision, and the same
two contract files run against an isolated `07efc11` archive pass the public and refusal behavior fields while
the base two-waiter no-stop arm records `joinNew=2`, `joinOnReady=2`, `joinResolveFirst=2`, `cancelWatch=4`.
The scenario's own `Then` count assertion therefore fails with exit `1`; no cut or reconstruction is staged.

**Mock shape.** Public `Mpsc`, `LaneHandoff.WakeTarget`, `Task.Ctx.unbound`, `Task.Cancel`, `Task.Item.fireWith`,
and fixture `Sink`/`RouteLog` counters; the refusing route returns `.refused` and counts fallback calls; the
positive control uses public `Task.Join`/`Task.Cancel`; external deterministic measurement is
`valgrind --tool=callgrind` symbol count; no live clock, network, model, or timing threshold. Synchronization
uses only synchronous ordered steps and firing under the fixture watchdog.

**Expected records.**

```text
mh|scenario=MH8|ownerAttach=yes|syntheticOwnerStop=none|twoOwnerWaitersParked=yes|ownerOfferOutcome=accepted|ownerWakePushes=1|ownerWakeReady0=work|ownerWakeReady1=work|ownerContinuationCount=2|fallbackCalls=0|noWaiterOfferOutcome=accepted|noWaiterWakeDelta=0|joinNew=0|joinOnReady=0|joinResolveFirst=0|cancelWatch=2|controlJoinNew=1|controlJoinOnReady=1|controlJoinResolveFirst=1|controlCancelWatch=2|done=1
mh|scenario=MH8REFUSE|ownerAttach=yes|waiterParked=yes|offerOutcome=accepted|routePushes=1|refusedCount=1|fallbackCalls=0|continuationCount=0|done=1
mh|scenario=MH8CONTROL|done=1
```

### MHB1 — MPSC dispatch versus Channel/Home connection-dispatch benchmark

**Actor.** `tests/mpsc-handoff/bench.sh`, which compiles a temporary Lean driver once under `mktemp -d` using
only public APIs and runs one child process per arm.

**Boundary.** Public `Mpsc`/`MpscControl`, `Task.Sync.Channel`, `ParkedLane.Home`/`ParkedLane.attach`/
`Ticket.await`, `Runtime.runFresh` on a two-worker executor (owner on worker 0, shared producers on carrier 1),
`Runtime.spawnShared`, and `IO.monoNanosNow` measurement sampling.

**Given.** Default knobs `MHB_PRODUCERS=4`, `MHB_ITEMS=1000` per producer (total items `4000`),
`MHB_REPEATS=3`, `MHB_CAPACITY_PARK=4`; hot capacity is the total item count (`4000`). Each producer submits
identified `(producer, seq, payload)` records `seq=1..K` in order. One invocation runs repeats `1..R` × six arms
interleaved in canonical order: `mpsc-hot`, `channel-hot`, `home-hot`, `mpsc-park`, `channel-park`, `home-park`.

**When.** Each arm child prints one `bench|...` row and exits `0` only if every item was dispatched/completed
once with per-producer FIFO verified; `mpsc-hot` uses large capacity with no owner route attached or armed,
`mpsc-park` uses capacity 4 with `tryOffer`→blocking `offer` and a counting wrapper around the real
`WakeTarget.ofCtx` owner push with `awaitOwner`/`MpscControl.turn` draining, Channel arms use
`trySend`→blocking `send` on full and `tryRecv`/`recv`, and Home arms use `tryOffer`→blocking `offer` on full
with `ParkedLane.attach` lane verification and `Ticket.await` ticket completion. The fixture invokes
`bash tests/mpsc-handoff/bench.sh` once with those default knobs, captures all `6*3` raw rows, strictly parses
the required prefix and optional fields in the exact order, validates them, forwards the raw rows to stdout, and
prints the summary line.

**Then.** Row fields, exact order: required prefix
`bench|protocol=1|repeat=<R>|scenario=mpsc-dispatch|mode=cps|iterations=<totalItems>|wallNs=<N>|nsPerOp=<N>|processWallMs=<N>|processCpuUserMs=<N>|processCpuSysMs=<N>|processCpuMs=<N>|cores=<N>|pinning=<list>|commit=<sha>|kernel=<release>|cpuPlatform=<model>|loadBefore=<1/5/15>|loadAfter=<1/5/15>`,
then optional fields exactly
`arm=<arm>|workers=2|producers=<P>|itemsPerProducer=<K>|capacity=<C>|dispatched=<P*K>|completed=<P*K>|verified=1|fifo=per-producer|slowPathEntries=<N>|wakePushes=<N>|wakeRefusals=<N>|samples=<P*K>|p50Ns=<N>|p99Ns=<N>|p999Ns=<N>`.
Assert `protocol=1`, `scenario=mpsc-dispatch`, `mode=cps`, arm/repeat/knob order and values,
`dispatched=completed=iterations`, `verified=1`, `fifo=per-producer`, `samples=iterations`,
`nsPerOp=floor(wallNs/iterations)`, `processCpuMs=processCpuUserMs+processCpuSysMs`, `cores>=1`,
`p50Ns<=p99Ns<=p999Ns`, `wakeRefusals=0`, hot arms `slowPathEntries=0`, and `mpsc-hot` `wakePushes=0`. Park arms
do not assert timing or a positive slow-path count, and no timing threshold is asserted anywhere. Required
fields, optional field semantics, arm shapes, measurement boundaries, and limits are documented in
`tests/mpsc-handoff/bench.md`; measured rows and numbers are reported in the run report/journal, not here.

**Why.** A paired, interleaved invocation must compare MPSC connection-dispatch handoff against the Channel and
Home baselines on the same shape, separate hot from slow/park paths, and verify every item exactly once in
per-producer FIFO order without claiming a speedup from unpaired or host-dependent readings.

**Base observation and classification.** `new surface` at `76c0340`: at that revision `Mpsc.lean`,
`MpscControl.lean`, `c/lane_handoff_mpsc.c`, the `lane_handoff_mpsc` target, and the
`tests/mpsc-handoff/bench.sh`/`bench.md` driver files are absent, so no MPSC dispatch arm exists under any name;
role 1 records the full-absence observation (including `benchShPresent=0`/`benchMdPresent=0`), role 2 records
the Core/PinnedCell/Net/Channel/Home detector control, and the equivalent-exposure check notes the existing
`perfDispatch`/`perfWorkloads` Channel/Home shapes carry no MPSC arm. On a tree with candidate sources absent
selector `MHB1` runs that full-absence observation and exits `3`. On the candidate-present tree `MHB1` runs the
benchmark, verifies its rows, prints the summary, and exits `0`. The driver prints only rows (no timing
assertion); the fixture exits `2` on setup/malformed/absent/repeated records and `1` on a row relation failure.
A `bench.sh` verification failure (driver exit `1`) maps to an assertion failure (fixture exit `1`), while a
`bench.sh` setup failure or structural record fault (driver exit `2`), an unexpected exit status, or the host
watchdog is a setup failure (fixture exit `2`).

**Mock shape.** None; the only fake is the benchmark's counting wrapper closure around the real captured owner
push in `mpsc-park` (the shared fallback is never stored), and `mpsc-hot` attaches no owner route at all.

**Expected summary.**

```text
mpsc-handoff-contract|MHB1|arms=6|repeats=3|verified=1|done=1
```
