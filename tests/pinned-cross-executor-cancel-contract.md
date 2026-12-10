# The pinned cross-executor cancellation boundary

This contract pins the public cancellation surface across two distinct executors: a foreign direct
`Pinned.cancel` is refused, and a cross-executor `Pinned.cancelShared` request is admitted, settles its target
once, is a no-op when repeated, and is refused after the target's route has stopped. A second scenario pins the
one shape the request surface licenses for an owner-side waiter: exactly one `Pinned.await` waiter on the target
owner's executor resumes there after a foreign request settles its child. A third scenario isolates the ordinary
`Pinned.await` admission guard: the owner's await on a completed child returns its value, while a same-number
caller from the other executor is refused.

Every scenario acts at the public pinned group route `Runtime.serveGroupCarriers`. The consumer never reads a
private route, a queue internal, or a test-only hook: the two executors are built with the public
`Sched.Executor.newMetered`, the handles travel through the program's own cells, the request surface is
`Pinned.cancel` / `Pinned.cancelShared` / `Pinned.detach` / `Pinned.await`, and the observations are the public
`Sched.Executor.snapshot` (`pinnedTaken`, `pinned`, `pinnedBroadcasts`, `parked`), `Sched.Executor.isStopping`,
`Sched.Executor.metrics`, the public `Sched.Executor.OwnerToken.same`, and the detached outcome the handler
observes.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/pinned-cross-executor-cancel-contract.sh PCX1
nix develop -c bash tests/pinned-cross-executor-cancel-contract.sh PCX2
nix develop -c bash tests/pinned-cross-executor-cancel-contract.sh PCX3
```

Exit status: `0` the selected scenario's `Then` and its staged prerequisites hold; `1` the selected scenario's
own `Then` does not hold; `2` a setup error before the assertion (the library or the temporary caller did not
build or link, the routes did not start or return, a local client did not run, a record is missing, repeated or
malformed, or a staged public state — worker identities, executor separation, route return, carrier stop, the
owner await's control value, or the lane detector's control reading — is not the one the fixture set up). A
build, link, staging or bounds failure is never the scenario's red.

The fixture compiles a temporary Lean caller from the heredoc in the shell script and links it against this
checkout's objects, the same way `tests/pinned-api-contract.sh` does; it builds the fixture's `controls` target
incrementally before linking, so the module objects, the linked `.c.o.export` set and the link response are the
ones this tree's source produces rather than a `.lake/build` left from another revision. That target is what
refreshes the executable link inputs on a warm checkout, where a module build alone can leave `.c.o.export` files
and `controls.rsp` predating the current source and so link stale objects. No source file is edited, no
`LeanIn/Test/Control.lean` mode is added, and the local loopback client is the only peer: no remote service,
language model, live clock or test-only injection hook participates. The peer only connects and reads to the
server's close; all ordering comes from in-memory gates, the fake clocks and public executor readings.

## Records

One record line per run, printed by the caller after both routes have returned:

```
pcx|scenario=PCX1|targetOwnerWorker=<n>|requestWorker=<n>|separateExecutors=<0|1>|foreignCancelResult=<ok|error>|foreignCancelText=<text|->|controlCancelResult=<ok|error>|controlChildOutcome=<ok|error>|controlChildErrorText=<text|->|controlCancelReasonText=<text>|controlLaneBefore=<n>|controlLanePending=<n>|controlLaneDrained=<n>|firstCancelResult=<ok|error>|firstCancelText=<text|->|childOutcome=<ok|error>|childErrorText=<text|->|firstCancelReasonText=<text>|firstOwnerTakenBefore=<n>|firstOwnerTakenAfter=<n>|firstBroadcastBefore=<n>|firstBroadcastAfter=<n>|secondCancelResult=<ok|error>|secondCancelText=<text|->|secondChildOutcome=<ok|error>|secondChildErrorText=<text|->|secondCancelReasonText=<text>|duplicateResult=<ok|error>|duplicateQueueBefore=<n>|duplicateQueueAfter=<n>|finalizerCount=<n>|detachedSettlementCount=<n>|staleResult=<ok|error>|staleQueueBefore=<n>|staleQueueAfter=<n>|aRouteOutcome=<ok|error:text>|bRouteOutcome=<ok|error:text>|aRouteReturned=<0|1>|aStopping=<0|1>|done=1
```

```
pcx|scenario=PCX2|targetOwnerTid=<n>|awaitContinuationTid=<n>|targetOwnerWorker=<n>|awaitContinuationWorker=<n>|requestWorker=<n>|separateExecutors=<0|1>|firstCancelResult=<ok|error>|firstCancelText=<text|->|observerBarrierParked=<n>|observerBarrierHeld=<n>|observerBarrierLane=<n>|beforeWake=<n>|afterWake=<n>|finalizerCount=<n>|detachCount=<n>|aRouteOutcome=<ok|error:text>|bRouteOutcome=<ok|error:text>|aStopping=<0|1>|done=1
```

```
pcx|scenario=PCX3|targetOwnerWorker=<n>|requestWorker=<n>|separateExecutors=<0|1>|ownerAwaitResult=<ok|error>|ownerAwaitValue=<n>|foreignAwaitResult=<ok|error>|foreignAwaitKind=<userError|otherError|->|foreignAwaitText=<text|->|aRouteOutcome=<ok|error:text>|bRouteOutcome=<ok|error:text>|done=1
```

The shell requires exactly one complete record for the selected scenario, with exactly the fields above in that
order, each once. A missing, repeated, extra, reordered or empty field is a setup error. `observerBarrierParked`,
`observerBarrierHeld` and `observerBarrierLane` are the requester's public `Snapshot` read at the PCX2 barrier;
the shell requires `1`, `0` and `0`, and any other value is a setup error because the barrier's premise was not
reached. `ownerAwaitResult` and `ownerAwaitValue` are the owner's own control `Pinned.await` on the completed
child and the value it returned; the shell requires `ok` and `42` as staged prerequisites for PCX3.
`controlLaneBefore`, `controlLanePending` and `controlLaneDrained` are A's public `Snapshot.pinned`
worker-`0` lane length at the control request's boundaries; the shell requires `0`, `1` and `0` as staged
prerequisites, because a lane detector that never saw a queued item cannot support the duplicate and stale
queue-absence claims. `duplicateQueueBefore`/`duplicateQueueAfter` and
`staleQueueBefore`/`staleQueueAfter` are that same detector read as absolute lane lengths at the held-carrier
and stopped-route boundaries. Worker identities are
read by equality against the metered executor's per-carrier thread ids, never by using a thread id as an index.
A text field is folded to one line by the caller, so a `|` in a reason cannot split a record.

## PCX1 — a cross-executor cancellation request and a refused foreign cancel

**Actor.** A downstream Lean consumer. It connects one real local loopback client to a group route served by
executor A and one to a group route served by executor B; the A handler owns the cancellation targets and the B
handler is the requester.

**Boundary.** Two distinct public `Runtime.serveGroupCarriers` routes, each on an executor with exactly one
carrier numbered `0`. A accepts `count? = some 1` target connection; B accepts `count? = some 1` requester
connection. The requester invokes the public `Pinned.cancel`, `Pinned.cancelShared` and `Pinned.detach`; the
owner publishes `PinnedTask` handles through the caller's own in-process cells. Both routes are separate
executor instances: their `OwnerToken` values compare unequal (`OwnerToken.same = false`).

**Given.** On A, the accepted handler spawns and publishes four handles: a *completed* target (`Pinned.spawn
(pure ())`, no finalizer) used only for the foreign direct-cancel refusal; a *control* target (`Pinned.sleep` on
a never-firing fake clock, no finalizer) whose arm signals the caller, used only for the lane detector's positive
control; a *first pending* target (`Pinned.sleep` on the same never-firing pattern, no finalizer) used for the
measured foreign wake and detached error; and a *second pending* target (`Pinned.finally` over the same
never-firing sleep, with a finalizer that increments a counter once) used for the second request, the counts and
the terminal duplicate. The handler then parks in a public `PinnedConn.awaitLeaf`, and it parks in a second one
after the control's drain. The caller waits for A's parked, empty-lane state — which drains the children's first
steps — and for the control target's arm signal before B acts, so the completed target is settled when the
foreign direct cancel arrives and the control request meets a still-pending target; all three sleeping timers
are never armed to fire, so they stay pending. The handler's parked state is confirmed through A's public
snapshot (`parked = 1`, worker `0`'s pinned lane empty) before B acts. B's requester is on B worker `0`; A's
owner is also worker `0`, and the routes are separate executor instances. B issues no request until the
control completes. PCX1 has no target-side `Pinned.await`.

**When.** In order:

1. **Lane-detector positive control.** The caller fires A's saved `awaitLeaf` completion. The resumed step then
   enters `ownerIO pc (Event.signal controlHoldStarted; Event.wait controlHoldRelease)`, holding A's only carrier
   synchronously inside a public owner callback. The caller waits for `controlHoldStarted` and records A's
   worker-`0` lane length (`controlLaneBefore = 0`), then releases B to issue exactly one `Pinned.cancelShared`
   for the armed control target. B records its `.ok`, signals `controlQueued` only after the call returns, and
   blocks on a caller gate without awaiting detach; the caller samples the lane again
   (`controlLanePending = 1`) while A is still held, so the request's item cannot be consumed between enqueue
   and sample. The caller then releases A and B. B awaits the public `Pinned.detach` of the control target and
   binds its error to the control request's supplied reason. After detach completes and A parks again, the
   caller records the lane (`controlLaneDrained = 0`).
2. B invokes `Pinned.cancel` on the *completed* A handle, a foreign caller whose worker number equals the target
   owner's, and records whether the pinned call failed through its error channel. The caller then waits for A's
   parked, empty-lane state — draining any item an unfixed foreign call may have queued — and releases B.
3. B samples A's `Snapshot.pinnedTaken[0]` and `pinnedBroadcasts`, invokes exactly one `Pinned.cancelShared` on
   the first pending target with a supplied `IO.Error`, awaits the public `Pinned.detach` outcome, and samples
   the two fields again.
4. B invokes one `Pinned.cancelShared` on the second pending target with a different supplied error and awaits
   its public `Pinned.detach` outcome. The caller then fires A's second saved `awaitLeaf` completion; the
   resumed step holds A's only carrier in a second `ownerIO` callback. While it is held the caller samples the
   lane (`duplicateQueueBefore = 0`), releases B to issue one terminal duplicate `cancelShared` with a third
   error, waits for B to record the public `.ok` and block again, and samples the lane again
   (`duplicateQueueAfter = 0`), so a transient duplicate enqueue could not be consumed between the samples. Only
   then does the caller release A and B, and the finalizer and detached-settlement counts are read after that
   drain.
5. The caller awaits the public `serveGroupCarriers` return (which stops and joins A's carriers); only then B
   issues one `cancelShared` with a stale target handle and samples A's lane length on either side of that call,
   after confirming route return and `isStopping = true`. No carrier is left to consume an incorrectly enqueued
   stale item, so the stopped-route sample cannot hide one either.

The close-before-stop order is the source-backed one: `PinnedConn.serve` closes a connection after its body
(`LeanIn/Runtime/Net.lean:1093-1103`), `serveGroupListener` joins its registered bodies before closing the
listener (`:1433-1443`), and `waitCarriers` stops and joins the carriers only after the program completes
(`:1005-1042`). The scenario therefore releases the handler, awaits the public route return, and records A's
`isStopping` reading at the stale request, so `aStopping = 1` is a stopped-carrier state read after the stop, not
a guess.

**Then.** Parse one structured result and assert, in this order:

- *Control prerequisite (setup, not this scenario's red):* `controlCancelResult = ok`,
  `controlChildOutcome = error`, `controlChildErrorText = controlCancelReasonText`, and the same
  `Snapshot.pinned` lane reading is `controlLaneBefore = 0`, `controlLanePending = 1`,
  `controlLaneDrained = 0`. These show the detector sees a queued item in this run; a mismatch is a setup error
  (exit `2`), never the scenario's own red. The `pinnedTaken` and `pinnedBroadcasts` readings are different
  detectors and are not this control.
- `foreignCancelResult = error`: the same-number foreign caller's direct `Pinned.cancel` is refused. This is the
  scenario's own `Then` and its sole expected pre-fix failure.
- `separateExecutors = 1`, `targetOwnerWorker = 0`, `requestWorker = 0`: the two routes are distinct executor
  instances and both steps are worker `0`, so the refusal is an executor-identity refusal and not a worker-index
  one.
- `firstCancelResult = ok`: the request was admitted (`.ok` means admitted/enqueued or already terminal, never
  settled).
- `childOutcome = error` and `childErrorText = firstCancelReasonText`: the public `Pinned.detach` observed the
  supplied cancellation error, not another error and not a value.
- `firstOwnerTakenAfter - firstOwnerTakenBefore = 1`: exactly one cancellation item was taken from the target
  owner's pinned lane around the request, with no other A target work staged in the interval.
- `firstBroadcastAfter - firstBroadcastBefore = 1`: the request's foreign enqueue into a parked owner's lane
  broadcast exactly once.
- `secondCancelResult = ok`: the second pending target's cross-executor request was admitted.
- `secondChildOutcome = error` and `secondChildErrorText = secondCancelReasonText`: the requester's public
  `Pinned.detach` of the second target observed that request's own supplied cancellation error.
- `duplicateResult = ok`, `duplicateQueueBefore = 0` and `duplicateQueueAfter = 0`: a terminal duplicate on the
  second target preserves the first request's terminal outcome and enqueues nothing. Both samples are taken
  while A's only carrier is held, so an enqueue could not be consumed between them.
- `finalizerCount = 1` and `detachedSettlementCount = 1`: the finalizer registered on the second pending target
  ran exactly once and the requester observed exactly one detached settlement of that target.
- `staleResult = error`, `staleQueueBefore = 0` and `staleQueueAfter = 0`: after the route returned and the
  carriers stopped, the stale-handle request is refused and enqueues nothing. No carrier is left to consume a
  transient item, so the stopped-route sample cannot hide one.

`finalizerCount` is the finalizer registered on the second pending target, which runs once when that target's
request settles it; `detachedSettlementCount` counts only the requester's detach of that target. The completed
target, the control target and the first pending target carry no finalizer, which is what makes the
exactly-one take delta measure an interval containing only the first request's own lane item. The C1 foreign
direct-cancel check is isolated on the completed target and shares no finalizer or cancellation sequence with
the request content.

**Expected own-Then failure.** On the unchanged item base (`Pinned.cancel`'s guard compares only worker
numbers, `LeanIn/Runtime/Net.lean:580-595`), the foreign caller's worker `0` equals both the requester
connection's owner and the completed target's owner, so the call returns normally and `foreignCancelResult` is
`ok`. The composite record's first `Then` assertion, `foreignCancelResult = error`, therefore fails. The
lane-detector control runs before that assertion and passes on the base, because `cancelShared` and the public
snapshot are already present there: it is a prerequisite, so the observed red is the foreign assertion itself
rather than a control mismatch. The target is already completed before the request, so the observation is
isolated from a cancellation race. The remaining fields are content of the same composite `Then`; the decision
record does not claim they fail on the base, and this contract does not either.

## PCX2 — exactly one owner waiter resumes on its executor after a foreign settlement

**Actor.** The same downstream Lean consumer: an owner handler on executor A and a foreign requester handler on
executor B, with real local loopback clients.

**Boundary.** Two distinct public `Runtime.serveGroupCarriers` routes on one-carrier executors numbered `0`. A
accepts `count? = some 2`: the first accepted body is the target waiter handler, the second is a separate
recovery-control `PinnedConn`. B accepts `count? = some 1` and invokes the public `Pinned.cancelShared`; the
target owner resumption is the public `Pinned.await` on the target child. The B-side detached observer is the
public `Pinned.detach`.

**Given.** A's target handler publishes one pending child (`Pinned.finally (Pinned.sleep fakeClock)` whose
finalizer counts once and signals) and registers exactly one public `Pinned.await` on it; the handler and the
child park. A's second connection registers one public `PinnedConn.awaitLeaf` (the recovery control) and parks.
The caller first confirms the target's child armed on A, then releases B's handle gate. B spawns its public
`Pinned.detach` observer as a child of the requester body, signals that the child is queued, and suspends on
`observerGate`. B's group route runs on one carrier and has no calling-thread driver; the target is armed but
unresolved, and neither a cancellation request nor a foreign B-queue producer exists during the host's sample.
The observer's first item is therefore the only work that can move B, and `Pinned.spawn` places it in worker
`0`'s LIFO pool, which `Snapshot.held` counts. So `parked = 1 ∧ held = 0` proves that item was consumed and the
pending `Pinned.detach` / `Join.onReady` registration step suspended. Worker `0`'s empty `pinned[0]` is only an
additional idle check there, not evidence that the child ran. Only then does the caller open `observerGate`, wait
for B's parent readiness, and only afterward release A's `awaitGate`; A's public snapshot (`parked = 1`, worker
`0`'s lane empty) confirms the owner waiter is registered before the request.

**When.** After the snapshot barrier above, B's requester body invokes exactly one `Pinned.cancelShared` inside
one step, records its `.ok`, and then blocks synchronously on a harness gate, keeping B's only worker from
running the queued Join waiter. A takes the cancellation item, runs the finalizer, settles the child's cell and
re-parks. The caller waits for the finalizer signal and for A's snapshot to show the parked, empty-lane state; it
samples A's `pinnedBroadcasts` there, and only then releases B. B's FIFO shared list runs the target-owner
waiter's callback first (the owner waiter was prepended to the cell's waiter list, and the resolution pushes it
before the detached observer) and the detached observer second; the observer signals, and the caller samples A's
`pinnedBroadcasts` again. Only after that sample does the caller fire the second accepted A connection's public
`PinnedConn.awaitLeaf` completion, which reaches `Io.Conn.deliverOnOwner` and its foreign pinned enqueue, waking A
and letting the base run drain.

**Then.** Bind `targetOwnerTid` to `awaitContinuationTid` and `targetOwnerWorker` to
`awaitContinuationWorker = 0`: the deferred owner waiter's continuation ran on the target executor's carrier
thread, not merely on another executor's worker `0`. Then `afterWake - beforeWake = 1`: the deferred waiter's
delivery was a foreign-safe owner enqueue that broadcast, before any recovery. The recovery connection is not a
second target waiter; it is only the post-sample wake that lets the run drain.

**Expected own-Then failure.** On the unchanged item base (`LeanIn/Runtime/Net.lean:565-568`), the deferred
`Pinned.await` continuation picks `env.ownerPush` because the firing context's worker number equals the
connection's owner number; `Executor.pushPinnedOwnerRaw` writes only the lane and sets no readiness bit and no
broadcast (`LeanIn/Sched/Executor.lean:540-542`). A is parked and B is held until after the sample, so the
measured wake delta is `0`, and the scenario's own final assertion fails on `afterWake - beforeWake = 1`. The
tid binding passes on the base: the same lane item is finally run on A when the post-sample recovery wakes the
carrier, which is what makes the red the counter assertion rather than a hang. A setup failure, a missing
record, a hang or a watchdog expiry is not this red.

**Limitations.** PCX2 licenses exactly one target-owner `Pinned.await` waiter and one foreign settlement. It
does not promise delivery for several owner-side waiters, for arbitrary concurrent `Pinned.await` and
`cancelShared`, or any generic `Task.Async` await behavior. The recovery connection is not a second waiter on the
target; it exists only to wake the base run after the measurement.

## PCX3 — a foreign same-number direct await is refused

**Actor.** A downstream Lean consumer. One real local loopback client connects to a group route served by
executor A, the other to a group route served by executor B. A's handler owns the public `PinnedTask` and B's
handler receives the same handle through the caller's in-process cell.

**Boundary.** Two distinct public `Runtime.serveGroupCarriers` routes, each on a one-carrier executor numbered
`0`, accepting `count? = some 1`. B invokes the public `Pinned.await` on A's handle; the owner's own
`Pinned.await` and the completion join use the public `Pinned.await`, `Pinned.detach` and `Pinned.awaitShared`.
The two routes are separate executor instances (`OwnerToken.same = false`), and both steps are worker `0`.

**Given.** A spawns one child returning `42`, joins its completion through the public
`Pinned.detach`/`Pinned.awaitShared` path, and then awaits that now-completed handle with its own
connection-owner `Pinned.await`, recording the value. Only after that success does A publish the same handle to
B through the program's own cell and return. The target's cell is settled before either await runs, so the await
under test takes the already-completed path and cannot depend on a deferred join continuation, a scheduler race
or a timing gate.

**When.** B waits for the publication, then its worker-0 handler calls public `Pinned.await` on the completed
handle inside `Pinned.handle`, recording the returned value or the caught typed error. Both routes return
normally.

**Then.** Parse one structured record and assert, in this order:

- *Setup prerequisites (exit `2`, not this scenario's red):* `separateExecutors = 1`, `targetOwnerWorker = 0`
  and `requestWorker = 0`, so the two routes are distinct executor instances and both steps are worker `0`; the
  owner control `ownerAwaitResult = ok` with `ownerAwaitValue = 42`; and both route outcomes are `ok`.
- `foreignAwaitResult = error`: the same-number foreign caller's direct `Pinned.await` is refused. This is the
  scenario's own `Then` and its sole expected pre-fix failure.
- `foreignAwaitKind = userError` and `foreignAwaitText =
  "Pinned.await: worker 0 is not the owner 0 of the connection and its child 0, or this step is on a different executor"`:
  the refusal is the defined pinned user error, and its text names the same worker values a worker-number-only
  guard would accept.

**Expected own-Then failure.** On the unchanged item base (`Pinned.await`'s guard compares only the worker
numbers, `LeanIn/Runtime/Net.lean:551-576`), B's worker `0` equals both its connection's owner and the completed
target's owner, and the target is already settled, so the call takes the value path and returns `42`.
`foreignAwaitResult` is therefore `ok`, and the scenario's first own assertion, `foreignAwaitResult = error`,
fails. The owner control and the identity prerequisites pass on the base, because the owner's await is a
same-executor, same-worker call and the two routes are distinct. A setup failure, a missing or malformed record,
a link error or a hang is not this red.

**Limitations.** PCX3 does not test pending waiter delivery. PCX2 remains the one shape that measures the
deferred continuation of an admitted owner await, and a foreign direct `Pinned.await` is not a supported route.

## Why

Owner identity is the executor and the worker together. A cancellation entry point that compares only the worker
number treats another executor's worker `0` as the owner, so a foreign caller can enqueue into a lane it does not
own; and an owner continuation whose delivery is chosen by worker number alone can be lane-only where a foreign
delivery is required, leaving a parked owner asleep. The same boundary governs the direct await: a guard that
compares only worker numbers would let another executor's worker `0` run the owner's await. These promises are
observable at the public route and public snapshot, so none of them needs a test-only route into the runtime.
