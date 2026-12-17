# The plain-executor read-only carrier snapshot contract

`LeanIn.Sched.Executor.carrierSnapshot` and `LeanIn.Sched.Executor.carrierSnapshots` expose one read-only, allocation-light record per worker on any executor, and `LeanIn.Runtime.Carriers.carrierSnapshots` joins those records with the started carriers' loop observations by `workerIndex`. On a plain executor this snapshot is the only per-carrier view: `Metrics.carriers` stays `none`, the per-carrier `fired`/`busyNanos` counters stay an opt-in metering feature, and the item path gains no per-item clock read, lock, allocation or boundary counter write. This page pins the public fields and their transitions at the executor boundary, the distinctness of the metered counters, and the documented approximation and overhead boundary.

The actor in CS1 is the calling thread holding a plain two-worker `Runtime.Executor 256`, plus a dedicated thread for the park cycle and a fresh plain one-worker executor for the carrier loop join. The actor in CS2 is the calling thread holding one plain and one metered `Runtime.Executor 256`, each with one worker. The actor in CS3 is the fixture shell inspecting the checked-in public documentation and executor source, plus a plain one-worker executor driven by the public `submitInto`/`takeFor` pair. The boundary is the public `LeanIn.Sched.Executor` operations (`carrierSnapshot`, `carrierSnapshots`, `park`, `pushItems`, `submitInto`, `takeFor`, `tryPushPinnedRaw`, `metrics`, `observe`, `isMetered`), the public `LeanIn.Runtime` operations (`run`, `startCarriers`, `handle`, `Handle.metrics`, `Carriers.carrierSnapshots`, `Carriers.loopObservations`, `Carriers.metrics`, `Carriers.stop`, `Carriers.join`), the checked-in `docs/interface.md` and `LeanIn/Sched/Executor.lean`, and a temporary compiled Lean caller. No private executor state, queue internals, waiter records or mocked internals are read.

## The fixture

`tests/carrier-snapshot-contract.sh` compiles one temporary Lean caller into its own `mktemp` directory against the tree under test. It builds the `controls` executable once, copies its link response file after removing the executable's own root object, appends the runtime, task and executor objects a caller may need, compiles the caller with `lake env lean --stdin -c`, and links it with the response file, which carries the socket shim. The caller creates the plain and metered executors, performs the public operations each scenario names, and prints one `|`-separated record per observation. The shell parses exact keys rather than token positions and asserts the `Then` relations. No external system, network service, language model or live clock is reached; a watchdog bounds a hang and elapsed time is never an outcome.

For CS1's park cycle the dedicated thread calls public `Executor.park e 0` on a fresh empty plain executor and records the returned `Bool`. The shell/caller's bounded poll of the public snapshot read waits for the recorded park (`parkCount = 1`, `unparkCount = 0`); its bound expiring is a setup error (exit 2), never a timing assertion. For CS1's loop join, the bounded poll waits until the worker-0 loop observation reports `ownerTid = some`, which proves the carrier adopted its loop; `ownerTid` is stable after adoption. The remaining synchronization is the shared condition variable's own wake and the thread join.

## Records

All numeric fields are decimal; `none` denotes an absent option or field; records are `|`-separated. Fields marked diagnostic are emitted for readability or to bind a relation and are not themselves the outcome unless named in the scenario's `Then`. A malformed record token, duplicate key, or non-decimal numeric field is a setup error (exit 2); a missing or repeated required record, a missing field or a wrong field value is a `Then` failure (exit 1).

```
cs1|snap|phase=<init|queued|parked|woke|refused|carriers>|source=<executor|carrier>|worker=<n>|parkCount=<n>|unparkCount=<n>|queueDepth=<n>|pinnedDepth=<n>[|op=<list|norm>|arg=<n>|read=<n>|owner=<tid|none>|pollCount=<n>]
cs1|loop|worker=<n>|owner=<tid|none>|pollCount=<n>
cs1|park|round=<parked|refused>|parkResult=<true|false>
cs1|metrics|source=<executor|handle|carriers>|carriers=<none|some>|ready=<n>|parked=<n>
cs2|kind=<plain|metered>|isMetered=<true|false>|carriers=<none|some>|len=<n>|worker=<n>|tid=<n|none>|fired=<n|none>|busyNanos=<n|none>|source=executor
cs2|snap|kind=<plain|metered>|pass=<1|2>|worker=<n>|parkCount=<n>|unparkCount=<n>|queueDepth=<n>|pinnedDepth=<n>
cs2|after|kind=<plain|metered>|carriers=<none|some>|fired=<n|none>|busyNanos=<n|none>|source=handle
cs3|doc|<needle-id>=<0|1>
cs3|doc|control=<0|1>
cs3|source|<check>=<0|1>
cs3|run|steps=<n>|parkCount=<n>|unparkCount=<n>|queueDepth=<n>|snapReads=<n>|worker=<n>
```

The `cs1|snap` rows carry `op=list` for a `carrierSnapshots` list read and `op=norm|arg=5` for the single-index normalized read. The `read` field distinguishes the two consecutive occupancy reads, and `phase=carriers` rows carry the joined `owner`/`pollCount` diagnostics alongside the five executor snapshot fields. The `cs1|metrics` rows record the `carriers` tag from the named public route (`Executor.metrics` for `source=executor`, `Handle.metrics` for `source=handle`, `Carriers.metrics` for `source=carriers`); `ready`/`parked` are the public composition counts (`Executor.observe` or the handle/carrier metrics record). In CS2 the `kind` record reads `Executor.metrics` and `Executor.isMetered`; the `snap` rows have `pass=1` for the first read and `pass=2` for the second; the `after` record reads `Handle.metrics` after both snapshot reads. In CS3 the `doc` records name each pinned wording fragment, `source` records name each source-boundary check, and `run` records the plain submit/take behavior check.

## Reachability / Base observation — `new surface`

At base `40c4b0695cd4d409ab4d558183e57e284c3f0520` the new public surface is absent under any name, so CS1–CS3 are `new surface`: there is no pre-fix assertion observation, no cut is staged, and the contract is pinned green on the final bytes. The two roles use the same detector — `git grep -En <pattern> <base> -- <paths>` — with a read-only base-tree query that does not modify the checkout.

Absence evidence: the detector over the base `LeanIn/` tree for the new identifiers reports zero matches (exit status 1, no output):

```bash
git grep -En 'CarrierSnapshot|carrierSnapshot|carrierSnapshots|CarrierLoopSnapshot' \
  40c4b0695cd4d409ab4d558183e57e284c3f0520 -- LeanIn
```

Detector-validity control, a separate role on the same detector and the same base tree, byte-pinned existing observables:

```bash
git grep -En 'Carriers\.loopObservations|Executor\.metrics' \
  40c4b0695cd4d409ab4d558183e57e284c3f0520 -- LeanIn/Runtime/Basic.lean LeanIn/Sched/Executor.lean
```

That command exits 0 and reports `LeanIn/Runtime/Basic.lean:665:def Carriers.loopObservations (c : Carriers cap) : IO (List CarrierLoopObservation) := do` and `LeanIn/Sched/Executor.lean:1806:def Executor.metrics (e : Executor α cap) : IO (Option (List CarrierCounters)) := do`, so the detector finds an existing carrier observable in the same source tree.

Equivalent-exposure check under another name at that base: `Metrics.carriers` is `none` on plain executors (`LeanIn/Runtime/Basic.lean:447-452`, `LeanIn/Sched/Executor.lean:1806-1812`); `Metrics.ready`/`parked` are aggregate counts (`LeanIn/Runtime/Basic.lean:263-269`); `CarrierLoopObservation`/`Carriers.loopObservations` expose only `workerIndex`, `ownerTid`, `nativeHandle`, `pollCount` and `signalWaiter` (`LeanIn/Runtime/Basic.lean:459-475`, `:665-678`); `Executor.snapshot` exposes aggregate pools, pinned depths, inject, owner-poll and `parked` (`LeanIn/Sched/Executor.lean:376-399`, `:1779-1804`) with no per-worker park/unpark transitions and no per-worker queue/pinned rows. No base surface exposes per-carrier park/unpark counts or per-worker queue/pinned occupancy under any name.

## CS1 — plain executor snapshot exposes per-carrier boundary counters and occupancy

**Actor.** The calling thread holding a plain (`Sched.Executor.new`, non-metered) `Runtime.Executor 256` with two workers; a dedicated thread for the park cycle; and a fresh one-worker plain executor with `Runtime.startCarriers e 1` for the loop join.

**Boundary.** Public `Sched.Executor.carrierSnapshot`, `Sched.Executor.carrierSnapshots`, `Executor.park`, `Executor.pushItems`, `Executor.submitInto`, `Executor.tryPushPinnedRaw`, `Executor.metrics`, `Executor.observe`, `Handle.metrics`, and `Runtime.Carriers.carrierSnapshots`, `Carriers.loopObservations`, `Carriers.metrics`, `Carriers.stop`, `Carriers.join`.

**Given/When/Then.**

1. **Initial read.** `Executor.carrierSnapshots e` returns exactly two rows in worker order with `workerIndex` fields `0` and `1`, and each row has `parkCount = unparkCount = 0` and `queueDepth = pinnedDepth = 0`. `Executor.carrierSnapshot e 5` returns the worker `5 % 2 = 1` row (`workerIndex = 1`); normalization is bound by field equality, not list position.
2. **Occupancy.** Two public `Executor.submitInto e 0 item` calls (`item := Task.Item.ofAction (pure ())`) raise worker 0's pool and one `Executor.tryPushPinnedRaw e 0 item` raises its pinned lane. Rows are selected by their `workerIndex` field: worker 0 records `queueDepth = 2`, `pinnedDepth = 1`, `parkCount = unparkCount = 0`; worker 1 remains `0/0/0/0`. Two consecutive reads with nothing running are field-equal (read-only and stable).
3. **Park/unpark.** On a fresh empty one-worker plain executor with no carriers started, a dedicated thread calls `Executor.park e 0` and its returned `Bool` is recorded. The bounded public-snapshot poll waits until the row selected by `workerIndex == 0` reports `parkCount = 1`, `unparkCount = 0`. One item is pushed with `Executor.pushItems e [item]`; the thread is joined and its recorded `parkResult = true`. The same row then reports `parkCount = 1`, `unparkCount = 1`, `queueDepth = 0` (the item sits on the shared inject, excluded from pool depth), `pinnedDepth = 0`.
4. **Fast refusal is not a park.** One item is pushed into worker 0's pool with `Executor.submitInto e 0 item`, then `Executor.park e 0` returns `false`; `parkCount` and `unparkCount` stay `1/1`, the item stays in the pool (no `takeFor`), and the snapshot reports `queueDepth = 1`.
5. **Loop join.** On a fresh one-worker plain executor, `Runtime.startCarriers e 1` starts the carrier. The bounded poll of `c.loopObservations` waits until the observation `O` selected by `workerIndex == 0` reports `ownerTid = some`. Then `c.loopObservations` is read again as `O` and `Carriers.carrierSnapshots c` is read as row `R` selected by `workerIndex == 0`. Exactly one row exists; `R.workerIndex = 0`, `R.ownerTid = O.ownerTid`, `R.pollCount >= O.pollCount` (monotonic, both bound by `workerIndex`), `R.parkCount >= R.unparkCount`, `R.queueDepth = 0` and `R.pinnedDepth = 0` for the idle carrier. `Carriers.metrics c` records `carriers = none` for the plain executor; then `Carriers.stop c` and `Carriers.join c` complete.
6. **Plain metrics.** `Executor.metrics e` and `Handle.metrics` record `carriers = none` in the same invocation.

**Then.** Every required `cs1` record is present exactly once for its phase/round/source and the relations above hold field by field: initial order and zeros, normalized row by `workerIndex`, occupancy counts and consecutive-read equality, boundary counters moving at the recorded wait only, the item path leaving `queueDepth` as the pool scope, the loop-join owner and poll-count relation, and `carriers = none` on all three plain metrics routes.

**Why.** A plain executor must offer its per-carrier boundary transitions and current occupancy without metering; the boundaries must count only actual recorded waits (a fast refusal and ordinary queueing do not move them), queue depth must name only the worker's own pool, and the carrier-loop join must pair each started loop's owner and poll count with that same worker's executor fields.

## CS2 — metered counters remain unchanged and distinct; snapshot carries no clock or fired fields

**Actor.** The calling thread holding one plain and one metered `Runtime.Executor 256`, each with one worker.

**Boundary.** Public `Runtime.run` with the single-step program `pure ()`, `Sched.Executor.metrics`, `Handle.metrics`, `Sched.Executor.isMetered`, and `Sched.Executor.carrierSnapshots`.

**Given/When/Then.** One single-step program runs to completion on each executor; `isMetered` is recorded as `false` for the plain executor and `true` for the metered one. The metered `Metrics.carriers` is `some cs` with one `CarrierCounters` row whose `fired = 1` (bound to the single row; `tid` is a recorded natural and `busyNanos` a natural reading, neither asserted for a particular value). The plain `Metrics.carriers` is `none`. `carrierSnapshots` is read twice on both executors: each read has one row for worker 0 with all five snapshot fields; the two reads are field-equal on the snapshot fields; the plain row records `parkCount = 0`, `unparkCount = 0`; and the snapshot record carries no `fired` or `busyNanos` field. After the snapshot reads, the metered `Metrics.carriers` remains `some` with `fired = 1` and its recorded `busyNanos` equals the pre-snapshot reading, while the plain `Metrics.carriers` remains `none`. The fixture source checks that the snapshot print line names `parkCount` (positive control for the field detector) and names neither `fired` nor `busyNanos`.

**Then.** Every required `cs2` record for `kind=plain` and `kind=metered` exists exactly once per pass and holds the relations above: metered `fired = 1` before and after the snapshot reads, metered `busyNanos` unchanged across them, plain `Metrics.carriers = none`, plain snapshot park/unpark zero, both snapshot rows in worker 0 with the five fields and no `fired`/`busyNanos` key, and the same-detector source control holds.

**Why.** The snapshot is additive: it must not alter `Executor.newMetered`, `CarrierCounters`, or `Metrics.carriers`, and reading it must mutate or notify nothing. The metered counters remain the only source of `fired`/`busyNanos`; the plain snapshot has no clock-derived field and no per-item write.

## CS3 — approximation, cadence and limits wording, and the overhead boundary

**Actor.** The fixture shell for the documentation and source checks, plus a plain one-worker executor driven by the public `submitInto`/`takeFor` pair for the behavior check.

**Boundary.** Checked-in `docs/interface.md`, checked-in `LeanIn/Sched/Executor.lean`, and public executor operations on a plain executor.

**Given/When/Then.**

1. **Documentation presence.** `docs/interface.md` contains each pinned literal below, with the existing phrase `No consistent counter snapshot` found by the same detector in the same invocation as the affirmative control:

   - `approx` — `A plain executor also exposes an approximate per-carrier snapshot through boundary-updated counters.`
   - `cadence` — `There is no background sampler: snapshots are read at caller cadence`
   - `independentReads` — `each record is a sequence of independent reads`
   - `notAtomic` — `not one globally atomic view and not a claimed reachable `Model.Multi` state`
   - `noClock` — `No clock is read for these fields, and there is no `busyNanos` or `fired` field`
   - `noItemOverhead` — `the plain item path (`takeFor`, `fireMetered`, submit/spawn/push) gains no clock read, lock, allocation or counter write`
   - `plainOnly` — `On a plain executor `Metrics.carriers` is `none` and the snapshot is the only per-carrier view`
   - `meteredCoexist` — `on a metered executor (`Executor.newMetered`) it coexists with and does not replace, alter or reset `Metrics.carriers`/`CarrierCounters``
   - `parkUnparkAtomics` — `its `parkCount` and `unparkCount` are independent relaxed atomics`
   - `noModelProof` — `has no proved relation to a `Model.Multi` state`
   - `parkVsPoll` — ``parkCount` counts executor condition-variable waits, not native carrier-loop polls (`pollCount`)`

2. **Source overhead boundary.** The boundary-counter call sites `noteBoundaryPark`/`noteBoundaryUnpark` appear only in the private helper definitions and in `Executor.park` and `Executor.waitForWork`. The bodies of `Executor.takeFor`, `Executor.fireMetered`, `Executor.submitLocalRaw`, `Executor.spawnLocalRaw`, `Executor.pushItems`, `Executor.pushInjectRaw` and `Executor.tryPushPinnedRaw` contain no call to `noteBoundaryPark`, `noteBoundaryUnpark` or `carrierSnapshot`; all but `Executor.fireMetered` contain no `monoNanosNow`, and `Executor.fireMetered` keeps only its two existing metered clock reads inside the `if e.metered then` branch before `else fire i x`. The snapshot functions `Executor.carrierSnapshot` and `Executor.carrierSnapshots` contain no `monoNanosNow`, `IO.sleep` or `fetchAddRelaxed`. Same-run affirmative controls: the same detector finds `noteBoundaryPark` in `Executor.park` and `IO.monoNanosNow` in `Executor.fireMetered`. This is a source-level inspection, not a proof about compiled code.

3. **Behavior.** On a plain one-worker executor, three items (`N = 3`) are submitted with `Executor.submitInto e 0 item` and taken with `Executor.takeFor e 0`, with no park calls. Each snapshot read records `parkCount = 0` and `unparkCount = 0`, the no-op `takeFor` returns the staged item each time, and the final snapshot records `queueDepth = 0`.

**Then.** Every required `cs3|doc` needle record is `1` and the doc control is `1`; every required `cs3|source` check record is `1` (`boundarySites`, `itemPathClean`, `snapshotReadOnly`) and both controls (`controlNotePark`, `controlClock`) are `1`; the `cs3|run` record holds `steps = 3`, `parkCount = 0`, `unparkCount = 0`, `queueDepth = 0`, `snapReads = 3` and `worker = 0`. The `parkCount`/`unparkCount` in `cs3|run` are the maxima across the three snapshot reads, so any read that moved a counter fails the `Then`. A failed doc or source check value is exit 1; a control that did not hold is exit 2 (the detector could not be validated), reported separately from the scenario's `Then`.

**Why.** The documented approximation, caller cadence, independent reads, lack of a clock or `fired`/`busyNanos`, queue scope and plain-versus-metered distinction are the public claims consumers rely on, and the item path's freedom from a clock read, lock, allocation or boundary counter write is the overhead boundary the snapshot is required to keep.

## Controls

- **Documentation detector control.** CS3 finds the pre-existing `No consistent counter snapshot` phrase with the same fixed-string detector and in the same invocation as the eleven required wording checks.
- **Source scan controls.** CS3's `controlNotePark` finds `noteBoundaryPark` in `Executor.park` and `controlClock` finds `IO.monoNanosNow` in `Executor.fireMetered` with the same field/function scanners that run the negative checks.
- **Snapshot field detector control.** CS2 checks that the snapshot print line and the emitted snapshot records name `parkCount` (the positive control) while naming neither `fired` nor `busyNanos`.
- **Same-run public controls.** CS1's initial and two-consecutive-read snapshots establish read stability before the park cycle; CS2's plain and metered executors run the same single-step program in one invocation; CS3's `takeFor` returns each submitted item while the boundary counters stay zero.

A control that does not hold is reported as a setup error (exit 2), never as the scenario's own `Then`.

## Command

In a clean checkout, run the setup step once; it resolves `.lake/packages` and builds the executable whose response file the fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/carrier-snapshot-contract.sh CS1
```

Substitute `CS2` or `CS3` for `CS1`. The fixture builds `controls`, compiles the temporary caller against the tree it sits in, and links it with the socket shim.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds and the same-run controls hold |
| 1 | the selected scenario's own `Then` failed: a wrong field value, a missing or repeated required record, a missing field, a failed doc or source check value, or a forbidden field in a snapshot record |
| 2 | setup failure: the target did not build, the caller did not compile, link or exit cleanly, the caller did not finish within the watchdog, a record is malformed (bad token shape, duplicate key or non-decimal numeric field), or a detector control did not hold |

Exit 2 is never a check result: the invocation did not reach the assertion.

## Limits

- **The snapshot is a sequence of reads, not one atomic instant.** `parkCount` and `unparkCount` are independent relaxed atomics, `queueDepth` is read under the worker pool's lock, and `pinnedDepth` is an atomic scalar; a row has no proved relation to a reachable `Model.Multi` state. CS1 and CS2 read the fields as values of a quiescent executor and do not assert atomicity across fields.
- **No background sampler and no clock.** Snapshots are read at caller cadence and the plain snapshot reads no clock; `parkCount` counts executor condition-variable waits only, not native carrier-loop polls (`pollCount`). CS1 assertions about the loop join compare the captured observation and snapshot fields; they do not assert timing.
- **Counter wrap and 64-bit width.** The boundary counters are diagnostic 64-bit values; wrap is not exercised here.
- **Source scan is textual.** CS3's boundary check reads the source text of `LeanIn/Sched/Executor.lean`; it establishes the named call sites and bodies as written and is not a proof about compiled or inlined code.
- **No private state or external system.** The fixture reads no private executor field, queue cell or waiter registry, and reaches no network service, language model or live clock. A watchdog bounds a hang; elapsed time is never an outcome.
- **`tid` and `busyNanos` values are diagnostic.** CS2 asserts `tid` is a natural and `busyNanos` is a natural reading that is unchanged across the snapshot reads; it does not assert a particular thread id or duration.
