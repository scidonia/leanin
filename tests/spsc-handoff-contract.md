# The single-producer/single-consumer lane handoff — endpoint ownership, capacity, wake, close, and scope

This contract states the public promises of `LeanIn.Runtime.LaneHandoff.Spsc` and its native ring in
`c/lane_handoff_spsc.c`. The module provides an opaque bounded single-producer/single-consumer handoff with one
producer and one consumer endpoint, owner-checked operations, borrowed publication that marks and retains a
non-scalar payload before release publication, a single-owned-reference take, a packed tail-and-armed word with a
durable coalesced eventfd doorbell, owner-route wake delivery through `WakeTarget.ownerPush` without shared
fallback for pinned work, and first-cut close and cancel semantics with FIFO drain settlement. Its hot path is
`SpscProducer.tryOffer` and `SpscConsumer.tryTake`; full-queue parking and space registration, per-item ticket
settlement, executor/PinnedConn dual-mode integration, and wait-free or bounded-step lifecycle claims are outside
the supported surface, and no `wasFull` flag or producer-parking primitive exists.

Every scenario acts at a public boundary. H1–H3 compile and run temporary Lean callers importing
`LeanIn.Runtime.LaneHandoff.Spsc`; where a payload's marking, reference count, or finalization is observed, the
caller links a temporary native probe payload class generated under the fixture's temporary directory, and the
probe reads only the payload's own tag, multi-threaded flag, reference count, and finalizer count. H4–H7 use
public operations on scalar values; H7 imports `LeanIn.Runtime.Net` alongside the new module and runs the
existing `ParkedLane.Home` and `Task.Sync.Channel` smoke. H8 checks the public result inductives, operations, and
compiled archive symbols. H9 inspects the compiled `lane_handoff_spsc` object and the `pinned_cell` object built
in the same invocation. H10 inspects the changed path set, the `lakefile.lean` diff, and protected shared paths.
H11 runs the public benchmark runner once with small capacity, iteration, and repeat arguments, parses its
`spsc-bench|...` stdout records, and checks the repository path set, isolated `TMPDIR`, runner cleanup shape, and
`lakefile.lean` bench-target absence. H10 and H11 inspect artifact paths and build definitions rather than runtime
behavior; no scenario reads source text as behavior, a private field, or a native ring address, and no scenario
reaches a network service, a language model, or a live clock.

## Command

Run one scenario from the repository root through the development shell:

```bash
nix develop -c bash tests/spsc-handoff-contract.sh H1
nix develop -c bash tests/spsc-handoff-contract.sh H2
nix develop -c bash tests/spsc-handoff-contract.sh H3
nix develop -c bash tests/spsc-handoff-contract.sh H4
nix develop -c bash tests/spsc-handoff-contract.sh H5
nix develop -c bash tests/spsc-handoff-contract.sh H6
nix develop -c bash tests/spsc-handoff-contract.sh H7
nix develop -c bash tests/spsc-handoff-contract.sh H8
nix develop -c bash tests/spsc-handoff-contract.sh H9
nix develop -c bash tests/spsc-handoff-contract.sh H10
nix develop -c bash tests/spsc-handoff-contract.sh H11
```

The setup step builds `LeanIn:static`, `netuv`, `pinned_cell`, `lane_handoff_common`, and `lane_handoff_spsc`
with the build watchdog. The fixture compiles each temporary Lean caller with `lake env lean --stdin -c` and links
it with

```text
lake env leanc -o <exe> <caller.c> [probe.o] -L .lake/build/lib -lleanin_LeanIn -llane_handoff_spsc -llane_handoff_common -lnetuv -luv
```

The temporary Lean caller, the temporary native probe source and object, and every log live under a `mktemp -d`
directory removed on exit; no tracked file is written outside the two contract files. The probe is compiled with
`cc -c -O2 -I"$(lean --print-prefix)/include"` and linked into the temporary caller for H1, H2, and H3. H8 joins
the Lean caller's fields with the shell symbol and compile-detector fields into one `spsc|scenario=H8|...|done=1`
record; H9, H10, and H11 are shell-only and print their own single record. H11 invokes
`bash tests/spsc-handoff/run-bench.sh --capacities 1,64 --iterations 2 --repeats 2` once with an outer timeout and
an isolated `TMPDIR` created under the fixture's `mktemp -d` workspace; the runner performs its own library build,
driver compile with `lake env lean --stdin -c`, link with `lake env leanc`, and single driver run, with its
temporary files under that `TMPDIR`. Each invocation runs one scenario once and does not run the wider suite.

### Base absence observation

When `LeanIn/Runtime/LaneHandoff/Spsc.lean` or `c/lane_handoff_spsc.c` is absent — for example on the base
revision `76c03401d3a23fbdd7e5362e92b99404c48e8bb9` in an isolated throwaway copy — the fixture runs its base
absence observation instead of a scenario. The selector `base` is valid for this mode; any valid scenario
selector also keeps the observation mode when the candidate sources are absent. The fixture builds
`LeanIn:static`, `netuv`, `pinned_cell`, and `lane_handoff_common`, runs the compile, file, lakefile, probe,
existing-behavior, object, bench file, bench search, and bench lakefile detectors described below, prints the
separate `spsc|role=...` records, and exits `3`. A check that the candidate sources are present but report absent,
or that a control fails, is a setup failure (exit `2`), never a scenario result. In an archive copy without
`.git`, set `SPSC_BASE_COMMIT` to the revision being observed; the default is
`76c03401d3a23fbdd7e5362e92b99404c48e8bb9`.

The base archive rerun copies the two contract files into a fresh
`git archive 76c03401d3a23fbdd7e5362e92b99404c48e8bb9 | tar -x -C <temporary directory outside the repository>`
with `.git` absent; with `SPSC_BASE_COMMIT=76c03401d3a23fbdd7e5362e92b99404c48e8bb9`, both selector `base` and
selector `H11` exit `3` and print the S1 role records plus the four bench role records. The bench search detector
scans only `LeanIn`, `c`, and `bench`, never `tests`, so the copied contract files themselves do not affect the
absence counts.

The fixture never disables production behavior to induce a failure. An absent boundary is reported by the base
absence observation; on a tree where the candidate sources are present, the fixture runs the selected scenario.

## Exit status

| status | meaning |
| --- | --- |
| `0` | every relation of the selected scenario holds |
| `1` | the selected scenario's own `Then` relation does not hold |
| `2` | a setup failure before the scenario's `Then`: the library, archive, caller, or probe did not build, compile, or link; the caller exited nonzero; a record is absent, repeated, or malformed; a fixed premise or same-run positive control did not hold; or the watchdog expired |
| `3` | the base absence observation ran on a tree whose candidate sources are absent: the role records are printed, and no scenario assertion is reported |

Exit `2` is never a check result: the run did not reach the scenario's own `Then`. A compile, link, run,
watchdog, or positive-control failure is named as a setup failure and never reported as an assertion failure.
Exit `3` is the base absence observation, not a scenario failure and not a setup failure.

## Records and parsing

Each scenario emits one `spsc|scenario=<id>|...|done=1` line. The shell parses the record strictly: a missing,
repeated, empty, or non-decimal field, or a field order other than the scenario's declared shape, is a setup
failure (exit `2`). Compared values are bound to their named record fields; where an outcome is relational the
shell compares the two named fields or parses a positional sequence rather than checking token presence. Same-run
positive controls are checked before the relations that depend on them: a payload's multi-threaded flag and
reference count before and after publication, a payload finalizer count before and after a release, the lock
detector's affirmative control on `pinned_cell.o` in H9, and the owned/shared path detectors in H10; H7 also
runs the existing Home/Channel smoke in the same invocation.

## Base-observation roles

The base observation runs the same detectors in separately named roles, plus the equivalent-exposure check:

- **Absence evidence (role 1).** The compile detector (`lake env lean --stdin -c` on a temporary caller
  containing `import LeanIn.Runtime.LaneHandoff.Spsc`) is refused because the module is absent; the file
  detector finds `LeanIn/Runtime/LaneHandoff/Spsc.lean` and `c/lane_handoff_spsc.c` absent; `grep` over `LeanIn/`
  and `c/` finds zero matches for `Spsc` and `np_spsc_`; and `lakefile.lean` has no `lane_handoff_spsc` target.
  The no-lock detector sees no built `lane_handoff_spsc.o` and no `np_spsc_` symbol in the base sources.
- **Detector-validity control (role 2).** The same compile detector compiles a temporary caller importing
  `LeanIn.Runtime.LaneHandoff.Core`, `LeanIn.Runtime.PinnedCell`, and `LeanIn.Runtime.AtomicUInt64` successfully;
  the same file detector finds `Core.lean`, `c/lane_handoff_common.c`, `PinnedCell.lean`, and `c/pinned_cell.c`;
  and the same lakefile detector finds `extern_lib lane_handoff_common`.
- **Equivalent exposure under another name.** At the base revision `SlotTable` is a fixed slot array with no
  head/tail, order/wrap, armed wake word, or owner-checked endpoints; `WakeTarget` is a two-function route with no
  slot/value and no lost-wakeup ordering; `PinnedCell` is a mutex-backed two-FIFO cell; `ParkedLane.Home` is a
  mutex-backed mailbox layered on `Task.Sync.Channel`; `Task.Sync.Channel` is a mutex-backed MPMC channel with
  waiter lists and owned sends; `AtomicUInt64` is one atomic word; and `ClosePhase` exists in the common core
  without an SPSC ring. No base surface provides a bounded SPSC ring with borrowed publication, packed
  arm/publish wake, close/cancel/drain, or owner-checked endpoints, so no equivalent exposure exists under another
  name.
- **Probe-validity control.** The fixture compiles the temporary probe object, links a temporary caller through
  the Lean runtime and the common archive, and reads a probe payload's tag `777`, multi-threaded flag `0`,
  reference count `1`, and finalizer count `0` before its drop and `1` after it
  (`role=probe-validity-control`).
- **Existing-behavior control.** The fixture compiles, links, and runs the exact `ParkedLane.Home` and
  `Task.Sync.Channel` smoke on the base tree, importing only `LeanIn.Runtime.Net`, and requires the same
  `offered`/`closed` and `sent`/value `5`/`empty`/`closed`/`closed` outcomes
  (`role=existing-behavior-control`).
- **No-lock detector control.** The same detector runs against the base-built `.lake/build/c/pinned_cell.o`,
  finds matching lock symbols including `uv_mutex_lock` and `uv_mutex_unlock` and `uv_once`, and finds matching
  lock call targets in its disassembly, while no `lane_handoff_spsc.o` or `np_spsc_` symbol exists at base
  (`role=no-lock-detector-control`).
- **Bench absence evidence (`role=bench-absence-evidence`).** The file detector finds `tests/spsc-handoff/`,
  `tests/spsc-handoff/SpscBench.lean`, and `tests/spsc-handoff/run-bench.sh` absent; the same search detector over
  `LeanIn/`, `c/`, and `bench/` (never `tests/`) finds zero matches for `Spsc`, `SpscBench`, and `spsc-bench`;
  and the lakefile detector finds zero `SpscBench` and zero `lane_handoff_spsc` matches and no `lean_exe` target
  for the bench driver. Combined with the S1 absence evidence, both the handoff module/native and the S2 bench
  driver/runner are absent under any name.
- **Bench detector-validity control (`role=bench-detector-validity-control`).** The same file detector finds
  existing `bench/PROTOCOL.md`, `bench/runtime.sh`, `bench/workloads.sh`, `bench/dispatch.sh`, `bench/run.sh`,
  `LeanIn/Exe/PerfBench.lean`, and `LeanIn/Exe/PerfWorkloads.lean`; the same search detector finds
  `Task.Sync.Channel` and `ParkedLane` in `bench/PROTOCOL.md` and `ParkedLane` in `bench/runtime.sh`, plus
  non-zero tree counts in `LeanIn/`, `c/`, and `bench/`; and the same lakefile detector finds `lean_exe perfBench`
  and `lean_exe perfWorkloads`.
- **Bench equivalent exposure under another name (`role=bench-equivalent-exposure-check`).** At the base revision
  the existing benchmark suite compares `Task.Sync.Channel` and `Runtime.ParkedLane.Home` and other runtime shapes
  (`bench/PROTOCOL.md` carries the `channel` and `mailbox` scenario rows; `bench/runtime.sh` lists both scenarios;
  `bench/workloads.sh` lists `mailbox-loop`; `LeanIn/Exe/PerfBench.lean` has the channel loop;
  `LeanIn/Exe/PerfWorkloads.lean` has `mailbox-loop`; `lakefile.lean` defines `lean_exe perfBench` and
  `lean_exe perfWorkloads`), but it has no Spsc module/native under any name, no Spsc hot-path versus
  full-handoff rows, no `spsc-bench|...` record prefix, no matching-capacity paired Spsc/Channel/Home
  single-invocation runner, and no `tests/spsc-handoff/` driver. The role record binds those positive existing
  markers with zero `SpscBench`/`spsc-bench` matches and absent bench files and directory.
- **Existing-benchmark control (`role=existing-benchmark-control`).** The base existing benchmark suite is present
  and unchanged: `bench/PROTOCOL.md` states the `BENCH-RECORD` protocol and carries the `channel` and `mailbox`
  scenario rows, and `bench/runtime.sh`, `bench/workloads.sh`, `bench/dispatch.sh`, `bench/run.sh`,
  `LeanIn/Exe/PerfBench.lean`, and `LeanIn/Exe/PerfWorkloads.lean` are present; the role record binds those
  presence and protocol-marker checks together with zero `SpscBench`/`spsc-bench` matches.

## Scenarios

### H1 — Endpoint ownership and misuse refusal on every endpoint operation

**Actor.** A Lean caller holding an `SpscRing`, its attached producer and consumer, and a counted probe payload.

**Boundary.** Public `SpscRing.new`/`attachProducer`/`attachConsumer`/`closePhase`/`isCancelled`/`queuedCount`,
`SpscProducer.tryOffer`/`close`/`cancel`, `SpscConsumer.tryTake`/`drain`/`arm`/`tryDrainWake`/`deliverWake`, and
a `WakeTarget.owner` with accepting owner push plus recording fallback; no executor or scheduler is started.

**Given.** A capacity-`4` ring with producer owner `11` and consumer owner `22`, duplicate attach attempts, and a
counted probe payload (tag `201`) borrowed into an offer with owner `0`; a correct-owner offer (tag `202`) and
take; wrong-owner `close`, `cancel`, `tryTake`, `drain`, `arm`, and `tryDrainWake`; an arm followed by an accepted
offer of tag `203` leaving a pending doorbell kick and a wrong-owner `deliverWake`; a fresh ring whose producer is
attached and closed before `attachConsumer`; and a fresh ring whose producer is attached and cancelled before
`attachConsumer`.

**When.** One caller run exercises the operations above and reads the ring phase, cancellation flag, queued count,
probe multi-threaded flag, probe reference count, finalizer count around the wrong-owner offer's drop, and the
route call counts around the wrong-owner delivery.

**Then.** Duplicate attach is refused as `.alreadyAttached`; every wrong-owner endpoint call returns its typed
`.wrongOwner` result before touching slots, counters, phase, cancellation flag, or doorbell; the wrong-owner offer
leaves the borrowed payload's multi-threaded flag `0 -> 0` and reference count `1 -> 1`, finalizes once on the
caller's drop, and leaves queued count `0`; the correct-owner offer and take succeed with tag `202`; wrong-owner
`close` and `cancel` leave phase `open` and cancelled `0`; wrong-owner `tryTake`, `drain`, `arm`, and
`tryDrainWake` report `.wrongOwner`; wrong-owner `deliverWake` reports `.wrongOwner` with zero owner and zero
fallback calls and leaves the pending kick for the correct-owner `tryDrainWake` to report `.woke`; attaching a
consumer after a close cut reports `.closed` with phase `closing`, and attaching after a cancel cut reports
`.closed` with cancelled `1`.

**Why.** An endpoint must enforce its fixed owner before any ring state changes, refusing misuse without
disturbing another endpoint's claim, payload, or doorbell obligation.

**Expected record.**

```text
spsc|scenario=H1|dupProducer=alreadyAttached|dupConsumer=alreadyAttached|wrongOfferOutcome=wrongOwner|wrongOfferMtBefore=0|wrongOfferMtAfter=0|wrongOfferRcBefore=1|wrongOfferRcAfter=1|wrongOfferTag=201|wrongOfferFinalizedBefore=...|wrongOfferFinalizedAfter=...|wrongOfferQueuedAfter=0|correctOfferOutcome=accepted|wrongCloseOutcome=wrongOwner|wrongClosePhase=open|wrongCloseCancelled=0|wrongCancelOutcome=wrongOwner|wrongCancelPhase=open|wrongCancelCancelled=0|wrongTakeOutcome=wrongOwner|wrongDrainOutcome=wrongOwner|wrongArmOutcome=wrongOwner|wrongDrainWakeOutcome=wrongOwner|wrongDeliverOutcome=wrongOwner|wrongDeliverOwnerCount=0|wrongDeliverFallbackCount=0|correctDrainWakeOutcome=woke|afterCloseAttachOutcome=closed|afterClosePhase=closing|afterCancelAttachOutcome=closed|afterCancelCancelled=1|done=1
```

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, probe
control, and existing-behavior control.

### H2 — Capacity validation, bounded fullness, and refill preservation

**Actor.** A Lean caller creating rings with valid and invalid capacities and using counted probe payloads.

**Boundary.** Public `SpscRing.new`, `SpscProducer.tryOffer`, `SpscConsumer.tryTake`, `SpscRing.queuedCount`.

**Given.** Ring creation with capacities `0`, `3`, `(1 : UInt64) <<< 62`, and `((1 : UInt64) <<< 62) + 5`; a
capacity-`1` ring offering probe tag `400`, refusing probe tag `401` as full, taking `400`, refilling with tag
`402`, and taking `402`; and a capacity-`4` ring filled with Nat items `1,2,3,4`, refusing probe tag `405` as
full, taking the first item, offering Nat `5`, and draining the remaining items.

**When.** One caller run catches each creation error as a typed `IO.Error.userError` with its exact message,
performs the capacity-`1` offer/full/take/refill/take sequence, and performs the capacity-`4` fill/full/take/
refill/drain sequence while reading the probe's tag, multi-threaded flag, reference count, and finalizer count
around each full refusal.

**Then.** Capacities `0`, non-power-of-two `3`, `2^62`, and greater than `2^62` are refused with typed
`IO.Error.userError` messages naming the constraint; valid capacities `1` and `4` create rings; a full ring
refuses an offer with `.full` without marking, retaining, or dropping the borrow, without changing queued count,
and without reordering accepted items; freeing one slot accepts the next offer and the taken sequence preserves
FIFO order.

**Why.** Capacity limits must be enforced at creation, and a bounded ring must refuse overflow without consuming
the caller's borrow while preserving accepted items in order across a refill.

**Expected record.**

```text
spsc|scenario=H2|zeroError=LaneHandoff.Spsc: capacity must be positive (got 0)|nonPow2Error=LaneHandoff.Spsc: capacity must be a power of two (got 3)|atLimitError=LaneHandoff.Spsc: capacity must be less than 2^62 (got 4611686018427387904)|aboveLimitError=LaneHandoff.Spsc: capacity must be less than 2^62 (got 4611686018427387909)|capOneOffer1=accepted|capOneFullOutcome=full|capOneFullMtBefore=0|capOneFullMtAfter=0|capOneFullRcBefore=1|capOneFullRcAfter=1|capOneFullTag=401|capOneFullFinalizedBefore=...|capOneFullFinalizedAfter=...|capOneFullQueued=1|capOneTake1Tag=400|capOneRefillOutcome=accepted|capOneTake2Tag=402|capFourFillCount=4|capFourFullOutcome=full|capFourFullMtBefore=0|capFourFullMtAfter=0|capFourFullRcBefore=1|capFourFullRcAfter=1|capFourFullTag=405|capFourFullFinalizedBefore=...|capFourFullFinalizedAfter=...|capFourQueuedAtFull=4|capFourSequence=1,2,3,4,5|done=1
```

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, probe
control, and existing-behavior control.

### H3 — Borrowed publication marking, reference ownership, take movement, and capacity-one reuse

**Actor.** A Lean caller holding a ring, endpoints, and counted probe payloads.

**Boundary.** Public `SpscProducer.tryOffer`, `SpscConsumer.tryTake`, `SpscProducer.close`,
`SpscRing.queuedCount`, and the probe payload's own tag, multi-threaded flag, reference count, and finalizer count.

**Given.** A probe control payload (tag `900`); a capacity-`2` ring with an accepted borrowed offer (tag `300`),
caller drop, take, and drop, followed by a close and a closed refusal (tag `301`); and a fresh capacity-`1` ring
with offers and takes for tags `310,311,312,313,314`.

**When.** One caller run calibrates the probe readers on the control payload, reads the offer's multi-threaded
flag and reference count before and after publication, reads the finalizer count around the caller's drop, takes
and drops the moved payload, records the closed refusal's flag, reference count, tag, and finalizer pair, and
loops the capacity-one offer/take pairs reading each outcome, taken tag, multi-threaded flag, reference count, and
finalizer delta.

**Then.** The control payload reads tag `900`, flag `0`, finalizer `0 -> 1`; the accepted borrowed offer marks
the payload multi-threaded (`0 -> 1`) and retains it once (`1 -> 2`), leaving the caller's drop unfinalized
because the ring holds one reference; `tryTake` moves that single owned reference out with flag `1` and reference
count `1`, finalizing once when dropped; the closed-ring refusal leaves the borrow at flag `0` and reference count
`1`, finalizing once on the caller's drop; and every capacity-one reuse iteration accepts, takes the matching
FIFO tag with flag `1` and reference count `1`, and finalizes exactly one payload.

**Why.** Publication must establish marking and reference ownership before the payload can be observed, take must
transfer the one ring reference without an extra count pair, and refusals must return the borrow untouched.

**Expected record.**

```text
spsc|scenario=H3|controlTag=900|controlMt=0|finalizedBeforeControl=0|finalizedAfterControl=1|offerOutcome=accepted|offerMtBefore=0|offerMtAfter=1|offerRcBefore=1|offerRcAfter=2|offerTag=300|finalizedBeforeCallerDrop=...|finalizedAfterCallerDrop=...|queuedAfterOffer=1|takeOutcome=item|takeTag=300|takeMt=1|takeRc=1|finalizedBeforeTakeDrop=...|finalizedAfterTakeDrop=...|queuedAfterTake=0|closedOfferOutcome=closed|closedOfferMtBefore=0|closedOfferMtAfter=0|closedOfferRcBefore=1|closedOfferRcAfter=1|closedOfferTag=301|finalizedBeforeClosedOffer=...|finalizedAfterClosedOffer=...|reuseOffers=accepted,accepted,accepted,accepted,accepted|reuseTakenTags=310,311,312,313,314|reuseMt=1,1,1,1,1|reuseRc=1,1,1,1,1|reuseFinalizedDelta=1,1,1,1,1|done=1
```

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, probe
control, and existing-behavior control.

### H4 — Packed arm/publish no-lost-wakeup and durable doorbell

**Actor.** A Lean caller holding a ring's producer and consumer endpoints.

**Boundary.** Public `SpscConsumer.arm`, `SpscConsumer.tryDrainWake`, `SpscProducer.tryOffer`,
`SpscConsumer.tryTake`, `SpscRing.queuedCount`.

**Given.** A capacity-`4` ring with scalar Nat items, an initial doorbell drain on an empty ring, two consecutive
arms, an armed offer of `410`, an arm with visible work, doorbell drains, a take; an unarmed offer of `411`, an
arm observing drain, a drain with no kick, a take; and an arm before offers `412` and `413` followed by drain,
second drain, and takes.

**When.** One caller run exercises each arm, offer, drain, and take in order and reads the queued count after the
final drain.

**Then.** An empty ring drains as `.noWake`; `arm` reports `.armed` and a second arm reuses it as `.armed`; an
armed offer is `.accepted` and installs one coalesced kick drained as `.woke` once and then `.noWake`; visible
work makes `arm` report `.drain`; an unarmed publication leaves the doorbell empty and `arm` observes `.drain`;
and arm before multiple publications coalesces to one kick while items remain FIFO (`412`, `413`) and the ring
ends empty.

**Why.** The packed arm bit must capture exactly one wake obligation on publication or arm, without losing a
wakeup and without spinning or allocating.

**Expected record.**

```text
spsc|scenario=H4|initialDrain=noWake|armInitial=armed|armAgainAlreadyArmed=armed|offerWhileArmed=accepted|armWithVisibleWork=drain|drainAfterArmedOffer=woke|drainAgainAfterWoke=noWake|takeAfterWakeTag=410|offerWhenUnarmed=accepted|armAfterUnarmedOffer=drain|drainAfterUnarmedOffer=noWake|takeAfterUnarmedTag=411|armBeforePair=armed|coalesceOffer1=accepted|coalesceOffer2=accepted|coalesceDrain=woke|coalesceDrainAgain=noWake|coalesceTake1=412|coalesceTake2=413|queuedAfterDrain=0|done=1
```

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, probe
control, and existing-behavior control.

### H5 — Wake-target owner routing without shared fallback

**Actor.** A Lean caller holding rings and fake `WakeTarget` routes with recording owner-push and fallback
closures; no scheduler or executor thread is started.

**Boundary.** Public `SpscConsumer.deliverWake`, `SpscProducer.tryOffer`, `SpscConsumer.arm`,
`SpscConsumer.tryDrainWake`, `SpscRing.wakeFailed`, `WakeTarget.owner`, `WakeTarget.shared`.

**Given.** Three independent ring/route runs, each armed and given one accepted scalar offer (`501`, `502`,
`503`): an accepting owner push with recording fallback and a `Task.Item` whose action appends `501`; a refusing
owner push with recording fallback and an item appending `502`; and a `WakeTarget.shared` fallback route with an
item appending `503`.

**When.** One caller run reads `wakeFailed` on the healthy ring, calls `deliverWake` for each run, fires the
recorded owner or fallback items to read the ids their own actions emit, calls `deliverWake` a second time on the
first run with no pending kick, and reads owner and fallback call counts bound to named fields.

**Then.** On the healthy ring `wakeFailed` is `0`; an accepting owner push is called once and reports
`.ownerAccepted` with zero fallback calls and the delivered item fires id `501`; a second delivery with no
pending kick reports `.noWake` with no new route calls; a refusing owner push reports `.ownerRefused` with zero
fallback calls and the delivered item fires id `502`; a target with no owner route reports `.noOwnerRoute` with
zero owner and zero fallback calls; and the shared fallback is never called for pinned work.

**Why.** Pinned wake delivery must route only to the recorded owner push or report a refusal/no-route outcome,
never executing pinned work on the shared fallback.

**Expected record.**

```text
spsc|scenario=H5|healthyWakeFailed=0|ownerAcceptedOutcome=ownerAccepted|ownerAcceptedOwnerCount=1|ownerAcceptedFallbackCount=0|ownerAcceptedDeliveredId=501|ownerAcceptedOwnerFired=501|ownerAcceptedFallbackFired=none|noWakeOutcome=noWake|noWakeOwnerCount=1|noWakeFallbackCount=0|ownerRefusedOutcome=ownerRefused|ownerRefusedOwnerCount=1|ownerRefusedFallbackCount=0|ownerRefusedDeliveredId=502|ownerRefusedOwnerFired=502|noOwnerRouteOutcome=noOwnerRoute|noOwnerRouteOwnerCount=0|noOwnerRouteFallbackCount=0|done=1
```

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, and
existing-behavior control.

### H6 — Close, cancel, and drain FIFO settlement, phase monotonicity, and armed-empty wake

**Actor.** A Lean caller holding rings, producer and consumer endpoints, and scalar Nat items.

**Boundary.** Public `SpscProducer.close`/`cancel`, `SpscConsumer.tryTake`/`drain`/`arm`/`tryDrainWake`,
`SpscRing.closePhase`/`isCancelled`/`queuedCount`.

**Given.** Four rings: (a) a capacity-`2` ring armed on empty then closed, drained, armed on the closing empty
ring, taken, and closed/cancelled again; (b) a capacity-`2` ring with offer `600`, close, and drain; (c) a
capacity-`4` ring with offers `601,602`, cancel, offer after cancel, takes, and drain; and (d) a capacity-`4`
open ring with offers `701,702,703`, open drain, second drain, close, and close drain.

**When.** One caller run exercises each ring in order and reads phase, cancellation flag, queued count, wake
drains, take results, and drained FIFO item lists.

**Then.** The first close or cancel reports `.cut` and moves phase `open -> closing`; a second call reports
`.alreadyCut` without changing phase or cancelled; offers after a cut report `.closed`; close while armed on an
empty ring installs a doorbell kick drained as `.woke` once then `.noWake`; arming a closing empty ring reports
`.closed` and releases phase to `closed`; accepted items remain takeable/drainable FIFO after close or cancel;
cancel sets cancelled only on the first cut; the sole consumer releases `closing -> closed` only after observing
an empty ring; and open `drain` is nonblocking and returns all accepted items in order.

**Why.** Close and cancel are one-way admission cuts whose accepted backlog must drain in order, while the phase
and the armed-empty doorbell signal the waiting consumer exactly once.

**Expected record.**

```text
spsc|scenario=H6|closeInitPhase=open|closeInitCancelled=0|closeArm=armed|closeCut=cut|closePhase=closing|closeCancelled=0|closeDrainWake=woke|closeDrainWakeAgain=noWake|closeArmClosed=closed|closePhaseAfterArm=closed|closeTakeClosed=closed|closeSecond=alreadyCut|closeCancelSecond=alreadyCut|closeCancelledAfter=0|backlogOffer=accepted|backlogClose=cut|backlogPhase=closing|backlogQueued=1|backlogSecondClose=alreadyCut|backlogSecondCancel=alreadyCut|backlogCancelled=0|backlogDrainItems=600|backlogPhaseAfterDrain=closed|cancelOffer1=accepted|cancelOffer2=accepted|cancelCut=cut|cancelPhase=closing|cancelFlag=1|cancelSecond=alreadyCut|cancelCloseSecond=alreadyCut|cancelFlagAfterSecond=1|cancelOfferAfter=closed|cancelQueuedAfter=2|cancelTake1=601|cancelTake2=602|cancelPhaseAfterTake2=closing|cancelTakeClosed=closed|cancelPhaseAfterClosed=closed|cancelDrainItems=none|openDrainOfferCount=3|openDrainItems=701,702,703|openDrainPhase=open|openDrainAgainItems=none|openClose=cut|openCloseDrainItems=none|openClosePhaseClosed=closed|done=1
```

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, and
existing-behavior control.

### H7 — New module import and Spsc operation coexisting with unchanged ParkedLane.Home and Task.Sync.Channel smoke

**Actor.** A compiled Lean caller importing both `LeanIn.Runtime.LaneHandoff.Spsc` and `LeanIn.Runtime.Net`.

**Boundary.** Module import/elaboration of the new Spsc module; public `SpscRing.new`/attach/offer/take; public
`ParkedLane.Home.new`/`tryOffer`/`close`; public `Task.Sync.Channel.new`/`trySend`/`tryRecv`/`close`.

**Given.** One capacity-`1` Spsc ring offering and taking Nat `9`, a capacity-`2` `ParkedLane.Home` offering `5`
before and `6` after close, and a capacity-`1` `Task.Sync.Channel Nat` sending `5`, receiving it, receiving on
open-empty, closing, then sending `6` and receiving.

**When.** One caller run performs the Spsc ring smoke and then the Home and Channel smoke.

**Then.** The new module and native archive compile, link, and run alongside existing Net behavior; the Spsc ring
accepts and takes item `9`; `ParkedLane.Home` reports `offered`/`closed`; and `Task.Sync.Channel` reports
`sent`/`value 5`/`empty`/`closed`/`closed`.

**Why.** The new handoff module must coexist with the existing mailbox and channel surfaces whose behavior must
remain unchanged.

**Expected record.**

```text
spsc|scenario=H7|spscOffer=accepted|spscTake=item|spscTakeValue=9|homeOffer1=offered|homeOffer2=closed|channelSend=sent|channelRecvClass=value|channelRecvValue=5|channelRecvEmpty=empty|channelSendClosed=closed|channelRecvClosed=closed|done=1
```

**Base-observation roles.** Common absence evidence; detector-validity control; equivalent-exposure check; and
the existing-behavior control compiling, linking, and running the exact Home/Channel smoke against
`LeanIn.Runtime.Net`.

### H8 — Ticketless result shape and absence of wasFull/producer-parking surface

**Actor.** A compiled Lean caller importing `LeanIn.Runtime.LaneHandoff.Spsc` together with the fixture's
negative-compile and compiled-symbol detectors.

**Boundary.** Public result inductives `SpscOffer`, `SpscCut`, `SpscArm`, `SpscWakeDrain`, `SpscWakeDispatch`,
`SpscDrain`, `SpscAttach`, `SpscTake`, `ClosePhase`; public operations `tryOffer`/`tryTake`/`drain`/`queuedCount`;
the compiled archive's defined symbols; and compile references to absent names.

**Given.** Exhaustive classifier functions for each inductive with no wildcard constructor, evaluated on every
constructor value; actual offers, full and wrong-owner refusals, a closed refusal, a take, and a drain on small
rings; `nm -g --defined-only` on `.lake/build/c/lane_handoff_spsc.o`; and temporary compile attempts referencing
`SpscRing.wasFull` and `SpscProducer.park` and control references to `SpscRing.closePhase` and
`SpscProducer.close`.

**When.** One caller run evaluates the exhaustive classifiers and real operations and prints its record fields;
the fixture compares the archive's defined `np_spsc_` symbols with the expected set, counts ticket/join/promise/
result-cell symbols, and runs the two negative compile attempts and the control compile through the same compile
detector.

**Then.** Every result constructor is reachable and classifies as itself; `tryOffer` returns a nullary
`SpscOffer`, `tryTake` returns `SpscTake α` carrying value `7`, and `drain` returns values `7,8` as `List α`; the
archive defines only the expected `np_spsc_*` public symbols with zero ticket/join/promise/result-cell symbols;
and the compile detector refuses `SpscRing.wasFull` and `SpscProducer.park` while accepting the control
references.

**Why.** The handoff result surface is ticketless and exposes no producer-parking or `wasFull` API; the compiled
symbols must define that narrow boundary rather than promising a parking or per-item settlement protocol.

**Expected record.**

```text
spsc|scenario=H8|offerClasses=accepted,full,closed,wrongOwner,wakeFailed|cutClasses=cut,alreadyCut,wrongOwner,wakeFailed|armClasses=armed,drain,closed,wrongOwner,wakeFailed|wakeDrainClasses=noWake,woke,wrongOwner,wakeFailed|wakeDispatchClasses=noWake,ownerAccepted,ownerRefused,noOwnerRoute,wrongOwner,wakeFailed|drainClasses=drained,wrongOwner|attachClasses=attached,alreadyAttached,closed|takeClasses=item,empty,closed,wrongOwner|closePhaseClasses=open,closing,closed|offerResultClass=SpscOffer|takeItemValue=7|drainValues=7,8|definedSpscSymbols=np_spsc_arm,np_spsc_attach_consumer,np_spsc_attach_producer,np_spsc_cancel,np_spsc_cancelled,np_spsc_close,np_spsc_new,np_spsc_phase,np_spsc_queued,np_spsc_try_drain_wake,np_spsc_try_offer,np_spsc_try_take,np_spsc_wake_failed|ticketSymbols=0|wasFullAbsent=refused|parkAbsent=refused|apiControlPresent=accepted|done=1
```

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, and
existing-behavior control.

### H9 — No-mutex/lock check on the compiled hot-path object with same-run affirmative control

**Actor.** Fixture shell operator inspecting built object files and disassembly.

**Boundary.** `.lake/build/c/lane_handoff_spsc.o` built from `c/lane_handoff_spsc.c` via the `lane_handoff_spsc`
extern target, specifically functions `np_spsc_try_offer` and `np_spsc_try_take` and their reachable local
helpers (`spsc_kick`, `spsc_fail_wake`).

**Given.** Built `lane_handoff_spsc.o` and `pinned_cell.o`; one shared lock pattern
`pthread_mutex_|pthread_cond_|pthread_rwlock_|pthread_spin_|uv_mutex_|uv_cond_|sem_|futex|__lll_|lean_mutex`;
`nm -u` on both objects; and `objdump -dr --no-show-raw-insn` scoped to the two public functions and helpers on
the Spsc object and whole-object call targets on the pinned-control object.

**When.** The fixture checks that `np_spsc_try_offer` and `np_spsc_try_take` are defined, counts matching lock
symbols in `nm -u` of the Spsc object, disassembles the hot functions and helpers and counts matching call
targets, then runs the same detector against `pinned_cell.o` and confirms `uv_mutex_lock` and `uv_mutex_unlock`.

**Then.** The Spsc object defines both hot functions and reports zero matching lock symbols and zero matching hot
lock call targets; the same detector reports the mutex-backed pinned control present with a matching lock call
target. **Instrument limit:** static symbol and call-target inspection of the compiled object for those two
functions and reachable local helpers at the current compiler and optimization; it does not prove absence of
inline lock instruction sequences, does not inspect linked libc or Lean runtime, and does not establish
wait-freedom or bounded steps.

**Why.** The steady-state offer and take paths are required to avoid mutexes, condition variables, and other lock
primitives; a static object check with a same-run mutex-backed control establishes the positive and negative sides
of that detector while stating its limits.

**Expected record.**

```text
spsc|scenario=H9|spscDefinedOffer=1|spscDefinedTake=1|spscLockSymbols=0|spscHotLockCalls=0|pinnedLockSymbols=1|pinnedLockCallHit=1|detector=nm-objdump-symbol-call-target|limit=static-object-current-build-no-inline-or-linked-liburly|done=1
```

**Base-observation roles.** Common absence evidence including no built `lane_handoff_spsc.o` and no `np_spsc_`
symbol; detector-validity control through the same detector on the base-built `pinned_cell.o` finding
`uv_mutex_lock`, `uv_mutex_unlock`, and `uv_once`; no equivalent `np_spsc_*` function at base.

### H10 — Owned-path scope, lakefile block, and shared-file preservation check

**Actor.** Fixture shell operator inspecting the candidate worktree and the base diff.

**Boundary.** Tracked and untracked changed-path set, `lakefile.lean` diff from the base revision, and protected
shared paths (`LeanIn/Runtime/LaneHandoff/Core.lean`, `c/lane_handoff_common.c`,
`LeanIn/Runtime/Net.lean`, `LeanIn/Runtime/PinnedCell.lean`, `LeanIn/Task/Sync.lean`).

**Given.** A candidate checkout whose base is `76c03401d3a23fbdd7e5362e92b99404c48e8bb9`; path detectors on the
owned files and existing control files; `git status --porcelain=v1`, `git diff --name-only <base>`, and
`git ls-files --others --exclude-standard`; `git diff` and `git diff -U0` on `lakefile.lean`; and `git diff` on
the protected paths.

**When.** The fixture checks the owned and control files, unions and sorts the changed and untracked paths,
classifies any path outside the allowed set, checks the lakefile diff for removed lines and a single added
`extern_lib lane_handoff_spsc pkg := do` block, and checks the protected-path diff is empty.

**Then.** The owned `Spsc.lean` and native files exist and the same detector finds `Core.lean` and
`c/lane_handoff_common.c`; every changed or untracked path is in the allowed set (`LeanIn/Runtime/LaneHandoff/Spsc.lean`,
`c/lane_handoff_spsc.c`, `lakefile.lean`, `tests/spsc-handoff-contract.md`, `tests/spsc-handoff-contract.sh`,
and `tests/spsc-handoff/*`); `lakefile.lean` has no removed lines and adds only the `lane_handoff_spsc` extern_lib
block; and every protected shared path has an empty diff from base.

**Why.** The new handoff owns only its module, native ring, lakefile extern block, and tests; shared modules and
existing behavior must remain untouched.

**Expected record.**

```text
spsc|scenario=H10|ownedLeanPresent=1|ownedNativePresent=1|controlCorePresent=1|controlCommonPresent=1|outOfScopePaths=none|changedPaths=<sorted allowed path list>|lakefileRemovedLines=0|lakefileSpscBlock=1|protectedDiffEmpty=1|done=1
```

**Base-observation roles.** Common absence evidence (the owned Spsc files and lakefile target are absent at base);
detector-validity control (the same file detector finds `Core.lean` and `c/lane_handoff_common.c`, and the
lakefile detector finds `lane_handoff_common`); the base protected shared paths are unchanged by definition.

### H11 — Paired interleaved Spsc hot/full versus Channel/Home benchmark records

**Actor.** Benchmark invocation client at the repository root running the public bench runner
`tests/spsc-handoff/run-bench.sh` inside the development shell; no network service, language model, or external
service.

**Boundary.** One external invocation
`bash tests/spsc-handoff/run-bench.sh --capacities 1,64 --iterations 2 --repeats 2` from the repository root, its
exit status, its stdout `spsc-bench|...` records, the repository path set before and after the invocation, the
isolated `TMPDIR` after exit, the committed runner script's cleanup shape, and the `lakefile.lean` diff from base
`76c03401d3a23fbdd7e5362e92b99404c48e8bb9`. No private Lean or native state is read.

**Given.** A candidate worktree with `tests/spsc-handoff/SpscBench.lean` and `tests/spsc-handoff/run-bench.sh`
present, existing `bench/` files and `LeanIn/Exe/PerfBench.lean` present, a before snapshot of
`git status --porcelain=v1`, `git diff --name-only 76c03401d3a23fbdd7e5362e92b99404c48e8bb9`, and
`git ls-files --others --exclude-standard`; an isolated temporary `TMPDIR` created under the fixture's `mktemp -d`
workspace; and explicit small `--capacities 1,64 --iterations 2 --repeats 2` arguments.

**When.** The fixture runs the runner exactly once under an outer timeout with the isolated `TMPDIR`, captures
stdout and stderr, records the exit status, takes the after repository and `TMPDIR` snapshots, and strictly parses
each stdout line as a `spsc-bench|...` record. It binds parsed fields to their names and compares the parsed row
table, field relations, and artifact checks rather than token presence in concatenated text.

**Then.**

1. The runner exits `0` and stdout contains exactly 12 well-formed `spsc-bench|...` records with no extra stdout
   lines, missing record, or repeated record. Every record has the exact field order
   `spsc-bench|shape=...|variant=...|path=...|capacity=...|iterations=...|repeats=...|minNsPerOp=...|medianNsPerOp=...|maxNsPerOp=...|commit=...|date=...|command=...|host=...|loadavg=...|limits=...`;
   keys are unique and non-empty; numeric fields are decimal.
2. The parsed row set is exactly the 12 rows below, each `(shape, variant, path, capacity)` tuple appearing once:
   for capacities `1` and `64`, `stream/spsc-hot/hot-path`, `stream/spsc-full/full-handoff`,
   `(stream, channel, baseline)`, `(mailbox, home, baseline)`, `(mailbox, spsc-full, full-handoff)`, and
   `mailbox/channel/baseline`. Both shapes (`stream`, `mailbox`), both capacities (`1`, `64`), and all four
   variants (`spsc-hot`, `spsc-full`, `channel`, `home`) appear.
3. Every row has `iterations=2`, `repeats=2`, and decimal `minNsPerOp`, `medianNsPerOp`, `maxNsPerOp` with
   `min <= median <= max`; no ratio field exists, and no timing ordering or speed ratio between variants is
   asserted.
4. All 12 rows share the same invocation metadata: `commit`, `date`, `command`, `host`, and `loadavg` are equal
   across rows. `commit` matches sanitized `git rev-parse HEAD` when git is available and otherwise `unknown`;
   `date` is a UTC RFC3339 `...Z` timestamp or `unknown`; `command` is exactly
   `bash tests/spsc-handoff/run-bench.sh --capacities 1,64 --iterations 2 --repeats 2`; `host` is nonempty;
   `loadavg` is nonempty and either `unknown` or three slash-separated numeric load components; `limits` is
   nonempty on every row.
5. The affirmative separation control holds in the same invocation: `stream/spsc-hot` rows have `path=hot-path`
   and `stream/spsc-full` rows have `path=full-handoff`; they are distinct rows with different path labels and
   their `limits` fields differ at the same capacity. Both hot-path and full-handoff families appear; no speed
   ratio is inferred. The `mailbox/spsc-full` rows carry `path=full-handoff` beside the matching-capacity `home`
   and `channel` baseline rows.
6. The `mailbox/home` row is present at both capacities with `path=baseline`, and its `limits` field states the
   producer-side limit: it names that only the `Home.offer`+`Ticket.await` pair on an attached lane is timed and
   that producer-only `tryOffer` has no settlement without the attached lane and is not a separate row, bound by
   the phrases `producer-only` and `not a separate row`.
7. The artifact and scope checks hold: the before and after repository path sets are equal, so the invocation
   creates or modifies no tracked or untracked non-ignored repository path; `tests/spsc-handoff/` contains only
   `SpscBench.lean` and `run-bench.sh` after the run; the isolated `TMPDIR` is empty after exit; the committed
   runner script contains a `mktemp -d` allocation and an `rm -rf` cleanup trap; and `lakefile.lean` contains no
   `SpscBench` reference and its diff from base adds no `lean_exe` or `lean_lib` target for the bench driver.

**Why.** One paired, interleaved invocation must print complete, parseable Spsc, Channel, and Home records at both
capacities without asserting a timing ratio, must separate the hot path from the full handoff, must state the
producer-side limit for the Home row, and must leave the worktree and temporary directory clean without adding a
lakefile target.

**Expected record.**

Shell summary record:

```text
spsc|scenario=H11|runnerExit=0|rowCount=12|streamRows=6|mailboxRows=6|hotRows=2|fullRows=4|baselineRows=6|capacities=1,64|variants=spsc-hot,spsc-full,channel,home|iterations=2|repeats=2|hotPath=hot-path|fullPath=full-handoff|homeLimit=producer-only|repoPathsUnchanged=1|tempDirEmpty=1|lakefileBenchTargets=0|done=1
```

Runner stdout record template, 15 fields after the `spsc-bench` prefix in exact order:

```text
spsc-bench|shape=<stream|mailbox>|variant=<spsc-hot|spsc-full|channel|home>|path=<hot-path|full-handoff|baseline>|capacity=<1|64>|iterations=2|repeats=2|minNsPerOp=<nat>|medianNsPerOp=<nat>|maxNsPerOp=<nat>|commit=<git-sha-or-unknown>|date=<utc-rfc3339-or-unknown>|command=bash tests/spsc-handoff/run-bench.sh --capacities 1,64 --iterations 2 --repeats 2|host=<nonempty>|loadavg=<1/5/15-or-unknown>|limits=<nonempty construction and limits text>
```

The 12 stdout rows are the six tuples above at capacity `1` and at capacity `64`, each printed once.

**Mock/probe shape.** No network, language model, or external service is used. The benchmark driver reads host
metadata (`git`, `date -u`, `uname`, `/proc/loadavg`) and `IO.monoNanosNow` for raw nanosecond metrics; those are
the instrument, not mocked, and the scenario asserts only record shape and relations, never a timing threshold,
clock causality, or cross-variant ratio. The fixture supplies the isolated `TMPDIR` under its own `mktemp -d`
workspace and uses shell record, path, and diff detectors; no tracked scratch file is written.

**Base-observation roles.** Common absence evidence, detector-validity control, equivalent-exposure check, probe
control, existing-behavior control, and no-lock detector control, plus the four bench roles: bench absence
evidence (`role=bench-absence-evidence`), bench detector-validity control
(`role=bench-detector-validity-control`), bench equivalent exposure (`role=bench-equivalent-exposure-check`),
and existing-benchmark control (`role=existing-benchmark-control`). At base
`76c03401d3a23fbdd7e5362e92b99404c48e8bb9`, the Spsc handoff module/native and the `tests/spsc-handoff/`
bench driver and runner are absent under any name, and no equivalent paired Spsc/Channel/Home benchmark exists;
the base absence observation prints those role records and exits `3` without disabling production behavior.
