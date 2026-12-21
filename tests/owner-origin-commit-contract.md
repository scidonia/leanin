# Owner-origin pinned settlement commit contract

A pinned connection's awaited operations settle their outcome onto the connection owner's lane. When the
completing thread is the registered owner lane of the executor and worker the connection belongs to, the
settlement takes the owner-only pinned append and does not publish readiness, count a broadcast or invoke the
executor's installed carrier wake. Any other thread — an unregistered thread, another worker of the same
executor, or another executor's same-numbered worker — takes the foreign settlement with its readiness,
broadcast and installed wake. The owner-origin decision is made from the calling thread's runtime lane
registration, not from a caller-supplied context or worker field.

The actor in OO1, OO2 and the OO3 connection arms uses only the supported public modules
(`LeanIn.Runtime.Net`, `LeanIn.Runtime.Basic`, `LeanIn.Runtime.Clock`, `LeanIn.Sched.Executor`,
`LeanIn.Task.Basic` and `LeanIn.Net.Error`) and observes only public surfaces: the public
`Runtime.serveGroupCarriers` route, `PinnedConn` and `PinnedConnRoute`, `Pinned`, `PinnedEntry`,
`Executor.setCarrierWake`, `Executor.snapshot`, `Executor.takePinned`, `Executor.tryPushPinnedRaw`,
`Executor.ownerStop`, `OwnerStop.register`/`commitOwner`, `Runtime.sharedPush`, `Runtime.wakeOwnerLoops` and
recorded `IO.getTID` values. The shared OO1-OO3 compiled caller imports the internal
`LeanIn.Sched.LaneProvenance` module unconditionally for `withLane` on the OO3 bare-executor arms, and the
separate OO4 caller imports it for its bare-executor arms; OO1, OO2 and the OO3 connection arms do not call
`withLane` and use only the public modules and surfaces above. OO4 also exercises the additive per-worker wake
seam (`Executor.setWorkerWake`, `Executor.wakeOwnerLanes`) and the exported owner-poll operations
(`Executor.beginOwnerPoll`, `Executor.offerOwnerItem`, `Executor.endOwnerPoll`). OO3's bare-executor arms and
all OO4 arms observe fresh bare `Executor.new` state through `Executor.tryPushPinnedRaw`, `Executor.takePinned`,
`Executor.snapshot`, `Executor.setWorkerWake`, `Executor.wakeOwnerLanes`, `Executor.setCarrierWake`,
`Executor.ownerStop`/`OwnerStop.register`/`OwnerStop.commitOwner` and `stop`. No scenario reads a private
queue, route cell, registry or context field.

Each connection scenario (OO1, OO2 and the OO3 connection arms `ownerRawRead` and `foreignRawTimer`) serves one
same-host loopback connection through
`Runtime.serveGroupCarriers e (← Runtime.Hooks.new) p (Runtime.loopback 0) (some 1) true announce body` on a
fresh metered `LeanIn.Task.Item` executor. In `announce`, after the route has installed its own wake and before
accepting, the caller installs a counting carrier wake through the public `Executor.setCarrierWake` that
increments a fixture `IO.Ref Nat` counter and then calls `Runtime.wakeOwnerLoops`. A wake delta is the
difference between two readings of that same counter taken around the exact settlement window; it is never
inferred from elapsed time. Fixture ordering uses mutex/condition-variable events and mutex cells only. A
same-host Python loopback peer passes fixed byte sequences (`hold`, `send:<hex>`, `read:<hex>`, and a flag-file
handshake that sends late fixed bytes for the cancellation arm); no scenario reaches an external network, a
model or a live clock. Fake `Runtime.Clock` values for `Pinned.sleep` and `PinnedConn.recvWith?` read no clock:
their `scheduleCancel` either invokes the supplied fire closure synchronously on the calling owner lane or stores
it for the unregistered main thread to fire after a fixture event. The OO3 bare-executor arms and all OO4 arms
use a fresh bare `Executor.new` on the calling thread with no route, loopback peer, network, model or live
clock; their fixture wakes are counters installed through `Executor.setCarrierWake` or
`Executor.setWorkerWake`.

## Records

`ooo|ready=127.0.0.1:<port>` publishes the ephemeral loopback port. Each scenario prints one strict record whose
field order is fixed: every member is `key=value`, values carry no whitespace or `=`, non-word fields are
decimal, and `done=1` terminates the record.

```
oz1|case=OO1|ownerTid=<n>|ownerContTid=<n>|ownerWakeDelta=<n>|ownerBroadcastDelta=<n>|ownerResumeCount=<n>|ownerValue=<n>|foreignTid=<n>|foreignContTid=<n>|foreignWakeDelta=<n>|foreignBroadcastDelta=<n>|foreignResumeCount=<n>|foreignValue=<n>|done=1
oz2|case=OO2|arm=<fixedName>|<arm fields>|done=1
oz3|case=OO3|arm=<fixedName>|<arm fields>|done=1
oz4|case=OO4|arm=<fixedName>|<arm fields>|done=1
```

OO2 arm field orders are:

| Arm | Fields |
| --- | --- |
| `awaitLeafFirstWins` | `ownerTid contTid wakeDelta broadcastDelta resumeCount value` |
| `awaitOpOwner` | `ownerTid contTid wakeDelta broadcastDelta resumeCount value` |
| `awaitOpForeign` | `foreignTid ownerTid contTid wakeDelta resumeCount value` |
| `commitStartOwner` | `ownerTid contTid wakeDelta broadcastDelta resumeCount value` |
| `commitStart2Owner` | `ownerTid contTid wakeDelta broadcastDelta resumeCount value` |
| `placeOnOwner` | `ownerTid bodyTid contTid wakeDelta result value` |
| `placeOnSibling` | `ownerTid bodyTid contTid wakeDelta result value` |
| `sleepOwnerClock` | `ownerTid contTid wakeDelta broadcastDelta result` |
| `sleepForeignClock` | `fireTid ownerTid contTid wakeDelta result` |
| `awaitChildOwner` | `ownerTid contTid wakeDelta broadcastDelta value` |
| `recvQueryOwner` | `ownerTid contTid wakeDelta result bytesLen bytesHex` |
| `recvWithOwner` | `ownerTid contTid wakeDelta result bytesLen bytesHex` |
| `recvWithForeignTimer` | `fireTid ownerTid contTid wakeDelta result` |
| `recvAsyncOwner` | `ownerTid contTid wakeDelta result bytesLen bytesHex` |
| `recvAsyncCancelForeign` | `cancelTid ownerTid contTid wakeDelta result count` |
| `sendAsyncOwner` | `ownerTid contTid wakeDelta result` |
| `startWatcherDifferential` | `ownerTid contTid controlDelta totalDelta watcherDelta settlement value` |
| `postCloseAdmittedOwner` | `ownerTid oldResumeWake closedSeen secondTid secondWakeDelta secondValue secondCount foreignReg foreignCommit foreignWakeDelta` |

OO3 arm field orders are:

| Arm | Fields |
| --- | --- |
| `foreignPush`, `ownerPostStop`, `foreignPostStop`, `ownerPush` | `tid admission wakeDelta broadcastDelta taken takenValue takenAgain` |
| `ownerSibling` | `tid admission wakeDelta broadcastDelta taken takenValue takenAgain lane0Taken` |
| `ownerRawRead` | `ownerTid contTid wakeDelta result bytesLen bytesHex count` |
| `foreignRawTimer` | `fireTid ownerTid contTid wakeDelta result count` |

OO4 arm field orders are:

| Arm | Fields |
| --- | --- |
| `workerPush` | `prev0 prev1 pushAdmission pushW0 pushW1 pushTaken ownerAdmission ownerW0 ownerW1 ownerTaken` |
| `workerCommit` | `commitAdmission commitW0 commitW1 commitTaken ownerAdmission ownerW0 ownerW1 ownerTaken` |
| `workerSibling` | `pushAdmission pushW0 pushW1 pushTaken commitAdmission commitW0 commitW1 commitTaken` |
| `pollOffer` | `offerW0 offerW1 itemsCount itemsValue staleW0 staleW1 staleCount` |
| `workerStop` | `stopW0 stopW1` |
| `bothInstalled` | `pushW0 pushW1 pushC pushAdmission pushTaken commitW0 commitW1 commitC commitAdmission commitTaken pollW0 pollW1 pollC pollItems ownerPushW0 ownerPushW1 ownerPushC ownerPushAdmission ownerPushTaken ownerCommitW0 ownerCommitW1 ownerCommitC ownerCommitAdmission ownerCommitTaken stopW0 stopW1 stopC` |
| `fallbackOnly` | `pushC pushAdmission pushTaken commitC commitAdmission commitTaken pollC pollItems ownerPushC ownerPushAdmission ownerPushTaken ownerCommitC ownerCommitAdmission ownerCommitTaken stopC` |
| `seamSetReturn` | `prev0 prev2 prevClear aAfterPrev2 bAfterPrev2 pushA pushB pushAdmission pushTaken clearB push2A push2B push2Admission push2Taken` |
| `wakeLanesDirect` | `prev0 prev1 prev1Clear firstW0 firstW1 secondW0 secondW1 prevW1 thirdW0 thirdW1 prev0Clear` |

Word fields take only the listed values: `result` is one of `ok`, `data`, `deadline`, `cancelled`, `eof`,
`error`; `settlement` is one of `completed`, `failed`, `cancelled`; `foreignReg` is `none` or `some`;
`foreignCommit` is `accepted` or `refused`; `bytesHex` is lower-case hexadecimal and is empty exactly when
`bytesLen` is zero. For OO3, `admission` is `accepted` or `refused`, and `taken`, `takenAgain` and
`lane0Taken` are `some` or `none`. For OO4, each option-valued field (`prev0`, `prev1`, `prev2`, `prevClear`,
`prev1Clear`, `prev0Clear`) is `none` or `some`; `prevW1` is a decimal wake delta; each admission field is
`accepted` or `refused`, and each taken field is `some` or `none`. The peer's own line reports
`sentHex`/`sentLen` and `recvHex`/`recvLen` so byte relations bind the caller's record to the peer's report.

## OO1 — an owner-lane leaf settlement issues no wake; a foreign leaf fallback issues one

**Actor.** A compiled public-API Lean caller supplying a pinned handler.

**Boundary.** The public `Runtime.serveGroupCarriers` route on a fresh two-worker, one-carrier executor with a
counting carrier wake; one local loopback peer holds the connection open.

**Given.** The connection is accepted on worker 0's owner lane.

**When.** The handler runs two `PinnedConn.awaitLeaf` settlements in sequence.

1. *Owner arm.* The registration records `ownerTid := IO.getTID.toNat`, reads the counter and
   `Executor.snapshot`, calls `resume (.value 25)` synchronously and then calls a second
   `resume (.value 99)` that first-wins must drop, reads the counter and snapshot again, and stores
   `ownerWakeDelta` and `ownerBroadcastDelta` from those readings. Its continuation runs a second
   `awaitLeaf` whose registration records `ownerContTid`, the resumed `ownerValue`, increments
   `ownerResumeCount` and resumes synchronously.
2. *Foreign arm.* A fresh `awaitLeaf` registration records owner lane identity and spawns a dedicated IO
   thread that waits on a fixture gate. That thread records `foreignTid`, reads the counter and snapshot,
   calls `resume (.value 26)` twice (the second is dropped), reads the counter and snapshot again, stores the
   foreign deltas, and waits on a completion event so its thread identity stays live while the owner
   continuation runs. The registration returns without resuming. The owner continuation runs a final
   `awaitLeaf` whose registration records `foreignContTid`, the resumed `foreignValue`, increments
   `foreignResumeCount`, signals the foreign thread's completion event and resumes.

**Then.** The parsed record holds `ownerWakeDelta = 0`, `ownerBroadcastDelta = 0`, `ownerResumeCount = 1`,
`ownerValue = 25`, `ownerContTid = ownerTid`, `foreignWakeDelta = 1`, `foreignResumeCount = 1`,
`foreignValue = 26`, `foreignContTid = ownerTid` and `foreignTid ≠ ownerTid`; `foreignBroadcastDelta` is
recorded as an observation only because no deterministic parked waiter is staged on the served route.

**Why.** A settlement made by the owner carrier must not pay for or wake its own lane; the foreign fallback
must still wake the owner so an awaited result completed elsewhere reaches the carrier.

## OO2 — the audited settlement sites on the owner lane and their foreign controls

**Actor.** A compiled public-API Lean caller supplying a pinned handler.

**Boundary.** For each arm, a fresh metered executor, group route, loopback connection and counting carrier
wake; each arm installs its wake in `announce` and prints one `oz2` record. `placeOnSibling` uses two
carriers so the body can run on worker 1; the other arms use one carrier.

**Given.** The handler runs on the connection's worker-0 owner lane, except the body step of
`placeOnSibling`, which runs on worker 1.

**When.** Each arm exercises one public settlement path and reads the wake delta on the exact commit window,
with the foreign-thread arms staged from the unregistered main thread or a dedicated unregistered IO thread:

- `awaitLeafFirstWins`: owner `awaitLeaf` resumes twice; the second resume is dropped, and the continuation
  records the single resumed value and TID.
- `awaitOpOwner` / `awaitOpForeign`: `PinnedConnRoute.awaitOp` completes with `7` from the owner lane or from
  a dedicated unregistered thread that stays live until the owner continuation runs.
- `commitStartOwner` / `commitStart2Owner`: `PinnedConnRoute.commitStart` / `commitStart2` complete with `9` /
  `10` from the owner lane.
- `placeOnOwner` / `placeOnSibling`: `Pinned.placeOn 0 .strict` or `Pinned.placeOn 1 .strict` completes its
  body with `11` / `12`; the body reads the wake window around its outcome commit.
- `sleepOwnerClock` / `sleepForeignClock`: `Pinned.sleep` on a fake `Clock` whose `scheduleCancel` fires
  synchronously on the owner lane or later from the unregistered main thread.
- `awaitChildOwner`: `Pinned.spawn (Pinned.ret 15)` followed by `Pinned.await` of the child.
- `recvQueryOwner`, `recvWithOwner`, `recvAsyncOwner`, `sendAsyncOwner`: `PinnedConn.recv?`,
  `PinnedConn.recvWith?` with a manual deadline clock, `PinnedConn.recvAsync` and `PinnedConn.sendAsync` over the
  loopback peer with fixed bytes; the peer reports the bytes it sent or received.
- `recvWithForeignTimer`: the manual deadline clock's fire closure is invoked from the unregistered main
  thread while the owner step is arming, so the timer wins and the result is `deadline`.
- `recvAsyncCancelForeign`: `ctx.cancel` from the route body is cancelled from the unregistered main thread
  with `Task.Task.cancel ⟨taskCell, cancel⟩ (Runtime.sharedPush e) ()`; the peer holds silent until the main
  thread writes a fixture flag file after the cancellation returns, then sends late fixed bytes.
- `startWatcherDifferential`: a same-run owner-lane control reads the wake of one accepted
  `Executor.tryPushPinnedRaw 0` and takes the item with `Executor.takePinned 0`; then `Pinned.start` with
  `Pinned.ret 14` and `PinnedEntry.await` are measured over the same detector, yielding
  `watcherDelta = totalDelta - controlDelta`.
- `postCloseAdmittedOwner`: an owner `awaitLeaf` registration spawns a steward thread calling public
  `Executor.stop`; the stop's closed item delivers the closed error to `Pinned.handle`, whose fallback runs a
  second admitted-lane `awaitLeaf` after the close, while the steward invokes the stale first resume after the
  stop (refused, no wake). After the route returns, the unregistered main thread calls
  `OwnerStop.register` (answers `none`) and `OwnerStop.commitOwner` with a stale id (answers `refused`).

**Then.** For every owner arm `wakeDelta = 0` (or `watcherDelta = 0` for `startWatcherDifferential` and
`secondWakeDelta = 0` plus `oldResumeWake = 0` for `postCloseAdmittedOwner`), `broadcastDelta = 0` where the
record carries it, the continuation TID equals the recorded owner TID, and the fixed value, result, settlement,
`resumeCount = 1`, `count = 1`, `closedSeen = 1` and `secondCount = 1` relations hold as listed above. For the
foreign arms `wakeDelta = 1`, the foreign/fire/cancel TID differs from `ownerTid`, the continuation TID equals
`ownerTid`, `placeOn*` reports `result = ok`, `placeOnSibling` reports `bodyTid ≠ ownerTid`,
`recvWithForeignTimer` reports `result = deadline`, `recvAsyncCancelForeign` reports `result = cancelled` and
`count = 1`, and `startWatcherDifferential` reports `settlement = completed`, `value = 14`,
`watcherDelta = totalDelta - controlDelta` and `watcherDelta = 0`. `sendAsyncOwner` binds the peer's received
bytes to the fixed payload `oz-tx` (`6f7a2d7478`, length 5), the receive arms bind `bytesHex`/`bytesLen` to the
peer's fixed send (`6f7a3031`, `6f7a3032`, `6f7a3034`, length 4), and `postCloseAdmittedOwner` reports
`foreignReg = none`, `foreignCommit = refused` and `foreignWakeDelta = 0`.

**Limits.** (a) The `Pinned.placeOn` strict-refusal settlement is not isolated here: with a live executor the
placement is accepted, and after a stop the strict registration path is not separable without a staged cell
close race; its refusal/first-wins behavior remains covered by the existing pinned and machine-await contracts
plus the two `placeOn` outcome arms above. (b) An explicit `PinnedConn.close` racing a pending transport
read/write is covered by `tests/pinned-recv-contract.sh` and `tests/stop-drain-contract.sh`; OO2 covers owner
`Executor.stop` with the closed error and an admitted post-close lane at `awaitLeaf`, and a foreign cancellation
with a late completion at `recvAsync`, without duplicating the close-outcome matrix. (c) A stop completion at
`recv?`, `recvWith?`, `recvAsync` or `sendAsync` is queued by `Executor.stop` itself, not by the settlement
commit; OO2 covers stop first-wins and the post-close admitted lane at `awaitLeaf`. (d) `Pinned.start`'s
watcher wake is isolated by the same-run differential because the start path's placement push changes with the
owner-lane pinned push; no raw total wake is pinned. (e) No parked-waiter broadcast assertion is made on the
served route: `pinnedBroadcasts` deltas are recorded as observations, while the owner broadcast delta is
asserted zero because owner origin never notifies. (f) The two-worker `Executor.snapshot` fields are read
individually and are not a globally atomic view; the wake delta comes from the fixture counter around the
commit window.

## OO3 — owner-lane pushes issue no wake; foreign, sibling, post-stop and raw-delivery controls

**Actor.** The shared OO1-OO3 compiled Lean caller supplies the OO3 bare-executor operations and connection
handler. It imports `LeanIn.Sched.LaneProvenance` unconditionally for `withLane` on the bare-executor arms;
the OO3 connection arms use only the public modules and surfaces and do not call `withLane`.

**Boundary.** Five bare-executor arms drive a fresh `Executor.new Nat 256 1` or `Executor.new Nat 256 2` with a
counting wake installed through `Executor.setCarrierWake`, calling `Executor.tryPushPinnedRaw`,
`Executor.takePinned` and `Executor.snapshot`; two connection arms use the public
`Runtime.serveGroupCarriers` route on a fresh two-worker, one-carrier executor with the counting carrier wake
installed in `announce` and one loopback peer.

**Given.** Each bare arm starts with an empty executor and its fixture counter at zero, except the post-stop
arms which call `Executor.stop` before installing the counting wake so the delta reads the push alone. The
connection arms accept on worker 0's owner lane; `ownerRawRead` reads from a peer that sends the fixed four
bytes `6f7a3231`, and `foreignRawTimer` uses a peer that holds silent while a fake timer schedule stores its
fire closure for the unregistered main thread to invoke.

**When.** Each arm prints one `oz3` record:

- `foreignPush` (control): the unregistered main thread pushes item 32 to worker 0, reads the wake and
  broadcast deltas around the push, and takes worker 0's lane twice.
- `ownerSibling` (control): a thread bound to lane `(e.ownerInstanceId, 0)` by
  `LaneProvenance.withLane` pushes item 35 to worker 1, reads the deltas around the push, and takes worker 1
  twice and worker 0 once; ownership is keyed to the exact worker, so lane 0 pushing worker 1 takes the foreign
  path.
- `ownerPostStop` / `foreignPostStop` (controls): an owner-bound or unregistered caller pushes item 33 after
  `Executor.stop` and takes the lane twice; the push is refused and appends nothing.
- `ownerRawRead` (preserved outcome): the handler records `ownerTid` and the counter, calls
  `PinnedConn.recvOnDeliverRoute pc 4096` inside `Pinned.handle`, reads the counter again, and records
  `contTid`, the outcome word, byte length and hex, and increments `count`. The result word is `data` for
  `some bytes`, `eof` for `none` and `error` for a raw failure.
- `foreignRawTimer` (control): the handler records `ownerTid`, supplies a schedule that stores the fire closure
  and signals a fixture event after read admission, and calls `PinnedConn.recvTimeoutAfterSubmit pc schedule
  1000 4096` inside `Pinned.handle`; the unregistered main waits for the event, records `fireTid`, reads the
  counter, invokes the fire closure, reads the counter again and records `wakeDelta`; the continuation records
  `contTid`, the result word (`deadline` for `none`, `eof` for `some none`, `data` for `some (some bytes)`,
  `error` for a raw failure) and increments `count`.
- `ownerPush`: a thread bound to lane `(e.ownerInstanceId, 0)` pushes item 31 to worker 0, reads the wake and
  broadcast deltas around the push, and takes the lane twice.

**Then.** Every record matches the strict grammar. For the bare arms, `foreignPush` has `admission = accepted`,
`wakeDelta = 1`, `broadcastDelta = 0`, `taken = some`, `takenValue = 32`, `takenAgain = none`; `ownerSibling`
has `admission = accepted`, `wakeDelta = 1`, `broadcastDelta = 0`, `taken = some`, `takenValue = 35`,
`takenAgain = none`, `lane0Taken = none`; both post-stop arms have `admission = refused`, `wakeDelta = 0`,
`broadcastDelta = 0`, `taken = none`, `takenValue = 0`, `takenAgain = none`; `ownerPush` has
`admission = accepted`, `wakeDelta = 0`, `broadcastDelta = 0`, `taken = some`, `takenValue = 31`,
`takenAgain = none`. For `ownerRawRead`, `ownerTid = contTid`, `wakeDelta = 0`, `result = data`,
`bytesLen = 4`, `bytesHex = 6f7a3231`, `count = 1`, and the peer reports `sentHex = 6f7a3231` and `sentLen = 4`.
For `foreignRawTimer`, `fireTid ≠ ownerTid`, `ownerTid = contTid`, `wakeDelta = 1`, `result = deadline` and
`count = 1`.

**Why.** The owner lane is the thread running its own step and returns to its own take loop, so an owner-origin
push owes no readiness, broadcast or wake; a foreign push, a push from another lane and a foreign raw
completion still wake the target, and a post-stop push is refused with no wake and no append.

**Limits.** (a) The connection raw arm cannot observe the owning loop's native `npUvCtxWheelWake` through the
public counting `setCarrierWake` callback, so `wakeDelta = 0` on `ownerRawRead` is a preserved outcome rather
than an isolated native-wake measurement; the owner native-wake skip is covered behaviorally by the owner
continuation on the owner TID without a counted wake together with OO2 and the existing pinned connection
contracts. (b) No deterministic parked waiter is staged on the bare arms, so `broadcastDelta = 0` is an
observation and control: the foreign path with no parked waiter does not notify either. (c) Raw read single
settlement is one continuation (`count = 1`); late or duplicate inertness and close/cancel races remain covered
by OO2 and the existing pinned receive, connection and stop-drain contracts. (d) The foreign raw timer's
`wakeDelta = 1` counts the installed `setCarrierWake` callback, not a production native per-worker wake.
(e) The group route's `ownerPush` is `pinnedOwnerPush`; born-pinned `ownerLegRoute` routes have no separate
outbound arm here, and OO2 plus the existing pinned contracts cover those connections. (f) No external network,
model or live clock is reached; the timer schedule is fake only.

## OO4 — per-worker wake seam routes targeted wakes and preserves the public carrier-wake fallback

**Actor.** A compiled Lean caller that imports `LeanIn.Sched.Executor` and `LeanIn.Sched.LaneProvenance` and
drives a fresh bare `Executor.new Nat 256 2` per arm.

**Boundary.** The additive internal per-worker wake seam `Executor.setWorkerWake` and
`Executor.wakeOwnerLanes`, the preserved public `Executor.setCarrierWake` fallback, `Executor.tryPushPinnedRaw`,
`Executor.takePinned`, `Executor.ownerStop`/`OwnerStop.register`/`OwnerStop.commitOwner`, `Executor.stop`, and
the exported runtime-internal owner-poll operations `Executor.beginOwnerPoll`, `Executor.offerOwnerItem` and
`Executor.endOwnerPoll`. No peer, route, ready line, network, model or live clock is used.

**Given.** Each arm starts with a fresh two-worker bare executor and fresh fixture `IO.Ref Nat` counters; a
wake installed by `Executor.setWorkerWake` increments its worker's counter, and a carrier wake installed by
`Executor.setCarrierWake` increments the carrier counter. Counters are read before and after the exact
operation whose delta is recorded. Lanes are bound with `LaneProvenance.withLane e.ownerInstanceId i`.

**When.** Each arm prints one `oz4` record:

- `workerPush`: install worker 0 and worker 1 wakes (`prev0 = prev1 = none`); the unregistered main pushes item
  41 to worker 0, reads the deltas and takes worker 0; a thread bound to lane 0 pushes item 42 to worker 0,
  reads the deltas and takes worker 0.
- `workerCommit`: install worker 0 and worker 1 wakes; register item 43 with `ownerStop` of worker 0, and from
  the unregistered main call `commitOwner` with that id and item 43, read the deltas and take worker 0; a
  thread bound to lane 0 registers item 44 and calls `commitOwner` with its id, reads the deltas and takes
  worker 0.
- `workerSibling`: install worker 0 and worker 1 wakes; a thread bound to lane 0 pushes item 46 to worker 1 and
  takes worker 1, then registers item 47 with `ownerStop` of worker 1 and calls `commitOwner`, reads the deltas
  and takes worker 1; the caller lane is worker 0, so both operations take the foreign fallback targeting
  worker 1's wake.
- `pollOffer`: install worker 0 and worker 1 wakes; `beginOwnerPoll`, offer item 51 under the session key, read
  the deltas, and `endOwnerPoll` the key (returning `itemsCount = 1`, `itemsValue = 51`); then offer item 52
  under the retired key, read the deltas, and read the executor snapshot's pending owner-poll length.
- `workerStop`: install worker 0 and worker 1 wakes and call `Executor.stop`, reading each wake delta around
  the stop.
- `bothInstalled`: install worker 0 and worker 1 wakes and a carrier wake; run a foreign push (item 61), an
  unregistered `commitOwner` (item 62), a live owner-poll offer (item 63) and, under lane 0, an owner push
  (item 64) and an owner commit (item 65), reading all three deltas around each; finish with `Executor.stop`
  and read all three deltas around it.
- `fallbackOnly`: install only a carrier wake; run a foreign push (item 71), an unregistered `commitOwner`
  (item 72), a live owner-poll offer (item 73) and, under lane 0, an owner push (item 74) and an owner commit
  (item 75), reading the carrier delta around each; finish with `Executor.stop` and read the carrier delta.
- `seamSetReturn`: install wake `a` at worker 0 (`prev0 = none`) and wake `b` at index 2, which normalizes to
  slot 0 (`prev2 = some`, returning `a`); invoke the returned wake and read the deltas around the invocation;
  foreign-push item 44 to worker 0 and read the deltas; clear slot 0 with `setWorkerWake 0 none`
  (`prevClear = some`, returning `b`); invoke the returned wake and read the delta; foreign-push item 45 to
  worker 0 and read the deltas.
- `wakeLanesDirect`: install worker 0 and worker 1 wakes; call `wakeOwnerLanes` and read both deltas; clear
  worker 1 (`prev1Clear = some`); call `wakeOwnerLanes` and read both deltas; invoke the returned previous wake
  and read its delta; clear worker 0 (`prev0Clear = some`); call `wakeOwnerLanes` and read both deltas.

**Then.** Every record matches the strict grammar. `workerPush` reports `prev0 = prev1 = none`,
`pushAdmission = accepted`, `pushW0 = 1`, `pushW1 = 0`, `pushTaken = some`, `ownerAdmission = accepted`,
`ownerW0 = 0`, `ownerW1 = 0`, `ownerTaken = some`. `workerCommit` reports `commitAdmission = accepted`,
`commitW0 = 1`, `commitW1 = 0`, `commitTaken = some`, `ownerAdmission = accepted`, `ownerW0 = 0`,
`ownerW1 = 0`, `ownerTaken = some`. `workerSibling` reports `pushAdmission = accepted`, `pushW0 = 0`,
`pushW1 = 1`, `pushTaken = some`, `commitAdmission = accepted`, `commitW0 = 0`, `commitW1 = 1`,
`commitTaken = some`. `pollOffer` reports `offerW0 = 1`, `offerW1 = 0`, `itemsCount = 1`, `itemsValue = 51`,
`staleW0 = 0`, `staleW1 = 0`, `staleCount = 0`. `workerStop` reports `stopW0 = stopW1 = 1`. `bothInstalled`
reports each foreign push, commit and poll offer running worker 0's wake and the carrier wake once with
worker 1's wake zero, each owner push and commit running none of the three wakes, all admissions accepted and
taken fields `some`, and `stopW0 = stopW1 = stopC = 1`. `fallbackOnly` reports each foreign push, commit and
poll offer running the carrier wake once, each owner push and commit running the carrier wake zero times, all
admissions accepted and taken fields `some`, `pollItems = 1`, and `stopC = 1`. `seamSetReturn` reports
`prev0 = none`, `prev2 = some`, `prevClear = some`, `aAfterPrev2 = 1`, `bAfterPrev2 = 0`, `pushA = 0`,
`pushB = 1`, `pushAdmission = accepted`, `pushTaken = some`, `clearB = 1`, `push2A = 0`, `push2B = 0`,
`push2Admission = accepted`, `push2Taken = some`. `wakeLanesDirect` reports `prev0 = prev1 = none`,
`prev1Clear = some`, `firstW0 = 1`, `firstW1 = 1`, `secondW0 = 1`, `secondW1 = 0`, `prevW1 = 1`,
`thirdW0 = 0`, `thirdW1 = 0` and `prev0Clear = some`.

**Why.** A foreign push, commit or owner-poll offer wakes only the target worker's installed lane wake (plus
the installed public carrier wake when present), an owner-origin operation wakes nothing, stop wakes every
installed lane wake and the carrier wake once, and the public carrier-wake fallback keeps working on a bare
executor without per-worker wakes.

**Limits.** (a) OO4 pins the bare-executor seam, targeted and fallback routing, and stop; production driver,
shared-route and server-loop installation of native per-worker wakes is not separately observed here, and the
existing public-wake, caller-loop-serve, lane-integration and stop-drain contracts cover those entries.
(b) Fixture wakes are counters, not native wheel wakes; no recursion or deadlock claim is made beyond each
installed callback running once and each arm finishing within the watchdog (a hang is a setup timeout, not an
assertion). (c) Stop idempotence and double-stop are not claimed. (d) `beginOwnerPoll`, `offerOwnerItem` and
`endOwnerPoll` are exported runtime-internal executor operations; no private state is read, and the stale
pending count is read through `Executor.snapshot`'s `ownerPoll` field. (e) No clock, network or model is used.

## Exit status

`0` when the selected scenario's parsed record satisfies every stated relation; `1` when the scenario's own
relation does not hold; `2` on a setup, build, compile, link, peer, watchdog or record-format failure before any
assertion, including compiling `OO4` on a tree without the additive per-worker wake seam (named in the setup
error, which points to `OO4-base`); `3` only for the `OO4-base` base-observation selector, which extracts the
base revision, copies both contract files, builds `controls`, prints the absence-evidence,
detector-validity-control and equivalent-exposure-check role records and exits `3`.
