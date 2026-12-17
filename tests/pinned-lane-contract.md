# Owner-only pinned lane contract

A group connection accepted by `Runtime.serveGroupCarriers` has its asynchronous completions enqueued on the accepting worker's owner-only pinned lane. Two verbs write that lane: the owner's, which takes no lane mutex, and the foreign one, which publishes the readiness word in the pinned cell (`LeanIn/Sched/Executor.lean:32-34`; `LeanIn/Runtime/PinnedCell.lean:75-76`) and broadcasts to every parked waiter when one is recorded. This contract observes both verbs at their public boundary: that an owner-made re-enqueue of its own step leaves the cell-local readiness word and broadcast count alone, and that a timer fired on another carrier still takes the foreign path — it raises the broadcast count while a waiter is parked, serves the continuation from the lane, and resumes the connection's owner on worker 0.

The boundary is a temporary native caller compiled against this tree's library, the shape `tests/raw-vm-multi-carrier-contract.sh` already uses. The caller starts the public group entry on two carriers (`Runtime.serveGroupCarriers`, `forceHandoff = true` so the first accepted socket is dispatched to worker 0's own loop), a loopback client is the peer, and the caller prints one record per scenario. It uses only public operations: `Runtime.serveGroupCarriers`, `Runtime.PinnedConn.acceptedLoopId?`, `Runtime.PinnedConn.recv`, `Runtime.PinnedConn.recvTimeout`, `Runtime.PinnedConn.awaitLeaf`, `Runtime.Io.driveOnce`, `Sched.Executor.newMetered`, `Sched.Executor.park`, `Sched.Executor.pushPinnedRaw`, `Sched.Executor.takeFor`, `Sched.Executor.snapshot`, `Sched.Executor.metrics`, `Sched.Executor.spawnInto`, `Sched.Executor.tickFor`, `LeanIn.Task.Item` and `LeanIn.Task.Cancel`. No production behavior is changed to make a record appear, and the local loopback client is the only peer: no remote service and no live clock.

**Limits.** Handlers are `PinnedConn → Pinned Unit`, and a handler failure travels as that computation's `Except IO.Error` outcome. A raw handler exception exiting a carrier in either group route returns in its existing inner `.error` after group listeners are aborted and closed before carrier-loop shutdown; other raw `IO` exceptions remain unsupported. Calling `Runtime.serveGroupCarriers` on an executor that already has carriers remains unsupported; this contract does not establish that case.

Thread fields are decimal thread ids. `acceptedLoop` is the owner thread of the loop that accepted the connection, read with `Runtime.PinnedConn.acceptedLoopId?` before the body's first operation. The record also carries each worker's recorded thread id from the metered executor, `metric0Tid` and `metric1Tid`, in worker order, and the worker indices `callbackWorker`, `connectionOwnerWorker`, `resumeWorker` / `sourceWorker` are computed by **equality** against that list (or from the loop id); a thread id is never used as a worker index.

## Records

`pl1` and `pl2` are `|`-separated; every numeric field is decimal and `receivedHex` is lower-case hexadecimal with a separate decimal byte count.

```
pl|ready=127.0.0.1:<port>
pl|scenario=PL1|beforeOwner=<n>|afterOwner=<n>|parkedBefore=<n>|parkedAfterOwner=<n>|laneBefore=<n>|laneAfterOwner=<n>|probeRecorded=<0|1>|probeReturned=<0|1>|controlBefore=<n>|controlAfter=<n>|lane2Drained=<0|1>|acceptedLoop=<tid>|callbackTid=<tid>|resumeTid=<tid>|firstTid=<tid>|metric0Tid=<tid>|metric1Tid=<tid>|callbackWorker=<w>|connectionOwnerWorker=<w>|resumeWorker=<w>|receivedHex=<hex>|receivedLen=<n>|outcome=<read|eof|error|none>|done=1
pl|scenario=PL2|beforeFire=<n>|afterFire=<n>|parkedBeforeFire=<n>|taken0Before=<n>|taken0After=<n>|acceptedLoop=<tid>|fireTid=<tid>|resumeTid=<tid>|metric0Tid=<tid>|metric1Tid=<tid>|sourceWorker=<w>|connectionOwnerWorker=<w>|resumeWorker=<w>|outcome=<timeout|read|error>|done=1
client|mode=<send|hold>|sentHex=<hex>|sentLen=<n>|replyHex=<hex>|replyLen=<n>|eof=<0|1>
```

`beforeOwner`/`afterOwner` and `beforeFire`/`afterFire` are readings of `Sched.Executor.Snapshot.pinnedBroadcasts`; `taken0Before`/`taken0After` are readings of that snapshot's worker-0 pinned take count. The client prints its own bytes, so PL1's `receivedHex`/`receivedLen` is bound to the exact bytes the client sent rather than to a value the caller chose.

The batch scenarios PL3–PL5 use the native bench-copy cell boundary and print one record each. Numeric fields are decimal; list fields are comma-separated decimal tags (empty when none). Duplicate, absent or malformed fields are setup errors (exit 2); a parsed field holding a value that violates its named relation is the scenario's own assertion (exit 1).

```
pl|scenario=PL3|ownerTag=<n>|ownerPushMt=<0|1>|foreignPushed=<tags>|admittedCount=<n>|foreignPushMt=<0|1>|preDepth=<n>|preTaken=<n>|preReady=<0|1>|preferAfterFirstTake=<n>|takeOrder=<tags>|drainReturnedNone=<0|1>|takeLockAttempts=<n>|postDepth=<n>|postTaken=<n>|postReady=<0|1>|payloadFinalizers=<n>|done=1
pl|scenario=PL4|pushed=<tags>|preDepth=<n>|preReady=<0|1>|firstTakeTag=<n>|firstTakeLockAttempts=<n>|readyAfterFirstTake=<0|1>|depthAfterFirstTake=<n>|takenAfterFirstTake=<n>|refillTag=<n>|refillAdmitted=<0|1>|readyAfterRefill=<0|1>|depthAfterRefill=<n>|takeOrder=<tags>|drainReturnedNone=<0|1>|drainLockAttempts=<n>|postDepth=<n>|postTaken=<n>|postReady=<0|1>|controlReady=<0|1>|controlDepth=<n>|controlTaken=<n>|controlEmptyTake=<0|1>|payloadFinalizers=<n>|done=1
pl|scenario=PL5|foreignPushed=<tags>|afterClosePushed=<tags>|firstTakeTag=<n>|refusedAdmission=<0|1>|refusedPreMt=<0|1>|refusedPostMt=<0|1>|refusedRcBefore=<n>|refusedRcAfter=<n>|refusedReadable=<0|1>|takeOrder=<tags>|preDrainDepth=<n>|preDrainTaken=<n>|preDrainReady=<0|1>|drainReturnedNone=<0|1>|drainLockAttempts=<n>|postDrainDepth=<n>|postDrainTaken=<n>|postDrainReady=<0|1>|finalizersBeforeDestroy=<n>|destroyTailTag=<n>|preDestroyDepth=<n>|preDestroyTaken=<n>|destroyed=<0|1>|finalizersAfterDestroy=<n>|postDestroyDepth=<n>|postDestroyTaken=<n>|postDestroyReady=<0|1>|lateForeignAdmission=<0|1>|finalizersAfterLate=<n>|postLateDepth=<n>|postLateTaken=<n>|postLateReady=<0|1>|destroyedAfterLate=<0|1>|finalizersAfterSecondDestroy=<n>|done=1
```

## The pinned lane's two verbs

`Sched.Executor.takeFor` alternates worker `i`'s own pool with its pinned lane. The lane is owner-only: no placement rule, flush, steal or shared pull can move an entry. `Sched.Executor.park` reads the parker's readiness word from its pinned cell while in the shared-cell critical section; a foreign pinned enqueue sets that cell-local word and broadcasts while waiters are parked, and an owner-made enqueue sets neither.

The group wrapper installs the connection's delivery route before the body's first step. A raw completion the owning loop drains, and an awaited continuation whose registering step names the owning worker, take the owner verb; a completion that can arrive on another thread — the standing case is a timer fire — takes the foreign verb. The `pinnedBroadcasts` reading is incremented only in the branch that actually issues `notifyAll` with a parked waiter recorded.

## PL1 — an owner re-enqueue of its own step is not a broadcast

A group connection owned by worker 0 registers an awaited pinned receive (`Runtime.PinnedConn.recv`). A chain of items in worker 0's own LIFO slot keeps that carrier inside its step: each link drives worker 0's loop once with `Runtime.Io.driveOnce`, refreshes the LIFO allowance, and re-enqueues its successor. The completion's delivery therefore happens inside a chain step's poll; the link that delivered it records its own thread as `callbackTid`, signals the delivery, and holds the carrier before its next take. The continuation is then in worker 0's pinned lane while the carrier is still inside that step.

Worker 2 is never started as a carrier. A dedicated `Sched.Executor.park 2` waiter is staged and observed recorded before the client is allowed to send; it is only a lane-2 waiter in the aggregate parked count, not a physical worker or carrier. The delivery's push is the only push in the measured window between `beforeOwner` and `afterOwner`. On a route whose owner push is the always-foreign push, the readiness bit is set and the lane-2 waiter is among those woken, so `pinnedBroadcasts` moves; on the owner route it does not.

While the continuation is still pending in the lane, a second dedicated `Sched.Executor.park 0` waiter probes worker 0's own readiness bit. On the owner route the bit is clear, so the probe records itself and stays parked (`probeRecorded = 1`, `probeReturned = 0` while the carrier is held). If either waiter neither records nor returns, the scenario was not staged and the check reports a setup error, not an assertion.

The scenario's own Then is:

```
pinnedBroadcastsAfterOwner - pinnedBroadcastsBeforeOwner == 0
```

After that reading, a row that stages a lane-2 entry with `Sched.Executor.pushPinnedRaw` is the affirmative control: the real foreign push raises the same count by one while the lane-2 waiter is parked, and the lane-2 entry is drained with `Sched.Executor.takeFor`. The check then asserts `callbackWorker = connectionOwnerWorker = resumeWorker = 0`, the recorded thread ids equal worker 0's metrics entry, and that the delivered continuation carried the client's exact bytes. The chain is released, the handler resumes on worker 0, and the group is joined.

## PL2 — a foreign timer delivery still wakes the owner

A second group connection owns worker 0 and registers `Runtime.PinnedConn.recvTimeout` with a clock whose schedule only stores the fire action. A chain drives worker 0's loop until the read and its deadline are registered, then stops; the live read keeps that loop busy, so the parked waiter is again a dedicated `Sched.Executor.park 0` probe on worker 0's own lane. Worker 1 is handed a task through `Sched.Executor.pushPinnedRaw`; the task states its own thread, then waits at a gate, so the baseline (`beforeFire`) is read with that probe as the only parked waiter.

The gate is opened by the fixture's caller and the stored fire is invoked on worker 1's thread. No live clock and no elapsed time participate: the deadline is a fixed value and the fake schedule never arms a timer. The fire withdraws the parked read and delivers the timeout continuation through the foreign verb, so `pinnedBroadcasts` rises by one at that push, worker 0's pinned lane serves the continuation (its take count rises by one), and the continuation resumes on worker 0's thread.

The check asserts `sourceWorker = 1`, `connectionOwnerWorker = 0`, `sourceWorker != connectionOwnerWorker`, `resumeWorker = 0`, `fireTid = metric1Tid`, `resumeTid = metric0Tid`, a broadcast delta of one and a worker-0 pinned-take delta of one. It passes on both the owner-route tree and the tree whose owner push is still the always-foreign push: a timer fire was already delivered through the foreign verb, so it is the affirmative control for the counter and the lane, not a second expected red.

## PL3 — batch foreign admission/take lock budget, owner priority, FIFO order and marking

**Boundary and fixture.** The bench copy of `PinnedCell` (`np_pinned_bench_cell_*`) and the existing bench probes (`np_pinned_probe_*`), compiled from the same `c/pinned_cell.c` under `-DPINNED_CELL_BENCH_ONLY` into `.lake/build/lib/libpinned_cell_bench.a`. The test-only fixture `tests/pinned-lane/BatchScenarios.lean` compiles into the shell's temporary directory and drives the cell through those C entry points as a deterministic single-threaded caller; no loopback, socket, network, live clock or external system participates.

**Given.** A fresh bench cell with the counted probe reset; owner item `100` pushed through `push_owner` (recording `ownerPushMt` from the push MT sample); eight foreign items `101…108` pushed through `try_push_foreign` (recording `foreignPushed`, `admittedCount`, and the last `foreignPushMt`); `preDepth`, `preTaken`, `preReady`. `prefer` is set to `1`, the lock-attempt counter is reset, and the cell is drained with `take` until `none` (recording `takeOrder`, `preferAfterFirstTake`, `drainReturnedNone`), then `takeLockAttempts`, the post-state readings and `payloadFinalizers` are read.

**Then.**

1. `takeOrder` equals `ownerTag ++ "," ++ foreignPushed` (owner priority first, then exact foreign push FIFO);
2. `admittedCount` equals the comma-count of `foreignPushed`, `foreignPushMt = 1` and `ownerPushMt = 1`;
3. `preDepth = 1 + admittedCount`, `postDepth = 0`, `postTaken = admittedCount + 1`, `preReady = 1`, `postReady = 0`, `drainReturnedNone = 1`, `preferAfterFirstTake = 0`;
4. `takeLockAttempts = 1` (one detach lock for the whole foreign batch, none for owner FIFO or backlog pops) while `admittedCount = 8`, so the budget is a batch relation, not a per-item one;
5. `payloadFinalizers = admittedCount + 1` (every accepted payload released exactly once after being taken).

**Reachability and base observation.** `red` at base `a9b7fa7ee15494e95291e62558536cf54511d94f`: the boundary and all symbols exist there, so this is not `new surface`. At base `take` locks once per foreign item popped, so the scenario's own `Then` fails at relation 4 with `takeLockAttempts = 8` observed against expected `1`; relations 1–3 and 5 hold at base as affirmative controls. A build, missing-symbol or setup failure is not a red.

**Focused command.** `nix develop -c bash tests/pinned-lane-contract.sh PL3`.

## PL4 — readiness and no lost wake across backlog detach and refill

**Boundary and fixture.** The same bench-copy cell and bench probes as PL3, driven by `tests/pinned-lane/BatchScenarios.lean` as a deterministic single-threaded caller; no loopback, socket, network or live clock participates.

**Given.** A fresh bench cell with the probe reset; four foreign items `201,202,203,204` pushed through `try_push_foreign` (recording `pushed`, `preDepth`, `preReady`); lock attempts reset; the first item taken (`firstTakeTag`, then `firstTakeLockAttempts`, `readyAfterFirstTake`, `depthAfterFirstTake`, `takenAfterFirstTake`); one refill foreign item `205` pushed (`refillTag`, `refillAdmitted`, `readyAfterRefill`, `depthAfterRefill`); lock attempts reset again; the remaining work drained with `take` until `none` (`takeOrder` includes the first item; `drainReturnedNone`), then `drainLockAttempts`, `postDepth`, `postTaken`, `postReady`. A second fresh bench cell is the control: one foreign item `206` pushed, one item drained, then `controlReady`, `controlDepth`, `controlTaken` and `controlEmptyTake` (a subsequent `take` returned `none`, encoded 1/0) are read, followed by the final `payloadFinalizers`.

**Then.**

1. `readyAfterFirstTake = 0`, `depthAfterFirstTake = pushedCount - 1` and `takenAfterFirstTake = 1` (detaching the inbound list clears readiness under the submission lock while the owner-only backlog holds the rest; depth includes the backlog);
2. `refillAdmitted = 1`, `readyAfterRefill = 1`, `depthAfterRefill = pushedCount` (the refill publishes readiness without losing backlog items);
3. `takeOrder` equals `pushed ++ "," ++ refillTag` (exact FIFO across detach and refill);
4. `drainLockAttempts = 1` (one detach for the refill batch, none for backlog pops; the initial take's lock was reset before this count) while the drain serves `pushedCount` remaining items (three backlog + one refill);
5. `postDepth = 0`, `postTaken = pushedCount + 1`, `postReady = 0`, `drainReturnedNone = 1`;
6. control: `controlReady = 0`, `controlDepth = 0`, `controlTaken = 1`, `controlEmptyTake = 1` (no push after drain sees ready clear and an empty take);
7. `payloadFinalizers = pushedCount + 1 + 1` (four initial, one refill, one control).

**Reachability and base observation.** `red` at base `a9b7fa7ee15494e95291e62558536cf54511d94f`: the boundary and all symbols exist there, so this is not `new surface`. At base the remaining inbound items keep `ready = 1` after the first foreign pop (readiness clears only when `foreign_head` becomes empty after the last pop), and each remaining foreign pop locks, so the scenario's own `Then` fails at relation 1 (`readyAfterFirstTake` observed `1` against expected `0`) and at relation 4 (`drainLockAttempts` observed `4` against expected `1`). Relations 2, 3, 5, 6 and 7 hold at base as controls.

**Focused command.** `nix develop -c bash tests/pinned-lane-contract.sh PL4`.

## PL5 — close, refusal, after-close FIFO, destroy with detached backlog and tombstone drops

**Boundary and fixture.** The same bench-copy cell and bench probes as PL3, driven by `tests/pinned-lane/BatchScenarios.lean` as a deterministic single-threaded caller; the refused-payload reading uses the retained-alias pattern (`np_pinned_probe_is_mt`, `np_pinned_probe_rc`, `np_pinned_probe_payload_tag`) and no loopback, socket, network or live clock participates.

**Given.** A fresh bench cell with the probe reset; foreign items `10,11,12` pushed through `try_push_foreign` (each accepted); one item taken (`firstTakeTag`); `close`; a counted payload tag `20` read with `refusedPreMt` and `refusedRcBefore`, pushed through `try_push_foreign` (`refusedAdmission`), then read with `refusedPostMt`, `refusedRcAfter` and `refusedReadable`; two close-path items `30,31` pushed through `push_after_close` (recording `foreignPushed`, `afterClosePushed`, `preDrainDepth`, `preDrainTaken`, `preDrainReady`); lock attempts reset; the cell drained with `take` until `none` (`takeOrder`, `drainReturnedNone`, `postDrainDepth`, `postDrainTaken`, `postDrainReady`, `drainLockAttempts`, `finalizersBeforeDestroy`); one more `push_after_close` item `40` (`destroyTailTag`, `preDestroyDepth`, `preDestroyTaken`); `destroy` (`destroyed`, `finalizersAfterDestroy`, `postDestroyDepth`, `postDestroyTaken`, `postDestroyReady`); three late pushes onto the tombstone (`push_owner` tag `50`, `try_push_foreign` tag `51` recording `lateForeignAdmission`, `push_after_close` tag `52`), then `finalizersAfterLate`, `postLateDepth`, `postLateTaken`, `postLateReady`, `destroyedAfterLate`; a second `destroy` and `finalizersAfterSecondDestroy`.

**Then.**

1. refusal: `refusedAdmission = 0`, `refusedPreMt = 0`, `refusedPostMt = 0`, `refusedRcBefore = refusedRcAfter` and `refusedRcBefore > 0`, `refusedReadable = 1` (refused payload not marked, consumed once, alias still live and readable);
2. `takeOrder` equals `foreignPushed ++ "," ++ afterClosePushed` (earlier items first, close-path items appended in FIFO after them), and `firstTakeTag` equals the first element of `foreignPushed`;
3. `preDrainDepth = 4`, `preDrainTaken = 1`, `preDrainReady = 1`; `postDrainDepth = 0`, `postDrainTaken = 5`, `postDrainReady = 0`, `drainReturnedNone = 1`;
4. `drainLockAttempts = 1` (one detach for the post-close refill batch; the remaining earlier backlog and close-path items are served without per-item locks);
5. `finalizersBeforeDestroy = 6` (initial three, two after-close drained, and the refused payload released once; no unserved release yet);
6. `preDestroyDepth = 1`, `preDestroyTaken = 5`; after destroy `destroyed = 1`, `postDestroyDepth = 0`, `postDestroyTaken = 5`, `postDestroyReady = 0`, `finalizersAfterDestroy = 7` (the unserved destroy-tail item released exactly once);
7. late pushes: `lateForeignAdmission = 0`, `finalizersAfterLate = 10` (three late payloads dropped exactly once, no queued release), `postLateDepth = 0`, `postLateTaken = 5`, `postLateReady = 0`, `destroyedAfterLate = 1`;
8. second destroy is idempotent: `finalizersAfterSecondDestroy = 10` (no double release).

**Reachability and base observation.** `red` at base `a9b7fa7ee15494e95291e62558536cf54511d94f`: the boundary and all symbols exist there, so this is not `new surface`. All close, refusal, order, depth, taken, finalizer, destroy and late-drop relations hold identically at base, except that base `take` locks per remaining foreign item, so the scenario's own `Then` fails at relation 4 with `drainLockAttempts = 4` observed against expected `1`. The intermediate readiness difference after the first take is deliberately not recorded or asserted in PL5 (PL4 owns readiness).

**Focused command.** `nix develop -c bash tests/pinned-lane-contract.sh PL5`.

## Command

In a clean checkout, run the setup step once; it resolves `.lake/packages` and builds the executable the fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run both scenarios of the combined check:

```bash
nix develop -c bash tests/pinned-lane-contract.sh PL1-PL2
```

`PL2` runs first, so its records exist whether or not PL1's assertion fails; `PL1` and `PL2` select one scenario each. The fixture builds `controls`, copies its link response, appends the runtime, task and executor objects a caller may need, compiles the caller, and links it with the socket shim. A missing `.lake/packages`, a tree without `lakefile.lean` or `lake-manifest.json`, a failed build, compile or link, a caller or client that does not run, a watchdog expiry, an absent, repeated or malformed record, or a staging barrier that never records is a setup error and exits 2. A record whose named relation does not hold is the scenario's own assertion and exits 1. The selected scenarios run against the tree they sit in.

Each batch scenario builds its own native driver (`BatchScenarios.lean`) against the same `controls` link response minus the `Controls` export object, without the PL1/PL2 socket shim caller and without starting a loopback server or client:

```bash
nix develop -c bash tests/pinned-lane-contract.sh PL3
nix develop -c bash tests/pinned-lane-contract.sh PL4
nix develop -c bash tests/pinned-lane-contract.sh PL5
```

## Pinned-lane batch-detach measurement record and go/no-go

This section is an additive printed-evidence record for the batch-detach prototype and the queue-level atomic evaluation. It asserts no timing threshold, and the PL1–PL5 scenario prose, records and assertions above are unchanged. `docs/PERFORMANCE.md` is **not owned** by this item and is **not edited**; the measurement record, go/no-go decision and limits live here and in the item report.

**Measured revisions and date.** Worktree branch `wi/p125`, measurement tip `1843ca6f835f410371bfd4b4369a4fc98326fccc`, containing the Slice 2 production candidate commit `458447d8fad50bbd280b3e63eb49dbe97c041a62` (O(1) batch detach of the inbound foreign FIFO into an owner-only backlog under the submission lock) on base `a9b7fa7ee15494e95291e62558536cf54511d94f`. All runs were on 2026-12-17 UTC, between 18:43:06Z and 18:44:47Z.

**Host, load and build state.** Local single host: `Linux 6.18.67 x86_64`, `nproc=32`, `AMD Ryzen 9 7950X3D 16-Core Processor` (32 logical CPUs); no cloud worker was created or used. Runs used no explicit CPU pinning (`pin-cpus none` where the driver accepts it). Build state was a warmed `.lake` build tree, not a clean tree: `measure.sh` and `controls` ran `lake build controls` on demand and the logs show `Replayed` modules, so timings belong to this warmed local build state and are not clean-tree measurements. Load averages (1/5/15-minute plus runnable/total) at run boundaries: harness before `6.47 5.79 5.20 7/4871 121503`, after `6.32 5.78 5.20 3/4808 134963` (driver records `loadBefore`/`loadAfter` `6.35,5.78,5.19,4/4868,124439` / `6.35,5.78,5.19,4/4865,132468`); controls `6.14 5.75 5.19` decreasing to `5.98 5.73 5.19`; pinned-private measure `5.66 5.67 5.17` to `4.32 5.36 5.08`; handoff-matrix `3.40 5.06 4.99` before and after; dispatch mailbox `3.21 4.99 4.97` before and after; Valgrind `2.87 4.83 4.91` before, `3.12 4.85 4.92` after. The host was shared and busy; no cross-invocation or cross-host ratio is claimed.

### Exact measurement commands

```bash
nix develop -c bash tests/pinned-lane/measure.sh --bursts 1,8,64 --producers 1,4 --rounds 256
nix develop -c bash tests/pinned-private-lane.sh --measure
nix develop -c lake exe controls --pinned-lane-bench --component-take owner-take --iterations 20000 --warmup-items 2000
nix develop -c lake exe controls --pinned-lane-bench --component-take foreign-take --iterations 20000 --warmup-items 2000
nix develop -c lake exe controls --pinned-lane-bench --owner-work 4096 --warmup-items 500 --items 3000 --warmup-seconds 1 --sample-seconds 3
nix develop -c lake exe controls --pinned-lane-bench --owner-work 4096 --items 3000 --work-only
nix develop -c lake exe controls --pinned-lane-bench --owner-work 4096 --items 3000 --gate-only
nix develop -c bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route shared-to-pinned --handoff mailbox --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit 1843ca6f835f410371bfd4b4369a4fc98326fccc
nix develop -c bash bench/dispatch.sh --scenario dispatch --mode cps --variant mailbox --workers 2 --streams 1 --iterations 200 --repeats 1 --pin-cpus none --commit 1843ca6f835f410371bfd4b4369a4fc98326fccc
valgrind --tool=memcheck --leak-check=full --show-leak-kinds=definite,indirect --errors-for-leak-kinds=definite,indirect --error-exitcode=99 /tmp/p125-valgrind-driver/pinnedLaneMeasure --bursts 1,8,64 --producers 1,4 --rounds 2 --commit 1843ca6f835f410371bfd4b4369a4fc98326fccc --date 2026-12-17T18:44:43Z --command valgrind-measure --host Linux 6.18.67 x86_64
```

The two additional calibration invocations `controls --pinned-lane-bench --owner-work 4096 --warmup-items 500 --items 3000 --warmup-seconds 1 --sample-seconds 3 --work-only` and the same with `--gate-only` were refused with exit status 1 and `uncaught exception: pinned bench: a calibration runs no cycle, so it takes no --warmup-items`; they produced no calibration row. The accepted calibration commands omit the cycle flags.

### Paired burst-latency harness

`tests/pinned-lane/measure.sh` runs the candidate production `PinnedCell` (`np_pinned_cell_*`) and the test-only base mechanism reference (`tests/pinned-lane/base_cell_ref.c`, labelled `mechanism-replica-of-base-a9b7fa7-take-semantics-not-whole-base-revision`, a take-semantics replica—not the whole base revision or executor) as paired, alternating arms in one invocation. Units are `ns/op`, percentile convention is nearest-rank, and every arm checks item IDs, order and finalizer counts. Samples shown are per-arm samples.

| burst | producers | samples | candidate p50 / p99 / p999 (ns/op) | reference p50 / p99 / p999 (ns/op) |
| --- | --- | --- | --- | --- |
| 1 | 1 | 256 | 801 / 1122 / 1312 | 781 / 1132 / 1343 |
| 1 | 4 | 1024 | 461 / 2034 / 2846 | 461 / 1954 / 2686 |
| 8 | 1 | 2048 | 321 / 972 / 1122 | 340 / 962 / 4368 |
| 8 | 4 | 8192 | 320 / 1462 / 2145 | 321 / 1503 / 2875 |
| 64 | 1 | 16384 | 320 / 802 / 1072 | 331 / 772 / 992 |
| 64 | 4 | 65536 | 261 / 651 / 1603 | 271 / 681 / 1723 |

The command exited 0 and printed `threshold`-free per-arm records (`pinnedlane|arm=...`); burst 1 shows little or no benefit (detach still takes one submission lock), and the larger-burst arms show lower p50 for the candidate while tail differences remain within a shared-host spread (for example burst 64 producers 1 p99 is 802 candidate vs 772 reference).

### Pinned-private-bench `--measure`

`nix develop -c bash tests/pinned-private-lane.sh --measure` completed one invocation with `threshold=none` (`pinned-private-lane|measure|invocations=1|status=completed|threshold=none`), over 30 interleaved pairs per workload with 10,000 items per arm (parked/timer handoff 100 items per arm). The reported multiplier is **candidate ns/item / reference ns/item, median of 30 same-workload per-pair ratios** (a lower multiplier is faster for the candidate):

| workload | metric | multiplier (median of 30 paired ratios) |
| --- | --- | --- |
| owner-continuation | owner | 0.397528 |
| foreign-bulk | producer-delivery | 0.242742 |
| foreign-bulk | bulk-completion | 0.246226 |
| parked-handoff | handoff | 0.949160 |
| timer-handoff | handoff | 1.069364 |

The reference arm is the base replica route (`base-replica`), while the candidate arm is `native-pinned-park` / `fire-to-push` where recorded; each arm checks `parkedAfter=0`, broadcast/taken deltas and completion. The timer-handoff multiplier is slightly above 1 (1.069364), so this record does not claim a timer-handoff win. The foreign-bulk and owner-continuation multipliers are same-pair local comparisons; they are not a whole-executor speedup claim.

### Controls component and owner-work evidence

All rows exited 0 with exact pairing (`pairing=exactId`, `unmatched=0`); the timed phase is one monotonic start/end pair per row.

| mode / command flags | items / samples | reported result |
| --- | --- | --- |
| `--component-take owner-take --iterations 20000 --warmup-items 2000` | 20000 items, 20000 matched | `nsPerDelivery=398` |
| `--component-take foreign-take --iterations 20000 --warmup-items 2000` | 20000 items, 20000 matched | `nsPerDelivery=82` |
| `--owner-work 4096 --warmup-items 500 --items 3000 --warmup-seconds 1 --sample-seconds 3` | 3000 items, 3000 matched | `nsPerDelivery=4677` (`ownerWork=4096`, `producer=foreign`, `gate=oneOpPrefixMutexWindow`) |
| `--owner-work 4096 --items 3000 --work-only` | 3000 cycles | `nsPerCycle=3674` (`workDigest=10441252853331361792`) |
| `--owner-work 4096 --items 3000 --gate-only` | 3000 cycles, 3000 acked | `nsPerCycle=7615` (`workDigest=10441252853331361792`) |

These are component and owner-work controls, not a threshold gate. The component owner-take (`398 ns`) and foreign-take (`82 ns`) numbers are single-call component readings of the existing bench driver; the owner-work split (`work-only 3674 ns/cycle`, `gate-only 7615 ns/cycle`) is context for the gate share and was not used as a pass/fail criterion.

### B219 shared-to-pinned / mailbox handoff-matrix (32 rows)

Exact command is the `handoff-matrix` line above (`--route shared-to-pinned --handoff mailbox --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1`). All 32 rows exited 0; each row has `samples=200`, `completed=dispatched` (200 for burst 1, 1600 for burst 8), `mode=cps`, `repeat=1`, `kernel=6.18.67`, `commit=1843ca6f835f410371bfd4b4369a4fc98326fccc`. Values are `nsPerOp / p50Ns / p99Ns / p999Ns` in nanoseconds:

| capacity | burst | workers | streams | contention | nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- | --- | --- |
| 8 | 1 | 2 | 1 | 0 | 15742 / 13576 / 46399 / 61267 |
| 8 | 1 | 2 | 4 | 0 | 20809 / 14227 / 829219 / 2460055 |
| 8 | 1 | 4 | 1 | 0 | 17794 / 16190 / 35016 / 60285 |
| 8 | 1 | 4 | 4 | 0 | 17787 / 14487 / 1170880 / 1645704 |
| 8 | 1 | 2 | 1 | 1 | 15550 / 13496 / 30939 / 63771 |
| 8 | 1 | 2 | 4 | 1 | 43488 / 89481 / 141560 / 4803708 |
| 8 | 1 | 4 | 1 | 1 | 35899 / 22523 / 294000 / 526803 |
| 8 | 1 | 4 | 4 | 1 | 47589 / 40287 / 1151703 / 1249450 |
| 8 | 8 | 2 | 1 | 0 | 148980 / 139035 / 235849 / 237903 |
| 8 | 8 | 2 | 4 | 0 | 116931 / 414039 / 815663 / 827516 |
| 8 | 8 | 4 | 1 | 0 | 113200 / 104269 / 187337 / 201002 |
| 8 | 8 | 4 | 4 | 0 | 135360 / 123315 / 11640780 / 12452225 |
| 8 | 8 | 2 | 1 | 1 | 115447 / 100692 / 292527 / 530561 |
| 8 | 8 | 2 | 4 | 1 | 213993 / 215550 / 8726469 / 11775876 |
| 8 | 8 | 4 | 1 | 1 | 135616 / 118185 / 435208 / 687579 |
| 8 | 8 | 4 | 4 | 1 | 155494 / 222604 / 4702245 / 13951830 |
| 64 | 1 | 2 | 1 | 0 | 29043 / 28153 / 44274 / 70484 |
| 64 | 1 | 2 | 4 | 0 | 24047 / 21551 / 1318321 / 2096363 |
| 64 | 1 | 4 | 1 | 0 | 14699 / 13475 / 32772 / 59002 |
| 64 | 1 | 4 | 4 | 0 | 20487 / 15930 / 945170 / 2787278 |
| 64 | 1 | 2 | 1 | 1 | 25591 / 17272 / 48863 / 1160861 |
| 64 | 1 | 2 | 4 | 1 | 36731 / 35959 / 1444320 / 2452882 |
| 64 | 1 | 4 | 1 | 1 | 37329 / 23165 / 329517 / 686397 |
| 64 | 1 | 4 | 4 | 1 | 29470 / 19056 / 2021810 / 2656780 |
| 64 | 8 | 2 | 1 | 0 | 120518 / 104448 / 220480 / 246039 |
| 64 | 8 | 2 | 4 | 0 | 127937 / 110100 / 9340018 / 20099438 |
| 64 | 8 | 4 | 1 | 0 | 107312 / 102866 / 148613 / 284883 |
| 64 | 8 | 4 | 4 | 0 | 129929 / 118957 / 10215886 / 12176209 |
| 64 | 8 | 2 | 1 | 1 | 120565 / 103647 / 281136 / 586167 |
| 64 | 8 | 2 | 4 | 1 | 134646 / 203839 / 6764602 / 17238019 |
| 64 | 8 | 4 | 1 | 1 | 124271 / 111061 / 257410 / 1231606 |
| 64 | 8 | 4 | 4 | 1 | 152158 / 138243 / 8723113 / 9415842 |

Minimum `nsPerOp` is `14699` at workers/streams/capacity/burst `4/1/64/1`, contention `0` (`p50Ns=13475`, `p99Ns=32772`, `p999Ns=59002`). The B219 comparison-shape rows at `2/1/64/1` are `29043 / 28153 / 44274 / 70484` (contention 0) and `25591 / 17272 / 48863 / 1160861` (contention 1). These are single-repeat local rows on a shared host; repeated runs and the full raw log in the run's scratch directory (the `p125-candidate-handoff-matrix.log` capture) remain the reference for spread.

### Dispatch mailbox arm

Exact command is the `dispatch --variant mailbox` line above (`workers=2 --streams=1 --iterations=200 --repeats=1`, samples 200, completed 200 for each outcome cell):

| outcome cell | nsPerOp | p50Ns | p99Ns | p999Ns |
| --- | --- | --- | --- | --- |
| join | 14384 | 13155 | 22623 | 44665 |
| cell | 15217 | 12524 | 28153 | 71806 |

### B219 §14.6 cross-host context (not a ratio)

`docs/PERFORMANCE.md` §14.6 reports a fixed-worker rerun on commit `0ec0edb` on the cloud worker `bench2-01a27fa0` with 8 online CPUs. That is a different host and a different commit from this local 32-logical-CPU `1843ca6` measurement, so the numbers below are **cross-host/cross-commit context only, not a ratio, speedup, or regression comparison**, and `docs/PERFORMANCE.md` itself is unchanged:

| source / route / handoff | settings | nsPerOp / p50Ns / p99Ns / p999Ns | commit / host context |
| --- | --- | --- | --- |
| §14.6 minimum shared-to-pinned / mailbox | 2/1/8/1 cont=0 | 19088 / 17676 / 34471 / 76663 | `0ec0edb`, 8-CPU cloud worker |
| §14.6 contention shared-to-pinned / mailbox | 2/1/64/1 cont=0 | 19239 / 18127 / 34341 / 65246 | `0ec0edb`, 8-CPU cloud worker |
| §14.6 contention shared-to-pinned / mailbox | 2/1/64/1 cont=1 | 23260 / 18287 / 60389 / 506129 | `0ec0edb`, 8-CPU cloud worker |
| this local handoff-matrix | 2/1/64/1 cont=0 | 29043 / 28153 / 44274 / 70484 | `1843ca6`, 32-logical-CPU local host |
| this local handoff-matrix | 2/1/64/1 cont=1 | 25591 / 17272 / 48863 / 1160861 | `1843ca6`, 32-logical-CPU local host |
| this local handoff-matrix minimum | 4/1/64/1 cont=0 | 14699 / 13475 / 32772 / 59002 | `1843ca6`, 32-logical-CPU local host |

### Valgrind Memcheck

`valgrind 3.27.1` ran the measurement driver with the exact command above (the driver source was compiled into a scratch directory by replicating `tests/pinned-lane/measure.sh`'s compilation, build exit status 0; runs used `--rounds 2`). Observed result: `exit_status=0`; `ERROR SUMMARY: 0 errors from 0 contexts (suppressed: 0 from 0)`; `definitely lost: 0 bytes in 0 blocks`; `indirectly lost: 0 bytes in 0 blocks`; `possibly lost: 288 bytes in 1 blocks`; `still reachable: 17,696 bytes in 36 blocks`; `total heap usage: 5,067 allocs, 5,030 frees, 873,548 bytes allocated`; Valgrind also printed client-stack-switching warnings from the Lean runtime. **Limits:** the measured executable was this reconstruction of the measurement driver, not a separate batch-scenario executable; `--rounds 2` is a small checked run; the 288-byte possibly-lost and 17,696-byte still-reachable blocks are reported as observed and not claimed as production leaks or vetted away. Existing `tests/pinned-private-lane.sh` Memcheck commands remain the reference for the production cell lifecycle; this run is only a driver-memory check.

### Go / no-go decisions

No timing threshold is asserted by any row above; decisions rest on the paired local evidence, the pinned behavior contracts and explicit safety/reclamation limits.

- **Batch detach under the existing submission lock: GO (implemented candidate at `458447d`).** The candidate removes per-foreign-item consumer locking and free-under-lock while keeping the mutex-free owner FIFO, producer admission, readiness/wake and close/stop/drop rules. Evidence: foreign-bulk paired multiplier `0.242742` (producer-delivery) and `0.246226` (bulk-completion), owner continuation `0.397528`, parked-handoff `0.949160`; lower p50 at bursts 8 and 64 producers 4 (`261` vs `271` ns/op), with burst 1 showing little or no gain; PL3/PL4/PL5 pin the batch take-lock budget, owner priority/FIFO, readiness/no-lost-wake and close/refusal/destroy/tombstone relations (red at base, green on candidate). Limits: single-host shared machine, warmed build tree, test-only base mechanism replica (not a whole-revision or whole-executor comparison), allocator/Lean marking/wake/executor work outside the queue arm, timer-handoff multiplier `1.069364` (no timer win claimed), and no weak-memory formal proof; production behavior is covered by existing PL1/PL2 and pinned-private-lane contracts while PL3–PL5 observe the bench copy compiled from the same `c/pinned_cell.c`.
- **Option 2 — atomic batch-head detach while retaining the producer admission lock: conditional/no-go in P125 (not implemented).** The measured win comes from doing one detach per batch rather than one lock per foreign item, and the owner's refill lock is taken only when `ready` is nonzero. Proceeding would require a same-workload A/B isolating the owner's submission-lock section (beyond the present candidate-vs-replica evidence), a specified acquire exchange/CAS ordering with close-marker-not-work and paused-producer reversal handling, and a producer admission/close-in-flight argument; even then `tryPushPinnedRaw` and `OwnerStop.commit` still take the submission lock, so the shared-lock surface is not eliminated. Conditional on those measurements and that safety/close argument; otherwise no-go in P125.
- **Option 3 — lock-free MPSC publication with CAS/exchange and owner reversal: no-go in P125.** It has no measured same-workload justification over the implemented batch detach and lacks a complete C11 acquire/release transitivity argument, node-reclamation/ABA scheme, in-flight producer admission/close accounting (including speculative-marking refusal rules), and wake separation. The prior spike probe is scratch-only and does not establish Lean marking, wake or close correctness; the recorded ~32 ns median gap is insufficient to justify reclamation machinery. No weak-memory proof or reclamation scheme is claimed here.
- **One-slot / bounded-ring replacement: no-go, fixed.** A full ring cannot express the pinned lane's `.refused` admission outcome, drop/consumption once semantics, owner re-enqueue priority, or spilling pinned work to the stealable inject lane; reserving a slot before publication can also strand FIFO order behind a suspended producer. The owner-level ring allocator is a separate design and is not part of this item.

**Ownership note.** `docs/PERFORMANCE.md` is not owned by P125 and is untouched; this additive section is the owned record of the measurement, go/no-go decision and limits, with the full raw logs retained in the run's scratch directory (the `p125-candidate-*` captures) and the item report.
