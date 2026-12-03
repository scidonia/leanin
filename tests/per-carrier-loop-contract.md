# Per-carrier loop contract

D11's promise is that every carrier owns and drives a shim loop context of its own, and that the
carrier capability reports, per carrier, the owner that adopted the loop and how much native poll
work that owner has done. This contract observes that promise through the public carrier surface
while two one-shot signal waits are registered and delivered one after the other: each wait is
queued in a named worker's own LIFO slot before the carriers start, that waiter queues a readiness
successor back into the same slot as it submits its watch, a caller-held gate keeps the second
registration behind the first, the fixture delivers one process signal after the worker's own row
reports two completed poll advances, and the row the capability returns is read while both carriers
are live.

SC29 uses the same fixture and command shape with `SC29` as the argument; it queues one readiness
task per worker before the public parallel entry runs and reads the complete list of rows that entry
returns, with no signal and no listener.

SC30 uses the same fixture and command shape with `SC30` as the argument; it queues one readiness
task per worker, holds the program at a fixture-controlled gate while both carrier threads are probed
with `tgkill(tgid, tid, 0)`, then releases the gate and probes every carrier id `Carriers.tids`
reports after the public call returns.

Command: `nix develop -c bash tests/per-carrier-loop-contract.sh SC28`. The fixture compiles a
temporary native caller against the library, starts it in the background, blocks on a read of the
pipe into which the caller writes each ready marker, sends `SIGTERM` to the pid it reads, waits for
it to exit, and asserts on the caller's stdout and exit status. The only external event is that
signal; the caller binds one unused `127.0.0.1` loopback listener and sends no traffic. No scenario
assertion or action consumes elapsed time: the waits are a condition-variable event, a blocking pipe
read, or a read-only poll-count spin. The `timeout` wrapper is a watchdog only, and its expiry is
reported as a setup error, never as the `Then`.

## SC28 — a signal wait registered on each carrier is owned and driven by that carrier's own loop

**Actor.** A Lean runtime caller — the compiled caller the fixture builds — acting as a client of the
public carrier capability. The shell fixture is the second actor: the process that delivers each
signal after the caller publishes its ready marker.

**Boundary.** `nix develop -c bash tests/per-carrier-loop-contract.sh SC28`, which observes the
caller's stdout and exit status only: the records the caller prints, built from
`Runtime.startCarriers`, `Executor.spawnInto`, `Runtime.awaitSignal` and
`Carriers.loopObservations`. No private `CarrierLoop` operation is called and no carrier-side
driver is reached.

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
  awaited result's `signal` is `15` — SIGTERM on this platform — so a watch that resolved without
  its loop ever running a bounded poll after the submission, or a row read before any loop work,
  does not satisfy the clause.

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

**Expected failure before the fix.** Both serial signal events complete on the pre-fix exact base
through its shared default context, so the scenario reaches its own `Then`. The authorized
observation reconstruction maps every worker row to handle `0` and the default pump's owner thread,
so the `Then` fails on SC28-O2 (the owner is not the registration thread) and SC28-O3 (one handle
reported twice). That is an assertion failure at the scenario's own `Then`, not a setup error.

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
places each readiness task; no private loop operation and no carrier-side driver is called.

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

**Expected failure before the fix.** The exact base already has `runCarriers` and every executor and
task input the scenario uses. With only the observation-only adapter added, `loopObservations` maps
each worker row to the default handle `0`, the default pump's thread (here `none`, since no pump is
started), and the default pump's poll count `0`, so the scenario reaches its own `Then` with the
complete two-row list and fails on SC29-O2 (the owner is not the readiness task's thread), SC29-O3
(no bounded native-poll call returned on either loop) and SC29-O4 (one handle reported for both
carriers). That is an assertion failure at the scenario's own `Then`, not a setup error.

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

**Expected failure before the fix.** The authorized reconstruction of the C2 item-start source — the
current source with only the C3 `runCarriers` stop-and-join reversal restored verbatim — returns its
result without stopping or joining. The gate reading is live for both readiness-task threads exactly as
on the fixed source; at the post-return probe both returned ids are still live, so SC30-O3 does not
hold and the `Then` fails. Identity and the affirmative control pass, so the failure is at the
scenario's own `Then`, not at setup, compilation or the watchdog. The caller is held at the resume pipe
during the probe and the fixture releases it afterwards, so the red run's cleanup stops and joins the
still-running carriers instead of wedging.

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
