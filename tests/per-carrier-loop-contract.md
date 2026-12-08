# Per-carrier loop contract

Every carrier owns and drives a shim loop context of its own, and the carrier capability reports,
per carrier, the owner that adopted the loop and how much native poll work that owner has done. This
contract observes that promise through the public carrier surface while two one-shot signal waits are
registered and delivered one after the other: each wait is queued in a named worker's own LIFO slot
before the carriers start, that waiter queues a readiness successor back into the same slot as it
submits its watch, a caller-held gate keeps the second registration behind the first, the fixture
delivers one process signal after the worker's own row reports two completed poll advances, and the
row the capability returns is read while both carriers are live.

SC29 uses the same fixture and command shape with `SC29` as the argument; it queues one readiness
task per worker before the public parallel entry runs and reads the complete list of rows that entry
returns, with no signal and no listener.

SC30 uses the same fixture and command shape with `SC30` as the argument; it queues one readiness
task per worker, holds the program at a fixture-controlled gate while both carrier threads are probed
with `tgkill(tgid, tid, 0)`, then releases the gate and probes every carrier id `Carriers.tids`
reports after the public call returns.

SC31 uses the same fixture and command shape with `SC31` as the argument; it arms one one-shot
harness-clock timer on each of two workers before the public parallel entry starts, runs that entry on
a dedicated local task, and advances the local harness clock from the caller's own thread to the two
successive deadlines — observing worker `0`'s fire before advancing to worker `1`'s, and reading each
timer's own callback count to show its one-shot fire ran exactly once.

SC32 uses the same fixture and command shape with `SC32` as the argument; it runs the public entry
`Runtime.runCarriers e 1` with one carrier and a static harness clock that is never advanced, so the
carrier's teardown retires two future timers armed through the public `Clock.scheduleCancel` rather
than firing them. The same compiled caller runs twice: a no-throw control whose retirement
continuations only record their ids, and a target whose continuations record their ids and then raise
distinct sentinels. The fixture reads the synchronized callback log in invocation order and, in the
target, the error `Runtime.runCarriers` surfaced; it requires both callbacks exactly once and in
order, with the first logged callback's sentinel primary in that error and the later callback's
sentinel retained after it.

SC33 uses the same fixture and command shape with `SC33` as the argument; it first runs a positive fire
control on a static harness clock from the caller's own thread, with no carrier in existence, then enters the
public parallel entry with two carriers. Worker `0`'s queued task arms one future target through the public
`Clock.scheduleCancel` on that same clock, as that loop's first timer, and publishes the returned retirement
call. Worker `1`'s queued task then arms a second, distinct future sibling on its own loop, also as that loop's
first timer, before setting the target's `Task.Cancel` token and invoking the published target call
synchronously. The clock is advanced once for the control only and never for either carrier timer, so the only
possible target and sibling callbacks are retirements. The target's outcome and both timers' callback counts
and pending readings are snapshotted on the invoking thread immediately after the target retirement and before
the sibling's own cleanup, which is then invoked explicitly.

SC34 uses the same command shape with `SC34` as the argument but compiles no caller: it builds the existing
`server` executable and drives it as the actor described below. The server binds an ephemeral loopback port,
serves exactly one request on one carrier, prints the placement record its handler reads, and exits.

Command: `nix develop -c bash tests/per-carrier-loop-contract.sh SC28`. The fixture compiles a
temporary native caller against the library, starts it in the background, blocks on a read of the
pipe into which the caller writes each ready marker, sends `SIGTERM` to the pid it reads, waits for
it to exit, and asserts on the caller's stdout and exit status. The only external event is that
signal; the caller binds one unused `127.0.0.1` loopback listener and sends no traffic. No scenario
assertion or action consumes elapsed time: the waits are a condition-variable event, a blocking pipe
read, or a read-only poll-count spin. The `timeout` wrapper is a watchdog only, and its expiry is
reported as a setup error, never as the `Then`. SC34 runs no compiled caller: it starts the `server`
executable, reads the port it announces, sends its request, and observes the reply, the placement
record and the exit status.

## SC28 — a signal wait registered on each carrier is owned and driven by that carrier's own loop

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the
public carrier capability. The shell fixture is the second actor: the process that delivers each
signal after the caller publishes its ready marker.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC28`, which observes the
caller's stdout and exit status only: the records the caller prints, built from
`Runtime.startCarriers`, `Executor.spawnInto`, `Runtime.awaitSignal` and
`Carriers.loopObservations`. The caller invokes only these public APIs and never calls a private
`CarrierLoop` operation or a carrier-side driver directly: `Runtime.startCarriers` internally
starts the carrier workers, whose runtime threads drive the loops.

An invocation that does not run, prints no record, prints a malformed row, publishes no marker,
exits non-zero, or is bounded by the watchdog is a setup error, never the `Then`.

**Given.** One `Sched.Executor LeanIn.Task.Item 256 2` and `Runtime.Hooks.new`. One unused loopback
listener is bound on `127.0.0.1:0` and no traffic is sent; on the legacy path its bind is what
starts the default context's pump. A `Std.BaseMutex` gate is created and held by the caller. One
signal task per worker is built and placed in that worker's LIFO slot with `Executor.spawnInto`
before any carrier exists. A task that has been taken from its slot queues a separate readiness
successor into that same slot with `Executor.spawnInto`, then arms its wait; worker `1`'s task first
takes and releases the gate, so its readiness successor is queued only after worker `0`'s wait
resolved. The successor records the thread the watch submission ran on immediately after that
submission and the suspension that follows it. Both carriers are then started over that executor
with `Runtime.startCarriers e 2`. Each carrier's row is read from `Carriers.loopObservations`, which
reports the worker index, the owner thread, the native context handle and the completed bounded
poll count for that carrier.

**When.** Two serial signal waits:

1. Worker `0`'s queued task queues a readiness successor into worker `0`'s own LIFO slot, then arms
   a one-shot `.sigterm` wait on the loop its step runs on: `Runtime.awaitSignal` submits the watch
   on that loop and suspends, and the worker takes the successor after that submission. The
   successor records the submission thread and signals the registration event. The caller parks on
   that event, reads worker `0`'s row, and then reads the row in a spin with no delay until its
   completed poll count has advanced twice past the value it held after the event — a poll that
   began before the submission can complete first, so two completed advances guarantee one poll
   began after it and applied the watch. It then writes its pid into the ready pipe, and the
   fixture, whose read of that pipe has been blocked, delivers `SIGTERM`. The signal task resolves
   with the signum, records it, signals the result event, and the caller parks on that event and
   reads the value.
2. The caller releases the gate. Worker `1`'s queued task takes it, releases it, then queues its own
   readiness successor and performs the same submission, two-advance and marker steps; the fixture
   delivers a second `SIGTERM`, and the caller awaits that result. The waits are serial because a
   legacy default context holds one signal waiter at a time, and the gate is what keeps worker `1`'s
   registration behind worker `0`'s delivery.

Both observation rows are read while both carriers are live, after both signals have resolved.
The carriers are stopped and joined and the listener is closed only for cleanup; no return order of
any multi-carrier entry is asserted. A failure before worker `1` has passed the gate releases it in
the caller's cleanup before the carriers are stopped and joined, so a setup failure is reported
rather than wedged by the fixture's own gate.

**Mechanism.** `Executor.submitInto` is unsuitable for this shape: it delegates to
`submitLocalRaw`, whose owner-made path explicitly owes no wake (`LeanIn/Sched/Executor.lean:316-330,533-535`),
so a submit to a parked worker cannot be relied on to reach its waiter. The tasks are instead
placed with `Executor.spawnInto` before startup in each worker's own LIFO slot
(`Executor.lean:332-341,347-355,542-543`; `Pool.lean:43-48,90-95`), and that slot is never stolen,
so each worker takes its own task on its first take. The taken task queues its readiness successor
through the same public `Executor.spawnInto`, and the same rule keeps that successor on the same
worker: it cannot be stolen, and it runs only after the watch submission has suspended the waiter.

**Then.** The caller prints exactly two records, one per worker, shaped as

```
carrierLoop|taskWorker=...|worker=...|registerTid=...|owner=...|handle=...|polls=...|signal=...
```

and the fixture asserts, from parsed fields:

- **SC28-O1 — the row belongs to the carrier the waiter was queued on.** Each record's `taskWorker`
  equals its `worker`, and the two rows are workers `0` and `1`, once each.
- **SC28-O2 — the registration thread is the loop's owner.** For each row,
  `owner == some:<registerTid>`: the thread that submitted the signal registration is exactly the
  thread the capability reports as that loop's owner. `registerTid` is the thread the readiness
  successor records when the same worker takes it, immediately after the submission and on the same
  worker thread that submitted it; `owner` is read from the same loop object the row reports, so a
  row that paired one carrier's owner with another's activity does not satisfy it.
- **SC28-O3 — the two carriers own distinct native loop contexts.** The two rows' `handle` values
  differ; a shared context would report one handle twice.
- **SC28-O4 — the owners have driven their loops.** Each row's `polls` is positive, and each
  awaited result's `signal` is `ok:15` — SIGTERM on this platform carried as the typed successful
  waiter result — so a watch that resolved without its loop ever running a bounded poll after the
  submission, or a row read before any loop work, does not satisfy the clause. The untyped source
  normalizes the same waits to `legacy:15` rather than the typed `ok:15`.

No clause asserts that the handles are nonzero, that the poll counts have a particular size, or
that the signal values appear together in the record text: each operand is bound to its own field
and to the source the clause names.

**Controls, in the same invocation.** The row detector is exercised before the invocation on a
well-formed pair, on the same pair in the other order, and on six near misses it must reject: an
owner that is not the registration thread, one native handle for both carriers, a zero poll count,
an awaited result that is not SIGTERM, a row whose `taskWorker` is not its `worker`, and a single
row. A control that does not hold is a fixture defect, reported as a setup error separately from
the `Then`.

**Why.** A signal wait registered by a carrier's step is registered on the loop that step is
running on, and the shim's watcher is applied by that loop's own driver. When every carrier owns a
loop, the registration thread, the loop's recorded owner and the native context handle are all
readings of one carrier's loop, and a count of bounded polls is a reading of that same loop having
run. Binding the registration thread to the row's owner is what tells a per-carrier loop from a
shared default context: under a shared context the registration thread is a carrier, the owner the
capability reports is the default pump, and the two do not agree. The two completed advances after
the readiness event bind that loop activity to the submission rather than to a poll that may have
begun before it. The two serial signals are what let one legacy default signal waiter serve each
delivery in turn without the scenario claiming more than one watch on that context.

**Limits, stated.** (i) The listener is bound but never connected to; it exists so the legacy path
has a pump, and it is not an assertion about sockets. (ii) The registration and result waits are
one-shot events — a flag under a lock, with a condition variable to park on — and each marker is a
blocking pipe write paired with the fixture's blocked read, so a lost wake parks rather than
returning a reading. The poll-count wait is a read-only spin over `Carriers.loopObservations` with
no delay, until two completed advances have been seen. The invocation's watchdog bounds a hang and
reports its expiry as a setup error, never as the `Then`. (iii) The poll counts are read after each
readiness event, and the check waits for two more completed advances; `polls` is a count of
completed bounded polls, and no scenario assertion consumes elapsed time or measures how long a poll
took. (iv) The handles
are compared only for distinctness; the contract claims nothing about their numeric value. (v) The
scenario queues to each worker in turn rather than running a live multi-carrier schedule; what it
reads is each carrier's own loop identity and activity while a watch it queued is armed and
delivered.

## SC29 — `runCarriers` p=2 starts two distinct owner-bound loops, each with a returned native poll

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the
public parallel entry.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC29`, which observes the
caller's stdout and exit status: the records the caller prints are built from
`Runtime.runCarriers` and `Carriers.loopObservations` on the carriers it returns. `Executor.spawnInto`
places each readiness task. The caller invokes only these public APIs and never calls a private
`CarrierLoop` operation or a carrier-side driver directly: `Runtime.runCarriers` internally starts
the carrier workers, whose runtime threads drive the loops.

An invocation that does not build or run, does not return the program's sentinel, exits non-zero, or is
bounded by the watchdog is a setup error, never the `Then`. Once the sentinel is printed and the process
exits 0, a missing, repeated, malformed or mismatched row is a `Then` failure: the observation the scenario
asks for was not produced in the claimed relation, so the clause that binds it does not hold.

**Given.** One `Sched.Executor LeanIn.Task.Item 256 2`. Before the entry runs, one readiness task is
placed in worker `0`'s LIFO slot and one in worker `1`'s with `Executor.spawnInto`; the queued worker
index is the fixture's only input for each task. Each task records in a cell keyed by the worker it was
queued on the thread it actually ran on, then signals its own one-shot condition-variable event. No
signal, socket, network, live clock or external service is involved.

**When.** `Runtime.runCarriers e 2 program` once. The program awaits both readiness events and returns
the sentinel `424242`. That is what keeps the observations from being read until both carriers have
taken their own readiness task; the sentinel is a completion guard, not an outcome of the scenario.

**Then.** The caller reads the full list `Carriers.loopObservations` returns and prints one record per
element, in the order the capability reports them, shaped as

```
carrierRun|worker=...|taskTid=...|owner=...|handle=...|polls=...
```

where `worker`, `owner`, `handle` and `polls` are read from that returned row, and `taskTid` is the
thread recorded in the fixture cell for the row's own `worker` index — or `none` when no readiness task
was queued on that index. The fixture asserts, from parsed fields, over the complete list:

- **SC29-O1 — the list holds exactly one row for each carrier.** There are exactly two records, and the
  `worker` values they report are `0` and `1`, once each: a missing, repeated or extra observation row
  does not satisfy the clause. The count is taken over every record the caller emits, so an additional
  row cannot hide behind a positional read of the first two.
- **SC29-O2 — the row's owner is the thread of the readiness task queued on the row's worker.** For each
  row whose `worker` is `0` or `1`, the caller prints as `taskTid` the thread the task queued on that
  worker recorded in its own cell; the record must satisfy `owner == some:<taskTid>`. The cell is chosen
  by the row's own reported worker index rather than by its position in the list, so a row that names a
  worker other than the one whose task recorded the thread reports a `taskTid` that does not match its
  `owner`. A row whose worker index has no such cell carries `taskTid=none`, which no `owner` field can
  equal.
- **SC29-O3 — each row's loop has a returned native-poll call.** Each row's `polls` is positive: a
  bounded native-poll call returned on that row's own loop object, since the count is incremented after
  the call returns. The clause asserts only that the count is above zero, not its size; it does not claim
  a native event fired or that loop initialization succeeded, and says nothing about timers, close or
  cancel.
- **SC29-O4 — the two carriers own distinct native loop contexts.** The two rows' `handle` values
  differ.

No clause asserts the handles' numeric value or anything about shutdown; the caller stops and joins
only for cleanup after every row has been read.

**Controls, in the same invocation.** The row detector is exercised on the complete list before the
invocation: on a well-formed pair, on the same pair in the other order, and on near misses it must
reject: an owner that is not the readiness task's thread, a record carrying an extra field, one native
handle for both carriers, a zero poll count, a row whose worker index has no readiness task, a pair that
repeats one worker, three records for a two-carrier run, and a single record. A control that does not
hold is a fixture defect, reported as a setup error separately from the `Then`.

**Why.** `runCarriers e 2` starts two carriers, one per worker. The promise this scenario checks at that
boundary is startup, ownership and first drive: the entry starts two loop contexts, each bound to the
thread that ran on its worker, and a bounded native-poll call returns on each owner-bound loop object
before the row is read. Under a shared default context the thread that ran on a worker is not the loop's
owner, every row reports the same handle `0`, and the capability cannot distinguish the carriers it
started. Binding each row's owner to the thread its own readiness task recorded is what tells per-worker
loop ownership from one shared context, distinct handles say the contexts themselves are not shared, and
a positive poll count says a bounded native-poll call returned on each of those owner-bound loop objects
rather than that a context was merely allocated.

**Limits, stated.** (i) The two readiness events are one-shot flags under a lock with a condition
variable to park on, so a lost wake parks rather than returning a reading; the watchdog bounds a hang
and its expiry is a setup error, never the `Then`. (ii) The program's sentinel is a completion guard:
without both readiness tasks the entry could not return, and the guard is not asserted as an outcome.
(iii) No assertion consumes elapsed time or measures how long a carrier poll took; SC29's poll claim is
only that each row's count is above zero, which names a bounded native-poll call that returned on that
row's loop object. It is not a native event, does not show that the loop's initialization succeeded, and
claims nothing about timers, close or cancel. (iv) The stop and join on the returned carriers are
cleanup only; SC29 asserts nothing about shutdown.

## SC30 — `runCarriers` returns only after the carrier threads it started have stopped

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the
public parallel entry, together with the shell fixture, which owns the event pipes the caller is held at
and takes the liveness readings.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC30`, which observes the caller's
stdout, its exit status, the two records the caller publishes into the fixture's event pipes, and the
fixture's `tgkill(tgid, tid, 0)` readings. The records are built from `Runtime.runCarriers` and
`Carriers.tids` on the carriers it returns; `Executor.spawnInto` places each readiness task. No private
loop operation and no `runCarriersWait` is called; the fixture makes no separate stop or join call before
capturing the post-return liveness, and the caller's cleanup follows those probes.

An invocation that does not build or run, publishes no gate or post-return record, exits non-zero, or is
bounded by the watchdog is a setup error, never the `Then`.

**Given.** One `Sched.Executor LeanIn.Task.Item 256 2`. Before the entry runs, one readiness task is
placed in worker `0`'s LIFO slot and one in worker `1`'s with `Executor.spawnInto`; each records in a
cell keyed by its worker the thread it actually ran on — the carrier thread — then signals its own
one-shot condition-variable event. The fixture creates the gate, release, post and resume event pipes
before starting the caller. No signal, socket, network, live clock or external service is involved.

**When.** `Runtime.runCarriers e 2 program` once. The program awaits both readiness events, publishes
`carrierGate|tgid=…|taskTid0=…|taskTid1=…` into the gate pipe — the calling process's tgid, which is
the main thread's thread-group id, and the two readiness-task threads — and then blocks on the release
pipe. With the program held there, the fixture probes both readiness-task threads with
`tgkill(tgid, tid, 0)`; both must be `live`. The fixture then writes the release pipe, the program
returns the sentinel `424242`, `runCarriers` returns, and the caller publishes
`carrierStopped|tgid=…|taskTid0=…|taskTid1=…|returnedTids=…`, where `returnedTids` is the
comma-separated id list `Carriers.tids` reports, then blocks on the resume pipe. The fixture probes
every returned id with the same detector and requires each `absent`, and only then writes the resume
pipe; the caller's stop and join follow as cleanup.

**Then.** The fixture asserts, from the two records' own fields and its own probe readings:

- **SC30-O1 — the returned ids are exactly the two readiness-task ids.** `returnedTids` holds two
  distinct positive thread ids, and as a set they equal the two ids the caller recorded as the threads
  that ran the readiness tasks. The order `Carriers.tids` reports is not asserted.
- **SC30-O2 — the two readiness-task threads are live while the program is held at the gate.**
  `tgkill(tgid, tid, 0)` returns 0 for each of the two recorded task ids. This is the affirmative
  control: the same detector observes those threads when they exist.
- **SC30-O3 — every returned carrier id is absent after the public call returns.**
  `tgkill(tgid, tid, 0)` fails with ESRCH for each of the two returned ids, read after `runCarriers`
  returned and before the caller's cleanup.

The `Then` is the conjunction of the three, each operand read from its own record field or its own
probe. A probe that cannot be made, a malformed or missing record, a caller exit before the post-return
record, and a watchdog expiry are setup errors, not the `Then`.

**Controls, in the same invocation.** The liveness detector is exercised on the fixture shell's own
thread, which is live, and on a thread id no process can hold, which is absent. The `Then` detector is
exercised on well-formed readings and on the same readings in the other returned order, and on near
misses it must reject: a gate thread that was not live, a returned thread still live, an extra returned
id, a returned id that is not a readiness-task thread, and one thread id reported twice. A control that
does not hold is a fixture defect, reported as a setup error separately from the `Then`.

**Why.** The promise at this boundary is that `runCarriers` stops and joins its carriers before it
returns. `Carriers.tids` reports the carrier threads that were started, and each readiness task, queued
in its worker's own slot before startup, runs on its worker's carrier thread and records that thread, so
the returned ids identify the threads the entry started. With the program held at the gate the entry
cannot have returned, so both threads must exist; after the public call returns they must not. A build
that returns its result without stopping and joining leaves the carriers running, which the same
detector reads as live at the post-return probe. The join itself is not claimed from a dead thread id: a
separate source review reads the `Carriers.join` call and its await before the return.

**Limits, stated.** (i) The event pipes are the fixture's controls, not assertions: the caller's gate
write and release read are blocking FIFO operations, so the caller parks rather than spinning, and the
post-return hold keeps the caller's own cleanup from racing the probes. (ii) `tgkill(tgid, tid, 0)`
observes that a thread exists; it does not show that the thread was joined, and no clause claims the
join from a dead id. A thread id can be reused, but the process starts no thread after the join, so the
post-return probe is not read against a recycled id. (iii) The tgid is the caller's process id, which
is the main thread's thread-group id; the two readiness-task threads are read from the caller's own
cells. (iv) The program's sentinel is a completion guard, not an outcome; the stop and join after the
resume pipe are cleanup only. Partial startup failure before `startCarriersFrom` returns a `Carriers`,
and a worker that dies before `noteFinished` leaves `e.waitFinished` unresolved, are recorded residuals
outside this contract and are not claimed here. (v) No assertion consumes elapsed time; the `timeout`
wrapper bounds a hang and its expiry is a setup error.

## SC31 — a harness timer armed on a carrier is fired by that carrier's own loop

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the public
parallel entry with a harness clock installed. The shell fixture builds and invokes the caller and reads its
stdout and exit status.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC31`, which observes the caller's
stdout and exit status only: the records the caller prints, built from `Runtime.runCarriersWait e 2 program`
and its returned `(Carriers, value)` — the public entry at `LeanIn/Runtime/Multi.lean:55-101` — the
`CarrierLoopObservation` rows `Carriers.loopObservations` returns for those carriers
(`LeanIn/Runtime/Basic.lean:163-185,293-302`), and the threads, virtual readings and callback invocation
counts the timer fire callbacks record through the public `Clock.schedule` on a `Runtime.HarnessClock`
(`LeanIn/Runtime/Clock.lean:54-67,317,363,389`). The observations are read after the public call has stopped
and joined the carriers. The caller invokes only these public APIs and never calls a private
`CarrierLoop` operation or a carrier-side driver directly: `Runtime.runCarriersWait` internally
starts the carrier workers, whose runtime threads drive the loops and are joined before it returns.

An invocation that does not build or run, returns no sentinel, exits non-zero, or is bounded by the watchdog
is a setup error, never the `Then`. Once the sentinel is printed and the process exits 0, a missing, repeated,
malformed or mismatched timer record is a `Then` failure: the observation the scenario asks for was not
produced in the claimed relation, so the clause that binds it does not hold.

**Given.** One local `Runtime.HarnessClock.new` and one `Runtime.HarnessClock.clock` instance shared by both
timers, and one `Sched.Executor LeanIn.Task.Item 256 2`. Exactly one one-shot public `Clock.schedule` timer is
armed on each distinct worker: before the carriers exist, one arm task is placed in worker `0`'s LIFO slot and
one in worker `1`'s with `Executor.spawnInto`; the worker index it was queued on is its only input. The arm
task on worker `0` arms a timer for 1 ms and the one on worker `1` for 2 ms, each with a fresh `Task.Cancel`,
and each signals its own one-shot arm event after the arm returns. Each timer owns one fire cell — its
callback invocation count and, once it has run, the thread and reading of its first invocation, under one
`Std.Mutex`/`Std.Condvar` — and one `Task.Join` handle, in the existing `Std.Mutex`/`Std.Condvar` idiom. A
fire callback reads its own `IO.getTID` and `HarnessClock.now`, then counts that invocation under its timer's
cell lock: on the first invocation only it keeps that thread and reading, wakes the timer's waiter, and
resolves the timer's handle; a later invocation raises the count and changes nothing else, so neither the
first reading nor the handle is written twice. No signal, socket, network, live-clock read, wall sleep,
external service or test-only hook is involved; nothing is written outside the caller's own memory and the
fixture's stdout.

**When.** The caller starts `Runtime.runCarriersWait e 2 program` on one dedicated local `_root_.Task`, so its
own thread is free, and waits for both arm events. It then advances the same harness clock once with
`Runtime.HarnessClock.advance`, to the earlier pending deadline, and waits for worker `0`'s timer to have fired
once — the only deadline due there; it advances once more, to the later deadline, and waits for worker `1`'s
timer to have fired once. The advance calls are the only motion of the clock. The program the entry runs awaits
both `Task` handles asynchronously — each resolved by its own timer's first fire — and then returns the sentinel
`424242`; it never blocks a carrier, and the public call returns only after both first fires have been recorded
and the carriers have been stopped and joined. `runCarriersWait`'s internal bounded `IO.sleep 1` poll is
implementation detail and no assertion reads it.

**Then.** The caller prints one record per timer, shaped as

```
carrierTimer|fireWorker=...|worker=...|fireCount=...|fireTid=...|owner=...|fireInstant=...
```

where `fireWorker` is the worker the timer's arm task was queued on, `fireCount` is how many times that timer's
callback was invoked, `fireTid` and `fireInstant` are the thread and the virtual reading recorded on its first
invocation, and `worker` and `owner` are read from the returned `Carriers.loopObservations` row whose
`workerIndex` equals `fireWorker` — or the record is `carrierTimerMissing|fireWorker=...` when that row is
absent or that timer's callback never ran. `owner` is that same row's `CarrierLoopObservation.ownerTid`, and
`fireTid` is the thread the callback read with `IO.getTID`. The fixture asserts, from parsed fields:

- **SC31-O1 — the record is the carrier the timer was armed on, and each timer fired once.** Each record's
  `worker` equals its `fireWorker`, and there are exactly two records, for `fireWorker` `0` and `1` once each:
  a missing, repeated or extra timer record does not satisfy the clause. Each record's `fireCount` is exactly
  `1`, read from that same timer's own cell: the callback of a one-shot timer was invoked once, and a count of
  `0` or of more than one does not satisfy the clause. The count is what states the cardinality; the number of
  output records states only that each timer produced a record.
- **SC31-O2 — the timer fired on the loop's owner.** For each record, `owner == some:<fireTid>`: the thread
  that ran the fire callback is exactly the thread the capability reports as the owner of the returned loop
  row for that timer's worker. Both operands come from that same record — `fireTid` from the timer's own cell,
  `owner` from the observation row selected by the record's own `fireWorker` — so a record that paired one
  carrier's fire with another carrier's owner does not satisfy it.
- **SC31-O3 — each timer fired at its own successive deadline.** The record for `fireWorker=0` carries
  `fireInstant=1000000` and the record for `fireWorker=1` carries `fireInstant=2000000`: the caller waited for
  worker `0`'s fire before advancing to the second deadline, so a fire read at the other deadline, or at
  another instant, does not satisfy it.

No clause asserts a poll count, a native handle, an order of the records, or the order in which callback
invocations arrived; each operand is bound to its own field and to the row or cell the clause names.

**Controls, in the same invocation.** The timer-row detector is exercised before the invocation on a
well-formed pair whose two records each carry `fireCount=1`, on the same pair in the other order, and on near
misses it must reject: a firing thread that is not the row's owner, a record whose `worker` is not its
`fireWorker`, a record whose `fireInstant` is the other worker's deadline, a record whose `fireCount` is `0`, a
record whose `fireCount` is `2`, and a single record. A control that does not hold is a fixture defect,
reported as a setup error separately from the `Then`.

**Why.** The promise is that a harness deadline armed by a step running on a carrier belongs to that carrier's
loop, and that loop's owner fires it. Under a clock that keeps every deadline in one list and fires it from the
thread that advances the clock, the callback runs on the advancing caller's thread while the row's owner is the
carrier's thread, and the two do not agree. Binding the firing thread to the owner the same returned row
reports is what tells a per-carrier harness deadline from a caller-fired one. The two successive advances, each
observed before the next, tie each fire to its own deadline rather than to a list order or to timing.
`Clock.schedule` is a one-shot arm, so the contract also claims the callback's cardinality: the timer's cell
counts every invocation under its lock, and the first invocation's thread and reading are kept rather than
overwritten, so a duplicate invocation is counted instead of overwriting the pair the other clauses read.
Because the rows are read after the public call has stopped and joined the carriers, no invocation of those
loops can run after the read, and the count is the callback's total.

**Limits, stated.** (i) The two arm waits and the two first-fire waits are one-shot controls under a lock with
a condition variable to park on, so a lost wake parks rather than returning a reading; the watchdog bounds a
hang and its expiry is a setup error, never the `Then`. (ii) The sentinel is a completion guard: without a
first fire from each timer the program could not return it, and it is not asserted as an outcome. (iii) No
assertion consumes elapsed time or reads a live clock; `HarnessClock.advance` moves a virtual instant
synchronously and its result is not asserted. The reading the callback records is the public
`HarnessClock.now` value, whose unit is the monotone nanosecond reading `Clock` documents, so the two expected
values are the 1 ms and 2 ms deadlines armed from instant zero (`LeanIn/Runtime/Clock.lean:54-60,79-93`). (iv)
Nothing is claimed about shutdown: the public entry's own stop and join are the boundary's completion, and the
caller performs no separate stop or join. (v) The timers are one per worker and one-shot; the contract says
nothing about a second deadline on a loop, about cancellation, or about a timer armed on a thread that owns no
loop. A run whose parsed `fireCount` is not `1` is the `Then` failing, not a setup error; only the detector's
own controls are reported as fixture defects.

## SC32 — a throwing timer retirement during carrier teardown does not hide the retirements after it

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the public
parallel entry `Runtime.runCarriers` with one carrier. The shell fixture builds the caller and invokes it
twice, once in the no-throw control mode and once in the target mode.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC32`, which observes the caller's
stdout and exit status only: the records the caller prints, built from one `Runtime.runCarriers e 1 program`
call per invocation and its returned `Carriers`/error (`LeanIn/Runtime/Basic.lean:473-501`), the public
`Clock.scheduleCancel` of the `Runtime.HarnessClock.clock` the caller installs
(`LeanIn/Runtime/Clock.lean:60-67,323,395`), and the retirement continuations the carrier's own teardown runs
(`Basic.lean:229-239,258-267`; `Io.lean:713-740,1307-1315`). No live clock, socket, network, external
service, private `CarrierLoop` operation (including `abortAll`) or test-only hook is reached.

An invocation that does not build or run, prints no baseline header, exits non-zero, or is bounded by the
watchdog is a setup error, never the `Then`. The no-throw invocation is a control: one that does not hold is a
fixture defect, reported as a setup error. In the target invocation, once the caller exits 0, a callback-log
or surfaced-error reading that does not hold the stated relation is the `Then` failing.

**Given.** One `Sched.Executor LeanIn.Task.Item 256 2` and one `Runtime.HarnessClock.new` with its
`Runtime.HarnessClock.clock`, never advanced, per invocation; one carrier is started by
`Runtime.runCarriers e 1`. The program the entry runs arms two future one-shot timers through the public
`Clock.scheduleCancel` — 1000 ms and 2000 ms from virtual instant zero, each with a fresh `Task.Cancel` —
with an inert `fire` and a retirement continuation. The continuation appends its own unique id (`alpha` or
`beta`) and its own distinct sentinel to one `Std.Mutex`-guarded log, keeping the sequence number the append
wrote; in the target mode it then raises `IO.userError` with its sentinel, while in the control mode it
returns normally. A repeated continuation is therefore counted in the log rather than overwriting an earlier
entry. No signal, socket, live-clock read, wall sleep, external service or test-only hook is involved.

**When.** Two `Runtime.runCarriers e 1 program` invocations of the same caller. The program runs on the
carrier, arms both timers on that carrier's own loop, and returns the sentinel `424242`; the clock is never
advanced, so both deadlines stay pending and the carrier's teardown retires them instead of firing them. The
entry stops and joins the carrier, whose teardown runs the retirements. The control invocation's entry returns
after both continuations have returned; the target invocation's entry raises the error the teardown surfaced
through the join. The caller reads the log after the public call has stopped and joined the carrier, so the
log's order and its count are final, and prints one record per log entry.

**Then.** The caller prints, per invocation, one record per log entry, in logged order, shaped as

```
sc32Call|id=...|sentinel=...|seq=...
```

and the control prints `sc32ControlResult|sentinel=424242` when the entry returned, while the target prints
one `sc32Error|error=...` record carrying `toString` of the error the entry raised. The fixture asserts, from
parsed fields:

- **SC32-O1 — both retirement callbacks ran exactly once, in log order.** The target invocation's log holds
  exactly two `sc32Call` records, their `id` values and their `sentinel` values are distinct, and their `seq`
  values are `1` and `2` in that printed order. A dispatch that stops at the first throwing continuation
  leaves one timer unretired and produces one record, and a continuation that ran twice produces a repeated
  id or sequence, so neither satisfies the clause. The no-throw control is held to the same record shape and
  count by the same detector.
- **SC32-O2 — the surfaced error keeps the first callback primary and retains the later one.** The two target
  records are read in logged order; the error must name both of their `sentinel` values, the first of the two
  sentinels to occur in the error must be the first record's, and the second record's sentinel must occur
  after it. An error that carries only the first sentinel (the short-circuit shape), or that names the later
  callback's sentinel first, does not satisfy the clause. The primary is derived from the log rather than from
  the sentinel text, so the clause does not depend on which deadline the wheel retires first.

**Controls, in the same invocation.** Before the two runs, the callback-log detector is exercised on a
well-formed pair in both logged orders and on near misses it must reject: a repeated callback id, one
sentinel for both callbacks, a reversed sequence, a record with a missing field, a record with an extra field,
and a single record. The target detector is exercised on a two-sentinel error whose first failure is the first
logged callback's, and rejects a reversed order and an error carrying either sentinel alone. The no-throw
control run then exercises the same detector and the same public route on a real invocation: it must observe
both retirement callbacks exactly once and the entry must return the sentinel. A control that does not hold is
a fixture defect, reported as a setup error separately from the `Then`.

**Why.** A carrier's teardown retires every timer its loop still holds, and a retirement continuation that
throws must not stop the retirements after it: those timers would stay unretired and their waiters unresolved.
The no-throw control establishes that both retirements are reachable and observed on the same public route
when neither throws. The target then binds the log to the error the entry surfaced: the first logged callback
must be the primary failure and the later callback's failure must still be carried after it, so a teardown
that stops at the first throw is visible as both a missing callback and a missing later sentinel. Because the
clock is never advanced, a fire cannot produce either record, so each record is a retirement and not a
deadline.

**Limits, stated.** (i) A retirement continuation runs on the thread that invokes retirement, which here is
the carrier's own thread during its `finally`; the contract claims the continuation's cardinality and order,
not its thread's identity. (ii) Native `npUvCtxFree` refusal handling is source-reviewed, not forced here: a
carrier context owns only the shim's async wake, wheel-timer and signal handles, whose closes drain inside the
shim's bounded free, and no long-lived resolver operation is submitted on a carrier context. SC32 asserts only
the retirement failure the public entry surfaces. (iii) Parked-operation cleanup during teardown is not part
of this contract; it is deferred to the C8 final union's SC35. (iv) No assertion consumes elapsed time: the
harness clock is static and unadvanced, and the `timeout` wrapper is a watchdog whose expiry is a setup error,
never the `Then`. (v) The control and target are separate invocations of the same caller source; the
control's role is to show the same detector observes both retirements on the same route, not to assert a
different outcome.

## SC33 — retiring a timer on one carrier leaves a distinct sibling timer on the other loop pending

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the public
clock, executor and parallel-entry surfaces, together with the two carrier threads the entry starts. The shell
fixture builds and invokes the caller and reads its stdout and exit status.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC33`, which observes the caller's stdout
and exit status only: the records built from the public `Clock.schedule`, `Clock.scheduleCancel`,
`Runtime.HarnessClock.pending`, `Runtime.HarnessClock.advance`, `Sched.Executor.spawnInto` and
`Runtime.runCarriers e 2` (`LeanIn/Runtime/Clock.lean:60-67,83-97,240-259,331-333`;
`LeanIn/Runtime/Basic.lean:473-501`; `LeanIn/Sched/Executor.lean:332-341,347-355`). No private `Io`
cancellation operation is called; the caller directly invokes only public runtime, executor, clock and harness
APIs, and `Runtime.runCarriers` starts and drives both carrier loops; no live clock, `IO.sleep`, `network` or
`runCarriersWait` is used.

An invocation that does not build or run, prints no control, target or sibling record, exits non-zero, or is
bounded by the watchdog is a setup error, never the `Then`. Once the caller exits 0, a missing, repeated,
malformed or mismatched record is a `Then` failure: the observation the scenario asks for was not produced in
the claimed relation, so the clause that binds it does not hold.

**Given.** One `Sched.Executor LeanIn.Task.Item 256 2`, one `Runtime.HarnessClock.new` with its
`Runtime.HarnessClock.clock` shared by the control, the target and the sibling, and, before any carrier
exists, one control `Task.Cancel` and one control fire cell. The caller arms the control with
`Clock.schedule` at 1 ms and a fire callback that counts its own invocation under a `Std.Mutex`, reads
`HarnessClock.pending` while it is armed, advances the clock once with `HarnessClock.advance`, and reads the
pending count and the fire count again. Then, still before any carrier exists, it creates the target's and the
sibling's separate `Task.Cancel` tokens, fire cells and retirement cells, plus the target's outcome cell and
the sibling's own result cell, and queues one arm task in worker `0`'s LIFO slot and one invoke task in worker
`1`'s with `Executor.spawnInto`. The arm task holds the target token, the target fire callback, and a target
retirement continuation that counts its own invocation under a `Std.Mutex` and then raises
`IO.userError "SC33_SENTINEL_TARGET"`. The invoke task holds the sibling token, the sibling fire callback, and
a sibling retirement continuation that only counts its own invocation, so its cleanup cannot throw. The two
carriers then start over that executor with `Runtime.runCarriers e 2 program`; the program awaits a one-shot
`Task.Join` handle the invoke task resolves and then returns the sentinel `424242`. All coordination is a local
`Std.Mutex`/`Std.Condvar` event and the executor's own queues; no signal, socket, live-clock read, wall sleep,
external service or test-only hook is involved.

**When.** The control arm, one `HarnessClock.advance`, and the pending and fire reads happen on the caller's own
thread before the entry runs. Then the entry starts two carriers and the program. Worker `0`'s queued arm task
arms one future one-shot target 1000 ms from the control's virtual instant through `Clock.scheduleCancel` on
the shared harness clock. The target is the first timer armed on worker `0`'s loop; the task publishes the
returned retirement call into a shared cell under its own lock and signals a one-shot `Std.Mutex`/`Std.Condvar`
event. Worker `1`'s queued invoke task waits on that event, then arms one future one-shot sibling 2000 ms from
the same virtual instant through `Clock.scheduleCancel` on the same clock. The sibling is the first timer armed
on worker `1`'s loop and is a distinct timer from the target; both timers therefore carry the first local timer
identity of their own loop. After that arm the invoke task reads `HarnessClock.pending` as the before-retirement
count, sets the target's `Task.Cancel` token, and invokes the published target retirement call synchronously on
its own thread. Immediately after that call returns or throws it snapshots the target outcome and the target's
two callback counts, the target's after-retirement pending count, the sibling's own fire and retirement counts,
and the sibling's after-retirement pending count, and publishes the target record from that snapshot. Only then
does it invoke the sibling's own returned retirement call, capture that cleanup's outcome, snapshot the
sibling's retirement count and `HarnessClock.pending` after cleanup, publish the sibling record, and resolve
the program's handle. The clock is never advanced again, so both carrier deadlines stay future and no fire can
run.

**Then.** The caller prints three records, shaped as

```
sc33Control|fire=...|pendingArmed=...|pendingAfter=...
sc33Target|fire=...|onCancel=...|retire=...|pendingBeforeRetire=...|pendingAfterRetire=...
sc33Sibling|worker=1|fireAfterTargetRetire=...|onCancelAfterTargetRetire=...|pendingAfterTargetRetire=...|cleanup=...|onCancelAfterCleanup=...|pendingAfterCleanup=...
```

where the control's fields are read from its own fire cell and its two pending reads; the target's `fire` and
`onCancel` are the target's own callback counts snapshotted on the invoking thread, `retire` is `ok` when the
explicit target call returned normally and `error:<message>` when it threw, and `pendingBeforeRetire` and
`pendingAfterRetire` are the clock's pending counts read by the invoking thread before and after the target
retirement. The sibling's `worker` is the carrier worker that armed it, `fireAfterTargetRetire` and
`onCancelAfterTargetRetire` are the sibling's own callback counts in that same pre-cleanup snapshot,
`pendingAfterTargetRetire` is that snapshot's pending count, `cleanup` is `ok` when the sibling's own returned
call returned normally and `error:<message>` when it threw, and `onCancelAfterCleanup` and
`pendingAfterCleanup` are the sibling's retirement count and the clock's pending count after that cleanup. The
fixture asserts, from parsed fields:

- **SC33-O1 — the control fires once and its marker is retired by the advance.** Control `fire` is exactly
  `1`, `pendingArmed` is exactly `1`, and `pendingAfter` is exactly `0`: the same harness clock this scenario
  uses observes one real local fire, and its marker is present before and absent after the single advance.
- **SC33-O2 — the explicit target retirement runs the continuation once and synchronously raises its
  sentinel.** Target `fire` is exactly `0`, `onCancel` is exactly `1`, and `retire` is
  `error:SC33_SENTINEL_TARGET`: the returned target retirement call runs its continuation once and
  synchronously returns its sentinel. A call that returns normally, or one whose continuation does not run or
  runs twice, does not satisfy the clause.
- **SC33-O3 — exactly two carrier markers are live before the target retirement and one remains after it.**
  With the control's marker already retired, the two live markers are the target's and the sibling's: target
  `pendingBeforeRetire` is exactly `2`, target `pendingAfterRetire` is exactly `1`, and sibling
  `pendingAfterTargetRetire` is exactly `1`. Since only those two carrier timers exist, the one marker left
  after the target retirement is the still-live sibling's.
- **SC33-O4 — the target retirement leaves the sibling's own callbacks untouched.** Sibling `worker` is
  exactly `1`, `fireAfterTargetRetire` is exactly `0`, and `onCancelAfterTargetRetire` is exactly `0`: the
  sibling's own fire and retirement callbacks ran neither before nor during the target's retirement, so the
  explicit target call reached only its own timer.
- **SC33-O5 — the sibling's own cleanup retires it exactly once.** Sibling `cleanup` is `ok`,
  `onCancelAfterCleanup` is exactly `1`, and `pendingAfterCleanup` is exactly `0`: the sibling's own returned
  retirement call runs the sibling continuation once, normally, and removes the last carrier marker.

No clause reads a poll count, awaits a callback with a timeout, or asserts a callback's thread identity. Every
counts operand is the named timer's own cell, and the pending operands are read from the same clock at the
points named, so a global count cannot stand in for the sibling's own callbacks. Every callback snapshot is
taken before the entry stops or cleans up the carriers, so a timer a retirement missed cannot be retired
during teardown and mask the call's own result. A missing, repeated, malformed or extra record is the `Then`
failing once the caller exits 0.

**Controls, in the same invocation.** The record detector is exercised before the invocation on a well-formed
control/target/sibling triple and on near misses it must reject: a control fire count of `0`, a control marker
absent while armed, a control marker still present after the advance, a target fire count of `1`, a target
retirement count of `0` and of `2`, a target `retire` of `ok`, a target `retire` carrying another error, a
before-retirement marker count of `1` and of `3`, an after-retirement marker count of `0` and of `2`, a sibling
reported on worker `0`, a sibling that fired before cleanup, a sibling retirement count of `1` before cleanup,
a sibling after-target-retirement marker count of `0` and of `2`, a sibling cleanup that returned an error, a
sibling cleanup count of `0` and of `2`, a sibling marker still present after cleanup, a record with a missing
field, a record with an extra field, and an invocation with only one or two of the records. A control that does
not hold is a fixture defect, reported as a setup error separately from the `Then`.

**Why.** A timer armed on a carrier is queued in that loop's pending set, and its owner moves it into the
loop's wheel under a hand-off. The target is armed on worker `0` and retired from worker `1`, so the call under
test is the public retirement the arm returned, and the token is set by the invoking actor before that call.
The sibling is armed on worker `1` as that loop's first timer, so both timers carry the same first local timer
identity on their own loops; a retirement that resolved its loop or its timer identity by the invoking thread
rather than by the timer it was returned for would retire the sibling instead. Binding the target's once-only
retirement with its sentinel, the sibling's own zero callback counts and its continued marker after that
retirement, and then the sibling's own once-only cleanup is what tells a per-timer retirement from one that
reaches another loop's timer. The positive control shows the same clock and detector observe a real fire and
the marker's arm-and-retire transition; the pending counts show exactly the two carrier markers before the
target retirement and exactly the sibling's after it.

**Limits, stated.** (i) The clock is advanced once for the control only; no carrier-timer assertion depends on
elapsed time, a poll count or a timeout, and the `timeout` wrapper is a watchdog whose expiry is a setup error,
never the `Then`. (ii) Each timer's `fire` is a snapshot of that timer's own callback count: the deadlines stay
future, so a nonzero count would mean a fire ran although the clock never advanced. (iii) The invocation
outcomes and every callback count are read on the invoking thread before the program's handle is resolved and
before the sibling's cleanup, in that order, so shutdown cannot add to them and the sibling's pre-cleanup
reading cannot include its cleanup. (iv) The scenario claims nothing about which carrier runs the program or
the order the two carriers start; the arm and invoke tasks are placed in their own worker's LIFO slot and are
the only writers of the target and sibling cells. (v) Each token is set by the actor that invokes that timer's
retirement, not by the returned call; the call only retires the timer. (vi) No assertion claims a retirement
ran on the carrier's owner thread, and nothing is claimed about a retirement of a timer that has already come
due.

## SC34 — the server serves an accepted connection on the loop that accepted it

**Actor.** The existing `server` executable (`LeanIn/Exe/Server.lean`) acting as the HTTP service, and a
local loopback HTTP client — the shell fixture's own connection. The fixture starts the server, reads the
port it announces, and reads the reply the client receives, the placement record the handler prints, and
the carrier-loop observation row the test-clock run reports after `Runtime.runCarriersWait`.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC34`, which observes the server's
stdout and exit status and the bytes the client reads. The server is started as
`server 0 workers=1 count=1 test-clock`; it binds one IPv4 loopback port the OS chooses, prints
`leanin server listening on 127.0.0.1:<port>`, serves exactly one connection, and exits 0. The one placement
record its handler prints names the thread that ran the handler step (`IO.getTID`) and the thread
`Runtime.Io.pumpTid?` reports as driving the socket loop at that step. After `Runtime.runCarriersWait`
returns, the same test-clock run prints one row per returned `Carriers.loopObservations` entry. With one
worker that is exactly one row:

```
loopObservation|worker=<workerIndex>|owner=<none|some:<ownerTid>>|handle=<handle>|polls=<polls>
```

The reply is the response `LeanIn.Http.Server.serveConn` writes for the echoed `reply`.

**Given.** No fixture-held file or service. The client connects to the announced port, sends one
`GET /sc34 HTTP/1.1` request with `Host: x` and `Connection: close`, and reads the response until the
connection closes. `test-clock` selects a static `Runtime.HarnessClock` for the driver's read deadlines: the
deadlines are armed on that clock rather than a live reading, no live clock is read, and the fixture never
advances it, so no deadline can fire before the request's reads complete.

**When.** The fixture sends the one request and reads the reply, then waits for the server process to exit.

**Then.** The server prints exactly one record

```
  GET /sc34 -> 200, on carrier <handlerTid>, pump <pumpTid>
```

and exactly one returned carrier-loop row

```
loopObservation|worker=<workerIndex>|owner=<none|some:<ownerTid>>|handle=<handle>|polls=<polls>
```

and the client receives a response whose status line is `HTTP/1.1 200 OK`, whose `Content-Length` equals the
size of the body it delimits, and whose body is exactly

```
hello from leanin
method=GET path=/sc34 version=HTTP/1.1
```

including the trailing newline. The fixture asserts, from parsed fields:

- **SC34-O1 — the reply is the payload for the request the client sent.** The status line is `HTTP/1.1 200
  OK`; the declared `Content-Length` equals the number of body bytes received; and the body is the exact
  bytes above, whose `method=GET path=/sc34` names the one request. A body that differs in any byte, a
  declared length that does not delimit it, or another status line does not satisfy the clause.
- **SC34-O2 — the record is that same request's placement.** The record's method is `GET` and its target is
  `/sc34`, and it is the only placement record the server prints: the record, the reply and the request are
  one exchange rather than a reading of some other connection. It is also the only returned carrier-loop
  row, so the row and the record are observations of the same invocation.
- **SC34-O3 — the handler ran on the loop thread, and that loop is the returned carrier's loop.**
  `handlerTid` and `pumpTid` are decimal numbers, `pumpTid` is not `none`, and `handlerTid` equals
  `pumpTid`. The returned row's `owner` is `some:<ownerTid>` with `ownerTid` a decimal number exactly
  equal to the record's numeric `pumpTid`: the thread the runtime reports as driving the loop is the
  thread that owns the returned carrier loop. Both are read in the same handler step, so the record
  relates the thread that ran that step to the thread driving the socket loop at that moment; a `none`
  pump token, a non-numeric field, two different handler and pump numbers, or a row owner that is `none`
  or another number does not satisfy the clause.

No clause asserts elapsed time, a poll count or the listener's numeric address, and no clause reads a clock.

**Controls, in the same invocation.** The detector is exercised before the invocation on a well-formed
`GET /sc34` record with equal numeric threads and a returned row whose owner is that same number, and on
near misses it must reject: the same record with `pump none`, the same record with a different numeric pump
thread, the same record with a returned row owned by another number, the same record with a `none` owner, a
returned row with trailing text, a `POST /sc34` record, a `GET /other` record, a record with a missing
field, and a record with trailing text. A control that does not hold is a fixture defect, reported as a
setup error separately from the `Then`.

**Why.** A connection accepted on a carrier-owned listener loop must be served on the loop that accepted it:
accept, the connection's reads and writes, and the handler step belong to that loop, so the thread that runs
the handler step is the thread the runtime reports as driving the loop. A server that accepts on one loop and
hands the connection's steps to a different driver reports a different pump thread, and a handler that ran
elsewhere reports a different handler thread; binding both ids to the record of the one exchange, binding the
record's pump to the owner of the loop row the run returns, and binding that record to the exact reply, is
what tells a connection served on its listener's loop from one served elsewhere.

**Limits, stated.** (i) The announcement wait and the connection attempt are setup with bounded retries; a
watchdog expiry is a setup error, never the `Then`. (ii) `test-clock` selects a static harness clock, so the
read deadlines are armed on it and are never advanced; the request arrives before any deadline, and no
assertion reads time, waits on the clock or measures how long a read took. (iii) `handlerTid == pumpTid`
and `owner == some:<pumpTid>` state that one thread ran the handler step, was reported as driving the loop
then, and is the owner of the loop the run returned; they do not claim a carrier index, a listener ownership
decision, or that the thread is a carrier beyond those readings. (iv) The reply's incidental headers, the
listening line's timing, the row's native handle and poll count are not asserted; the payload is the body and
its declared length. (v) An absent, repeated or malformed placement record or carrier-loop row is a setup
error — the exchange produced no single observation — while the relation and payload are the `Then`.

## SC35 — a public signal waiter parked on a carrier is refused exactly once by teardown

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the public
carrier and signal surfaces. It starts one carrier with `Runtime.startCarriers e 1`, waits on it with
`Runtime.awaitSignal hooks .sigterm false`, and tears it down with the public `Carriers.stop`,
`Runtime.Io.wakeCarrierLoops` and `Carriers.join`, then reads `Carriers.loopObservations`.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC35`, which observes only the caller's
stdout and exit status: the records the caller builds from the public `Runtime.startCarriers e 1`
(`LeanIn/Runtime/Basic.lean:224-250`), the public `Runtime.awaitSignal` on worker 0's own carrier loop
(`LeanIn/Runtime/Leaf.lean:236-240`; `LeanIn/Runtime/Io.lean:642-645,663-671`), the public stop, wake and
join (`Basic.lean:258-303`; `Io.lean:642-645`), and the row `Carriers.loopObservations` returns after the
join (`Basic.lean:294-304`). No network or live clock. The fixture's temporary FIFO and ready-file marker
are used only to coordinate readiness and the local SIGTERM, not as filesystem outcomes. A pair of one-shot
local mutex/condition-variable readiness events follows SC28's tested LIFO-successor barrier; the only
positive-control stimulus is the harness's single local SIGTERM. The target gets no signal. The `sigterm`
watch is the only external stimulus, and it is a local process signal the fixture sends once.

An invocation that does not build or run, prints no baseline header, exits non-zero, or is bounded by the
watchdog is a setup error, never the `Then`. Once the caller exits 0, a missing or repeated worker-0
observation row, or a row whose generic representation does not carry the required signal-waiter record in
the stated relation, does not produce the required observation.

**Given.** One `Sched.Executor LeanIn.Task.Item 256 1`, one `Runtime.Hooks.new`, a pair of one-shot local
`Std.Mutex`/`Std.Condvar` readiness events with their own thread-id cells, and one `Std.Mutex Nat` normal
completion counter. One task is queued in worker 0's LIFO slot before the carriers exist. Before each of its
two `Runtime.awaitSignal hooks .sigterm false` calls it queues a readiness successor back into that same
LIFO slot and then suspends; the slot is owner-local and is never stolen, so the same worker takes the
successor only after the watch was submitted and the waiter parked. The successor records the thread it ran
on and signals its event. The second `Runtime.awaitSignal` is the parked target; its task continues after
the public teardown settles it and records the normalized public waiter result, which the caller prints as
`sc35Result|signal=<result>`. The typed result is `.ok 0`; the untyped source records the base value
`legacy:0` rather than `.ok 0`. No second signal is sent. After the public join the caller drains the stopped
executor through its public `Executor.work` step, so the teardown's queued continuation records that
result before the observation row is read.

**When.** `Runtime.startCarriers e 1` starts the carrier. The caller waits for the first readiness event,
publishing the marker the fixture answers with exactly one local SIGTERM once that watch is parked. That
signal resolves the first wait; the same task's normal continuation records one completion, queues the
second readiness successor, and arms a second SIGTERM wait. The caller waits for the second readiness event,
which proves the second watch was submitted and its waiter parked, and sends no second signal. It then calls
`Carriers.stop`, `Runtime.Io.wakeCarrierLoops` and `Carriers.join`, and only after the join reads the
`Carriers.loopObservations` row.

**Then.** The caller prints one same-run control record, one public teardown-result record, and one
generic record for the returned row:

```
sc35Control|completions=<n>
sc35Result|signal=<normalized waiter result>
sc35Row|<generic representation of the row>
```

where `completions` is the counter the normal SIGTERM continuation incremented, and the row is `reprStr` of
the returned `CarrierLoopObservation` with its line breaks folded to spaces, so the records are parsed from
the returned observation's actual generic representation. The result record is the normalized public value of the second
`Runtime.awaitSignal` task. The fixture parses the representation into records and scalar atoms rather than
matching tokens, and asserts:

- **SC35-O4 — the public teardown waiter result is the typed `.ok 0`.** Exactly one `sc35Result` record is
  printed and its `signal` field is `ok:0`. The required signal result is `.ok 0`; the untyped source
  resolves the same teardown with bare integer `0`, normalized to `legacy:0` rather than `.ok 0`. A
  success, another integer, an error, a missing record or a duplicate record does not satisfy the required observation.
- **SC35-O1 — the run reports one worker-0 row.** Exactly one `sc35Row` record is printed, and its parsed
  top-level record's `workerIndex` is `0`. A missing row means the one-carrier run reported no observation;
  an extra row means it reported more than one loop.
- **SC35-O2 — the still-armed waiter is recorded refused exactly once.** The row's representation contains
  exactly one signal-waiter record — a record carrying `signum`, `disposition` and `resolutionCount` — and
  that record binds `signum` `15`, a `disposition` whose terminal name is `refused`, and `resolutionCount`
  `1`. The count is the one terminal `Task.Join` resolution/refusal attempt teardown records for the second,
  unsignalled waiter. It is not an execution count for the queued user continuation. A row missing those
  fields lacks the required refusal record and is not a default zero.
- **SC35-O3 — the same-run normal SIGTERM continuation completed once.** `completions` is exactly `1`. The
  control is the one signal the fixture sent after the first registration barrier, so it shows the second
  wait parked on a signal that was never delivered.

A malformed generic representation produces the parser's diagnosis.

**Controls, in the same invocation.** The row parser is exercised before the invocation on a well-formed
generic row and on near misses it must reject: the row with no signal-waiter record, worker index
`1`, `signum` other than `15`, a terminal disposition other than `refused`, `resolutionCount` `0` and `2`, a
waiter record missing one of its three fields, two waiter records, and fields split across two records. A
control that does not hold is a fixture defect, reported as a setup error separately from the `Then`. The
same-run SIGTERM continuation is the real positive control; since the target waiter is the parked one, that
control is required to hold before O4 and O2 are evaluated.

**Why.** A carrier's teardown must terminalize the waiter its loop still holds: leaving the `Task.Join`
unresolved strands the caller's task, and resolving it without recording the refusal leaves the observation
unable to distinguish a terminal refusal from a waiter that was merely dropped. One public signal waiter is
parked with no delivery following it, so teardown must record exactly one refusal for it, bound to the loop
that owns the waiter, while the same run's normal SIGTERM proves the signal path and the continuation
counter still work. `abortAll` drains timers and the parked-operation table; the returned row already
carries the refused waiter record, an existing observation the returned row must retain.

**Limits, stated.** (i) "Exactly once" means one terminal `Task.Join` resolution/refusal attempt recorded by
the teardown disposition/count, not an execution count of the queued user continuation. The fixture drains
the stopped executor once to run that continuation and read its public result; that drain is the fixture's
observation, not a broader stop or drain behaviour. (ii) The teardown result is the typed `.ok 0`;
stop/cancel is not converted into a typed error, and no other numeric sentinel is asserted. (iii) Raw
callback cleanup and native OS read
cancellation are not asserted here: the carrier observation does not expose raw close outcomes, and this
contract makes no native-cancellation claim. (iv) No assertion
consumes elapsed time: the two readiness events are the synchronization, and the `timeout` wrapper is a
watchdog whose expiry is a setup error, never the `Then`. (v) The observation is read only after the public
join, so the count is the teardown's final record; the row's owner, handle and poll count are not asserted.
(vi) The `sigterm` stimulus is delivered by the fixture to the caller process; no network, wall sleep or
external service is involved.

