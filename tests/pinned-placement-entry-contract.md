# The public pinned-lane placement entry contract

An unpinned `Task.EAsync` or `Shared` step on a worker starts a supplied `Runtime.Pinned` computation on its
current worker's pinned lane, or on an explicitly named worker's pinned lane of a supplied executor, and receives
an opaque `Runtime.PinnedEntry` handle it can await and cancel from the unpinned side without moving the pinned
body off its owner lane. This page pins that entry at the public boundary: the current-lane and explicit-worker
start forms, the four typed start refusals (`PinnedEntryRefusal.noIdentity`, `.wrongExecutor`,
`.unregisteredThread`, `.stoppedLane`) with accepted-start and body-unrun controls, the real `Shared` wrappers
(`Pinned.startShared`, `Pinned.startOnShared`, `PinnedEntry.awaitShared`, `PinnedEntry.cancelShared`) with the
typed refusal retained as the returned `Except` value, the owner-lane body invariants and normal `Pinned`
operations inside the body, the one-shot settlement arms (`PinnedEntrySettlement.completed`, `.failed`,
`.cancelled`, `.laneStopped`) and cancellation answers (`PinnedEntryCancel.requested`, `.alreadyDone`,
`.stopped`), caller await-cancel and handle-drop neutrality, and the absence of any connection or dial on the
entry path.

The actor in every scenario is an unpinned runtime caller — a `Task.EAsync`/`Task.Async` root submitted to a
worker of a metered executor, a real `Shared` handler served by the public shared route, or a synthetic
public `Task.Ctx` step — plus fixture-owned off-lane triggers where stated. The boundary is the public
`Runtime.Pinned.start`, `Runtime.Pinned.startOn`, `Runtime.Pinned.startShared`,
`Runtime.Pinned.startOnShared`, `Runtime.PinnedEntry.await`, `Runtime.PinnedEntry.awaitShared`,
`Runtime.PinnedEntry.cancel` and `Runtime.PinnedEntry.cancelShared` declarations with their public inductive
vocabularies and opaque `Runtime.PinnedEntry` handle. The scenarios use only public operations: no private
queue, route-table, waiter or handle field is read; the body's own IO observations cross through public
`Pinned.awaitShared` over `Shared.ofEAsync`; synthetic contexts come from public `Task.Ctx.unbound` and
`Task.Ctx.at`; fake time comes from public `Runtime.HarnessClock`; and only PE3 uses one same-host raw loopback
peer on the public `Runtime.serveGroupCarriersShared` route, while PE13 uses no listener, peer or socket.

## The fixture

`tests/pinned-placement-entry-contract.sh` compiles one temporary Lean caller against the tree under test. It
builds the `controls` executable once, copies its link response file after removing the executable's own root
object, appends the runtime, task and executor objects a caller may need, compiles the caller with
`lake env lean --load-dynlib=<loader> --stdin -c` (the loader supplies the built `AtomicUInt64` interpreter
object and socket shim the interpreter needs while elaborating imported initializers), and links it with
`lake env leanc` and the response file, which carries the socket shim. The caller creates fresh
`Sched.Executor.newMetered LeanIn.Task.Item 256 2` executors, starts only the carriers each scenario names
through public `Runtime.startCarriers`/`Runtime.startCarriersFrom`, submits roots through public
`Runtime.Spawn.spawn` or `Runtime.runFresh`, and records every observation into one `|`-separated row.

Synchronization is caller-owned one-shot `Std.Mutex`/`Std.Condvar` events and public `Task.Join` cells, never
elapsed time. Fake time is one fresh public `Runtime.HarnessClock` per scenario that uses `Pinned.sleep`; no
scenario reads a live clock. Carrier thread ids come from the started carriers' public `Runtime.Carriers.tids`
in launch order after the carriers have joined (so every launched carrier has recorded its thread id); a thread
id is never treated as a worker index. The emitting caller records sentinel fields (`none` or `0`) for steps
that did not run, so a wrong-thread or wrong-arm outcome fails at the scenario's own assertion rather than
aborting the process as a setup error.

## Records

Every scenario prints one `pe<n>|...` record with the named fields below, in the listed order. Numeric fields are
decimal, text fields never contain `|`, and error message fields are diagnostics recorded for readability and
asserted only where the scenario names the exact body-supplied payload or cancel reason.

```
pe|ready=127.0.0.1:<port>                       (PE3 only)
pe1|callerTid=<tid>|bodyTid=<tid>|worker0Tid=<tid>|bodyRuns=<n>|bodyValue=<text>|value=<text>|settlement=<tag>|error=<none|text>
pe2|callerTid=<tid>|worker1Tid=<tid>|bodyTid=<tid>|bodyRuns=<n>|bodyValue=<text>|value=<text>|settlement=<tag>|error=<none|text>
pe3|handlerTid=<tid>|worker1Tid=<tid>|bodyTid=<tid>|explicitBodyTid=<tid>|bodyValue=<text>|value=<text>|explicitValue=<text>|explicitValueObserved=<text>|cancelResult=<answer>|cancelSettlement=<tag>|cancelReasonText=<text>|cancelFinalizerCount=<n>|refusal=<refusal|none|accepted>|refusedBodyRuns=<n>|acceptedBodyRuns=<n>|error=<none|text>
pe4|refusal=<refusal>|refusedBodyRuns=<n>|controlSettlement=<tag>|controlBodyRuns=<n>|controlBodyTid=<tid>|controlValue=<text>|controlBodyValue=<text>|worker0Tid=<tid>|error=<none|text>
pe5|refusal=<refusal>|refusedBodyRuns=<n>|controlSettlement=<tag>|controlBodyRuns=<n>|controlBodyTid=<tid>|controlValue=<text>|controlBodyValue=<text>|worker0Tid=<tid>|error=<none|text>
pe6|refusal=<refusal>|refusedBodyRuns=<n>|controlSettlement=<tag>|controlBodyRuns=<n>|controlBodyTid=<tid>|controlValue=<text>|controlBodyValue=<text>|worker0Tid=<tid>|error=<none|text>
pe7|callerTid=<tid>|worker0Tid=<tid>|preStopSettlement=<tag>|preStopBodyRuns=<n>|preStopBodyTid=<tid>|refusal=<refusal>|refusedBodyRuns=<n>|handleReturned=<yes|no>|postRefusalTid=<tid>|error=<none|text>
pe8|callerTid=<tid>|ownerTid=<tid>|ownerWorker=<n>|worker0Tid=<tid>|worker1Tid=<tid>|bodyFirstTid=<tid>|childTid=<tid>|postAwaitTid=<tid>|placeOnBodyTid=<tid>|placeOnResumeTid=<tid>|sleepResumeTid=<tid>|finallyTid=<tid>|finallyCount=<n>|awaitSharedActionTid=<tid>|awaitSharedResumeTid=<tid>|customRouteCalls=<n>|settlement=<tag>|bodyValue=<text>|value=<text>|error=<none|text>
pe9|controlSettlement=<tag>|controlBodyRuns=<n>|controlBodyTid=<tid>|controlValue=<text>|controlBodyValue=<text>|errorSettlement=<tag>|errorKind=<kind>|errorText=<text>|errorBodyRuns=<n>|errorBodyTid=<tid>|rawSettlement=<tag>|rawKind=<kind>|rawText=<text>|rawBodyRuns=<n>|rawBodyTid=<tid>|worker0Tid=<tid>|error=<none|text>
pe10|cancelResult=<answer>|settlement=<tag>|cancelReasonText=<text>|finalizerCount=<n>|finalizerTid=<tid>|stageSeenAtAwait=<stage>|postCancelStepRuns=<n>|secondCancel=<answer>|losingBodySettlement=<tag>|losingCancel=<answer>|losingBodyRuns=<n>|worker0Tid=<tid>|error=<none|text>
pe11|bodyStarted=<0|1>|settlement=<tag>|settlementCount=<n>|secondAwaitResult=<tag>|lateReleaseRan=<0|1>|lateSettlement=<tag>|cancelAfterStop=<answer>|bodyRuns=<n>|bodyTid=<tid>|postSleepStepRuns=<n>|worker0Tid=<tid>|error=<none|text>
pe12|awaitContinuationRuns=<n>|bodyRanBeforeCancel=<0|1>|bodyAfterSettlement=<tag>|bodyAfterValue=<text>|bodyValue=<text>|bodyAfterTid=<tid>|bodyRuns=<n>|droppedBodyRan=<n>|droppedBodyTid=<tid>|droppedBodies=<n>|worker0Tid=<tid>|error=<none|text>
pe13|listenerBefore=<0|1>|listenerAfter=<0|1>|settlement=<tag>|bodyRuns=<n>|bodyTid=<tid>|worker0Tid=<tid>|bodyValue=<text>|value=<text>|error=<none|text>
```

`settlement` and the other settlement tags are `completed`, `failed`, `cancelled` or `laneStopped`; refusal names
are the constructor names `noIdentity`, `wrongExecutor`, `unregisteredThread` and `stoppedLane`; cancel answers
are `requested`, `alreadyDone` and `stopped`. `acceptedBodyRuns` in PE3 counts the accepted current-lane body's
runs (the affirmative control beside `refusedBodyRuns`), while the explicit-worker body's value crosses through
`explicitValue`/`explicitValueObserved`; the cancelled body's cleanup crosses through `cancelFinalizerCount`.
`bodyValue` in PE12 is the body's own recorded value, to which the observer's `bodyAfterValue` is bound. `bodyTid`
in PE11 is the thread id the body recorded at its start, bound against `worker0Tid`.

## PE1

**Current-lane Task.EAsync start and await.**

**Actor.** An unpinned `Task.EAsync` caller program submitted to worker 0's ordinary queue with public
`Runtime.Spawn.spawn e .normal` on a fresh two-worker metered executor with only worker 0's carrier started
(`Runtime.startCarriers e 1`).

**Boundary.** `Runtime.Pinned.start e body` and `Runtime.PinnedEntry.await` on the public entry; the executor has
one started carrier and no listener, peer, socket or clock.

**Given.** `worker0Tid` is worker 0's recorded carrier thread id. The body is a `Runtime.Pinned String` that
records its own thread id, increments a body-run counter and records a value derived from the run and thread,
and returns that value.

**When.** The caller step records its own thread id, calls `Runtime.Pinned.start e body` on its current lane,
and awaits the returned handle with `Runtime.PinnedEntry.await`.

**Then.** The start is accepted and the settlement is `.completed` with a value equal to the body's own recorded
value; the body ran exactly once on worker 0's carrier thread, the same thread that ran the caller step
(`bodyTid = callerTid = worker0Tid`); no error is recorded; the body was not migrated off its owner lane.

**Why.** An ordinary unpinned worker task must be able to start a pinned computation on its own worker's lane
and receive its value back, with the body staying on the owner lane the caller runs on.

## PE2

**Explicit-worker start and await from another worker.**

**Actor.** An unpinned caller fired on the calling thread as worker 0 by public `Runtime.runFresh e caller`, with
worker 1's carrier started by `Runtime.startCarriersFrom e 1 1` on a two-worker metered executor.

**Boundary.** `Runtime.Pinned.startOn e 1 body` and `Runtime.PinnedEntry.await`; no listener, peer, socket or
clock; no worker-0 carrier-metric claim.

**Given.** `worker1Tid` is the started worker-1 carrier's recorded thread id. The body records its thread and
value through public pinned IO after spawning and awaiting a public `Runtime.Pinned.spawn` child, so both its
first step and its post-spawn continuation run before the value is recorded.

**When.** The caller step records its own thread id, starts on explicit worker 1 with `Runtime.Pinned.startOn e 1
body`, and awaits the entry settlement.

**Then.** The body first step and its post-`Pinned.spawn` continuation ran on worker 1's carrier
(`bodyTid = worker1Tid`, `bodyTid ≠ callerTid`); the body ran exactly once; the settlement is `.completed` with
the body's own value; the unpinned caller's await receives that settlement through the shared delivery route
with no caller-worker affinity promised (the caller's resumption carrier is not asserted); no error is recorded.

**Why.** A caller on one worker must be able to target another worker's pinned lane explicitly without the body
following the caller's thread, and await its settlement from the unpinned side.

## PE3

**Real Shared-step start, await and cancel with typed refusal as `Except`.**

**Actor.** A genuine unpinned `Runtime.Shared` handler supplied to the public `Runtime.serveGroupCarriersShared`
route on a two-worker metered executor, with one same-host raw loopback peer process.

**Boundary.** `Runtime.Pinned.startShared`, `Runtime.Pinned.startOnShared`, `Runtime.PinnedEntry.awaitShared`,
`Runtime.PinnedEntry.cancelShared`, and the `Runtime.PinnedEntryRefusal` returned as the `Except` error arm of
the Shared start wrappers.

**Given.** A second fresh executor `eOther` has a distinct `OwnerToken` and no started carriers. The accepted
current-lane body records its thread and value; the explicit body records its thread and value; the
wrong-executor body increments a refused-run counter; the cancel body is a `Runtime.Pinned.finally` whose core
parks on a public fake-clock `Pinned.sleep` and whose finalizer increments a finalizer counter.

**When.** The Shared handler performs, in order: `startShared e` and `awaitShared` on its current worker;
`startOnShared e 1` and `awaitShared`; `startShared eOther` against the distinct executor; `startShared e` for the
cancelling body followed by `cancelShared` with the reason `pe3-cancel-reason` and `awaitShared`. The peer only
connects and reads to close; no assertion involves its bytes.

**Then.** The current-lane Shared start/await accepted and settled `.completed` with the body's value on the
handler's current worker (`bodyTid = handlerTid`, `acceptedBodyRuns = 1`, `value = bodyValue`); the explicit
Shared start ran on worker 1 (`explicitBodyTid = worker1Tid`, `explicitValueObserved = explicitValue`); the
wrong-executor Shared start returned the `Except` error arm `.wrongExecutor` with its body unrun
(`refusedBodyRuns = 0`); `cancelShared` returned `.requested`, the awaited settlement was `.cancelled` with the
exact reason `pe3-cancel-reason`, and the finalizer ran once (`cancelFinalizerCount = 1`); no error is recorded.

**Why.** A real `Shared` computation must be able to start, await and cancel pinned lane entries without losing
the four-constructor typed refusal vocabulary, which the public `Shared.ofEAsync` lift cannot carry on an
`IO.Error` channel.

## PE4

**Absent-identity refusal with registered-lane accepted control.**

**Actor.** A synthetic unbound caller step (`Task.Ctx.unbound` run through public `Task.Async.step` on the
fixture thread) calling `Runtime.Pinned.start`, beside a registered-lane control root submitted to worker 0 with
`Runtime.Spawn.spawn e .normal` on a two-worker metered executor with only worker 0's carrier started.

**Boundary.** The `Runtime.Pinned.start` typed refusal channel, constructor `.noIdentity`.

**Given.** One executor and one body that increments a run counter and records a thread/value if it runs;
`worker0Tid` is worker 0's carrier thread id.

**When.** The unbound synthetic step calls `Pinned.start e body`; then the registered control root calls
`Pinned.start e body` on worker 0 and awaits the handle.

**Then.** The unbound call observes `.error .noIdentity` with `refusedBodyRuns = 0`; the registered control
accepts and settles `.completed` with `controlBodyRuns = 1`, `controlBodyTid = worker0Tid` and
`controlValue = controlBodyValue`; no error is recorded.

**Why.** A step with no firing identity must refuse typed before enqueueing any body, while the same start from a
registered lane is accepted — the control shares the detector with the refusal.

## PE5

**Wrong-executor refusal with correct-executor accepted control.**

**Actor.** An unpinned registered caller root submitted to worker 0 on executor `e1` with only worker 0's carrier
started, beside a distinct fresh executor `e2` of equal worker count.

**Boundary.** The `Runtime.Pinned.start` typed refusal channel, constructor `.wrongExecutor`.

**Given.** Both executors are fresh metered two-worker executors with distinct `OwnerToken`s; the body used
against `e2` increments a refused-run counter if run, and the control body increments a control-run counter and
records a thread/value; `worker0Tid` is `e1` worker 0's carrier thread id.

**When.** The caller calls `Runtime.Pinned.start e2 body` with `e2` as the supplied executor, then starts the
control body with `Pinned.start e1` and awaits it.

**Then.** The wrong-executor call observes `.error .wrongExecutor` with `refusedBodyRuns = 0`; the correct-executor
control settles `.completed` with `controlBodyRuns = 1`, `controlBodyTid = worker0Tid` and
`controlValue = controlBodyValue`; no error is recorded.

**Why.** An equal worker index on another executor is not ownership: the executor token must match before any
body is enqueued, and the same start with the right executor succeeds.

## PE6

**Unregistered-thread refusal with registered-lane accepted control.**

**Actor.** A synthetic context carrying `e`'s token and worker-0 identity built with public `Task.Ctx.at` over
`Runtime.ownerIdentities e`, executed through public `Task.Async.step` on a thread with no registered lane of
`e`, beside a registered control root submitted to worker 0 with `Runtime.Spawn.spawn e .normal`.

**Boundary.** The `Runtime.Pinned.start` typed refusal channel, constructor `.unregisteredThread`.

**Given.** One executor, one body for the refused call, one control body, and only worker 0's carrier started;
`worker0Tid` is worker 0's carrier thread id. The synthetic context names `e`'s executor token and worker 0 but
runs on the fixture thread.

**When.** The synthetic context step calls `Pinned.start e body`; the registered control root calls
`Pinned.start e controlBody` on worker 0 and awaits it.

**Then.** The synthetic call observes `.error .unregisteredThread` with `refusedBodyRuns = 0`; the registered
control settles `.completed` with `controlBodyRuns = 1`, `controlBodyTid = worker0Tid` and
`controlValue = controlBodyValue`; no error is recorded.

**Why.** Identity fields alone do not establish thread registration: the runtime's registered-lane fact must
refuse a synthetic context off every carrier lane, while the registered control on the same executor succeeds.

## PE7

**Stopped-lane refusal with pre-stop accepted control and body-unrun control.**

**Actor.** An unpinned caller program submitted to worker 0 with public `Runtime.Spawn.spawn e .normal` on a
two-worker metered executor with only worker 0's carrier started, plus an off-carrier trigger thread.

**Boundary.** The `Runtime.Pinned.start`/`Runtime.Pinned.startOn` liveness refusal `.stoppedLane` and the public
`Sched.Executor.stop e` trigger.

**Given.** `worker0Tid` is worker 0's carrier thread id. Before the stop the same caller starts and completes a
current-lane body on worker 0. A second body increments a refused-run counter if run. The caller holds mid-step
at a fixture gate while the off-carrier trigger calls `Sched.Executor.stop e` and releases the gate.

**When.** After the gate releases, the caller calls `Runtime.Pinned.start e refusedBody` and
`Runtime.Pinned.startOn e 0 refusedBody`.

**Then.** Before the stop the current-lane start settled `.completed` with `preStopBodyRuns = 1` and
`preStopBodyTid = worker0Tid`; after the stop both start forms refuse `.stoppedLane`, the refused body never ran
(`refusedBodyRuns = 0`), `handleReturned = no`, no stop registration leaks, and the caller continues on the same
worker-0 carrier thread (`callerTid = worker0Tid` and `postRefusalTid = worker0Tid`); no error is recorded.

**Why.** A stopping executor must refuse new starts typed before enqueueing any body, retire any registration it
opened, and leave the running caller step on its own carrier so it can observe the refusal.

## PE8

**Owner-lane body invariants and caller custom routes cannot steer the body.**

**Actor.** An unpinned caller program submitted to worker 0 through public `Runtime.Spawn.spawn e .high` (the
owner-only LIFO slot) on a two-worker metered executor with both carriers started, starting on explicit target
worker 1 with `Runtime.Pinned.startOn e 1 body`; an off-lane trigger releases the body's fake-clock sleep.

**Boundary.** `Runtime.Pinned.startOn` and `Runtime.PinnedEntry.await`, observed through the body's public
`Pinned.spawn`, `Pinned.await`, `Pinned.placeOn 0 .strict`, `Pinned.finally`, `Pinned.sleep` on a public fake
`Runtime.HarnessClock`, `Pinned.awaitShared` and public `Task.Async.currentOwnerLane?` observation.

**Given.** `worker0Tid` and `worker1Tid` are the two started carriers' thread ids. The body records its
current-owner-lane observation and first-step thread, spawns and awaits a `Pinned` child, places a body on worker
0 with `Pinned.placeOn 0 .strict` and resumes, sleeps on the fake harness clock until advanced from off-lane,
awaits a public `Shared` action through `Pinned.awaitShared`, and wraps the whole computation in
`Pinned.finally` whose finalizer records its thread and count. The caller also builds a public synthetic
`Task.Ctx.at` context whose route table, shared route and owner-wake route are fixture counters redirecting to
`e`'s real routes while the calling thread is still worker 0's registered carrier lane, and invokes
`Pinned.startOn e 1` from it on a small body that spawns and awaits a child; those custom-route calls are
counted.

**When.** The caller records its own thread, performs the synthetic-context start/await probe, then starts the
main body on explicit worker 1 with `Pinned.startOn e 1 body` and awaits its settlement while the fixture
advances the harness clock.

**Then.** The caller step ran on worker 0's carrier (`callerTid = worker0Tid`); the body's owner-lane observation
names worker 1 (`ownerWorker = 1`, `ownerTid = worker1Tid`); the body first step, spawned child, post-await
continuation, `placeOn` resumption, sleep resume, finalizer and `awaitShared` action and owner-resume all ran on
worker 1's carrier thread (`bodyFirstTid = childTid = postAwaitTid = placeOnResumeTid = sleepResumeTid =
finallyTid = awaitSharedActionTid = awaitSharedResumeTid = worker1Tid` and bodyFirstTid ≠ worker0Tid); the placed
body ran on worker 0 (`placeOnBodyTid = worker0Tid`); the finalizer ran exactly once (`finallyCount = 1`); the
caller's custom routes were never consulted (`customRouteCalls = 0`); the settlement is `.completed` with the
body's own recorded value; no error is recorded.

**Why.** The entry must build the body's firing context from the supplied executor's real routes and identity,
not from caller-supplied routes, and every body continuation and pinned operation must keep the body on its
owner lane while ordinary `Pinned` verbs continue to work.

## PE9

**Body failure arms: `.failed` for a returned body error and a raw body step throw, with a completed control.**

**Actor.** An unpinned caller program submitted to worker 0 with `Runtime.Spawn.spawn e .normal` on a two-worker
metered executor with only worker 0's carrier started, starting three bodies on its current lane.

**Boundary.** `Runtime.PinnedEntry.await` settlement arms `.failed` versus `.completed` and the body's raw step
failure path.

**Given.** `worker0Tid` is worker 0's carrier thread id. The control body records its thread and run and returns
a fixed value; the error body records its thread and run then calls `Runtime.Pinned.fail (IO.userError
"pe9-body-error")`; the raw-throw body records its thread and run then calls `Runtime.Pinned.awaitShared` over a
public `Shared.ofEAsync`/`Task.EAsync` step whose first step throws raw `IO.Error.userError "pe9-raw-throw"`
rather than returning a body failure value.

**When.** The caller starts each body with `Runtime.Pinned.start e` on its current lane and awaits each handle.

**Then.** The control settles `.completed` with `controlValue = controlBodyValue` and `controlBodyRuns = 1`; the
error body settles `.failed` with `errorKind = userError`, `errorText = pe9-body-error` and `errorBodyRuns = 1`;
the raw-throw body settles `.failed` with `rawKind = userError`, `rawText = pe9-raw-throw` and `rawBodyRuns = 1`
without stranding the carrier; all three bodies ran on worker 0's carrier thread
(`controlBodyTid = errorBodyTid = rawBodyTid = worker0Tid`); no error is recorded.

**Why.** A returned body failure and a raw body step throw must both settle as typed `.failed` with the payload
preserved and each exactly once, structurally distinct from `.completed`.

## PE10

**Admitted ahead-cancel with cleanup, cancel result arms, and a losing cancel.**

**Actor.** An unpinned caller program submitted to worker 0 with `Runtime.Spawn.spawn e .normal` on a two-worker
metered executor with only worker 0's carrier started, driving a cancelling entry and an already-completed
entry.

**Boundary.** `Runtime.PinnedEntry.cancel`, `Runtime.PinnedEntry.await`, settlement `.cancelled` versus
`.completed`, and the `Runtime.PinnedEntryCancel` constructors `.requested`, `.alreadyDone`, `.stopped`.

**Given.** `worker0Tid` is worker 0's carrier thread id. The cancelling body is wrapped in `Pinned.finally`: its
core records a stage and resolves a public start signal, parks on a public fake-clock `Pinned.sleep`, and has a
post-cancel step that would increment a post-cancel run counter; its finalizer records its thread, increments a
finalizer counter and sets the stage to the finalizer-complete value. A losing-cancel body increments its own run
counter and returns a value.

**When.** The caller starts the cancelling body, awaits the body-start signal, calls `PinnedEntry.cancel` with
reason `pe10-cancel-reason` while the body is parked, awaits the settlement, then calls `PinnedEntry.cancel`
again. It then starts the losing-cancel body, awaits it to `.completed`, calls `PinnedEntry.cancel` on the
completed entry, and awaits the same entry a second time.

**Then.** The first cancel returns `.requested`; the settlement is `.cancelled` with the exact reason
`pe10-cancel-reason`; the finalizer ran exactly once on worker 0's carrier thread (`finalizerCount = 1`,
`finalizerTid = worker0Tid`) before the settlement was observed (`stageSeenAtAwait = finalizer-complete`); no
post-cancel body step ran (`postCancelStepRuns = 0`); the cancel after settlement returns `.alreadyDone`; the
losing cancel after a completed body returns `.alreadyDone`, the second await still observes `.completed`, and
`losingBodyRuns = 1`; no error is recorded.

**Why.** Cancellation is an explicit request admitted to the owner lane whose cleanup must run before settlement,
and attempts after settlement must answer `.alreadyDone` without perturbing the winner's settlement.

## PE11

**Target-lane stop close race yields `.laneStopped` once, late body completion loses, and cancel returns
`.stopped`.**

**Actor.** An unpinned caller program submitted to worker 0 with `Runtime.Spawn.spawn e .normal` on a two-worker
metered executor with only worker 0's carrier started, a body parked on a public fake-clock `Pinned.sleep`, and
an off-lane stop trigger.

**Boundary.** `Runtime.Pinned.start`, `Runtime.PinnedEntry.await`, `Runtime.PinnedEntry.cancel` and the public
`Sched.Executor.stop e` trigger.

**Given.** `worker0Tid` is worker 0's carrier thread id. The body records its start, thread and run count, then
parks in a public fake-clock `Pinned.sleep`; the stop trigger waits until the sleep timer is publicly pending,
calls `Sched.Executor.stop e` before any release, and then advances the public harness clock to release the
gate. The stop's drain closes the parked sleep and completes the body late; the body's post-sleep step would
increment a dedicated post-sleep run counter if it ran.

**When.** The caller starts the entry, awaits its settlement, re-awaits the same handle, then calls
`PinnedEntry.cancel` after the stop; after the carriers join, the fixture observes the same handle once more
from an unbound synthetic context.

**Then.** The body start was observed (`bodyStarted = 1`, `bodyRuns = 1`, `bodyTid = worker0Tid`); the settlement
is `.laneStopped`, the second await returns `.laneStopped`, both waits observed one settlement value
(`settlementCount = 1`), and no second or changed settlement is observed after the late body completion
(`lateSettlement = laneStopped`); the post-sleep body step did not run (`postSleepStepRuns = 0`) and the
harness-clock gate release fired (`lateReleaseRan = 1`); cancel after stop returns `.stopped`; no error is
recorded and no hang occurs.

**Why.** The stop section and body completion arbitrate at the one stop registration, so a close that wins must
settle the entry `.laneStopped` exactly once, reject a late body completion, and stop answering cancel requests.

## PE12

**Caller await-cancel and handle-drop neutrality.**

**Actor.** A caller root submitted to worker 0 with `Runtime.Spawn.spawn e .normal` on a two-worker metered
executor with only worker 0's carrier started, plus an off-lane trigger, plus a second caller root that drops a
handle without awaiting or cancelling it.

**Boundary.** `Runtime.Pinned.start`, `Runtime.PinnedEntry.await` over public `Task.Join` waiter machinery, a
public caller task handle cancelled with `Task.Task.cancel` and `Runtime.sharedPush e`, and a dropped handle.

**Given.** `worker0Tid` is worker 0's carrier thread id. Body (a) records its start, thread and run, then parks
awaiting a public `Task.Join` gate; the first caller root starts it, publishes the handle, and spawns a caller
task that awaits the entry and would increment an await-continuation counter if it resumed; that caller task
signals after its wait registration runs. Body (b) records its run and thread and resolves a public completion
gate through `Pinned.finally`; the second caller root starts it, discards the handle without awaiting or
cancelling, and waits on that gate.

**When.** The off-lane trigger waits for body (a)'s start and the awaiting caller task's registration, cancels
the caller task with `Task.Task.cancel` and `Runtime.sharedPush e`, spawns a separate observer root awaiting the
same entry, and releases body (a)'s gate. The second caller root runs the dropped-handle body to its gate.

**Then.** The cancelled caller await continuation never ran (`awaitContinuationRuns = 0`), body (a) was not
cancelled by the caller cancellation (`bodyRanBeforeCancel = 1`), and the separate observer settles `.completed`
with the body's own value (`bodyAfterValue = bodyValue`, `bodyAfterSettlement = completed`, `bodyAfterTid =
worker0Tid`, `bodyRuns = 1`); the dropped handle's body ran exactly once on worker 0's carrier thread
(`droppedBodyRan = 1`, `droppedBodyTid = worker0Tid`, `droppedBodies = 1`) with no implicit cancel or
migration; no error is recorded.

**Why.** Cancelling an await or dropping a handle is not cancelling the body and must not move it; another
awaiter can still observe the same settlement, and a dropped body runs to its own outcome on its owner lane.

## PE13

**No extra connection is required or opened.**

**Actor.** An unpinned caller program submitted to worker 0 with `Runtime.Spawn.spawn e .normal` on a fresh
two-worker metered executor with only worker 0's carrier started, in its own fresh process invocation with no
listener, no peer process and no socket.

**Boundary.** `Runtime.Pinned.start` and `Runtime.PinnedEntry.await` on the connectionless path: no address,
`Conn`, `Listener` or dial operation exists in the entry API.

**Given.** No listener is bound; the fixture records public `Runtime.Io.hasListener` before and after the
scenario. The body records its thread, run and value through public pinned IO and returns that value.

**When.** The caller starts the entry on its current lane and awaits the settlement.

**Then.** The start and await succeed with settlement `.completed` carrying the body's own value
(`value = bodyValue`); `listenerBefore = 0` and `listenerAfter = 0`; the body ran exactly once on worker 0's
carrier thread (`bodyRuns = 1`, `bodyTid = worker0Tid`); no peer or client was run and no socket operation is
part of the scenario; no error is recorded.

**Why.** The entry submits to a worker's pinned lane and takes no connection or address, so its public path must
work without any listener, peer or socket; this proves the entry requires no connection and creates no listener,
not an OS-level file-descriptor audit.

## Limits

- **Explicit worker normalization.** `Pinned.startOn` resolves the explicit worker index with the executor's
  carrier count (`Executor.workerId`), so an out-of-range index aliases the lane it resolves to; there is no
  separate invalid-worker refusal.
- **Lane verification.** Start checks the caller's current owner-lane identity against the executor token, the
  calling thread's runtime lane registration, and executor liveness/admission; it does not check whether a
  carrier thread is currently started on the target worker. A scenario starts every worker whose lane it
  targets; a target lane without a started carrier queues the body until drained.
- **Caller continuation.** The unpinned caller receives settlement through the shared delivery route and may
  resume on any carrier; no caller-worker affinity is promised. Only the body's owner-lane placement and its
  operations are asserted.
- **Cancellation is a request.** `PinnedEntry.cancel`/`cancelShared` answers `.requested` when the request is
  admitted, not when it settles; a request that loses to an already-settled body or to the stop section leaves
  the winner's settlement. Cancellation cleanup failure follows the existing `Task.Task.cancel` cleanup protocol
  and is not a separate settlement arm.
- **Stop is a drain and its section is one-shot.** Body completion, cancellation and the executor stop section
  arbitrate at the single stop registration; the first transition wins and later commits queue nothing. An item
  already admitted before the stop may still execute during the drain, but its late result cannot change
  `.laneStopped`.
- **Post-stop delivery limit.** `Sched.Executor.stop` closes pinned-lane admission. After that close, a finalizer
  or continuation item enqueued for the owner lane is refused by the closed lane, so a body waiting on post-stop
  owner-lane delivery (for example a `Pinned.finally` finalizer scheduled after stop, or an awaited continuation
  delivered through the pinned owner route) can remain parked. A `Pinned.finally` finalizer refused on the
  registered owner lane during the stop drain runs inline on that owner lane instead, preserving the body's
  closed cause when cleanup succeeds; an off-owner refusal still reports `pinnedFinallyRefusedMessage`. The
  broader post-stop delivery limit for continuations and other items still holds. PE11 therefore releases via
  the stop drain and `HarnessClock.advance` — the drain closes its parked fake-clock sleep, completing the body
  late, and the harness-clock advance releases the timer gate — and re-observes the already-published
  `.laneStopped` after the drain rather than expecting post-stop continuation delivery.
- **Caller await-cancel and drop.** Cancelling an awaiting caller removes only that waiter; dropping a handle
  neither cancels nor migrates the body, which runs to its own outcome on its owner lane with the settlement
  unobserved. `PinnedEntry.cancel`/`cancelShared` is the only explicit request.
- **No external system or live clock.** Only PE3 uses one same-host raw loopback peer and only for the public
  shared serving route; PE13 uses no listener, peer or socket. Fake time is public `HarnessClock` advance from an
  off-lane trigger; no scenario asserts elapsed time or reads a live clock, and no scenario reaches a network
  service, a language model, or private queue, route-table or waiter state.
- **Thread identities are equality against recorded ids.** Carrier thread ids are read from the started
  carriers' `Carriers.tids` in launch order after join; worker tid strings are compared by equality, never used
  as worker indices.
- **Shared wrappers add only monad lifting.** `Pinned.startShared`/`startOnShared` preserve the four refusal
  constructors as the returned `Except` error arm, and `PinnedEntry.awaitShared`/`cancelShared` add no behavior;
  they open no connection and perform no dial.

## Command

In a clean checkout, run the setup step once; it resolves `.lake` and builds the executable whose response file
the fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/pinned-placement-entry-contract.sh PE1
```

Substitute `PE2` through `PE13` for `PE1`. The fixture builds `controls`, copies its link response, appends the
runtime, task and executor objects a caller may need, compiles the temporary public-API caller against the tree
it sits in with the interpreter loader, links it with the socket shim, and runs the selected scenario under a
bounded watchdog. PE3 also starts one same-host raw loopback peer after reading the published ready address; all
other scenarios run with no peer.

## Exit codes

| status | meaning                                                                                                                                                                                                                                           |
| ------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 0      | every assertion of the selected scenario holds                                                                                                                                                                                                    |
| 1      | the selected scenario's own Then failed: a refusal constructor or cancel answer differed, a refused/refused-body relation failed, a body or cleanup ran a wrong number of times or on the wrong thread, a value did not cross unchanged, a settlement arm or late-completion bound differed, an entry ran on the wrong owner lane, a custom route was consulted, or a listener was bound |
| 2      | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate, signal, timer or fence did not arrive, the peer did not run, or the watchdog expired                                                                   |

Exit 2 is never a check result: the run did not reach the assertion.
