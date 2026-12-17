# The pinned-body route and owner-lane delivery contract

A served pinned handler calls the public pinned-body route `PinnedConn.route` to run a hand-written body on the connection's owner lane, with the fired owner-lane context and the route's stop, delivery and context verbs bound into the `PinnedConn` handed to the body, and the route refuses a foreign firing step through the pinned error channel without running the body. This page pins that behaviour at the public boundary: the two scenarios name the served handlers, the accepted connections and the off-carrier caller; the executable checks drive the public group-serving route, the public metered executors and the public route structure.

The actor in MA1 is a served pinned handler (`PinnedConn → Pinned Unit`) on the accepted connection's owner lane (worker 0) of a two-worker metered executor, plus the off-carrier shell/caller and one same-host raw loopback client. The actor in MA2 is two served pinned handlers, one on the owner lane (worker 0) of each of two separate one-carrier metered executors (`e0`, `e1`), plus the off-carrier shell/caller and two same-host raw loopback clients. The boundary is the public `LeanIn.Runtime.PinnedConnRoute` value obtained from `LeanIn.Runtime.PinnedConn.route` and its public fields (`run`, `closedError`, `onStopItem`, `commitStop`, `commitStopOwner`, `cancelStop`, `admissionPush`, `pinnedPush`, `newOpCtx`, `opCtx`), observed through the public `Runtime.serveGroupCarriers` route and public runtime operations (`Ctx.currentOwnerLane?`, `Ctx.ownerWake?`, `Ctx.matchesCurrentOwnerStop`, `Ctx.executorToken`, `Sched.Executor.OwnerToken.same`, `Sched.Executor.newMetered` and metric records). Every action is a public operation; no private field, queue state or record table is read.

## The fixture

`tests/machine-await-contract.sh` compiles one temporary Lean caller against the tree under test. It builds the `controls` executable once, copies its link response file after removing the executable's own root object, appends the runtime, task and executor objects a caller may need, compiles the caller with `lake env lean --stdin -c`, and links it with the response file, which carries the socket shim. The caller creates the metered executor or executors, starts the public group route for the scenario's acceptors on an ephemeral loopback port, and prints the worker-ordered carrier thread ids and the off-carrier caller thread in an `ma|actors|...` record: carrier thread ids are the executor's worker-ordered metered carrier records, and the caller's thread is read off the carrier. A worker index is never derived from a thread id; the actor row binds the carrier threads to their worker positions.

The peers are same-host raw loopback client processes in a Python script. Each client only connects so the serving route admits the handler, writes nothing, and reads to the server's close; its own `client|...` row is recorded and no byte assertion involves it. Synchronization is caller-owned one-shot mutex/condition-variable gates and first-wins gates that the route's own completion also signals, never elapsed time. Every handler-side observation of its own IO is performed through the public owner-only helper (`Runtime.PinnedConn.awaitLeaf`) and wrapped in `Runtime.Pinned.handle`: if the handler's step is refused because it resumed off its connection owner, the observation yields the record's sentinel and the handler returns normally, so a wrong-carrier continuation wakes the fixture through the route completion and fails at the scenario's own Then as exit 1 rather than aborting the route as a setup error.

## Records

`ma|ready0=127.0.0.1:<port>` and, in MA2, `ma|ready1=127.0.0.1:<port>` publish the ephemeral loopback ports. Each scenario prints one `ma|actors|...` record, one scenario row (`ma1|...` or `ma2|...`), and each route's own `ma|group0=...` (and `ma|group1=...` in MA2) completion record. Numeric fields are decimal, and thread-id fields are the carrier's or caller's recorded thread id, or `none` when the step they name did not run. Error message fields are diagnostics recorded for readability and never asserted.

```
ma|actors|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>
ma1|bodyRuns=<n>|bodyTid=<tid|none>|bodyValue=<text|none>|firingLane=<some|none>|firingWorker=<n|none>|firingTokenPresent=<yes|no>|boundLane=<some|none>|boundLaneWorker=<n|none>|boundLaneTokenSame=<yes|no>|boundWorker=<n|none>|boundWorkerKnown=<true|false>|boundTokenMatches=<yes|no>|boundWake=<yes|no>|boundStop=<yes|no>|boundMatch=<some-true|some-false|none|no-cap>|unboundLane=<some|none>|unboundStop=<some|none>|stopRegister=<some|none>|stopCancel=<ok|error|none>|closedErrorKind=<userError|other|none>|resultChannel=<ok|thrown|exceptValue|none>|resultValue=<text|none>|error=<userError|other|none>|errorMessage=<text>|closed=<yes|none>|resumeTid=<tid|none>
ma|actors|e0Worker0Tid=<tid>|e1Worker0Tid=<tid>|callerTid=<tid>
ma2|foreignChannel=<thrown|ok|exceptValue|none>|foreignKind=<userError|other|none>|foreignMessage=<text>|foreignValue=<text|none>|foreignBodyRuns=<n>|foreignBodyTid=<tid|none>|controlChannel=<ok|thrown|exceptValue|none>|controlError=<userError|other|none>|controlErrorMessage=<text>|controlValue=<text|none>|controlBodyValue=<text|none>|controlBodyTid=<tid|none>|controlBodyRuns=<n>|controlResumeTid=<tid|none>|aControlChannel=<ok|thrown|exceptValue|none>|aControlError=<userError|other|none>|aControlValue=<text|none>|aControlBodyValue=<text|none>|aControlBodyTid=<tid|none>|aControlRuns=<n>|aControlResumeTid=<tid|none>
ma|group0=<ok|error>[|errorKind=<userError|other>|errorText=<payload>]
ma|group1=<ok|error>[|errorKind=<userError|other>|errorText=<payload>]
client|mode=hold|sentHex=|sentLen=0|replyHex=<hex>|replyLen=<n>|eof=<0|1>
```

`bodyValue` and `controlBodyValue` are the values the body itself recorded; `resultValue` and `controlValue` are the values the handler received from the route. `aControl*` fields are diagnostics for handler A's own-connection control run in MA2 and are not part of MA2's asserted Then.

## Reachability / Base observation — `new surface`

At base `9d3cd2996266db7cba682f69c8f7ea799acc6a63` both MA1 and MA2 are `new surface`: the public pinned-body route `LeanIn.Runtime.PinnedConnRoute` and `LeanIn.Runtime.PinnedConn.route`, with its `run` field and owner-lane stop/delivery/context verbs (`closedError`, `onStopItem`, `commitStop`, `commitStopOwner`, `cancelStop`, `admissionPush`, `pinnedPush`, `newOpCtx`, `opCtx`), is absent under any name. The base observation is made on an isolated copy of that base revision, with two separately named roles on the same compile probe and import path — absence evidence (the probe's `#check` of the absent route declarations fails with `Unknown identifier`/`Unknown constant` diagnostics naming them) and a detector-validity control (the same probe and import resolves existing public `LeanIn.Runtime.PinnedConn`, `LeanIn.Runtime.Pinned.placeOn`, `LeanIn.Runtime.PinnedConn.awaitLeaf` and `LeanIn.Runtime.PinnedConn.stream` and exits 0) — together with an equivalent-exposure check over the base public surface and source. The base offers no equivalent boundary under another name: `Pinned.placeOn` takes a caller-built `Task.EAsync` body and neither accepts a `PinnedConn → Task.EAsync` body nor binds a context into a `PinnedConn`; `Pinned.awaitShared` is the Shared→Pinned crossing; `Pinned.attachLane` attaches a parked lane; `PinnedConn.awaitLeaf` runs one owner-side IO leaf; `PinnedConn.stream` exposes pinned socket operations; `Pinned.spawn`/`Pinned.await` operate on `PinnedTask`; none runs a `PinnedConn`-carried body with a bound owner-lane context and stop capability. No reconstructed cut, staged cut or timeout stands in for a red.

### MA1

**The pinned-body route runs a `PinnedConn`-carried body on the connection owner lane and binds the fired owner-lane context and route verbs into the handed `PinnedConn`.**

**Actor.** A served pinned handler on the accepted connection's owner lane (worker 0) of a two-worker metered executor, plus the off-carrier caller and one same-host loopback client that admits the connection and holds it for the scenario.

**Boundary.** The public accessor `PinnedConn.route` and its `run` field on the `PinnedConn` supplied by `Runtime.serveGroupCarriers`, observed through the route's public fields and public runtime operations.

**Given.** A two-worker metered executor serves the public group route on an ephemeral loopback port; the accepted connection is owned by worker 0. The handler receives its connection's `PinnedConn`; before any route run it records the unbound contrast from `PinnedConn.route pc`'s `opCtx` built with `newOpCtx` (its current owner lane and whether its settlement capability is present). The shared push is `Runtime.sharedPush e`.

**When.** The handler calls `(PinnedConn.route pc).run body`, where `body : PinnedConn → LeanIn.Task.EAsync IO.Error String` is a hand-written in-process body. In its first step the body records its own thread id and increments a test-owned counter, then builds `let route := PinnedConn.route pc'` on the `PinnedConn` it was handed and `let opc ← route.newOpCtx (Runtime.sharedPush e)`, recording: the firing lane from `Ctx.currentOwnerLane?`; `opc.worker`, `opc.workerKnown`, whether `opc.executorToken` matches the firing context's token via `OwnerToken.same`, whether `Ctx.ownerWake? opc` is present, whether `opc.ownerStop` is present, the lane from `Ctx.currentOwnerLane? opc` and whether its token matches the firing context token, and `Ctx.matchesCurrentOwnerStop opc cap` against the `ownerStop` capability from `opc`. In the same step it registers a closed `Task.Item` through `route.onStopItem`, records whether a retirement number returned, retires it with `route.cancelStop`, and records the kind of `route.closedError`. The body returns `.ok` with a fixed value it also records. The handler records the arrival channel and value, outer `error`, whether a closed settlement was observed, and its continuation thread. The call is wrapped in `Pinned.handle` so an outer throw is recorded rather than aborting the route.

**Then.** Exactly one `ma1` record exists and the actors record binds carrier threads in worker order. The relations hold:

- The body ran exactly once (`bodyRuns = 1`), on the connection owner's carrier thread (`bodyTid` equals the actors record's `worker0Tid`). Its firing lane from `Ctx.currentOwnerLane?` is present, names a token (`firingTokenPresent = yes`) and the worker index derived by equality of `worker0Tid` to the worker-ordered metered records (`firingWorker = 0`); no thread id is used as a worker index.
- The bound context on the `PinnedConn` handed to the body: `boundLane = some`, its token equals the firing context's executor token (`boundLaneTokenSame = yes`) and its worker equals the firing worker (`boundLaneWorker = firingWorker`); `boundWorker` equals the firing worker and `boundWorkerKnown = true`; `boundTokenMatches = yes`; `boundWake = yes`; `boundStop = yes`; `boundMatch = some-true`.
- The unbound contrast recorded before the route run has `unboundLane = none` and `unboundStop = none`, so the binding comes from the route run, not from the environment or an ambient context.
- The route's stop verb is usable: `stopRegister = some` and `stopCancel = ok` (retired without leaving a hook); `closedErrorKind = userError`.
- The route's value channel is `ok` (`resultChannel = ok`), the value the handler receives equals the value the body itself recorded (`resultValue = bodyValue`), outer `error = none`, and `closed = none` (no closed settlement observed). The handler's continuation ran on the owner thread (`resumeTid` equals `worker0Tid`).

**Why.** A compiled pinned body needs to run on its connection's owner lane with the fired owner-lane identity, settlement capability and owner-wake route bound into the `PinnedConn` it is handed, so its awaited operations and cleanup register on the owner it belongs to; without the route, a hand-written body has only ambient context and no bound owner-lane capability.

### MA2

**The pinned-body route refuses a foreign firing step through the pinned error channel without running the body, with an owner-lane control in the same run.**

**Actor.** Two served pinned handlers, one on the owner lane (worker 0) of each of two separate one-carrier metered executors (`e0`, `e1`), plus the off-carrier caller and two same-host loopback clients; the shared cell passes the first connection token to the second handler; each handler owns its own connection.

**Boundary.** `PinnedConn.route.run` called from the other executor's owner-lane handler step on the first connection's `PinnedConn` (different executor token, same worker index 0), with the same handler's own-connection route run as the same-run affirmative control.

**Given.** Two one-carrier metered executors `e0` and `e1` each serve their own public `Runtime.serveGroupCarriers` route on an ephemeral loopback port (worker 0 owner on each); a shared mutex-guarded slot holds the first handler's `PinnedConn`; one-shot first-wins gates coordinate the hand-off and completion; a shared counter counts foreign body runs and another counts control body runs.

**When.** Handler A (on `e0`) stores its `pcA` in the shared slot, signals the first gate, runs its own route control on `pcA`, and waits for handler B's completion gate. Handler B (on `e1`) waits for the first gate, reads `pcA`, and calls `(PinnedConn.route pcA).run body` where `body` increments the shared foreign body-run counter and returns a value; the call is wrapped in `Pinned.handle` so an outer throw is recorded as a channel rather than aborting the handler. Handler B then calls `(PinnedConn.route pcB).run controlBody` on its own connection's `PinnedConn`, whose body increments the control counter, records its own thread id and a fixed value, and returns it; handler B records the channel, value, error and threads, signals the completion gate, and returns.

**Then.** Exactly one `ma2` record exists and the actors record names both executors' worker-0 carrier threads and the caller thread (all distinct). The relations hold:

- The foreign call arrives at the caller as a thrown pinned error (`foreignChannel = thrown`, `foreignKind = userError`; message text is diagnostic only).
- The foreign body never ran (`foreignBodyRuns = 0`).
- The same-run control route run on handler B's own connection succeeded once on `e1` worker 0 (`controlBodyRuns = 1`; `controlBodyTid` equals the actors record's `e1Worker0Tid`; `controlChannel = ok`; outer `controlError = none`; `controlValue` equals the control body's own recorded `controlBodyValue`).

**Why.** The route belongs to one connection on one executor; a handler step on another executor's worker 0 must be distinguished from the owner rather than treating the shared worker index as ownership, and the refusal must arrive as a typed pinned error with the body unrun while the same route and staging work on the owner's own connection.

## Command

In a clean checkout, run the setup step once; it resolves `.lake/packages` and builds the executable whose response file the fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/machine-await-contract.sh MA1
```

Substitute `MA2` for `MA1`. The fixture builds `controls` once per invocation, copies its link response, appends the runtime, task and executor objects a caller may need, compiles the temporary caller against the tree it sits in, links it with the socket shim, and drives the loopback peers.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds and the same-run controls hold |
| 1 | the selected scenario's own Then failed: a run count, thread identity, bound-context field or relation, unbound contrast, route verb result, result channel/value, foreign refusal channel/kind, unrun foreign body, or control run differed |
| 2 | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate or fence did not arrive, the peer did not run, a detector self-control did not reject its near miss, or the watchdog expired |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits

- **Worker identity is equality against worker-ordered records.** Carrier identities come from the metered executor's worker-ordered recorded thread ids; a thread id is never treated as a worker index. The actors row records the carrier threads in worker order and the off-carrier caller thread, and the relation assertions compare observed thread ids by equality and firing indices against the actor row's worker position.
- **Wrong-carrier observations yield sentinels, not setup errors.** Handler owner-only IO observations go through `PinnedConn.awaitLeaf` wrapped in `Pinned.handle`; a step that resumed off its connection owner yields the record's sentinel and the handler returns, the completion gate wakes the other handler through the first-wins gate or route completion, and the shell fails at the scenario's own Then as exit 1 with the record intact.
- **A strand is a watchdog setup error.** A resumption or release that never arrives leaves a gate or route join unset; the shell's watchdog bounds the run and reports it as exit 2, not as the scenario's own assertion.
- **Message text is diagnostic only.** Every recorded error message field is a diagnostic and is never asserted; the scenarios assert the typed constructor (`userError`), the arrival channel (`thrown` vs `ok` vs `exceptValue`), the run counts, and thread identities.
- **No external system or live clock.** The loopback clients are same-host raw TCP peers that only connect and read to close; no byte assertion involves them. No scenario reaches a network service, a language model or a live clock, and no scenario reads private queue state or a waiter record.
- **Setup and control staging are same-run.** The unbound contrast and stop-verb registration are observed in MA1's same run, and MA2's own-connection control route run is the affirmative detector that the route, handler and staging work in the same invocation, so the refusal is the owner-token check's effect rather than a setup defect.

# Machine-await delivery in pinned bodies (MA3–MA7)

A compiled `PinnedConn`-carried machine running in a pinned body delivers the first user-visible effect of its resumed caller on the connection owner lane — its post-await trace/log action, its typed failure handler entry, and its cleanup registration and execution — while the awaited operation's callback, a spawned child's work, and a spawn-awaited child's terminal callback may run on the completing carrier. This part pins the op-route await, spawn-join and spawn-await boundary rows at the public boundary: the served pinned handler places the machine on worker 0 through `Pinned.placeOn 0 .strict`, the scripted operation and children run on worker 1, and the records bind firing workers by equality to the metered executor's worker-ordered carrier records and count caller-visible actions on the owner lane and off it.

The actor in each scenario is a served pinned handler (`PinnedConn → Pinned Unit`) on the accepted connection's owner lane (worker 0) of a two-worker metered executor, plus an off-carrier caller/coordinator and one same-host raw loopback client. MA3–MA4 also have a hand-written scripted public `Task.Async` operation; MA5 has two scripted child machines; MA6 has a scripted child machine; MA7 has a scripted child machine, a public `Runtime.Scope`, and a second spawn-awaited child over a scripted public `Op.Interface` whose synchronous transport error exercises the inherited abort destination.

The boundary is the public `Runtime.serveGroupCarriers` route with its `PinnedConn → Pinned Unit` handler, public `Pinned.placeOn 0 .strict` placing the `PinnedConn`-carried compiled machine on the owner lane, public `LeanIn.Async.awaitOp` against the scripted `Task.Async`, public compiled `spawn` plus `RawCell.await`, public compiled `spawnAwait`, public `Runtime.Scope.onExit`/`Scope.exit`, public `Op.Interface`, public `Sched.Executor.tryPushPinnedRaw`, public `IO.getTID` and a mutex-guarded recording cell. The machine's authored `push` parameter receives `Runtime.sharedPush e` for the op-route forms; the test-owned child push places child starts on worker 1's pinned lane. No private state, queue internals or waiter records are read.

## The MA3–MA7 fixture

The same `tests/machine-await-contract.sh` fixture compiles a temporary Lean caller for the selected scenario. The MA3–MA7 caller imports `LeanIn.Async` and `LeanIn.Async.Op` beside the MA1/MA2 imports and declares the parent and child machines inline with `async def`. The scripted operation's step stores its resume continuation and fired context in a mutex-guarded slot, records the operation context's public fields (`Ctx.currentOwnerLane?`, the lane's worker, `Ctx.ownerWake?`, `ctx.ownerStop`), and signals an armed one-shot gate; the off-carrier coordinator waits on that gate and enqueues a worker-1 pinned item that invokes the stored continuation. Child pushes enqueue on worker 1 with `Sched.Executor.tryPushPinnedRaw`; an owner-lane fence item, queued behind the parent's current step, releases a gated child only after the parent has suspended. Synchronization is one-shot mutex/condition-variable gates and events, never elapsed time.

## Records for MA3–MA7

`ma|ready0=127.0.0.1:<port>` publishes the ephemeral port; `ma|actors|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>` names the workers' metered carrier thread ids and the off-carrier caller thread in one record; `ma|group0=...` reports the route's completion. Each scenario prints exactly one row; numeric fields are decimal, and thread-id fields are a recorded thread id or `none`.

```
ma3|opCallbackTid=<tid|none>|opCallbackCount=<n>|opLane=<some|none>|opWorker=<n|none>|opWake=<yes|no>|opStop=<yes|no>|resumeTid=<tid|none>|logTid=<tid|none>|resumeCount=<n>|logCount=<n>|ownerActionCount=<n>|nonOwnerActionCount=<n>|resultChannel=<ok|thrown|exceptValue|none>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>
ma4|opCallbackTid=<tid|none>|opCallbackCount=<n>|handlerTid=<tid|none>|handlerCount=<n>|cleanupRegisterTid=<tid|none>|cleanupRegisterCount=<n>|cleanupRunTid=<tid|none>|cleanupRunCount=<n>|ownerActionCount=<n>|nonOwnerActionCount=<n>|caughtKind=<userError|other|none>|resultChannel=<ok|thrown|exceptValue|none>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>
ma5|readyChildTid=<tid|none>|readyChildCount=<n>|readyJoinTid=<tid|none>|readyJoinCount=<n>|readyJoinValue=<text|none>|readyOwnerActionCount=<n>|parkedChildTid=<tid|none>|parkedChildCount=<n>|parkedChildDoneTid=<tid|none>|parkedResumeTid=<tid|none>|parkedResumeCount=<n>|parkedResumeValue=<text|none>|parkedOwnerActionCount=<n>|nonOwnerActionCount=<n>|resultChannel=<ok|thrown|exceptValue|none>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>
ma6|childTid=<tid|none>|childCount=<n>|childDoneTid=<tid|none>|childValue=<text|none>|resumeTid=<tid|none>|resumeCount=<n>|ownerActionCount=<n>|nonOwnerActionCount=<n>|resultChannel=<ok|thrown|exceptValue|none>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>
ma7|childTid=<tid|none>|childCount=<n>|childDoneTid=<tid|none>|handlerTid=<tid|none>|handlerCount=<n>|cleanupRegisterTid=<tid|none>|cleanupRegisterCount=<n>|cleanupRunTid=<tid|none>|cleanupRunCount=<n>|ownerActionCount=<n>|nonOwnerActionCount=<n>|caughtKind=<userError|other|none>|resultChannel=<ok|thrown|exceptValue|none>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>|scriptedAbortPayload=<text|none>|abortSendTid=<tid|none>|abortSendCount=<n>|abortObserverTid=<tid|none>|abortReason=<text|none>|abortReasonMatches=<yes|no|none>|abortObserverCount=<n>|abortTypedHandlerCount=<n>
```

`bodyValue` is the value the machine itself recorded before returning; `resultValue` is the value the handler received through `Pinned.placeOn`. `ownerActionCount`, `parkedOwnerActionCount` and `readyOwnerActionCount` count the caller-visible action only when its firing thread equals the metered worker-0 thread stored in `ownerTid`; any other firing thread increments `nonOwnerActionCount`. `abortReason` and `scriptedAbortPayload` bind the inherited abort destination's observed reason to the payload the scripted `Op.Interface` delivered. In MA3 the operation-context fields `opLane`, `opWorker` and `opStop` are diagnostics only for the base-existing `Pinned.placeOn` launch; the asserted operation-context relation is `opWake = yes`, the recorded owner-wake route.

## Reachability / Base observation — `red` (MA3–MA7)

At base `9d3cd2996266db7cba682f69c8f7ea799acc6a63` MA3–MA7 are `red`: `Pinned.placeOn` places the `PinnedConn`-carried machine on worker 0's pinned lane, `async def` accepts a `PinnedConn`-carried parameter, `awaitOp`, compiled `spawn`/`RawCell.await` and compiled `spawnAwait` exist, and the public group route serves the handler. Running the same fixture bytes against an isolated copy of that base (`git archive 9d3cd2996266db7cba682f69c8f7ea799acc6a63 | tar -x -C <fresh temporary directory outside the repository>`) makes each scenario's own Then fail with exit 1 while its staging and same-run controls hold:

- **MA3** — the operation callback runs on worker 1 (`opCallbackTid = worker1Tid`, `opCallbackCount = 1`), and its context carries no owner-wake route (`opWake = no`); the awaited continuation and its trace/log action execute on the completing worker 1 (`resumeTid = logTid = worker1Tid`, `ownerActionCount = 0`, `nonOwnerActionCount = 1`). The `opLane`/`opWorker`/`opStop` fields are recorded as diagnostics only.
- **MA4** — the operation callback runs on worker 1, the typed catch handler entry, cleanup registration and cleanup execution all run on worker 1 (`handlerTid = cleanupRegisterTid = cleanupRunTid = worker1Tid`, `ownerActionCount = 0`, `nonOwnerActionCount = 3`), `caughtKind = userError`, and the handled value crosses.
- **MA5** — the ready-cell control holds (`readyChildTid = worker1Tid`, `readyJoinTid = worker0Tid`, `readyJoinCount = 1`, `readyOwnerActionCount = 1`) and the parked child runs on worker 1; the parked join's continuation resumes inline on the resolving worker 1 (`parkedResumeTid = worker1Tid`, `parkedOwnerActionCount = 0`, `nonOwnerActionCount = 1`).
- **MA6** — the child runs and terminates on worker 1 (`childTid = childDoneTid = worker1Tid`), and its terminal step invokes the parent's continuation inline on worker 1 (`resumeTid = worker1Tid`, `ownerActionCount = 0`, `nonOwnerActionCount = 1`).
- **MA7** — the child runs on worker 1, the typed catch handler entry, cleanup registration and cleanup execution run on worker 1 (`handlerTid = cleanupRegisterTid = cleanupRunTid = worker1Tid`, `ownerActionCount = 0`, `nonOwnerActionCount = 3`); the inherited-abort preservation control holds in the same run (`abortObserverCount = 1`, `abortReason = scriptedAbortPayload`, `abortReasonMatches = yes`, `abortTypedHandlerCount = 0`).

This is an assertion failure at each scenario's own Then, not a skip, setup error, missing fixture or timeout.

### MA3

**The awaited operation's continuation, trace/log action and result cross on the connection owner lane while the operation callback runs on worker 1.**

**Actor.** A served pinned handler on the accepted connection's owner lane (worker 0) of a two-worker metered executor, the off-carrier coordinator, a hand-written scripted `Task.Async` operation and one same-host loopback client.

**Boundary.** `Runtime.serveGroupCarriers` with a `PinnedConn → Pinned Unit` handler, `Pinned.placeOn 0 .strict` placing the `PinnedConn`-carried compiled machine, public `LeanIn.Async.awaitOp` against the scripted operation, public `Sched.Executor.tryPushPinnedRaw` for the worker-1 callback, public `IO.getTID` and the recording cell.

**Given.** A two-worker metered executor; group route on worker 0; scripted operation step stores its resume continuation and context in a mutex-guarded slot, records `opLane`/`opWorker`/`opWake`/`opStop`, and signals `armed`; an off-carrier coordinator waits for `armed`, enqueues a worker-1 pinned item that records `opCallbackTid`/`opCallbackCount` and invokes the stored continuation with `.ok ()`.

**When.** The handler calls `Pinned.placeOn 0 .strict (ma3Parent pc push rec op)` with `push = Runtime.sharedPush e`; the machine awaits `LeanIn.Async.awaitOp push op`, then records its continuation and trace/log thread ids, increments both counts and its owner-action count, records its fixed value and returns it.

**Then.** Exactly one `ma3` record and actors record exist. The scripted callback ran once on worker 1 (`opCallbackTid = worker1Tid`, `opCallbackCount = 1`). The operation context carries the recorded owner-wake route (`opWake = yes`); `opLane`, `opWorker` and `opStop` are diagnostics only in this launch. The continuation and trace/log action ran once each on worker 0 (`resumeTid = logTid = worker0Tid`, `resumeCount = 1`, `logCount = 1`, `ownerActionCount = 1`, `nonOwnerActionCount = 0`). The placed machine arrived as `resultChannel = ok` with `resultValue = bodyValue` and outer `error = none`.

**Why.** An awaited op-route suspension must deliver the first resumed caller effect to the connection owner lane while internal operation callbacks may run on the completing carrier, and the awaited operation must see the owner identity and route it belongs to.

### MA4

**A typed error from an awaited operation enters the machine's typed catch handler, registers cleanup and runs cleanup on the connection owner lane while the operation callback runs on worker 1.**

**Actor.** The MA3 actors, with a public `Runtime.Scope` parameter and a typed error value delivered by the scripted operation.

**Boundary.** The MA3 boundary plus public `Runtime.Scope.onExit` and `Scope.exit`.

**Given.** The scripted operation's coordinator invokes the stored continuation on worker 1 with `.error (IO.Error.userError "ma2-ma4-op-error")`; a fresh `Runtime.Scope`; a mutex-guarded slot and armed gate as in MA3.

**When.** The handler calls `Pinned.placeOn 0 .strict (ma4Parent pc push rec op scope)`; the machine awaits `LeanIn.Async.awaitOp push op`, receives the error value, throws inside its `try`, enters its catch handler, records the handler thread/count and caught kind, registers a cleanup with `Runtime.Scope.onExit` recording its thread/count, calls `Runtime.Scope.exit` (running the cleanup and recording its thread/count), records its handled value and returns it.

**Then.** Exactly one `ma4` record and actors record exist. The operation callback ran once on worker 1 (`opCallbackTid = worker1Tid`, `opCallbackCount = 1`). Handler entry, cleanup registration and cleanup execution all ran on worker 0 (`handlerTid = cleanupRegisterTid = cleanupRunTid = worker0Tid`), each once, with `ownerActionCount = 3` and `nonOwnerActionCount = 0`; `caughtKind = userError`; the placed machine arrived as `resultChannel = ok` with `resultValue = bodyValue` and outer `error = none`.

**Why.** Typed failure handling and cleanup registration are caller-visible effects of a resumed pinned caller and must land on the owner lane even when the operation completes on another carrier.

### MA5

**A parked spawn-join continuation resumes on the connection owner lane while the spawned child runs and resolves on worker 1, with the eager ready-cell join as a same-run control.**

**Actor.** A served pinned handler on worker 0 of a two-worker metered executor, the off-carrier coordinator, two scripted child machines and one same-host loopback client.

**Boundary.** `Runtime.serveGroupCarriers`, `Pinned.placeOn 0 .strict` placing the `PinnedConn`-carried parent machine, compiled `Child.spawn push () ...` plus compiled `RawCell.await`, public `Sched.Executor.tryPushPinnedRaw` for the worker-1 child starts and the owner-lane fence item, public one-shot gates/events and `IO.getTID`.

**Given.** Parent machine spawns a ready child whose completion resolves its cell on worker 1, with the test-owned push enqueuing the child step followed on worker 1's pinned lane by a marker item that signals `readyMarker`; the parent waits on `readyMarker` so the ready cell is already resolved before it joins. The parent then spawns a gated child whose worker-1 step waits on `childRelease`; the parent signals `nearJoin` immediately before its parked join; the coordinator waits for `nearJoin` and enqueues an owner-lane fence item that signals `childRelease`, so the release runs after the parent's step has registered the parked waiter and returned.

**When.** The handler calls `Pinned.placeOn 0 .strict (ma5Parent pc push rec readyMarker nearJoin childRelease)`; the parent executes the ready-cell join control and then the parked join subject in that order and returns its fixed value.

**Then.** Exactly one `ma5` record and actors record exist. The ready-cell control holds: `readyChildTid = worker1Tid`, `readyJoinTid = worker0Tid`, `readyJoinCount = 1`, `readyOwnerActionCount = 1`. The parked child ran on worker 1 (`parkedChildTid = worker1Tid`); the parked join continuation ran once on worker 0 (`parkedResumeTid = worker0Tid`, `parkedResumeCount = 1`, `parkedOwnerActionCount = 1`, `nonOwnerActionCount = 0`); the result crossed with `resultChannel = ok`, `resultValue = bodyValue`, outer `error = none`.

**Why.** A compiled spawn followed by a cell join must restore owner-lane affinity before caller code for both already-ready and parked cells, while the child's work and cell resolution may run on any carrier.

### MA6

**A spawn-awaited child's value continuation runs on the connection owner lane while the child and its terminal step run on worker 1.**

**Actor.** A served pinned handler on worker 0 of a two-worker metered executor, the off-carrier coordinator, a scripted child machine and one same-host loopback client.

**Boundary.** `Runtime.serveGroupCarriers`, `Pinned.placeOn 0 .strict` placing the `PinnedConn`-carried parent machine, compiled `Child.spawnAwait push () ...`, public `Sched.Executor.tryPushPinnedRaw` for the worker-1 child start and the owner-lane fence item, public one-shot gates/events and `IO.getTID`.

**Given.** The test-owned child push wraps the child start item to signal `childStarted` before the child step runs on worker 1; the child records its start thread, waits on the release gate and records its terminal thread and fixed value; the coordinator waits for `childStarted` and enqueues an owner-lane fence item that signals the release gate, so the child terminal step runs only after the parent's spawn-await step has suspended.

**When.** The handler calls `Pinned.placeOn 0 .strict (ma6Parent pc push rec releaseGate)`; the parent awaits `ma6Child.spawnAwait push () rec releaseGate`, records its continuation thread/count and owner-action count, records the value it received and returns it.

**Then.** Exactly one `ma6` record and actors record exist. The child ran and terminated on worker 1 (`childTid = childDoneTid = worker1Tid`, `childCount = 1`). The parent's continuation ran once on worker 0 (`resumeTid = worker0Tid`, `resumeCount = 1`, `ownerActionCount = 1`, `nonOwnerActionCount = 0`). The result crossed with `resultChannel = ok`, `resultValue = bodyValue`, outer `error = none`.

**Why.** A spawn-awaited child's terminal done callback must deliver the parent's value continuation to the owner lane before caller code runs, while the child's steps and callbacks may run on the completing carrier.

### MA7

**A spawn-awaited child's typed failure enters the parent's typed catch handler and runs cleanup on the connection owner lane while the child runs on worker 1, and a child transport abort still reaches the inherited abort destination directly without entering the typed handler.**

**Actor.** A served pinned handler on worker 0 of a two-worker metered executor, the off-carrier coordinator, a scripted failing child machine, a public `Runtime.Scope`, and a second scripted child machine over a public `Op.Interface`.

**Boundary.** `Runtime.serveGroupCarriers`, `Pinned.placeOn 0 .strict`, compiled `spawnAwait`, public `Runtime.Scope.onExit`/`Scope.exit`, public `Op.Interface` and the generated internal `runWithAbort` abort destination, public `Sched.Executor.tryPushPinnedRaw`, public one-shot gates/events and `IO.getTID`.

**Given.** The subject child runs on worker 1, waits on `subjectGate` until the coordinator's owner-lane fence releases it after the parent suspends, then throws `IO.Error.userError "ma7-child-fail"`. The inherited-abort control's parent machine is invoked from a hand-written `Task.EAsync` body under `Pinned.placeOn 0 .strict` through `ma7AbortParent.runWithAbort pc abortPush op rec completion observerAbort`; its `Op.Interface.sendFn` runs on worker 1 and invokes its resume synchronously with `.error (IO.Error.userError "ma7-abort-payload")`, which the compiled child routes directly to its inherited abort destination.

**When.** The handler calls `Pinned.placeOn 0 .strict (ma7Parent pc subjectPush rec subjectGate scope)` for the typed-failure subject, then places the hand-written abort-control body; the subject parent awaits `ma7Child.spawnAwait push () rec subjectGate` inside `try`, enters its catch handler on failure, records handler/cleanup threads and counts, registers and runs `Scope.onExit` cleanup, records its handled value and returns it; `observerAbort` records the abort reason, thread and count once and resolves the hand-written continuation so the route finishes.

**Then.** Exactly one `ma7` record and actors record exist. The subject child ran on worker 1 (`childTid = worker1Tid`, `childCount = 1`); handler entry, cleanup registration and cleanup execution ran on worker 0 (`handlerTid = cleanupRegisterTid = cleanupRunTid = worker0Tid`), each once, with `ownerActionCount = 3`, `nonOwnerActionCount = 0`, `caughtKind = userError`; `resultChannel = ok`, `resultValue = bodyValue`, outer `error = none`. In the same run the inherited-abort control holds: `abortObserverCount = 1`, `abortReason = scriptedAbortPayload`, `abortReasonMatches = yes`, `abortTypedHandlerCount = 0`.

**Why.** Typed failure delivery from a spawn-awaited child must reach the parent's catch handler on the owner lane without changing the separate inherited transport-abort destination, which must stay direct and never enter the typed handler.

## Commands for MA3–MA7

In a clean checkout, run the setup step once:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/machine-await-contract.sh MA3
```

Substitute `MA4`, `MA5`, `MA6` or `MA7` for `MA3`. Each invocation builds `controls` once, copies its link response, appends the runtime, task, executor and scope objects the caller needs, compiles the temporary caller against the tree it sits in, links it with the socket shim and drives the loopback peer.

## Exit codes for MA3–MA7

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds and the same-run controls hold |
| 1 | the selected scenario's own Then failed: a firing-worker identity, owner-action count, operation-context field, typed-handler/cleanup thread, result channel/value, typed-failure/abort relation or control run differed |
| 2 | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate or fence did not arrive, the peer did not run, a detector self-control did not reject its near miss, or the watchdog expired |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits for MA3–MA7

- **Worker identity is equality against worker-ordered records.** The actors row names worker 0's and worker 1's metered carrier threads and the off-carrier caller thread; every firing-worker assertion compares recorded thread ids by equality, and the owner-action counts compare the action's firing thread to the metered worker-0 thread recorded in `ownerTid`. A thread id is never used as a worker index.
- **Same-run controls.** MA3–MA4 assert that the operation callback actually ran on worker 1; MA5 asserts its ready-cell join control held on worker 0 and both children ran on worker 1; MA6 asserts the child and its terminal step ran on worker 1; MA7 asserts the child ran on worker 1 and the inherited-abort preservation control ran once with its payload and without entering the typed handler. Each scenario also runs near-miss mutation self-controls against its own assertion detector.
- **Ordering is gate-based, never timing-based.** The coordinator releases a parent or child only through a one-shot gate, an event, or an owner-lane fence item queued behind the parent's current step, so parked-ordering is deterministic; no scenario asserts elapsed time or depends on which carrier thread wins a race.
- **A strand is a watchdog setup error.** A resumption or release that never arrives leaves a gate or route join unset; the shell's watchdog bounds the run and reports exit 2, not the scenario's own assertion.
- **Message text is diagnostic only.** Every recorded error message field is a diagnostic and is never asserted; the scenarios assert the typed constructor (`userError`), the firing threads, the counts, the result channel/value relation and, for the abort control, the recorded payload relation.
- **No external system or live clock.** The loopback clients are same-host raw TCP peers that only connect and read to close; no byte assertion involves them. No scenario reaches a network service, a language model or a live clock, and no scenario reads private queue state or a waiter record.
- **Bound identity and stop capability belong to the pinned-body route.** MA3–MA7 launch through the base-existing `Pinned.placeOn 0 .strict`, which hands the machine the connection's `PinnedConn` without binding a per-run fired context. The operation context's bound owner identity and stop capability are pinned by MA1 through `PinnedConn.route.run`; in the base-existing launch MA3 asserts only the recorded owner-wake route (`opWake = yes`) and the owner-lane delivery/count relations, while `opLane`/`opWorker`/`opStop` remain diagnostic fields.
