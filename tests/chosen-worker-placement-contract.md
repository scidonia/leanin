# The chosen-worker placement and targeted home wake contract

A runtime client with a `Runtime.Carriers` capability can ask for a chosen worker's exact started carrier loop,
place an unpinned root on that worker's existing per-worker pinned lane with `Runtime.Spawn.spawnOn`, observe
that lane's targeted home-wake dispatch counts, refuse out-of-range or closed lanes with typed constructors, and
cancel or stop-drain accepted home work without losing or duplicating settlement. This page pins those public
surfaces and their limits; it does not claim a throughput or scheduling guarantee.

The actor is the runtime client, the off-lane caller, and a runtime step running on another executor's carrier,
plus the caller-owned fixture mutexes, condition-variable gates and public `Task.Join` cells. The boundary is
the public `Runtime.Carriers.loopFor?`, `Runtime.Carriers.homeWakeCounts`, `Runtime.Carriers.count`,
`Runtime.Carriers.tids`, `Runtime.Carriers.loopObservations`, `Runtime.Spawn.spawnOn`, `Runtime.Spawn.spawn`,
`Runtime.WorkerPlacementRefusal`, `Runtime.startCarriersFrom`/`Runtime.startCarriersWith`,
`Runtime.Carriers.stop`/`Runtime.Carriers.join`, `Runtime.sharedPush`, `Runtime.wakeOwnerLoops`,
`Sched.Executor.tryPushPinnedRaw`, `Sched.Executor.setCarrierWake`, `Sched.Executor.stop`,
`Sched.Executor.ownerToken`/`OwnerToken.same`, `Sched.Executor.snapshot`/`Snapshot.pinnedTaken`,
`Task.Async.currentOwnerLane?`, `Task.Async.spawn`/`ofIO`/`finally`/`await`,
`Task.Join.new`/`onReady`/`waiterCount`/`value?`, `Task.Ctx.unbound`, `Task.Cancel.new`,
`Task.Task.cell` (public field)/`Task.Task.cancel`, `Task.Item.ofAction`, and `IO.getTID`. No private queue,
route table, handle cell or waiter field is read (`Task.Task.cell` is a public field, not private state), and no
scenario uses a socket, listener, live clock assertion, external service or model call.

## The fixture

`tests/chosen-worker-placement-contract.sh` selects exactly one scenario `CW1`–`CW7`. `CW1`–`CW6` build
`controls` once, copy its link response without the executable's root object, append the runtime, task and
executor objects the temporary public caller needs, build the interpreter loader in `mktemp` scratch, compile
one embedded public-API Lean caller with `lake env lean --load-dynlib=<loader> --stdin -c`, link it with
`lake env leanc`, and run the selected scenario under a bounded watchdog. `CW7` is a pure text and selector
check; it builds and runs no Lean code. Every invocation cleans its temporary directory.

Synchronization uses fixture-owned one-shot `Std.Mutex`/`Std.Condvar` events, blocking gates, public `Task.Join`
cells and `Task.Async.await`, with no elapsed-time assertion or timing-dependent decision; the bounded
`IO.sleep` poll for a carrier's `ownerTid` is the only sleep and its expiry is a setup error. Carrier thread
ids are read from public `Carriers.loopObservations` rows bound by `workerIndex`, never from list position, and
a thread id is never treated as a worker index. Worker identity inside a body is read from
`Task.Async.currentOwnerLane?` and compared with `Sched.Executor.OwnerToken.same` against an executor's public
`ownerToken` and the expected worker index. A watchdog timeout is a setup error (exit 2), never a scenario
failure. The emitting caller records sentinel values (`none`/`0`) for steps that did not run, so a wrong-thread
or wrong-arm outcome fails at the scenario's own assertion.

Every scenario prints one `|`-separated record; fields never contain `|`. Exit status is 0 when the selected
scenario's assertions and same-run controls hold, 1 when the scenario's own assertion fails, and 2 on a setup,
build, compile, link, run, watchdog, malformed/missing record or detector self-control error.

## Records

```
cw1|loop1=<some|none>|loop2=<some|none>|loop0=<none>|loop3=<none>|loop99=<none>|loop1Handle=<u64|none>|loop2Handle=<u64|none>|handlesDistinct=<yes|no>|obs1Worker=<n|none>|obs2Worker=<n|none>|worker1OwnerTid=<tid|none>|worker2OwnerTid=<tid|none>|loop1OwnerTid=<tid|none>|loop2OwnerTid=<tid|none>|loop1Native=<u64>|obs1Native=<u64>|loop2Native=<u64>|obs2Native=<u64>|loop1Poll=<n|none>|obs1Poll=<n|none>|loop2Poll=<n|none>|obs2Poll=<n|none>|loop1Signal=<text>|obs1Signal=<text>|loop2Signal=<text>|obs2Signal=<text>|loop1ObsMatch=<yes|no>|loop2ObsMatch=<yes|no>|homeCount=<n>|home1Worker=<n|none>|home1Count=<n|none>|home2Worker=<n|none>|home2Count=<n|none>|homeRepeatSame=<yes|no>|carrierCount=<n>|tidsCount=<n>|obsCount=<n>|error=<none|text>
cw2|spawn1=<ok|error:r>|spawn2=<ok|error:r>|waiter=<ok|error:r>|order=<text>|body1Tid=<tid|none>|body1LaneWorker=<n|none>|body1TokenSame=<yes|no>|body1ChildTid=<tid|none>|body1ChildLaneWorker=<n|none>|body1ChildTokenSame=<yes|no>|body1ContTid=<tid|none>|body1ContLaneWorker=<n|none>|body1ContTokenSame=<yes|no>|body1Value=<text>|await1=<text>|body2Tid=<tid|none>|body2LaneWorker=<n|none>|body2TokenSame=<yes|no>|body2ChildTid=<tid|none>|body2ChildLaneWorker=<n|none>|body2ChildTokenSame=<yes|no>|body2ContTid=<tid|none>|body2ContLaneWorker=<n|none>|body2ContTokenSame=<yes|no>|body2Value=<text>|await2=<text>|worker1OwnerTid=<tid|none>|worker1ObsCount=<n>|worker1ObsWorker=<n|none>|w0PinnedTaken=<n>|w1PinnedTaken=<n>|bodiesOnWorker0=<n>|bodiesOnWorker1=<n>|controlSpawn=<ok|error:r>|controlOwnerTid=<tid|none>|controlTid=<tid|none>|controlLaneWorker=<n|none>|controlTokenSame=<yes|no>|controlValue=<text>|controlAwait=<text>|controlObsCount=<n>|controlObsWorker=<n|none>|error=<none|text>
cw3|worker0OwnerTid=<tid|none>|worker1OwnerTid=<tid|none>|homeWorkers=<text>|w0Before=<n>|w1Before=<n>|wrapBefore=<n>|spawnA=<ok|error:r>|w0AfterA=<n>|w1AfterA=<n>|wrapAfterA=<n>|spawnA2=<ok|error:r>|w0AfterA2=<n>|w1AfterA2=<n>|wrapAfterA2=<n>|waiterA=<ok|error:r>|acceptedPinned=<accepted|refused>|wrapAfterPinned=<n>|stopDone=<yes|no>|wrapAfterStop=<n>|bodyATid=<tid|none>|bodyALaneWorker=<n|none>|bodyATokenSame=<yes|no>|bodyA2Tid=<tid|none>|bodyA2LaneWorker=<n|none>|bodyA2TokenSame=<yes|no>|bodiesOnWorker0=<n>|bodiesOnWorker1=<n>|awaitAValue=<text>|awaitA2Value=<text>|lifecycleJoined=<text>|lifecycleSpawnB=<ok|error:r>|lifecycleOldTid=<tid|none>|lifecycleNewWorker1Tid=<tid|none>|lifecycleBTid=<tid|none>|lifecycleBLaneWorker=<n|none>|lifecycleBTokenSame=<yes|no>|lifecycleBRuns=<n>|lifecycleBValue=<text>|error=<none|text>
cw4|outRange2=<text>|outRange99=<text>|postStop=<text>|refusedBodyRuns=<n>|controlSpawn=<ok|error:r>|controlOwnerTid=<tid|none>|controlTid=<tid|none>|controlLaneWorker=<n|none>|controlTokenSame=<yes|no>|controlBodyValue=<text>|controlAwaitValue=<text>|controlBodyRuns=<n>|error=<none|text>
cw5|aSpawn=<ok|error:r>|aWaiterBefore=<n>|aWaiterAfter=<n>|aCancel=<ok|error:text>|aValue=<text>|aDeliveries=<n>|aSecondCancel=<ok|error:text>|aSecondValue=<text>|aSecondDeliveries=<n>|aBodyRuns=<n>|aFollowupRan=<0|1>|bSpawn=<ok|error:r>|bStarted=<n>|bTid=<tid|none>|bLaneWorker=<n|none>|bTokenSame=<yes|no>|bCancel=<ok|error:text>|bCleanupRuns=<n>|bAwaitRuns=<n>|bValue=<text>|bPostCancelRuns=<n>|cSpawn=<ok|error:r>|cStarted=<n>|cTid=<tid|none>|cLaneWorker=<n|none>|cTokenSame=<yes|no>|c2Spawn=<ok|error:r>|c2Tid=<tid|none>|c2LaneWorker=<n|none>|c2TokenSame=<yes|no>|stopDone=<yes|no>|cAwaitRuns=<n>|c2AwaitRuns=<n>|cValue=<text>|c2Value=<text>|postStopSpawn=<text>|postStopBodyRuns=<n>|error=<none|text>
cw6|aTid=<tid|none>|aLaneWorker=<n|none>|aTokenSameA=<yes|no>|aTokenSameB=<yes|no>|bSpawn=<ok|error:r>|bTid=<tid|none>|bLaneWorker=<n|none>|bTokenSameB=<yes|no>|bTokenSameA=<yes|no>|cSpawn=<ok>|cTid=<tid|none>|cLaneWorker=<n|none>|cTokenSameB=<yes|no>|cTokenSameA=<yes|no>|bValue=<text>|cValue=<text>|workerA1Tid=<tid|none>|workerB0Tid=<tid|none>|workerB1Tid=<tid|none>|obsACount=<n>|obsBCount=<n>|error=<none|text>
chosen-worker-placement-contract|CW7|ok|awaitabilityRegionRows=<n>|awaitabilityRows=<n>|awaitabilitySha=<hex>
```

`yes`/`no` fields report `Sched.Executor.OwnerToken.same` or boolean observations; `none` is the sentinel for a
step or read that did not produce a value. Only the detail payload after `error:` is diagnostic and not
asserted except for the fixture-owned hook payload `cw3-hook-fail`; outcome and constructor fields
(`outRange2`, `outRange99`, `postStop`, `postStopSpawn`, `aCancel`, `aSecondCancel`, `bCancel`,
`lifecycleJoined`, and the `ok` expectations) are asserted by exact value.

## CW1 — `Carriers.loopFor?` exact handles and `homeWakeCounts` read-only surface

**Actor.** A runtime client holding a `Carriers` capability from public `Runtime.startCarriersFrom`.

**Boundary.** Public `Carriers.loopFor?`, `Carriers.homeWakeCounts`, `Carriers.count`, `Carriers.tids` and
`Carriers.loopObservations` on a fresh executor with carriers started for workers `1` and `2` (the executor has
three worker lanes so workers `1` and `2` are both valid, and worker `0` is unstarted).

**Given.** `Sched.Executor.new LeanIn.Task.Item 0 3`; `Runtime.startCarriersFrom e 1 2`.

**When.** The caller waits only until both started carriers report an `ownerTid` in public `loopObservations`,
then reads `loopFor?` for workers `1`, `2`, `0`, `3`, `99`, reads `homeWakeCounts` twice, `count`, `tids` and
`loopObservations`, stops and joins the carriers, and reads each returned loop's public `ownerTid?`,
`nativeHandle`, `pollCount` and `signalWaiterObservation` against the joined observation rows.

**Then.** `loopFor? c 1` and `loopFor? c 2` are both `some`, with distinct native handles; each returned loop's
public observation matches the `loopObservations` row whose `workerIndex` is that worker; `loopFor? c 0`,
`loopFor? c 3` and `loopFor? c 99` are `none` (no unstarted admission and no modulo normalization);
`homeWakeCounts c` has exactly the started workers `1` and `2` in started order, each with initial count `0`,
and two consecutive reads are identical (read-only); `Carriers.count c = 2`, `tids` and `loopObservations`
are non-empty.

**Why.** A caller naming a worker must get exactly that worker's started loop or `none`, and must be able to
read the per-started-carrier dispatch counts without mutating them.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — `Carriers.loopFor?` and
`Carriers.homeWakeCounts` are absent under any name; compile probes fail unknown identifier and base-source
searches are zero, while the same compile/search detector accepts existing `Carriers.loopObservations` and
`Runtime.startCarriersFrom`, and a base runtime probe reads those observations.

## CW2 — chosen-worker root placement, lane identity, firing index and owner FIFO home lane

**Actor.** An off-lane caller invoking public `Spawn.spawnOn e 1 a` on a fresh two-worker executor.

**Boundary.** Public `Spawn.spawnOn`, returned `Task.Task` handles and `Task.Async.await`, public
`Task.Async.currentOwnerLane?`, `IO.getTID`, public `Carriers.loopObservations` and `Sched.Executor.snapshot`
pinned-lane take counts.

**Given.** Fresh two-worker executor with no carrier started initially; fixture-owned mutexes for run order and
per-lane body counts.

**When.** The caller calls `Spawn.spawnOn e 1 a1` and `Spawn.spawnOn e 1 a2` before any carrier starts, starts
only worker `1`'s carrier, waits for its `ownerTid`, queues a waiter through `Spawn.spawnOn e 1` that awaits
both handles, awaits the waiter's completion event, reads the executor snapshot and loop observations, and runs
the same-run control `Spawn.spawn e0 .normal a0` on a second executor with worker `0`'s carrier started. Each
body records its id in the fixture order list under the mutex, reads its own lane and thread id, spawns a child
whose own lane/thread is recorded, awaits that child to record its continuation lane/thread, and returns a value
derived from its id and thread id.

**Then.** Both roots were accepted and their returned values cross the awaited handles unchanged; the order
list is `a1,a2`; both bodies and their children and post-await continuations run on worker `1`'s carrier thread
with lane worker `1` and a token satisfying `OwnerToken.same` against `e.ownerToken`; no body ran on worker `0`
(`bodiesOnWorker0 = 0` against `bodiesOnWorker1 = 2`, snapshot pinned-lane takes `w0 = 0` against `w1 >= 2`);
the control body runs on worker `0`'s carrier thread with lane worker `0` and `e0`'s token and its value
crosses its handle unchanged.

**Why.** Chosen-worker placement must use the exact chosen worker's existing owner FIFO home lane, name that
worker in the firing context and continuations, and leave the existing worker-0 spawn path unchanged.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — `Spawn.spawnOn` is absent
under any name; compile probe fails unknown identifier and base-source search is zero, while existing
`Spawn.spawn` and `runFresh` compile and a base probe runs `Spawn.spawn` on worker `0` with its lane/token.

## CW3 — home-lane targeted wake counters, single-waiter semantics and released-loop lifecycle

**Actor.** An off-lane caller on a fresh executor with carriers started for workers `0` and `1`, with the
process-wide carrier wake wrapped by a counting callback through public `Sched.Executor.setCarrierWake`
(incrementing a fixture counter under a lock, then running `Runtime.wakeOwnerLoops`).

**Boundary.** Public `Spawn.spawnOn`, `Carriers.homeWakeCounts`, `Sched.Executor.setCarrierWake`,
`Sched.Executor.tryPushPinnedRaw`, `Sched.Executor.stop`, `Runtime.startCarriersFrom`,
`Runtime.startCarriersWith` and `Carriers.join`.

**Given.** Fresh two-worker executor; `startCarriersFrom e 0 2`; one-shot fixture gate holding the first body's
completion until the caller has read the synchronous counters; a fresh executor for the failed-start-hook
lifecycle check.

**When.** Install the counting wrapper; record the baseline home counts and wrapper count; call `Spawn.spawnOn
e 1 a`, read the counters synchronously, call `Spawn.spawnOn e 1 a2`, read them again, enqueue a waiter through
`Spawn.spawnOn e 1` for both handles, call `Sched.Executor.tryPushPinnedRaw e 0` with a public
`Task.Item.ofAction (pure ())`, call `Sched.Executor.stop e`, release the body gate, await the waiter, and
stop/join the carriers. Then, on a fresh executor `e2` that is not stopped, start a worker-`1` carrier with a
start hook that throws, catch the failing `Carriers.join`, call `Spawn.spawnOn e2 1 b`, start a fresh worker-`1`
carrier, await `b` through a waiter, and stop/join.

**Then.** After the first `spawnOn e 1 a` returns, worker `1`'s home-wake count is its baseline plus one,
worker `0`'s is unchanged, and the process-wide wrapper count is unchanged; the second `spawnOn e 1 a2` moves
worker `1`'s count by another one; `tryPushPinnedRaw e 0` is accepted and moves the wrapper count by at least
one; `Sched.Executor.stop e` moves the wrapper count by at least one; both bodies run on worker `1` with its
lane and token and none on worker `0`; the awaited body values cross unchanged. On the lifecycle executor, the
failed join reports `error:cw3-hook-fail`, `Spawn.spawnOn e2 1 b` is accepted after the failed carrier's loop
was released and the executor was not stopped, and the restarted worker-`1` carrier runs `b` exactly once on
its new owner thread with lane worker `1` and `e2`'s token, settling its handle with the unchanged value.

**Why.** A home push must wake only the target worker's installed loop without disturbing the process-wide
carrier wake, and a released carrier loop's handle must never be woken after teardown.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — `Spawn.spawnOn`,
`Carriers.homeWakeCounts` and `Runtime.wakeCarrierLoopIfRegistered` are absent under any name; compile probe
fails unknown identifiers and base-source searches are zero, while existing `Runtime.wakeOwnerLoops`,
`Sched.Executor.tryPushPinnedRaw` and `Sched.Executor.setCarrierWake` compile and a base probe with a counting
`setCarrierWake` wrapper observes pushes and stop moving the wrapper.

**Documented limit.** The executor's shared condition variable is one `Std.Condvar` with `notifyAll`, so a
home push may wake other parked condvar waiters spuriously; only the target lane's readiness word is set and
only the target worker's installed loop wake runs. No scenario asserts a per-worker condition variable.

## CW4 — invalid and stopped worker refusals and body-unrun controls

**Actor.** A caller on a fresh executor invoking public `Spawn.spawnOn` with out-of-range workers and after
stopping the executor with a valid worker, plus an accepted pre-stop control call.

**Boundary.** Public `Spawn.spawnOn` result constructors `WorkerPlacementRefusal.invalidWorker` and
`.stoppedLane`, body-run counters, and the accepted control's handle settlement and lane/thread observation.

**Given.** Fresh two-worker executor with worker `0`'s carrier started for the control; separate fixture bodies
for the refused path and the control path.

**When.** Call `Spawn.spawnOn e 2 refused` and `Spawn.spawnOn e 99 refused`, then `Spawn.spawnOn e 0 control`
and await its accepted handle through a waiter; call `Sched.Executor.stop e`; call `Spawn.spawnOn e 1 refused`;
read all counters and stop/join the carriers.

**Then.** Both out-of-range calls return `error:invalidWorker`; the post-stop call on valid worker `1` returns
`error:stoppedLane`; the refused body-run count stays `0` and no handle is returned on any refusal (the result
is an error); the accepted control returns `ok`, its body runs exactly once on worker `0`'s thread and lane with
`e`'s token, and its value crosses the settled handle unchanged.

**Why.** A refusal must be a typed value distinguishable by cause, must return no handle, and must run no body,
while an accepted call in the same run proves the detector sees real execution.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — `Spawn.spawnOn` and
`WorkerPlacementRefusal` are absent under any name; compile probe fails and base-source search is zero, while
existing `Spawn.spawn` and `spawnCallerLaneClosedMessage` compile and a base probe shows an accepted spawn body
running and a post-stop spawn refusal/closed message.

## CW5 — `spawnOn` cancellation, no-loss and stop drain

**Actor.** A caller holding accepted `Spawn.spawnOn` handles, cancelling before and after start, and stopping
an executor with queued home-lane work.

**Boundary.** Public `Task.Task`/`Task.Join` await, `Task.Task.cancel`, `Task.Async.finally`,
`Task.Async.await`, `Sched.Executor.stop`, `Carriers.stop`/`Carriers.join`, and fixture-owned run, cleanup and
settlement-delivery counters.

**Given.** Three independent fresh two-worker executors for the three phases; fixture-owned one-shot events and
public `Task.Join` cells.

**When.**
1. Queue `Spawn.spawnOn e1 1 a` before worker `1`'s carrier starts, register a public `Task.Join.onReady`
   waiter with a counting push, cancel the handle with a first cancellation value, cancel a second time with a
   different value, read the settled value and delivery count, then start worker `1`'s carrier and queue a
   follow-up home item so the skipped item is drained in FIFO order.
2. On an executor with worker `1`'s carrier running, start an `Async.finally` body that signals its start and
   parks on a fixture `Task.Join` cell; queue a waiter through `Spawn.spawnOn e2 1` that awaits the handle and
   counts its continuation; cancel the handle with the finalizer registered; await the waiter's completion.
3. On an executor with worker `1`'s carrier running, start `Spawn.spawnOn e3 1 c` and hold its body on a gate,
   queue `Spawn.spawnOn e3 1 c2` and a waiter through `Spawn.spawnOn e3 1`, call `Sched.Executor.stop e3`,
   release the gate, await the waiter, then call `Spawn.spawnOn e3 1 d` after stop.

**Then.**
1. Cancel-before-run settles once with the first value, delivers its registered waiter exactly once, the second
   cancel leaves the value and delivery count unchanged, the body runs `0` times, and the follow-up home item
   runs after the skipped item is drained.
2. Cancel-after-start runs the registered finalizer exactly once, settles the handle once with the cancellation
   value, the waiter continuation runs once, and the parked body's post-cancel step runs `0` times.
3. Queued accepted `c` and `c2` complete on worker `1` with their values crossing the awaited handles and each
   waiter continuation running once; `spawnOn d` after stop returns `error:stoppedLane` and `d`'s body runs
   `0` times.

**Why.** Cancellation and stop must preserve first-wins settlement, exactly-once cleanup and no lost accepted
home work, and a closed lane must refuse new work without running its body.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — `Spawn.spawnOn` and the
chosen-worker home-lane route are absent under any name; compile probe and base-source search are zero, while
existing `Spawn.spawn`/cancel and stop-drain controls (`tests/cancel-handler-contract.sh`,
`tests/stop-drain-contract.sh`) and a base probe of `Spawn.spawn` cancel-before-start and stop drain hold.

## CW6 — explicit executor and worker is not refused as foreign; cross-executor control

**Actor.** A runtime step running on executor A's worker-`1` carrier invoking public `Spawn.spawnOn eB 1` and
the existing `Spawn.spawn eB .normal` control for a different executor B.

**Boundary.** Public `Spawn.spawnOn`, `Spawn.spawn`, two executors' public `ownerToken`,
`Task.Async.currentOwnerLane?`, `IO.getTID`, and `Carriers.loopObservations`.

**Given.** Executor A: two workers with carrier started for worker `1`; Executor B: two workers with carriers
started for workers `0` and `1` (worker `0` is needed so the existing control body has a B worker-`0` thread).

**When.** Queue `aStep` on A's worker `1` through `Spawn.spawnOn eA 1`; from `aStep` record its own thread and
lane, call `Spawn.spawnOn eB 1 b`, call `Spawn.spawn eB .normal c`, await both handles, and signal completion.

**Then.** `Spawn.spawnOn eB 1 b` returns `ok`; body `b` runs on B's worker-`1` carrier thread with lane worker
`1` and B's token (not A's token and not A's carrier thread); control body `c` runs on B's worker-`0` carrier
thread with B's token and worker `0`; both awaited values cross unchanged; A's step ran on A's worker-`1`
carrier with A's token.

**Why.** An explicit executor and worker in public `Spawn.spawnOn` authorizes the target even when called from
another executor's carrier, matching the existing explicit-executor `Spawn.spawn` acceptance.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — `Spawn.spawnOn` is absent
under any name; compile probe and base-source search are zero, while existing `Spawn.spawn` compiles and a base
probe running `Spawn.spawn eB .normal c` from an A-lane step observes B's worker `0` thread and token.

## CW7 — documentation, awaitability rows and fixture selector check

**Actor.** The CLI running the fixture's pure text/static mode `CW7` over the repository files, without a Lean
build or run.

**Boundary.** Text detectors over `docs/interface.md`, `docs/design/04-pinning.md`, `docs/PERFORMANCE.md`,
`README.md`, `AGENTS.md`, `tests/chosen-worker-placement-contract.md`,
`tests/chosen-worker-placement-contract.sh`, and the existing fixture selector files
`tests/pinned-placement-entry-contract.sh` and `tests/machine-direct-connection-contract.sh`.

**Given.** The final documentation revision carrying the new public entries, narrative and measurement
section.

**When.** Run `tests/chosen-worker-placement-contract.sh CW7`; it extracts the awaitability table rows and
narrative passages, checks the design and performance pages, checks the fixture selectors and its own refusal
of an unknown selector, and checks the existing controls in the same run. The documentation pin fixtures
`tests/effect-naming-contract.sh EN1`, `tests/machine-direct-connection-contract.sh MD7`,
`tests/compiled-item-guard-contract.sh CIG4`, `tests/direct-machine-fast-path-contract.sh DM6` and
`tests/lock-executor-hotpath-contract.sh SCOPE` are run separately as their own focused checks; updating their
pinned table counts, region hash and refusal-table hash (including DM6's pins) belongs to the documentation
change, not to this fixture.

**Then.** `docs/interface.md`'s awaitability table contains exactly one row each for
`LeanIn.Runtime.Spawn.spawnOn` = `task-op`, `LeanIn.Runtime.serveRehomed` = `io`,
`LeanIn.Runtime.Carriers.homeWakeCounts` = `io`, and
`LeanIn.Runtime.wakeCarrierLoopIfRegistered` = `plumbing`; no row exists for `Carriers.loopFor?` or the
internal `LeanIn.Sched.Executor` plumbing helpers; the required narrative passages name exact-worker/no-modulo
`loopFor?`, read-only per-started-carrier `homeWakeCounts`, home-lane reuse of `PinnedCell` with its
single-waiter `notifyAll` caveat, targeted per-worker wake with registry-guarded
`wakeCarrierLoopIfRegistered` and `clearHomeWake` teardown, `spawnOn` refusal constructors and firing-index
behavior, and `serveRehomed` multi-target round-robin by accepted ordinal with worker-0 acceptor reservation,
inline `Conn → CompletionOf IO.Error Unit → IO Unit` body shape and async-handler limit, direct/fallback
eligibility and MD limits, worker-0 owner-poll session reuse, and no throughput guarantee; the table region has
10 class headings, 699 table lines and 679 parsed `LeanIn.*` rows (the additive `LeanIn.Net.Unix.peerCredentials` `machine-op` and `LeanIn.Net.Unix.pinnedPeerCredentials` `pinned` rows move the extraction to the 699-line / 679-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` value with the 10 class headings unchanged; combined P303/P304/P305/N298 extraction, the P308 pollable descriptor source slice's eleven `LeanIn.Runtime.Io.IoSource` rows: six `machine-op` `adopt`/`close`/`read`/`register`/`waitReady`/`write`, three cps-only `readWithdrawable`/`waitReadyWithdrawable`/`writeWithdrawable`, and two `io` `isClosed`/`rawFd?`, the Submitted cancel/drain lifecycle's three `LeanIn.Runtime.Submitted.cancel`/`.drain`/`.cancelAndDrain` `task-op` rows, the two Runtime plumbing rows `LeanIn.Runtime.inCarrierTeardown` and `LeanIn.Runtime.ownerLanePush`, and the later 0.32.0 issue #317 `LeanIn.Runtime.PinnedConn.readinessAsync` `machine-op` and `LeanIn.Runtime.PinnedConn.observeReadiness` `pinned` rows, the issue #311 cooperative blocking cancellation rows, and the #334 `LeanIn.Runtime.Pinned.local`/`LeanIn.Runtime.Pinned.withLocal` `pinned` rows, region sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`, reconciled from the stale 688-line / 668-row / `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` pin to the measured extraction, which moved from the withdrawn 681-line / 661-row / `1ec15d56dd178d71d7b9f3f45918928d45f565bfd683c1642c2d447e4fc811b1` P308 value through the 683-line / 663-row / `0759e8a7c31ea6237844785002edb855615ea8b62f927bac73e0723c3afd9e16` issue #317 value and the 686-line / 666-row / `9b2d26408da8423f65d14146822ffdd7528a8450d574701469f52aa61f780f28` S316 value), and its region hash is reported; the issue #337 re-pin on 2026-12-30 pins the awaitability region at 10 class headings, 699 table rows, 679 parsed `LeanIn.*` rows and sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`;
`docs/design/04-pinning.md` carries the placement, wake, rehome and limit narrative; `docs/PERFORMANCE.md`
keeps 22 numbered headings 1..22 with a unique `## A255:` heading and one unnumbered L293 heading with a measured commit and limits;
`README.md` stays free of `L293`, `Spawn.spawnOn`, `serveRehomed` and `chosen-worker` outside the two exact historical changelog bullet lines (0.29.0 and 0.30.0), each excluded by exact full-line equality before the forbidden-token regex runs and each asserted to occur exactly once; `AGENTS.md` names
`chosen-worker-placement-contract`, `bench/placement.sh` and selector `CW1`; the fixture exposes `CW1`–`CW7`
in its usage and exits 2 on an unknown selector; no timing or throughput assertion appears in the fixture as a
pass condition.

The issue #338 re-pin on 2026-12-30 moves the awaitability table extraction to 10 class headings, 701 table lines, 681 parsed `LeanIn.*` rows and sha256 `2754ca43138afae9c2a2b74b1cc068535663e1f64e97c4144dee2ae18b16be4f` after adding the two `io` rows `LeanIn.Runtime.servePinnedListener` and `LeanIn.Net.Unix.servePinnedListener`, superseding the issue #337 699-line / 679-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` values above as history; the 10 class headings, 21 machine-direct rows and 82-row refusal table/hash `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719` are unchanged.

**Same-run affirmative controls.** The static detectors find existing rows
`LeanIn.Runtime.Carriers.loopObservations` and `LeanIn.Runtime.serveSingleOwner`, headings
`### Awaitability table` and `## 9. Refusal messages`, the unchanged 82-row refusal table with exact identity
hash `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719`, and existing fixture selectors `PE1`
and `MD1`. The absence detectors are likewise controlled in the same run: the README forbidden-token regex is
shown matching a fixture-owned line carrying one of its tokens before `README.md` is checked, the exact
historical 0.29.0 and 0.30.0 changelog lines are excluded only by full-line equality while a one-character
near-miss version, a history-plus-new-forbidden fixture and an accompanying forbidden line remain flagged, a
history-only README fixture carrying the exact historical line passes after exclusion, and each historical
line is asserted to occur exactly once in `README.md`; the timing/throughput token regex is
shown matching a fixture-owned token line before the fixture source is checked; and each awaitability-row
absence query (`Carriers.loopFor?` and each `LeanIn.Sched.Executor` plumbing helper) is shown finding a
fixture-owned row carrying that name before absence is asserted in `docs/interface.md`.

**Why.** The public surface is only complete when its awaitability classes, behavior narrative, limits and
fixture selectors agree with the implementation.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `focused alternative` — a static
documentation/selector check with no pre-fix runtime assertion; the new rows, narrative and fixture paths are
absent at base while the same detectors find the existing rows, headings and fixture selectors named above.
