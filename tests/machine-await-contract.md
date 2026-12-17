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
