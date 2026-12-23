# Bounded native stream-job queue

`LeanIn.Runtime.StreamJob` is an opaque bounded single-producer/single-owner stream-job queue for the fixed
topology of one long-lived streaming source producer feeding one owner-lane consumer. The bounded FIFO ring and
the accepted-but-unsettled capacity count live in the native `c/stream_job.c` coordinator over the HCORE
`LaneHandoff.SlotTable` slot-ownership substrate. The public type is private behind a spec, so no eliminator
reaches the native shell, the attached owner route, or any waiter state.

**Capacity and backpressure.** Capacity is fixed and positive and counts accepted-but-unsettled items:
`tryPush` publishes a borrowed payload (`pushed`, `full`, `closed`), `push` submits an owned payload and parks the
producer computation on a full queue when the single producer-waiter slot is free (a second parked producer gets
`busy`), `takeBatch` moves up to a maximum of queued items in FIFO order into `LaneHandoff.BatchOutcome` and
charges them to in-flight without releasing a permit, and `settle` subtracts the clamped in-flight count, releases
the same number of capacity permits, returns the remaining in-flight count, and wakes the single parked producer
once when permits were released.

**Owner handoff.** `attachOwner` stores only `target.ownerPush` and refuses a target with no owner route or a
duplicate attach; the discarded fallback is never invoked. `awaitOwner` requires the attached strict route,
returns `work`, `sealed`, or `closed` inline when the state is already visible, parks at most one owner waiter
(`busy` for a second), and receives exactly one wake item through the strict route when a publication, `close`, or
`cancel` consumes the armed bit. A refused owner push increments the refusal count and never falls back to shared
execution. An owner-stop capability settles a parked await `.closed` when the executor stops; a capability-less
executor-token context refuses `.closed` before parking.

**Lifecycle.** `close` gracefully seals admission, wakes the single parked producer (which rechecks and returns
`.closed` without enqueueing) and the single parked owner once, leaves accepted queued items drainable, and is
idempotent. `cancel`/`destroy` are the same abrupt idempotent claim-once operation: they seal admission, drop every
queued payload exactly once outside the coordinator mutex, wake the single parked producer and owner once with
`.closed`, preserve in-flight items with the owner, and leave repeated calls and `close` after `cancel` as no-ops.
`push`/`awaitOwner` after cancellation return `.closed`.

The fixture below pins this public surface from outside with a standalone compiled driver. The scenarios read no
private fields, ring state, waiter representation or executor representation; no socket, external service, model,
live clock or `IO.sleep` is present, and the watchdog bounds a hang only. The only native test code is a temporary
external-class payload with a counted finalizer used by SJ6 and a temporary link-time allocation/lock wrapper used
by MEASURE; both are compiled into the temporary directory and the production archive contains no probe symbol.

## Interface boundary

```lean
namespace LeanIn.Runtime
def StreamJob (α : Type) : Type  -- opaque

namespace StreamJob
  inductive PushOutcome where
    | pushed | full | closed | busy
  inductive OwnerReady where
    | work | sealed | closed | busy
  def new {α : Type} (capacity : Nat) : IO (StreamJob α)
  def attachOwner {α : Type} (q : StreamJob α) (target : LaneHandoff.WakeTarget) : IO Unit
  def tryPush {α : Type} (q : @& StreamJob α) (item : @& α) : IO PushOutcome
  def push {α : Type} (q : @& StreamJob α) (item : α) : Task.Async PushOutcome
  def awaitOwner {α : Type} (q : @& StreamJob α) : Task.Async OwnerReady
  def takeBatch {α : Type} (q : @& StreamJob α) (max : Nat) : IO (LaneHandoff.BatchOutcome α)
  def settle {α : Type} (q : @& StreamJob α) (count : Nat) : IO UInt64
  def close {α : Type} (q : StreamJob α) : IO Unit
  def cancel {α : Type} (q : StreamJob α) : IO Unit
  def destroy {α : Type} (q : StreamJob α) : IO Unit
end StreamJob
end LeanIn.Runtime
```

Every scenario uses public operations only: `StreamJob` operations and types,
`LaneHandoff.BatchOutcome`/`WakeTarget`/`OfferOutcome`/`Mpsc`, `Runtime.SharedWake`/`WakeRegistration.target`,
`Task.Join` gates, `Task.Ctx.unbound`, `Task.Cancel.new`/`cancel`, `Task.Item.fireWith`, `Task.Async.step`,
`Std.Mutex`/`Std.Condvar` latches, `Runtime.Executor.newMetered`/`ownerToken`/`stop`,
`Runtime.startCarriers`/`Carriers.stop`/`Carriers.join`/`Spawn.spawnCallerLane`, one off-lane `IO.asTask` producer
for foreign submission, and the preserved fallback surfaces `Runtime.StreamMailbox`, `Task.Sync.Channel`,
`Runtime.BlockingPool` and `LaneHandoff.Mpsc`. The driver prints one record line on stdout; diagnostics go to
stderr.

## Running

From the repository root:

```sh
nix develop -c bash tests/stream-job-queue-contract.sh PARSER
nix develop -c bash tests/stream-job-queue-contract.sh SJ1
nix develop -c bash tests/stream-job-queue-contract.sh SJ2
nix develop -c bash tests/stream-job-queue-contract.sh SJ3
nix develop -c bash tests/stream-job-queue-contract.sh SJ4
nix develop -c bash tests/stream-job-queue-contract.sh SJ5
nix develop -c bash tests/stream-job-queue-contract.sh SJ6
nix develop -c bash tests/stream-job-queue-contract.sh SJ7
nix develop -c bash tests/stream-job-queue-contract.sh BASE
nix develop -c bash tests/stream-job-queue-contract.sh MEASURE
```

The scenario invocations build `LeanIn:static`, the native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`, `stream_job`, `sync_core`), the core static export
and the chain's archives, compile `tests/stream-job-queue-contract.lean` from stdin to a temporary C file, link it
against the explicit archive list (with `libstream_job.a` before `liblane_handoff_common.a`) plus temporary probe
and measurement objects with `lake env leanc` in a temporary directory, and run the selected scenario under a
watchdog. No tracked executable and no Lake target is added. `PARSER` runs only the record parser self-tests. `BASE`
runs on the tree selected by `LEANIN_ROOT` (defaulting to the repository root containing the fixture), does not
compile the driver, and observes the intended surface's absence with a compile probe, an exact word-bounded
declaration search, and same-run controls on both detectors. `SJ7` runs its no-stop arm and its positive-control
arm in fresh processes under `valgrind --tool=callgrind`, parses the exact function-call counts for
`Task.Join.new`, `Task.Join.onReady`, `Task.Join.resolveFirst` and `Task.Cancel.watch`, and fails as a setup
condition (`2`) when `valgrind` is absent or a control detector count is not positive.

## Output grammar

One line on stdout:

```
record:streamjob|case=<SJ1..SJ7>|<key>=<value>|...
```

`SJ7` also runs an internal positive-control driver arm that prints one
`record:streamjobcontrol|case=SJ7CONTROL|done=1` line; that line is consumed by the fixture and is not a scenario
record. Fields are unique, nonempty, in the exact order stated per scenario, with no trailing `|` and no whitespace or `|`
in a value. `PushOutcome` renders `pushed`, `full`, `closed`, `busy`; `OwnerReady` renders `work`, `sealed`,
`closed`, `busy`; `BatchOutcome` renders `batch`, `empty`, `closed` and its item order renders the comma-separated
payloads (or `empty`/`closed` when not a batch); booleans render `yes` or `no`; counts and in-flight values render
decimal. A missing, repeated, extra, reordered, empty or malformed record or field value is a setup error (`2`). A
value mismatch against the scenario's `Then` is an assertion failure (`1`). The fixture self-tests its parser
(`PARSER`, and before every scenario) on every canonical record and rejected near misses (missing, reordered,
repeated, extra, empty, trailing-pipe shapes and malformed values).

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field of the selected scenario's `Then` holds, BASE's absence and controls hold, MEASURE printed every paired record, or PARSER self-tests passed |
| 1 | the selected scenario's own `Then` failed from the record's named fields, including a `SJ7` count or positive-control assertion, or BASE observed the intended surface present |
| 2 | setup condition before the assertion: unknown selector, build/compile/link/run failure, missing/repeated/malformed record or field, failed parser or detector control, missing measurement tool, setup error, or watchdog expiry |

## SJ1 — Capacity, FIFO batches, backpressure and settle accounting

**Actor.** A public caller using `StreamJob` operations directly.

**Boundary.** `StreamJob.new`, `tryPush`, `push` (`Task.Async.step` with a synthetic `Task.Ctx.unbound` context),
`takeBatch`, `settle`, `close`, opaque `StreamJob`, `PushOutcome`, `LaneHandoff.BatchOutcome`; the observation is
the single `record:streamjob|case=SJ1|...` line.

**Given.** A fresh capacity-2 `StreamJob String` and a `Task.Join`-backed continuation capture for a parked
producer; no executor, clock, network or external service.

**When.** Push `"a"` and `"b"` with borrowed `tryPush`; push `"c"` and observe `.full` while the caller payload
stays readable; take a maximum-1 batch; push `"c"` again while capacity counts queued plus in-flight; run a
blocking `push` of `"c"` with `Task.Async.step` and observe it stays parked; call `settle 1` and fire the captured
delivery; then `takeBatch 5`, `settle 2`, `takeBatch 5`, `close`, `takeBatch 5`, `tryPush "z"` and `settle 99`.

**Then.** Exactly one `record:streamjob|case=SJ1|` line:

```
record:streamjob|case=SJ1|capacityAcceptedA=pushed|capacityAcceptedB=pushed|fullRefusedC=full|refusedPayloadReadable=yes|takeFirstOrder=a|takeFirstCount=1|takeFirstMaxRespected=yes|fullWhileInFlight=full|parkedBeforeSettle=yes|settleOneRemaining=0|producerOutcome=pushed|producerContinuationCount=1|takeRestOrder=b,c|takeRestCount=2|settleTwoRemaining=0|emptyAfterDrain=empty|postCloseTake=closed|postCloseTryPush=closed|settleClampRemaining=0
```

**Why.** Binds the fixed capacity over accepted-but-unsettled items, FIFO batch order and maximum, refusal leaving
the borrowed payload untouched, a full producer parking until `settle` releases one permit and waking exactly once,
clamped settlement, and close/sealed refusals.

**Limits.** No private ring or waiter state is read; no timing or progress claim is made.

## SJ2 — Owner-lane handoff, strict route and targeted single waiter

**Actor.** A public owner-lane caller (`Task.Async` launched on worker 0 of a fresh metered single-worker executor
through `Runtime.Spawn.spawnCallerLane` after `Runtime.startCarriers e 1`), with a strict owner route built through
`Runtime.SharedWake.new e 0`, `Runtime.SharedWake.attach` returning `.attached reg`, and `reg.target`, plus one
off-lane `IO.asTask` producer thread used only for foreign submission, and synthetic unbound contexts for refusal
and second-waiter controls.

**Boundary.** `StreamJob.new`, `attachOwner`, `tryPush`, `awaitOwner` (`Task.Async.step`),
`LaneHandoff.WakeTarget.shared`/`owner`, `Runtime.SharedWake`, `Task.Join`/`Task.Ctx`; the observation is the single
`record:streamjob|case=SJ2|...` line.

**Given.** Two fresh single-worker phases inside one metered executor: one for strict-attach refusals and duplicate
attach, and one for the attached capacity-2 queue with a counting owner route wrapper around the strict target. A
separate synthetic queue with an owner push that always returns `.refused` and a counting fallback, plus a fresh
queue with no waiter.

**When.** Refuse `attachOwner` with `WakeTarget.shared` and then a duplicate attach; attach the strict route; park
an `awaitOwner` step and record that its continuation has not run; step a second `awaitOwner` with a synthetic
context and observe `.busy`; start the gated off-lane producer calling `tryPush "p"`, wait for it, and await the
owner gate; push `"p2"` with no parked owner waiter and compare route push counts; drain the queue; park a fresh
`awaitOwner` and call owner-lane `tryPush "q"` to wake it; accept a push on the refusing-route queue while an owner
waiter is parked; accept a foreign push on the fresh no-waiter queue.

**Then.** Exactly one `record:streamjob|case=SJ2|` line:

```
record:streamjob|case=SJ2|attachMissingRefused=yes|attachDuplicateRefused=yes|ownerAttach=yes|ownerWakeParked=yes|secondWaiterOutcome=busy|secondWaiterContinuationCount=1|producerOutcome=pushed|ownerWakePushes=1|ownerWakeReady=work|ownerContinuationCount=1|noWaiterPushOutcome=pushed|noWaiterWakeDelta=0|drainedOrder=p,p2|freshAwaitParked=yes|ownerLanePushOutcome=pushed|freshAwaitReady=work|freshAwaitContinuationCount=1|refusedRouteWakeAttempts=1|refusedRouteFallbackCalls=0|refusedRouteContinuations=0|foreignNoWaiterOutcome=pushed|foreignNoWaiterWakePushes=0
```

**Why.** Binds strict owner attachment and its typed refusals, one wake item through the strict route per consumed
arm, targeted single-waiter wake with `.busy` for a second parked waiter, no fallback invocation on refusal, and no
owner wake item when no arm is outstanding.

**Limits.** No private waiter or route state is read. The off-lane thread is used only as the foreign producer; the
off-lane `IO.wait` is bounded by the shell watchdog and no elapsed-time claim is made.

## SJ3 — Close/seal drain, cancel/destroy, first-wins and idempotence

**Actor.** Public callers using `StreamJob` directly, with synthetic unbound contexts and a strict sink-backed
owner route for parked owner observations.

**Boundary.** `StreamJob.new`, `tryPush`, `push`, `awaitOwner`, `takeBatch`, `settle`, `close`, `cancel`,
`destroy`; `BatchOutcome`, `PushOutcome`, `OwnerReady`; the observation is the single `record:streamjob|case=SJ3|...`
line.

**Given.** Four fresh queues: a capacity-2 queue with accepted `"a"`/`"b"` and a parked producer, a capacity-1
queue with a parked owner and attached sink route, a capacity-2 queue closed then cancelled, and a capacity-1 queue
with a queued item filled to in-flight, a parked producer and a parked owner.

**When.** Call `close` on the first queue, try a later push, wake the parked producer, observe the owner `.work`
while queued and `.sealed` after drain, drain the FIFO batch, close again and take again; close the parked-owner
queue and fire its route and owner items; close then cancel the third queue, take, await owner, close again and
settle past zero; on the fourth queue take one in-flight item, park producer and owner, cancel, fire both wake
paths, verify the in-flight item remains readable, settle, repeat `cancel`/`destroy`/`cancel`, close after cancel,
and observe post-cancel `tryPush`, `push` and `awaitOwner`.

**Then.** Exactly one `record:streamjob|case=SJ3|` line:

```
record:streamjob|case=SJ3|closePostTryPush=closed|closeParkedProducerOutcome=closed|closeParkedProducerContinuationCount=1|closeOwnerWhileQueued=work|closeTakeOrder=a,b|closeTakeCount=2|closeOwnerAfterDrain=sealed|closeIdempotentTake=closed|closeParkedOwnerOutcome=sealed|closeParkedOwnerContinuationCount=1|closedThenCancelOwnerBefore=work|closedThenCancelTake=closed|closedThenCancelOwner=closed|closedThenCancelProducerContinuationCount=1|closedThenCancelCloseIdempotentTake=closed|closedThenCancelSettleRemaining=0|cancelProducerOutcome=closed|cancelProducerContinuationCount=1|cancelOwnerOutcome=closed|cancelOwnerContinuationCount=1|cancelInflightReadable=yes|cancelInflightSettleRemaining=0|cancelTakeClosed=closed|cancelRepeatProducerDelta=0|cancelRepeatOwnerDelta=0|cancelRepeatRouteItems=0|cancelRepeatOwnerSinkItems=0|closeAfterCancelNoop=yes|postCancelTryPush=closed|postCancelPush=closed|postCancelPushContinuationCount=1|postCancelAwait=closed|postCancelAwaitContinuationCount=1
```

**Why.** Binds graceful close drain and sealed outcomes, cancel/destroy claim-once idempotence with one wake per
waiter, preservation of owner-owned in-flight items, clamping settlement, close-after-cancel no-op, and post-cancel
typed refusals.

**Limits.** Payload drop counting with a probe class is SJ6; this scenario observes queue state and outcomes only.

## SJ4 — Cancellation/watch/stop and no-lost-wake deterministic ordering

**Actor.** Public callers on a fresh metered single-worker executor for the owner-stop arm, synthetic unbound
contexts for cancellation and capability-less controls, and an executor token from a fresh `Executor.newMetered`
for the capability-less contexts.

**Boundary.** `StreamJob.push`/`awaitOwner` steps, `Task.Cancel.new`/`cancel`, `Task.Ctx.unbound` with
`executorToken`, `Sched.Executor.ownerToken`/`stop`, `Runtime.SharedWake`, `StreamJob.settle`/`close`/`cancel`;
the observation is the single `record:streamjob|case=SJ4|...` line.

**Given.** A capacity-1 queue with `"a"` queued and a parked producer carrying a public cancellation token; an
executor-token-bearing context without an owner-stop capability; fresh queues for settle-before-park,
park-then-settle, push-wins and close-wins ordering arms; a queue with a parked owner under the stop-capable actor
context.

**When.** Cancel the parked producer's token and check deliveries, continuation and queue contents; run owner and
full-producer steps with the capability-less executor-token context and then push once to observe the disarmed
control; run a settle-before-park arm, and a park-then-repeated-settle arm; run deterministic push-then-close and
close-then-push arms; park an owner, close once and then close/cancel again with no extra wake items; park an owner
on the actor lane with the stop capability, call `Sched.Executor.stop`, and await the continuation.

**Then.** Exactly one `record:streamjob|case=SJ4|` line:

```
record:streamjob|case=SJ4|canceledParkedBefore=yes|canceledProducerDeliveries=0|canceledProducerContinuationCount=0|canceledTakeOrder=a|canceledSettleRemaining=0|ownerTokenAwait=closed|ownerTokenContinuationCount=1|ownerTokenWakePushes=0|ownerTokenPostPush=pushed|producerTokenOutcome=closed|producerTokenContinuationCount=1|producerTokenTakeOrder=a|settleBeforeParkOutcome=pushed|settleBeforeParkContinuationCount=1|settleBeforeParkOrder=b|parkThenSettleProducerOutcome=pushed|parkThenSettleContinuationCount=1|parkThenSettleWakeItems=1|pushWinsOutcome=pushed|pushWinsOrder=x|pushWinsAfterClose=closed|closeWinsTryPush=closed|closeWinsPush=closed|closeWinsPushContinuationCount=1|closeWinsTake=closed|repeatedCloseOutcome=sealed|repeatedCloseOwnerContinuationCount=1|repeatedCloseExtraRouteItems=0|repeatedCancelOwnerContinuationCount=1|repeatedCancelExtraWakeItems=0|ownerStopParked=yes|ownerStopOutcome=closed|ownerStopContinuationCount=1
```

**Why.** Binds cancellation before admission enqueueing nothing and running no continuation, owner-stop settlement
`.closed` on the owner lane, capability-less executor-token refusal before parking with no stale arm, one producer
continuation per released permit without duplicate wakes, and deterministic push/close ordering arms.

**Limits.** The stop arm uses the public executor stop; no scheduler race or elapsed-time claim is asserted.

## SJ5 — Unsupported shapes and preserved fallback controls

**Actor.** A public caller using fresh runtime primitives on one thread, plus one blocking-pool worker for its
public control.

**Boundary.** `StreamJob.new` capacity refusals, `push` `.busy`, `attachOwner` refusals, and same-run affirmative
controls over `Runtime.StreamMailbox`, `Task.Sync.Channel`, `Runtime.BlockingPool` and `LaneHandoff.Mpsc`; the
observation is the single `record:streamjob|case=SJ5|...` line.

**Given.** Fresh queues and fallback objects; a latch for the blocking-pool job; no socket, network or external
service.

**When.** Refuse `new 0` and `new 18446744073709551616` with typed `IO.Error.userError`; fill a capacity-1 queue,
park one producer, step a second full `push` and observe `.busy` with no delivery item, then settle and observe the
first producer admitting without the second payload ever enqueued; refuse missing and duplicate strict owner
attaches; drive `StreamMailbox.new 1` submit/full/take/complete/settle/cancel; drive `Channel.new 1`
send/recv/close/send/recv; submit one job to `BlockingPool.new 1` and shut down; drive `Mpsc.new 1 1`
offer/full/take/settle/destroy.

**Then.** Exactly one `record:streamjob|case=SJ5|` line:

```
record:streamjob|case=SJ5|capacityZeroTypedRefusal=yes|capacityOverflowTypedRefusal=yes|busyPushOutcome=busy|busyPushContinuationCount=1|busyNoDeliveryItems=0|firstProducerOutcome=pushed|firstProducerContinuationCount=1|busyTakeOrder=b|missingOwnerRefused=yes|duplicateOwnerRefused=yes|mailboxSubmit=submitted|mailboxFull=full|mailboxTakeOrder=a|mailboxPostCancel=closed|channelSend=sent|channelRecv=a|channelClosedSend=closed|channelClosedRecv=closed|poolRan=yes|mpscOfferA=accepted|mpscOfferB=full|mpscTakeOrder=a
```

**Why.** Binds the typed unsupported-shape refusals and affirmative same-run controls that the existing fallback
primitives keep their behavior unchanged.

**Limits.** The fallback controls are same-run affirmative controls, not pre-fix failure observations; the pool arm
uses one worker thread and waits on a public latch for the submitted job.

## SJ6 — No-leak/no-loss deterministic ownership stress

**Actor.** A public caller using `StreamJob` with a temporary external-class probe payload, plus one gated off-lane
`IO.asTask` producer for the foreign arm.

**Boundary.** `StreamJob.new`, borrowed `tryPush`, `push`, `takeBatch`, `settle`, `cancel`, `destroy`; temporary
probe payload externs (tag, reference count, finalizer count) compiled into the temporary driver; the observation is
the single `record:streamjob|case=SJ6|...` line.

**Given.** A temporary C probe payload class whose finalizer increments an atomic count and whose external data
holds a tag; fresh queues of capacity 1 and 4; public latches, `Task.Join`/`Task.Cancel` contexts.

**When.** With a reset finalizer count, accept one borrowed payload into a capacity-1 queue and record its reference
count before/after and finalizer count, refuse a borrowed payload while full and record the same, take the queued
payload and observe the drop count; reset and drive 32 unique ids through a capacity-4 bounded borrowed
`tryPush`/`takeBatch`/`settle` script (reusing the payload across full retries), recording capacity-bound checks,
FIFO sequence and finalizer count; reset and fill capacity 4, run a gated off-lane producer whose blocking `push`
parks, drain and settle, fire the retry, and observe carried payloads and finalizer count; reset and cancel a queue
with four queued payloads, repeat destroy/cancel and release the queue value; reset and destroy a queue with two
queued payloads and release the queue value.

**Then.** Exactly one `record:streamjob|case=SJ6|` line:

```
record:streamjob|case=SJ6|borrowedAcceptedOutcome=pushed|borrowedRcBefore=1|borrowedRcAfter=2|finalizedAfterAccepted=0|borrowedRefusedOutcome=full|refusedRcBefore=1|refusedRcAfter=1|finalizedAfterRefused=1|borrowedTakeTags=0|finalizedAfterTake=2|stressCount=32|stressFifoExactOnce=yes|stressMaxOutstanding=4|stressCapRespected=yes|stressInflightFinal=0|stressFinalized=32|foreignParked=yes|foreignProducerOutcome=pushed|foreignProducerContinuationCount=1|foreignFirstOrder=0,1,2,3|foreignSecondOrder=4|foreignFinalized=5|cancelBeforeDrop=0|cancelAfterCancel=4|cancelRepeatDelta=0|cancelFinalizerDelta=0|destroyBeforeDrop=0|destroyAfterDestroy=2|destroyFinalizerDelta=0
```

**Why.** Binds borrowed acceptance retaining once with multi-threaded marking, refusals touching neither retain nor
drop, FIFO no-loss/no-duplicate drain returning in-flight to zero while never exceeding capacity, and
cancel/destroy/shell-finalizer releasing residual payloads exactly once.

**Limits.** The probe is a temporary object compiled into the scratch driver; the production archive has no probe
symbol. Finalizer counts are reference-count driven in the same process; no live clock, network or external system
is used.

## SJ7 — Join-free owner park/wake, strict route and deterministic call counts

**Actor.** A public caller using `StreamJob` operations directly on the main test thread with a synthetic
`Task.Ctx.unbound` context and a public `Task.Cancel.new` token, plus a fresh-process positive-control arm using
public `Task.Join.new`, `Task.Join.onReady`, `Task.Join.resolveFirst` and `Task.Cancel.watch`. The measured
no-stop arm creates no `Task.Join` cell of its own.

**Boundary.** `StreamJob.new`, `StreamJob.attachOwner` with a strict `LaneHandoff.WakeTarget.owner` sink route,
`StreamJob.awaitOwner` (`Task.Async.step`), `StreamJob.tryPush`, `Task.Ctx.unbound`, `Task.Cancel.new` and
`Task.Item.fireWith`; the observation is the single `record:streamjob|case=SJ7|...` line combined with callgrind
function-call counts collected by the shell fixture in fresh processes for the same bytes. No private field, ring
or waiter state is read.

**Given.** A fresh capacity-2 `StreamJob String` with a strict counting sink route and a route log; a synthetic
unbound owner context whose continuation records the outcome and count; a separate fresh process whose
positive-control arm creates public `Task.Join` and `Task.Cancel` cells.

**When.** Attach the strict sink route; park `awaitOwner` and observe the continuation has not run; `tryPush`
`"p"` and observe its accepted outcome and route push count; fire the route wake item and its delivered retry and
observe the owner continuation; `tryPush` `"p2"` with no parked owner waiter and observe the route push delta.
In the fresh positive-control process, create a `Task.Join` cell, register an `onReady` continuation, register a
direct `Task.Cancel.watch`, resolve the cell with `Join.resolveFirst` and fire the delivered continuation.

**Then.** Exactly one `record:streamjob|case=SJ7|...` line with the public fields in order
`ownerAttach=yes`, `ownerPushOutcome=pushed`, `ownerWakeParked=yes`, `ownerWakePushes=1`, `ownerWakeReady=work`,
`ownerContinuationCount=1`, `fallbackCalls=0`, `noWaiterPushOutcome=pushed`, `noWaiterWakeDelta=0`, followed by
the no-stop callgrind counts `joinNew=0`, `joinOnReady=0`, `joinResolveFirst=0`, `cancelWatch=1`, and the four
positive-control counts `controlJoinNew`, `controlJoinOnReady`, `controlJoinResolveFirst`, `controlCancelWatch`,
each a decimal value `>= 1`. For example, a positive-control run where each detector sees one call (and the two
watch registrations) renders:

```
record:streamjob|case=SJ7|ownerAttach=yes|ownerPushOutcome=pushed|ownerWakeParked=yes|ownerWakePushes=1|ownerWakeReady=work|ownerContinuationCount=1|fallbackCalls=0|noWaiterPushOutcome=pushed|noWaiterWakeDelta=0|joinNew=0|joinOnReady=0|joinResolveFirst=0|cancelWatch=1|controlJoinNew=1|controlJoinOnReady=1|controlJoinResolveFirst=1|controlCancelWatch=2
```

The positive-control fields are asserted at least one, not pinned to an exact call count, so the zero counts on
the no-stop arm are non-vacuous through the same detector.

**Why.** Binds the strict single route push and single `.work` owner continuation on accepted publication,
the absence of route push when no owner arm is outstanding, the absence of fallback calls, and the removal of
the owner-wake `Task.Join` allocation, `Join.onReady` registration, `Join.resolveFirst` resolution and second
`Task.Cancel.watch` on the no-stop owner-wake path.

**Limits.** Callgrind counts are process-wide function-call counts from fresh processes, and include setup and
teardown; symbols are matched by exact callgrind function name and validated by the same-run positive control.
The retained stop-cap `idCell : Task.Join Nat` handshake is deliberately outside this no-stop arm and is covered
by existing SJ2/SJ4 reruns. No timing, threshold, ratio, concurrency-race or lock-free claim is made.

## Base observation (new surface)

**Reachability.** `new surface` at base `edc92e5d20eb927b45a1247c6b07ac4ce715be4e`.

The intended public boundary (`LeanIn.Runtime.StreamJob`, its operations and its `PushOutcome`/`OwnerReady` types)
is genuinely absent under any name at that base. `tests/stream-job-queue-contract.sh BASE` runs on the tree
selected by `LEANIN_ROOT` (an isolated archive of the base revision, never the working tree) and observes it with
two separately named roles on each of two detectors:

- **Absence evidence (compile probe).** A temporary probe imports `LeanIn` and `#check`s each of
  `LeanIn.Runtime.StreamJob`, `StreamJob.new`, `StreamJob.attachOwner`, `StreamJob.tryPush`, `StreamJob.push`,
  `StreamJob.awaitOwner`, `StreamJob.takeBatch`, `StreamJob.settle`, `StreamJob.close`, `StreamJob.cancel`,
  `StreamJob.destroy`, `StreamJob.PushOutcome` and `StreamJob.OwnerReady`. The compile fails with an unknown
  identifier/constant diagnostic naming every one of those names.
- **Absence evidence (declaration search).** An exact word-bounded literal search over the base `LeanIn/` and `c/`
  source for `LeanIn.Runtime.StreamJob`, `StreamJob.tryPush`, `StreamJob.awaitOwner`, `StreamJob.takeBatch`,
  `StreamJob.settle` and `np_stream_job_` finds zero hits.
- **Detector-validity control (compile probe).** The same probe path, compiler invocation and import resolves
  existing public declarations with exit `0`: `LeanIn.Runtime.StreamMailbox`,
  `LeanIn.Runtime.StreamMailbox.trySubmit`, `LeanIn.Runtime.LaneHandoff.Mpsc.new`,
  `LeanIn.Runtime.LaneHandoff.SpscRing.new`, `LeanIn.Runtime.ParkedLane.Home.new` and
  `LeanIn.Task.Sync.Channel.new`.
- **Detector-validity control (declaration search).** The same word-bounded literal search over base `LeanIn/` and
  `c/` finds positive hits for `def trySubmit`, `def tryOffer`, `def awaitOwner`, `def takeDataBatch` and
  `namespace ParkedLane`.
- **Equivalent exposure check.** `StreamMailbox` has the bounded ring and strict owner wake but a per-job
  `Task.Slot`/`Ticket`/outstanding list and wake-all waiter lists rather than ticketless accepted-but-unsettled
  capacity accounting and single-waiter owner outcome; `LaneHandoff.Mpsc`/`SpscRing` have the native bounded rings
  and strict owner wake/batch take but no ticketless capacity/settle owner API; `ParkedLane.Home` uses
  `Task.Sync.Channel` plus a per-offer ticket; `BlockingPool` is a worker-thread pool. A same-detector literal
  search confirms these alternative surfaces are present at the base, and none exposes the intended `StreamJob`
  boundary or semantics under another name.

`BASE` prints the single record line:

```
record:streamjobbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|controlCompile=resolved|controlSource=present
```

and writes the named role observations to stderr. It exits `0` only when both absence fields are `yes` and both
controls hold; a missing compiler, build, detector, control or alternative surface is a setup error (`2`); an
observed present surface exits `1`. BASE is a base-observation mode, not a scenario `Then`; it never fabricates an
assertion red.

## MEASURE — paired observation records

`MEASURE` runs fixed-iteration arms in fresh processes for `StreamJob` (`tryPush`/`takeBatch`/`settle`),
`StreamMailbox` (`trySubmit`/`takeBatch`/`settle`) and raw `LaneHandoff.Mpsc`
(`tryOffer`/`takeDataBatch`/`settleInFlight`), each in a non-parking arm (64 items through a capacity-8 ring in
batches of 8) and a bounded-park arm (64 producer parks/wakes on a capacity-1 queue). Each arm emits one
`record:streamjobmeasure|...` line with iteration/item counts, callgrind `instructions`, link-wrapped
`allocs` (`malloc`/`calloc`/`realloc` calls) and `pthreadLocks` (`pthread_mutex_lock` calls), `strace -c`
`syscalls` total, public producer retry continuations, owner wake pushes, fallback calls, commit, working-tree
dirtiness, command, host, load average, levels and limits. No threshold, ratio or timing claim is asserted; the
invocation exits `0` when every paired record is produced and `2` when a measurement tool (`valgrind`, `strace` or
`git`) is unavailable or any run fails.

**Observed paired records (2026-12-22).** The six arms observed with commit
`edc92e5d20eb927b45a1247c6b07ac4ce715be4e` and a dirty working tree (`dirty=yes` on every record),
host `guanyin`, load `13.09,9.55,7.41`, command
`nix_develop_-c_bash_tests/stream-job-queue-contract.sh_MEASURE`, 64 items per arm:

| arm | instructions | allocs | syscalls | pthreadLocks | producerWakeRetries | ownerWakePushes | fallbackCalls |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `streamjob-nopark` | 168973435 | 0 | 211 | 96 | 0 | 0 | 0 |
| `streamjob-park` | 170936491 | 132 | 212 | 1473 | 64 | 0 | 0 |
| `streammailbox-nopark` | 169265725 | 64 | 211 | 160 | 0 | 0 | 0 |
| `streammailbox-park` | 171496344 | 196 | 212 | 1601 | 64 | 0 | 0 |
| `mpsc-nopark` | 168947315 | 0 | 211 | 96 | 0 | 0 | 0 |
| `mpsc-park` | 170924442 | 132 | 212 | 1345 | 64 | 0 | 0 |

These are single paired observations on the dirty tree above, not thresholds or ratios and not a performance
claim.

**Limits.** Callgrind totals cover the whole process lifetime including harness setup and cleanup; the link-time
allocation wrapper counts only calls routed through the linked objects (allocations internal to libc are not
counted); `pthreadLocks` counts process-wide wrapped `pthread_mutex_lock` calls, not only coordinator mutex
acquisitions; the arms do not park an owner waiter, so `ownerWakePushes` is `0` and wake evidence is the public
`producerWakeRetries` count; the records are paired observations with the stated environment, not a performance
guarantee.

## Base observation (`SJ7` — red)

**Reachability.** `red` at base `07efc11c34d0b58a8ae90d50e45141516629be51`.

The public `StreamJob` boundary exists at the base revision, and `SJ7` drives it directly. Running the same
three contract files against an isolated `07efc11` archive with
`nix develop -c bash tests/stream-job-queue-contract.sh SJ7` reaches the scenario's own count assertion and exits
`1` with:

```
record:streamjob|case=SJ7|ownerAttach=yes|ownerPushOutcome=pushed|ownerWakeParked=yes|ownerWakePushes=1|ownerWakeReady=work|ownerContinuationCount=1|fallbackCalls=0|noWaiterPushOutcome=pushed|noWaiterWakeDelta=0|joinNew=1|joinOnReady=1|joinResolveFirst=1|cancelWatch=2|controlJoinNew=1|controlJoinOnReady=1|controlJoinResolveFirst=1|controlCancelWatch=2
SJ7 Then failed: joinNew=1, expected 0
```

The base no-stop owner park/wake arm allocates `Task.Join.new` and `Task.Join.onReady`, resolves through
`Task.Join.resolveFirst`, and registers the second cancellation watch through `Join.onReady`, so its record
fails the `joinNew=0`, `joinOnReady=0`, `joinResolveFirst=0` and `cancelWatch=1` fields. The public fields and the
positive-control counts in the same base record hold; the failure is the scenario's own `Then` on the no-stop
call counts, not a setup, compile, link or hang failure. No cut or reconstruction is staged.

## Non-claims and fallback boundary

No formal refinement, weak-memory, linearizability, progress/fairness or throughput proof is claimed, and the C
coordinator is not verified. Simultaneous parked producers and multiple concurrent owner waiters return `.busy`;
missing/duplicate strict owner routes, ownerless owner await, capacities `0` and above `UInt64.max` are refused with
typed outcomes/errors. Per-job completion tickets, arbitrary multi-consumer handoff and an ownerless or thread-pool
shape keep `StreamMailbox`, `Task.Sync.Channel`, `BlockingPool` and `LaneHandoff.Mpsc` as the explicit fallback;
their behavior is unchanged and the fallback controls above observe it same-run.
