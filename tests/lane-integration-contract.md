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
a fixed order parsed by named key. A missing, duplicated, empty or malformed field, a failed build, compile,
link, run or watchdog, or a failed staged premise is exit 2. Exit 1 is only the selected scenario's own `Then`
relation failing. Exit 0 is every relation holding. Exit 3 is the base absence observation.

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
