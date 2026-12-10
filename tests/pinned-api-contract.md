# The pinned handler API — public boundary contracts

This contract pins the public pinned serving boundary and the public `BodyReader` capability. Every
scenario acts at a public boundary: a consumer module, a public serving route, or a public HTTP adapter.
A scenario never inspects source or private state.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/pinned-api-contract.sh PA1
```

`PA1` through `PA10` select the individual scenarios; `PA9-state` selects the two-route state
control; no argument runs `PA9`, the `SCR1` dispatcher's default. `SCR1` selects the
scope-cancellation scenario below.

Exit status: `0` the selected scenario and its controls hold; `1` the selected scenario's own `Then`
does not hold; `2` a setup error before the assertion (a module did not build, a consumer did not compile,
a positive control did not resolve, a fixture did not produce its complete record, or a control was not
staged). A build, fixture or setup failure is never the red.

**Scope of this file.** `PA2`–`PA7` and `SCR1` are LeanIn's: they pin the pinned runtime primitives, the
pinned serving lane and Scope cancellation, and they hold on this tree. The rest are delegated, and are
kept here as the written shape of the boundary they will be checked against:

- `PA1` and `PA10` need `Pinned.cancelShared`, now implemented. `CS1` verifies same-Executor
  non-owner owner-lane request/enqueue. The PA10 foreign-wake-while-parked, stopped-route
  `.error`, duplicate terminal no-op, and exact-once finalizer/settlement outcomes remain
  unverified and are tracked in scidonia/leanin#111; PA10 does not verify these outcomes.
- `PA8`, `PA9` and `PA9-state` are HTTP-shaped — a pinned handler's route and the `BodyReader` capability
  across `HttpM`. LeanIn's routes run in `Runtime.VM` over the restored buffered path, so
  these belong to the HTTP server work in `sc-http-lean`; LeanIn advertises no pinned HTTP route.

A scenario outside that first group is not a LeanIn promise, and its failure is not a P3 red.

## PA1 — the public pinned surface is usable and the runner is private

**Actor.** A downstream Lean module that serves a connection with a pinned handler.

**Boundary.** Consumer modules compile with `lake env lean`; each imports `LeanIn.Runtime.Net` and
nothing below it.

**Given.** A consumer module importing `LeanIn.Runtime.Net`.

**When.** The contract compiles the positive surface probe and each negative probe.

**Then.** The positive probe compiles: `PinnedConn → Pinned Unit` is a handler type; `Monad Pinned`,
`MonadExcept IO.Error Pinned` and `Monad Shared` exist; a consumer sequences with `pure`, `bind`,
`throw` and `tryCatch`; and `Pinned.detach`, `Pinned.awaitShared`, `Pinned.cancelShared`,
`PinnedConn.LeafResult` and `PinnedConn.awaitLeaf` have the stated public types, with `cancelShared`
exactly `PinnedTask α → IO.Error → Shared (Except IO.Error Unit)`. In the same run, probes for
`Pinned.run`,
`Pinned.ofIO`, a caller-facing `PinnedConn.adopt`, and a `Scope` token accessor fail at name
resolution while a public control in the same probe resolves. Raw extraction of a `Pinned`, `Shared`
or `PinnedTask` value as the corresponding raw task type fails in one type diagnostic that names both
types.

**Expected own-Then failure.** None. This is focused interface conformance, not a staged pre-fix red;
a missing declaration or a failed import is a prerequisite/setup failure. PA1 runs after the public
surface exists.

**Why.** The carrier promise is enforceable at the type level only while the public tokens cannot be
lowered to the runtime task layer and the operations a consumer needs remain reachable.

## PA2 — the first leaf completion wins once

**Actor.** A downstream Lean module consumer supplying a pinned handler.

**Boundary.** The public pinned `Runtime.serveGroupCarriers` route with a consumer-supplied
`PinnedConn → Pinned Unit` handler that invokes `PinnedConn.awaitLeaf` on the accepted connection; a
local loopback client is the peer.

**Given.** A deterministic fake register stores the completion callback and fires it twice in a
controlled order, `.value 1` and then `.value 2`, before the route drains the connection.

**When.** The route admits one connection and runs the handler.

**Then.** The handler records exactly one continuation entry, carrying the first result `value:1`; the
record's `ownerWorker` and `resumeWorker` are the accepting worker. A second entry, or a first result
`value:2`, fails the scenario.

**Expected own-Then failure.** In an isolated pre-fix cut that removes only the one-shot guard in
`PinnedConn.awaitLeaf`'s `resume`, the handler observes two entries, `value:1` then `value:2`, and
PA2's own count/first-result assertion fails.

**Why.** A leaf effect may report its completion more than once, and the handler must continue once,
with the outcome that arrived first, or it would run its continuation on a connection the route has
already moved past.

## PA3 — leaf outcomes stay distinct

**Actor.** A downstream Lean module consumer supplying a pinned handler.

**Boundary.** The same public pinned route and `awaitLeaf` handler, run once for each tagged completion.

**Given.** Separate examples deliver `.value 7`, `.error (IO.userError "leaf-error")` and
`.abort (IO.userError "leaf-abort")`.

**When.** The route admits one connection for each example and runs the handler.

**Then.** The handler's parsed `LeafResult` carries the matching tag: `value`, `error` and `abort`
respectively, with the owner's `ownerWorker` equal to `resumeWorker` in each record. An abort observed
as an error, or any other cross-mapping, fails the abort example.

**Expected own-Then failure.** In an isolated cut that collapses only the abort mapping into `.error`
before delivery, the abort example's parsed tag becomes `error` and PA3's own tag assertion fails.

**Why.** An application error is answerable by the handler, while a transport abort only closes the
request; collapsing the two would let a caller's recovery path run on a connection that is already gone.

## PA4 — a foreign completion is enqueued and resumes on the owner

**Actor.** A downstream Lean module consumer supplying a pinned handler.

**Boundary.** The same public pinned route and `awaitLeaf` handler. The fake register stores the
callback; an owner-lane child signals a fire gate only after the handler has suspended, and a public
executor pinned-lane push places an action on worker 1. That action invokes the stored callback with
`.value 11` from worker 1, a non-owner worker.

**Given.** Two carriers; the accepted connection belongs to worker 0, and worker 1 fires the completion.

**When.** The route admits the connection and runs the handler.

**Then.** The handler records exactly one resume; the same record's `ownerWorker` is 0, `fireWorker` is
1, `ownerWorker` equals `resumeWorker`, and the result is `value:11`. No callback-return ordering is
asserted.

**Expected own-Then failure.** In an isolated cut that bypasses owner delivery and invokes the
continuation inline, the record has `fireWorker = resumeWorker = 1` while `ownerWorker = 0`, and PA4's
own equality assertion fails.

**Why.** A timer or another carrier may complete a leaf; the continuation must still run on the carrier
that owns the connection, or every later owner-only socket or task operation is on the wrong carrier.

## PA5 — `Pinned.awaitShared` returns the leaf registration to the owner

**Actor.** A downstream Lean module consumer supplying a pinned handler.

**Boundary.** The same public pinned route and handler. The consumer crosses with
`Pinned.awaitShared` over a shared computation the fixture places on worker 1's pinned lane, behind a
gate that an owner-lane child opens only after the handler has suspended. After the crossing the
handler invokes the public `PinnedConn.awaitLeaf` with a fake register, and that register alone
records the worker it runs on.

**Given.** The connection is owned by worker 0; the shared step necessarily resolves on worker 1; the
fake register increments a counter, records the registration action's own worker, and completes
immediately with `.value 99`.

**When.** The route admits the connection and runs the handler.

**Then.** Exactly one terminal PA5 record is parsed, shaped
`pa|scenario=PA5|ownerWorker=<w>|crossWorker=<w>|continuationWorker=<w|none>|registerCount=<n>|result=<outcome>`,
and it binds `ownerWorker = 0`, `crossWorker = 1`, `continuationWorker = ownerWorker = 0`,
`registerCount = 1`, and `result = ok:value:99`. `continuationWorker` is the registration action's own
worker observation, not the resolver's `crossWorker`; `none` is a complete observation of a step that
was refused before it could register, not a setup failure.

**Expected own-Then failure.** On the pre-fix source the post-await step still runs on worker 1, so
`awaitLeaf`'s owner guard refuses before the register runs: the row carries `continuationWorker=none`
with the old refusal result, and PA5's own `continuationWorker == ownerWorker` assertion fails there,
before the registration-count and result assertions.

**Why.** A shared crossing is a crossing, not a change of owner; the rest of the pinned computation
must resume on the connection's carrier, or every later owner-only operation is on the wrong one.

## PA6 — the child await follows the owner continuation

**Actor.** A downstream Lean module consumer supplying a pinned handler.

**Boundary.** The same public pinned route and handler. The handler spawns a child on the owner,
crosses with the explicit shared route, and gates a foreign resolver. Immediately after
`Pinned.awaitShared` it runs a public `PinnedConn.awaitLeaf` probe wrapped in `Pinned.handle`; only
then does it attempt a pinned await of that child.

**Given.** Two carriers and an in-memory barrier force the resolver onto the non-owner worker; the
child returns 43 once its gate is opened, and an owner-side `Pinned.await` of a value-41 task is the
same-run control.

**When.** The route admits the connection and runs the handler.

**Then.** The record is shaped
`pa|scenario=PA6|ownerWorker=<w>|childOwner=<w>|crossWorker=<w>|stepWorker=<w>|continuationWorker=<w|none>|result=<outcome>|ownerAwait=<outcome>`.
The parsed record requires `ownerWorker`, `crossWorker`, `stepWorker` and `childOwner` to be numeric
and binds `ownerWorker = childOwner = 0`, `crossWorker = stepWorker = 1`, and
`continuationWorker = ownerWorker = 0`; the owner-side control reports `ownerAwait = value:41` and the
child await reports `result = ok:value:43`. `stepWorker` remains the deferred worker-1 `Task.Ctx`
observation on the resolver side and is not the post-await observation; `continuationWorker` is the
public probe's own worker, and `none` is a complete observation of a step that was refused before the
probe ran. A missing or empty field is a failed assertion, never refusal evidence.

**Expected own-Then failure.** On the pre-fix source the post-cross continuation is foreign: the probe
is refused by the owner guard and the row records `continuationWorker=none`, so PA6's own
`continuationWorker == ownerWorker` assertion fails; the child await also reports its guarded error.
On the fixed source the probe runs on worker 0, the child await returns 43, and the owner control
still returns 41.

**Why.** The child belongs to the connection's carrier, and the continuation that awaits it must
itself be back on that carrier; a crossing that leaves the continuation foreign makes the await
refuse work the owner could have done.

## Same-run positive control — PA5 and PA6

`crossToWorker` is a pinned-lane crossing and is not this control. Each PA5 and PA6 command also
drives an independent public `Task.Join` waiter: the fixture launches an `ofIndexed` root with
`Runtime.fired` on worker 0's pinned lane, the waiter registers on the public Join cell from there
(recording `waiterWorker`) and stays held in a one-shot gate; a second root on worker 1 reads the
ordinary shared push with the public `Task.Async.resumeShared` (recording `routeWorker`) and exits.
Only after both acknowledgements does the non-carrier caller thread resolve the cell with the public
`Task.Join.resolve` and that push. Worker 1 is the only free carrier, so the waiter continuation must
run there. The control constructs no `Task.Ctx` and uses only the public runtime idiom.

The run emits exactly one separate record:

`pa|control=global-route|waiterWorker=<w>|routeWorker=<w>|resolveTid=<tid>|worker0Tid=<tid>|worker1Tid=<tid>|sharedResumeWorker=<w>|result=value:73`

The control requires `waiterWorker = 0`, `routeWorker = 1`, `resolveTid` distinct from both carrier
thread ids, `sharedResumeWorker = 1`, and the Join result `value:73`. It must pass on both the pre-fix
and fixed trees before the scenario's own owner-lift assertion is evaluated; a control that does not
resolve is a setup error, not a red.

## PA7 — pinned handler, socket and task work stays on its carrier

**Actor.** A downstream Lean module consumer supplying a pinned handler.

**Boundary.** The same public pinned route, driven by the approved PL1 owner-lane work chain. The
handler performs a socket receive on its `PinnedConn`, spawns and awaits a pinned child, immediately
runs the public owner-only `PinnedConn.awaitLeaf` probe after that await, and cancels a second gated
child. After the cancellation it awaits the cancelled child and again runs the same public owner-only
probe as the first action of the post-cancel continuation, with no intervening shared crossing, and
wraps that probe in the public `Pinned.handle` so a refused continuation is caught and reported
instead of propagated to the route.

**Given.** A deterministic two-carrier route, the PL1 owner-lane chain keeping worker 0 inside its own
step, a local loopback client that sends one byte, and in-memory child gates. The second child is
cancellable and never completes on its own.

**When.** The route admits the connection and runs the handler.

**Then.** Exactly one PA7 record is parsed. It binds `ownerWorker`, `readWorker`,
`childStartWorker`, and `cancelWorker` from probes taken at the exact receive-resume, child-start, and
cancel points, plus the first child's value, the second child's outcome, the normal-child probe result
(`normalAwaitOwnerProbe`), and the post-cancel probe result (`postCancelOwnerProbe`). Every owner-bound
identity equals the connection owner `0`; the first child delivers its fixed value; the second child's
outcome is the observed `IO.Error.userError` cancellation constructor; and cancellation stops the
cancelled child's body while settling its handle through the registered finalizer exactly once, so its
`finally` hook runs (`settlements` is exactly `1`). The same run's normally-completing `finally` child
runs its hook exactly once (`normalSettlements` is exactly `1`) as the affirmative control, asserted
before the cancelled count so that count is reached only after the finalizer path is shown to run in
that invocation. `normalAwaitOwnerProbe` is asserted next, as the same-detector control: the identical
public owner-only probe succeeds immediately after the normal child's `Pinned.await`. The case's own
`Then` follows: `postCancelOwnerProbe`, the first public owner-only probe after the cancelled child's
`Pinned.await`, is `ok`, so the connection-owner check `PinnedConn.awaitLeaf` runs before its
registration still holds for the first owner-only action after cancellation. A duplicate record, a
different constructor, a cancelled or control count other than exactly one, or a non-`ok` probe fails.

**Expected own-Then failure.** Against the unfixed pre-fix cancellation shape, the same run reaches the
complete record with `normalAwaitOwnerProbe=ok` and every earlier assertion satisfied, but the first
owner-only probe after the cancelled child's await is refused off-owner, so `postCancelOwnerProbe`
carries the observed off-owner error and the `postCancelOwnerProbe=ok` assertion fails. The
normal-child probe is the same detector on a path that was not cancelled, so its success shows the
post-cancel refusal is the cancellation's effect rather than a broken probe.
In an isolated cut that removes only adoption-owner equality, bypasses same-owner child spawn/await
routing, or bypasses owner-delivered cancellation, PA7's own owner/outcome assertion fails on the
corresponding parsed relation.

**Why.** A pinned handler's guarantee is that its socket, child and cancellation work stays on the
carrier that owns the connection; a single off-carrier step breaks that guarantee for every later
owner-only operation. Cancellation must also settle the cancelled body's registered cleanup exactly
once, so the finalizer's effect is neither lost nor duplicated.

## PA8 — a failing success finalizer runs exactly once on the public route

**Actor.** A downstream HTTP application author returning a streamed response.

**Boundary.** The public pinned `Runtime.serveGroupCarriers` route is given the public body
`fun pc => LeanIn.Http.Server.serveConnStd cfg pc (handlerFor pc)`, which serves the connection's
`StdHandler` on the route's `PinnedConn`. The handler returns a `Std.Http.Response` whose
`ResponseBody.stream` runs the `Pinned.finally` response-sink producer, which `serveConnStd` invokes
with the route's chunk sink. A local loopback HTTP client performs one GET, and the scenario never
calls an internal driver or finalizer helper.

**Given.** The handler supplies a producer over `PinnedConn` and the response sink returning
`HttpM Unit`. It sends one chunk through the provided sink and installs the Pinned-level
`Pinned.finally` hook. The user finalizer increments a test-owned `IO.Ref Nat`, then raises a fixed
`IO.Error`. The route's clock is a deterministic in-memory fake; no live clock is read. The request
is GET, so the stream is not skipped by HEAD or by a status that forbids a body.

**When.** The local client sends one GET through the public pinned route and the one-request fixture
observes route completion.

**Then.** The same one-request invocation records exactly one
`pa|scenario=PA8|server=ok` public-route outcome, and its parsed `finalizerCount` is exactly `1`
despite the finalizer raising. The server outcome is a fidelity control that must hold on both the
unfixed and fixed shapes before the counter is evaluated; a missing or duplicated outcome is a
control failure, not this scenario's own Then. The counter is the effect of the application's own
finalizer, not an implementation log; zero or two executions fails the assertion.

**Expected own-Then failure.** Against the minimal unfixed pre-fix shape, the `Pinned.finally` success
path runs `fin` and then runs `fin` again when that finalizer raises; the scenario's own
`finalizerCount == 1` assertion fails with parsed `finalizerCount=2`. A missing C-shape API or input is
prerequisite-blocked.

**Why.** Cleanup must execute once when cleanup after a successful body itself fails; duplicate
execution repeats an externally visible cleanup effect.

## PA9 — `BodyReader` is an opaque effect-indexed public capability

**Actor.** A downstream Lean module consumer importing `LeanIn.Http.Server`.

**Boundary.** A separate consumer module holding separate `rHttp : BodyReader HttpM` and
`rShared : BodyReader SharedHttp` parameters; its evidence is public name, type and environment
resolution, not source inspection. Each output record carries the exact fully qualified `Name`
passed to `env.find?`; the shell parses complete structured records, never a label-only or token
match. This phase invokes no `serveConnStreamShared`, no HTTP or socket route, `Conn.deliverOn` or
native wake.

**Given.** The consumer imports `LeanIn.Http.Server` and declares the separate same-effect parameters
`rHttp : BodyReader HttpM` and `rShared : BodyReader SharedHttp`. Positive definitions consume each
reader's `recv`, `drained`, `leftover`, `readAll`, `map`, `mapState` and `peer` operations in that
reader's own effect. Each `mapState` call supplies the explicit corresponding capability
`BodyReaderStateOps.httpM` or `BodyReaderStateOps.sharedHttp` after its reader; its callback and its
result are in the same `m` as its reader, with a `Nat` state. Separate `ResponseWriter HttpM` and
`ResponseWriter SharedHttp` values exercise `sendContinue`, `interim`, `start`, `write`, `status`,
`code` and `finish` in their own `m`. The same file resolves `List.rec`. There is no runtime mock,
external service, socket or clock.

**When.** The command builds `LeanIn.Http.Server` and compiles the consumer module. Its `run_cmd`
passes each exact declaration `Name` to `Environment.find?` and emits the fully qualified
`Name.toString` of that same value together with the lookup result. The same invocation must first
report exactly one complete `control|LeanIn.Http.Server.BodyReader.recv|true` record; only after that
affirmative control does it evaluate the absence of the forbidden representation names.

**Then.** In one run, exactly one complete record for each safe declaration is `true`: `recv`,
`drained`, `leftover`, `readAll`, `map`, `mapState`, `peer` and `List.rec`, proving the detector sees
exported declarations. Then exactly one well-formed `forbidden` record for each exact name
`LeanIn.Http.Server.BodyReader.mk` and `LeanIn.Http.Server.BodyReader.rec` is `false`. A present
forbidden name fails PA9's own explicit absence assertion and the command exits `1`; a failed consumer
compilation, a missing type or import, a false or duplicated affirmative control, or a malformed,
missing or duplicated record for an expected name is a setup error (exit `2`), not a rejection and not
the red.

**Expected own-Then failure.** The compile-only pre-fix prefix `P3-PA9-D127-API-SHAPE-PREFIX` carries
the compileable D127 API with the selected Type0 state token, `BodyReaderStateOps` with
`httpM`/`sharedHttp`, and the explicit-ops `mapState`, but deliberately retains `BodyReader` as a
public structure, so its generated `mk` and `rec` are genuinely exported. On that prefix the consumer
compiles and every positive control holds, including the same-run `recv` control, and PA9 reaches its
own absence `Then`, which fails because those forbidden names are present; the command exits `1`. A
setup or compiler failure, a missing or duplicated record, or a false `recv` control is not a red.

**Fixed run.** The same detector first proves the exact `recv` control in the same invocation, then
requires both complete forbidden names absent; the assertion holds and the command exits `0`.

**Why.** A request body reader is a read-only capability. A handler may consume the body through the
safe operations, but it must not construct the reader or eliminate its representation to extract
implementation fields that bypass those operations.

## PA9-state — `mapState` carries state across two reads on both routes

**Actor.** A downstream Lean HTTP application author serving a pinned and a Shared streamed request
over local loopback.

**Boundary.** One invocation of `nix develop -c bash tests/pinned-api-contract.sh PA9-state` that runs
two local-loopback driver phases: a pinned phase through `Server.serveConnStream`, and a Shared phase
through the authorized `SharedStreamHandler`
(`H1.Head → BodyReader SharedHttp → ResponseWriter SharedHttp → SharedHttp Unit`) and
`serveConnStreamShared`. A local loopback client in each phase sends the request body `ab`. The
scenario harness makes no direct private or native-wake call, though public route internals may invoke
native wake; it calls no other route, socket helper, external service or clock.

**Given.** The deterministic request body is exactly `ab`. Each phase's handler applies a same-effect
`BodyReader.mapState` with a `Nat` callback that appends the previous state and increments it,
starting from `0`, and then performs exactly two sequential public `recv r 1` reads. The pinned and
Shared handlers are separate instantiations in `HttpM` and `SharedHttp`; the private driver boundary
alone maps transport failure.

**When.** The client sends one POST with body `ab` in each phase and reads the response to its end.

**Then.** Both phases report the response body `a0b1`: the first read appends state `0` to `a`, the
second appends state `1` to `b`. A body other than `a0b1` fails the scenario at its own assertion
(exit `1`). A missing or duplicated phase record, a missing route announcement, and any route, build
or client failure before the response are setup errors (exit `2`), not the red.


**Why.** A stateful chunk transform must preserve its state across successive reads; if each read
restarts from the initial state, a consumer's transform silently observes the wrong history.

## PA10 — one public Shared-to-Pinned cancellation request

**Actor.** A downstream Lean module consumer supplying a pinned handler.

**Boundary.** The public pinned `Runtime.serveGroupCarriers` route. The handler uses the public
`PinnedConn.awaitLeaf` controls and the single added crossing
`Pinned.cancelShared (task : PinnedTask α) (reason : IO.Error) : Shared (Except IO.Error Unit)`; the
target is a public `Pinned.sleep` task on worker 0. The handler never calls `ConnImpl.joinPush` or
another private function; executor `pushPinnedRaw`, `park`, `snapshot`, and `takeFor` are fixture
instrumentation only.

**Given.** Two carriers with the accepted connection owned by worker 0, the deterministic in-memory
fake `Clock` with its `scheduleCancel`/`onCancel` shape, event gates, and a public `awaitLeaf` foreign
control from worker 1. The control is fired and fully drained; its `pinnedBroadcasts` delta is `1`.
Before teardown, the owner-queue detector is staged as two public `awaitLeaf` children on owner 0.
Child A registers `awaitLeaf`, stores the supplied `resume`, and signals `queueSavedEv`. Only after the
handler observes that acknowledgment through the Shared boundary, by
`Pinned.awaitShared (waitShared queueSavedEv)`, does it launch child B on owner 0. Child B's
`awaitLeaf` registration reads `Snapshot.pinned[0].length`, invokes the saved `resume`, then reads that
same field again in the same owner action before yielding. The positive delta must be `1`; the owner
then blocks at a gate, which is released, both saved/child continuations are observed to complete, and
`Snapshot.pinned[0].length` is read at baseline `0`. No `Pinned.spawn` scheduling order is assumed.

**When.** `ownerWorker` is sampled by `ownerIO` and executor TID metrics in the handler that spawns the
target. The handler crosses to worker 1 and issues exactly one `Pinned.cancelShared`; worker 1 performs
that shared-side action, and the surrounding `Pinned.awaitShared` resumes the pinned continuation on
owner 0. The request's `pinnedBroadcasts` delta is captured while the owner is parked. A separate public `awaitLeaf`
completion is the cleanup wake; its own broadcast delta is captured. After the first child settles and
before route closure, owner 0 is held inside a separate public `awaitLeaf` callback/gate. While held,
`Snapshot.pinned[0].length` is captured, worker 1 issues the terminal duplicate `cancelShared`, its
`.ok` is observed, and the same field is captured again before the gate is released. Then the first
route closes. The second fresh public group route/connection issues the stale-handle request; the old
queue length is captured before and after and the result must be `.error`. The same fresh route also
runs an independent public `Pinned.await` control over a spawned value-42 task.

**Then.** Every control must pass or the run is invalid/setup: `ownerQueueControlDelta = 1` with `queueBaseline = 0`, `controlDelta = 1`, `controlWorker = 0`, `controlTag = value`, `requestWorker = 1`,
`ownerWorker = 0`, `firstCancelResult = ok`, `cleanupDelta = 1`, `lateCancelResult = ok`,
`idempotentQueueDelta = 0` from `Snapshot.pinned[0].length`, `cancelCallbacks = 1`,
`finalizerCount = 1`, `settlementCount = 1`, `childOutcome = error`,
`unavailableRouteResult = error`, `staleOwnerQueueDelta = 0`, and
`freshRouteControl = value:42` from `Pinned.await` over a spawned value-42 task. Only after every control passes is `targetDelta` evaluated: `0` is
the pre-fix own-Then red and `1` is green. `requestWorker` is the deferred context passed to the
continuation, not a claim that the actual `Task.cancel` executed on worker 1; implementation review
checks owner execution separately.

**API semantics.** `.ok` means the request was accepted/enqueued, or the task was already terminal and
the request was an idempotent no-op; it never promises completion. An unavailable/closed route returns
`.error` before any stale native access and leaves the old owner queue unchanged. The first-request
`targetDelta` is the only expected pre-fix red; the duplicate and stale controls are evidence, not red.

**Run gate.** A single global `Io.stop` teardown follows all public routes; no per-route stop sits
between them. Before any PA10 snapshot/run, the planner must prove Net-owned close/rejection is
serialized before completion triggers `shutdownAndFree`, and every PA10 D7/native wake is guarded.
Until that proof is recorded, the scenario is not executed.

**Expected pre-fix own-Then failure.** On the authorized Net-only API-bearing reconstruction, the
isolated target cut removes only publication of the foreign owner-lane wake; the request is accepted
into the captured owner's owner-only lane and cancellation, finalizer, and settlement behavior are
unchanged. All controls above must pass first. Then `targetDelta = 0` is reported as PA10's sole
own-Then red; the fixed implementation has `targetDelta = 1`. A control/setup/gate failure or hang is
not a red.

**Snapshot.** The pre-fix input is only the disposable `P3-C1-C4-PREREQUISITE-PREFIX` plus the
approved `LeanIn/Runtime/Net.lean` API-bearing change retaining the captured-owner defect. Source
hashes and the snapshot path are frozen before any red.

**Why.** A pinned task may need cancellation from a shared context, but the request must be enqueued
to and applied by the owner that owns the task. An owner-only enqueue can be invisible to the foreign
broadcast counter, so the owner queue itself must provide the positive detector and the no-op check.

## Records (PA1–PA10, PA9-state)

The route caller prints `|`-separated records. PA2 and PA4 print one `entry=` record per handler
continuation; PA3 prints `case=<value|error|abort>|tag=<observed>`; PA5 prints `ownerWorker=`,
`crossWorker=`, `continuationWorker=`, `registerCount=` and `result=`; PA6 prints numeric
`ownerWorker=`, `childOwner=`, `crossWorker=`, `stepWorker=`, `continuationWorker=`, `result=` and
`ownerAwait=`; each PA5 and PA6 run also prints one
`pa|control=global-route|waiterWorker=…|routeWorker=…|resolveTid=…|worker0Tid=…|worker1Tid=…|sharedResumeWorker=…|result=value:73`
positive-control record, evaluated before the scenario's own assertion; PA7 prints the connection-owner and worker identities and
the child outcomes; PA8 records `scenario=PA8|server=ok` when the public pinned route returns and
`scenario=PA8|finalizerCount=<n>` after the same one-request route completes, and the shell requires
exactly one `server=ok` outcome before it evaluates the counter; PA9 emits
`PA9|<kind>|<declaration>|<present>` records parsed from the consumer's `Environment.find?` results,
where `<kind>` is `control` or `forbidden`;
PA9-state's local client emits `PA9-state|<pinned|shared>|body=<complete response body>` for each
route phase, and the caller reports `pa|scenario=PA9-state|effect=<pinned|shared>|done=1` when that
route returns; PA10 prints `ownerWorker=`, `controlWorker=`, `controlTag=`, `controlDelta=`, `requestWorker=`,
`ownerQueueControlDelta=`, `queueBaseline=`, `firstCancelResult=`, `lateCancelResult=`,
`idempotentQueueDelta=`, `cleanupDelta=`, `cancelCallbacks=`, `finalizerCount=`,
`settlementCount=`, `childOutcome=`, `unavailableRouteResult=`, `staleOwnerQueueDelta=`,
`freshRouteControl=`, and `targetDelta=` from the same run.
The PA9 safe-control declarations are `LeanIn.Http.Server.BodyReader.recv`, `.drained`, `.leftover`,
`.readAll`, `.map`, `.mapState`, `.peer` and `List.rec`; the forbidden declarations are
`LeanIn.Http.Server.BodyReader.mk` and `.rec`. Each record's `<declaration>` is the `Name.toString` of
the exact `Name` passed to `Environment.find?`, so the emitted name cannot disagree with the lookup.
The shell requires exactly one complete `control|LeanIn.Http.Server.BodyReader.recv|true` record
before it evaluates either forbidden name.

Worker identities are computed by equality against the metered executor's per-carrier thread ids; a
thread id is never used as a worker index. `ownerWorker` is read at the handler's first step and
`resumeWorker` at the continuation, so a staging fault is a setup failure rather than the scenario's
own outcome. A missing, malformed, duplicated or unexpected record is a setup error.

The SCR1 section below is the frozen scope-cancellation contract; its decision, selector, prose,
helpers, controls and assertions are carried byte-for-byte from the approved seed.

## SCR1 — a sleep cancelled by its scope reports the sleep-specific abort

**Actor.** A downstream Lean module consumer driving the public `VM.withScope`, `VM.runAsyncScoped`,
`VM.requestScope`, `VM.sleep`, `Scope.addWait` and `Scope.cancelNow` operations.

**Boundary.** One invocation of `nix develop -c bash tests/pinned-api-contract.sh SCR1`, which builds
the public runtime module, runs a consumer module against a deterministic in-memory clock, and parses
the `Outcome` the target invocation produced. The consumer never reads scope internals and asserts no
internal VM call.

**Given.** The clock is a `Clock` record whose `scheduleCancel` is an in-memory fake: it queues the
timer, returns a retirement action, and lets a test-controlled worker dequeue that timer and stop
before asking whether the timer's own cancellation token is set. The retirement action models the
pending timer: called while the timer is still queued, it removes it and runs the same token
selection, so a cancellation that publishes the token first runs `onCancel`; called after the worker
has dequeued it, retirement is a no-op and the worker's gated selection decides. The fake and the
subject read no live clock, network service or model; ordering comes from gates, not elapsed time.
The harness writes the temporary Lean driver into a scratch directory. The scope is created by
`VM.withScope`; the target is a sleep under `VM.requestScope`, started with `VM.runAsyncScoped` from
the scope callback.

**When.** The callback starts the target, which returns only after the interpreter has registered the
timer's scope wait and the raw cell has parked the target's continuation. The callback then adds a
test-owned `Scope.addWait` blocker, which prepends ahead of the timer's retirement, and starts the
fake's dequeue. Only after the target's registration and that dequeue does `Scope.cancelNow` run, on
its own thread: it publishes the scope's cancellation and enters the blocker, which signals entry and
stays closed, showing the cancellation loop has not reached the timer's retirement. The worker's gated
token selection is then released while that blocker is still closed; the worker selects from the
timer's own cancellation token, and its branch and result are recorded. The blocker stays closed until
the target's outcome has been read. It orders the timer's retirement behind that read, but it does not
by itself guarantee that the target timer token is unset, because an implementation that ties the
timer token to the scope's cancellation may publish it before retirement.

**Then.** The target's own parsed `Outcome` is `aborted`, and its reason is exactly
`VM: the sleep was cancelled by its scope`. Two controls in the same invocation make the reading
non-vacuous: a queued-cancel control cancels the scope while the timer is still queued and before the
worker is released to dequeue it, so the retirement removes the pending timer and its token selection
runs `onCancel`, returning `aborted` with that same exact reason and proving the detector recognizes
it; the released worker then finds no timer and exits normally. A no-cancel control dequeues the timer
with nothing cancelled, so the worker's selection runs `fire` and that `control-nocancel`
invocation's own record reports `ok`, not the target's. The fake
records both branch selections, and the shell binds the target's reason to the target's own tagged
record, never to reason tokens found in concatenated output.

**Why.** Cancellation of a scope must end a sleeping request with the reason that names the sleep, so
a caller can distinguish a cancelled sleep from an ordinary scope cancellation at a later step.

## Records

Each run emits one record as the final field group of a line:

    SCR1|<tag>|outcome=<ok|error|aborted>|reason=<reason>|branch=<fire|onCancel|none>

`<tag>` is `target`, `control-cancel` or `control-nocancel`. `<reason>` is the converted `IO.Error` of
an `aborted` or `error` outcome, and `-` for `ok`. `<branch>` is the fake clock's own selection for
that run. The shell requires exactly one complete record per tag, with exactly five fields; a
record-bearing line that does not yield one complete five-field record, an unexpected tag, a missing
or duplicated tag, or an unknown outcome or branch value is a setup error (exit `2`). A control that
does not hold is also a setup error: it means the detector or the ordering was not established, not
that the target's `Then` held.

## Expected red on the unchanged tree

Before the fix, the timer's cancellation token is independent of the scope's cancellation token and is
published only when the scope's cancellation loop reaches the timer's retirement; the test-owned
blocker is registered ahead of that retirement. The fake therefore reads the token unset and selects
`fire`; the interpreter re-enters at the cancelled scope's next step and reports
`VM: the scope was cancelled`, so the target record is `aborted` with that reason and SCR1's
exact-reason assertion fails at its own `Then`, exiting `1`. The queued-cancel
control in the same run reports `VM: the sleep was cancelled by its scope`, and the no-cancel control
reports `ok`, so the failure is the target's reason and not a detector that cannot recognize it, a
missing record or a build failure.

## Fixed run

The same command on the repaired tree reports the target `aborted` by exactly
`VM: the sleep was cancelled by its scope`, the queued-cancel control selecting `onCancel`, and the
no-cancel control selecting `fire` with an `ok` outcome; the assertion holds and the command exits `0`.
