# Compiled awaited-item guard contract

A compiled `async def` child machine spawned as a `Task.Async` handle catches a raw `IO.Error` thrown by a
caller-supplied `Task.Async` operation it awaits through `LeanIn.Async.awaitOp` (the compiled
`Machine.awaitOp` path), routes the failure once into the machine's failure channel, runs its top-level
`finally do` finalizer before delivering the result, and settles the child handle before the enclosing
`Task.select` or `Runtime.Leaf.race` returns, leaving no unsettled child handle. Normal completion, typed
failure, transport abort and cancellation keep their existing behavior.

A separate pure-text scenario, `CIG4`, checks the documentation of the guard's scope and limits across the
owned reader-facing files and pins the interface awaitability and refusal tables; it performs no Lean build or
execution.

## Actor, boundary and observables

- **Actor.** A root `Task.Async` program on one bounded in-process `Runtime.runFresh` driver over a fresh
  single-carrier `Sched.Executor.new LeanIn.Task.Item 256 1`, a spawned compiled child machine declared inline
  with `async def` and a top-level `finally do` finalizer, and the caller-supplied `Task.Async` operation that
  child awaits.
- **Boundary.** The public `LeanIn.Task.Async.spawn` handle, the compiled `async def` entry and generated
  `Machine.awaitOp` lowering, `Task.select`, `Runtime.Leaf.race` with `Runtime.Hooks.new`, `Task.Join.value?`,
  `Task.Join.waiterCount`, `Task.Task.cancel`, `Task.Sync.Channel`, `Task.Item.ofAction`, the awaited context's
  public `resume`/`routeAt`/`resumeShared` routes, and the generated `runWithAbort` entry with a custom
  `AbortDestination`. Observations are held in mutex-guarded slots and an `IO.Ref`/`Std.Mutex` recorder.
- **Given/When/Then per scenario** are stated below. The child machine's finalizer increments a per-run
  counter and a per-run sequence; the enclosing operation records a return sequence when it returns, so a
  finalizer sequence before the return sequence shows the finalizer ran before delivery.
- **Why.** A raw throw from an awaited caller item must not escape the carrier or leave a spawned child handle
  unresolved while `select`/`race` reports completion; the machine's existing failure, finalizer and handle
  settlement paths must carry it.

No scenario reaches a socket, network service, language model, live clock or external filesystem. The only
synchronization is an in-process single-carrier executor, a capacity-1 `Task.Sync.Channel`, public `Join`
gates, and mutex-guarded recorder slots.

## Records

Each CIG1–CIG3 invocation prints exactly one record line with prefix `cig1|`, `cig2|` or `cig3|`; fields are
`key=value` separated by `|`, in the order written below. Numeric fields are decimal; enum fields are closed to
the values listed. Message text is asserted only as an equality relation to that record's same-run payload
field (or the stated fixed control payload), never as an unrelated free-form claim.

The subject fields, in order, are:

```text
payload | escaped | escapeKind | escapeMessage | enclosing | returned | winnerIndex |
valueChannel | valueKind | valueMessage | settledAtReturn | handleChannel | handleKind |
handleMessage | waiterCount | leakedChildren | finalizerCount | finalizerSeq | returnSeq
```

`escaped`, `returned` and `settledAtReturn` are `yes`/`no`; `escapeKind`, `valueKind`, `handleKind` and
`typedKind` are `userError`/`other`/`none`; `valueChannel`, `handleChannel`, `normalChannel`, `typedChannel`
and `cancelChannel` are `ok`/`error`/`none`; `enclosing` is `task.select`/`leaf.race`/`none`.

The three scenario record shapes are:

```text
cig1|<subject fields>|normalChannel|normalValue|normalFinalizerCount|typedChannel|typedKind|typedMessage|typedFinalizerCount
cig2|<subject fields>|normalChannel|normalValue|normalFinalizerCount|cancelChannel|cancelKind|cancelMessage|cancelFinalizerCount|cancelEscaped
cig3|<resume subject fields>|<routeAt subject fields>|<shared subject fields>|normalChannel|normalValue|normalFinalizerCount|abortObserverCount|abortReasonMatches|abortTypedHandlerCount
```

For `cig3`, each arm's subject fields are prefixed `resume`, `routeAt` or `shared` with the field name
capitalized: `${arm}Payload`, `${arm}Escaped`, `${arm}EscapeKind`, `${arm}EscapeMessage`, `${arm}Enclosing`,
`${arm}Returned`, `${arm}WinnerIndex`, `${arm}ValueChannel`, `${arm}ValueKind`, `${arm}ValueMessage`,
`${arm}SettledAtReturn`, `${arm}HandleChannel`, `${arm}HandleKind`, `${arm}HandleMessage`, `${arm}WaiterCount`,
`${arm}LeakedChildren`, `${arm}FinalizerCount`, `${arm}FinalizerSeq`, `${arm}ReturnSeq`.

The shell detector validates the exact key order and closed enums before its own Then, and in each invocation
its self-control accepts a canonical record and rejects near misses (`escaped=yes`, `returned=no`,
`settledAtReturn=no`, a broken payload-equality on value or handle message, a wrong error kind, nonzero
`waiterCount`/`leakedChildren`, `finalizerSeq` not before `returnSeq`, wrong/missing control fields, and wrong
abort counts). A detector self-control failure is a setup error (exit 2); a shape-valid record that fails its
own Then is exit 1.

`CIG4` is a pure-text detector and prints no record line; on success its invocation prints
`compiled-item-guard-contract|CIG4|ok`.

## CIG1 — synchronous raw throw from the awaited step, with `Task.select`

**Actor.** The root `Task.Async` program on a fresh single-carrier driver and the spawned compiled child
machine with its top-level `finally do` finalizer.

**Boundary.** `Task.Async.spawn`, the compiled `async def` entry and `LeanIn.Async.awaitOp` lowering,
`Task.select`, `Task.Join.value?`, `Task.Join.waiterCount` and the mutex-guarded recorder.

**Given.** The caller-supplied operation's step throws `IO.Error.userError "cig1-sync-payload"` synchronously.
Before the subject, the same child runs with the normal operation `(fun k ctx => k (.ok ()) ctx)` (recording
`cig1-normal` as the child's returned value) and with an operation returning
`.error (IO.Error.userError "cig1-typed-payload")` for the child to rethrow as a typed failure; each control
spawns and selects its child and records its finalizer count. The subject child is then spawned and recorded
in a mutex-guarded slot before `Task.select subjectHandle []` is called.

**When.** The driver fires the spawned child's item; the awaited step throws; the guard routes the failure
through the machine failure/completion path, runs the finalizer before delivery, settles the child handle and
lets `Task.select` return `(0, .error e)`. The child handle's `Join.value?` and `Join.waiterCount` are read at
the moment `select` returns, and the finalizer sequence is compared with the return sequence. The whole
`Runtime.runFresh` call is wrapped in a fixture `try ... catch` that records an escaped throw and then reads
the held child handle, so the base behavior is a recorded Then failure rather than a hang or setup error.

**Then.** The subject record has `enclosing=task.select`, `payload=cig1-sync-payload`, `escaped=no`,
`escapeKind=none`, `escapeMessage=none`, `returned=yes`, `winnerIndex=0`, `valueChannel=error`,
`valueKind=userError`, `valueMessage=payload`, `settledAtReturn=yes`, `handleChannel=error`,
`handleKind=userError`, `handleMessage=payload`, `waiterCount=0`, `leakedChildren=0`, `finalizerCount=1`,
`finalizerSeq < returnSeq`; the normal control has `normalChannel=ok`, `normalValue=cig1-normal`,
`normalFinalizerCount=1`; the typed control has `typedChannel=error`, `typedKind=userError`,
`typedMessage=cig1-typed-payload`, `typedFinalizerCount=1`.

## CIG2 — raw throw after real channel resumption, with `Runtime.Leaf.race`

**Actor.** As CIG1 plus a capacity-1 `Task.Sync.Channel` and a sender child program.

**Boundary.** As CIG1 plus `Task.Sync.Channel.recv`/`send`, `Runtime.Leaf.race` with `Runtime.Hooks.new`, and
`Task.Task.cancel`.

**Given.** Controls first run a normal child (recording `cig2-normal`) and a cancellation child parked on a
never-resuming operation whose handle is cancelled by
`Task.Task.cancel h push (.error (IO.Error.userError "cig2-cancel-payload"))` and then observed settled.
The subject operation awaits `Task.Sync.Channel.recv ch`, and after `recv` has parked signals a public `Join`
gate; the root spawns the subject child followed by a sender child that waits on that gate and then executes
`Task.Sync.Channel.send ch ()`. The root records the subject handle (and the sender handle for the leaked
count) in mutex-guarded slots and calls `Runtime.Leaf.race hooks (.ok "cig2-unused") subjectHandle []` (with an
empty loser list the race placeholder value is never used; its type is the child's `Except IO.Error String`
result type).

**When.** The sender's `send` enqueues the value and wakes the parked receiver retry as an `Item.ofDeferred`
carrying the awaited context token; the resumed continuation executes a raw `IO` throw
`"cig2-resumed-payload"`; the guard routes it once to machine fail, runs the finalizer, settles the handle and
lets race return.

**Then.** The subject record has `enclosing=leaf.race`, `payload=cig2-resumed-payload`, `escaped=no`,
`escapeKind=none`, `escapeMessage=none`, `returned=yes`, `winnerIndex=0`, `valueChannel=error`,
`valueKind=userError`, `valueMessage=payload`, `settledAtReturn=yes`, `handleChannel=error`,
`handleKind=userError`, `handleMessage=payload`, `waiterCount=0`, `leakedChildren=0`, `finalizerCount=1`,
`finalizerSeq < returnSeq`; the normal control has `normalChannel=ok`, `normalValue=cig2-normal`,
`normalFinalizerCount=1`; the cancellation control has `cancelChannel=error`, `cancelKind=userError`,
`cancelMessage=cig2-cancel-payload`, `cancelFinalizerCount=1`, `cancelEscaped=no`. `leakedChildren` counts
unresolved handles among the subject and sender children.

## CIG3 — raw throw from cancel-less route-pushed items, with transport-abort control

**Actor.** As CIG1 plus `Task.Item.ofAction`, the awaited context's `resume`/`routeAt`/`resumeShared` routes,
and the compiled `Op.Interface` abort path through generated `runWithAbort`.

**Boundary.** As CIG1 plus `Task.Item.ofAction` passed through the awaited context's three routes and the
compiled `Op.Interface` abort path with a custom `AbortDestination` observer.

**Given.** Controls first run the normal child (recording `cig3-normal`) and a direct `runWithAbort` abort
machine whose scripted `Op.Interface.sendFn` invokes its resume with
`.error (IO.Error.userError "cig3-abort-payload")`, recording the custom abort destination and the typed
handler count. Then three subject arms each spawn a child whose awaited operation step calls `ctx.resume`,
`ctx.routeAt 0` or `ctx.resumeShared` respectively with
`Task.Item.ofAction (throw (IO.userError "<arm>-payload"))` (a cancel-less action), each under its own
`Task.select` or `Runtime.Leaf.race` observation and recording the same subject fields with its arm prefix.

**When.** The driver fires each pushed cancel-less item; the wrapped awaited-context route catches the raw
throw, sets the awaited token, routes fail once, runs the finalizer, settles the child, and returns the
enclosing operation.

**Then.** The normal control has `normalChannel=ok`, `normalValue=cig3-normal`, `normalFinalizerCount=1`; the
abort control has `abortObserverCount=1`, `abortReasonMatches=yes`, `abortTypedHandlerCount=0`; each of the
three arms (`resume`, `routeAt`, `shared`) has `escaped=no`, `escapeKind=none`, `escapeMessage=none`,
`returned=yes`, `winnerIndex=0`, `valueChannel=error`, `valueKind=userError`, `valueMessage` equal to its
same-run `${arm}Payload` field, `settledAtReturn=yes`, `handleChannel=error`, `handleKind=userError`,
`handleMessage` equal to `${arm}Payload`, `waiterCount=0`, `leakedChildren=0`, `finalizerCount=1`,
`finalizerSeq < returnSeq`. The arm payloads are `resume-payload`, `routeAt-payload` and `shared-payload`.

## CIG4 — documentation scope, limits and interface tables

**Actor.** A reader of `docs/interface.md`, `docs/async-guide.md`, `docs/design/12-machine-spec.md`,
`docs/design/07-compiled-machines.md` and `LeanIn/Net/Process.lean` checking the documented awaited-item
guard scope, awaitability/no-new-row claim, limits and trusted-base boundary; the pure-text fixture reviewer
is the observer.

**Boundary.** The five tracked documentation files (normalized prose, the raw channel-matrix row and the
interface awaitability/refusal tables), plus the fixture's same-invocation detector. No Lean build, executor,
network, clock or external system is involved.

**Given.** The five documentation files on the tree under test, the retained channel-matrix row prefix, the
pinned interface table row counts and hashes, and a canonical/mutant documentation fixture in a temporary
directory removed on exit.

**When.** `nix develop -c bash tests/compiled-item-guard-contract.sh CIG4` runs the detector self-controls
first (the canonical documentation set is accepted; near-miss mutants are rejected) and then checks the
actual files, matching required literals case-sensitively against whitespace-normalized text except the
channel-matrix row prefix, which is matched raw on a line prefix exactly once.

**Then.** The detector holds when:

- `docs/interface.md` states the compiled awaited-item guard scope (synchronous `op.step`, awaited-token
  `Task.Item.ofDeferred`, route-pushed `resume`/`routeAt`/`resumeShared` items including cancel-less
  `Task.Item.ofAction` and other-token items), awaited-token skip, single failure delivery through
  `IntoRaise.ofIOError`, preservation of the outer cancellation skip, unchanged normal/typed/abort/cancellation
  behavior, rethrow after a result or failure, finalizer-before-delivery and child-handle settlement before
  `Task.select`/`Runtime.Leaf.race`, no new public effect verb/`Awaitable` instance/awaitability row or
  classifier-surface change, the contract citation (`CIG1–CIG3`), the runtime/task-layer trusted-base
  qualification, and all five guard limits (pinned-body `PinnedConnRoute.awaitOp`, direct public
  `LeanIn.Async.awaitOp`, generic hand-written `Task.Async.spawn`, hand-written
  `Async.finallyWith`/`Process.withSpawn` bodies, foreign-context inline callback).
- `docs/async-guide.md` states the `Guarded awaited item.` scope and single-delivery failure path, finalizer
  and handle settlement, no new public verb/`Awaitable`/table row, all five limits, the trusted-base
  no-theorem qualification, and the finalizer/limits summaries.
- `docs/design/12-machine-spec.md` states `Guarded awaited-item throws.` with the same scope, failure-once
  path, finalizer/handle settlement, no-new-row claim, the five limits, the trusted-base qualification, and
  the op-route cross-reference; its raw channel-matrix row prefix
  `| Raw IO step throws | **documented exclusion retained (not covered)**` occurs exactly once and that row's
  status cell states ``caller-supplied `Task.Async` item awaited by a non-pinned compiled machine is guarded``
  and `CIG1–CIG3`.
- `docs/design/07-compiled-machines.md` states `Guarded awaited-item raw throws.` with the route/cancel-less
  coverage, `IntoRaise.ofIOError` routing, finalizer/handle settlement, no-new-row claim, the five limits, the
  trusted-base qualification, and the contract citation (`CIG1–CIG3`).
- `LeanIn/Net/Process.lean` states that the compiled awaited-item guard does not change the hand-written
  bracket guarantee, the unchanged limits, and the `withSpawnPinned` unguarded hand-written
  `Async.finallyWith` / raw IO-lift step-`throw` boundary.
- The `docs/interface.md` awaitability table block (same extraction as `direct-machine-fast-path-contract.sh`
  `DM6`) has exactly `699` table rows and sha256
  `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`; its refusal table has exactly `82`
  rows and sha256 `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719`. The combined release
  tree adds the ten bounded stream-job queue rows (`LeanIn.Runtime.StreamJob.push`/`awaitOwner` `machine-op`;
  `new`, `attachOwner`, `tryPush`, `takeBatch`, `settle`, `close`, `cancel` and `destroy` `io`) plus the §4
  stream-job narrative paragraph, and the P305 per-worker ownership binding and chosen-worker stream-job
  rows plus the §4 ownership/session/refusal/lifecycle prose. The machine-awaitable
  pinned send addition added the two `LeanIn.Runtime.PinnedConn.sendAsync`/`sendAllAsync` `machine-op` rows
  beside the retained `recvAsync`/`recvWith?` rows and the C225 `LeanIn.Task.Async.finallyWith` row note,
  while the 10 class headings, 21 machine-direct rows and 82-row refusal table/hash are unchanged. The
  controlled UDP receive addition adds the two `LeanIn.Net.Udp.Client.recvFromWith?` and
  `LeanIn.Net.Udp.PinnedClient.recvFromWith?` `machine-op` rows and updates the UDP prose paragraph in
  `docs/interface.md`; the worker and owner-lane observation addition adds the two
  `LeanIn.Task.Async.currentOwnerLane?` and `LeanIn.Task.Async.worker?` `task-op` rows and updates the
  observation prose in `docs/interface.md`; the F246 single-owner direct-path addition adds the two `io` rows
  `LeanIn.Runtime.Io.CarrierLoop.directOpCounts` and `LeanIn.Runtime.serveSingleOwner`. The pinned-lane
  placement entry addition adds the eight awaitability rows `LeanIn.Runtime.Pinned.start`,
  `LeanIn.Runtime.Pinned.startOn`, `LeanIn.Runtime.Pinned.startShared`,
  `LeanIn.Runtime.Pinned.startOnShared`, `LeanIn.Runtime.PinnedEntry.await`,
  `LeanIn.Runtime.PinnedEntry.awaitShared`, `LeanIn.Runtime.PinnedEntry.cancel` and
  `LeanIn.Runtime.PinnedEntry.cancelShared`, plus the §4 prose note, §8 entry-form row and §9 typed-refusal
  note in `docs/interface.md`; its re-pin moved the extraction from the prior 582-row /
  `2ee3f4b83cd299f2c42b9dca6c274dbc9242f4690c928d88a41bb0d92fe995d8` value to the 590-row /
  `ed918fd3ae5326677437b5c894fc41471888b2fdf8b01994d11b378a33cb830f` value while the 10 class headings,
  21 machine-direct rows and 82-row refusal table/hash remained unchanged. The pinned caller-owned serve
  addition adds the one `io` row `LeanIn.Runtime.servePinned`, moving the extraction from the withdrawn
  590-row / `ed918fd3ae5326677437b5c894fc41471888b2fdf8b01994d11b378a33cb830f` value to the 591-row /
  `79785ded90413ab9c3d53c7cf83a4f6856e0036cc2c359718ec08d930c6f42e1` value; the 10 class headings,
  21 machine-direct rows and 82-row refusal table/hash remain unchanged. The owner-lane wait-any-of arms
  addition adds the four awaitability rows `LeanIn.Runtime.Submitted.start` and
  `LeanIn.Runtime.selectOwner` (`task-op`) and `LeanIn.Runtime.Submitted.take?` and
  `LeanIn.Runtime.Submitted.waiterCount` (`io`) plus the §4 owner-lane arms prose, moving the extraction
  from the withdrawn 591-row / `79785ded90413ab9c3d53c7cf83a4f6856e0036cc2c359718ec08d930c6f42e1` value to
  the then-current 598-row / `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9` value; the
  10 class headings, 21 machine-direct rows and 82-row refusal table/hash remain unchanged. The L293
  chosen-worker placement and rehomed serve addition adds the four awaitability rows
  `LeanIn.Runtime.Spawn.spawnOn` (`task-op`), `LeanIn.Runtime.serveRehomed` (`io`),
  `LeanIn.Runtime.Carriers.homeWakeCounts` (`io`) and
  `LeanIn.Runtime.wakeCarrierLoopIfRegistered` (`plumbing`) plus the §4 narrative prose, moving the
  extraction from the withdrawn 598-row /
  `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9` value to the 602-row /
  `c6cdf4d1e3947a5ec4ddf8b4b068537a231d937a2197072957f14df42d6b48c8` value; the 10 class headings,
  21 machine-direct rows and 82-row refusal table/hash remain unchanged. The A294 async and executor
  primitives addition adds the 25 awaitability rows for the AwaitSlot, StreamMailbox, Task.Slot,
  inline start, blocking continuation and pool-submission additions, moving the extraction from the
  withdrawn 598-row / `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9` value to
  the 623-row / `637b6b9b9cb5e7ca9a4808d68982df35e78ae1e15c4fd99648e6929c99dfdb3f` value; the 10 class
  headings, 21 machine-direct rows and 82-row refusal table/hash remain unchanged. The replay merge
  combines the L293 four-row addition and the A294 25-row addition, moving the extraction from the
  withdrawn 602-row / `c6cdf4d1e3947a5ec4ddf8b4b068537a231d937a2197072957f14df42d6b48c8` and 623-row /
  `637b6b9b9cb5e7ca9a4808d68982df35e78ae1e15c4fd99648e6929c99dfdb3f` values to the 627-row /
  `896ca1fa4b215c974cd11fbdf3e2795a720e65553b1e1835ee2065e4bc7c80a9` value; the 10 class headings,
  21 machine-direct rows and 82-row refusal table/hash remain unchanged. The combined release tree
  carries the P303 owner-lane readiness addition's two awaitability rows
  `LeanIn.Runtime.PinnedConn.readEvent` (`machine-op`) and `LeanIn.Runtime.PinnedConn.state`
  (`pinned`), the P304 pinned client streaming exchange addition's 11 `Pinned` rows
  (`Pinned.liftIO`/`awaitTask`, `PinnedClient.openSession`,
  `ClientSession.openStream`/`close`, `StreamHandle.requestBody`/`responseBody`/`pumpRequest`/
  `finishRequest`/`cancel`/`close`), the P305 per-worker ownership binding and chosen-worker
  stream-job addition's sixteen awaitability rows `LeanIn.Runtime.WorkerBinding.forWorker`,
  `.current`, `.ownsCurrent`, `.requireCurrent`, `.run`, `LeanIn.Runtime.OwnerSession.new`, `.step`,
  `.stepOnOwner`, `.close`, `.isClosed?` and `LeanIn.Runtime.StreamJobOwner.start`, `.submit`,
  `.trySubmit`, `.awaitDone`, `.close`, `.cancel`, plus the §4 ownership/session/refusal/lifecycle
  prose, and the bounded stream-job queue addition's ten `LeanIn.Runtime.StreamJob.*` rows
  (`push`/`awaitOwner` `machine-op`; `new`/`attachOwner`/`tryPush`/`takeBatch`/`settle`/`close`/
  `cancel`/`destroy` `io`) plus the §4 narrative paragraph. The extraction moves from the withdrawn
  627-row / `896ca1fa4b215c974cd11fbdf3e2795a720e65553b1e1835ee2065e4bc7c80a9` value through the
  P303 633-row / `09cf6c50a76908b1aaa172f66d824440f3661e6fdd62b8bb33450eab6e28ba7a` value,
  the P304 644-row / `9a209d2c718fa733ab86db38f5d241d5c92086580437bdbb9dd43ede9cd44ad0` value,
  the P305 branch 647-row / `388d11d3fe6d24bdfc61e2d83ef4cecbfe169b636a81732d56bdc1f5baffc24f` value,
  the bounded stream-job queue 654-row / `60379389b77d111a712dfc10395fd5d12b8111202526d5b5d8434cf113f8a69e` value
  to the combined 670-row /
  `a8167d5a36a3440927c0cfd948e62e4fac7f901166d5368759c316f7e75b5559` value (a prior P305/combined pin), and the
  P308 pollable descriptor source slice adds the eleven `LeanIn.Runtime.Io.IoSource` awaitability rows
  (six `machine-op`: `adopt`, `close`, `read`, `register`, `waitReady`, `write`; three cps-only:
  `readWithdrawable`, `waitReadyWithdrawable`, `writeWithdrawable`; two `io`: `isClosed`, `rawFd?`), moving the
  extraction from the withdrawn 670-row / `a8167d5a36a3440927c0cfd948e62e4fac7f901166d5368759c316f7e75b5559` value to the 681-row /
  `1ec15d56dd178d71d7b9f3f45918928d45f565bfd683c1642c2d447e4fc811b1` value; the Submitted cancel/drain lifecycle
  adds the three `LeanIn.Runtime.Submitted.cancel`/`.drain`/`.cancelAndDrain` `task-op` rows and the two Runtime plumbing
  rows `LeanIn.Runtime.inCarrierTeardown` and `LeanIn.Runtime.ownerLanePush`, moving the
  extraction to the 686-row /
  `9b2d26408da8423f65d14146822ffdd7528a8450d574701469f52aa61f780f28` value, and the issue #317 re-pin adds the two `PinnedConn` readiness rows (`LeanIn.Runtime.PinnedConn.readinessAsync` `machine-op` and `LeanIn.Runtime.PinnedConn.observeReadiness` `pinned`), moving to the 688-row /
  `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` value; the 10 class headings,
  21 machine-direct rows and 82-row refusal table/hash remain unchanged. The issue #311 re-pin adds the seven
  `LeanIn.Runtime.BlockingToken.isInterrupted`/`.new`/`.requestInterrupt`/`.unwatchInterrupt`/`.watchInterrupt`
  `task-op` rows and the two `LeanIn.Runtime.spawnBlockingEWithToken`/`spawnBlockingWithToken` `machine-op` rows,
  moving from the 688-row /
  `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` value to the 695-row /
  `40f40131229c70dc7c5bd668bb2f26bfe1e71b6a699c36fd375003475de68937` value; the additive `LeanIn.Net.Unix.peerCredentials` (`machine-op`) and `LeanIn.Net.Unix.pinnedPeerCredentials` (`pinned`) rows move the extraction to the 699-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` value. The issue #337 re-pin on
  2026-12-30 pins the awaitability region at 10 class headings, 699 table rows, 679 parsed `LeanIn.*` rows
  and sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`. CIG4 asserts only
  the awaitability table count/hash (699 rows,
  `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`) and the unchanged refusal table
  (82 rows, `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719`), measured on 2026-12-23 with
  the unchanged extraction command
  `awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' docs/interface.md`
  after the withdrawn 631-row / `eb6eb8fe120437935b6d6b64dc95318c10779e666e86a71d14c2bb8e8c8fb8d2`,
  627-row / `896ca1fa4b215c974cd11fbdf3e2795a720e65553b1e1835ee2065e4bc7c80a9`,
  623-row / `637b6b9b9cb5e7ca9a4808d68982df35e78ae1e15c4fd99648e6929c99dfdb3f`,
  602-row / `c6cdf4d1e3947a5ec4ddf8b4b068537a231d937a2197072957f14df42d6b48c8`,
  598-row / `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9`,
  591-row / `79785ded90413ab9c3d53c7cf83a4f6856e0036cc2c359718ec08d930c6f42e1`,
  582-row / `2ee3f4b83cd299f2c42b9dca6c274dbc9242f4690c928d88a41bb0d92fe995d8`,
  578-row / `0307109fadceccf4bf7dca218cf841e4c696f2107f0f6b80b552c6501d156ebf`,
  580-row / `51ffd998c7221c760bcf5ebc04aca8963e5b3fd512e68fef59a2b4dc1e7702f4` and
  580-row / `a655a3cd4f5abbbf92310af316b7f8968a4c202d227bb7e1affee3da871d9aaa` pins and the earlier
  576-row / `aaee66cc341f51af79f0510d500423eaf13d35a3ba0d836b3165863d5a52a43d` pin; the
  10 headings, 21 machine-direct rows and 82-row refusal table/hash are unchanged.
- Same-invocation detector self-controls accept the canonical text set (all claims, the exact row prefix and
  the exact table rows/hashes) and reject one mutant per category: removed guard-scope heading/phrase; removed
  route/cancel-less coverage; removed awaited-token `Task.Item.ofDeferred` coverage; removed
  failure-once/`IntoRaise.ofIOError` phrase; removed finalizer-before-delivery/handle-settlement phrase; removed
  no-new-row and classifier-surface phrases; removed each of the five limit clauses; removed
  trusted-base/no-theorem phrase; altered or removed PR-g row prefix; added or removed one awaitability row;
  changed refusal row count and hash; removed `Process.lean` bracket qualification and `withSpawnPinned`
  boundary phrase.

A shape-valid tree missing a claim, a changed row prefix, or a mismatched table row count/hash fails the
scenario's own Then with exit 1; a detector self-control acceptance/rejection mismatch is a setup failure with
exit 2.

## Commands

Run one scenario per invocation from the repository root:

```bash
nix develop -c bash tests/compiled-item-guard-contract.sh CIG1
nix develop -c bash tests/compiled-item-guard-contract.sh CIG2
nix develop -c bash tests/compiled-item-guard-contract.sh CIG3
nix develop -c bash tests/compiled-item-guard-contract.sh CIG4
```

For CIG1–CIG3 the fixture performs its bounded setup (`lake build controls`), copies the `controls` link
response after removing its root object, compiles the embedded temporary Lean caller with
`lake env lean --stdin -c`, links it with `lake env leanc` and the socket shim, and runs the driver under the
fixture watchdog. CIG4 runs a pure-text detector before that build path and invokes no Lean build, compile or
link. It leaves no tracked or temporary shared state.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | the selected scenario's record and same-run controls hold, and the detector self-control passed (CIG4: every required documentation claim and table/row control holds) |
| 1 | the selected scenario's own Then failed on a shape-valid record (CIG4: a required claim, row/status phrase, table row count or hash is missing or altered) |
| 2 | setup failure: build, compile, link, run, watchdog, missing/repeated/malformed record, or a detector self-control that did not accept the canonical record/documentation set or reject a near miss |

Exit 2 is never a check result: the run did not reach the assertion.

## Reachability and base observation

**Reachability: `red`** for `CIG1`, `CIG2` and `CIG3` at the nominated pre-slice base
`aa369d03d5466ddd944d6def7c1df6986905e923`. The same fixture bytes and base-existing public APIs compile and
run at that base; no cut is staged.

**Base observation / expected failure.** The controls run first and pass. In each subject, the unguarded
awaited item throws a raw `IO.Error` that escapes `Item.fireWith` and `Runtime.runFresh`, is caught by the
fixture's outer `try/catch`, and leaves the subject child's `Join` cell unresolved. The record has
`escaped=yes`, `escapeKind=userError`, `escapeMessage` equal to the subject payload, `returned=no` and
`settledAtReturn=no`, `handleChannel=none`, `leakedChildren>=1` and `finalizerCount=0`; the scenario's own Then
assertion fails with exit 1. This is an assertion red, not a skip, missing fixture, compile/link failure,
setup error, timeout or hang. The external watchdog bounds only unintended hangs and is not a red.

The issue #338 re-pin on 2026-12-30 moves the `docs/interface.md` awaitability table block extraction to 10 class headings, 701 table rows, 681 parsed `LeanIn.*` rows and sha256 `2754ca43138afae9c2a2b74b1cc068535663e1f64e97c4144dee2ae18b16be4f` after adding the two `io` rows `LeanIn.Runtime.servePinnedListener` and `LeanIn.Net.Unix.servePinnedListener`, superseding the issue #337 699-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` values above as history; the refusal table remains 82 rows with sha256 `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719`, and CIG4 expects the 701-row table and new hash.

**CIG4 reachability and base observation.** **Reachability: `red`** at the nominated pre-S2 base
`cf60163ab43fafdde64e8ec4df33198fc481a413`. The revised fixture bytes are copied into an isolated
`git archive` of that commit outside the repository; no cut is staged. There the shared detector self-controls
accept the canonical set and reject every near miss, and the retained PR-g row prefix together with the
interface refusal (`82` rows) table control hold. The interface awaitability table control now pins the
  current 699-row table (`1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`; the prior 695-row value `40f40131229c70dc7c5bd668bb2f26bfe1e71b6a699c36fd375003475de68937`, the prior 688-row value `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` and the withdrawn P308 681-row pin `1ec15d56dd178d71d7b9f3f45918928d45f565bfd683c1642c2d447e4fc811b1` remain recorded as history), while that
  pre-C224 base carries the historical 573-row table
(`92290806803e7a96b15317a19f2e53168e2c0fe4c87ae88dfb978f1d49ca7a1f`), so that control also fails there.
  The prior 633-row P303 pin `09cf6c50a76908b1aaa172f66d824440f3661e6fdd62b8bb33450eab6e28ba7a` remains
  recorded as history, and the prior 627-row pin
  `896ca1fa4b215c974cd11fbdf3e2795a720e65553b1e1835ee2065e4bc7c80a9` remains recorded as
  the replay-merge table value, the prior 623-row pin `637b6b9b9cb5e7ca9a4808d68982df35e78ae1e15c4fd99648e6929c99dfdb3f` remains recorded as
the pre-merge A294 table value and the prior 602-row pin
`c6cdf4d1e3947a5ec4ddf8b4b068537a231d937a2197072957f14df42d6b48c8` remains recorded as the pre-merge L293
table value. The prior 598-row pin `b279e0fa4ee8ee3e7a3cbef4a807dc12600869c47014d97ff8a9aaf9c4a452b9` remains recorded as
the pre-A294 table value, and the prior 582-row pin `2ee3f4b83cd299f2c42b9dca6c274dbc9242f4690c928d88a41bb0d92fe995d8` remains recorded as
the pre-placement-entry table value, and the prior 576-row pin
`aaee66cc341f51af79f0510d500423eaf13d35a3ba0d836b3165863d5a52a43d` remains recorded as the
pre-UDP-control table value; the 2026-12-18 re-pin added the two controlled UDP receive rows, the
two worker/owner-lane observation rows and the two F246 single-owner direct-path `io` rows, the
pinned-lane placement entry re-pin added the eight pinned placement entry rows, and the owner-lane arms
re-pin added the four submitted/deadline/owner-select rows.
The scenario's own Then fails with exit 1 because the S2 documentation claims (guard scope, route/cancel-less
coverage, limits, trusted-base qualification and `Process.lean` bracket qualification) are absent from the
five owned files, listing each missing claim and file. This is an assertion red, not a skip, setup error,
build failure, timeout or hang.

## Limits

- **Caller-child failure mapping.** Direct hand-written `Task.Async.spawn` children whose result type carries
  no failure value cannot map a raw `IO.Error` into an `α`; this contract uses a compiled `async def` child
  whose result is `Except IO.Error String` through `Task.Async.spawn` and observes the settled `Except` value.
- **Foreign-context callback limit.** A raw throw raised inline inside a callback invoked by an item whose
  route or token belongs to another context and which was not pushed through the awaited context routes remains
  outside the guard.
- **Direct public `LeanIn.Async.awaitOp`.** The direct public call keeps its propagation; the contract drives
  the compiled `async def` lowering.
- **Pinned route and hand-written combinators.** `PinnedConnRoute.awaitOp`, hand-written
  `Async.finallyWith`/`Process.withSpawn` bodies and direct generated-body raw IO-lift throws remain outside
  this contract.
- **Queue ordering.** The single-carrier local route's slot order is not used as an ordering promise; CIG2 and
  the cancellation control use a public `Join` gate so the sender/canceller runs only after the subject
  receiver/child has parked.
- **No external system or live clock.** The executor, channels, gates and recorder are entirely in-process.
- **CIG4 is a pure-text documentation detector.** It reads only the five owned tracked files, matches exact
  case-sensitive literals against whitespace-normalized text (except the raw retained channel-matrix row
  prefix), reuses the `DM6` interface table extraction for the pinned row counts/hashes, and performs no Lean
  build or execution. It does not assert or add `LeanIn/Async.lean` line-number anchors.

## Existing regression scope

The existing compiled/task contracts remain unchanged and are re-run alongside this one:
`tests/machine-await-contract.sh` `MA1`–`MA11`, `tests/machine-bracket-contract.sh` `MB1`–`MB17`,
`tests/process-contract.sh` `SS1`–`SS4` and `tests/awaitable-contract.sh` `AC1`. The revised contract bytes
also re-run `CIG1`–`CIG3` green alongside `CIG4`; `CIG4` adds no Lean build or production dependency. This
contract does not edit those files or any production source.
