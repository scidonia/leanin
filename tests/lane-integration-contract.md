# Lane-handoff wake-adapter integration contract

The public runtime wake adapters over the lane-handoff modules are `PinnedConn.attachWake` plus
`WakeRegistration`, `SharedWake`, and `ExternalWorker`. This page pins their public promises: a retained wake
registration carries an observable route kind, owner identity, closed state and strict owner-push target; a
pinned connection attaches to its owner lane and refuses a foreign caller; a fixed worker of a shared executor
wakes a scheduler-parked owner and a native-poll-parked owner through the existing foreign pinned push and
carrier wake; and an external worker runs a dedicated OS thread that serves MPSC owner waits and explicit SPSC
`deliverWake` pumps, drains internal closing continuations, and refuses after shutdown.

Every scenario acts at a public boundary and uses real LeanIn executors, carriers, handoff queues, rings and
adapters. No scenario reads a private field, private queue state, or source text as behavior, stages a
production cut, reaches a network service, a language model, or a live clock, or treats elapsed time as an
ordering mechanism. Synchronization uses one-shot mutex/condition-variable gates, task-layer handles and
read-only polling of public observations (`Mpsc.ownerArmed`, `Sched.Executor.observe`,
`Carriers.loopObservations`, `Carriers.carrierSnapshots`, `ExternalWorker.attachWake` refusal state). The outer
watchdog bounds only a hang.

**Actor.** A downstream LeanIn caller using the public runtime, handoff and executor operations. Where a
scenario needs a producer distinct from the owner, the producer is the fixture's calling thread or a dedicated
OS thread, and its `IO.getTID` is recorded separately from the owner's.

**Boundary.** The public adapter operations and the public handoff operations they feed: `WakeRouteKind`,
`WakeRefusal`, `WakeAttachResult`, `WakeRegistration.routeKind`/`ownerWorker?`/`matchesOwner`/`target`/`isClosed`/
`close`, `PinnedConn.attachWake`, `PinnedConn.route`, `SharedWake.new`/`attach`/`ownerWorker?`/`close`,
`ExternalWorker.new`/`spawn`/`attachWake`/`shutdownAndWait`, `Mpsc.new`/`attachOwner`/`tryOffer`/`awaitOwner`/
`takeDataBatch`/`settleInFlight`/`ownerArmed`/`ownerWakeRefusedCount`/`dataCount`/`inFlight`,
`SpscRing.new`/`attachProducer`/`attachConsumer`, `SpscProducer.tryOffer`,
`SpscConsumer.arm`/`tryTake`/`deliverWake`, `Sched.Executor.ownerToken`/`newMetered`/`stop`/`observe`/
`carrierSnapshots`/`setCarrierWake`, `Runtime.startCarriers`/`Carriers.stop`/`Carriers.join`/
`Carriers.loopObservations`/`Carriers.carrierSnapshots`/`wakeOwnerLoops`, `Runtime.Leaf.awaitSignal`,
`Task.Async.await`/`Task.Async.push`, `Task.Task.cancel`, `Task.Join.await`/`Task.Join.resolveFirst`, and
`Task.Join.value?`. `Runtime.serveGroupCarriers` admits the two loopback connections used to obtain real
`PinnedConn` handlers in LI1; a same-host raw loopback client holds each connection, and no other network traffic
is generated.

**Records.** Each invocation prints its declared record lines on stdout, with `|`-separated `key=value` fields in
a fixed order parsed by named key. Record grammar, shape and parse failures — a missing, extra, duplicated,
empty, reordered or malformed field or value syntax, an absent or multiple record line, or the wrong record
shape or order — are setup errors and exit 2, as are a failed build, compile, link or launch, a watchdog expiry,
or a subject `setupError` exit 2. Exit 1 is the selected scenario's own `Then` failure: a parsed field-value
relation mismatch, a missing expected stage marker with a record present, a listing mismatch, an unknown-case
behavior failure, or the subject controls' own exit 1/`assertionFailed`. Exit 0 is every relation holding.
Exit 3 is the base absence observation.

**Limits.** `ExternalWorker` uses one short target-local `Std.Mutex` over its queue and admission bookkeeping,
so a producer can briefly block on that lock. SPSC exposes no Lean-visible eventfd descriptor or blocking wait:
`arm`, `tryDrainWake`, `deliverWake` and `drain` are nonblocking, so `ExternalWorker` supports SPSC only as the
target of an explicit `SpscConsumer.deliverWake` pump driven from another thread, not as an autonomous blocking
SPSC consumer. An accepted task that never quiesces makes `ExternalWorker.shutdownAndWait` wait until it is
cancelled or settled; blocked task handles are not guaranteed to settle after stop. Shutdown does not set a live
registration's own closed bit: a prompt through a still-open registration is refused by the stopped worker
phase. The `WakeRegistration.target` fallback is a no-op refusal sink and is never a shared execution route.

## Commands

```bash
nix develop -c bash tests/lane-integration-contract.sh LI1
nix develop -c bash tests/lane-integration-contract.sh LI2
nix develop -c bash tests/lane-integration-contract.sh LI3
nix develop -c bash tests/lane-integration-contract.sh LI4
nix develop -c bash tests/lane-integration-contract.sh LI5
nix develop -c bash tests/lane-integration-contract.sh base
```

The fixture builds `LeanIn:static`, `netuv`, `pinned_cell`, `lane_handoff_common`, `lane_handoff_mpsc`,
`lane_handoff_spsc`, and `sync_core`, compiles `tests/lane-integration/LaneIntegration.lean` with
`lake env lean --stdin -c` into a file under a `mktemp -d` workspace removed on exit, and links with:

```text
lake env leanc -o <exe> <caller.c> -L .lake/build/lib -lleanin_LeanIn -llane_handoff_mpsc -llane_handoff_spsc -lsync_core -llane_handoff_common -lpinned_cell -lnetuv -luv
```

## LI1 — pinned connection owner-lane wake adapter

**Actor.** A downstream LeanIn application caller driving `Runtime.serveGroupCarriers` on two metered executors
(`e0` and `e1`), with a pinned handler on each worker 0 and one loopback peer per accepted connection; a
counting, no-op-wake test action stands in for a shared fallback execution probe.

**Boundary.** `PinnedConn.attachWake`, `WakeRegistration` observations and `WakeRegistration.target` composed
with `Mpsc.attachOwner`/`tryOffer`/`awaitOwner`/`takeDataBatch`/`settleInFlight`/`ownerArmed`/
`ownerWakeRefusedCount`, plus `PinnedConn.route.run` inside the handler, `Mpsc.tryOffer` from the off-owner
caller thread, `Sched.Executor.ownerToken`/`stop`/`setCarrierWake`, and `WakeRegistration.close`.

**Given.** Both handlers hold their own `PinnedConn`. Handler A attaches on `e0` worker 0; handler B runs on `e1`
worker 0, a different executor token at the same worker index.

**When.**

1. Handler A attaches: it records `.attached`, `routeKind`, `ownerWorker?`, `isClosed`, matches against
   `(e0, 0)`, `(e0, 1)` and `(e1, 0)`, and a second attach while live.
2. Handler B calls `PinnedConn.attachWake` on handler A's connection; the same-run affirmative control is handler
   A's own successful attach.
3. Handler A closes the registration, records `isClosed`, pushes a counted `Task.Item.ofAction` through
   `target.ownerPush`, invokes `target.fallback` with a counted item, re-attaches, closes the stale first
   registration, and pushes through the fresh registration's target.
4. On a fresh queue attached to the second registration's target, the caller offers `101` before the owner
   awaits (`ownerArmed` false). Handler A runs a pinned body through `PinnedConn.route pcA`.run that awaits
   `Mpsc.awaitOwner`, records its owner and resumed thread ids, takes the batch, and settles it.
5. On a second attached queue, handler A awaits `Mpsc.awaitOwner` on an empty open queue; the caller waits until
   `Mpsc.ownerArmed` is true, then offers `201` and `202` from its off-owner thread, and handler A takes and
   settles the batch.
6. On a third attached queue, handler A awaits the owner; the caller waits for `ownerArmed`, reads the refusal
   count, closes the registration, offers `301`, and reads the refusal count again. The caller then calls
   `Sched.Executor.stop e0`; the handler's parked await settles `.closed` on the owner lane, and the handler calls
   `PinnedConn.attachWake` again. The caller pushes a counted item through the closed registration's target and
   measures the installed carrier-wake callback count around that refused push.

**Then.** `ownAttach=attached`, `wrongOwnerRefusal=wrongOwner`, `duplicateAttach=alreadyAttached`,
`routeKind=pinned`, `ownerWorker?=some 0`, `matchE0W0=true`, `matchE0W1=false`, `matchE1W0=false`,
`isClosedBefore=false`, `isClosedAfter=true`, `postClosePush=refused` with `postCloseItemDelta=0`, and
`fallbackItemDelta=0`. Re-attach is `attached` with `reattachRoute=pinned`, `reattachOwner=some 0` and
`reattachMatch=true`; the stale close leaves `staleAttach=alreadyAttached` and `reg2Push=accepted`.
Publish-before-arm gives `preArmedBefore=0`, `preAwait=work`, `drainedPre=101`, `preSettleCount=1`,
`preInFlightAfter=0`, `preDataAfter=0` and `preWakeRefused=0`. Arm-before-wait gives `armArmedObserved=1`,
`armAwait=work`, `armOffer1=accepted`, `armOffer2=accepted`, `drainedArm=201,202`, `armSettleCount=2`,
`armInFlightAfter=0`, `armWakeRefused=0` and `armArmedAfter=0`. Every owner and resumed thread id
(`preOwnerTid`, `preResumedTid`, `armPreTid`, `armPostTid`, `refPreTid`, `refPostTid`, `ownerTid`) is equal and
differs from `producerTid`. Refusal gives `refArmedObserved=1`, `refusedBeforeClose=0`, `refOffer=accepted`,
`refusedCount=1`, `refResumedBeforeStop=0`, `refAwait=closed`, `reg2ClosedAfterClose=true`,
`stopAttach=stopped`, `stopPush=refused`, `stopPushItemDelta=0` and `stopPushWakeDelta=0`. Both group routes
report `groupA=ok` and `groupB=ok`.

**Why.** A pinned connection's wake must target its owner lane only, keep one live registration with idempotent
close and stale-close isolation, never fall back to shared execution, and refuse wakes after close or executor
stop without losing an accepted delivery.

## LI2 — shared-executor fixed worker wake adapter (scheduler-parked and native-poll)

**Actor.** A downstream LeanIn caller running public carriers for a target executor `e` and a decoy executor
`eDecoy`; a real owner task staged on target worker 0 awaits `Mpsc.awaitOwner` through the shared wake adapter,
and the caller or a separate producer offers items. In the native-poll mode the target executor has one worker
and a staged signal task submits `Runtime.Leaf.awaitSignal` on worker 0's own loop before suspending.

**Boundary.** `SharedWake.new`/`attach`/`ownerWorker?`/`close`, `WakeRegistration` observations and target,
`Mpsc.new`/`attachOwner`/`tryOffer`/`awaitOwner`/`takeDataBatch`/`settleInFlight`/`ownerArmed`/
`ownerWakeRefusedCount`/`dataCount`/`inFlight`, `Sched.Executor.newMetered`/`ownerToken`/`workerCount`/`stop`/
`observe`/`carrierSnapshots`/`setCarrierWake`, `Runtime.startCarriers`/`Carriers.stop`/`Carriers.join`/
`Carriers.loopObservations`/`Carriers.carrierSnapshots`/`wakeOwnerLoops`, and in native-poll mode
`Runtime.Leaf.awaitSignal`.

**Given.** `SharedWake.new e 0` on a valid worker; `SharedWake.new e (workerCount e)` throws
`IO.Error.userError`. A counting carrier-wake callback installed through `Sched.Executor.setCarrierWake`
increments a test-owned counter and then calls `Runtime.wakeOwnerLoops`. The scheduler mode starts carriers on
two workers and waits for the target worker to park; the native-poll mode stages the signal watch task before
carriers start and waits until the target loop's `pollCount` advances twice after the watch submission while
`e.observe` reports `parked=0` and the target snapshot's `parkCount=0`.

**When.**

1. Attach and observe route/identity/match results; duplicate attach; close, re-attach, and stale close; verify
   the fresh registration remains live.
2. Offer `101` before the owner awaits on a queue attached to the registration's target; the owner task awaits,
   drains and settles.
3. On a second attached queue, the owner task awaits an empty open queue; wait for `Mpsc.ownerArmed`, the mode's
   observed idle boundary, then offer `201` and `202` from the distinct producer thread; the owner drains and
   settles. In scheduler-parked mode record the target snapshot's `parkCount`/`unparkCount` deltas and
   `wakeCalls`; in native-poll mode record the advancing `pollCount` alongside `parked=0`, `parkCount=0` and
   `wakeCalls`.
4. Close the live registration and verify a refused target push with zero item execution and zero wake-call
   delta; invoke the no-op fallback with a counted item. Re-attach a fresh registration, attach a queue to it,
   arm the owner, offer `501`, and wait for the owner to drain and settle it before stopping the executor. After
   `Sched.Executor.stop e`, call `SharedWake.attach` (refused `.stopped`) and push a counted item through the
   still-live registration's target (refused with zero item execution and zero wake-call delta).

**Then.** Both modes record `handleWorker=0`, `invalidWorkerError=userError`, `ownAttach=attached`,
`routeKind=shared`, `ownerWorker?=some 0`, `matchE0W0=true`, `matchE0W1=false`, `matchEDecoyW0=false`,
`duplicateAttach=alreadyAttached`, `reg1Closed=true`, `reg2Closed=false`, `staleAttach=alreadyAttached`,
`reattach=attached`, `reattachRoute=shared`, `reattachOwner=some 0`, `reattachMatch=true`,
`reattachStale=alreadyAttached`; the decoy task runs on the decoy carrier (`decoyTid = decoyTaskTid`) and differs
from `ownerTid` and the producer. Publish-before-arm records `preOffer=accepted`, `preArmedBefore=0`,
`preAwait=work`, `drainedPre=101`, `preSettleCount=1`, `preInFlightAfter=0`, `preDataAfter=0`,
`preWakeRefused=0`, with `prePreTid = prePostTid = ownerTid`. Arm-before-wait records `armArmedObserved=1`,
`armOffer1=accepted`, `armOffer2=accepted`, `armAwait=work`, `drainedArm=201,202`, `armSettleCount=2`,
`armInFlightAfter=0`, `armDataAfter=0`, `armWakeRefused=0`, `armArmedAfter=0`, with
`armPreTid = armPostTid = ownerTid`, and `wakeCallsAfter > wakeCallsBefore` with `wakeCallsDelta` equal to the
difference. In scheduler-parked mode `parkedBefore > 0`, `parkedAfter=2`, `parkDelta > 0`, `unparkDelta > 0`,
`parkCountAfter - parkCountBefore = parkDelta`, `unparkCountAfter - unparkCountBefore = unparkDelta`, and
`worker1Tid` is a distinct carrier thread; in native-poll mode `sigPollAfter >= sigPollBefore + 2`;
`sigParked=0`; `sigParkCount=0`; `sigReadyTid = ownerTid`; `parkedBefore=0`, `parkedAfter=0`,
`parkCountBefore=0`, `parkCountAfter=0`, `parkDelta=0`, `unparkDelta=0`; and `pollCountAfter > pollCountBefore`.
Both modes record `closePush=refused`, `closePushItemDelta=0`, `closePushWakeDelta=0`, `fallbackItemDelta=0`,
`drainOffer=accepted`, `drainAwait=work`, `drainDrained=501`, `drainInFlightAfter=0`,
`drainPostTid=ownerTid`, `stopAttach=stopped`, `stopPush=refused`, `stopPushItemDelta=0`,
`stopPushWakeDelta=0` and `stopPushRegClosed=false`.

**Why.** A fixed shared worker must be identified by executor token and normalized worker, must be woken across
both idle shapes the executor offers (scheduler park and native loop poll), must serve accepted work around stop,
and must refuse duplicate, closed and stopped attachments and prompts without shared fallback.

## LI3 — external OS-thread worker: MPSC owner wake, explicit SPSC pump, shutdown and refusal

**Actor.** A downstream LeanIn caller holding real `ExternalWorker` threads, a main caller thread, dedicated
producer threads, and a decoy executor used only for `matchesOwner` negative checks.

**Boundary.** `ExternalWorker.new`/`spawn`/`attachWake`/`shutdownAndWait`, `WakeRegistration` observations and
target, `Mpsc` owner-wake operations, `SpscRing`/`SpscProducer`/`SpscConsumer` operations including
`SpscConsumer.deliverWake`, `Task.Async.await`/`Task.Async.push`, `Task.Task.cancel`, and public task `Join`
cells.

**Given.** One external worker with an attached registration; `routeKind=external`, `ownerWorker?=none`, and
`matchesOwner` is false for the decoy token at workers 0 and 1. The probe and a second spawned task confirm one
dedicated thread id distinct from the main thread. A separate refusal/explicit-pump worker, a graceful-drain
worker and a cancellation worker are created as needed.

**When.**

1. Spawn two probe tasks and record their thread ids; attach, duplicate-attach, close, re-attach and stale-close
   the registration.
2. Offer `101` to `qPre` before an external owner task awaits it; the task awaits, records its thread ids, takes
   and settles the batch.
3. On `qArm`, an external owner task awaits an empty open queue. The main thread waits for `Mpsc.ownerArmed`,
   then a dedicated producer thread offers `201`, `202`, `203`, `204`; the owner takes and settles them.
4. Attach a real SPSC ring with producer owner 11 and consumer owner 22; arm the consumer; a dedicated producer
   thread offers `301`; the main thread calls `SpscConsumer.deliverWake` with a pump `Task.Item` that runs on the
   external thread, records its thread id, takes `301` and records the queued count. Close the registration and
   repeat the armed offer on a second ring with a counted pump item against the closed target.
5. On a queue attached to a live registration, arm an external owner task on an empty queue, close the
   registration, and offer `401`. Record the refusal count, whether the owner resumed, and whether its handle is
   still pending; call `shutdownAndWait` on that worker and then try `spawn` and `attachWake`.
6. On a graceful-drain worker with a live registration, observe the open-phase attach refusal, block the worker
   with a hold task, queue task A (awaiting a public `Task.Join` handle) and task B (obtaining `Task.Async.push`
   and resolving A's join) in FIFO order, start `shutdownAndWait`, observe the public closing-phase attach
   refusal, release the hold, and wait for shutdown. Then call `shutdownAndWait` again, try `spawn`/`attachWake`,
   push a counted item through the still-open target, and record its closed state.
7. On a cancellation worker, arm an external owner task on `qCancel`, spawn an observer task awaiting its handle,
   wait until the observer is registered, and cancel the owner task from another external task using that
   task's public `Task.Async.push`. Record the observer's resumed thread and value, the owner's armed state,
   a post-cancel offer, and the refused count.

**Then.** `extTid = probeTid = probe2Tid = extTid2`, distinct from `mainTid` and the producer thread ids.
Registration records `routeKind=external`, `ownerWorker?=none`, both `matchesOwner` checks false,
`duplicateAttach=alreadyAttached`, `reg1Closed=true`, `staleAttach=alreadyAttached`, `regMainClosed=false`, and
`fallbackItemDelta=0`. MPSC publish-before-arm gives `preOffer=accepted`, `preArmedBefore=0`,
`prePreTid = prePostTid = extTid`, `preAwait=work`, `drainedPre=101`, `preSettleCount=1`,
`preInFlightAfter=0`, `preDataAfter=0`, `preWakeRefused=0`. MPSC arm-before-wait gives `armArmedBefore=1`,
`armOffers=accepted,accepted,accepted,accepted`, `armProducerTid != extTid`, `armPreTid = armPostTid = extTid`,
`armAwait=work`, `drainedArm=201,202,203,204`, `armSettleCount=4`, `armInFlightAfter=0`, `armDataAfter=0`,
`armWakeRefused=0` and `armOwnerArmedAfter=0`. The SPSC pump gives `spscArm1=armed`, `spscOffer1=accepted`,
`spscDeliver1=ownerAccepted`, `spscProducerTid != extTid`, `spscPumpTid = extTid`,
`spscPumpTid != spscDelivererTid`, `spscDelivererTid = mainTid`, `spscPumpTaken=301`, `spscQueuedAfter=0` and
`regMainClosedAfter=true`. The second armed offer on the closed target gives `spscArm2=armed`,
`spscOffer2=accepted`, `spscDeliver2=ownerRefused` and `spscPump2ItemDelta=0`. The closed-registration refusal
gives `refArmedBefore=1`, `refWakeRefusedBefore=0`, `refOffer=accepted`, `refWakeRefusedCount=1`,
`refOwnerResumed=0`, `refOwnerPending=1`, `refPostStopSpawn=userError` and `refPostStopAttach=stopped`. The
graceful-drain worker records `drainPhaseOpen=alreadyAttached`, `drainPhaseClosing=stopped`,
`drainExtTid = drainAEntryTid = drainAResumeTid = drainBTid`, `drainADone=1`, `drainBDone=1`,
`drainPostStopSpawn=userError`, `drainPostStopAttach=stopped`, `drainStalePush=refused`,
`drainStalePushItemDelta=0` and `drainStaleRegClosed=false`. The cancellation case records
`cancelPreTid = cancelCancellerTid = cancelObserverPreTid = cancelObserverTid = cancelWorkerTid`,
`cancelValue=cancelled-on-ext`, `cancelOwnerResumed=0`, `cancelOffer=accepted`, `cancelArmedBefore=1`,
`cancelArmedAfter=0` and `cancelWakeRefused=0`.

**Why.** An external OS thread must run every resumed external task step on its own thread, deliver MPSC owner
wakes without lost wakeups, support SPSC only through the explicit `deliverWake` pump, drain internal closing
continuations before stopping, refuse work after shutdown, and let cancellation settle handles without a stale
owner wake.

## Base observation — `Reachability: new surface`

The nominated base revision is `aacef84ce29578fe7bccf4a8ce2aa40e96882f10`. The retained wake-adapter
registrations and setup handles (`WakeRouteKind`, `WakeRefusal`, `WakeAttachResult`, `WakeRegistration`,
`PinnedConn.attachWake`, `SharedWake`, `ExternalWorker`) are absent at that base under any name. The `base`
selector extracts the committed base tree into a fresh temporary directory outside the repository, copies the
contract files into it, builds the base library there, and runs the base observation, printing three separate
role records and exiting 3:

```text
li|role=absence-evidence|baseCommit=<sha>|compileRefused=1|absenceDiagnosticUnknown=1|wakeRouteKindMatches=0|wakeRefusalMatches=0|wakeAttachResultMatches=0|wakeRegistrationMatches=0|attachWakeMatches=0|sharedWakeMatches=0|externalWorkerMatches=0|baseNetPublicLaneHandoffImports=0|baseNetPublicBasicImport=0|baseNetAdapterDeclarations=0|baseNetOfConnPresent=1|baseNetAwaitLeafPresent=1|baseNetPinnedConnRoutePresent=1|baseNetPinnedConnRouteAccessorPresent=1|baseNetServeGroupCarriersPresent=1|done=1
li|role=detector-validity-control|baseCommit=<sha>|compileAccepted=1|corePresent=1|spscPresent=1|mpscPresent=1|wakeTargetMatches=<n>|pinnedConnRouteMatches=<n>|ownerWakeMatches=<n>|tryPushPinnedRawMatches=<n>|setCarrierWakeMatches=<n>|sharedPushMatches=<n>|blockingPoolMatches=<n>|deliverWakeMatches=<n>|newNameMatches=0|done=1
li|role=equivalent-exposure-check|baseCommit=<sha>|wakeTargetMatches=<n>|ownerWakeMatches=<n>|pinnedConnRouteMatches=<n>|tryPushPinnedRawMatches=<n>|setCarrierWakeMatches=<n>|sharedPushMatches=<n>|blockingPoolMatches=<n>|newNameMatches=0|done=1
```

**Role 1 — absence evidence.** The same compile detector (`lake env lean --stdin -c` on a temporary caller
importing `LeanIn.Runtime.Net` and naming the new types and operations) refuses the caller with an
unknown-identifier diagnostic rather than a missing-module error. The same grep detector over base `LeanIn/`
(never `tests/`) returns zero matches for each new name, and the file/import detector finds zero public
`LaneHandoff` imports, zero public `Runtime.Basic` imports and zero adapter declarations in base
`LeanIn/Runtime/Net.lean`, while confirming the existing base anchors `ofConn`, `awaitLeaf`, `PinnedConnRoute`,
`PinnedConn.route` and `serveGroupCarriers`.

**Role 2 — detector-validity control.** The same compile detector accepts a temporary caller importing
`LeanIn.Runtime.Net`, `LaneHandoff.Core`, `LaneHandoff.Spsc` and `LaneHandoff.Mpsc` and naming the existing base
surface (`PinnedConn.route`/`PinnedConnRoute`, `PinnedConn.awaitLeaf`, `serveGroupCarriers`, `WakeTarget`/
`WakeTarget.owner`/`deliver`, `Mpsc.attachOwner`/`awaitOwner`/`ownerArmed`/`ownerWakeRefusedCount`,
`SpscConsumer.arm`/`deliverWake`, `Sched.Executor.tryPushPinnedRaw`/`setCarrierWake`/`ownerToken`,
`Runtime.startCarriers`/`Carriers.loopObservations`, `Task.Ctx.ownerWake?`). The same grep detector finds
positive counts for those existing surfaces and zero new-name matches.

**Role 3 — equivalent exposure under another name.** Positive grep counts confirm the existing base surfaces
`WakeTarget`, `Ctx.ownerWake?`, `PinnedConnRoute`, `Sched.Executor.tryPushPinnedRaw`/`setCarrierWake`,
`Runtime.sharedPush` and `BlockingPool` are present in base `LeanIn/`, while the new-name total stays zero:
none of those existing surfaces is a retained wake adapter with route kind, owner identity, one-live
registration, typed refusal and close/reattach semantics.

## LI4 — SPSC public controls and explicit `deliverWake` pump to an external worker

**Actor.** A compiled downstream consumer invoking `nix develop -c lake exe controls` and parsing stdout, stderr
and exit status for the four SPSC cases, the `adapter-external` SPSC pump relations, the listing and unknown-case
controls and the existing `--parked-lane PK1` preservation control.

**Boundary.** The public `controls` CLI only: `--lane-handoff` mode, the case list, `spsc-ownership`,
`spsc-fifo-backpressure`, `spsc-arm-wake`, `spsc-close-cancel`, the SPSC portion of `adapter-external`,
`--parked-lane PK1`, the baseline header, stage markers and `record:lanehandoff|...` lines, and exit statuses.

**Given.** The built `controls` executable in a fresh temporary workspace, one fresh process per invocation, and
no state carried between cases. A bounded watchdog guards a hang; elapsed time is never an ordering premise.

**When.**

1. Invoke `controls --lane-handoff`, `controls --lane-handoff list`, `controls --lane-handoff not-a-case`, and
   `controls --parked-lane PK1`, parsing the baseline header, stdout list or record, stderr diagnostic and exit
   status.
2. Invoke `controls --lane-handoff spsc-ownership`, `--lane-handoff spsc-fifo-backpressure`,
   `--lane-handoff spsc-arm-wake`, `--lane-handoff spsc-close-cancel` and `--lane-handoff adapter-external`, one
   fresh process each, and parse each case's record by named key in its declared field order.

**Then.** Every `--lane-handoff` invocation prints the baseline header first, one or more
`lanehandoff|case=<case>|stage=<name>` markers and exactly one final
`record:lanehandoff|case=<case>|...|done=1` line. Missing, extra, duplicated, empty, reordered or malformed
fields or value syntax, an absent or multiple record line, or the wrong record shape/order are setup failures
(exit 2); a parsed field-value relation mismatch, a missing expected stage marker with a record present, a
listing mismatch, an unknown-case behavior failure (does not exit 2 or emits a record), or the subject controls'
own exit 1/`assertionFailed` is this scenario's own assertion failure (exit 1).

`controls --lane-handoff` and `--lane-handoff list` exit 0 and print a comma-separated ordered case list equal to
`spsc-ownership,spsc-fifo-backpressure,spsc-arm-wake,spsc-close-cancel,mpsc-attach-owner,mpsc-fifo-backpressure,mpsc-producer-park-cancel,mpsc-control-priority,mpsc-seal-finish-drain,adapter-pinned,adapter-external,adapter-shared-scheduler,adapter-shared-native-poll`.
An unknown case such as `not-a-case` exits 2, emits no `record:lanehandoff|` or `lanehandoff|case=` line, and names
the unknown case and the same ordered 13-case list on stderr. `--parked-lane PK1` exits 0, prints no
`record:lanehandoff|` line, and prints the existing `record:parkedlane|case=PK1|capacity=2|cycles=4|...` record whose
existing `yes`/`no` boolean fields parse to the true relations `zeroCapacityRefused`, `zeroCapacityNamesCapacity`,
`doubleAttachRefused`, `doubleAttachNamesAttach`, `allStepTidsOwner`, `offerOffLane`,
`parkedOfferResumedAfterRoom`, `ticketsMatch`, `ticketRepeatSame` and `exitSame`, with `maxConcurrentSteps=1`.

- `spsc-ownership`: `zeroCapacityError=userError`, `nonPow2CapacityError=userError`, `ownAttach=attached`,
  `duplicateProducer=alreadyAttached`, `consumerAttach=attached`, `duplicateConsumer=alreadyAttached`,
  `wrongOffer=wrongOwner`, `queuedAfterWrongOffer=0`, `goodOffer=accepted`, `wrongClose=wrongOwner`,
  `phaseAfterWrongClose=open`, `wrongCancel=wrongOwner`, `cancelledAfterWrongCancel=false`, `wrongTake=wrongOwner`,
  `goodTake=item:1`, `queuedAfterGoodTake=0`, `wrongArm=wrongOwner`, `wrongDrainWake=wrongOwner`,
  `wrongDeliver=wrongOwner`, `wrongDrain=wrongOwner`, `wakeFailedRing=false`, `closedRingClose=cut`,
  `closedAttach=closed`, `wakeFailedClosedRing=false`.
- `spsc-fifo-backpressure`: `offers=accepted,accepted,accepted,accepted`, `fullOffer=full`, `queuedFull=4`,
  `take1=item:1`, `offerAfterTake=accepted`, `takeRest=item:2,item:3,item:4,item:5`, `takeEmpty=empty`,
  `queuedAfter=0`, `cap1FullOffer=full`, `cap1Take1=item:10`, `cap1OfferAfterTake=accepted`,
  `cap1Take2=item:11`, `cap1TakeEmpty=empty`, `drainOpen=drained:7,8,9`, `drainOpenSecond=drained:none`,
  `drainPhase=open`.
- `spsc-arm-wake`: `armEmpty1=armed`, `armEmpty2=armed`, `drainEmpty=noWake`, `offerArm=accepted`,
  `armWithWork=drain`, `disp1=ownerAccepted`, `disp1OwnerCount=1`, `disp1FallbackCount=0`, `disp1Fired=101`,
  `drainAfter1=noWake`, `take1=item:31`, `arm2=armed`, `offer2=accepted`, `drain2=woke`, `drain2again=noWake`,
  `take2=item:32`, `arm3=armed`, `offer3=accepted`, `dispRefused=ownerRefused`, `refusedOwnerCount=1`,
  `refusedFallbackCount=0`, `take3=item:33`, `arm4=armed`, `offer4=accepted`, `dispNoOwner=noOwnerRoute`,
  `noOwnerOwnerCount=0`, `noOwnerFallbackCount=0`, `take4=item:34`, `arm5=armed`, `offer5=accepted`,
  `dispWrongOwner=wrongOwner`, `dispRightAfterWrong=ownerAccepted`, `wrongOwnerCount=1`,
  `wrongFallbackCount=0`, `wrongFired=502`, `take5=item:35`, `offer6=accepted`, `armVisible=drain`,
  `take6=item:36`, `queuedAfter=0`, `wakeFailed=false`.
- `spsc-close-cancel`: `wrongClose=wrongOwner`, `close1=cut`, `close2=alreadyCut`, `phaseClosing=closing`,
  `offerClosed=closed`, `queuedBeforeDrain=2`, `drainClosed=drained:1,2`, `phaseAfterDrain=closed`,
  `takeAfterDrain=closed`, `armAfterDrain=closed`, `wakeFailedClose=false`, `wrongCancel=wrongOwner`,
  `cancel1=cut`, `cancelledFlag=true`, `cancel2=alreadyCut`, `offerAfterCancel=closed`,
  `phaseCancelClosing=closing`, `drainCancelled=drained:10,20`, `phaseCancelAfterDrain=closed`,
  `takeAfterCancel=closed`, `cancelledAfter=true`, `wakeFailedCancel=false`, `closedAttach=closed`, `arm4=armed`,
  `closeArmed=cut`, `wakeAfterArmedClose=woke`, `armAfterArmedClose=closed`, `takeAfterArmedClose=closed`,
  `wakeFailedArmed=false`.
- `adapter-external` SPSC/crossing relations: `spscArm1=armed`, `spscOffer1=accepted`,
  `spscDeliver1=ownerAccepted`, `spscPumpRan=true`, `spscPumpTaken=some 301`, `spscQueuedAfter=0`,
  `spscArm2=armed`, `spscOffer2=accepted`, `spscDeliver2=ownerRefused`, `spscPump2ItemDelta=0`,
  `regMainClosedAfter=true`, `extThreadDistinct=true`, `probeSameThread=true`, `extTid=extTid2`,
  `spscPumpTid=extTid`, `spscDelivererTid=mainTid`, `spscPumpTid != spscDelivererTid` and `mainTid != extTid`.

**Why.** The SPSC producer/consumer contract, ownership refusal, capacity/FIFO/backpressure, durable arm and
doorbell, close/cancel drain and closed attach must hold at the public CLI boundary, and the only supported SPSC
external crossing is an explicit `deliverWake` pump onto the external worker thread with strict refusal on a closed
registration target.

## LI5 — MPSC, MpscControl and adapter public controls

**Actor.** A compiled downstream consumer invoking `nix develop -c lake exe controls` and parsing stdout, stderr
and exit status for the five MPSC/MpscControl cases, the adapter cases (`adapter-pinned`, `adapter-shared-scheduler`,
`adapter-shared-native-poll`, and the MPSC/refusal/shutdown portion of `adapter-external`), the listing and
unknown-case controls and the existing `--parked-lane PK1` preservation control.

**Boundary.** The public `controls` CLI only: `--lane-handoff` mode, the case list, `mpsc-attach-owner`,
`mpsc-fifo-backpressure`, `mpsc-producer-park-cancel`, `mpsc-control-priority`, `mpsc-seal-finish-drain`,
`adapter-pinned`, `adapter-shared-scheduler`, `adapter-shared-native-poll`, the MPSC/refusal/shutdown portion of
`adapter-external`, `--parked-lane PK1`, the baseline header, stage markers and `record:lanehandoff|...` lines,
and exit statuses.

**Given.** The built `controls` executable, one fresh process per invocation, and no state carried between cases;
a bounded hang watchdog only.

**When.**

1. Invoke the listing, unknown-case and `--parked-lane PK1` controls exactly as in LI4.
2. Invoke `mpsc-attach-owner`, `mpsc-fifo-backpressure`, `mpsc-producer-park-cancel`, `mpsc-control-priority` and
   `mpsc-seal-finish-drain`, parsing each record by named key in its declared field order.
3. Invoke `adapter-pinned`, `adapter-shared-scheduler`, `adapter-shared-native-poll` and `adapter-external`, and
   assert the adapter relations below. For `adapter-shared-*`, parse `worker1Tid` as `some <nat>` or `none` and
   compare the parsed numeric worker id against the numeric owner and decoy thread ids.

**Then.** Every record has its full declared field set and order and `done=1`; the shared CLI, record, listing,
unknown-case and PK1 relations of LI4 hold in this scenario too.

- `mpsc-attach-owner`: `invalidDataCapacity=userError`, `invalidControlCapacity=userError`,
  `invalidHugeCapacity=userError`, `sharedTargetAttach=userError`, `sharedNamesOwnerRoute=true`,
  `sharedNamesNoFallback=true`, `validAttach=ok`, `duplicateAttach=userError`, `duplicateNamesDuplicate=true`,
  `duplicateNamesAlreadyAttached=true`, `offerAfterAttach=accepted`, `dataCountAfterOffer=1`, `ownerArmed=false`,
  `ownerWakeRefused=0`.
- `mpsc-fifo-backpressure`: `dataOffers=accepted,accepted,full`, `controlOffers=accepted,accepted,full`,
  `dataCountFull=2`, `controlCountFull=2`, `firstBatch=batch:10`, `inFlightAfterTake=1`, `settleAfterTake=0`,
  `offerAfterTake=accepted`, `restBatch=batch:11,12`, `emptyBatch=empty`, `zeroBatch=empty`, `zeroDataCount=1`,
  `zeroThenBatch=batch:77`, `zeroInFlightAfter=0`, `controlTake1=item:100`, `controlTake2=item:101`,
  `controlTake3=empty`, `dataCountAfter=0`, `controlCountAfter=0`, `inFlightAfter=0`, `dataWaiters=0`,
  `controlWaiters=0`, `multiProducerOffersA=accepted,accepted,accepted`,
  `multiProducerOffersB=accepted,accepted,accepted`, `multiProducerA=101,102,103`,
  `multiProducerB=201,202,203`, `multiProducerCount=6`.
- `mpsc-producer-park-cancel`: `cancelParked > 0`, `wakeParked > 0`, `controlCancelParked > 0`,
  `controlWakeParked > 0`, `destroyParked > 0`; `cancelOutcome=cancelled`, `cancelWaitersAfter=0`,
  `cancelDataCount=2`, `cancelDrained=10,20`, `cancelInFlightAfter=0`, `wakeFirstBatch=batch:40`,
  `wakeOutcome=accepted`, `wakeWaitersAfter=0`, `wakeDrained=50,60`, `wakeInFlightAfter=0`,
  `controlCancelOutcome=cancelled`, `controlCancelWaitersAfter=0`, `controlCancelTake1=item:100`,
  `controlCancelTake2=empty`, `controlCancelDataAccepted=accepted`, `controlCancelDataFull=full`,
  `controlCancelDataDrained=batch:10`, `controlWakeTake1=item:300`, `controlWakeOutcome=accepted`,
  `controlWakeWaitersAfter=0`, `controlWakeTake2=item:400`, `destroyOutcome=closed`, `destroyWaitersAfter=0`,
  `destroyLateOffer=closed`, `destroyDataCount=0`, `destroyInFlight=0`, `destroySecondDataCount=0`,
  `destroySecondInFlight=0`, `destroyBatch=closed`.
- `mpsc-control-priority`: `dueEqual=true`, `dueBefore=false`, `capDataFull=full`, `capControlAccept1=accepted`,
  `capControlAccept2=accepted`, `capControlFull=full`, `capDataCount=2`, `capControlCount=2`,
  `turn1Control=100,101`, `turn1Data=10,11`, `turn1Keepalive=true`, `turn1Phase=open`,
  `turn1RemainingControl=2`, `turn1RemainingData=2`, `turn2Control=102,103`, `turn2Data=12,13`,
  `turn2Keepalive=false`, `turn2RemainingControl=0`, `turn2RemainingData=0`, `flood1Control=201,202`,
  `flood1Data=21,22`, `flood1RemainingControl=2`, `flood1RemainingData=2`, `flood2Control=203,204`,
  `flood2Data=23,24`, `flood2RemainingControl=0`, `flood2RemainingData=0`, `keepaliveFullKeepalive=true`,
  `keepaliveFullControl=none`, `keepaliveFullData=none`, `keepaliveFullCountAfter=2`, `keepaliveFullOffer=full`,
  `keepaliveDrainControl=301,302`, `keepaliveDrainKeepalive=false`, `inFlightFinal=0`.
- `mpsc-seal-finish-drain`: `phase0=open`, `settled0=false`, `finish0=notSealed`, `dataOffer1=accepted`,
  `controlOffer1=accepted`, `dataOfferSealed=closed`, `controlOfferOpen=accepted`, `phaseAfterSealData=closing`,
  `finishBeforeControlSeal=notSealed`, `settledBeforeControlSeal=false`, `dataBatch=batch:10`, `inflightData=1`,
  `settledAfterData=false`, `controlOfferSealed=closed`, `phaseAfterSealControl=closing`,
  `controlCountBeforeDrain=2`, `settledBeforeDrain=false`, `finishBlocked=blocked`, `controlTake1=item:100`,
  `inflightControl1=1`, `controlTake2=item:101`, `inflightControl2=1`, `settledFinal=true`,
  `finishFinal=settled`, `phaseFinal=closed`, `finishAgain=settled`, `takeDataClosed=closed`,
  `takeControlClosed=closed`, `dataCountFinal=0`, `controlCountFinal=0`, `inflightFinal=0`,
  `destroyPhase=closed`, `destroyDataCount=0`, `destroyControlCount=0`, `destroyDataOffer=closed`,
  `destroyControlOffer=closed`, `destroyTakeData=closed`, `destroyTakeControl=closed`,
  `destroySecondDataCount=0`, `destroySecondControlCount=0`.
- `adapter-pinned`: `ownAttach=attached`, `wrongOwnerRefusal=refused:wrongOwner`,
  `duplicateAttach=refused:alreadyAttached`, `routeKind=pinned`, `ownerWorker?=some 0`, `matchOwn=true`,
  `matchOtherWorker=false`, `matchOtherExecutor=false`, `isClosedBefore=false`, `isClosedAfter=true`,
  `postClosePush=refused`, `postCloseItemDelta=0`, `fallbackItemDelta=0`, `reattach=attached`,
  `reattachRoute=pinned`, `reattachOwner=some 0`, `reattachMatch=true`, `reg2ClosedBefore=false`,
  `staleAttach=refused:alreadyAttached`, `reg2Push=accepted`, `reg2PushItemDelta=0` (the synchronous
  item-count delta read on the owner lane before the queued item runs), `preOffer=accepted`,
  `preArmedBefore=false`, `preAwait=work`, `drainedPre=101`, `preSettleCount=1`, `preInFlightAfter=0`,
  `preDataAfter=0`, `preWakeRefused=0`, `preRun=ok`; `prePreTid=prePostTid`; first armed crossing
  `armArmedObserved=true`, `armOffer1=accepted`, `armPreTid=armPostTid=prePreTid`, `armAwait=work`,
  `drainedArm=201`, `armSettleCount=1`, `armInFlightAfter=0`, `armDataAfter=0`, `armWakeRefused=0`,
  `armArmedAfter=false`; second armed crossing `armArmedObserved2=true`, `armOffer2=accepted`,
  `arm2PreTid=arm2PostTid=prePreTid`, `arm2Await=work`, `drainedArm2=202`, `arm2SettleCount=1`,
  `arm2InFlightAfter=0`, `arm2DataAfter=0`, `arm2WakeRefused=0`, `arm2ArmedAfter=false`; `armRun=ok`;
  `producerTid != prePreTid`; `refArmedObserved=true`, `refPreTid=refPostTid=prePreTid`, `refOffer=accepted`,
  `refusedBefore=0`, `refusedCount=1`, `refAwait=closed`; `stopAttach=refused:stopped`, `stopPush=refused`,
  `stopPushItemDelta=0`, `reg2ClosedAfterClose=true`; `routeA=ok`, `routeB=ok`, `reg2PushSeen=true`,
  `reg2PushItemFinal=1` (eventual delivery), `postCloseItemFinal=0`, `fallbackItemFinal=0`,
  `stopPushItemFinal=0`.
- `adapter-shared-scheduler` (mode `scheduler`) and `adapter-shared-native-poll` (mode `native`): common relations
  `handleWorker=0`, `invalidWorkerError=userError`, `ownAttach=attached`, `routeKind=shared`, `ownerWorker?=some 0`,
  `matchOwn=true`, `matchOtherWorker=false`, `matchDecoy=false`, `duplicateAttach=refused:alreadyAttached`,
  `reg1Closed=true`, `reattach=attached`, `reg2ClosedBefore=false`, `staleAttach=refused:alreadyAttached`,
  `preOffer=accepted`, `preArmedBefore=false`, `preAwait=work`, `drainedPre=101`, `preSettleCount=1`,
  `preInFlightAfter=0`, `preDataAfter=0`, `preWakeRefused=0`, `prePreTid=prePostTid=ownerTid`; first armed
  crossing `armArmedObserved=true`, `armOffer1=accepted`, `armPreTid=armPostTid=ownerTid`, `armAwait=work`,
  `drainedArm=201`, `armSettleCount=1`, `armInFlightAfter=0`, `armDataAfter=0`, `armWakeRefused=0`,
  `armArmedAfter=false`; second armed crossing `armArmedObserved2=true`, `armOffer2=accepted`,
  `arm2PreTid=arm2PostTid=ownerTid`, `arm2Await=work`, `drainedArm2=202`, `arm2SettleCount=1`,
  `arm2InFlightAfter=0`, `arm2DataAfter=0`, `arm2WakeRefused=0`, `arm2ArmedAfter=false`;
  `producerTid != ownerTid`, `closePush=refused`, `closePushItemDelta=0`, `closePushWakeDelta=0`,
  `fallbackItemDelta=0`, `reattachRoute=shared`, `reattachOwner=some 0`, `reattachMatch=true`,
  `reattachStale=refused:alreadyAttached`, `drainOffer=accepted`, `drainAwait=work`, `drainDrained=501`,
  `drainInFlightAfter=0`, `drainPostTid=ownerTid`, `stopAttach=refused:stopped`, `stopPush=refused`,
  `stopPushItemDelta=0`, `stopPushWakeDelta=0`, `stopRegClosed=false`,
  `wakeCallsDelta = wakeCallsAfter - wakeCallsBefore > 0`. In scheduler mode `worker1Tid` parses as `some <w>`
  with `w != ownerTid` and `w != decoyTid`, `ownerTid != decoyTid`, `parkedBefore > 0`, `parkedAfter >= 1`,
  `parkDelta > 0`, `unparkDelta > 0`, `parkDelta = parkCountAfter - parkCountBefore`,
  `unparkDelta = unparkCountAfter - unparkCountBefore`, `pollDelta = pollCountAfter - pollCountBefore` and
  `pollDelta=0`. In native mode `worker1Tid=none`, `sigParked=0`, `sigParkCount=0`, `sigReadyTid=ownerTid`,
  `sigPollAfter - sigPollBefore >= 2`, `parkedBefore=0`, `parkedAfter=0`, `parkDelta=0`, `unparkDelta=0`, the same
  park/unpark difference relations, `pollCountAfter > pollCountBefore` and
  `pollDelta = pollCountAfter - pollCountBefore > 0`.
- `adapter-external` MPSC/refusal/shutdown relations: `routeKind=external`, `ownerWorker?=none`,
  `matchDecoy0=false`, `matchDecoy1=false`, `attach1=attached`, `duplicateAttach=refused:alreadyAttached`,
  `reg1Closed=true`, `staleAttach=refused:alreadyAttached`, `regMainClosedBefore=false`,
  `extThreadDistinct=true`, `probeSameThread=true`, `extTid=extTid2`, `mainTid != extTid`, `preOffer=accepted`,
  `preArmedBefore=false`, `preAwait=work`, `drainedPre=101`, `preSettleCount=1`, `preInFlightAfter=0`,
  `preDataAfter=0`, `preWakeRefused=0`, `prePreTid=extTid`, `prePostTid=extTid`; first armed crossing
  `armArmedBefore=true`, `armOffer1=accepted`, `armAwait=work`, `drainedArm=201`, `armSettleCount=1`,
  `armInFlightAfter=0`, `armDataAfter=0`, `armWakeRefused=0`, `armOwnerArmedAfter=false`,
  `armPreTid=armPostTid=extTid`; second armed crossing `armArmedBefore2=true`, `armOffer2=accepted`,
  `arm2Await=work`, `drainedArm2=202`, `arm2SettleCount=1`, `arm2InFlightAfter=0`, `arm2DataAfter=0`,
  `arm2WakeRefused=0`, `arm2ArmedAfter=false`, `arm2PreTid=arm2PostTid=extTid`; `producerTid != extTid`,
  `refOffer=accepted`, `refWakeRefusedBefore=0`, `refWakeRefusedCount=1`, `refOwnerResumed=0`,
  `refOwnerPending=1`, `postStopSpawn=userError`, `postStopAttach=refused:stopped`, `stopPush=refused`,
  `stopPushItemDelta=0`, `stopRegClosed=false`.

**Why.** MPSC owner attachment, bounded FIFO and backpressure, producer park/cancel/wake, control priority,
sealing/finish/drain, and the pinned, shared-executor (scheduler-parked and native-poll) and external-worker owner
wake adapters must hold at the public CLI boundary, with strict refusal, close/reattach and shutdown semantics.

## Base observation for the lane-handoff controls — `Reachability: new surface`

At the nominated base revision `aacef84ce29578fe7bccf4a8ce2aa40e96882f10`, the `controls --lane-handoff` mode, its
13 case names, its stage marker and its `record:lanehandoff|...` grammar are absent under any name. The handoff
modules and the existing controls mode are present at base, so their behavior is affirmative evidence inside the new
surface rather than a pre-fix assertion red; no staged cut or reconstructed snapshot is used. The `base` selector
extracts the committed base tree into a fresh temporary directory outside the repository, copies the contract files
into it, builds base `controls` there, runs the detectors and prints three separate `surface=lane-handoff` role
records before exiting 3:

- **Role 1 — absence evidence.** The grep/file detector scoped to the controls surface (base
  `LeanIn/Test/Control.lean` and `LeanIn/Exe/Controls.lean`) finds zero matches for `record:lanehandoff`,
  `lanehandoff|case=`, `--lane-handoff`, `laneHandoffMode`, `lhWithCase`, `LaneHandoffControls`,
  `laneHandoffSpscOwnership` and each of the 13 case names. The literal `lane-handoff` has zero matches in those
  controls sources. The pre-existing prose literal in base `LeanIn/Runtime/LaneHandoff/Core.lean` is recorded as
  positive context (`laneHandoffLiteralLeanInMatches=1`), not an absence failure; it is documentation prose in an
  existing handoff module rather than a controls CLI mode, case or record marker. Base `Control.lean` has the
  `--parked-lane` anchor and
  no `--lane-handoff` branch; base `Exe/Controls.lean` has no `lane-handoff` literal and ends its match at
  `_ => LeanIn.Test.main args`. Base `LeanIn/Runtime/LaneHandoff/` contains only `Core.lean`, `Mpsc.lean`,
  `MpscControl.lean` and `Spsc.lean`. On the base-built `controls`, `--lane-handoff list`,
  `--lane-handoff spsc-ownership` and `--lane-handoff adapter-external` fall through to the default bridge-axiom
  controls: the detector records their observed exit codes, header and stdout line counts, and confirms no
  `lane-handoff cases:` line, no `lanehandoff|case=...|stage=` line and no `record:lanehandoff|` line.
- **Role 2 — detector-validity control.** The same CLI detector on base-built `controls --parked-lane PK1` takes
  exit 0, the baseline header and the existing `record:parkedlane|case=PK1|...` record whose preservation relations
  hold. The same grep/file detector finds positive counts for `--parked-lane`, `parkedLanePK1` and
  `record:parkedlane` in base `LeanIn/Test/Control.lean` while the new-name counts are zero. The same compile
  detector accepts a caller importing `LeanIn.Runtime.LaneHandoff.Spsc`, `Mpsc` and `MpscControl` and naming the
  38 existing public operations (`SpscRing` namespace operations, `SpscProducer` offer/close/cancel,
  `SpscConsumer` take/arm/tryDrainWake/drain/deliverWake, all `Mpsc` public operations, and
  `MpscControl.keepaliveDue`/`turn`).
- **Role 3 — equivalent exposure under another name.** The existing tracked contract scripts
  `tests/spsc-handoff-contract.{sh,md}`, `tests/mpsc-handoff-contract.{sh,md}`,
  `tests/mpsc-control-contract.{sh,md}` and `tests/parked-lane-contract.{sh,md}` are present and nonempty, with
  positive references to the handoff modules and `--parked-lane`, while the tracked base tree has zero matches for
  the new controls names, the 13 case names or the `record:lanehandoff|...` grammar. None of those existing
  surfaces is a `controls --lane-handoff` mode; no equivalent public CLI control exposure exists under another name.
