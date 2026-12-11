# Raw completion and multi-carrier control contract

The explicit group route of `Runtime.serveGroupCarriers` accepts each connection on one carrier's own
native loop. The runnable group scenario (RV5) observes, at that connection's own request, that the
handler's first step, an awaited receive and the following awaited send resume on the loop that accepted the
connection. The blocked scenarios retain the intended statements for the raw socket completion (RV2), a raw
deadline expiry (RV3), and an awaited receive that overlaps generic work stolen from its carrier's ring
(RV4). The contract also observes, from two carriers, that `Runtime.RawCell` delivers its first value once to a
waiter that registered on the other carrier, that a `VM.sleep` started on one carrier completes only when the
fake clock is fired from the other, and that a `Task.Cancel` set on one carrier is read as set on the other
after a barrier. In-process, it observes the public worker-0 driver taking work that only that worker's
pinned lane holds, through both `Sched.Executor.takeReport` and its delegating `Sched.Executor.take`.

**Status at this base.** RV1, RV5 and RV6 compile against the current public surface and reach their own
`Then`s. RV2, RV3 and RV4 stop before compiling and report a prerequisite (exit `2`): their callers need a
public seam the pinned group body does not expose, and neither a compile failure nor an unrun assertion is
counted as a result. The exact blocks are stated in the [Command](#command) section and repeated in each
scenario's **Prerequisite** note.

The boundary is a temporary native caller compiled against this tree's library, the same shape
`tests/per-carrier-loop-contract.sh` uses. The caller starts the public carrier and group entries, prints
one record per connection, and is driven by the fixture's loopback clients; RV6 instead calls the public
executor driver directly and prints its two in-process records. The caller uses only public operations. RV1
uses `Runtime.startCarriers`, `Runtime.RawCell`, `Runtime.VM.runAsync`/`Runtime.VM.sleep`, a fake
`Runtime.Clock` and `LeanIn.Task.Cancel`. RV5 uses `Runtime.serveGroupCarriers` with a
`Runtime.PinnedConn → Runtime.Pinned Unit` body, `Runtime.PinnedConn.acceptedLoopId?`,
`Runtime.PinnedConn.recv`, `Runtime.PinnedConn.send` and the public `Runtime.PinnedConn.awaitLeaf` seam for
its owner-side thread readings, plus `Sched.Executor.spawnInto`/`tickFor` for the chain. RV6 uses
`Sched.Executor.pushPinnedRaw`, `Sched.Executor.takeReport` and `Sched.Executor.take`. The blocked RV2–RV4
descriptions name `Runtime.Conn.acceptedLoopId?`, `Runtime.Io.recvRaw`, `Runtime.Io.recvTimeoutRaw` and
`Runtime.Io.recvOnRegistered` as the seams those scenarios still need; those callers are not compiled here.
No production behavior is changed to make a record appear.

The connection records are `|`-separated. Thread fields are decimal; byte fields are lower-case hexadecimal
with no separators plus a decimal byte count, so every comparison is over the exact bytes including the
newline and, for a client that reads through EOF, any trailing byte. `receivedHex`/`receivedLen` are the
bytes the handler read from the socket, `sendHex`/`sendLen` are the bytes actually passed to the send
operation, and `sendStatus` is that awaited send's result: `ok` when it completed and `error` when it
failed, with RV5 requiring `ok`. The client log's `sentHex`/`sentLen`, `replyHex`/`replyLen` and `eof` are
its own raw observation of the wire. Nothing is trimmed, decoded or newline-folded:

```
rv|mode=read|acceptedLoop=<tid>|firstStepTid=<tid>|readResumeTid=<tid>|receivedHex=<hex>|receivedLen=<n>|sendHex=<hex>|sendLen=<n>
rv|mode=timeout|acceptedLoop=<tid>|firstStepTid=<tid>|timeoutResumeTid=<tid>|fireTid=<tid>|outcome=timeout|sendHex=<hex>|sendLen=<n>
rv|mode=easync|acceptedLoop=<tid>|firstStepTid=<tid>|recvResumeTid=<tid>|receivedHex=<hex>|receivedLen=<n>|sendResumeTid=<tid>|sendHex=<hex>|sendLen=<n>|sendStatus=<ok|error>
rv|mode=steal|acceptedLoop=<tid>|firstStepTid=<tid>|recvResumeTid=<tid>|receivedHex=<hex>|receivedLen=<n>|sendResumeTid=<tid>|sendHex=<hex>|sendLen=<n>|genericStartTid=<tid>|genericWorkTid=<tid>
client|i=<i>|sentHex=<hex>|sentLen=<n>|replyHex=<hex>|replyLen=<n>|eof=<0|1>
rv1|stage=start|worker=<0|1>|tid=<tid>
rv1|stage=waiter|tid=<tid>
rv1|stage=resolver|tid=<tid>
rv1|stage=waiterResume|value=<n>|tid=<tid>
rv1|stage=selfResolve|result=returned
rv1|stage=late|value=<n>|tid=<tid>
rv1|stage=sleepStart|tid=<tid>
rv1|stage=fire|tid=<tid>
rv1|stage=completion|value=<n>|tid=<tid>
rv1|stage=cancelSet|tid=<tid>
rv1|stage=cancelRead|set=<true|false>|tid=<tid>
rv6|takeReport|inputMarker=<marker>|returnedItem=<marker|<none>>|reportedSource=<.name>
rv6|take|inputMarker=<marker>|returnedItem=<marker|<none>>
rv6|done=1
rv|send=1
```

The client sends `rv-<i>\n`. RV2's client reads exactly the known length of its echo and then closes its own
socket without waiting for the server's close, so its `replyHex`/`replyLen` are the exact echo it consumed
and its `eof=0` only records that no server close was observed; RV2 makes no claim about a server EOF or
about bytes beyond that echo. RV3, RV4 and RV5 read every byte until the server closes, so their
`replyHex`/`replyLen` and `eof=1` cover the whole wire response rather than a line prefix. A non-empty reply
that differs from the expected reply is an assertion, and an empty reply is a setup error. `rv|send=1` is
not a connection record:
it is the caller's grant to RV4's client that the generic ring item has been stolen and parked, so the client
may send. `acceptedLoop` is read from the connection with
`Runtime.PinnedConn.acceptedLoopId?` in the running RV5 body, before that body starts its first operation
(the blocked RV2–RV4 descriptions retain `Runtime.Conn.acceptedLoopId?` for their intended shared bodies).
The accepted-loop value is the owner thread id of the native loop that accepted the socket, and it is
compared as the same record's own field, never through the handler or pump reading.

## The accepting carrier's own slot

RV5 places a chain in worker 0's LIFO slot after the route announces its address and before the fixture
connects. Each chain step drives worker 0's own loop once, refreshes that pool's LIFO allowance with
`tickFor`, and — unless stopped — re-enqueues itself into the same LIFO slot. The slot is owner-local and is
never stolen, so worker 0 takes the slot before the shared inject every time. RV5 enqueues the successor at
the end of a step. The blocked scenarios' intended shapes are the same chain: RV2 and RV3 enqueue at the end
of a step, and RV4 would enqueue at the start, so the slot would be occupied when the suspended receive
resumed and its continuation would displace the successor rather than be displaced by it. The chain is built
from public executor operations, ends when the connection's body records its result, and is the control that
makes placement observable: a route that enqueues the accept continuation or the body on the shared inject
is driven by worker 1, while a route that enqueues them on worker 0's owner-only lane is driven by worker 0
only. The chain does not intercept, replace or modify a library operation.

## Command

In a clean checkout, run the setup step once before the first scenario. It builds the executable the
fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

The contract script builds `controls` and checks its link response and object files itself; this setup
step is the repository's [README Install](../README.md#install) and
[README Run](../README.md#run) build. Then run a scenario:

```bash
nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV1
```

`RV5` and `RV6` are the other runnable scenarios. RV1, RV5 and RV6 build and link their caller; RV6 runs
that compiled caller in-process, with no listener, carrier or client. RV2, RV3 and RV4 stop before compiling
and report a prerequisite (exit `2`):

- **RV2** needs a raw `Runtime.Io.recvRaw` completion on the connection, but `Runtime.serveGroupCarriers`
  admits a `Runtime.PinnedConn → Runtime.Pinned Unit` body and `PinnedConn` exposes no raw receive operation.
- **RV3** needs an after-submission barrier, but `Runtime.Io.recvTimeoutRaw` schedules the deadline before
  `recvRawTicket` submits the read, and the pinned `PinnedConn.recvTimeout` exposes no registration hook.
- **RV4** needs `Runtime.Io.recvOnRegistered`'s registration acknowledgement and handler context, which
  `PinnedConn.awaitLeaf` does not expose: it hands over a completion callback and no task, cell, token,
  context or route.

The fixture builds `controls`, copies that executable's link response, appends the runtime, task and
executor objects a caller may need, compiles the caller, and links it with the socket shim. A tree without
`lakefile.lean` or `lake-manifest.json`, a failed build, compile or link, a caller that does not run, a
watchdog expiry, a failed connection or reply, or an absent, repeated or malformed record after the caller
reports completion is a setup error and exits 2. A record whose named relation does not hold is the
scenario's own assertion and exits 1. The selected scenario runs against the tree it sits in.

## RV1 — a raw cell, a fake-clock sleep and a cancellation token cross two carriers

**Actor.** The compiled caller, as a client of `Runtime.RawCell`, `Runtime.VM.runAsync`/`Runtime.VM.sleep`
and `LeanIn.Task.Cancel`, on two carriers started by `Runtime.startCarriers e 2`.

**Boundary.** `nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV1`, which observes the caller's
stdout and exit status only. One task is queued in each worker's LIFO slot with `Sched.Executor.spawnInto`
before the carriers start, so worker 0 runs the carrier-0 script and worker 1 the carrier-1 script.

**Given.** A fresh `RawCell Nat`. A fake `Runtime.Clock` whose `now` is a constant, whose `sleep` is inert,
whose `schedule` is inert, and whose `scheduleCancel` only stores the fire action and returns an inert
retirement action. A `Runtime.VM Nat` that runs `Runtime.VM.sleep fakeClock 1ms` and then returns `7`. A
fresh `Task.Cancel`. Events that order the phases: waiter registered, cell resolved, machine parked, token
set, and done.

**When.** The caller's two tasks act on the public API through barriers. Carrier 0 registers an `await` on
the cell, then runs the machine with `Runtime.VM.runAsync`; the resume callback is what resolves the cell,
and it can run only when carrier 1 invokes the stored fake-clock fire. Carrier 1 waits until `runAsync` has
returned with the machine parked, fires the fake clock — which runs the resume on carrier 1 and lets it
resolve the cell with `11` and then with `22` — sets the token, and wakes carrier 0. Carrier 0's later
`await` and its `Task.Cancel.isSet` follow the barriers.

**Then.** The fixture asserts, from the printed records:

- **RV1-O1 — the raw cell crosses carriers.** The `waiter` record's `tid`, taken at registration, is
  carrier 0's start tid; the `resolver` record is written by the `VM.runAsync` resume callback, and its
  `tid` is carrier 1's start tid, so `waiterTid != resolverTid`. The `waiterResume` record's `tid` equals
  the `resolver` record's `tid`, so the waiter ran on the carrier that resolved it, and the `waiterResume`
  line follows the `fire` line.
- **RV1-O2 — first value wins and is delivered once.** Exactly one `waiterResume` record exists and its
  `value` is `11`; the later `await`'s `late` record also carries `11`. The callback's second resolution
  with `22` is ignored and produces no delivery, and a second `waiterResume` record is a failure.
- **RV1-O3 — the sleep parks on one carrier and completes on the other.** Exactly one `sleepStart` exists,
  on carrier 0, and exactly one `fire` and one `completion` exist. `sleepStartTid != fireTid`,
  `sleepStartTid` is carrier 0's start tid, `fireTid` is carrier 1's start tid, and
  `completionTid = fireTid`; the `completion` record's `value` is `7` and its line follows both the
  `sleepStart` and the `fire` line, so the machine had parked before the fire and completed only because
  of it. The `resolver` record's `tid` is the `fire` tid, so the cell was resolved by the resume the fire
  ran.
- **RV1-O4 — cancellation crosses the barrier in the stated direction.** The `cancelSet` record's `tid` is
  carrier 1's start tid and the `cancelRead` record's `tid` is carrier 0's start tid, so `setTid !=
  readTid`; the read's `set` is `true`, and its line follows the set line after the event barrier.

The caller's successful exit and its `done` marker are the setup evidence. After that, a missing, repeated
or malformed record is the scenario's own Then, like a named relation that does not hold; a caller that
fails, exits non-zero or outlives the watchdog is a setup error.

**Completion control.** The `waiterResume` callback resolves the cell it waits on (already resolved, so the
extra resolve is ignored) and records `selfResolve=returned`. This is a control, not one of the relations
above: a callback invoked while the cell's lock was still held would hang there, and the scenario would end
through the watchdog as a setup failure. Its failure is never represented as an assertion red.

**Why.** `RawCell` is the task analogue of the socket layer's raw delivery, and its completion can run on a
different carrier from its waiter. `VM.sleep` is one of its clock-mediated suspensions, so the same
cross-carrier rule covers a machine that parks on the carrier that started it and resumes on the carrier
that fires its clock. `Task.Cancel`'s flag is written by the cancelling carrier and read by the other after
a barrier, so the two carriers must agree.

**Mechanism.** `VM.sleep` arms through `Clock.scheduleCancel`; the fake stores the fire instead of a timer.
`VM.runAsync` runs the machine's first step on carrier 0, registers an `RawCell.await` on the completion
cell once the sleep has parked, and returns. The stored fire, invoked on carrier 1, runs the machine's
continuation there; its final value resolves the completion cell, which runs the `runAsync` resume on
carrier 1. That resume resolves the raw cell with `11` and then with `22`, and `RawCell.resolve` runs its
waiters on the resolving thread, so the `waiterResume` and `resolver` records' thread is carrier 1's. The
raw cell's own waiter was registered on carrier 0 before the fire. `RawCell.resolve` is first-wins, so the
second resolve with `22` takes no waiters and delivers nothing, and the later `await` on carrier 0 sees
`11`.

**Limits, stated.** (i) The phases are ordered by barriers, so this scenario does not claim the outcome of
a resolution that races a registration; it claims first-wins, one delivery, and no loss of a waiter that
was registered. (ii) The fake clock arms no live timer and no clock is read; the firing instant is an
action the scenario invokes, not elapsed time, and no assertion consumes elapsed time. (iii) This is the
C2 normal-path contract. The phases are ordered by barriers, so the scenario claims the cross-carrier
relations rather than the outcome of two threads racing on shared state: the raw cell's slot is one
`Std.Mutex` section (`LeanIn/Runtime/VM.lean`), the harness clock keeps its instant and pending timers under
one mutex (a carrier-armed deadline in that loop's own wheel), and `Task.Cancel`'s flag is a
`Std.Mutex Bool` read and written under that lock. Its green result on the exact base is a control, not C2
race evidence; the synchronization invariant, the sleep registration/unregistration, and the
callback-outside-lock boundary are checked by focused source and proof review, and a timeout in this
scenario is a setup failure, never evidence about a race. (iv) The two tasks are placed by `spawnInto`
before startup, so their carriers are fixed by placement, not by a scheduling race.

## RV2 — every handler step and raw read completion runs on the loop that accepted its connection

**Actor.** The compiled caller, acting as a client of `Runtime.serveGroupCarriers`, plus four loopback TCP
clients driven by the fixture's Python client.

**Boundary.** `nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV2`, which observes the caller's
records, the four client exchanges, and the caller's exit status. The caller starts

```
Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 4) true announce body
```

so the single-acceptor fallback is selected explicitly and the accept target order is the registered
worker order.

**Prerequisite.** At this base the fixture stops before compiling and reports a prerequisite (exit `2`).
RV2's handler needs a raw `Runtime.Io.recvRaw` completion on the connection, while
`Runtime.serveGroupCarriers` admits a `Runtime.PinnedConn → Runtime.Pinned Unit` body and `PinnedConn` exposes
no raw receive operation. The `Then` below is preserved as the scenario's intended outcome and is not
reached or counted as a pass.

**Given.** Two carriers. The caller publishes the bound address only after it has installed the chain in
worker 0's LIFO slot. Each client opens its own connection, sends exactly one request `rv-<i>\n`, and keeps
the connection open until it has read the exact echo of that request. The clients run one after the other,
so the acceptor's round-robin target order is deterministic.

**When.** The fixture's four loopback clients connect to the announced loopback address one after another;
each sends exactly one request `rv-<i>\n`, reads exactly the known-length echo of that request, and then
closes its own socket without waiting for the server's close.

**Then.** The `RV2-O*` identifiers are stable semantic labels, not shell execution order. The fixture reaches
them in the order O2, O3, O1, O4, asserting from parsed fields:

- **RV2-O2 — a raw completion resumes on the accepted connection's loop.** On every record,
  `readResumeTid` equals `acceptedLoop`; this is the first outcome the fixture asserts.
- **RV2-O3 — the handler's first step runs on the accepted connection's loop.** On every record,
  `firstStepTid` equals `acceptedLoop`.
- **RV2-O1 — every request was served once, byte for byte.** Exactly four connection records exist. Each
  client line's `sentHex`/`sentLen` are the exact request bytes; its `replyHex`/`replyLen` are the same
  bytes the client read at the known echo length; the record paired by that request's `receivedHex` carries
  the same `receivedHex`/`receivedLen` and a `sendHex`/`sendLen` equal to the handler's actual send payload.
  The pairing is exact, so no request is served twice or matched to another request's record. The client
  does not wait for the server's close, so this outcome makes no claim about `eof` or about trailing bytes.
- **RV2-O4 — both accepted loops served requests.** The four records name exactly two distinct
  `acceptedLoop` values, so the assertion is made about both loops the group bound rather than about one
  connection on one loop.

A connection failure, an incomplete echo, or a caller that does not reach its `done` marker is a setup
error. The caller's `done` marker and the four parsed records are completion controls, and no setup error is
evidence for or against an outcome. A wrong non-empty reply is the scenario's own assertion, while an empty
reply is a setup error. After the `done` marker and the client's four exchanges, a missing, repeated or
malformed record is the scenario's own Then, like one of the four relations above. RV2 does not wait for the
server to close, so neither a server EOF nor the absence of trailing bytes is part of its outcome.

**Mechanism.** The connection body reads the request with `Runtime.Io.recvRaw`, records the connection's
`acceptedLoopId?`, the body's first-step thread, the thread the raw completion resumed on, and the exact
bytes it read; it records the payload it actually passes to `sendRaw` separately from the receive field and
then echoes the request. The client sends the exact request bytes and reads exactly the known echo length
before closing, so its `replyHex`/`replyLen` is the wire observation of that echo, not a trimmed line, and
it makes no EOF or trailing-byte claim. The explicit fallback acceptor
registers worker 0's loop first and worker 1's loop second,
then dispatches each accepted descriptor round-robin to a registered target. The target loop adopts the
descriptor as its own connection, so `acceptedLoop` is the target loop's owner. The group route installs
the accepting worker's pinned enqueue as the connection's delivery route and spawns the body's first step on
that worker's owner-only lane; a raw read completion is therefore delivered to that lane and taken by that
worker. The chain keeps worker 0 off the shared inject, so a delivery that instead enqueues the accept
continuation or the body on the inject is taken by worker 1, which is what makes the mismatch observable
rather than dependent on which of two free carriers happens to take it.

**Controls, in this invocation.** The shape parser the scenario uses is exercised before the exchange on a
well-formed read record and on near misses it must reject: a record with no `acceptedLoop`, one with no
`readResumeTid`, one with no `receivedHex`, one with a non-hex `receivedHex`, one whose `receivedLen` does
not match its hex bytes, one with no `sendHex`, one with no `sendLen`, one with a non-numeric `sendLen`, one
with a non-hex `sendHex`, and one with a non-numeric `acceptedLoop`. A control that does not hold is a setup
error, never the scenario's assertion. The same-observation pairing and the two-loop clause are checked only
against the records and client lines the run itself produces.

**Limits, stated.** (i) The scenario selects the fallback route (`forceHandoff = true`) so the target order
is the registered order; it makes no claim about which route the platform selects, about `SO_REUSEPORT`
kernel hashing, or about reuseport distribution. That selection/distribution is covered by the existing
per-loop route contract and focused source review, not by this scenario. The owner-placement guarantee is
for the explicit `Runtime.serveGroupCarriers` wrapper on either route. (ii) It asserts each record's own
thread relation and the presence of both loops; it does not assert a request count per loop or the
round-robin sequence. (iii) The chain is a scheduling control
built from public executor operations; it does not change the library, and its own LIFO slot and allowance
behavior are the executor's documented owner-local rules. (iv) No live clock is read and no assertion
consumes elapsed time. (v) RV2's client stops at the known echo length and closes without waiting for the
server's close, so a server EOF or a byte beyond that echo is not observed and is not claimed.

## RV3 — a raw deadline that expires on a non-owner thread resumes on the accepted connection's loop

**Actor.** The compiled caller, acting as a client of `Runtime.serveGroupCarriers` and
`Runtime.Io.recvTimeoutRaw`, plus one loopback client that sends no bytes. The caller's own thread, which is
neither a carrier nor the loop owner, invokes the stored fake-clock fire.

**Boundary.** `nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV3`, which observes the caller's
one connection record, the client's one reply, and the caller's exit status. The caller starts the same
`Runtime.serveGroupCarriers` group with `count = 1` and the fallback route.

**Prerequisite.** At this base the fixture stops before compiling and reports a prerequisite (exit `2`).
RV3 needs an after-submission barrier, but `Runtime.Io.recvTimeoutRaw` schedules the deadline before
`recvRawTicket` submits the read, and the pinned `PinnedConn.recvTimeout` exposes no registration hook. The
`Then` below is preserved as the scenario's intended outcome and is not reached or counted as a pass.

**Given.** Two carriers, the chain in worker 0's LIFO slot, and one connection accepted on one target loop.
The body arms `Runtime.Io.recvTimeoutRaw` with a fake schedule that arms no live timer: it stores the fire
action and signals an `armed` event. `recvTimeoutRaw` submits the read synchronously, so the body signals a
`submitted` event only after the call returns. The client sends nothing.

**When.** The caller's own thread waits for both events, captures its own `IO.getTID` as `fireTid`, and
invokes the stored fire exactly once. The expiry withdraws the parked read, resumes the body through the
connection's delivery route, and the body records `fireTid` in the same timeout record as `acceptedLoop`,
`firstStepTid`, `timeoutResumeTid` and `outcome`, then answers `timeout\n`.

**Then.** The fixture asserts, in this order:

- **RV3-O1 — the timeout resumed on the accepted connection's loop.** On the record, `timeoutResumeTid`
  equals `acceptedLoop`.
- **RV3-O2 — the fire ran on a non-owner thread.** On the same record, `fireTid` differs from
  `acceptedLoop`.
- **RV3-O3 — the timeout was observed.** Exactly one timeout record exists and its `outcome` is `timeout`.
- **RV3-O4 — the client received the exact reply bytes.** The one exchange's `replyHex`/`replyLen` are
  exactly the eight bytes of `timeout\n`, newline included, with `eof=1`; the record's `sendHex`/`sendLen`
  are that same actual send payload.
- **RV3-O5 — the handler's first step ran on that loop.** On the record, `firstStepTid` equals
  `acceptedLoop`.

The timeout-resume relation is checked first, then the fire relation, then the timeout outcome, then the
exact client reply, then the first-step relation, so the owner-route failure is the one the scenario
reports. A missing reply, or a caller that does not reach its `done` marker, is a setup error; a non-empty
reply that differs from the eight reply bytes is an assertion. After the `done` marker and the reply, an
absent, repeated or malformed record is the scenario's own Then, like one of the relations above.

**Mechanism.** `recvTimeoutRaw`'s timer path resumes through the connection's delivery route, while the fire
itself is invoked on the caller's non-carrier thread. A route that runs the continuation inline would run it
on that thread; a route that enqueues it on the shared inject would be taken by whichever carrier takes
shared work. A pinned connection installs the accepting worker's enqueue before its body starts, so the fire
is enqueued for that worker and its native loop is woken to take it; the chain keeps that worker taking its
own lane alternation, so the resumed body runs there. The record binds the firing thread and the resumed
connection together rather than inferring the fire from a separate token, and its `sendHex`/`sendLen` are
the bytes passed to `sendRaw`; the client's `replyHex`/`replyLen` through `eof=1` are the bytes it read.

**Controls, in this invocation.** The same shape parser is exercised on a well-formed timeout record and on
near misses it must reject: a record with no `timeoutResumeTid`, one with no `fireTid`, one whose `fireTid`
is not numeric, one with no `outcome` field, one with no `sendHex`, one with a non-hex `sendHex`, one with
no `sendLen`, one with a non-numeric `sendLen`, and one with a non-numeric `acceptedLoop`. Separately, the
deferred outcome predicate is affirmatively controlled: it must accept `outcome=timeout` and reject
`outcome=read`. In the scenario that predicate is checked after RV3-O1 and RV3-O2 and after the
exactly-one-record assertion. A control that does not hold is a setup error. The client's reply is the
exchange control: a timeout that never ran must not produce it.

**Limits, stated.** (i) The schedule is a fake supplied through the public `recvTimeoutRaw` parameter; it
arms no live timer and no clock is read. The scenario observes the delivery of the expiry, not the timer's
deadline arithmetic or a live-clock race. (ii) It uses one connection, so RV2 is the multiple-request and
two-loop statement. (iii) The chain is the same public scheduling control as RV2.

## RV4 — a pinned awaited receive overlaps generic work stolen from the owning worker's ring

**Actor.** The compiled caller of public `Runtime.serveGroupCarriers` and the executor's public queue
operations on two carriers, plus the existing loopback client fixture.

**Boundary.** `nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV4`, observing the caller's parsed
connection record, the client's exact echo and end of stream, and the process exit status. No external
service, model, or live clock is used; the existing two-carrier executor and local socket fixture are the
control shape.

**Prerequisite.** At this base the fixture stops before compiling and reports a prerequisite (exit `2`).
RV4 needs `Runtime.Io.recvOnRegistered`'s registration acknowledgement and handler context, which
`PinnedConn.awaitLeaf` does not expose: it hands over a completion callback and no task, cell, token,
context or route. The `Then` below is preserved as the scenario's intended outcome and is not reached or
counted as a pass.

**Given.** The fallback group route runs with `count = 1`, so worker 0 accepts the one connection, and the
worker-0 `queueChain` occupies its owner-local LIFO slot. The handler uses public
`Runtime.Io.recvOnRegistered c 256`; its registration callback signals `readArmed` only after the native read
has been accepted by the loop and before the EAsync receive parks. The caller waits for `readArmed`, then
submits one generic `Task.Item` with `Sched.Executor.submitInto 0` into worker 0's ordinary ring. The generic
`Task.Async` records `genericStartTid`, registers a continuation on an unresolved `Task.Join` start gate, and
signals `genericParked` only after that registration. The caller's external `rv|send=1` readiness token is
emitted only after `readArmed` and `genericParked`. Worker 0's chain keeps the ring item from being taken
locally, so worker 1 steals it. Both caller waits are asynchronous; neither carrier is blocked.

**When.** After the caller publishes its ready address, the loopback client connects. It then waits for the
caller's external `rv|send=1` readiness token; once the token appears it sends exactly `rv-1\n`, reads the
exact echo, and waits for EOF. This is the only action in `When`; handler, accept, task and executor
operations belong in `Mechanism`.

**Then.** The fixture requires one generic ring-item start and one connection record, with the client
receiving the exact echo followed by EOF. The same parsed connection record carries `acceptedLoop`,
`firstStepTid`, `recvResumeTid`, `receivedHex`, `receivedLen`, `sendResumeTid`, `sendHex`, `sendLen`,
`genericStartTid` and `genericWorkTid`. The fixture asserts, in this order:

- **RV4-O1 — the generic ring item started on the other carrier.** Its `genericStartTid` differs from
  `acceptedLoop`.
- **RV4-O2 — the awaited receive resumed on the accepted connection's loop.** On the same record,
  `recvResumeTid` equals `acceptedLoop`, checked before the first-step and send relations.
- **RV4-O3 — the handler's first step ran on that loop.** On the same record, `firstStepTid` equals
  `acceptedLoop`.
- **RV4-O4 — the awaited send resumed on that loop.** On the same record, `sendResumeTid` equals
  `acceptedLoop`.
- **RV4-O5 — the generic work ran on the other carrier.** `genericWorkTid` differs from `acceptedLoop`.
- **RV4-O6 — the exact request bytes were received and echoed.** The record's `receivedHex`/`receivedLen`
  are the five bytes of `rv-1\n` (newline included), its `sendHex`/`sendLen` are the payload it actually
  passed to send, and the client's `sentHex`/`sentLen`, `replyHex`/`replyLen` and `eof=1` carry the same
  bytes through the end of the stream; no extra or trailing byte is accepted.

The record's ordering is the point: the receive continuation's owner relation is checked before any other
owner-route equality, so a mismatch there is the scenario's own assertion rather than a first-step or send
failure. A caller that fails, exits non-zero or outlives the watchdog, a client that receives an empty
reply, or a missing `rv|send=1` grant is a setup error; a wrong non-empty reply is an assertion. After the
caller reports completion and the client exchange, an absent, repeated or malformed record is the
scenario's own Then, like one of the relations above.

**Mechanism.** The accept route installs the accepting worker's pinned enqueue before the body's first step,
so the body starts on worker 0 and its awaited receive resumes there. `recvOnRegistered` runs its callback
through the native submission path, which is what gives the caller a public registration barrier without a
new hook. Worker 0's chain keeps taking its own LIFO slot, so the generic ring item is available only to
worker 1's steal. The generic task registers on the start gate and parks; the caller emits `rv|send=1` only
after it has seen `readArmed` and `genericParked`, and the client sends only after the token appears. When
the receive continuation enters on worker 0 it records `recvResumeTid` and the exact bytes received,
releases the start gate through `ctx.resumeShared`, and suspends on an acknowledgement gate. Worker 1 runs
the generic work step, records `genericWorkTid`, and resolves the acknowledgement through the handler's saved
`ctx.resume`, returning the handler continuation to its own route before it sends the echo. The send
continuation records the bytes actually passed to `send`, not a copy of the receive field, and the client
reads the whole wire reply through EOF. A route that
instead used the registering step's shared inject would hand the receive continuation to worker 1 while the
chain keeps worker 0 on its own slot, so the record's thread relation makes the difference observable. This
is a barrier-controlled overlap, not a timing claim.

**Controls, in this invocation.** The same shape parser is exercised on a well-formed overlap record and on
near misses it must reject: a record with no `recvResumeTid`, one with no `genericStartTid`, one with a
non-numeric `genericWorkTid`, one with no `receivedHex`, and one with no `sendHex`. A control that does not
hold is a setup error. The generic start, the generic work and the client exchange are the overlap
controls: a generic item worker 0 took itself, or a client that sent before the item parked, does not
produce the required record.

**Limits, stated.** (i) The scenario asserts one steal from one ring and one connection, not a distribution
across carriers or a steal order. (ii) It asserts that the generic work ran on the other carrier during the
suspended continuation; it does not assert a duration or a timer. (iii) No live clock is read and no
assertion consumes elapsed time. (iv) The chain is the same public scheduling control as RV2 and RV3, with
its successor placed at the start of each step so the resumed continuation reaches worker 0 rather than
being displaced behind it.

## RV5 — an awaited receive and send stay on the loop that accepted their connection

**Actor.** The compiled caller, acting as a client of `Runtime.serveGroupCarriers` with a
`Runtime.PinnedConn → Runtime.Pinned Unit` body, `Runtime.PinnedConn.recv` and `Runtime.PinnedConn.send`,
plus one loopback client that sends one request and keeps the connection open for the reply and the
server's close.

**Boundary.** `nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV5`, which observes the caller's
one connection record, the client's echo and end of stream, and the caller's exit status. The caller starts
the same `Runtime.serveGroupCarriers` group with `count = 1` and the fallback route, so the first connection
is accepted by worker 0.

**Given.** Two carriers, the chain in worker 0's LIFO slot, and the fallback group route with `count = 1`, so
the first connection is accepted by worker 0's loop. The body runs as a `Pinned Unit` computation on the
connection's owner; its owner-side thread readings go through the public `PinnedConn.awaitLeaf` seam. The
caller publishes its ready address before the client connects.

**When.** One loopback client connects after the caller publishes its ready address, sends one request
`rv-1\n`, reads the exact echo, and waits for the caller to close the connection.

**Then.** The `RV5-O*` identifiers are stable semantic labels, not shell execution order. The fixture checks
the record's receive, first-step and send thread relations before it binds the client's exact-byte
exchange, so it reaches them in the order O2, O3, O4, O1, asserting from the record and the client log:

- **RV5-O2 — the awaited receive resumes on the accepted connection's loop.** On the record,
  `recvResumeTid` equals `acceptedLoop`.
- **RV5-O3 — the handler's first step runs on that loop.** On the same record, `firstStepTid` equals
  `acceptedLoop`.
- **RV5-O4 — the awaited send resumes on that loop.** On the same record, `sendResumeTid` equals
  `acceptedLoop`.
- **RV5-O1 — one request was served once, byte for byte.** Exactly one connection record exists; its
  `receivedHex`/`receivedLen` and `sendHex`/`sendLen` are the exact five bytes of `rv-1\n` (newline
  included) that the handler received and passed to send, and the client log's `sentHex`/`sentLen`,
  `replyHex`/`replyLen` and `eof=1` carry the same bytes through the server's end of stream.

A connection failure or a client that receives an empty reply is a setup error; a wrong non-empty reply is
the scenario's assertion. After the caller reports completion and the client exchange, a missing, repeated
or malformed record is the scenario's own Then, like one of the four relations above; an echo, trailing
byte or end of stream that does not match is also the scenario's Then.

**Mechanism.** The connection body is a `Pinned Unit` computation over its `PinnedConn`. It records the
connection's `PinnedConn.acceptedLoopId?` and its own first-step thread, then awaits `PinnedConn.recv pc 256`
repeatedly, accumulating the chunks until the request line's `\n` arrives; the public receive promises only
up to the requested bytes, so one chunk is not a complete request. `recvResumeTid` is the thread observed
after the read that completes the line, and `receivedHex`/`receivedLen` are the accumulated request bytes;
those same bytes go through an awaited `PinnedConn.send`, which records `sendStatus=ok` when the write
completed and `sendStatus=error` when it failed; `sendResumeTid` is the thread observed after it, with
`sendHex`/`sendLen` the bytes actually passed to send. The scenario requires `sendStatus=ok` before it binds
the client's reply, so a failed send is its own assertion rather than a missing reply; a record whose send
status is absent or outside `ok`/`error` is malformed. An end of stream before the delimiter produces
the record's `recvStatus=eof` incomplete-request shape instead, with no send. The pinned operations check that
the running step is the connection's owner and resume through the route the pinned serving route installed on
the connection. A group listener installs the accepting worker's pinned lane on the connection before its
body starts, so the read completions that arrive on the native loop and the write completion that follows
are enqueued for worker 0, and its native loop is woken to take them.
A route that instead used the registering step's shared inject would hand the continuation to worker 1
while the chain keeps worker 0 on its own slot, so the record's thread relation makes the difference
observable. The chain drives worker 0's loop across the suspension, so the read and write submissions are
applied even while the handler is parked, and the body's return ends the exchange with the server's close;
the client reads the reply through EOF rather than up to the first newline.

**Limits, stated.** (i) The scenario uses one request and one connection; RV2 and RV3 are the blocked
multiple-request and expiry statements. (ii) It does not assert `sendAll`, shutdown or close
placement, only the single awaited send that carries the echo. (iii) No live clock is read and no assertion
consumes elapsed time. (iv) The chain is the same public scheduling control the blocked RV2–RV4 descriptions
specify.

## RV6 — the public driver takes work that only the pinned lane holds

**Actor.** The compiled caller of the public `controls` scenario, invoking the worker-0 executor driver and
the public pinned-enqueue operation.

**Boundary.** `nix develop -c bash tests/raw-vm-multi-carrier-contract.sh RV6`, which observes only the
compiled caller's `rv6` records and its exit status. The caller runs in-process: no listener, carrier, client,
external service, model or live clock is involved.

**Given.** A fresh executor whose worker-0 pool, LIFO slot and shared inject are empty. Nothing is staged in
any other lane.

**When.** The caller stages marker `701` only on worker 0's pinned lane and invokes public
`Sched.Executor.takeReport` once; it then stages a distinct marker `702` only on that lane and invokes public
`Sched.Executor.take` once.

**Then.** The fixture parses one `rv6|takeReport|` record and one `rv6|take|` record and validates their
shape without rejecting an absent result or an absent source label; the staged marker identifies each record.
It then asserts, in this order:

- **RV6-O1 — public `takeReport` returned the pinned-only item.** On the report record, `returnedItem` equals
  `inputMarker` (`701`).
- **RV6-O2 — that report names the pinned lane as the source.** On the same record, `reportedSource` is
  exactly `.pinned`.
- **RV6-O3 — public `take` returned its pinned-only item.** On the take record, `returnedItem` equals its
  own `inputMarker` (`702`).

A caller that fails, exits non-zero, outlives the watchdog, or does not reach `rv6|done=1` is a setup error.
After the done marker, a missing, repeated or malformed record is the scenario's own Then, like a relation
above. The returned-item relation is checked first, so a report that yields nothing fails there and the
source-name relation cannot mask it.

**Mechanism.** `Sched.Executor.pushPinnedRaw 0` places the marker on the owner-only lane; the pool, the LIFO
slot and the shared inject stay empty, so the lane is the only ready source. The pre-correction driver's
`takeReport` reads the pool and then the shared inject and never the lane, so it returns no item and its
decision carries the ordinary kind; the corrected driver consults the lane and reports the pinned source,
and `take` delegates to `takeReport`, so it returns the second marker through the same path. The caller
renders an absent result as `<none>` and the decision's source name as the last `.`-separated component of
the rendered name, prefixed with `.`. It therefore names no `Sched.Served` constructor and the same source
compiles against both the pre-correction enum and the corrected one; on the corrected tree that text is
`.pinned`.

**Limits, stated.** (i) The scenario observes only worker 0's public driver operations; it makes no claim
that a caller can take another worker's owner-only lane. (ii) It stages one item per call, so it does not
assert a multi-item lane's order or alternation. (iii) It uses no network, carrier, model or clock, and reads
no elapsed time.

## What this contract does not claim

- **The ordinary exclusive route.** A plain `Listener.bind` listener keeps the shared delivery, so its
  handler is a carrier step rather than a loop thread. That behavior is unchanged. The group fields
  (`acceptedLoop`, the group route record) appear only when the explicit group route is selected.
- **The model's pinned lanes.** The per-carrier lane state and the invariants over it in
  `LeanIn/Model/Multi.lean`, and the executor snapshot's projection of it, are statements about the model's
  reachable states. They are not an observable of the socket boundary, and this contract makes no executable
  claim about them.
- **Reuseport route selection and distribution.** RV5 selects the fallback acceptor explicitly; RV2–RV4
  would select the same route but are prerequisite-blocked. The owner-placement guarantee is for the explicit
  `Runtime.serveGroupCarriers` wrapper, which installs the connection's delivery route before the body starts
  on either `.handoff` or `.reuseport`; this contract does not force reuseport, expose a worker index, or
  assert kernel hashing, route selection or distribution. Those remain covered by the existing per-loop route
  contract and focused source review only.
- **A live-clock stall deadline.** RV3 is the intended timeout-delivery statement, prerequisite-blocked at
  this base: its deadline is a fake schedule
  that stores the fire action, which the caller invokes explicitly. `Runtime.Io.recvStall` arms its timer
  through the driver's own sweep, which reads `IO.monoNanosNow`, so its owner-routed push is checked by
  focused source and type review rather than by a live-clock scenario here; this contract adds no
  injectable clock and no live-clock assertion.
- **The C2 race itself.** RV1 is a normal-path concurrency contract: it asserts the cross-carrier relations
  on ordered phases, not the outcome of two threads unsynchronized on shared state. Its green result on the
  exact base is a control, not evidence that synchronization is needed or effective. The raw-cell state,
  the sleep unregister slot and `Task.Cancel.flag` synchronization, and the callback-outside-lock boundary
  are checked by focused source and proof review; no assertion here, and no timeout, is evidence about
  that race.
