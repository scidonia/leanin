# Owner-only pinned lane contract

A group connection accepted by `Runtime.serveGroupCarriers` has its asynchronous completions enqueued on the
accepting worker's owner-only pinned lane. Two verbs write that lane: the owner's, which takes the lane mutex
and nothing else, and the foreign one, which also sets the worker's readiness bit in the shared cell and
broadcasts to every parked waiter when one is recorded. This contract observes both verbs at their public
boundary: that an owner-made re-enqueue of its own step leaves the shared readiness bit and the broadcast count
alone, and that a timer fired on another carrier still takes the foreign path — it raises the broadcast count
while a waiter is parked, serves the continuation from the lane, and resumes the connection's owner on worker 0.

The boundary is a temporary native caller compiled against this tree's library, the shape
`tests/raw-vm-multi-carrier-contract.sh` already uses. The caller starts the public group entry on two carriers
(`Runtime.serveGroupCarriers`, `forceHandoff = true` so the first accepted socket is dispatched to worker 0's own
loop), a loopback client is the peer, and the caller prints one record per scenario. It uses only public
operations: `Runtime.serveGroupCarriers`, `Runtime.Conn.acceptedLoopId?`, `Runtime.Io.recvOnRegistered`,
`Runtime.Io.recvTimeoutRaw`, `Runtime.Io.driveOnce`, `Sched.Executor.newMetered`, `Sched.Executor.park`,
`Sched.Executor.pushPinnedRaw`, `Sched.Executor.takeFor`, `Sched.Executor.snapshot`, `Sched.Executor.metrics`,
`Sched.Executor.spawnInto`, `Sched.Executor.tickFor`, `LeanIn.Task.Item` and `LeanIn.Task.Cancel`. No
production behavior is changed to make a record appear, and the local loopback client is the only peer: no
remote service and no live clock.

**Status.** These scenarios predate the pinned serving signature: they build a body of type
`Runtime.Conn → Task.EAsync IO.Error Unit`, while the public group entry has taken
`PinnedConn → Pinned Unit` since P3. The caller therefore does not compile on this tree, and nothing here
is a release gate until it is rewritten as P4's timer-delivered evidence.

**Limits.** Handlers are `Task.EAsync IO.Error Unit`, and a handler failure is carried on that channel. A raw
`IO` exception escaping a handler, and calling `Runtime.serveGroupCarriers` on an executor that already has
carriers, are unsupported until `scidonia/leanin#65`; this contract does not establish either case.

Thread fields are decimal thread ids. `acceptedLoop` is the owner thread of the loop that accepted the
connection, read with `Runtime.Conn.acceptedLoopId?` before the body's first operation. The record also carries
each worker's recorded thread id from the metered executor, `metric0Tid` and `metric1Tid`, in worker order, and
the worker indices `callbackWorker`, `connectionOwnerWorker`, `resumeWorker` / `sourceWorker` are computed by
**equality** against that list (or from the loop id); a thread id is never used as a worker index.

## Records

`pl1` and `pl2` are `|`-separated; every numeric field is decimal and `receivedHex` is lower-case hexadecimal
with a separate decimal byte count.

```
pl|ready=127.0.0.1:<port>
pl|scenario=PL1|beforeOwner=<n>|afterOwner=<n>|parkedBefore=<n>|parkedAfterOwner=<n>|laneBefore=<n>|laneAfterOwner=<n>|probeRecorded=<0|1>|probeReturned=<0|1>|controlBefore=<n>|controlAfter=<n>|lane2Drained=<0|1>|acceptedLoop=<tid>|callbackTid=<tid>|resumeTid=<tid>|firstTid=<tid>|metric0Tid=<tid>|metric1Tid=<tid>|callbackWorker=<w>|connectionOwnerWorker=<w>|resumeWorker=<w>|fired0Before=<n>|fired1Before=<n>|fired0AfterOwner=<n>|fired1AfterOwner=<n>|receivedHex=<hex>|receivedLen=<n>|outcome=<read|eof|error|none>|done=1
pl|scenario=PL2|beforeFire=<n>|afterFire=<n>|parkedBeforeFire=<n>|laneBeforeFire=<n>|taken0Before=<n>|taken0After=<n>|acceptedLoop=<tid>|firstTid=<tid>|fireTid=<tid>|resumeTid=<tid>|metric0Tid=<tid>|metric1Tid=<tid>|sourceWorker=<w>|connectionOwnerWorker=<w>|resumeWorker=<w>|outcome=<timeout|read|error>|done=1
client|mode=<send|hold>|sentHex=<hex>|sentLen=<n>|replyHex=<hex>|replyLen=<n>|eof=<0|1>
```

`beforeOwner`/`afterOwner` and `beforeFire`/`afterFire` are readings of `Sched.Executor.Snapshot.pinnedBroadcasts`;
`taken0Before`/`taken0After` are readings of that snapshot's worker-0 pinned take count. The client prints its
own bytes, so PL1's `receivedHex`/`receivedLen` is bound to the exact bytes the client sent rather than to a
value the caller chose.

## The pinned lane's two verbs

`Sched.Executor.takeFor` alternates worker `i`'s own pool with its pinned lane. The lane is owner-only: no
placement rule, flush, steal or shared pull can move an entry. `Sched.Executor.park` reads the parker's own
readiness bit inside the shared cell; a foreign pinned enqueue sets that bit and broadcasts while waiters are
parked, and an owner-made enqueue sets neither.

The group wrapper installs the connection's delivery route before the body's first step. A raw completion the
owning loop drains, and an awaited continuation whose registering step names the owning worker, take the owner
verb; a completion that can arrive on another thread — the standing case is a timer fire — takes the foreign
verb. The `pinnedBroadcasts` reading is incremented only in the branch that actually issues `notifyAll` with a
parked waiter recorded.

## PL1 — an owner re-enqueue of its own step is not a broadcast

A group connection owned by worker 0 registers an awaited raw receive (`Runtime.Io.recvOnRegistered`). A chain
of items in worker 0's own LIFO slot keeps that carrier inside its step: each link drives worker 0's loop once
with `Runtime.Io.driveOnce`, refreshes the LIFO allowance, and re-enqueues its successor. The completion's
delivery therefore happens inside a chain step's poll; the link that delivered it records its own thread as
`callbackTid`, signals the delivery, and holds the carrier before its next take. The continuation is then in
worker 0's pinned lane while the carrier is still inside that step.

Worker 2 is never started as a carrier. A dedicated `Sched.Executor.park 2` waiter is staged and observed
recorded before the client is allowed to send; it is only a lane-2 waiter in the aggregate parked count, not a
physical worker or carrier. The delivery's push is the only push in the measured window between `beforeOwner`
and `afterOwner`. On a route whose owner push is the always-foreign push, the readiness bit is set and the
lane-2 waiter is among those woken, so `pinnedBroadcasts` moves; on the owner route it does not.

While the continuation is still pending in the lane, a second dedicated `Sched.Executor.park 0` waiter probes
worker 0's own readiness bit. On the owner route the bit is clear, so the probe records itself and stays
parked (`probeRecorded = 1`, `probeReturned = 0` while the carrier is held). If either waiter neither records
nor returns, the scenario was not staged and the check reports a setup error, not an assertion.

The scenario's own Then is:

```
pinnedBroadcastsAfterOwner - pinnedBroadcastsBeforeOwner == 0
```

After that reading, a row that stages a lane-2 entry with `Sched.Executor.pushPinnedRaw` is the affirmative
control: the real foreign push raises the same count by one while the lane-2 waiter is parked, and the lane-2
entry is drained with `Sched.Executor.takeFor`. The check then asserts `callbackWorker =
connectionOwnerWorker = resumeWorker = 0`, the recorded thread ids equal worker 0's metrics entry, and that the
delivered continuation carried the client's exact bytes. The chain is released, the handler resumes on worker
0, and the group is joined.

## PL2 — a foreign timer delivery still wakes the owner

A second group connection owns worker 0 and registers `Runtime.Io.recvTimeoutRaw` with a schedule that only
stores the fire action. A chain drives worker 0's loop until the read and its deadline are registered, then
stops; the live read keeps that loop busy, so the parked waiter is again a dedicated `Sched.Executor.park 0`
probe on worker 0's own lane. Worker 1 is handed a task through `Sched.Executor.pushPinnedRaw`; the task states
its own thread, then waits at a gate, so the baseline (`beforeFire`) is read with that probe as the only parked
waiter and with worker 0's lane empty.

The gate is opened by the fixture's caller and the stored fire is invoked on worker 1's thread. No live clock
and no elapsed time participate: the deadline is a fixed value and the fake schedule never arms a timer. The
fire withdraws the parked read and delivers the timeout continuation through the foreign verb, so
`pinnedBroadcasts` rises by one at that push, worker 0's pinned lane serves the continuation (its take count
rises by one), and the continuation resumes on worker 0's thread.

The check asserts `sourceWorker = 1`, `connectionOwnerWorker = 0`, `sourceWorker != connectionOwnerWorker`,
`resumeWorker = 0`, `fireTid = metric1Tid`, `resumeTid = metric0Tid`, a broadcast delta of one and a worker-0
pinned-take delta of one. It passes on both the owner-route tree and the tree whose owner push is still the
always-foreign push: a timer fire was already delivered through the foreign verb, so it is the affirmative
control for the counter and the lane, not a second expected red.

## Command

In a clean checkout, run the setup step once; it resolves `.lake/packages` and builds the executable the fixture
links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run both scenarios of the combined check:

```bash
nix develop -c bash tests/pinned-lane-contract.sh PL1-PL2
```

`PL2` runs first, so its records exist whether or not PL1's assertion fails; `PL1` and `PL2` select one
scenario each. The fixture builds `controls`, copies its link response, appends the runtime, task and executor
objects a caller may need, compiles the caller, and links it with the socket shim. A missing `.lake/packages`, a
tree without `lakefile.lean` or `lake-manifest.json`, a failed build, compile or link, a caller or client that
does not run, a watchdog expiry, an absent, repeated or malformed record, or a staging barrier that never
records is a setup error and exits 2. A record whose named relation does not hold is the scenario's own
assertion and exits 1. The selected scenarios run against the tree they sit in.
