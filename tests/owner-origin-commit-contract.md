# Owner-origin pinned settlement commit contract

A pinned connection's awaited operations settle their outcome onto the connection owner's lane. When the
completing thread is the registered owner lane of the executor and worker the connection belongs to, the
settlement takes the owner-only pinned append and does not publish readiness, count a broadcast or invoke the
executor's installed carrier wake. Any other thread — an unregistered thread, another worker of the same
executor, or another executor's same-numbered worker — takes the foreign settlement with its readiness,
broadcast and installed wake. The owner-origin decision is made from the calling thread's runtime lane
registration, not from a caller-supplied context or worker field.

The actor in every scenario is a compiled Lean caller that imports only the supported public modules
(`LeanIn.Runtime.Net`, `LeanIn.Runtime.Basic`, `LeanIn.Runtime.Clock`, `LeanIn.Sched.Executor`,
`LeanIn.Task.Basic` and `LeanIn.Net.Error`) and observes only public surfaces: the public
`Runtime.serveGroupCarriers` route, `PinnedConn` and `PinnedConnRoute`, `Pinned`, `PinnedEntry`,
`Executor.setCarrierWake`, `Executor.snapshot`, `Executor.takePinned`, `Executor.tryPushPinnedRaw`,
`Executor.ownerStop`, `OwnerStop.register`/`commitOwner`, `Runtime.sharedPush`, `Runtime.wakeOwnerLoops` and
recorded `IO.getTID` values. No scenario reads a private queue, route cell, registry or context field.

Each scenario serves one same-host loopback connection through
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
it for the unregistered main thread to fire after a fixture event.

## Records

`ooo|ready=127.0.0.1:<port>` publishes the ephemeral loopback port. Each scenario prints one strict record whose
field order is fixed: every member is `key=value`, values carry no whitespace or `=`, non-word fields are
decimal, and `done=1` terminates the record.

```
oz1|case=OO1|ownerTid=<n>|ownerContTid=<n>|ownerWakeDelta=<n>|ownerBroadcastDelta=<n>|ownerResumeCount=<n>|ownerValue=<n>|foreignTid=<n>|foreignContTid=<n>|foreignWakeDelta=<n>|foreignBroadcastDelta=<n>|foreignResumeCount=<n>|foreignValue=<n>|done=1
oz2|case=OO2|arm=<fixedName>|<arm fields>|done=1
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

Word fields take only the listed values: `result` is one of `ok`, `data`, `deadline`, `cancelled`, `eof`,
`error`; `settlement` is one of `completed`, `failed`, `cancelled`; `foreignReg` is `none` or `some`;
`foreignCommit` is `accepted` or `refused`; `bytesHex` is lower-case hexadecimal and is empty exactly when
`bytesLen` is zero. The peer's own line reports `sentHex`/`sentLen` and `recvHex`/`recvLen` so byte relations
bind the caller's record to the peer's report.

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

## Exit status

`0` when the selected scenario's parsed record satisfies every stated relation; `1` when the scenario's own
relation does not hold; `2` on a setup, build, compile, link, peer, watchdog or record-format failure before any
assertion.
