# Pinned sleep timer delivery — behaviour check

PS1 covers a winning `Pinned.sleep` timer fire. PS2 covers a cancellation that must retire a pending
`Pinned.sleep` timer. Each is selected explicitly by its own invocation. PS1 uses a dedicated thread that owns
no executor lane to invoke the fake clock's stored callback and observes delivery to the connection owner
through the public group route; it makes no claim about which thread arms or fires a real clock's deadline.
Losing settlements are outside both contracts.

Each contract's boundary is one invocation of the fixture in this directory. The fixture builds the library's
static artifact, compiles and links a standalone LeanIn application (its source is the fixture's own heredoc,
the shape `tests/pinned-lane-contract.sh` uses), and starts the public group route on two carriers. PS1 runs a
loopback client as the only peer; the application reports the target measurement after the fake callback
returns, and only if the fixture's broadcast assertion holds does it let the application wait for the
owner-continuation event. The fixture then checks the owner's worker and pinned-lane take from the final
record.

```bash
nix develop -c bash tests/pinned-sleep-contract.sh PS1
```

The application enters through `Runtime.serveGroupCarriers` with `forceHandoff = true`, so worker 0 accepts the
connection and owns its body. The body spawns an owner child; the child's first step can run only after the
body's own step has returned, and it acknowledges the stored sleep registration. A thread created with
`IO.asTask` at `Task.Priority.dedicated` waits on that acknowledgement before invoking the stored callback
exactly once.

**Limits.** The handler never reads from the connection, so no socket payload can complete in the measured
window; the client holds the connection without sending. The fake clock's `now` is `0`, its `sleep` is inert,
and its `scheduleCancel` stores the fire and the cancellation token without arming a `Pinned.sleep` timer.
`IO.sleep`, the host watchdog and socket bounds are harness setup and cleanup only: they never fire the stored
callback and never decide an assertion. The group route is started with one connection
(`serveGroupCarriers … (some 1)`); PS1 makes no observation of whether the owner is in a native poll or an
`Executor` park during the target window, and it reads no poll count or elapsed time. If the target delta is
one, the fixture lets the application wait on an event signalled by the actual owner continuation, take the
final snapshot, and release the continuation to finish. The host watchdog may bound an incomplete
invocation, but it does not decide an assertion.

## Actor and boundary

**Actor.** A standalone LeanIn application caller using the public pinned and group APIs:
`Runtime.serveGroupCarriers`, `Runtime.PinnedConn.acceptedLoopId?`, `Runtime.PinnedConn.awaitLeaf`,
`Runtime.Pinned.spawn`, `Runtime.Pinned.sleep`, `Runtime.Pinned.handle`, `Sched.Executor.newMetered`,
`Sched.Executor.snapshot`, `Sched.Executor.park`, `Sched.Executor.pushPinnedRaw`, `Sched.Executor.takeFor`,
`Sched.Executor.metrics`, `LeanIn.Task.Item`, `LeanIn.Task.Cancel` and `LeanIn.Task.Join`'s public shape
through `Runtime`. A loopback client is the peer.

**Boundary.** One invocation of `nix develop -c bash tests/pinned-sleep-contract.sh PS1`. The application crosses
the public `Runtime.serveGroupCarriers` local-loopback boundary; it never inspects a timer queue, an internal
route, or an executor lane's private step.

**Given.** One fresh metered executor with three workers and two carriers; one fresh `Runtime.Hooks.new`; one
connection accepted through the group route, owned by worker 0; one fake `Runtime.Clock` whose `now` is `0`,
whose `sleep` is inert, and whose `scheduleCancel` stores the fire and the cancellation token without arming a
`Pinned.sleep` timer; one lane-0 probe parked in `Sched.Executor.park`; and worker 2 started as no carrier, so
its lane is a control lane only.

**When.** The owner body spawns an owner child and yields on `Pinned.sleep`. The child's first step, which can
only run after that yield, records its own thread and acknowledges the stored fire. Then the dedicated timer
thread invokes the stored fire exactly once.

**Then.** The target-window pinned broadcast delta is one, the worker-0 pinned take count rises by one, and the
sleep continuation resumes on the connection owner: the record binds `fireTid != ownerTid`, `ownerWorker = 0`,
`resumeWorker = ownerWorker`, `resumeTid = metric0Tid`, `broadcastDelta = 1` and `pinnedTakeDelta = 1`. The
fire ran exactly once.

**Why.** The stored fake callback is invoked off the owner's carrier. PS1 requires its delivery to be visible
as the foreign pinned broadcast, the owner's pinned lane take, and the owner's resumption; it does not observe
a native-poll exit or claim which thread a real clock would use to fire its deadline.

## The affirmative control

Before the target window, the same invocation stages a lane-2 waiter (worker 2 owns no carrier) and performs a
known foreign pinned push with `Sched.Executor.pushPinnedRaw` to that lane. The reading is the same
`Sched.Executor.Snapshot.pinnedBroadcasts` field the target uses: it must rise by exactly one while that waiter
is parked. The lane is then drained with `Sched.Executor.takeFor` and the waiter released. Only after that is
the lane-0 probe re-staged and the target baseline read, so a zero target delta cannot be a counter that cannot
move. The control is a staging condition: if it does not hold, the invocation exits 2 rather than reporting an
assertion.

## Records

The application prints a ready line, a target measurement, and an owner-resumption record; every numeric field
is decimal.

```
ps|ready=127.0.0.1:<port>
ps|target=PS1|acceptedLoop=<tid>|ownerTid=<tid>|ownerWorker=<w>|ackTid=<tid>|ackWorker=<w>|ackAfterArm=<0|1>|controlBefore=<n>|controlAfter=<n>|controlDelta=<n>|controlParked=<n>|probeRecorded=<0|1>|parkedAtTarget=<n>|lane0Before=<n>|taken0Before=<n>|beforeTarget=<n>|afterTarget=<n>|broadcastDelta=<n>|fireTid=<tid>|fireWorker=<w|none>|fireCount=<n>|cancelSet=<0|1>|scheduleCalls=<n>|metric0Tid=<tid>|metric1Tid=<tid>|done=1
ps|scenario=PS1|taken0After=<n>|pinnedTakeDelta=<n>|resumeTid=<tid>|resumeWorker=<w|none>|outcome=<ok|error>|done=1
client|mode=hold|sentHex=|sentLen=0|replyHex=<hex>|replyLen=<n>|eof=<0|1>
```

`beforeTarget`/`afterTarget` are readings of `Sched.Executor.Snapshot.pinnedBroadcasts` taken just before the
stored callback is released and after it returns, respectively. The affirmative control uses the same field
and runs first. `taken0Before` comes from the staged lane-0 probe; `taken0After` comes from the final snapshot
taken after the owner continuation signals its event and before that continuation is released to finish.
Worker indices are looked up by matching against the metered executor's worker-ordered thread IDs; a thread
ID is never used as an index. `fireWorker` is `none` when the fire thread is not one of the carriers.

## PS1 — a foreign sleep fire settles on the connection owner

The target measurement is asserted first:

```
afterTarget - beforeTarget                   == 1
```

Only if this holds does the application wait on the owner-continuation event without a time limit. The
fixture then checks the lane take and resumption:

```
taken0After - taken0Before                   == 1
fireTid != ownerTid
ownerWorker = 0, resumeWorker = ownerWorker, resumeTid = metric0Tid
cancelSet = 0, fireCount = 1, outcome = ok
```

## PS2 — a cancellation retires the pending sleep timer

```bash
nix develop -c bash tests/pinned-sleep-contract.sh PS2
```

**Actor.** A standalone LeanIn application caller using the public group and pinned APIs:
`Runtime.serveGroupCarriers`, `Runtime.Pinned.spawn`, `Runtime.Pinned.sleep`, `Runtime.Pinned.cancelShared`,
`Runtime.Pinned.detach`, `Runtime.Pinned.awaitShared`, `Runtime.PinnedConn.awaitLeaf`,
`Sched.Executor.newMetered` and `Sched.Executor.metrics`. Two loopback clients are the peers.

**Boundary.** One invocation of `nix develop -c bash tests/pinned-sleep-contract.sh PS2`. Both peers cross the
public `Runtime.serveGroupCarriers` local-loopback boundary; the cancellation is the public
`Pinned.cancelShared` request from the second connection's carrier. The application never inspects a timer
queue, a private clock operation, or an executor lane's private step.

**Given.** One fresh metered executor with two workers and two carriers; one fresh `Runtime.Hooks.new`; one
fake `Runtime.Clock` whose `now` is `0`, whose `sleep` is inert, and whose `scheduleCancel` stores one unique
timer identity in its own pending set and returns a retirement action. The connection accepted by worker 0
owns the body that spawns the sleeping child; worker 1 accepts the second connection that issues the
cancellation. The retirement action removes exactly the stored identity and invokes `onCancel` once; the fake
never invokes the fire.

**When.** The owner body spawns a child that yields on `Pinned.sleep`. Once the child's `scheduleCancel` has
stored the timer, and the same pending set is observed to hold that identity, the second carrier issues the
public `Pinned.cancelShared` on the published handle and awaits the public `Pinned.detach` outcome.

**Then.** The same unique timer identity is affirmatively present in the fake's pending set before the public
cancellation (`pendingBefore = 1`) and absent from it after the detached outcome resolves (`pendingAfter = 0`);
the stored retirement action ran exactly once and its single run invoked `onCancel` exactly once; and the
cancelled child's detached outcome is an error. The record binds `pendingAfter = 0`, `retireCalls = 1`,
`onCancelCount = 1`, `outcome = error`, `ownerWorker = 0` and `requestWorker = 1` with
`ownerTid != requestTid`; `pendingBefore = 1` and `cancelResult = ok` are the staging conditions below. The
same-ID pre-cancel reading is the affirmative control for the absence detector: it establishes that this
pending set can report the armed identity, so a zero `pendingAfter` is the timer's removal rather than a set
that never held it.

**Why.** A cancelled sleep must take its timer off the wheel rather than leave it to the deadline. The
detached outcome resolves only after the cancellation's registered observers have run, so the pending-set
reading after it is the retirement's own effect and not a snapshot taken before the cancellation began.

The application prints these records; every numeric field is decimal.

```
ps|ready=127.0.0.1:<port>
ps|owner-ready=1
ps|target=PS2|ownerTid=<tid>|ownerWorker=<w>|requestTid=<tid>|requestWorker=<w>|timerId=<n>|scheduleCalls=<n>|pendingBefore=<0|1>|pendingAfter=<0|1>|retireCalls=<n>|onCancelCount=<n>|cancelResult=<ok|error>|outcome=<ok|error>|done=1
```

`pendingBefore` is the fake's own pending set read for the armed identity after `scheduleCancel` stored the
timer and before the cancellation is requested; it is the affirmative control that the same set can report
that identity. `pendingAfter` is the same set read for the same identity after the detached outcome.
`retireCalls` counts every invocation of the retirement action the fake returned; `onCancelCount` counts the
`onCancel` calls that action made, and the fake makes them only while the identity is still pending. The two
are distinct: one retirement runs both, a repeated idempotent retirement would raise `retireCalls` while the
first removal already settled the identity. The protocol conditions — one `scheduleCancel` call,
`pendingBefore = 1`, `cancelResult = ok`, the owner on worker 0 and the request on worker 1 — are staging: if
one does not hold, the invocation exits `2` rather than reporting an assertion. The requester publishes the
target record on both the admitted and the refused cancellation path, so a refusal reaches that staging check
instead of leaving the invocation to the host watchdog.

The first assertion is:

```
pendingAfter = 0        (the identity observed pending before the cancellation)
```

then:

```
retireCalls = 1         (the returned action itself ran exactly once)
onCancelCount = 1, outcome = error
```

## Exit status

`0` when the selected scenario's control and assertions hold; `1` when the scenario's own `Then` does not hold;
`2` on a setup error — a build, compile, link or run failure, a missing or repeated record, a malformed field,
a control or staging barrier that did not hold, or a watchdog expiry.
