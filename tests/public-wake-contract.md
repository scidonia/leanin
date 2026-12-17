# Public-wake behavior contract

This contract pins the public wake/waiter behavior of `Task.Sync`, `Task.Basic`, `Sched.Executor`,
`Sched.LaneProvenance` and `Runtime.Net` at the public `controls` boundary: typed channel outcomes and
capacity refusal, cancellation settlement with exactly-once finalizers and no grant to a cancelled waiter,
P217 owner-lane routing and stop admission, no-lost-wake through public work completion, close/drain and stop
drain behavior, hot-path behavioral equivalence cycles, and `SharedWake`/`WakeRegistration` attach, close and
refusal behavior.

The observable boundary is the test-only control mode `lake exe controls --public-wake <case>`. Each case
prints one deterministic record line

```text
record:publicwake|case=<PWCn>|<field1>=<value1>|<field2>=<value2>|...
```

on stdout after the `controls` baseline header, and exits `0` after printing it. The record prefix is literal;
every subsequent token is `key=value`; keys are unique and in the exact order listed for the case; values
contain no `|`, `=`, whitespace or newline. Every scenario runs on a fresh executor or deterministic
in-process program with one carrier or public helper threads, in-process gates and counters, and no live
clock, network, model or private field. `tests/public-wake/canonical-records.txt` holds the eight canonical
record lines used by the shell parser self-test.

The shell fixture `tests/public-wake-contract.sh` owns the parsed relational assertions and the same-run
controls:

* **Record detector.** `parse_record_line` splits the line on `|` and requires the exact prefix, a literal
  `case=<case>` field, nonempty `key=value` tokens with a single `=` per token, unique keys in the exact
  expected order, and the exact case ID. Public-wake values must match
  `[A-Za-z0-9]+(,[A-Za-z0-9]+)*`; `alreadyAttached` is the one camel-case token.
* **PARSER.** Runs before every case invocation. It accepts all eight canonical records in
  `tests/public-wake/canonical-records.txt`, rejects structural near-misses of `PWC1`/`PWC3` — missing field,
  extra field, duplicate field, reordered fields, wrong case ID, malformed delimiter, trailing delimiter and
  the wrong-value near-misses `bufferedValue=8` and `foreignWakeDelta=0` — and invokes the existing public
  control mode `lake exe controls --join-set JS1`. The JS1 output must exit `0`, print its baseline header,
  produce exactly one `record:joinset|case=JS1|...` line accepted by the same record detector, and a one-field
  mutated copy of that line (the `members=3` field removed) must be rejected by the same detector. The rule
  accepts the canonical records and the JS1 detector-validity control are separate roles: neither is absence
  evidence for another case.
* **Exit status.** `0`: the selected case's Then and all same-run controls hold. `1`: the selected case's own
  Then fails — an absent, repeated, malformed, misordered, duplicate or wrong-valued record/field, a wrong
  case ID, or a relation mismatch. `2`: a setup condition before the assertion — build/link/control failure,
  missing executable or header, a failed parser or JS1 detector control, or a watchdog expiration. A timeout
  is a bounded setup failure, never the Then.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c lake build
nix develop -c lake build controls
nix develop -c bash tests/public-wake-contract.sh PARSER
nix develop -c bash tests/public-wake-contract.sh PWC1
nix develop -c bash tests/public-wake-contract.sh PWC2
nix develop -c bash tests/public-wake-contract.sh PWC3
nix develop -c bash tests/public-wake-contract.sh PWC4
nix develop -c bash tests/public-wake-contract.sh PWC5
nix develop -c bash tests/public-wake-contract.sh PWC6
nix develop -c bash tests/public-wake-contract.sh PWC7
nix develop -c bash tests/public-wake-contract.sh PWC8
nix develop -c bash tests/public-wake-contract.sh all
```

`all` runs `PARSER` once and then `PWC1`–`PWC8`. Each `PWCn` invocation also runs the parser self-test
before executing its own control. `PW_WATCHDOG` overrides the 300-second per-invocation watchdog; a watchdog
expiration is exit `2`.

## Base observation and `new surface` classification

Every PWC scenario's behavior concerns public operations that exist at base `d881a86`, and existing contracts
already exercise those APIs under their own names (`tests/native-sync-contract.*`,
`tests/lane-integration-contract.*`, `tests/join-set-contract.*`, `tests/pinned-await-owner-contract.*`, and
related fixtures). At `d881a86` there is no `--public-wake` control mode, no `publicWake` control function,
and no `record:publicwake` record line. The intended external boundary of this contract is therefore the
combined `controls --public-wake <case>` record surface, and every PWC scenario is classified **`new
surface`** at `d881a86`.

The base observation is made from a throwaway extraction of the base commit into a temporary directory
outside the repository:

```bash
tmp="$(mktemp -d)"
git archive d881a86cdc12686f1e4464161604eec9bcb9d1fa | tar -x -C "$tmp"
```

Two separate roles are observed on the same detectors:

1. **Absence evidence.**
   * *Source-search detector:* searching `LeanIn/` and `tests/` for the literal strings `public-wake`,
     `publicWake` and `record:publicwake` finds zero matches at `d881a86`.
   * *Invocation detector:* running the base `controls --public-wake PWC1` falls through to the default
     bridge-axiom controls, exits `0`, prints the `controls for the bridge axioms` header and `done`, and
     prints no `record:publicwake|case=PWC1|` line. The absence is the missing record line under the record
     detector, not a nonzero exit.
2. **Detector-validity control (separate role).** On the same base extraction, the same source search for
   `join-set`/`record:joinset` finds the existing JS1 implementation (50 matches across `LeanIn/` and
   `tests/`), and the same record detector accepts the base `controls --join-set JS1` output
   (`record:joinset|case=JS1|...`, exit `0`) while rejecting a one-field mutated copy. The source-search
   detector's validity is shown by the join-set hits on the same files; the record detector's validity is
   shown by the JS1 output/parser pair. The base invocation observation uses a controls binary built from the
   extracted `d881a86` tree (byte-identical to the preserved base controls binary); its strings contain no
   `public-wake`/`publicWake`/`record:publicwake` and its JS1 output is the base record.

The boundary is genuinely absent under any name at `d881a86`; no cut or watchdog substitutes for an observation,
and the fixed tree's records are the green evidence for this contract.

## PWC1 — Typed channel outcomes and capacity refusal

**Actor.** An external Lean consumer invoking `controls --public-wake PWC1`.

**Boundary.** Public `Task.Sync.Channel` `new`, `trySend`, `tryRecv`, `send`, `recv`, `drain` and `close` on a
fresh one-carrier program; one `record:publicwake|case=PWC1|...` line.

**Given.** `ch = Channel.new Nat 1`, `ch2 = Channel.new Nat 2`; staged values `7`, `9`, `5`, `6`; staged
capacity-zero attempt `Channel.new Nat 0`.

**When.** `trySend ch 7`; `trySend ch 8` on the full channel; `tryRecv ch` (value `7`); `tryRecv ch` (empty);
`close ch`; `send ch 9` and `trySend ch 9` after close; `recv ch` and `tryRecv ch` after close; `ch2`
`trySend 5`, `trySend 6`, `close`, `drain`, then `recv`; and `Channel.new Nat 0`.

**Then.** The record is

```text
record:publicwake|case=PWC1|trySent=sent|tryFull=full|tryEmpty=empty|bufferedValue=7|closedSend=closed|closedTrySend=closed|closedRecv=closed|closedTryRecv=closed|drainCount=2|drainValues=5,6|drainThenRecv=closed|capacityZero=error|capacityZeroNamesCapacity=1
```

`trySent=sent`, `tryFull=full`, `tryEmpty=empty`; `bufferedValue=7` equals the staged value; all four closed
fields equal `closed`; `drainCount=2` and the parsed `drainValues` is a sorted set of length 2 equal to
`{5,6}`; `drainThenRecv=closed`; the capacity-zero attempt caught an `IO.Error.userError` normalized as
`capacityZero=error`, and `capacityZeroNamesCapacity` is `1` only when the caught error message text names
`capacity 0`, never a retyped expectation.

**Why.** A channel must distinguish room, full, buffered value, drained-before-close and closed refusal
without silently dropping a send or inferring close from an empty read; zero capacity must be refused loudly
with the capacity named.

## PWC2 — Cancellation settlement: no grant/value, finalizer exactly once, cancelled handle

**Actor.** An external Lean consumer invoking `controls --public-wake PWC2`.

**Boundary.** Public `Task.Sync.Channel`, `Semaphore` and `Mutex` blocking operations wrapped in public
`Task.Async.«finally»`, with public `Task.Task.cancel` and `Task.Async.await` on a fresh one-carrier program;
deterministic `Task.Join` started gates resolved immediately before each blocking operation. Cancel value is
`"cancelled"`.

**Given.** Channel cap 1 for both channel arms; semaphore with `0` permits; mutex locked by the control; one
finalizer counter per arm; staged channel value `7`; staged cancelled-sender value `8`.

**When.** (a) a parked receiver on an empty channel is cancelled, then `trySend 7` and `tryRecv`; (b) a channel
is filled with `7`, a parked sender of `8` is cancelled, then `tryRecv` twice; (c) a parked `Semaphore.acquire`
on zero permits is cancelled, then `release` and `tryAcquire`; (d) a parked `Mutex.lock` on the held mutex is
cancelled, then `unlock` and `tryLock`. Each waiter handle is awaited after cancel, and each finalizer count is
read from its counter.

**Then.** The record is

```text
record:publicwake|case=PWC2|channelSettled=cancelled|channelValueAfterCancel=7|senderSettled=cancelled|senderValueAfterCancel=7|senderAfterRecv=empty|semSettled=cancelled|semPermitRetained=1|mutexSettled=cancelled|mutexPermitRetained=1|finalizerChannelRecv=1|finalizerChannelSend=1|finalizerSem=1|finalizerMutex=1|finalizerTotal=4|handleOutcome=cancelled
```

All four settled fields equal `cancelled`; `channelValueAfterCancel=7` and `senderValueAfterCancel=7` equal
the staged value; the cancelled sender enqueued nothing (`senderAfterRecv=empty`); `semPermitRetained=1` and
`mutexPermitRetained=1` show the released permit is available to the control, not consumed by the cancelled
waiter; each arm's finalizer counter is exactly `1` and `finalizerTotal` equals their sum and `4`; every handle
outcome is `cancelled`.

**Why.** Cancellation must stop a parked operation without granting a permit, consuming a slot or stealing a
value, cleanup must run exactly once across the cancellation path, and the handle must settle only with the
caller's cancellation after counted cleanup.

## PWC3 — P217 owner-lane routing, owner-origin vs foreign commit, refused after stop, admitted-lane registration

**Actor.** An external Lean consumer invoking `controls --public-wake PWC3`, with owner-lane calls inside the
public `LaneProvenance.withLane` registration.

**Boundary.** Public `Sched.Executor.new`, `ownerStop`, `workerId`, `ownerInstanceId`, `ownerToken`,
`setCarrierWake`, `takePinned`, `stop`, `OwnerStop.register`/`cancel`/`commit`/`commitOwner`/`atWorker`/
`identifies`/`same`, and public `Sched.LaneProvenance.withLane`; one executor with 2 workers and a counting
installed carrier wake.

**Given.** A fresh 2-worker executor; capability `cap = Executor.ownerStop e (Executor.workerId e 0)`;
installed carrier-wake counter; distinct inert public `Task.Item`s for each staged registration.

**When.** Owner-origin: register `A`, call `OwnerStop.commitOwner` inside `withLane (ownerInstanceId e) 0`,
and `takePinned 0`. Foreign fallback: register `B`, call `OwnerStop.commitOwner` from the unregistered main
thread, and `takePinned 0`. Retire: register `C`, `OwnerStop.cancel`, then `commit` the retired id. Stop
placement: register `D` and `E`, call `Executor.stop e`, drain `takePinned 0`, and read the wake delta. After
stop from no lane: `register` and commit an old id. After stop inside `withLane (ownerInstanceId e) 0`: register
`G`, `commitOwner` `G`, and `takePinned 0`. After stop outside the lane: `register` and `commit`. Identity:
`OwnerStop.same` on the capability re-pointed to the same lane and `identifies` against worker `1`.

**Then.** The record is

```text
record:publicwake|case=PWC3|ownerCommit=accepted|ownerTook=1|ownerWakeDelta=0|foreignFallbackCommit=accepted|foreignTook=1|foreignWakeDelta=1|cancelRetiredCommit=refused|stopPlaced=2|stopWakeDelta=1|unregisteredRegisterAfterStop=none|oldCommitAfterStop=refused|admittedAfterStopRegister=some|admittedAfterStopCommit=accepted|admittedAfterStopTook=1|unadmittedAfterStopRegister=none|unadmittedAfterStopCommit=refused|sameCapability=1|wrongWorker=0
```

Owner-origin commit is `accepted`, took `1` item and added `0` carrier wakes; foreign fallback commit is
`accepted`, took `1` and added `1` wake; the retired commit is `refused`; stop placed `2` items on the lane and
added `1` wake; after stop an unregistered registration is `none` and its old-id commit is `refused`; an
admitted-lane registration is `some`, its `commitOwner` is `accepted` and took `1`; an unadmitted post-stop
registration is `none` and its commit is `refused`; the re-pointed capability compares the same (`1`) and does
not identify worker `1` (`0`).

**Why.** Owner-origin settlement must stay on the owner lane without a foreign wake, a foreign caller must
take the foreign commit with readiness and carrier wake, a stop section must own pre-registered settlements
exactly once while admitting an in-flight lane's post-close registration and refusing unadmitted threads.

## PWC4 — No-lost-wake through public work completion for shared inject, local readiness and pinned push

**Actor.** An external Lean consumer invoking `controls --public-wake PWC4`, with producer helper threads
started on public gates.

**Boundary.** Public `Sched.Executor` `new`, `park`, `snapshot`, `tryPushInjectRaw`, `popInject`, `submit`,
`takeFor`, `tryPushPinnedRaw`, `takePinned`, `waitForWork` and `noteFinished` on fresh one-worker executors
with no carriers; one record line.

**Given.** Fresh 1-worker executors; staged values `11` (shared inject), `33` (local queue), `22` (pinned
lane); `Std.Mutex`/`Std.Condvar` start gates and a bounded public-snapshot `parked > 0` observation loop.

**When.** (a) the main thread calls `park 0` while a producer releases from its start gate, waits until
`snapshot.parked > 0`, then calls `tryPushInjectRaw 11`; `park` returns, `popInject` takes the item. (b) The
same for local submission: the producer calls `Executor.submit 33`, the main thread parks and `takeFor 0`
takes it. (c) The same for pinned: the producer calls `tryPushPinnedRaw 0 22`, the main thread parks, takes
`22` from `takePinned 0`, and the `pinnedBroadcasts` snapshot delta is read. (d) A helper thread calls
`Executor.waitForWork`; the main thread observes `snapshot.parked > 0` and calls `noteFinished`; the helper
returns. No outcome depends on elapsed time.

**Then.** The record is

```text
record:publicwake|case=PWC4|sharedParkReturned=1|sharedItem=11|localParkReturned=1|localItem=33|pinnedParkReturned=1|pinnedItem=22|pinnedBroadcastDelta=1|waitForWorkWoken=1
```

Each park returned `1`, each take returned the staged value (`11`, `33`, `22`), the foreign pinned push with a
parked waiter added one `pinnedBroadcasts` broadcast (`1`), and the helper was not done before `noteFinished`
and returned after it (`waitForWorkWoken=1`). A missing wake hangs the park and is classified as a watchdog
setup failure (`2`), never as a scenario red; the Then is the parsed completion relation.

**Why.** A readiness word, shared cell and pinned readiness publication must each release a recorded parked
waiter without a lost wake, and a driver wait must end on the program completion token.

## PWC5 — Close and drain: idempotent close, refused later sends, typed parked settlement, buffered values before closed

**Actor.** An external Lean consumer invoking `controls --public-wake PWC5`.

**Boundary.** Public `Task.Sync.Channel` `new`, `close`, `send`, `trySend`, `recv`, `tryRecv`, `drain` on one
fresh one-carrier program with deterministic `Task.Join` started gates before parked sender/receiver
operations.

**Given.** Fresh channels `chA` capacity 1, `chB` capacity 2, `chC` capacity 1, `chD` capacity 1; staged
values `1`, `2`, `5`, `6`, `7`.

**When.** `chA`: `trySend 7`, `close` twice, `send 9` and `trySend 9` after close, `recv` (buffered `7`), then
`recv` (closed). `chB`: `trySend 5`, `trySend 6`, `close`, `drain`, then `recv`. `chC`: fill with `1`, spawn a
sender of `2` that resolves its started gate and calls `send`, wait for started, `close chC`, await the sender
result, then `recv` once. `chD`: spawn a receiver that resolves its started gate and calls `recv`, wait for
started, `close chD`, await the receiver result.

**Then.** The record is

```text
record:publicwake|case=PWC5|closeFirst=ok|closeSecond=ok|sendAfterClose=closed|trySendAfterClose=closed|bufferedFirst=7|thenClosed=closed|drainedCount=2|drainedSet=5,6|drainThenRecv=closed|parkedSender=closed|senderBufferedValue=1|parkedReceiver=closed
```

Both closes return `ok`; later blocking and try sends report `closed`; the buffered `7` is delivered before
`thenClosed=closed`; `drain` returns `2` values forming the sorted set `{5,6}` and the next `recv` is
`closed`; the parked sender settles `closed` without enqueuing `2` while the buffered `1` remains readable
(`senderBufferedValue=1`); the parked receiver settles `closed`.

**Why.** Close must stop publication idempotently, refuse later sends without enqueueing, deliver buffered
values before reporting closed, and settle every parked sender/receiver so none remains parked.

## PWC6 — Stop drain: close publication, admitted-lane exception, refused unadmitted push, drain admission

**Actor.** An external Lean consumer invoking `controls --public-wake PWC6`, with the admitted-lane call
inside public `LaneProvenance.withLane`.

**Boundary.** Public `Sched.Executor` `new`, `tryPushInjectRaw`, `tryPushPinnedRaw`, `stop`, `isStopping`,
`takeFor`, `closedSharedError`, `isClosedSharedError`, and public `Sched.LaneProvenance.withLane`; one fresh
one-worker executor with no carriers.

**Given.** Fresh 1-worker executor; staged values `10` (pre-stop shared), `20` (admitted post-stop shared),
`30` (unadmitted post-stop), `40` (pinned post-stop).

**When.** `tryPushInjectRaw 10`; `Executor.stop e`; from the unregistered thread read `isStopping` and call
`tryPushInjectRaw 30`; call `tryPushPinnedRaw 0 40`; inside `withLane (ownerInstanceId e) 0` call
`tryPushInjectRaw 20`; drain with repeated `takeFor 0` until `none`; call `stop` a second time; check
`isClosedSharedError Executor.closedSharedError`.

**Then.** The record is

```text
record:publicwake|case=PWC6|stopping=1|preStopAccepted=accepted|unadmittedAfterStop=refused|admittedAfterStop=accepted|pinnedAfterStop=refused|takenCount=2|takenSet=10,20|drainEmpty=1|stopSecond=ok|closedSharedRecognizer=1
```

`stopping=1`; the pre-stop shared push is `accepted`; the unregistered post-stop shared push is `refused`; the
admitted-lane post-stop shared push is `accepted`; the pinned post-stop push is `refused`; the drain takes
exactly `2` items forming the sorted set `{10,20}` and ends empty (`drainEmpty=1`); the second `stop` returns
`ok`; the closed-shared error recognizer accepts `Executor.closedSharedError` (`1`).

**Why.** Stop must publish refusal to unadmitted producers while letting an already-admitted lane finish its
in-flight chain into the drain, and the drain must serve exactly the accepted items with a stable typed closed
refusal recognizer.

## PWC7 — Hot-path behavioral equivalence cycles across semaphore, mutex and channel

**Actor.** An external Lean consumer invoking `controls --public-wake PWC7`.

**Boundary.** Public `Task.Sync.Semaphore`, `Task.Sync.Mutex`, `Task.Sync.Channel`, and public
`Task.Task.cancel`, `Task.Async.await`, `Task.Async.«finally»` on one fresh one-carrier program with
deterministic `Task.Join` started gates.

**Given.** Four cycles per family (`cycles=4`); fresh primitive per cycle; per-family cancellation and
finalizer counters; staged sentinel values derived from the cycle index (`cycle + 1`).

**When.** Each cycle parks and cancels one waiter per family — semaphore `acquire` on zero permits, mutex
`lock` on a held mutex, channel `recv` on an empty channel — awaits every cancelled handle and finalizer
counter, then performs one successful grant per family: release + `tryAcquire`, unlock + `tryLock`, and
channel `send` + `recv` of the cycle's sentinel, then closes the channel. Every awaited outcome and sentinel
round trip is checked in the control.

**Then.** The record is

```text
record:publicwake|case=PWC7|cycles=4|semParkedCancel=4|semGrant=4|mutexParkedCancel=4|mutexGrant=4|channelParkedCancel=4|channelGrant=4|finalizers=12|errors=0
```

Each family's parked-cancel and grant counts equal the staged `cycles=4` (derived from awaited handles and
successful grants, not retyped tokens); the finalizer counters sum to `12 = 3 * cycles` (each cancelled waiter
ran its finalizer exactly once); `errors=0` counts no outcome mismatch or sentinel round-trip failure.

**Why.** The slow parked/cancel path and the fast grant path of each primitive must produce the same typed
outcomes and exactly-once cleanup over repeated cycles after the private retry-descriptor reduction.

## PWC8 — SharedWake/WakeRegistration attach, close and refusal behavior

**Actor.** An external Lean consumer invoking `controls --public-wake PWC8`.

**Boundary.** Public `Runtime.SharedWake.new`/`attach`/`ownerWorker?`/`close`, public
`Runtime.WakeRegistration.routeKind`/`ownerWorker?`/`matchesOwner`/`target`/`isClosed`/`close`, and public
`Sched.Executor` `new`/`ownerToken`/`stop`; one fresh executor with 2 workers.

**Given.** Fresh 2-worker executor `e`; `sw = SharedWake.new e 0`; a second executor for the wrong-token check;
staged invalid worker `5`; no live clock or network.

**When.** Attach `reg1`; attempt a second attach; observe `reg1.routeKind`, `reg1.ownerWorker?`, and
`reg1.matchesOwner` with the actual owner token/worker and with wrong worker/token; read `isClosed` before
closing, close `reg1` twice, read `isClosed` after, and call `WakeRegistration.target reg1` `ownerPush` once
after close on an inert public `Task.Item`; attach `reg2`; close `reg1` again and inspect `reg2.isClosed`;
close `reg2`; call `Executor.stop e`; attempt `sw.attach` after stop; attempt `SharedWake.new e 5`.

**Then.** The record is

```text
record:publicwake|case=PWC8|sharedKind=shared|sharedWorker=0|sharedOwnerMatch=1|sharedWrongOwner=0|firstAttach=attached|secondAttach=alreadyAttached|closedBefore=0|closedAfter=1|pushAfterClose=refused|reattach=attached|staleClosePreservesLive=1|stoppedAttach=stopped|invalidWorker=error
```

Route kind is `shared`, normalized worker is `0`, owner matching is `1` for the real token/worker and `0` for
wrong worker or token; first attach is `attached`, second is `alreadyAttached`; `closedBefore=0`,
`closedAfter=1`; the closed registration's `ownerPush` is `refused`; reattach yields `attached`; the stale
re-close of `reg1` leaves `reg2` open (`staleClosePreservesLive=1`); post-stop attach is `stopped`; the
invalid worker constructor throws an `IO.Error.userError` normalized to `error`.

**Why.** Wake adapters must expose route/owner/closed observations, refuse duplicate, closed and stopped
attachments with typed constructors, preserve a newer live registration against a stale close, and refuse an
out-of-range worker loudly.
