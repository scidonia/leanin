# Opt-in metered task lifecycle counters contract

Metered executors expose three aggregate task lifecycle counters through
`LeanIn.Sched.Executor.lifecycleCounters : IO (Option TaskLifecycleCounters)` and the additive
`LeanIn.Runtime.Metrics.lifecycle : Option Sched.TaskLifecycleCounters` field populated by `Handle.metrics` and
`Carriers.metrics`. Plain executors keep `Metrics.lifecycle = none` and `Executor.lifecycleCounters = none`.
The counters count accepted/issued spawns, first root-action entries and first-wins terminal settlements; they
are aggregate evidence, not span IDs, per-task records or exact task durations. This page pins the public fields,
event transitions, route scope, root exclusion, cancellation/deferred settlement, plain-versus-metered behavior,
the source overhead boundary and the documentation/pin detector.

The actors are: TLC1–TLC4, a task running on a metered one-worker `Runtime.Executor 256` (driven by `Runtime.run`
or `Runtime.Handle`/`Runtime.Spawn`/`Runtime.Pinned` public routes), with a second metered executor stopped for
TLC4's refusal half; TLC5, one plain and one metered one-worker `Runtime.Executor 256` running the same nested
child program, plus a metered executor for an unbound-context spawn; TLC6, the fixture shell inspecting the
checked-in documentation, awaitability table, pin files, lock-hotpath script, and the existing dogfood census
detector. The boundary is the public `LeanIn.Sched.Executor`/`LeanIn.Runtime`/`LeanIn.Task`/`LeanIn.Runtime.Pinned`
surface named in each scenario, the checked-in documentation and pin files, and the public `TaskLifecycle` /
`TaskLifecycleCounters` values. No private executor field, queue cell or waiter registry is read.

## The fixture

`tests/task-lifecycle-counters-contract.sh` compiles the checked-in standalone Lean caller
`tests/task-lifecycle-counters-contract.lean` into its own `mktemp` directory against the tree under test. It
builds the static LeanIn library and native link archives (`LeanIn:static`, `netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`, `sync_core`, and the leanin-core static export),
compiles the caller with `lake env lean --stdin -c`, and links it against those archives with `lake env leanc` and
the socket shim. The caller drives the public operations each scenario names and prints one `|`-separated record
per observation. TLC4 and TLC5 also run source scans from the shell over the checked-in source. TLC6 is a pure
text and pin detector in the shell and builds nothing. No external system, network service, language model or live
clock is reached. All synchronization gates are public `Task.Join` cells resolved by the scenario's own steps; a
watchdog bounds a hang and elapsed time is never an outcome.

## Records

All numeric fields are decimal; `none` denotes an absent option or field; counters are written as
`some:<spawn>:<firstFire>:<settle>` or `none`; records are `|`-separated. A malformed record token, duplicate key
or non-decimal numeric field is a setup error (exit 2); a missing or repeated required record, a missing field or
a wrong field value is a `Then` failure (exit 1).

```
tlc<n>|counters|phase=<phase>|source=<executor|handle>|present=<some|none>|spawn=<n|none>|firstFire=<n|none>|settle=<n|none>
tlc1|metrics|phase=<phase>|source=<executor|handle>|carriers=<none|some>|len=<n>|tid=<n|none>|fired=<n|none>|busyNanos=<n|none>[|lifecycle=<counters>]
tlc2|value|phase=spawnRoot|value=<n>
tlc2|deferred|phase=<cleanup|reserveCompleted|complete>|<fields>
tlc3|body|phase=child1|ran=<true|false>
tlc3|value|phase=child2|value=<n>
tlc4|route|name=<handleSpawn|spawnShared|spawn|spawnOn|spawnCallerLaneOn|spawnCallerLane|pinnedStart>|result=<value|name>
tlc4|refusal|route=<spawnOnStopped|spawnOnInvalid|pinnedStartStopped>|outcome=<error:name|ok>
tlc4|error|kind=<handleSpawnStopped|spawnSharedStopped|spawnCallerLaneOnStopped|spawnCallerLaneStopped>|outcome=<returned|refused>
tlc4|source|<check>=<0|1>
tlc5|exec|kind=<plain|metered>|isMetered=<true|false>|result=<n>
tlc5|metrics|phase=<plain|metered>|source=<executor|handle>|carriers=<none|some>|len=<n>|tid=<tid|none>|fired=<n|none>|busyNanos=<n|none>[|lifecycle=<counters>]
tlc5|unbound|phase=fired|fired=<true|false>
tlc5|source|<check>=<0|1>
tlc6|doc|<needle-id>=<0|1>
tlc6|doc|control=<0|1>
tlc6|row|control=<0|1>
tlc6|table|rows=<n>|headings=<n>|sha=<hex>
tlc6|pin|awaitability=<0|1>
tlc6|lockhash|path=<path>|ok=<0|1>
tlc6|pin|lockHotpath=<0|1>
tlc6|pin|dogfood=<0|1>
tlc6|dogfood|status=<n>|tail=<text>
```

The `tlc1`/`tlc2` handle-metrics rows carry the `lifecycle=<counters>` suffix; the executor-metrics rows carry no
`lifecycle` key because `Executor.metrics` returns the existing per-carrier list. TLC4 `pinnedStart` reports the
public settlement tag (`completed`/`failed`/`cancelled`/`laneStopped`) or `refused:<name>`.

## Reachability / Base observation — `new surface`

At base `1640384ff664d64f75256c5df079621af6342efb` the new public lifecycle surface is absent under any name, so
TLC1–TLC6 are `new surface`: there is no pre-fix assertion observation, no cut is staged, and the contract is
pinned green on the final bytes (TLC6's documentation needles and pin-update checks hold on the final tree).
The two roles use the same detector — `git grep -En <pattern> <base> -- <paths>` — with a read-only base-tree
query that does not modify the checkout.

Absence evidence: the identifier detector over the base `LeanIn/` and `docs/` trees reports zero matches (exit
status 1, no output):

```bash
git grep -En 'TaskLifecycleCounters|TaskLifecycle|Executor\.lifecycleCounters|Executor\.taskLifecycle\?|Cancel\.withLifecycle|Cancel\.lifecycle\?|Ctx\.lifecycle|Metrics\.lifecycle|lifecycleCounters' \
  1640384ff664d64f75256c5df079621af6342efb -- LeanIn docs
# exit status 1, no output
```

The broader pattern `TaskLifecycle|lifecycleCounters|Metrics.*lifecycle`
over the same paths has only one base match, the unrelated prose word "lifecycle" in
`docs/decisions.md:626` ("driver/lifecycle entries"), not a lifecycle-counter symbol; the identifier form above is
the absence evidence.

Detector-validity control, a separate role on the same detector and the same base tree, byte-pinned existing
observables:

```bash
git grep -En 'CarrierCounters|Executor\.metrics|CarrierSnapshot' \
  1640384ff664d64f75256c5df079621af6342efb -- LeanIn/Sched/Executor.lean LeanIn/Runtime/Basic.lean
```

That command exits 0 and reports (among others) the existing base declarations
`LeanIn/Sched/Executor.lean:211:structure CarrierCounters where`,
`LeanIn/Runtime/Basic.lean:393:  carriers : Option (List Sched.CarrierCounters)`,
`LeanIn/Sched/Executor.lean:2561:def Executor.metrics (e : Executor α cap) : IO (Option (List CarrierCounters)) := do`
and `LeanIn/Sched/Executor.lean:2572:structure CarrierSnapshot where`, so the detector finds existing executor
observables in the same source tree.

Equivalent-exposure check under another name at that base: `CarrierCounters` exposes only `tid : UInt64`, `fired : Nat`
and `busyNanos : Nat` (`LeanIn/Sched/Executor.lean:211-218`); `CarrierSnapshot` exposes only `workerIndex`,
`parkCount`, `unparkCount`, `queueDepth` and `pinnedDepth` (`:2572-2582`); `Metrics` exposes only `ready : Nat`,
`parked : Nat` and `carriers : Option (List CarrierCounters)` (`LeanIn/Runtime/Basic.lean:386-393`). No base
surface exposes aggregate spawn/first-fire/settle task lifecycle counters. No staged cut is used.

## TLC1 — metered root spawns one child and reports aggregate 0/0/0 → 1/1/0 → 1/1/1

**Actor.** A task on a metered one-worker `Runtime.Executor 256`.

**Boundary.** Public `LeanIn.Sched.Executor.newMetered`, `Executor.lifecycleCounters`, `Executor.metrics`,
`Runtime.run`, `Runtime.handle`, `Handle.metrics`, `Task.Async.spawn`, `Task.Join.new`/`resolveFirst?`,
`Task.Async.await` and `Runtime.sharedPush`.

**Given/When/Then.**

1. Initial `Executor.lifecycleCounters e` and `Handle.metrics` report `some` with `spawn = firstFire = settle = 0`;
   `Executor.metrics` and `Handle.metrics` report `carriers = some` with one row, `fired = busyNanos = 0`, and a
   numeric `tid`.
2. Under `Runtime.run e`, the root program spawns one child with `Task.Async.spawn`; the child resolves a
   `started` gate and awaits a `release` gate. The parent awaits `started`, so the child has entered its first
   step, and reads the counters while the child is live: `spawn = 1`, `firstFire = 1`, `settle = 0` on both
   `Executor.lifecycleCounters` and `Handle.metrics`.
3. The parent resolves `release`, awaits the child handle, and reads again: `spawn = 1`, `firstFire = 1`,
   `settle = 1` on both routes. `Executor.metrics` still reports `carriers = some` with one row and numeric
   `tid`/`fired`/`busyNanos`; the row is preserved, with `fired > 0` after the run.
4. After `Runtime.run` returns, the counters remain `1/1/1`: the root computation adds zero spawn, firstFire and
   settle counts, and the readings are monotonic across initial → mid → postChild → after.

**Then.** Every `tlc1` record is present exactly once per phase/source and the exact counts, handle/executor
agreement, carrier preservation and monotonic relations above hold.

**Why.** A metered executor must expose aggregate count of accepted spawns, root first entries and terminal
settlements to callers through both public routes, while keeping the root driver out and the existing per-carrier
`Metrics.carriers` rows intact.

## TLC2 — spawnRoot resultReady barrier, deferred cleanup and deferred-completion settlement

**Actor.** A task on a metered one-worker `Runtime.Executor 256`.

**Boundary.** Public `Task.Async.spawnRoot`, `Task.Async.spawn`, `Task.Async.finally`, `Task.Task.cancel`,
`Task.Cancel.registerCleanup`, `Task.Cancel.beginOrdinaryCleanup`, `Task.Cancel.reserveCompleted`,
`Task.Async.await`, `Task.Join`, `Runtime.sharedPush`, `Executor.lifecycleCounters`, and `Handle.metrics`.

**Given/When/Then.**

1. The root spawns a `Task.Async.spawnRoot` child whose body resolves a `started` gate and returns `7`; its
   `resultReady` callback resolves an `entered` gate and awaits a `release` gate. After awaiting both gates the
   parent reads `spawn = 1`, `firstFire = 1`, `settle = 0`. Releasing the gate and awaiting the handle returns
   `7` and gives `1/1/1` on both `Executor.lifecycleCounters` and `Handle.metrics`.
2. The root spawns a second child wrapped in `Task.Async.finally` whose body resolves `bodyStarted` and awaits a
   gate, and whose finalizer resolves `finalizerStarted` and awaits `finalizerRelease`. After `bodyStarted`, the
   counters are `2/2/1`. The parent calls `Task.Task.cancel` on the handle. After awaiting `finalizerStarted` the
   cleanup is pending and the counters remain `2/2/1`: `settle` has not advanced for that child before terminal
   publication.
3. Releasing `finalizerRelease` and awaiting the cancelled handle advances `settle` exactly once to `2/2/2`;
   `Handle.metrics.lifecycle` agrees, and every counter is monotonic across the recorded phases.
4. Deferred completion: the root spawns a third child whose body resolves `dStarted` and awaits `dRelease`;
   after `dStarted` the counters are `3/3/2` (`deferredStarted`). The parent registers an ordinary cleanup on the
   child token with `Task.Cancel.registerCleanup` (the start callback stores its completion callback in a mutex
   cell and resolves `dCleanupStarted`), claims the ordinary slot with `Task.Cancel.beginOrdinaryCleanup` and
   awaits `dCleanupStarted`; both registration and slot begin are recorded as `true`. The parent calls
   `Task.Cancel.reserveCompleted child.token none` (recorded `won = true` with no after/deferred failure) and reads
   `deferredPrepared = 3/3/2`. It resolves `dRelease` and pushes and awaits a marker item on the same shared route,
   so the child body has run and queued its deferred cell publisher; `deferredBodyDone` is still `3/3/2` — `settle`
   has not advanced before terminal publication. Calling the captured completion with `.ok ()` and awaiting the
   child handle advances `settle` exactly once to `3/3/3` (`deferredSettled`), matching `Handle.metrics.lifecycle`.

**Then.** Every `tlc2` record is present exactly once and holds the exact count transitions `0/0/0 → 1/1/0 →
1/1/1 → 2/2/1 → 2/2/1 → 2/2/2 → 3/3/2 → 3/3/2 → 3/3/2 → 3/3/3`, the `spawnRoot` value `7`, the deferred
cleanup/reservation/completion records, and the handle agreement.

**Why.** A root token's resultReady barrier delays its cell until the result is ready, a pending finalizer delays
cancellation terminal publication, and a reserved completion with an ordinary cleanup slot held open defers the
cell publisher until the last slot is accounted; `settle` must count only the terminal first-wins settlement,
exactly once.

## TLC3 — cancel before first fire, drain, post-completion cancel and duplicate completion

**Actor.** A task on a metered one-worker `Runtime.Executor 256`.

**Boundary.** Public `Task.Async.spawn`, `Task.Task.cancel`, `Task.settleCompleted`, `Task.Async.await`,
`Task.Async.push`, `Task.Item.ofAction`, `Task.Join`, `Executor.lifecycleCounters` and `Handle.metrics`.

**Given/When/Then.**

1. The root spawns a child whose body records `bodyRan` and would set it true, then immediately calls
   `Task.Task.cancel` on the handle before yielding. The counters are `spawn = 1`, `firstFire = 0`,
   `settle = 1` on both routes.
2. A marker `Task.Item.ofAction` is pushed on the current local route to a gate and awaited, so the queued child
   item is drained/skipped before the read. The counters remain `1/0/1` and the child body never ran
   (`bodyRan = false`).
3. A second child returns `7`; awaiting it gives value `7` and `spawn = 2`, `firstFire = 1`, `settle = 2`.
4. Calling `Task.Task.cancel` on the already-completed second child and then calling `Task.settleCompleted` again
   for that handle leaves the counters at `2/1/2`: the total settlement count for that task is one, not two or
   three. The final read after the run is also `2/1/2`.

**Then.** Every `tlc3` record is present once, the exact transitions hold, `bodyRan = false`, and the post-run
counters equal the final phase.

**Why.** A task cancelled before its first firing must count its spawn and its cancellation settlement without a
firstFire; skipping queued items and losing post-completion cancel/duplicate completion claims must not inflate
`settle`.

## TLC4 — counted spawn routes, refusals, and Pinned source scope

**Actor.** A task on a metered one-worker `Runtime.Executor 256` for the accepted routes, a second metered
one-worker executor stopped outside the executor's lane for the refusal routes; the fixture shell for the source
scans.

**Boundary.** Public `Runtime.Handle.spawn`, `Runtime.spawnShared`, `Runtime.Spawn.spawn`,
`Runtime.Spawn.spawnOn`, `Runtime.Spawn.spawnCallerLaneOn`, `Runtime.Spawn.spawnCallerLane`,
`Runtime.Pinned.start`, `Runtime.PinnedEntry.await`, `Task.Async.await`, `Executor.lifecycleCounters`, and the
checked-in `LeanIn/Runtime/Net.lean`, `LeanIn/Runtime/Basic.lean` and `LeanIn/Sched/Executor.lean` sources.

**Given/When/Then.**

1. On the live metered executor, each accepted route runs one value-returning computation and is awaited:
   `Handle.spawn` returns `1` with counters `1/1/1`; `Runtime.spawnShared` returns `2` with `2/2/2`;
   `Runtime.Spawn.spawn` returns `3` with `3/3/3`; `Runtime.Spawn.spawnOn e 0` returns `4` with `4/4/4`;
   `Runtime.Spawn.spawnCallerLaneOn e none` returns `5` with `5/5/5`; `Runtime.Spawn.spawnCallerLane e` returns
   `6` with `6/6/6`; and `Runtime.Pinned.start e (Runtime.Pinned.ret ())` settles `completed` with `7/7/7`
   (`acceptedAfter = 7/7/7`). Each accepted route adds exactly one spawn, one firstFire and one settle.
2. On a fresh metered executor with initial `0/0/0`, the caller stops it with `Executor.stop` outside the
   executor's lane and calls `Runtime.Spawn.spawnOn e 0` (returns `error:stoppedLane`),
   `Runtime.Spawn.spawnOn e 5` (returns `error:invalidWorker`), `Runtime.Handle.spawn` (refused),
   `Runtime.spawnShared` (refused), `Runtime.Spawn.spawnCallerLaneOn e none` (refused),
   `Runtime.Spawn.spawnCallerLane e` (refused) from that off-lane thread; then a root on the stopped executor calls
   `Runtime.Pinned.start` (returns `error:stoppedLane`). The counters stay `0/0/0` at refusalFinal and
   refusalAfter.
3. Source scan: `Pinned.spawn` contains exactly one `noteSpawn`, one `noteFirstFire` and one
   `withLifecycle` with `env.lifecycle`; `Pinned.startOnCore` contains exactly one `noteSpawn`, one
   `noteFirstFire` and one `withLifecycle` with `e.taskLifecycle?`; `spawnGroupPinned` contains one `noteSpawn`,
   one `noteFirstFire` and one `withLifecycle`; `spawnGroupShared` contains one `noteSpawn`, one `withLifecycle`,
   one `fired cancel e a` and no direct `noteFirstFire`; `servePinnedLaunch` contains one `noteSpawn`, one
   `noteFirstFire`, one `withLifecycle` with `e.taskLifecycle?`, and carries `lifecycle := e.taskLifecycle?` on its
   body contexts. `noteSpawn` is placed in the accepted/issued branch, not merely present: for `Pinned.spawn` and
   `spawnGroupShared` its line is after the `| .accepted =>` marker and before the `| .refused` marker; for
   `Pinned.startOnCore` it is after `| .accepted =>`; for `spawnGroupPinned` and `servePinnedLaunch` it is after
   the `pinnedOwnerPush` call line. `Pinned.placeOn` contains no `noteSpawn`/`noteFirstFire` while setting
   `lifecycle := env.lifecycle` on the body's rebound context; and the `TaskLifecycleCounters`, `TaskLifecycle`,
   `Executor.taskLifecycle?` and `Executor.lifecycleCounters` declarations contain no
   `Observer`/`observer`/`callback`/`hook` token (with the same `count_occ` detector finding a synthetic sample
   containing those tokens). Transitive delegations: `Handle.submit` body calls `submitAwait`; `submitAwait` body
   calls `h.spawn`; `Carriers.metrics` body is `(handle c.e).metrics`; and `Handle.metrics` body calls
   `h.e.lifecycleCounters`. The source controls find `noteSpawn` in `Pinned.spawn`/`servePinnedLaunch`,
   `lifecycle := env.lifecycle` in `Pinned.placeOn`, accept the synthetic accepted-then-spawn-then-refused and
   pinned-owner-then-spawn snippets while rejecting near-miss snippets with `noteSpawn` before the accepted marker,
   after the refused marker, or before `pinnedOwnerPush`, find the forbidden observer tokens with the same
   detector, and distinguish `h.spawn` from `other.spawn`.

**Then.** All seven accepted route records and counters hold exactly, all refusal records hold and leave the
counters at `0/0/0`, every source check record is `1`, and all source controls hold (otherwise exit 2).

**Why.** Only named accepted spawn routes count; refusals and suspended stops leave telemetry unchanged; the
Pinned routes must carry balanced spawn/firstFire sites in their accepted or issued branch while `Pinned.placeOn`'s
own body stays uncounted because it has no task settlement path; the transitive handle/submit/metrics helpers
must delegate to the counted spawn and lifecycle read; and no callback/observer seam is added.

## TLC5 — plain versus metered behavior, unbound context and source overhead boundary

**Actor.** One plain and one metered one-worker `Runtime.Executor 256` running the same nested-child program, a
fresh metered one-worker executor for the unbound-context spawn, and the fixture shell for the source scans.

**Boundary.** Public `Runtime.run`, `Executor.new`, `Executor.newMetered`, `Executor.isMetered`,
`Executor.lifecycleCounters`, `Executor.metrics`, `Handle.metrics`, `Task.Async.spawn`, `Task.Join`,
`Task.Cancel.new`, `Task.Ctx.unbound`, `Task.Item.fireWith`, and the checked-in `LeanIn/Sched/Executor.lean` and
`LeanIn/Task/Basic.lean` sources.

**Given/When/Then.**

1. Both executors run a program whose root spawns one child returning `7` and awaits it; both return `7`.
   `isMetered` is `false` for plain and `true` for metered.
2. Plain: `Executor.lifecycleCounters = none`, `Handle.metrics.lifecycle = none`, `Executor.metrics.carriers =
   none`, and `Handle.metrics.carriers = none`. Metered: `Executor.lifecycleCounters` and
   `Handle.metrics.lifecycle` report `some 1/1/1`; `Executor.metrics.carriers` and `Handle.metrics.carriers`
   report `some` with one row and numeric `tid`/`fired`/`busyNanos`.
3. On a fresh metered executor with initial `0/0/0`, a `Task.Async.spawn` step is run under
   `Task.Ctx.unbound` with a local sink push; the enqueued child item is fired with `Task.Item.fireWith`. The
   counters remain `0/0/0`: an unbound context carries no executor lifecycle and counts nothing.
4. Source scan: the bodies of `Executor.takeFor`, `submitLocalRaw`, `spawnLocalRaw`, `pushInjectRaw`,
   `pushItems`, `tryPushPinnedRaw` and `fireMetered` contain no lifecycle identifier, no `noteSpawn`/`noteFirstFire`/
   `noteSettle`, no `taskLifecycle?` and no `IO.sleep`; all but `fireMetered` contain no `monoNanosNow`, and
   `fireMetered` keeps exactly two `monoNanosNow` reads before its existing `else fire i x`. `TaskLifecycle.new`
   allocates three `AtomicUInt64.new` cells; `noteSpawn`/`noteFirstFire`/`noteSettle` each contain exactly one
   `fetchAddRelaxed` and no mutex/clock; `TaskLifecycle.read` contains three `loadAcquire` and no
   mutex/clock/write; `Executor.lifecycleCounters` contains no mutex/clock/lifecycle note; and
   `Task.Cancel.withLifecycle`/`Task.Cancel.lifecycle?` are pure (no IO/clock/lock/atomic). The plain
   spawn/settle path carries only the optional lifecycle field and option checks and adds no lifecycle clock
   read, lock, atomic write or token copy: `Task.Cancel.withLifecycle` has a `| none => c` fast path returning the
   token unchanged and exactly one `Cancel.ofImpl`, in the `| some _ =>` branch only. Positive controls:
   the same detectors find `fetchAddRelaxed` in `TaskLifecycle.noteSpawn`, `monoNanosNow` in
   `Executor.fireMetered`, and `Cancel.ofImpl` in `Task.Cancel.withLifecycle`. The forbidden hot-path regex
   (`lifecycle|Lifecycle|noteSpawn|noteFirstFire|noteSettle|taskLifecycle?`) and clock regex
   (`monoNanosNow|IO.sleep`) each match a synthetic sample containing those tokens through the same `count_occ`
   detector (`controlHotRegex`, `controlClockRegex`).

**Then.** Every `tlc5` behavior and source record holds: plain and metered results agree, plain reports `none` on
all lifecycle and carrier routes, metered reports `1/1/1` with carriers `some`, the unbound spawn records
`fired = true` with counters still `0/0/0`, all five source checks are `1`, and all five source controls
(`controlFetchAdd`, `controlClock`, `controlHelper`, `controlHotRegex`, `controlClockRegex`) hold (exit 2
otherwise).

**Why.** Metering is opt-in: plain executors and the plain item path carry only the optional lifecycle field and
option checks, add no lifecycle write, clock read, lock, token copy or allocation beyond that field, and
`Task.Cancel.withLifecycle` returns the token unchanged for `none` while copying only for `some`. The lifecycle
counters must be three relaxed atomic adds and three acquire loads, and an unbound context must not attribute
counts to an executor.

## TLC6 — documentation, awaitability table and pin detector

**Actor.** The fixture shell inspecting the checked-in documentation, awaitability table, lock-hotpath script and
dogfood census detector.

**Boundary.** `docs/interface.md`, `docs/async-guide.md`, `docs/design/13-runtime-contract.md`,
`docs/decisions.md`, `README.md`, `AGENTS.md`, the awaitability table pins, `tests/lock-executor-hotpath-contract.sh`
protected hashes, and `tests/dogfood-census-contract.sh DC1`.

**Given/When/Then.**

1. **Documentation needles.** Each required literal below is present in its named file, detected with the same
   fixed-string detector in the same run as the existing `No consistent counter snapshot` control in
   `docs/interface.md`:

   - `aggregate` (`docs/interface.md`): `The lifecycle counters are aggregate evidence, not span IDs or exact task durations.`
   - `api` (`docs/interface.md`): `` `Metrics.lifecycle : Option Sched.TaskLifecycleCounters` ``
   - `events` (`docs/interface.md`): `` `spawn` counts each counted spawn handle admission or launch, `firstFire` counts first entry into a spawned task's root step body, and `settle` counts the first-wins terminal settlement (`.completed` or `.cancelled`). ``
   - `snapshot` (`docs/interface.md`): `A lifecycle read is not a globally atomic snapshot: the three fields are independent acquire loads`
   - `quiescent` (`docs/interface.md`): `` On a quiescent executor `firstFire ≤ spawn` and `settle ≤ spawn` hold, and `settle` can exceed `firstFire` when a task is cancelled before first fire. ``
   - `noClock` (`docs/interface.md`): `No clock is read for lifecycle counters`
   - `wrap` (`docs/interface.md`): `` Lifecycle counters are native 64-bit counters that wrap modulo `2^64` ``
   - `root` (`docs/interface.md`): `` Root computations run by `Runtime.run`/`runFresh`/`runWith`/`runOn`/`runCarriers` are not counted ``
   - `routes` (`docs/interface.md`): `` Counted Phase 1 spawn routes are `Task.Async.spawn`, `Task.Async.spawnRoot`, `Runtime.Spawn.spawn`, `Runtime.Spawn.spawnCallerLaneOn`/`spawnCallerLane`, `Runtime.Spawn.spawnOn`, `Runtime.Handle.spawn`, `Runtime.spawnShared`, `Pinned.spawn`, `Pinned.start`/`startOn`, and `spawnGroupPinned`/`spawnGroupShared`; `Pinned.placeOn` bodies are intentionally uncounted ``
   - `noObserver` (`docs/interface.md`): `No observer type, hook callback registration or span ID is added`
   - `phase2` (`docs/interface.md`): `A general optional executor observer/hook seam is deferred to Phase 2`
   - `plain` (`docs/interface.md`): `` On a plain executor `Metrics.lifecycle` and `Executor.lifecycleCounters` are `none`; `Task.Cancel.withLifecycle` returns the token unchanged for `none`, and the plain spawn/settle paths add no lifecycle clock read, lock, atomic write or token copy, carrying only the optional lifecycle field and option checks. ``
   - `helpers` (`docs/interface.md`): `` `Task.Cancel.withLifecycle` and `Task.Cancel.lifecycle?` are pure helpers ``
   - `guide` (`docs/async-guide.md`): `` `TaskLifecycleCounters` ``
   - `guideUsage` (`docs/async-guide.md`): `` `Executor.lifecycleCounters` ``
   - `design` (`docs/design/13-runtime-contract.md`): `Task-lifecycle counters are additive aggregate evidence on metered executors`
   - `decisions` (`docs/decisions.md`): `aggregate task-lifecycle counters`
   - `readme` (`README.md`): `tests/task-lifecycle-counters-contract.sh TLC1`
   - `agents` (`AGENTS.md`): `tests/task-lifecycle-counters-contract.sh TLC1`

2. **Awaitability table and pins.** The `### Awaitability table` region of `docs/interface.md` has its measured
   row count, ten class headings and region sha256 recorded. The existing rows `LeanIn.Task.Cancel.new` and
   `LeanIn.Runtime.Spawn.spawnOn` are found by the same row detector in the same run as controls. The measured
   row count appears in `tests/chosen-worker-placement-contract.sh`,
   `tests/rehomed-serve-contract.sh`, `tests/compiled-item-guard-contract.sh`,
   `tests/direct-machine-fast-path-contract.sh` and `tests/machine-direct-connection-contract.sh`; the measured
   sha256 appears in the last three.
3. **Lock-hotpath protected hashes.** The `protected_files`/`protected_hashes` arrays in
   `tests/lock-executor-hotpath-contract.sh` agree with the measured sha256 of every listed file.
4. **Dogfood census.** `tests/dogfood-census-contract.sh DC1` exits 0 against the current tree.

**Then.** Every required `tlc6|doc` needle record is `1` and both the doc control (`No consistent counter
snapshot`) and row control are `1`; the awaitability pin agreement, lock-hotpath protected-hash agreement and
dogfood census records are `1`. A failed doc needle or a pin mismatch is exit 1; a failed doc/table detector
control or malformed table measurement is exit 2.

**Why.** The public lifecycle claim is only safe to advertise when the documentation states the aggregate
semantics, event definitions, snapshot non-atomicity, no-clock/wrap limits, root and route scope and deferred
Phase 2, and the table/census/hotpath pins are updated together with the documentation.

## Controls

- **Documentation detector control.** TLC6 finds the pre-existing `No consistent counter snapshot` phrase with
  the same fixed-string detector and in the same run as the required documentation needles.
- **Awaitability row detector control.** TLC6's row scanner finds the existing `LeanIn.Task.Cancel.new` and
  `LeanIn.Runtime.Spawn.spawnOn` `task-op` rows before trusting the measured table.
- **Source controls.** TLC4's `controlPlaceOn` finds `lifecycle := env.lifecycle` in `Pinned.placeOn`,
  `controlNoteSpawn` finds `noteSpawn` in `Pinned.spawn`, and `controlServePinned` finds `noteSpawn` in
  `servePinnedLaunch`; `controlOrder` accepts the synthetic accepted-then-spawn-then-refused and
  pinned-owner-then-spawn snippets while rejecting the near-miss snippets with `noteSpawn` before the accepted
  marker, after the refused marker, or before `pinnedOwnerPush`; `controlNoObserver` runs the no-observer regex on
  a sample containing
  `Observer`/`callback`/`hook`; and `controlDelegations` distinguishes `h.spawn` from `other.spawn`; TLC5's
  `controlFetchAdd` finds `fetchAddRelaxed` in `TaskLifecycle.noteSpawn`, `controlClock` finds `monoNanosNow` in
  `Executor.fireMetered`, and `controlHelper` finds `Cancel.ofImpl` in `Task.Cancel.withLifecycle`, using the
  same function-body scanners as the negative checks; `controlHotRegex` and `controlClockRegex` run the
  forbidden hot-path and clock regexes on synthetic samples containing those tokens.
- **Same-run public controls.** TLC1 records initial zero counters and existing `Metrics.carriers` rows before
  and after the child cycle; TLC2 records the exact `2/2/1` value both before and during pending cleanup and the
  deferred-completed reservation phases; TLC3 checks the child body never ran after the drain; TLC4 records every
  accepted route's value and every refusal; TLC5 runs the same program on plain and metered and records the
  unbound `fired = true` control with zero counters.

Detector controls, base-absence checks, parser/record-shape validation and build/invocation failures are setup
conditions (exit 2). Scenario public observations — initial zero counters, the `2/2/1` and `3/3/2` counter values,
`bodyRan = false`, accepted route values, refusal outcomes and the unbound `fired = true` reading — are asserted
`Then` outcomes; a wrong or missing one fails at exit 1, not exit 2.

## Command

The fixture builds the static LeanIn library and native link archives itself in the tree's `.lake` directory,
without `lake update` and without editing `lake-manifest.json`. A clean checkout needs the dev shell's Lean
toolchain; TLC1–TLC5 run the build and then one scenario, and TLC6 is pure text with no build:

```bash
nix develop -c bash tests/task-lifecycle-counters-contract.sh TLC1
```

Substitute `TLC2`, `TLC3`, `TLC4`, `TLC5` or `TLC6` for `TLC1`.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds and the same-run controls hold |
| 1 | the selected scenario's own `Then` failed: a wrong or missing public observation (initial zeros, `2/2/1` or `3/3/2` counter values, `bodyRan = false`, route values/refusal outcomes, unbound `fired = true`), a wrong counter/field value, a missing or repeated required record, a missing or malformed required record field, a failed source check, a missing documentation needle, or a failing pin/census check |
| 2 | setup/control failure: the target did not build, the caller did not compile, link or exit cleanly, the caller did not finish within the watchdog, a record is malformed (bad token shape, duplicate key or non-decimal numeric field), a base-absence/detector control did not hold, or a parser/record-shape check failed |

Exit 2 is never a check result: the invocation did not reach the assertion.

## Limits

- **Aggregate, not per-task or per-carrier.** `TaskLifecycleCounters` has no task identity, span ID, per-carrier
  attribution or timestamp; per-worker `fired`/`busyNanos` remains `Metrics.carriers`/`CarrierCounters`.
- **A read is not one atomic instant.** The three fields are independent relaxed atomic adds read by separate
  acquire loads; transient readings during concurrent work can show `firstFire`/`settle` above an old `spawn`
  reading. Only quiescent readings are asserted for the inequalities.
- **64-bit wrap.** The counters are native 64-bit words that wrap modulo `2^64`; wrap is not exercised here.
- **First-fire is root-action entry.** `firstFire` counts entry into a spawned task's root action body; there is
  no additional per-task one-shot guard beyond the single root action item.
- **Scope.** `Pinned.placeOn` bodies are intentionally uncounted; nested children spawned inside them carry the
  context lifecycle. Root computations, driver tokens, synthetic/unbound contexts and custom routes outside the
  documented list do not count.
- **No observer seam.** This contract pins the additive aggregate counters only; no observer type, callback
  registration, OTel/exporter hook or Phase 2 seam is exercised or expected.
- **Source scans are textual.** TLC4/TLC5 read the source text of `LeanIn/Runtime/Net.lean`,
  `LeanIn/Sched/Executor.lean` and `LeanIn/Task/Basic.lean`; they establish the named call sites and bodies as
  written and are not proofs about compiled or inlined code.
- **No private state or external system.** The fixture reads no private executor field, queue cell or waiter
  registry, and reaches no network service, language model or live clock.
