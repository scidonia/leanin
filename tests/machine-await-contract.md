# The pinned-body route and owner-lane delivery contract

A served pinned handler calls the public pinned-body route `PinnedConn.route` to run a hand-written body on the connection's owner lane, with the fired owner-lane context and the route's stop, delivery and context verbs bound into the `PinnedConn` handed to the body, and the route refuses a foreign firing step through the pinned error channel without running the body. This page pins that behaviour at the public boundary: the two scenarios name the served handlers, the accepted connections and the off-carrier caller; the executable checks drive the public group-serving route, the public metered executors and the public route structure.

The actor in MA1 is a served pinned handler (`PinnedConn → Pinned Unit`) on the accepted connection's owner lane (worker 0) of a two-worker metered executor, plus the off-carrier shell/caller and one same-host raw loopback client. The actor in MA2 is two served pinned handlers, one on the owner lane (worker 0) of each of two separate one-carrier metered executors (`e0`, `e1`), plus the off-carrier shell/caller and two same-host raw loopback clients. The boundary is the public `LeanIn.Runtime.PinnedConnRoute` value obtained from `LeanIn.Runtime.PinnedConn.route` and its public fields (`run`, `closedError`, `onStopItem`, `commitStop`, `commitStopOwner`, `cancelStop`, `admissionPush`, `pinnedPush`, `newOpCtx`, `opCtx`), observed through the public `Runtime.serveGroupCarriers` route and public runtime operations (`Ctx.currentOwnerLane?`, `Ctx.ownerWake?`, `Ctx.matchesCurrentOwnerStop`, `Ctx.executorToken`, `Sched.Executor.OwnerToken.same`, `Sched.Executor.newMetered` and metric records). Every action is a public operation; no private field, queue state or record table is read.

The spawn+join lowering used by MA5 and MA10 is non-adjacent — an intervening action sits between
the spawn and the join — so under the immediate-only single-use spawn+join collapse rule it stays
on the existing cell+`RawCell.await` path; the `tests/machine-await-contract.sh` script and MA
scenario outcome bytes are unchanged.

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

**Given.** The subject child runs on worker 1, waits on `subjectGate` until the coordinator's owner-lane fence releases it after the parent suspends, then throws `IO.Error.userError "ma7-child-fail"`. The inherited-abort control's parent machine is invoked from a hand-written `Task.EAsync` body under `Pinned.placeOn 0 .strict` through `ma7AbortParent.runWithAbort pc ({} : LeanIn.Task.Local) abortPush op rec completion observerAbort`; its `Op.Interface.sendFn` runs on worker 1 and invokes its resume synchronously with `.error (IO.Error.userError "ma7-abort-payload")`, which the compiled child routes directly to its inherited abort destination.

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

# Refused delivery, focused stop and scope-cancellation outcomes (MA8–MA11)

MA8–MA11 pin the stopped and cancelled side of machine-await in pinned bodies. A pinned handler places a `PinnedConn`-carried compiled machine on its connection's owner lane through `Pinned.placeOn 0 .strict`, inside a hand-written `Task.EAsync` wrapper that invokes the machine's generated internal `runWithAbort` with a custom abort destination, so the machine's abort settlement and cleanup are observable. A stop or scope cancellation reaches a machine parked on an op-route await, a spawn join or a spawn-await through the pinned stop protocol; a late completion after stop is refused with no caller code on the completing thread and no repeated abort or cleanup. MA9 also pins scope cancellation with a typed outcome and a cleanup discharged before the machine's settlement, beside a same-run direct-call control.

The actor in MA8–MA9 is a served pinned handler (`PinnedConn → Pinned Unit`) on the accepted connection's owner lane (worker 0) of a two-worker metered executor, plus the off-carrier driver, one same-host raw loopback peer, a scripted public `Task.Async` operation and a public `Runtime.Scope`; MA9 also has a direct-called result-bearing child machine. The actor in MA10–MA11 is the same served pinned handler on worker 0 of a two-worker metered executor (`e1`), the off-carrier driver and one same-host loopback peer, a gated child machine started on a second one-carrier metered executor (`e2`) whose carrier threads are started through the public `Runtime.startCarriers` operation, and a public `Runtime.Scope`. The boundary is the public `Runtime.serveGroupCarriers` route, public `Runtime.Pinned.placeOn 0 .strict`, public compiled `LeanIn.Async.awaitOp`, compiled `spawn` and `RawCell.await`, compiled `spawnAwait`, public `Runtime.Scope.onExit`/`exit`/`addWait`/`cancelNow`, public `Sched.Executor.stop`, public pinned pushes and owner-lane fence items, public `IO.getTID`, and the generated internal `runWithAbort` taking the custom abort destination.

## The MA8–MA11 fixture

The same `tests/machine-await-contract.sh` fixture compiles a temporary Lean caller for the selected scenario. The MA8–MA11 caller imports `LeanIn.Async` and `LeanIn.Async.Op` beside the shared imports and declares the parent, direct and child machines inline with `async def`. The scripted operation's step stores its resume continuation and fired context in a mutex-guarded slot and signals a one-shot gate; the handler places the machine through `Pinned.placeOn 0 .strict`; the driver uses one-shot mutex/condition-variable gates and events plus an owner-lane fence item queued behind the parked step. MA10–MA11 start the second one-carrier metered executor's carrier thread through public `Runtime.startCarriers`, and the test-owned push enqueues the child's first step on that executor's worker-0 pinned lane; a marker item queued behind the child signals the driver after the child's step and cell resolution return. No scenario reads private queue state, a waiter record, or a private machine state field.

## Records for MA8–MA11

`ma|ready0=127.0.0.1:<port>` publishes the ephemeral port. MA8–MA9 print `ma|actors|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>`; MA10–MA11 print `ma|actors|worker0Tid=<tid>|worker1Tid=<tid>|e2Worker0Tid=<tid>|callerTid=<tid>`. Carrier thread ids are the metered executor's worker-ordered recorded carrier threads; `callerTid` is the off-carrier driver thread. Each scenario prints exactly one row (`ma8|…`, `ma9|…`, `ma10|…` or `ma11|…`). Numeric fields are decimal; thread-id fields are a recorded thread id or `none`. `cleanupSeq`, `settleSeq` and `abortSettleSeq` are consecutive observations from one shared sequence counter in the run.

```
ma8|abortCount=<n>|abortTid=<tid|none>|abortReasonKind=<userError|other|none>|abortReason=<text>|abortSettleSeq=<n>|cleanupRegisterCount=<n>|cleanupRegisterTid=<tid|none>|cleanupRunCount=<n>|cleanupRunTid=<tid|none>|cleanupSeq=<n>|handlerClosedCount=<n>|handlerClosedKind=<userError|other|none>|routeSettledCount=<n>|callerActionCount=<n>|callerActionTid=<tid|none>|lateResumeAttempts=<n>|lateCallerActionCount=<n>|lateCallerActionTid=<tid|none>|abortCountAfterLate=<n>|cleanupRunCountAfterLate=<n>|resultChannel=<none|ok|thrown|exceptValue>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>|closed=<none|yes>
ma9|directChildTid=<tid|none>|directParentTid=<tid|none>|directCount=<n>|directChildValue=<text|none>|directValue=<text|none>|opCallbackTid=<tid|none>|opCallbackCount=<n>|handlerTid=<tid|none>|handlerCount=<n>|caughtKind=<userError|other|none>|cleanupRegisterTid=<tid|none>|cleanupRegisterCount=<n>|cleanupRunTid=<tid|none>|cleanupRunCount=<n>|cleanupSeq=<n>|settleSeq=<n>|abortCount=<n>|ownerActionCount=<n>|nonOwnerActionCount=<n>|resultChannel=<none|ok|thrown|exceptValue>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>|closed=<none|yes>
ma10|cleanupRegisterCount=<n>|cleanupRegisterTid=<tid|none>|cleanupRunCount=<n>|cleanupRunTid=<tid|none>|cleanupSeq=<n>|abortSettleSeq=<n>|abortCount=<n>|abortTid=<tid|none>|abortReasonKind=<userError|other|none>|abortReason=<text>|childCount=<n>|childTid=<tid|none>|childDoneTid=<tid|none>|childValue=<text|none>|handlerClosedCount=<n>|handlerClosedKind=<userError|other|none>|routeSettledCount=<n>|callerActionCount=<n>|callerActionTid=<tid|none>|joinResumeTid=<tid|none>|joinResumeValue=<text|none>|lateChildCompletionCount=<n>|lateCallerActionCount=<n>|lateCallerActionTid=<tid|none>|abortCountAfterChild=<n>|cleanupRunCountAfterChild=<n>|resultChannel=<none|ok|thrown|exceptValue>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>|closed=<none|yes>
ma11|cleanupRegisterCount=<n>|cleanupRegisterTid=<tid|none>|cleanupRunCount=<n>|cleanupRunTid=<tid|none>|cleanupSeq=<n>|abortSettleSeq=<n>|abortCount=<n>|abortTid=<tid|none>|abortReasonKind=<userError|other|none>|abortReason=<text>|childCount=<n>|childTid=<tid|none>|childDoneTid=<tid|none>|childValue=<text|none>|handlerClosedCount=<n>|handlerClosedKind=<userError|other|none>|routeSettledCount=<n>|callerActionCount=<n>|callerActionTid=<tid|none>|joinResumeTid=<tid|none>|joinResumeValue=<text|none>|lateChildCompletionCount=<n>|lateCallerActionCount=<n>|lateCallerActionTid=<tid|none>|abortCountAfterChild=<n>|cleanupRunCountAfterChild=<n>|resultChannel=<none|ok|thrown|exceptValue>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>|closed=<none|yes>
ma|group0=<ok|error>[|errorKind=<userError|other>|errorText=<payload>]
```

`handlerClosedCount` and `handlerClosedKind` record the handler's `Pinned.placeOn` settlement when the owner close takes the placement; `routeSettledCount` records that the serving route's task completed once; `lateResumeAttempts` counts the driver's post-stop invocation of the stored scripted resume in MA8; `lateChildCompletionCount` counts the marker observed after the second executor's child completed in MA10–MA11; `joinResumeTid`/`joinResumeValue` record the resumed join or spawn-await continuation when caller code runs. In the stop scenarios the serving route is stopped while it owns its carriers, so the clean group line is not asserted for MA8, MA10 or MA11: the record asserts the handler's closed settlement and `routeSettledCount = 1` instead. MA9 asserts a clean `ma|group0=ok` completion.

## Boundary-table verification matrix and records

Every entry-point boundary-table row is observed by at least one scenario in this file, with recorded firing workers bound by equality to the metered carrier thread ids (never worker indices) and owner-action or cleanup counts asserted:

| Boundary-table row | Observing scenario(s) | Firing-worker fields | Owner-action / cleanup fields | Same-run controls and preservation records |
| --- | --- | --- | --- | --- |
| Direct call | MA9 | `directChildTid`, `directParentTid` versus `worker0Tid` | `ownerActionCount`, `nonOwnerActionCount`; direct child records no owner-action count | Same-run direct-call control in MA9 (`directCount = 1`, `directValue = directChildValue`); existing MC/NA direct-call and abort contracts remain the synchronous-row pins |
| Spawn | MA5 (ready-cell control and parked join), MA10 (stop while parked, child on a separate executor) | `readyChildTid`, `parkedChildTid`, `parkedResumeTid`, `childTid`, `childDoneTid` versus the workers' and `e2Worker0Tid` metered threads | `parkedOwnerActionCount`, `nonOwnerActionCount`, `callerActionCount`, `lateCallerActionCount`; `cleanupRegisterTid`, `cleanupRunTid`, `cleanupRunCount` | MA5 ready-cell join control; MA10 child runs once on `e2` and its late completion runs no caller code; `abortCount = 1`, `cleanupRunCount = 1`, counts after child unchanged |
| Spawn-await | MA6 (value), MA7 (typed failure plus inherited-destination control), MA11 (stop while parked, child on a separate executor) | `childTid`, `childDoneTid`, `resumeTid`, `handlerTid`, `cleanupRegisterTid`, `cleanupRunTid` versus the owners' and `e2Worker0Tid` threads | `ownerActionCount`, `nonOwnerActionCount`, `callerActionCount`, `lateCallerActionCount`; `cleanupRegisterCount`, `cleanupRunCount`, `cleanupSeq` | MA7 inherited-abort preservation control (`abortObserverCount = 1`, reason equals scripted payload, typed-handler count 0); MA11 child runs once on `e2`, late done commits refused, no caller code, abort/cleanup counts unchanged |
| Op-route await | MA3 (pinned probe), MA4 (typed handler and cleanup), MA8 (focused stop/refused delivery), MA9 (scope-cancelled typed outcome) | `opCallbackTid`, `resumeTid`, `logTid`, `handlerTid`, `cleanupRegisterTid`, `cleanupRunTid`, `abortTid` versus `worker0Tid` and `worker1Tid` | `ownerActionCount`, `nonOwnerActionCount`; `abortCount`, `cleanupRunCount`, `cleanupSeq`; `callerActionCount`, `lateCallerActionCount` | MA3 operation context `opWake = yes` and callback on worker 1; MA4/MA9 typed `caughtKind = userError`; MA8 handler closed and route settled once, late resume attempted once with no caller code; MA9 direct-call control and `abortCount = 0` |
| Finalizer / cleanup entry | MC1–MC2 (callback/finalizer contracts) plus cleanup observations in MA4, MA7, MA9, MA10, MA11 | `cleanupRegisterTid`, `cleanupRunTid`, and the handler/abort threads beside them | `cleanupRegisterCount`, `cleanupRunCount`; `cleanupSeq < settleSeq` (MA9) or `cleanupSeq < abortSettleSeq` (MA8, MA10, MA11) | Same-run cleanup observables in each scenario; MA9 direct call and MA10/MA11 child-on-`e2` preservation controls; near-miss detector self-controls in every scenario |

The pinned probe row is observed by MA3–MA4 (operation context owner-wake route and owner-lane resumed actions) and the focused stop case by MA8 (with MA10–MA11 covering stop while parked on spawn forms). Every scenario's assertions compare recorded thread ids by equality to the metered actor record's worker-ordered carrier threads, count owner-lane actions against the metered worker-0 thread, and reject near-miss record mutants through same-run detector self-controls. No scenario uses a live clock, network service, model, elapsed-time assertion or private queue state; the watchdog bounds setup only.

## Reachability / Base observation — `red` (MA8–MA11)

At base `9d3cd2996266db7cba682f69c8f7ea799acc6a63` MA8–MA11 are `red`: `Pinned.placeOn`, `PinnedConn`, compiled `async def` with a carried `PinnedConn`, the generated `runWithAbort`, `Runtime.Scope`, `Sched.Executor.stop`, public pinned pushes, one-shot gates and the public group route all exist, so the same fixture bytes compile and run against an isolated copy of that base. Each scenario's own Then fails with exit 1 while its staging and same-run controls hold:

- **MA8** — the handler's `Pinned.placeOn` closes (`handlerClosedCount = 1`, `handlerClosedKind = userError`) and the route settles once (`routeSettledCount = 1`), but no machine stop registration or closed item exists: `abortCount = 0`, `cleanupRunCount = 0`, `cleanupSeq = 0`, `abortSettleSeq = 0`; the late resume invokes the continuation inline on the off-carrier driver thread (`lateResumeAttempts = 1`, `callerActionCount = 1`, `lateCallerActionCount = 1`, `lateCallerActionTid = callerTid`, `abortCountAfterLate = 0`, `cleanupRunCountAfterLate = 0`). The scenario's own Then fails on the missing machine abort (exit 1).
- **MA9** — the direct-call control holds (`directChildTid = directParentTid = worker0Tid`, `directCount = 1`, `directValue = directChildValue = ma9-direct-value`), the scripted completion runs on worker 1 (`opCallbackTid = worker1Tid`, `opCallbackCount = 1`) and `caughtKind = userError`; the resumed catch handler, cleanup registration and cleanup execution all run on worker 1 (`handlerTid = cleanupRegisterTid = cleanupRunTid = worker1Tid`, `ownerActionCount = 0`, `nonOwnerActionCount = 3`), with `resultChannel = ok`, `resultValue = bodyValue = ma9-handled` and `abortCount = 0`. The scenario's own Then fails on the handler thread (exit 1).
- **MA10** — the child runs once on the second executor's worker-0 carrier (`childCount = 1`, `childTid = e2Worker0Tid`), the handler closes and the route settles once (`handlerClosedCount = 1`, `handlerClosedKind = userError`, `routeSettledCount = 1`), and cleanup registration runs on the first owner (`cleanupRegisterTid = worker0Tid`); no machine abort or cleanup runs (`abortCount = 0`, `cleanupRunCount = 0`). After stop, the child completes on the second executor and its cell resolution runs the parent's join continuation inline on that carrier (`lateChildCompletionCount = 1`, `callerActionCount = 1`, `lateCallerActionCount = 1`, `callerActionTid = joinResumeTid = lateCallerActionTid = e2Worker0Tid`, `abortCountAfterChild = 0`, `cleanupRunCountAfterChild = 0`). The scenario's own Then fails on the missing parent abort (exit 1).
- **MA11** — the spawn-awaited child runs once on the second executor's worker-0 carrier (`childCount = 1`, `childTid = e2Worker0Tid`), the handler closes and the route settles once, and no machine abort or cleanup runs (`abortCount = 0`, `cleanupRunCount = 0`); after stop the child completes on the second executor and its terminal done invokes the parent's continuation inline on that carrier (`lateChildCompletionCount = 1`, `callerActionCount = 1`, `lateCallerActionCount = 1`, `callerActionTid = joinResumeTid = lateCallerActionTid = e2Worker0Tid`, `abortCountAfterChild = 0`, `cleanupRunCountAfterChild = 0`). The scenario's own Then fails on the missing parent abort (exit 1).

Each failure is the scenario's own Then assertion (exit 1), not a skip, setup error, missing fixture or timeout; the driver waits only on route completion and one-shot parent/child/fence events, never on a base-absent abort gate.

### MA8

**Stopping a pinned handler's executor while a compiled machine is parked on an op-route await aborts the machine once through the pinned stop protocol, runs cleanup once on the owner lane before the abort settlement, and ignores the late completion.**

**Actor.** A served pinned handler on the accepted connection's owner lane (worker 0) of a two-worker metered executor, the off-carrier driver, a scripted public `Task.Async` operation, a public `Runtime.Scope`, and one same-host loopback client.

**Boundary.** `Runtime.serveGroupCarriers`, `Runtime.Pinned.placeOn 0 .strict` with a `PinnedConn`-carried compiled machine and its generated `runWithAbort`, `LeanIn.Async.awaitOp`, `Runtime.Scope.onExit`/`exit`/`addWait`/`cancelNow`, `Sched.Executor.stop`, public pinned fence item, and `IO.getTID`.

**Given.** A two-worker metered executor serves the group route on worker 0; the handler places the machine on worker 0; the machine registers cleanup with `Scope.onExit` on the owner lane, then awaits a scripted `Task.Async` operation through `awaitOp`; the scripted operation stores its resume continuation and context under a mutex and signals `armed`; the scope has no wait action until the driver registers one.

**When.** The driver waits for `armed`, queues a one-shot owner-lane fence item that signals `parkedFence` and waits for it (so the parking step has returned and the stop registration is live), registers `Scope.addWait scope (Sched.Executor.stop e)`, calls `Scope.cancelNow scope`, and waits for the route to complete. After route completion it invokes the stored scripted resume once on the off-carrier driver thread with a success value, then reads the records.

**Then.** Exactly one `ma8` record and actors record exist (all three threads distinct). The staging controls hold: `handlerClosedCount = 1`, `handlerClosedKind = userError`, `routeSettledCount = 1`, `lateResumeAttempts = 1`, `cleanupRegisterCount = 1` on `worker0Tid`. The machine abort ran exactly once on the owner lane (`abortCount = 1`, `abortTid = worker0Tid`, `abortReasonKind = userError`); cleanup ran exactly once on the owner lane before the abort settlement observation (`cleanupRunCount = 1`, `cleanupRunTid = worker0Tid`, `cleanupSeq < abortSettleSeq`); no post-await caller code ran (`callerActionCount = 0`, `lateCallerActionCount = 0`); and the late attempt neither repeated settlement nor cleanup (`abortCountAfterLate = 1`, `cleanupRunCountAfterLate = 1`). The handler's placed result is the closed settlement (`resultChannel = exceptValue`, `closed = yes`, `error = none`).

**Why.** A stop that reaches a machine parked inside a pinned body must travel the pinned stop protocol and settle once on the owner lane, with cleanup discharged before the machine's settlement observation, while a completion arriving after stop invokes no caller code and causes no second settlement.

### MA9

**Scope cancellation of a pinned machine's awaited operation runs the resumed catch handler, cleanup registration and cleanup execution on the connection owner lane and discharges cleanup before the machine settles, beside a direct-call control.**

**Actor.** A served pinned handler on worker 0 of a two-worker metered executor, the off-carrier driver, a direct-called result-bearing child machine, a scripted public `Task.Async` operation delivering a typed error, a public `Runtime.Scope`, and one same-host loopback client.

**Boundary.** `Runtime.serveGroupCarriers`, `Runtime.Pinned.placeOn 0 .strict` with a `PinnedConn`-carried compiled machine and its generated `runWithAbort`, compiled direct machine call `ma9Direct.run () rec`, `LeanIn.Async.awaitOp`, `Runtime.Scope.onExit`/`exit`/`addWait`/`cancelNow`, public pinned push to worker 1, and `IO.getTID`.

**Given.** A two-worker metered executor serves the group route on worker 0; the machine first direct-calls the synchronous result-bearing child machine and records the child and parent firing threads and the child's value, then awaits the scripted operation through `awaitOp`; the scripted operation stores its resume continuation and signals `armed`; the handler records the metered worker-0 thread as `ownerTid` before placing the machine.

**When.** The driver waits for `armed`, registers a `Scope.addWait` wait action that enqueues a one-shot worker-1 pinned item invoking the stored scripted resume with `IO.Error.userError`, calls `Scope.cancelNow scope`, and waits for the route to complete.

**Then.** Exactly one `ma9` record and actors record exist. The direct-call control holds: `directChildTid = directParentTid = worker0Tid`, `directCount = 1`, and `directValue = directChildValue` (non-empty). The operation completion ran once on worker 1 (`opCallbackTid = worker1Tid`, `opCallbackCount = 1`) with `caughtKind = userError`. Handler entry, cleanup registration and cleanup execution all ran once on the owner lane (`handlerTid = cleanupRegisterTid = cleanupRunTid = worker0Tid`, `handlerCount = cleanupRegisterCount = cleanupRunCount = 1`), with `cleanupSeq < settleSeq`, `ownerActionCount = 3`, `nonOwnerActionCount = 0`, and `abortCount = 0`. The placed machine arrived as `resultChannel = ok` with `resultValue = bodyValue` and outer `error = none`.

**Why.** A scope cancellation whose wait action completes the awaited operation with a typed outcome must deliver the resumed typed handler and its cleanup to the connection owner lane before settlement, while a direct call on the same pinned step remains on the owner lane as a same-run control.

### MA10

**Stopping the pinned owner's executor while a compiled machine is parked on a spawn join aborts the parent once on the owner lane with cleanup before settlement, leaves the child's separate executor running, and ignores the child's late completion.**

**Actor.** A served pinned handler on worker 0 of a two-worker metered executor (`e1`), the off-carrier driver, a gated spawned child machine on a second one-carrier metered executor (`e2`) whose carrier is started through public `Runtime.startCarriers`, a public `Runtime.Scope`, and one same-host loopback client.

**Boundary.** `Runtime.serveGroupCarriers` on `e1`, `Runtime.Pinned.placeOn 0 .strict` with a `PinnedConn`-carried compiled parent machine and its generated `runWithAbort`, compiled `spawn` plus `RawCell.await`, `Runtime.startCarriers` on `e2`, public pinned pushes and an `e1` owner-lane fence item, `Runtime.Scope.onExit`/`exit`/`addWait`/`cancelNow`, `Sched.Executor.stop`, and `IO.getTID`.

**Given.** `e1` has two workers and serves the group route on worker 0; `e2` has one worker whose carrier is started and serves only the child's push; the parent machine registers cleanup with `Scope.onExit` on `e1` worker 0, spawns the gated child through the test push that starts it on `e2` worker 0, signals one-shot `nearJoin`, then awaits `RawCell.await cell`; the child records its start thread, waits on the one-shot `childGate`, and records its terminal thread and fixed value.

**When.** The driver waits for `nearJoin`, queues an owner-lane fence on `e1` and waits for `parkedFence` (join registration live and step returned), registers `Scope.addWait scope (Sched.Executor.stop e1)`, calls `Scope.cancelNow scope`, and waits for the first route to complete. It then releases `childGate`, queues a marker item on `e2` worker 0 behind the child, waits for the marker's `childDone` event, and reads the records.

**Then.** Exactly one `ma10` record and actors record exist (first executor's two carriers, `e2Worker0Tid`, and driver all distinct). The child ran once on `e2`'s carrier (`childCount = 1`, `childTid = e2Worker0Tid`); the handler closed and the route settled once (`handlerClosedCount = 1`, `handlerClosedKind = userError`, `routeSettledCount = 1`); cleanup was registered once on the first owner (`cleanupRegisterCount = 1`, `cleanupRegisterTid = worker0Tid`), and the late child completion was observed once (`lateChildCompletionCount = 1`). The parent abort ran exactly once on the first owner (`abortCount = 1`, `abortTid = worker0Tid`, `abortReasonKind = userError`); cleanup ran once on the first owner before the abort settlement observation (`cleanupRunCount = 1`, `cleanupRunTid = worker0Tid`, `cleanupSeq < abortSettleSeq`); no join caller code ran (`callerActionCount = 0`, `lateCallerActionCount = 0`); and the counts after the child completed remained one (`abortCountAfterChild = 1`, `cleanupRunCountAfterChild = 1`). The child's own execution and token were not stopped.

**Why.** A caller stop while parked on a spawn join must settle the caller through the pinned stop protocol on its own owner lane without stopping the child's separate executor, and a child completion after stop must not resume the caller's join continuation on the completing carrier.

### MA11

**Stopping the pinned owner's executor while a compiled machine is parked on a spawn-await aborts the parent once on the owner lane with cleanup before settlement, leaves the child's separate executor running, and ignores the child's late completion.**

**Actor.** A served pinned handler on worker 0 of a two-worker metered executor (`e1`), the off-carrier driver, a gated spawn-awaited child machine on a second one-carrier metered executor (`e2`) whose carrier is started through public `Runtime.startCarriers`, a public `Runtime.Scope`, and one same-host loopback client.

**Boundary.** `Runtime.serveGroupCarriers` on `e1`, `Runtime.Pinned.placeOn 0 .strict` with a `PinnedConn`-carried compiled parent machine and its generated `runWithAbort`, compiled `spawnAwait`, `Runtime.startCarriers` on `e2`, public pinned pushes and an `e1` owner-lane fence item, `Runtime.Scope.onExit`/`exit`/`addWait`/`cancelNow`, `Sched.Executor.stop`, and `IO.getTID`.

**Given.** `e1` has two workers and serves the group route on worker 0; `e2` has one worker whose carrier is started and serves only the child's push; the parent machine registers cleanup with `Scope.onExit` on `e1` worker 0, signals one-shot `nearSpawnAwait`, then awaits `Child.spawnAwait push () rec childGate`; the test push starts the child on `e2` worker 0; the child records its start thread, waits on `childGate`, and records its terminal thread and fixed value.

**When.** The driver waits for `nearSpawnAwait`, queues an owner-lane fence on `e1` and waits for `parkedFence` (spawn-await registration live and step returned), registers `Scope.addWait scope (Sched.Executor.stop e1)`, calls `Scope.cancelNow scope`, and waits for the first route to complete. It then releases `childGate`, queues a marker item on `e2` worker 0 behind the child, waits for the marker's `childDone` event, and reads the records.

**Then.** Exactly one `ma11` record and actors record exist (first executor's two carriers, `e2Worker0Tid`, and driver all distinct). The child ran once on `e2`'s carrier (`childCount = 1`, `childTid = e2Worker0Tid`); the handler closed and the route settled once (`handlerClosedCount = 1`, `handlerClosedKind = userError`, `routeSettledCount = 1`); cleanup was registered once on the first owner (`cleanupRegisterCount = 1`, `cleanupRegisterTid = worker0Tid`), and the late child completion was observed once (`lateChildCompletionCount = 1`). The parent abort ran exactly once on the first owner (`abortCount = 1`, `abortTid = worker0Tid`, `abortReasonKind = userError`); cleanup ran once on the first owner before the abort settlement observation (`cleanupRunCount = 1`, `cleanupRunTid = worker0Tid`, `cleanupSeq < abortSettleSeq`); no spawn-await caller code ran (`callerActionCount = 0`, `lateCallerActionCount = 0`); and the counts after the child completed remained one (`abortCountAfterChild = 1`, `cleanupRunCountAfterChild = 1`). The child's own execution and token were not stopped.

**Why.** A caller stop while parked on a spawn-await must settle the caller through the pinned stop protocol on its own owner lane without stopping the child's separate executor, and a child terminal done after stop must commit refused and run no caller code on the completing carrier.

## Commands for MA8–MA11

In a clean checkout, run the setup step once:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/machine-await-contract.sh MA8
```

Substitute `MA9`, `MA10` or `MA11` for `MA8`. Each invocation builds `controls` once, copies its link response, appends the runtime, task, executor and scope objects the caller needs, compiles the temporary caller against the tree it sits in, links it with the socket shim and drives the loopback peer. The existing scenario commands `nix develop -c bash tests/machine-await-contract.sh MA3`–`MA7` remain unchanged, as do `MA1`–`MA2`.

## Exit codes for MA8–MA11

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds and the same-run controls hold |
| 1 | the selected scenario's own Then failed: an abort count/thread/reason, cleanup registration/run thread/count/sequence order, handler closed settlement, route settled count, late-resume or late-child-completion observation, caller-action count, direct-call control value/thread, typed-handler thread/count/kind, owner/non-owner action count, or result channel/value relation differed |
| 2 | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate or fence did not arrive, the peer did not run, a detector self-control did not reject its near miss, or the watchdog expired |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits for MA8–MA11

- **Worker identity is equality against worker-ordered records.** MA8–MA9's actors row names worker 0's and worker 1's metered carrier threads and the off-carrier driver; MA10–MA11's actors row adds the second executor's worker-0 carrier thread (`e2Worker0Tid`) and requires all four threads distinct. Every thread assertion compares recorded thread ids by equality; no thread id is used as a worker index. MA9's `ownerActionCount`/`nonOwnerActionCount` compare the firing thread to the metered worker-0 thread recorded as `ownerTid`.
- **Same-run staging and affirmative controls.** MA8 asserts the handler's closed settlement (`handlerClosedCount = 1`, `handlerClosedKind = userError`), the route's single completion (`routeSettledCount = 1`), the cleanup registration on the owner, and the single late-resume attempt; MA9 asserts the direct-call control's threads/count/value and the operation completion on worker 1; MA10–MA11 assert the child's single run on `e2`, the handler's closed settlement, the route's single completion, the cleanup registration on the first owner, and the single late-child-completion marker. Each scenario also runs near-miss mutation self-controls against its own assertion detector in the same invocation.
- **Ordering is gate- and fence-based, never timing-based.** The driver waits for an op-armed or parent-event gate, then queues an owner-lane fence behind the parked step so the stop registration is live before cancellation; MA10–MA11 release the child only after the first route completes, and queue a marker item behind the child on the second executor so the driver observes the child's terminal step and cell/completion resolution together. No scenario asserts elapsed time or depends on which carrier thread wins a race.
- **A strand is a watchdog setup error.** A resumption or release that never arrives leaves a gate, fence, marker or route task unset; the shell's watchdog bounds the run and reports exit 2, not the scenario's own assertion.
- **Message text is diagnostic only.** Every recorded error message and abort-reason text field is diagnostic and never asserted; the scenarios assert the typed constructor (`userError`), the firing threads, the counts, the sequence order, the result channel/value relation and the closed/ok channel shape.
- **Route completion under executor stop.** MA8, MA10 and MA11 stop the executor that owns the serving route's carriers while that route is live; the route task completes once and the handler's `placeOn` settlement is recorded closed, but a clean `ma|group0=ok` line is not required for those stop cases (MA9, which cancels a scope without stopping the executor, requires `ma|group0=ok`). `routeSettledCount = 1` records the single route completion.
- **No external system or live clock.** The loopback clients are same-host raw TCP peers that only connect and read to close; no byte assertion involves them. No scenario reaches a network service, a language model or a live clock, and no scenario reads private queue state, a waiter record or a private machine state field.
- **Base-existing boundary names and second-executor staging.** All MA8–MA11 caller code uses base-existing public names so the same fixture bytes run at the base revision and on the tree under test; the second executor's carrier is started through the public `Runtime.startCarriers` operation and stopped and joined after the late child completion is observed.

# Spawned bracket-task settlement awaited by a compiled machine (MA12–MA13)

MA12 and MA13 pin the machine-awaitable settlement of a spawned scripted bracket task built with the public optional ordinary-completion failure sink on `LeanIn.Task.Async.finallyWith`. A compiled `async def` parent awaits the spawned handle through the existing public await route: on a fresh executor in MA12 through `LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.await h)`, and in a `PinnedConn`-carried pinned body in MA13 through the compiler's existing `(PinnedConn.route c).awaitOp` lowering. The scripted bracket is over `Task.Async (Except IO.Error Unit)` and calls `LeanIn.Task.Async.finallyWith body fin (some (fun _ e => .error e))`; its body, finalizer, parking cell and counters are in-process public `Task.Async`/`Task.Join` values, and its cancellation or observation uses public `Task.Task.cancel`, `Task.Task.awaitCleanup`, one-shot gates and public executor pushes.

The actor in MA12 is a compiled `async def` parent machine on a fresh two-worker metered executor, a scripted bracket task spawned with `Task.Async.spawn`, and an off-carrier driver/canceller using public gates, counters and the recording cell. The actor in MA13 is a served pinned handler (`PinnedConn → Pinned Unit`) on worker 0 of a two-worker metered executor that places the `PinnedConn`-carried parent machine with `Pinned.placeOn 0 .strict`; the bracket task is spawned with a test-owned pinned push on worker 1, with an off-carrier coordinator and one same-host raw loopback client. No scenario reaches a network service, model or live clock.

## Records for MA12–MA13

Each arm prints one `ma|actors|arm=<arm>|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>` actors row and one scenario row (`ma12|arm=<arm>|…` or `ma13|arm=<arm>|…`). MA13 also publishes `ma|ready<arm>=127.0.0.1:<port>` and `ma|group<arm>=ok` for each arm. Numeric fields are decimal; thread-id fields are a recorded carrier thread id or `none`. Sequence fields come from one shared per-arm sequence counter.

```
ma|actors|arm=<arm>|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>
ma12|arm=<success|bodyError|finOverValue|finOverBodyError|cancelClean|cancelFail>|bodyCount=<n>|bodyTid=<tid|none>|bodySeq=<n>|lateBodyActionCount=<n>|lateBodyTid=<tid|none>|lateReleaseCount=<n>|lateDeliveryAttemptCount=<n>|finalizerCount=<n>|finalizerTid=<tid|none>|finalizerSeq=<n>|finalizerHandoff=<ok|error|none>|resumeCount=<n>|resumeTid=<tid|none>|resumeSeq=<n>|bracketChannel=<ok|exceptValue|none>|bracketErrorKind=<userError|other|none>|bracketValue=<text|none>|cleanupChannel=<ok|exceptValue|none>|cleanupErrorKind=<userError|other|none>|cleanupError=<text>|bodyValue=<text|none>
ma13|arm=<success|finFail|cancel>|bodyCount=<n>|bodyTid=<tid|none>|bodySeq=<n>|lateBodyActionCount=<n>|lateBodyTid=<tid|none>|lateReleaseCount=<n>|lateDeliveryAttemptCount=<n>|finalizerCount=<n>|finalizerTid=<tid|none>|finalizerSeq=<n>|finalizerHandoff=<ok|error|none>|resumeCount=<n>|resumeTid=<tid|none>|resumeSeq=<n>|cleanupRegisterCount=<n>|cleanupRegisterTid=<tid|none>|cleanupRunCount=<n>|cleanupRunTid=<tid|none>|cleanupSeq=<n>|ownerActionCount=<n>|nonOwnerActionCount=<n>|bracketChannel=<ok|exceptValue|none>|bracketErrorKind=<userError|other|none>|bracketValue=<text|none>|resultChannel=<ok|thrown|exceptValue|none>|resultValue=<text|none>|bodyValue=<text|none>|error=<userError|other|none>|errorMessage=<text>|closed=<none|yes>
```

In MA12 `bracketChannel`/`bracketErrorKind`/`bracketValue` record the awaited `Except IO.Error Unit` handle settlement and `cleanupChannel`/`cleanupErrorKind`/`cleanupError` record the same handle's `Task.Task.awaitCleanup` result. In MA13 `bracket*` record that handle settlement while `resultChannel`/`resultValue`/`bodyValue` record the `Pinned.placeOn` placement of the compiled parent machine. `lateDeliveryAttemptCount` counts public push deliveries attempted when the parked body's cell is released after cancellation; `lateBodyActionCount` counts the body's post-park continuation if it runs.

## Reachability / Base observation — `new surface`

At base `ffc2a8fe23ce0617be5e2d01702b6e7532be5236` MA12 and MA13 are `new surface` for the optional ordinary-completion failure-sink form. The base observation is made on an isolated copy of that base revision (`git archive ffc2a8fe23ce0617be5e2d01702b6e7532be5236 | tar -x -C <fresh temporary directory outside the repository>`), with separately named roles on the same compile probe and import path:

- **Absence evidence.** The probe applying three arguments `LeanIn.Task.Async.finallyWith probeBody probeFin (some sink)` fails elaboration (exit 1): `Function expected at probeBody.finallyWith probeFin`, because the base `finallyWith` has no optional sink parameter (`LeanIn/Task/Basic.lean:2029` has only `body` and `fin`).
- **Detector-validity control.** The same import and probe with the base 2-argument `LeanIn.Task.Async.finallyWith probeBody probeFin` elaborates green (exit 0), so the probe and import path are sound.
- **Equivalent-exposure check.** A base scripted run with 2-argument `finallyWith` over `Task.Async (Except IO.Error Unit)` whose finalizer hands off `.error (IO.userError "fin-fail")` raw-throws out of `Runtime.run` as `uncaught exception: fin-fail` (exit 1); the caught variant records `handle=unsettled` and `resumed=false`, so no base API produces the asserted settled error value or finalizer-before-resume outcome. The base source has no `onOrdinaryFailure` or `Option (α → IO.Error → α)` sink under another name.

No reconstructed cut is staged. The success, body-error and cancellation arms (MA12 success, bodyError, cancelClean, cancelFail; MA13 success, cancel) are same-run preservation controls; the ordinary-completion failure-sink arms (MA12 finOverValue, finOverBodyError; MA13 finFail) carry the absence proof. Cancellation never reaches the ordinary-completion failure sink. On the final tree the same contract bytes run green.

### MA12

**A compiled machine awaits a spawned scripted bracket task built with the optional failure sink, observing success, body-channel failure, ordinary finalizer-failure precedence and cancellation settlement with cleanup ordering.**

**Actor.** A compiled `async def` parent machine on a fresh two-worker metered executor, a scripted bracket task spawned with public `Task.Async.spawn`, and an off-carrier driver/canceller with one-shot gates, public counters and a recording cell.

**Boundary.** Public `LeanIn.Task.Async.finallyWith` with its optional `onOrdinaryFailure` sink (`some (fun _ e => .error e)`) over `Task.Async (Except IO.Error Unit)`, the spawned handle settlement, and compiled `await (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.await h))` plus `Task.Task.awaitCleanup`, with public `Task.Task.cancel`.

**Given.** Six independent arms run on fresh two-worker executors: `success`, `bodyError`, `finOverValue`, `finOverBodyError`, `cancelClean` and `cancelFail`. The scripted body records its start sequence/count and returns `.ok ()` or, in the body-error arms, `.error (IO.userError "ma12-body-error")`. The scripted finalizer records its run sequence/count and calls `handoff (.ok ())` or, in the failing-finalizer arms, `handoff (.error (IO.userError "ma12-finalizer-error"))`. In the two cancellation arms the body parks on a public `Task.Join` cell and signals a parked gate; the off-carrier coordinator waits for the spawned handle and parked gate, calls `Task.Task.cancel h push (.error (IO.userError "ma12-cancel-sentinel"))`, releases the parked cell through a counting push and records the release.

**When.** The compiled parent machine receives the spawned handle and awaits it through `Machine.awaitOp push (Task.Async.await h)`, then awaits `Task.Task.awaitCleanup h`; it records the settlement channel/value, cleanup channel/error, resume sequence and count, and returns its fixed value.

**Then.** Each arm prints exactly one `ma12` row and one actors row; its scripted body ran once before its finalizer, the finalizer ran once before the resumed parent action (`bodySeq < finalizerSeq < resumeSeq`), and the late body action and late delivery attempt counts are zero. The arm relations hold:

- `success`: `finalizerHandoff = ok`, `bracketChannel = ok`, `bracketErrorKind = none`, `bracketValue = ok`, `cleanupChannel = ok`, `cleanupErrorKind = none`.
- `bodyError`: `finalizerHandoff = ok`, `bracketChannel = exceptValue`, `bracketErrorKind = userError`, `bracketValue = ma12-body-error`, `cleanupChannel = ok`.
- `finOverValue` and `finOverBodyError`: `finalizerHandoff = error`, `bracketChannel = exceptValue`, `bracketErrorKind = userError`, `bracketValue = ma12-finalizer-error` (the failure wins over the body's value and over its channel error), `cleanupChannel = ok`.
- `cancelClean`: `finalizerHandoff = ok`, `lateReleaseCount = 1`, `bracketChannel = exceptValue`, `bracketErrorKind = userError`, `bracketValue = ma12-cancel-sentinel`, `cleanupChannel = ok`, `cleanupErrorKind = none`.
- `cancelFail`: `finalizerHandoff = error`, `lateReleaseCount = 1`, `bracketChannel = exceptValue`, `bracketErrorKind = userError`, `bracketValue = ma12-cancel-sentinel` (the cancellation sentinel is preserved on the handle), `cleanupChannel = exceptValue`, `cleanupErrorKind = userError`, `cleanupError = ma12-finalizer-error` (the finalizer failure is carried on `awaitCleanup`).

**Why.** A spawned bracket task whose ordinary finalizer fails must settle its handle with a typed error value that a compiled machine can await, rather than raw-throwing and leaving the handle unsettled, while success, body failure and cancellation settlement keep their existing values and ordering.

### MA13

**A `PinnedConn`-carried compiled machine awaits a spawned scripted bracket task through the owner-lane await route, settling its failure-sink finalizer-failure arm and preserving owner-lane resume/cleanup and cancellation delivery.**

**Actor.** A served pinned handler (`PinnedConn → Pinned Unit`) on the accepted connection's owner lane (worker 0) of a two-worker metered executor, the off-carrier coordinator, a scripted bracket task spawned with a test-owned pinned push on worker 1, and one same-host raw loopback client.

**Boundary.** `Runtime.serveGroupCarriers` with a `PinnedConn → Pinned Unit` handler, `Pinned.placeOn 0 .strict` placing the `PinnedConn`-carried compiled parent machine, the compiler's existing `(PinnedConn.route c).awaitOp` lowering, public `Task.Async.spawn` with a worker-1 pinned push, public `Task.Async.finallyWith` with the optional sink, public `Runtime.Scope.onExit`/`exit`, public `Task.Task.cancel`, public `IO.getTID` and the recording cell.

**Given.** Three independent arms run on fresh two-worker executors with the group route on worker 0: `success`, `finFail` and `cancel`. The parent machine spawns the scripted bracket through a first owner-lane await using the test-owned worker-1 push, stores the handle and signals a spawned gate, then awaits the handle through the pinned route `awaitOp`. The bracket body records its worker-1 firing sequence/count and returns `.ok ()`; in `cancel` it parks on a public `Task.Join` cell and signals a parked gate, and the off-carrier coordinator cancels the handle with sentinel `.error (IO.userError "ma13-cancel-sentinel")` and releases the parked cell through a counting push. The finalizer records its sequence/count and hands off `.ok ()`, or `.error (IO.userError "ma13-finalizer-error")` in `finFail`.

**When.** After the awaited handle settles, the resumed pinned parent records its resume thread/sequence/count, records the bracket settlement, registers `Scope.onExit` cleanup recording its thread/count, calls `Scope.exit`, records its value and returns it.

**Then.** Each arm prints exactly one `ma13` row, one actors row and one clean `ma|group<arm>=ok`. The bracket body ran once on worker 1; the finalizer ran once on a carrier thread before the resumed parent action (`bodySeq < finalizerSeq < resumeSeq`); the resumed action, cleanup registration and cleanup execution all ran once on the connection owner lane (`resumeTid = cleanupRegisterTid = cleanupRunTid = worker0Tid`, `resumeSeq < cleanupSeq`, `ownerActionCount = 3`, `nonOwnerActionCount = 0`); the placed parent arrived as `resultChannel = ok` with `resultValue = bodyValue`, `error = none`, `closed = none`; and the late body action and late delivery attempt counts are zero. The arm relations hold:

- `success`: `bracketChannel = ok`, `bracketErrorKind = none`, `bracketValue = ok`, `finalizerHandoff = ok`, `lateReleaseCount = 0`.
- `finFail`: `bracketChannel = exceptValue`, `bracketErrorKind = userError`, `bracketValue = ma13-finalizer-error` on the resumed owner lane after finalizer completion, `finalizerHandoff = error`, `lateReleaseCount = 0`.
- `cancel`: `bracketChannel = exceptValue`, `bracketErrorKind = userError`, `bracketValue = ma13-cancel-sentinel` (cancellation value preserved after the finalizer runs once), `finalizerHandoff = ok`, `lateReleaseCount = 1`.

**Why.** A pinned compiled body awaiting a spawned bracket task must deliver the settled result, its failure-sink finalizer-failure value, and its cancellation sentinel onto the connection owner lane so caller-visible actions and scope cleanup register and run on the owner while child and finalizer work runs on worker 1.

## Commands for MA12–MA13

In a clean checkout, run the setup step once:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/machine-await-contract.sh MA12
nix develop -c bash tests/machine-await-contract.sh MA13
```

Each invocation builds `controls` once, copies its link response, appends the runtime, task, executor and scope objects the caller needs, compiles the temporary caller against the tree it sits in, links it with the socket shim and drives the loopback client for MA13. MA12 prints its six arm rows without a loopback client; MA13 drives one loopback client per arm through the served group route.

## Exit codes for MA12–MA13

| status | meaning |
| --- | --- |
| 0 | every arm's own assertions and same-run controls hold |
| 1 | the selected scenario's own Then failed: a body/finalizer/resume run or sequence order, finalizer handoff, bracket settlement channel/kind/value, cleanup result, late body action or late delivery attempt, actor thread identity, owner-action count, or placed-result relation differed |
| 2 | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate or route did not arrive, the peer did not run, a detector self-control did not reject its near miss, or the watchdog expired |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits for MA12–MA13

- **Worker identity is equality against worker-ordered records.** Each arm's actors row names the executor's worker-0 and worker-1 carrier threads and the off-carrier caller thread, all distinct. MA13 compares firing thread ids by equality to those recorded threads; no thread id is treated as a worker index.
- **Failure text is a bound relation, not a token search.** Error message fields are assigned by the scenario's scripted body/finalizer/cancellation sentinel and compared as exact field-equality relations in the arm's settlement and cleanup channels; no generated text is scanned for token presence.
- **Ordering is gate- and sequence-based, never timing-based.** The scripted body parks on a public `Task.Join` cell and signals a gate before cancellation; the off-carrier coordinator releases that cell only after `Task.Task.cancel` returns, through a counting push whose delivery count and the body's late action count are both asserted zero. Finalizer-before-resume and resume-before-cleanup relations use one per-arm sequence counter. No scenario asserts elapsed time or depends on which carrier wins a race.
- **A strand is a watchdog setup error.** A failed gate, parked release, fence or route join leaves a gate or route task unset; the shell's watchdog bounds the run and reports exit 2, not the scenario's own assertion.
- **No external system or live clock.** The MA13 loopback client is a same-host raw TCP peer that only connects and reads to close; no byte assertion involves it. No scenario reaches a network service, a language model or a live clock, and no scenario reads private queue state, a waiter record or a private machine state field.
- **Public APIs only.** The scenario fixtures use public `Task.Async.finallyWith`/`Task.Async.spawn`/`Task.Async.await`, public `Task.Task.cancel`/`Task.Task.awaitCleanup`, public `Task.Join` cells, public executor pushes, public `Runtime.Scope`, public `Pinned.placeOn`/`PinnedConn.route` lowering, public `IO.getTID` and public metered-executor carrier thread records. No production seam is added for the tests.

# Machine-awaitable pinned sends (MA14–MA16)

MA14–MA16 pin the machine-awaitable pinned send surface: `PinnedConn.sendAsync (pc : PinnedConn) (data : ByteArray) : Task.EAsync LeanIn.Net.Error Unit` and `PinnedConn.sendAllAsync (pc : PinnedConn) (chunks : Array ByteArray) : Task.EAsync LeanIn.Net.Error Unit`. The tests use the public `LeanIn.Runtime.PinnedConn` operations, their public `Task.EAsync` result type, public `(PinnedConn.route c).awaitOp` lowering through compiled `async def` awaits, public direct `.step` calls with a public `Task.Ctx`, public `Task.Task.cancel`/`Sched.Executor.stop`/`PinnedConn.close`, and in-process same-host loopback peers.

The actor in MA14 is a compiled `PinnedConn`-carried `async def` machine on worker 0's owner lane of a two-worker metered executor through `Runtime.serveGroupCarriers`, plus a direct/monadic `.step` caller using a public owner-lane `Task.Ctx` and the retained `PinnedConn.send`/`sendAll` operations as same-run controls, all over same-host loopback peers. In MA15 the actor adds the absent-lane `Task.Ctx.unbound` and a foreign-lane `Task.Ctx` naming another executor's worker, a stopped owner executor, an explicit `PinnedConn.close` on a live owner (which yields `.error (.io detail)`), and an owner executor stop while a large write is parked over a non-reading small-receive-buffer peer. In MA16 the actor adds non-reading small-receive-buffer loopback peers, a large payload whose native write parks, explicit owner-lane fence items and public one-shot events, with direct cancellation, compiled pinned-body route stop/abort, and a parked direct-path owner executor stop.

## The MA14–MA16 fixture

The same `tests/machine-await-contract.sh` fixture compiles the temporary caller for the selected scenario. The MA14–MA16 caller imports `LeanIn.Runtime.Net`, `LeanIn.Async` and `LeanIn.Async.Op` and declares the compiled machines inline with `async def`. The compiled machine awaits `await (LeanIn.Async.awaitOp push (PinnedConn.sendAsync c data))` and `await (LeanIn.Async.awaitOp push (PinnedConn.sendAllAsync c chunks))`, which lower through `(PinnedConn.route c).awaitOp` because the carried connection's declared type resolves to `PinnedConn`. Direct callers invoke `(PinnedConn.sendAsync pc data).step k ctx` and `(PinnedConn.sendAllAsync pc chunks).step k ctx` with a public `Task.Ctx` built through `Task.Ctx.at`/`Task.Ctx.unbound`. The retained controls call `PinnedConn.send` and `PinnedConn.sendAll` on the same handler owner lane.

The hold peers are the same-host raw loopback Python peers that read to the server's close and print their exact received hex/length. The stall peers connect with a small `SO_RCVBUF` before the handshake, signal `client|mode=stall|connected`, wait for the shell's one-shot drain FIFO before reading, and then drain and print a bounded head hex, total length and `drained=yes`. The drain FIFO is released by the shell only after the caller emits its structured `ma|drain<tag>=ready` line, so parked-write ordering is gate-based and never elapsed-time based. Every missing write recipient is bounded by the shell watchdog, and no assertion reads elapsed time or private queue state.

## Records for MA14–MA16

Each arm prints one `ma|actors|arm=<arm>|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>` actors row and one scenario row (`ma14|arm=<arm>|…`, `ma15|arm=<arm>|…` or `ma16|arm=<arm>|…`). MA14 arms are `compiled`, `direct` and `control`; MA15 arms are `refuse`, `stopped`, `close` and `parkedclose`; MA16 arms are `cancelSend`, `cancelAll`, `compiledStop` and `directClose`. Numeric fields are decimal and thread-id fields are recorded carrier thread ids or `none`.

```
ma|actors|arm=<arm>|worker0Tid=<tid>|worker1Tid=<tid>|callerTid=<tid>
ma|ready<arm>=127.0.0.1:<port>
ma|group<arm>=<ok|error>[|errorKind=<userError|other>|errorText=<payload>]
ma|drain<arm>=ready
ma14|arm=compiled|ownerTid=<tid>|resumeTid=<tid>|resumeCount=<n>|ownerActionCount=<n>|nonOwnerActionCount=<n>|sendOneClass=<ok|error>|sendOneKind=<none|closed|cancelled|deadline|busy|io|connect|dns>|sendOneDetailLen=<n>|sendTwoClass=…|sendTwoKind=…|sendTwoDetailLen=<n>|sendAllClass=…|sendAllKind=…|sendAllDetailLen=<n>|emptySendClass=…|emptySendKind=…|emptySendDetailLen=<n>|emptyAllClass=…|emptyAllKind=…|emptyAllDetailLen=<n>|afterEmptyClass=…|afterEmptyKind=…|afterEmptyDetailLen=<n>|resultChannel=<ok|thrown|exceptValue>|resultValue=<text>|bodyValue=<text>|error=<none|userError|other>|errorMessage=<text>|closed=<yes|none>
ma14|arm=direct|ownerTid=<tid>|directSendResumeTid=<tid>|directSendCount=<n>|directSendClass=<ok|error>|directSendKind=<none|…>|directSendDetailLen=<n>|directAllResumeTid=<tid>|directAllCount=<n>|directAllClass=<ok|error>|directAllKind=<none|…>|directAllDetailLen=<n>
ma14|arm=control|ownerTid=<tid>|controlTid=<tid>|controlCount=<n>
ma15|arm=refuse|ownerTid=<tid>|absentSendResumeTid=<tid>|absentSendCount=<n>|absentSendClass=<ok|error>|absentSendKind=<none|…>|absentSendDetailLen=<n>|absentAllResumeTid=<tid>|absentAllCount=<n>|absentAllClass=<ok|error>|absentAllKind=<none|…>|absentAllDetailLen=<n>|foreignSendResumeTid=<tid>|foreignSendCount=<n>|foreignSendClass=<ok|error>|foreignSendKind=<none|…>|foreignSendDetailLen=<n>|foreignAllResumeTid=<tid>|foreignAllCount=<n>|foreignAllClass=<ok|error>|foreignAllKind=<none|…>|foreignAllDetailLen=<n>|refuseControlResumeTid=<tid>|refuseControlCount=<n>|refuseControlClass=<ok|error>|refuseControlKind=<none|…>|refuseControlDetailLen=<n>
ma15|arm=stopped|ownerTid=<tid>|routeSettledCount=<n>|stoppedSendResumeTid=<tid>|stoppedSendCount=<n>|stoppedSendClass=<ok|error>|stoppedSendKind=<none|…>|stoppedSendDetailLen=<n>|stoppedAllResumeTid=<tid>|stoppedAllCount=<n>|stoppedAllClass=<ok|error>|stoppedAllKind=<none|…>|stoppedAllDetailLen=<n>
ma15|arm=close|ownerTid=<tid>|routeSettledCount=<n>|afterCloseSendResumeTid=<tid>|afterCloseSendCount=<n>|afterCloseSendClass=<ok|error>|afterCloseSendKind=<none|…>|afterCloseSendDetailLen=<n>|afterCloseAllResumeTid=<tid>|afterCloseAllCount=<n>|afterCloseAllClass=<ok|error>|afterCloseAllKind=<none|…>|afterCloseAllDetailLen=<n>
ma15|arm=parkedclose|ownerTid=<tid>|parkedBeforeStop=<n>|routeSettledCount=<n>|closedResumeTid=<tid>|closedCount=<n>|closedClass=<ok|error>|closedKind=<none|…>|closedDetailLen=<n>|afterLateCount=<n>
ma16|arm=cancelSend|cancelAll|ownerTid=<tid>|parkedBeforeCancel=<n>|routeSettledCount=<n>|cancelResumeTid=<tid>|cancelCount=<n>|cancelClass=<ok|error>|cancelKind=<none|…>|cancelDetailLen=<n>|afterLateCount=<n>
ma16|arm=compiledStop|ownerTid=<tid>|parkedBeforeStop=<n>|bodyResumeTid=<tid|none>|bodyResumeCount=<n>|bodyClass=<ok|error|none>|bodyKind=<none|…>|bodyDetailLen=<n>|abortTid=<tid>|abortCount=<n>|abortReasonKind=<userError|other|none>|abortReasonMatchesClosed=<yes|no|none>|handlerClosedCount=<n>|handlerClosedKind=<userError|other|none>|routeSettledCount=<n>|resultChannel=<ok|error|none>|resultValue=<text|none>|routeOuterMatchesClosed=<yes|no|none>|bodyValue=<text|none>|error=<none|userError|other>|errorMessage=<text>|closed=<yes|none>
ma16|arm=directClose|ownerTid=<tid>|parkedBeforeStop=<n>|routeSettledCount=<n>|closedResumeTid=<tid>|closedCount=<n>|closedClass=<ok|error>|closedKind=<none|…>|closedDetailLen=<n>|afterLateCount=<n>
client|mode=hold|sentHex=|sentLen=0|replyHex=<hex>|replyLen=<n>|eof=<0|1>
client|mode=stall|sentHex=|sentLen=0|replyHex=<hex>|replyLen=<n>|eof=<0|1>|drained=yes
```

Error fields record the typed constructor name (`ok`/`error`, `Kind` = `none`/`closed`/`cancelled`/`io` and the `DetailLen` of the carrier detail string); message text is never asserted. `parkedBeforeStop`/`parkedBeforeCancel` record the settlement count observed after the owner-lane fence and before the stop or cancellation, so a premature completion is visible as a nonzero value. `afterLateCount` records the settlement count again after the route completes and any post-close owner-lane fence has passed; for `parkedclose` and `directClose` it is read before the peer drain release.

## Reachability / Base observation — `new surface` (MA14–MA16)

At base `bc60ecb8c8402998b298dc1f24c36523e17be4b5` MA14–MA16 are `new surface`: the names `PinnedConn.sendAsync` and `PinnedConn.sendAllAsync` are absent under any name. The base observation is made on an isolated copy of that base revision with separately named roles on the same search and compile probe. Absence evidence: an exact-name search over `LeanIn/` for `sendAsync`/`sendAllAsync` finds zero occurrences (grep exit 1), and a public import/elaboration probe importing `LeanIn.Runtime.Net` and naming `LeanIn.Runtime.PinnedConn.sendAsync`/`sendAllAsync` fails with unknown-constant diagnostics (compiler exit 1). Detector-validity control: the same search on the same base finds `PinnedConn.recvAsync`, `PinnedConn.recvWith?`, `PinnedConn.send` and `PinnedConn.sendAll`; the same import probe resolves their types (exit 0). Equivalent exposure: `PinnedConn.send`/`sendAll` return the `Pinned` monad over `IO.Error`, `PinnedConn.recvAsync`/`recvWith?` are receive-only, and `Io.send`/`Io.sendAll` are unpinned `Conn` operations returning `Task.EAsync IO.Error Unit`; no public `PinnedConn` declaration returns a machine-awaitable typed send result. No cut is staged; the same contract bytes run green on the implemented bytes.

### MA14

**Machine-awaitable pinned send/sendAll deliver full bytes in program/array order, settle empty payloads as explicit no-ops, and resume on the connection owner lane beside retained send/sendAll controls.**

**Actor.** A compiled `PinnedConn`-carried `async def` machine on worker 0's owner lane of a two-worker metered executor through `Runtime.serveGroupCarriers`, a direct/monadic `.step` caller with a public owner-lane `Task.Ctx`, and a same-host loopback peer; the retained `PinnedConn.send`/`sendAll` operations run on the handler owner lane as controls.

**Boundary.** Public `PinnedConn.sendAsync`/`PinnedConn.sendAllAsync` awaited through `LeanIn.Async.awaitOp push`/`(PinnedConn.route pc).awaitOp`, direct `.step` calls with a public `Task.Ctx`, and retained `PinnedConn.send`/`PinnedConn.sendAll`.

**Given.** Three arms run on fresh two-worker metered executors with group routes on worker 0 and hold loopback peers: `compiled` serves a compiled machine that awaits `sendAsync` with `ma14-one\n` and then `ma14-two\n`, awaits `sendAllAsync` with chunks `ma14-a\n`, `ma14-b\n`, `ma14-c\n`, awaits `sendAsync` with `ByteArray.empty`, awaits `sendAllAsync` with `#[]`, and then awaits `sendAsync` with `ma14-after-empty\n`; `direct` parks its handler through the public `awaitLeaf` resume slot, invokes the two direct `.step` operations from the off-carrier driver with an owner-lane `Task.Ctx`, and resumes the handler after both settle; `control` calls `PinnedConn.send` with `ma14-control-send\n` and `PinnedConn.sendAll` with `ma14-control-a\n` and `ma14-control-b\n`.

**When.** The operator runs `nix develop -c bash tests/machine-await-contract.sh MA14`; the shell starts one hold client per arm, the compiled machine finishes its awaits, the driver performs the direct calls and releases the parked handler, and each arm closes its connection so the peer's exact received bytes are recorded.

**Then.** Each arm prints one actors row and one `ma14` row; all three threads in an actors row are distinct. The `compiled` arm has `ownerTid = resumeTid = worker0Tid`, `resumeCount = 6`, `ownerActionCount = 6`, `nonOwnerActionCount = 0`; every one of `sendOne`, `sendTwo`, `sendAll`, `emptySend`, `emptyAll` and `afterEmpty` records `Class = ok`, `Kind = none`, `DetailLen = 0`; the placed result is `resultChannel = ok`, `resultValue = bodyValue` (non-empty), `error = none`, `closed = none`; and the peer received exactly `ma14-one\nma14-two\nma14-a\nma14-b\nma14-c\nma14-after-empty\n` with the matching length and EOF. The `direct` arm records `ownerTid = worker0Tid`, `directSendCount = directAllCount = 1`, both channel/kind/detail-length pairs `ok`/`none`/`0`, both resume thread ids equal `worker0Tid`, and the peer received exactly `ma14-direct-one\nma14-direct-a\nma14-direct-b\n`. The `control` arm records `ownerTid = controlTid = worker0Tid`, `controlCount = 1`, a clean `ma|groupcontrol=ok`, and the peer received exactly `ma14-control-send\nma14-control-a\nma14-control-b\n`.

**Why.** A machine-awaitable pinned send must write every submitted byte/chunk in program order with no short-write success shape or hidden coalescing, settle an empty payload as an explicit `.ok ()` without a socket write, resume caller code on the connection owner lane, and leave the existing pinned send operations unchanged.

### MA15

**Typed error outcomes distinguish pre-submission lane refusal, owner-stop `.closed`, and live-owner write `.io` failures (including an explicit `PinnedConn.close` on a live owner), with affirmative controls.**

**Actor.** The MA14 actors plus an absent-lane `Task.Ctx.unbound`, a foreign-lane `Task.Ctx` naming another executor's worker 1, a stopped owner executor, an explicit `PinnedConn.close` on a live owner, and a non-reading small-receive-buffer stall peer for a parked owner executor stop.

**Boundary.** Public `PinnedConn.sendAsync`/`PinnedConn.sendAllAsync` direct `.step` outcomes typed as `LeanIn.Net.Error`, public `Task.Ctx.unbound`/`Task.Ctx.at`, `Sched.Executor.stop`, `PinnedConn.close`, and the public owner-lane fence item.

**Given.** Four arms run on fresh two-worker executors with group routes on worker 0: `refuse` parks a handler, then invokes `sendAsync` and `sendAllAsync` with `Ctx.unbound` and with a foreign `Ctx.at` naming a second executor's worker 1, followed by one valid owner-lane `sendAsync` control; `stopped` parks the handler, creates owner contexts, stops the executor, and then invokes both operations; `close` closes the connection through `PinnedConn.close` while the executor is live and then invokes both operations from an owner-lane context; `parkedclose` parks a direct `sendAsync` of an 8 MiB buffer to a stalled peer with a 4 KiB receive buffer, fences the owner lane, and stops the owner executor while the write is parked.

**When.** The operator runs `nix develop -c bash tests/machine-await-contract.sh MA15`; hold peers serve `refuse`, `stopped` and `close`, the stall peer is released only through its drain FIFO after the caller's `ma|drainparkedclose=ready` line, and the driver records the outcomes and counts.

**Then.** Each arm prints exactly one actors row and one `ma15` row with distinct thread identities. In `refuse`, the valid owner-lane control comes first and records `refuseControlClass = ok`, `refuseControlKind = none`, `refuseControlDetailLen = 0`, `refuseControlCount = 1`, `refuseControlResumeTid = worker0Tid`; each of `absentSend`, `absentAll`, `foreignSend` and `foreignAll` records `Class = error`, `Kind = io`, `Count = 1` and a positive `DetailLen`; the peer received exactly `ma15-refuse-control\n` (the refused calls submitted no bytes). In `stopped`, both operations record `Class = error`, `Kind = closed`, `DetailLen = 0`, `Count = 1`, `routeSettledCount = 1`, and the peer received zero bytes. In `close`, both after-close operations record `Class = error`, `Kind = io`, `Count = 1`, a positive `DetailLen` distinct from `closed`, `routeSettledCount = 1`, and the peer received zero bytes. In `parkedclose`, `parkedBeforeStop = 0`, the settlement is `Class = error`, `Kind = closed`, `DetailLen = 0`, `Count = 1`, `closedResumeTid = worker0Tid`, `routeSettledCount = 1`, and the settlement count read after route completion and before the peer drain release is still `afterLateCount = 1`. Every arm's near-miss record mutants are rejected by its own detector self-controls.

**Why.** Failures must remain typed constructors on the `LeanIn.Net.Error` channel rather than flattened messages: an absent or foreign lane refuses before socket work as `.io`, a stopped owner executor's owner-stop settlement (including `parkedclose` stopping the executor while the write is parked) reports `.closed`, and a live owner's write after an explicit `PinnedConn.close` reports `.io` with non-empty carrier detail, settling exactly once.

### MA16

**Direct cancellation, compiled route stop/abort and a parked direct-path owner executor stop each settle exactly once on the owner lane with withdrawal, inert late completion and no body resumption.**

**Actor.** A served pinned handler on worker 0 of a two-worker metered executor through `Runtime.serveGroupCarriers`, a direct `.step` caller, a non-reading small-receive-buffer stall peer and a large payload (8 MiB single buffer or 16 × 1 MiB chunks), explicit owner-lane fence items and public one-shot events.

**Boundary.** Public `PinnedConn.sendAsync`/`PinnedConn.sendAllAsync`, public `Task.Task.cancel`, `Task.Cancel`, `Sched.Executor.stop`, public `Pinned.placeOn 0 .strict` with the compiled machine's generated `runWithAbort` abort destination, public `PinnedConn.route.closedError`, and the public owner-lane fence item.

**Given.** Four arms run on fresh two-worker executors: `cancelSend` and `cancelAll` park a direct `.step` send (8 MiB buffer or 16 × 1 MiB chunks) to a stalled peer, confirm parking through the owner-lane fence and count, then call public `Task.Task.cancel` on the call's context token; `compiledStop` places a compiled `PinnedConn`-carried machine that signals `nearSend` and awaits `PinnedConn.sendAsync` of an 8 MiB buffer, fences the owner lane after the await suspends, and stops the owner executor, with an explicit abort destination recording the route's `closedError`; `directClose` parks a direct `.step` `sendAsync` of an 8 MiB buffer, fences, and stops the owner executor.

**When.** The operator runs `nix develop -c bash tests/machine-await-contract.sh MA16`; each arm starts a stall peer whose drain FIFO is released only after the caller emits `ma|drain<arm>=ready`, and the driver records the settlement, owner-lane resume thread, handler closed settlement, abort destination, route settlement and post-late counts.

**Then.** Each arm prints exactly one actors row and one `ma16` row with distinct thread identities. In `cancelSend` and `cancelAll`, `parkedBeforeCancel = 0`, the settlement is `Class = error`, `Kind = cancelled`, `DetailLen = 0`, `Count = 1`, `cancelResumeTid = worker0Tid`, `routeSettledCount = 1`, a clean `ma|group<arm>=ok` exists, and the count after the late peer drain remains `afterLateCount = 1`. In `compiledStop`, `parkedBeforeStop = 0`, `bodyResumeTid = none`, `bodyResumeCount = 0`, the abort destination ran exactly once on the owner lane (`abortTid = worker0Tid`, `abortCount = 1`, `abortReasonKind = userError`, `abortReasonMatchesClosed = yes`), the handler's placement settled closed once (`handlerClosedCount = 1`, `handlerClosedKind = userError`, `resultChannel = error`, `error = userError`, `routeOuterMatchesClosed = yes`, `closed = yes`), `routeSettledCount = 1`, and the machine body was not resumed. In `directClose`, `parkedBeforeStop = 0`, the settlement is `Class = error`, `Kind = closed`, `DetailLen = 0`, `Count = 1`, `closedResumeTid = worker0Tid`, `routeSettledCount = 1`, and the settlement count read after route completion and before the peer drain release is `afterLateCount = 1`. Every arm's near-miss record mutants are rejected by its own detector self-controls.

**Why.** Cancellation and an owner executor stop (including `directClose` stopping the executor while the write is parked) must settle the awaited send exactly once on the connection owner lane, withdraw the Lean write registration so late native completions and route stops are inert, and in a compiled pinned body follow the route's closed abort destination rather than resuming the machine body; no resend or duplicate settlement is permitted.

## Commands for MA14–MA16

In a clean checkout, run the setup step once:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/machine-await-contract.sh MA14
nix develop -c bash tests/machine-await-contract.sh MA15
nix develop -c bash tests/machine-await-contract.sh MA16
```

Each invocation builds `controls` once, copies its link response, appends the runtime, task, executor and scope objects the caller needs, compiles the temporary caller against the tree it sits in, links it with the socket shim, and drives the loopback hold or stalled peers.

## Exit codes for MA14–MA16

| status | meaning |
| --- | --- |
| 0 | every arm's own assertions and same-run controls hold |
| 1 | the selected scenario's own Then failed: a typed outcome class/kind/detail length, settlement count, owner-lane resume thread, peer byte/length relation, route settlement, abort relation, handler closed settlement or post-late count differed |
| 2 | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a gate/fence/drain did not arrive, the peer did not run, a detector self-control did not reject its near miss, or the watchdog expired |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits for MA14–MA16

- **Worker identity is equality against worker-ordered records.** Each arm's actors row names worker 0's and worker 1's metered carrier threads and the off-carrier caller thread, all distinct; firing-thread assertions compare recorded thread ids by equality, never treated as worker indices.
- **Empty no-op is bounded by peer bytes and settlement counts.** An empty payload has no socket write to observe directly; the scenario proves the empty arms contributed zero bytes (the peer's exact received hex equals the submitted non-empty concatenation) while each awaited continuation resumed once on the owner lane with `.ok ()`.
- **Parked writes use a non-reading small-receive-buffer peer and an explicit fence.** The stall peer sets `SO_RCVBUF` before connecting and reads only after the shell's drain FIFO is released; the driver records `parkedBefore* = 0` after an owner-lane fence so an early completion is detected as a Then failure rather than hidden by timing. No scenario asserts elapsed time.
- **Native write cannot be recalled.** Withdrawal removes the Lean write registration and makes late completions inert; a native libuv write already accepted by the loop may still deliver bytes to the peer. The stall peer records only a bounded head hex and total length, and the settlement-count assertions require no second settlement or body resumption.
- **Message text is diagnostic only.** Error fields are bound to parsed typed constructors and detail lengths; generated message text is never asserted.
- **No external system or live clock.** All peers are same-host raw loopback peers; no scenario reaches a network service, a language model or a live clock, and no scenario reads private queue state or a waiter record.

# Machine-awaitable pinned send documentation detector (MA17)

MA17 is the pure-text documentation and awaitability-surface detector for the machine-awaitable pinned send surface. It reads the owned reader pages only: `docs/interface.md`, `docs/async-guide.md`, `docs/pinned-conn.md`, `docs/design/04-pinning.md`, `docs/design/06-io-and-timers.md`, `docs/design/12-machine-spec.md`, `README.md`, `AGENTS.md` and `docs/decisions.md` (retained D39 heading and D43 last-entry anchors). It performs no Lean build, compiles no caller, starts no loopback peer and opens no network or clock.

**Actor.** A reader of the owned documentation pages invoking `tests/machine-await-contract.sh MA17`; the pure-text fixture's structured record is the observer.

**Boundary.** The nine tracked documentation files as external text, plus the fixture's own structured detector record. Nothing reaches runtime internals, a Lean environment, an executor, a socket or a clock.

**Given.** The reader pages on the tree under test carrying the machine-awaitable pinned send surface, the two `LeanIn.Runtime.PinnedConn.sendAsync`/`sendAllAsync` `machine-op` rows in the awaitability table, the localized notes, status and implemented owner-origin commit statements with their retained registration for awaited/parked/fallback operations and the implemented no-controls owner-lane eager buffered receive fast path (direct APIs and carried compiled pinned-body awaited receives) with its typed fallback and unchanged classifier/awaitability/public surface, the retained anchors and the same-run sample controls, together with the fixture's detector helpers (`ma17_bit`, `ma17_exact_bit`, `ma17_in_note_bit`, `ma17_not_in_note_bit`, `ma17_not_in_notes_bit`, `ma17_in_row_bit`, `ma17_spec_row_bit`, `ma17_in_note_both_bit`, `ma17_text_bit`, `ma17_text_both_bit`, `ma17_status_bit`, `ma17_old_deferral_in_text`, `ma17_old_deferral_in_docs`, `ma17_old_no_fast_path_in_text`, `ma17_old_no_fast_path_in_docs`).

**When.** The operator runs `nix develop -c bash tests/machine-await-contract.sh MA17`; the fixture emits one `record:ma17|<key>=<0|1>|...` line from `ma17_detect`, validates its key order and `0`/`1` field shape, then asserts the named fields in three ordered passes, including the revised-literal affirmative sample controls and the old-deferral and old no-no-controls-fast-path absence results.

**Then.** Every field of the validated `record:ma17` line holds, in this order:

1. **Same-detector affirmative controls over existing anchors and revised-literal samples.** The exact existing `LeanIn.Runtime.PinnedConn.recvAsync` and `recvWith?` machine-op rows and the exact existing `PinnedConn.send` and `sendAll` pinned rows are present in `docs/interface.md`; the existing controlled and plain pinned receive notes and the `**Pinned-body machines.**` note are present in `docs/async-guide.md`; `docs/design/12-machine-spec.md` contains the existing `| Op-route await |`, controlled pinned receive and plain pinned receive rows and the channel-matrix raw-IO exclusion row; `docs/pinned-conn.md` contains the accepted-connection intro anchor; `docs/design/04-pinning.md` contains the pinned stream record note; `docs/design/06-io-and-timers.md` contains the controlled pinned receive note; and `docs/decisions.md` contains the `### D39` heading and the D43 last-entry sentence. On the same run and with the same literal detectors, a present sample of each revised literal is found (`ctlOwnerCommitSample=1`, `ctlRetainedRegistrationSample=1`, `ctlPostR228Sample=1`, `ctlScopeSample=1`, `ctlMeasurementSample=1`), and the old-deferral and old no-no-controls-fast-path detectors find their present samples (`ctlOldDeferralSample=1`, `ctlOldNoFastPathSample=1`).
2. **Required new rows, notes, claims and the implemented owner-origin commit state.** `docs/interface.md` contains the exact ``| `LeanIn.Runtime.PinnedConn.sendAllAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |`` and ``| `LeanIn.Runtime.PinnedConn.sendAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |`` rows and the `**A pinned connection exposes machine-awaitable pinned sends.**` note. That note records both signatures (`PinnedConn.sendAsync (pc : PinnedConn) (data : ByteArray) : Task.EAsync LeanIn.Net.Error Unit` and `PinnedConn.sendAllAsync (pc : PinnedConn) (chunks : Array ByteArray) : Task.EAsync LeanIn.Net.Error Unit`), no `Clock`/deadline/timer/controls/stop handle, full-write `.ok ()` with no short-write count and array order, the empty payload explicit no-op after the connection owner check without socket submission or stop registration, typed `.error (.io ...)` for raw write/loop failure and pre-submission lane refusal, `.error .closed` as the owner-stop settlement (owner executor stopped, stop registration refused or registered closed settlement published), the explicit live-owner `PinnedConn.close` distinction (`.error (.io detail)` with non-empty carrier detail rather than `.closed`), `.error .cancelled` through operation-context cancellation and its pre-settlement drain, no `.deadline`/`.busy`, owner-lane first-wins settlement delivery, compiled `(PinnedConn.route c).awaitOp` lowering with the preserved closed abort (MA8, MA10, MA11), one write submission in program order with no hidden coalescing/reordering/retry/resend and explicit `sendAllAsync` coalescing, unchanged existing `PinnedConn.send`/`sendAll`, the withdrawal and native-write limit, the implemented owner-origin commit fast path (a commit from a registered owner lane takes the lane-only owner append with no readiness store, broadcast or wake, and a foreign or off-lane commit takes the foreign commit with readiness, broadcast and the installed wake of the target lane), the retained per-await stop registration for awaited, parked and fallback operations with the implemented no-controls owner-lane eager buffered receive fast path (direct pinned receives and carried compiled pinned-body `recvWith?`/`recvAsync` awaits, sends excluded), the preserved and contract-tested (not newly proved) post-R228 stop-versus-commit, owner-affinity, accepted-prefix/remaining-suffix across short writes, in-flight buffer lifetime after a losing select arm, no-resend from a refused resume and readiness-versus-completion conditions, the D39 no-socket-refinement-proof and #185/#188 scope decision, and the bounded paired measurement record in `docs/PERFORMANCE.md` with its stated limits, no throughput ratio or threshold outside that record and downstream writer-bridge/h2-serve-4 measurement ownership at sc-http-lean #123/#232, citing MA14–MA17.

   `docs/async-guide.md` contains `**Pinned send through the op route.**` with both signatures, `(PinnedConn.route c).awaitOp` lowering and no compiler/classifier change, no clock/controls, full-write/empty/order/no-coalescing, typed outcomes including owner-stop `.closed` versus explicit-close `.io`, `.cancelled`, no `.deadline`/`.busy`, owner-lane delivery, preserved route closed abort, unchanged existing sends, the withdrawal limit, and the implemented owner-origin commit state, retained per-await stop registration for awaited/parked/fallback operations with the implemented no-controls eager receive fast path, preserved post-R228 conditions, D39/#185/#188 scope, and bounded measurement-record wording, and no new compiled-form table row. The controlled and plain receive notes record the internal compiler-lowering helper with `route.awaitOp` fallback, unchanged classifier groups/awaitability rows/public signatures (the internal lowering exception), the eager buffered `np_ctx_owner_read_buffered` settlement with no per-request stop/Leaf/Cancel/Join/read registration, and the absence of the old `route.awaitOp`-with-no-compiler-or-classifier-change receive claim. `docs/pinned-conn.md` carries the intro send sentence, the `## The machine-awaitable pinned sends (PinnedConn.sendAsync, PinnedConn.sendAllAsync)` section with both signatures, typed outcomes including owner-stop versus explicit-close `.io`, full-write/empty/order/no-coalescing, owner-lane settlement, withdrawal limit, unchanged existing sends, the implemented owner-origin commit state and limits, and a Limits bullet recording the no-coalescing/order contract, the owner-stop `.closed` versus explicit-close `.io` distinction and the implemented owner-origin commit state; its controlled/plain receive notes record the internal compiler-lowering helper, unchanged classifier/awaitability/public surface, and its direct receive section records the eager buffered `np_ctx_owner_read_buffered` settlement, first-EOF fallback/repeated-EOF eager behavior and typed fallback.

   `docs/design/04-pinning.md` and `docs/design/06-io-and-timers.md` each contain the ``**The machine-awaitable pinned sends are `PinnedConn.sendAsync` and `PinnedConn.sendAllAsync`.**`` note recording the `route.awaitOp` lowering, owner-stop `.closed` versus explicit-close `.io`, owner-lane settlement, order/no-coalescing, withdrawal/native-write limit, the implemented owner-origin commit state, the retained per-await stop registration for awaited/parked/fallback operations with the implemented no-controls eager receive fast path, the preserved post-R228 conditions, the D39/#185/#188 scope and the bounded measurement-record wording. `docs/design/04-pinning.md`'s stream note and `docs/design/06-io-and-timers.md`'s controlled receive note record the eager buffered receive settlement and typed fallback, and neither receive note retains the old `route.awaitOp`-with-no-compiler-or-classifier-change claim. `docs/design/12-machine-spec.md` contains the two six-column await-entry rows (``| Plain pinned send (`PinnedConn.sendAsync`) |`` and ``| Vectored pinned send (`PinnedConn.sendAllAsync`) |``, each exactly seven pipes with a trailing `|`) with their route, owner-lane, typed, order, limit and contract claims; the controlled and plain pinned receive rows and status notes record the internal compiler-lowering helper, eager buffered receive and unchanged classifier/awaitability/public surface, with no old `route.awaitOp`-with-no-compiler-or-classifier-change receive claim; the `**Machine-awaitable pinned send status.**` note with no channel/compiler form, unchanged lowering, no clock, full-write/empty/order/no-coalescing, owner-stop `.closed` versus explicit-close `.io`, `.cancelled`, owner-lane settlement, withdrawal limit, preserved route abort, unchanged existing sends and contract citation; and the `**Owner-origin commit fast path status.**` paragraph with the implemented owner-origin commit state, retained per-await stop registration and implemented no-controls eager receive fast path, preserved post-R228 conditions, D39 socket-refinement limit, #185/#188 scope and bounded measurement-record wording. `docs/decisions.md` records the D39 heading, the P300 pinned-receive eager/fallback lowering exception (`PinnedConnEagerAwaitPlan` helpers and preserved public/classifier surface) and the D43 last-entry sentence. `README.md` names `(MA1–MA17)`, `machine-awaitable pinned sends` in the contract command and the expanded `docs/pinned-conn.md` index row. `AGENTS.md` names `(also MA2–MA17)`, `machine-awaitable pinned sends`, `MA17` and the documentation and awaitability detector. The two old statements (the S2 deferral wording and the old no-no-controls-fast-path wording) are absent from the six reader pages.
3. **Retained anchors.** `docs/interface.md` keeps its pinned stream, controlled receive and plain receive notes, its exact `recvWith?`/`recvAsync`/`send`/`sendAll` rows and its 82-row refusal statement; `docs/async-guide.md` keeps its controlled/plain receive notes, pinned-body note and pinned-only lowering text; `docs/design/12-machine-spec.md` keeps the `| Op-route await |`, controlled and plain receive rows and status notes, channel matrix heading and raw-IO exclusion row; `docs/pinned-conn.md` keeps its controlled and plain receive sections; `docs/design/04-pinning.md` and `docs/design/06-io-and-timers.md` keep their retained notes; and `docs/decisions.md` keeps the D43 last-entry sentence.

The fixture also validates that the record begins with `record:ma17`, carries every expected key exactly once in order with a `0` or `1` value, and completes with `done=1`; it prints `machine-await-contract|MA17|ok=1` on success. A missing, repeated, reordered or malformed record field is a setup error (exit 2), never a Then failure.

**Why.** The machine-awaitable pinned send rows, reader notes, status text and implemented owner-origin commit statements are the public documentation surface of the new operations; the detector keeps the awaitability table, typed owner-stop/explicit-close distinction, no-clock and full-write/no-coalescing rules, owner-lane and withdrawal limits, the implemented owner-origin commit state with its retained registration and limits, old-deferral absence and downstream measurement ownership aligned with the pinned contract pages without requiring a Lean build or runtime peer.

## Reachability for MA17

**Reachability: `red`** at the nominated pre-change base `260dfda1988fcfa342b0ff178bab494389675663`.

**Base observation.** On an isolated copy of that base (`git archive 260dfda1988fcfa342b0ff178bab494389675663 | tar -x -C <fresh temporary directory outside the repository>`), the same revised fixture bytes run as a pure-text detector. The same-detector affirmative controls pass (the existing receive/send rows, receive notes, op-route row, channel matrix exclusion row, stream note, D39 heading and D42 last-entry anchors are present, and the revised-literal and old-deferral sample controls are `1`), while the six reader pages still carry the old S2-deferral wording (`oldDeferralPresent=1`) and lack the implemented owner-origin commit state, retained per-await stop registration, preserved post-R228 conditions, D39/#185/#188 scope and bounded measurement wording (`ifaceOwnerCommit=0` and the other new literal fields are `0`). The scenario's own Then fails with exit 1, naming the first missing field, not a setup error; no cut is staged. After the documentation reconciliation the same contract bytes run green on the tree.

For the P300 revision, the same detector bytes run against an isolated archive of the pre-docs tree `df0a20b826bbed3242a86c0f5bbd783fe651447f` fail at their own Then with exit 1: the same-detector controls and revised-literal samples pass (`ctlRetainedRegistrationSample=1`, `ctlOldNoFastPathSample=1`), while the six reader pages still carry the old exact per-await-retained/no-fast-path wording and the old receive lowering text, so the first missing field is `ifacePerAwaitRetained=0` and the receive/internal-lowering fields are `0`; no cut is staged. On the final P300 documentation the same contract bytes print `machine-await-contract|MA17|ok=1` and exit 0.

## Mock/fake shape for MA17

No mock, fake, peer, executor or clock is used: MA17 is pure text over the nine named files. The only generated data is the `record:ma17` line produced by the fixture's own detector helpers; there is no Lean build, caller compilation, network, loopback peer, live clock, private queue state or external system.

## Records for MA17

```
record:ma17|ctlIfaceRecvAsyncRow=<0|1>|...|done=1
machine-await-contract|MA17|ok=1
```

The first line carries every expected key in fixed order with a `0` or `1` value; `ma17_detect` builds it, `load_ma17_record` validates its header, key order and field shape, and `ma17_assert` checks the named fields in the three ordered passes. The second line is printed only after every assertion holds.

## Commands for MA17

MA17 is pure text and needs no `lake build` setup; the nix dev shell still provides the repository shell:

```bash
nix develop -c bash tests/machine-await-contract.sh MA17
```

## Exit codes for MA17

| status | meaning |
| --- | --- |
| 0 | every ordered-pass assertion and the structured record validation hold |
| 1 | the scenario's own Then failed: a required affirmative control, new row/note/claim, scoped P300 receive/lowering literal, old-statement absence, README/AGENTS entry or retained anchor field was `0` |
| 2 | setup failure: a required page is absent, the detector produced no record, or the record is missing, repeated, reordered or malformed |

Exit 2 is never a check result: the run did not reach the assertion.

## Limits for MA17

- **Pure text, literal matching.** MA17 reads only the nine named pages and matches exact line rows or paragraph substrings with the fixture's literal helpers; it compiles nothing, runs no Lean runtime and does not verify the operations' runtime behavior (MA14–MA16 and the regression contracts do).
- **Paragraph-scoped notes.** Note and status claims are matched within the paragraph beginning at the named heading/prefix (or its terminating blank line), and row claims within the named table row; an exact table row additionally requires the whole line.
- **No line-number anchors.** The detector binds headings, rows and paragraph text, not source line numbers, so unrelated edits that move lines do not break it while changed wording does.
- **No external system or live clock.** No network, socket, clock, language model, private state or file outside the repository is read.
- **Retained D39 heading and D43 last entry are read-only.** `docs/decisions.md` is read only for the existing D39 heading, the P300 pinned-receive lowering exception later-state note and the D43 last-entry sentence; the detector asserts that the register's last entry is D43 and does not modify or re-pin it.
