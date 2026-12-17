# The MPSC control-priority layer — public boundary, bounded turns, keepalive, and control ownership

This contract pins the public promises of the post-I4 `LeanIn.Runtime.LaneHandoff.MpscControl` module, the
control-queue operations of `LeanIn.Runtime.LaneHandoff.Mpsc`, and the post-I4 public type boundary. The queue
is opaque; `MpscControl` is a thin policy layer over the public `Mpsc` operations and imports only `Mpsc` and
`Core`. Its public surface is `TurnResult {control, data, keepaliveDue, phase}` deriving `Repr` and `Inhabited`,
`keepaliveDue (now deadline : Nat) : Bool`, and
`turn (q : @& Mpsc) (maxControl maxData : Nat) (keepaliveDue : Bool) : IO (TurnResult γ α)`.

Every scenario acts at a public boundary. MH7 compiles and runs a consumer importing only
`LeanIn.Runtime.LaneHandoff.Mpsc` and `LeanIn.Runtime.LaneHandoff.MpscControl`; it exercises exhaustive matches
over `OfferOutcome`, `TakeOutcome`, `ClosePhase`, `OwnerReady`, `BatchOutcome`, and `FinishOutcome`, `TurnResult`
field projections, `keepaliveDue`, a typed `turn` call on an empty open queue, and capacity refusal for zero and
out-of-range capacities. MC1–MC3 exercise independent capacities, bounded control-before-data turns, keepalive as
an owner-local flag, and control-priority shutdown arbitration. MC4 exercises control producer park, cancel,
wake, and seal release on the post-I3 Mpsc surface. MC5 compiles the public module with a temporary native probe
payload class generated under the fixture's temporary directory and observes control-slot ownership, marking,
tombstone, and finalizer behaviour through the probe's own tag, MT flag, reference count, and finalizer count.
No scenario reads source text, a private field, or a native pointer, and no scenario reaches a network service,
a language model, or a live clock. Watchdogs bound hangs as setup failures, never as `Then` outcomes.

## Scenarios

### MH7 — Public module and type boundary compiles against HCORE

- **Actor.** A compiled Lean consumer of `LeanIn.Runtime.LaneHandoff.Mpsc` and
  `LeanIn.Runtime.LaneHandoff.MpscControl`.
- **Boundary.** The public imports and signatures listed above: `TurnResult {control, data, keepaliveDue, phase}`
  deriving `Repr`/`Inhabited`; `keepaliveDue (now deadline : Nat) : Bool`;
  `turn (q : @& Mpsc) (maxControl maxData : Nat) (keepaliveDue : Bool) : IO (TurnResult γ α)`; and all post-I3
  `Mpsc` operations. The scenario also compiles exhaustive matches over `OfferOutcome`, `TakeOutcome`,
  `ClosePhase`, `OwnerReady`, `BatchOutcome`, and `FinishOutcome`, `TurnResult` field projections, and
  compile-time positive and negative type probes; no constructor, record field, or eliminator exposes the
  private `Mpsc` shell.
- **Given.** The public modules built from the worktree; compile-time positive probes that exhaustively match
  every public inductive, project `TurnResult` fields, type `keepaliveDue`, and type `turn : IO`; negative
  compile probes that reject `Mpsc.mk`, a mis-typed `TurnResult.control` projection, and `turn` as a `BaseIO`
  action. These probes are setup checks and are not record fields.
- **When.** The consumer runs one caller that creates `Mpsc.new 2 2` and records `validQueue`, attempts
  `Mpsc.new 0 1`, `Mpsc.new 1 0`, `Mpsc.new 18446744073709551616 1`, and
  `Mpsc.new 1 18446744073709551616`, evaluates `MpscControl.keepaliveDue 10 10` and
  `MpscControl.keepaliveDue 9 10`, and calls `MpscControl.turn (γ := Nat) (α := Nat) q 2 2 false` on the empty
  open queue.
- **Then.** The public types and signatures resolve as declared; no eliminator exposes private fields or the
  native shell; zero and out-of-range data/control capacities throw `IO.Error.userError` naming the data or
  control capacity; `keepaliveDue 10 10` is true and `keepaliveDue 9 10` is false; the typed `turn` on an empty
  open queue returns empty `control` and `data`, `keepaliveDue=false`, and phase `open`.
- **Why.** The I4 module must expose the declared public surface without leaking the private queue shell, and
  its capacity refusal and owner-local due predicate must be usable by a consumer importing only the public
  modules.
- **Base observation.** `Reachability: new surface` at post-I3 commit **`abdc354`** via selector `base-i4`:
  role 1 (`absence-evidence-post-i3`) refuses `import LeanIn.Runtime.LaneHandoff.MpscControl` and references to
  `MpscControl.turn`/`MpscControl.keepaliveDue`/`TurnResult`, with `MpscControl.lean` absent and zero grep
  matches for `MpscControl`, `TurnResult`, and `keepaliveDue` in `LeanIn/` and `c/`; role 2
  (`detector-validity-control-post-i3`) accepts `import LeanIn.Runtime.LaneHandoff.Mpsc` and the post-I3 `Mpsc`
  surface on the same compile detector and finds its definitions, `np_lane_mpsc_`, and the `lane_handoff_mpsc`
  target; the equivalent-exposure check records `Task.Sync.Channel`, `ParkedLane.Home`/`Ticket`, `PinnedCell`,
  `Core.WakeTarget`, and `Task.Ctx.ownerWake?` present but no priority-turn/keepalive boundary.
- **Mock shape.** None.
- **Expected record.** One line, exact field order:

```text
mc|scenario=MH7|validQueue=ok|zeroDataRefused=1|zeroControlRefused=1|hugeDataRefused=1|hugeControlRefused=1|zeroDataNamesCapacity=1|zeroControlNamesCapacity=1|dueEqual=true|dueBefore=false|turnType=io|turnControl=none|turnData=none|turnKeepalive=false|turnPhase=open|done=1
```

The shell parses the fields in the order shown, requires the enumerations above, and checks `turnControl` and
`turnData` as positional sequences; the compile-time positive and negative probes are setup checks only.

### MC1 — Independent capacities, bounded control prefix before data, FIFO, and flood resistance

- **Actor.** Producers and an owner using `Mpsc` and `MpscControl`.
- **Boundary.** Public `Mpsc.new`, `tryOffer`, `tryOfferControl`, `takeDataBatch`, `takeControl`,
  `settleInFlight`, `dataCount`, `controlCount`, `phase`, `MpscControl.turn` (`IO (TurnResult γ α)`), and the
  `TurnResult` fields.
- **Given.** Separate `qCap ← Mpsc.new 2 2` for capacity independence and `qTurn ← Mpsc.new 4 4` for the turn
  prefix, boundedness, and flood case so four controls and four data items fit.
- **When.** On `qCap`, offer data `10,20` and then a third data `30`; offer controls `100,101` while data is
  full and then a third control `102`. On `qTurn`, enqueue controls `100,101,102,103` and data `10,11,12,13`,
  call `turn qTurn 2 2 false`, settle 4, call `turn qTurn 2 2 false` again, and settle 4 again. Then refill
  `qTurn` controls to `[201,202,203,204]` and data to `[21,22,23,24]`, call `turn qTurn 2 2 false` twice with
  settle 4 after each, and read the final `inFlight`.
- **Then.** On `qCap` the third data offer is `.full`, both controls `100,101` are accepted independently of the
  full data ring, control `102` is `.full`, and the data/control counts are `2,2`. On `qTurn` the first turn
  returns control `[100,101]` then data `[10,11]`, `keepaliveDue=false`, phase `open`, and remaining counts
  `2,2`; the second returns control `[102,103]` and data `[12,13]` with remaining `0,0`. Under the control flood
  the first turn returns exactly `[201,202]` and then `[21,22]` with remaining `2,2`, bounded to the prefix
  present at turn start and still yielding the non-empty data batch; the second returns `[203,204]` and
  `[23,24]` with remaining `0,0`; final `inFlight` is `0`.
- **Why.** Control priority must use an independent capacity and bounded control-before-data turn without
  starving data or looping unbounded over a control flood, while preserving FIFO order within each class.
- **Base observation.** `Reachability: new surface` at post-I3 commit **`abdc354`** via selector `base-i4`:
  role 1 (`absence-evidence-post-i3`) refuses `import LeanIn.Runtime.LaneHandoff.MpscControl` and the
  `MpscControl.turn`/`keepaliveDue`/`TurnResult` references, with `MpscControl.lean` absent and zero grep
  matches for `MpscControl`, `TurnResult`, and `keepaliveDue`; role 2
  (`detector-validity-control-post-i3`) accepts `import LeanIn.Runtime.LaneHandoff.Mpsc` and the post-I3 `Mpsc`
  surface (`new`/`tryOfferControl`/`takeControl`/etc.) and finds its definitions, `np_lane_mpsc_`, and
  `lane_handoff_mpsc`; the equivalent-exposure check over `Task.Sync.Channel`, `ParkedLane.Home`,
  `PinnedCell`, `Core.WakeTarget`, and `Task.Ctx.ownerWake?` finds no equivalent priority-turn boundary.
- **Mock shape.** None.
- **Expected record.** One line, exact field order:

```text
mc|scenario=MC1|capDataFull=full|capControlAccept1=accepted|capControlAccept2=accepted|capControlFull=full|capDataCountAfterControl=2|capControlCount=2|turn1Control=100,101|turn1Data=10,11|turn1Keepalive=false|turn1Phase=open|remainingControl1=2|remainingData1=2|turn2Control=102,103|turn2Data=12,13|remainingControl2=0|remainingData2=0|flood1Control=201,202|flood1Data=21,22|flood1RemainingControl=2|flood1RemainingData=2|flood2Control=203,204|flood2Data=23,24|flood2RemainingControl=0|flood2RemainingData=0|inFlightAfterSettles=0|done=1
```

The shell parses the fields in the order shown, requires the `OfferOutcome` enumerations for the capacity
fields and `turn1Phase`, and checks each control/data sequence positionally.

### MC2 — Keepalive is owner-internal, not a control item

- **Actor.** An owner using `MpscControl.turn` with the `keepaliveDue` argument.
- **Boundary.** Public `MpscControl.keepaliveDue`, `turn` (`IO`), the `TurnResult` fields, `controlCount`,
  `tryOfferControl`, `tryOffer`, `takeDataBatch`, `takeControl`, `settleInFlight`, and `phase`.
- **Given.** `q ← Mpsc.new 2 2`; the owner-local due checks `keepaliveDue 10 10` and `keepaliveDue 9 10`; an
  initial queue with one real control `100` and one data `10`, followed by a full-control phase `[201,202]`.
- **When.** Evaluate `dueEqual ← keepaliveDue 10 10` and `dueBefore ← keepaliveDue 9 10`; enqueue control `100`
  and data `10`, call `turn q 2 2 true` and settle 2; enqueue control `101` and data `11`, call
  `turn q 2 2 false` and settle 2; fill control with `[201,202]`, call `turn q 0 0 true`, attempt
  `tryOfferControl q 203`, and then call `turn q 2 2 false` and settle 2.
- **Then.** `dueEqual=true` and `dueBefore=false`. The first turn returns control `[100]`, data `[10]`,
  `keepaliveDue=true`, phase `open`, and remaining control/data `0,0`; the second returns control `[101]`, data
  `[11]`, `keepaliveDue=false`, and remaining `0,0`. The zero-limit turn returns empty control and data with
  `keepaliveDue=true`, leaves `controlCount=2`, and the following `tryOfferControl 203` is `.full`; the final
  turn drains `[201,202]` with `keepaliveDue=false`. Keepalive is echoed as an owner-local flag and consumes no
  control capacity or item.
- **Why.** Keepalive must be owner-local deadline work carried in the turn result, never enqueued to control and
  never competing with callers for control capacity.
- **Base observation.** `Reachability: new surface` at post-I3 commit **`abdc354`** via selector `base-i4` with
  the same role checks as MH7/MC1: role 1 (`absence-evidence-post-i3`) refuses the `MpscControl` import and
  symbols with `MpscControl.lean` absent and zero `MpscControl`/`TurnResult`/`keepaliveDue` matches; role 2
  (`detector-validity-control-post-i3`) accepts the post-I3 `Mpsc` surface and finds its definitions,
  `np_lane_mpsc_`, and `lane_handoff_mpsc`; the equivalent-exposure check finds no owner-local keepalive
  boundary under `Task.Sync.Channel`, `ParkedLane.Home`, `PinnedCell`, `Core.WakeTarget`, or
  `Task.Ctx.ownerWake?`.
- **Mock shape.** None.
- **Expected record.** One line, exact field order:

```text
mc|scenario=MC2|dueEqual=true|dueBefore=false|turn1Control=100|turn1Data=10|turn1Keepalive=true|turn1Phase=open|turn1ControlRemaining=0|turn1DataRemaining=0|turn2Control=101|turn2Data=11|turn2Keepalive=false|turn2ControlRemaining=0|turn2DataRemaining=0|fullKeepalive=true|fullControlCountAfter=2|fullOfferOutcome=full|fullTurnKeepalive=false|fullTurnControl=201,202|fullTurnData=none|done=1
```

The shell parses the fields in the order shown, requires the boolean and `OfferOutcome` enumerations,
enumerates `turn1Phase`, and asserts `turn1Phase=open` together with the other named relations; `turn1Control`,
`turn1Data`, `turn2Control`, `turn2Data`, `fullTurnControl`, and `fullTurnData` are checked positionally.

### MC3 — Drain-settled predicate and control-priority shutdown arbitration

- **Actor.** An owner/drain controller plus data and control producers on the public runtime executor.
- **Boundary.** `Mpsc.new`, `offer`, `offerControl`, `tryOfferControl`, `sealData`, `sealControl`,
  `drainSettled`, `finish`, `phase`, `MpscControl.turn` (`IO`), `settleInFlight`, `dataCount`,
  `controlCount`, `dataWaiterCount`, and `controlWaiterCount`.
- **Given.** `q ← Mpsc.new 2 2` with data filled `10,20` and control filled `100,200`; a parked data producer
  `offer q 30` and a parked control producer `offerControl q 300`; the staged premises require both waiter
  counts to be at least 1.
- **When.** Attempt a third control `tryOfferControl q 400`; call `sealData q` and observe the phase, the
  parked data producer settlement, both waiter counts, `drainSettled`, and `finish`; call `sealControl q` and
  observe the phase, the parked control producer settlement, both waiter counts, the data/control counts,
  `drainSettled`, and `finish`; call one owner `turn q 2 2 false`; read `inFlight`, `drainSettled`, and
  `finish` while the batch is in flight; then settle 4 and read counts, `drainSettled`, `finish`, phase, and a
  repeated `finish`.
- **Then.** The third control is `.full`, but direct `sealData` succeeds, phase is `closing`, the parked data
  producer settles `.closed`, `dataWaiterCount=0`, the control waiter remains 1, `drainSettled=false`, and
  `finish` is `notSealed`. Direct `sealControl` succeeds, phase stays `closing`, the parked control producer
  settles `.closed`, `controlWaiterCount=0`, data and control counts remain `2,2`, `drainSettled=false`, and
  `finish` is `blocked`. The turn returns control `[100,200]` before data `[10,20]` with phase `closing`, so
  `inFlightAfterTurn=4`; `drainSettled` is false and `finish` is `blocked` while in flight. After settling 4,
  `inFlight=0`, both counts are `0`, `drainSettled=true`, `finish` is `settled`, phase is `closed`, and a
  repeated `finish` is `settled`.
- **Why.** A full control queue must never block direct shutdown escalation, and drain settlement must hold only
  after both cuts are sealed, both rings are empty, and no owner batch remains in flight.
- **Base observation.** `Reachability: new surface` at post-I3 commit **`abdc354`** via selector `base-i4`:
  role 1 (`absence-evidence-post-i3`) refuses the `MpscControl` import and symbols, with `MpscControl.lean`
  absent and zero `MpscControl`/`TurnResult`/`keepaliveDue` matches; role 2
  (`detector-validity-control-post-i3`) accepts the post-I3 `Mpsc` control-and-seal surface and finds its
  definitions, `np_lane_mpsc_`, and `lane_handoff_mpsc`; the equivalent-exposure check over the base channel,
  home, pinned cell, wake target, and owner-wake route finds no equivalent control-priority arbitration and
  drain-settled boundary.
- **Mock shape.** None; the caller uses the public runtime executor and carriers for the parked producers.
- **Expected record.** One line, exact field order:

```text
mc|scenario=MC3|dataParkedCount=...|controlParkedCount=...|fullControlOutcome=full|sealDataAfterFullControl=ok|phaseAfterSealData=closing|dataSealOutcome=closed|dataWaiterAfterSeal=0|controlWaiterAfterDataSeal=1|drainSettledAfterDataSeal=false|finishAfterDataSeal=notSealed|sealControlAfterFull=ok|phaseAfterSealControl=closing|controlSealOutcome=closed|controlWaiterAfterSeal=0|drainSettledAfterBothSeal=false|finishAfterBothSeal=blocked|turnControl=100,200|turnData=10,20|turnPhase=closing|inFlightAfterTurn=4|drainSettledWithInFlight=false|finishWithInFlight=blocked|inFlightAfterSettle=0|drainSettledFinal=true|finishFinal=settled|phaseFinal=closed|finishRepeat=settled|done=1
```

The staged premise counts in the first two fields are validated as at least 1; the shell requires the
`OfferOutcome`, phase, and `FinishOutcome` enumerations above, checks the named relations, and checks
`turnControl` and `turnData` positionally.

### MC4 — Control producer park, cancel, wake, and seal release

- **Actor.** Control producer tasks and a consumer using the public task and queue operations.
- **Boundary.** Public `Mpsc.new`, `offerControl`, `tryOfferControl`, `takeControl`, `controlWaiterCount`,
  `sealControl`, `tryOffer`, `takeDataBatch`, `dataCount`, `controlCount`, `settleInFlight`, task
  cancellation, and task-handle settlement — all post-I3 `Mpsc` operations with no `MpscControl` call.
- **Given.** `q1 ← Mpsc.new 1 1` for the cancel and wake cases and `q2 ← Mpsc.new 1 1` for the seal case;
  the data ring remains usable independently of the control ring.
- **When.** On `q1`: offer control `100` and data `10`; start a parked control producer `offerControl q1 200`,
  wait until `controlWaiterCount q1 ≥ 1`, cancel the producer, wait for its cancelled settlement, take the
  control item, settle 1, and take again for the late outcome. Then on `q1`: offer control `300`, start a
  parked producer `offerControl q1 400`, wait until `controlWaiterCount q1 ≥ 1`, take `300`, settle 1, await
  the producer outcome, take `400`, and settle 1. On `q2`: offer data `20` and control `500`, start a parked
  producer `offerControl q2 600`, wait until `controlWaiterCount q2 ≥ 1`, call `sealControl q2`, await the
  parked producer outcome, read the waiter count and `dataCount`, take the queued control item, settle 1, take
  again, attempt a late `tryOfferControl q2 700`, take the data batch `8`, and settle 1.
- **Then.** On `q1` the parked cancellation arrives as `cancelled`, the waiter count returns to `0`, taking
  drains `100`, the following take is `.empty`, and the cancelled value `200` is never observed
  (`canceledSeen=0`); the control ring stays independent of the accepted data `10`. The wake case takes `300`,
  the parked producer receives `.accepted`, taking returns `400`, and the waiter count and control count are
  `0`. On `q2` the parked producer settles `.closed`, the waiter count is `0`, the data count remains `1`, the
  queued control item `500` drains before the next take is `.closed`, the late control offer is `.closed`, and
  the data batch drains `20`.
- **Why.** Blocking control producers must park and cancel like data producers without blocking a carrier,
  wake on space, and release as `.closed` on seal while accepted items remain drainable and data admission is
  unaffected.
- **Base observation.** `Reachability: new surface` at post-I2 commit **`e18424d`** via selector `base-i3`:
  role 1 (`absence-evidence-post-i2`) refuses a caller referencing `Mpsc.offerControl`,
  `Mpsc.tryOfferControl`, `Mpsc.takeControl`, `Mpsc.controlWaiterCount`, and `Mpsc.sealControl`, with file/grep
  zero matches for those names, their control-ring native symbols (`np_lane_mpsc_offer_control`,
  `np_lane_mpsc_take_control`, `np_lane_mpsc_control_offer_probe`, `np_lane_mpsc_seal_control`), and
  `MpscControl`; role 2 (`detector-validity-control-post-i2`) compiles the post-I2 `Mpsc` surface on the same
  detector and finds its definitions, `np_lane_mpsc_`, and `lane_handoff_mpsc`; the equivalent-exposure check
  fits `Task.Sync.Channel`, `ParkedLane.Home`/`Ticket`, `PinnedCell`, `Core.WakeTarget`, and
  `Task.Ctx.ownerWake?` present with zero matches for the absent control boundary.
- **Mock shape.** None; the parked producers are public runtime tasks with cancellation and task settlement.
- **Expected record.** One line, exact field order:

```text
mc|scenario=MC4|cancelParkedCount=...|cancelDataIndependent=accepted|cancelOutcome=cancelled|cancelWaiterAfter=0|cancelDrained=100|cancelTakeAfter=empty|canceledSeen=0|wakeParkedCount=...|wakeFirstTake=300|wakeOutcome=accepted|wakeSecondTake=400|wakeWaiterAfter=0|sealParkedCount=...|sealDataBefore=accepted|sealParkedOutcome=closed|sealWaiterAfter=0|sealControlDrained=500|sealControlNext=closed|sealDataCountAfter=1|sealDataDrained=20|sealLateControl=closed|done=1
```

The parked counts `cancelParkedCount`, `wakeParkedCount`, and `sealParkedCount` are staged premises validated as
at least 1; the shell requires the `OfferOutcome` and take-outcome enumerations and checks the named
relations.

### MC5 — Control slot ownership, marking, tombstone, and finalizer

- **Actor.** A Lean caller holding counted native probe payloads offered to a control queue.
- **Boundary.** Public `Mpsc.new`, `tryOfferControl`, `takeControl`, `tryOffer`, `takeDataBatch`,
  `settleInFlight`, `destroy`, plus the temporary probe class's tag, MT flag, reference-count, finalizer-count,
  and reset observations — no `MpscControl` operation and no native pointer or private slot read.
- **Given.** A temporary external probe class with tag/MT/refcount/finalizer readers and an empty `foreach`;
  fresh `Mpsc.new 2 2`; a full-refusal queue `Mpsc.new 2 1`; a residual-destroy queue `Mpsc.new 2 2`; an
  in-flight queue `Mpsc.new 1 1`; and a finalizer queue `Mpsc.new 1 1`. The staged premises are tag 900, MT 0,
  finalizer count 0 before the control calibration, accepted/refused borrowed payloads with MT before 0 and
  reference count 1, and a finalizer delta of 1 for the dropped calibration payload.
- **When.** Run one caller that resets the finalizer count; creates and drops a control calibration payload
  with tag 900; creates a fresh queue and reads its initial control count; offers borrowed tag 10, reads MT and
  reference count before and after, drops the caller reference, takes the item, reads tag/MT/reference count,
  drops the taken item, and settles 1. On the full-refusal queue, offers control tags 20 and then 30 into a
  control capacity of 1, drops the caller reference for 30, and reads the control count. In the residual-destroy
  case, offers control tags 40 and 41 and data tags 50 and 51, drops the caller references, reads the residual
  count, calls `destroy` twice, offers late control tag 42, drops its caller reference, calls `takeControl`, and
  drops the queue. In the in-flight case, offers control tag 60, takes the item, reads its tag, reference
  count, and `inFlight`, destroys the queue, settles 1, drops the item, and drops the queue. Finally, a local
  helper creates a queue, offers control tag 70, returns without calling `destroy`, and the queue is dropped.
- **Then.** Exact ownership and release laws hold: calibration tag 900 has MT 0 and its drop increments the
  finalizer count by exactly 1; acceptance of borrowed tag 10 yields `.accepted`, MT 1, reference count 2
  (exactly one retained reference), and dropping the caller reference increments the finalizer count by 0
  while queued; taking yields one item with tag 10, MT 1, reference count 1, `controlCountAfterTake=0`,
  `inFlightAfterTake=1`, and dropping it increments the finalizer count by 1, after which settling 1 yields
  `inFlightAfterSettle=0`. On the full-refusal queue, tag 30 is refused `.full` with its reference count
  unchanged (its MT flag may be 0 or 1), its drop increments the finalizer count by 1, and
  `fullControlCount=1`. In the destroy case, `destroyResidualCountBefore=4`, the first `destroy` increments the
  finalizer count by 4, the second by 0, late tag 42 is `.closed` with unchanged reference count and a drop
  delta of 1, the late take is `.closed`, and dropping the queue adds 0. In the in-flight case, the taken item
  has tag 60 and reference count 1 with `inFlightAfterInflightTake=1`; `destroy` adds 0 finalizer delta, the
  item's drop adds 1, settling leaves `inFlightAfterInflightSettle=0`, and dropping the queue adds 0. The
  shell finalizer releases the residual control payload tag 70 exactly once (delta 1), and no later drop
  adds another release.
- **Why.** Accepted control items must own exactly one counted reference, be marked MT before publication,
  and release exactly once through take, destroy, or shell finalizer without double-dropping or releasing
  in-flight items.
- **Base observation.** `Reachability: new surface` at post-I2 commit **`e18424d`** via selector `base-i3`:
  role 1 (`absence-evidence-post-i2`) refuses a caller referencing `Mpsc.tryOfferControl`, `Mpsc.takeControl`,
  and the other I3 control operations, with zero file/grep matches for the control names, their control-ring
  native symbols, and `MpscControl`, and `MpscControl.lean` absent; role 2
  (`detector-validity-control-post-i2`) compiles the post-I2 `Mpsc` surface on the same detector and finds its
  definitions, `np_lane_mpsc_`, and `lane_handoff_mpsc`; the equivalent-exposure check over
  `Task.Sync.Channel`, `ParkedLane.Home`/`Ticket`, `PinnedCell`, `Core.WakeTarget`, and `Task.Ctx.ownerWake?`
  finds no equivalent control-slot ownership boundary.
- **Mock shape.** A temporary native probe external class generated under the fixture's temporary directory,
  with tag, MT flag, reference-count, finalizer-count, and reset readers and an empty `foreach`; its object is
  linked into the temporary caller.
- **Expected record.** One line, exact field order:

```text
mc|scenario=MC5|controlTag=900|controlMt=0|finalizedBeforeControl=...|finalizedAfterControl=...|initControlCount=0|acceptOutcome=accepted|acceptMtBefore=0|acceptMtAfter=1|acceptRcBefore=1|acceptRcAfter=2|finalizedBeforeCallerDrop=...|finalizedAfterCallerDrop=...|controlCountAfterOffer=1|takeOutcome=item|takeTag=10|takeMt=1|takeRc=1|controlCountAfterTake=0|inFlightAfterTake=1|finalizedBeforeItemDrop=...|finalizedAfterItemDrop=...|inFlightAfterSettle=0|fullOutcome=full|fullMtAfter=...|fullRcBefore=1|fullRcAfter=1|fullControlCount=1|finalizedBeforeFullDrop=...|finalizedAfterFullDrop=...|destroyResidualCountBefore=4|finalizedBeforeDestroy=...|finalizedAfterDestroy=...|finalizedAfterSecondDestroy=...|lateOutcome=closed|lateRcBefore=1|lateRcAfter=1|lateTakeOutcome=closed|finalizedBeforeLateDrop=...|finalizedAfterLateDrop=...|finalizedAfterDestroyQueueDrop=...|inflightTakeOutcome=item|inflightTag=60|inflightRc=1|inFlightAfterInflightTake=1|finalizedBeforeInflightDestroy=...|finalizedAfterInflightDestroy=...|inFlightAfterInflightSettle=0|finalizedBeforeInflightDrop=...|finalizedAfterInflightDrop=...|finalizedAfterInflightQueueDrop=...|finalizedBeforeFinalizerQueue=...|finalizedAfterFinalizerQueue=...|done=1
```

The shell validates the staged premises and calibration first, requires the `OfferOutcome`, take-outcome, and
`fullMtAfter` (0 or 1) enumerations, checks the named relations, and checks each finalizer/reference delta
positionally against its named before/after fields.

## Command

Run one selector from the repository root through the development shell:

```bash
nix develop -c bash tests/mpsc-control-contract.sh MH7
nix develop -c bash tests/mpsc-control-contract.sh MC1
nix develop -c bash tests/mpsc-control-contract.sh MC2
nix develop -c bash tests/mpsc-control-contract.sh MC3
nix develop -c bash tests/mpsc-control-contract.sh MC4
nix develop -c bash tests/mpsc-control-contract.sh MC5
nix develop -c bash tests/mpsc-control-contract.sh base-i3
nix develop -c bash tests/mpsc-control-contract.sh base-i4
```

The setup step builds `LeanIn:static`, `netuv`, `pinned_cell`, `lane_handoff_common`, and `lane_handoff_mpsc`
with a build watchdog. The fixture compiles each temporary Lean caller with `lake env lean --stdin -c` and
links it with

```text
lake env leanc -o <exe> <caller.c> [probe.o] -L .lake/build/lib -lleanin_LeanIn -llane_handoff_mpsc -llane_handoff_common -lpinned_cell -lnetuv -luv
```

`lane_handoff_mpsc` precedes `lane_handoff_common` on the link line. MH7 also compiles setup-only positive and
negative type-error probe controls: the positive probe checks the exhaustive public inductives, `TurnResult`
field types, `keepaliveDue`, and `turn : IO`; the negative probes check that `Mpsc` exposes no constructor or
record field, that `TurnResult` fields are typed, and that `turn` is not a `BaseIO` action. These probes are
setup checks and are not record fields. MC5 compiles its temporary probe class with
`cc -c -O2 -I"$(lean --print-prefix)/include"` and links its object into the temporary caller. Temporary files
and logs live under a `mktemp -d` directory removed on exit; no tracked file is written outside the contract files.

### Base absence observations

The selector `base-i3` observes the post-I2 revision (for example `e18424d`) in an isolated archive: the I2
`Mpsc` surface is present and the I3 control APIs and `MpscControl.lean` are absent. It requires
`LeanIn/Runtime/LaneHandoff/Mpsc.lean` and `c/lane_handoff_mpsc.c` present and
`LeanIn/Runtime/LaneHandoff/MpscControl.lean` absent, builds the existing targets including
`lane_handoff_mpsc`, runs role 1 (compile refusal of `Mpsc.offerControl`, `Mpsc.tryOfferControl`,
`Mpsc.takeControl`, `Mpsc.controlWaiterCount`, and `Mpsc.sealControl`; file/grep absence of those names, their
control-ring native symbols, and `MpscControl`), role 2 (the same compile detector accepts the post-I2 `Mpsc`
surface; file/grep finds the post-I2 definitions, `np_lane_mpsc_`, and the `lane_handoff_mpsc` target), and the
equivalent-exposure check over `Task.Sync.Channel`, `ParkedLane.Home`, `PinnedCell`, `Core.WakeTarget`, and
`Task.Ctx.ownerWake?`. It prints three `stage=post-i2` role records and exits `3`.

The selector `base-i4` observes the post-I3 revision (for example `abdc354`) in an isolated archive: the I3
`Mpsc` surface is present and `MpscControl.lean` is absent. It requires `Mpsc.lean` and `c/lane_handoff_mpsc.c`
present and `MpscControl.lean` absent, builds the existing targets, runs role 1 (the compile detector refuses
`import LeanIn.Runtime.LaneHandoff.MpscControl` and references to `MpscControl.turn`, `keepaliveDue`, and
`TurnResult`; file/grep finds `MpscControl.lean` absent and zero `MpscControl`, `TurnResult`, and
`keepaliveDue` occurrences), role 2 (the same compile detector accepts `import LeanIn.Runtime.LaneHandoff.Mpsc`
and the post-I3 surface; file/grep finds the definitions, `np_lane_mpsc_`, and `lane_handoff_mpsc`), and the
equivalent-exposure check over `Task.Sync.Channel`, `ParkedLane.Home`, `PinnedCell`, `Core.WakeTarget`, and
`Task.Ctx.ownerWake?`. It prints three `stage=post-i3` role records and exits `3`.

The fixture never stages a cut or manufactures a failure. An absent boundary is reported by the base absence
observation and its contract is accepted only when the same contract bytes run green on the final tree.

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds |
| `1` | the selected scenario's own `Then` relation does not hold |
| `2` | a setup failure before the scenario's `Then`: the library, archive, caller, or probe did not build, compile, or link; a compile-time positive or negative control failed; the caller exited nonzero; a record is absent, repeated, or malformed; a staged premise did not hold; or the watchdog expired |
| `3` | a base absence observation ran: role 1 absence evidence, role 2 detector-validity control, and the equivalent-exposure check were printed for `base-i3` or `base-i4`. No scenario assertion is reported |

Exit `2` is never a check result: the run did not reach the scenario's own `Then`. A compile, link, run,
watchdog, or staged-premise failure is named as a setup failure and never reported as an assertion failure.
Exit `3` is a base absence observation, not a scenario red and not a setup failure.

## Records and parsing

Each scenario caller prints one `mc|scenario=<id>|...|done=1` line. The shell parses the record strictly: a
missing, repeated, empty, or non-decimal field, or a field order other than the scenario's declared shape, is a
setup failure (exit `2`). Compared values are bound to their named record fields; where an outcome is relational
the shell compares the two named fields positionally or parses a positional sequence rather than checking token
presence. Same-run positive controls are checked before the relations that depend on them, including a payload's
MT flag and reference count before and after publication, the finalizer count before and after each release, and
the probe calibration drop.

## Base-observation roles

The base observations run the same detectors in separate named roles, plus the equivalent-exposure check:

- **Absence evidence (role 1).** For `base-i3`, the compile detector refuses a temporary caller referencing the
  I3 control operations on `Mpsc`; the file detector confirms `MpscControl.lean` absent; and `grep` over `LeanIn/`
  and `c/` finds zero occurrences of the I3 control APIs, their control-ring native symbols, and `MpscControl`.
  For `base-i4`, the compile detector refuses `import LeanIn.Runtime.LaneHandoff.MpscControl` and references to
  `MpscControl.turn`, `MpscControl.keepaliveDue`, and `TurnResult`; `MpscControl.lean` is absent and `grep` finds
  zero occurrences of `MpscControl`, `TurnResult`, and `keepaliveDue`.
- **Detector-validity control (role 2).** The same compile detector compiles a temporary caller over the
  present `Mpsc` surface for that revision (post-I2 vocabulary for `base-i3`, post-I3 vocabulary for `base-i4`);
  the same file detector finds the module sources; `grep` finds the present `Mpsc` definitions,
  `np_lane_mpsc_`, and the `lane_handoff_mpsc` target in `lakefile.lean`. This shows the detector distinguishes
  absent from present on the observed tree.
- **Equivalent-exposure check under another name.** At both bases, `Task.Sync.Channel`, `ParkedLane.Home` /
  `Ticket`, `PinnedCell`, `Core.WakeTarget`, and `Task.Ctx.ownerWake?` provide bounded channels, mailboxes,
  per-worker cells, and wake routing, but no separate bounded MPSC control-priority queue with bounded
  control-before-data turns, owner-local keepalive, or control producer park/cancel/seal. The check records the
  present base surfaces and the zero counts of the absent control boundary.
