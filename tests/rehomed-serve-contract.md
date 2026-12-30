# The rehomed serve contract

`Runtime.serveRehomed` accepts fresh connections on a caller-owned acceptor loop, moves each accepted
connection to a chosen started carrier worker's loop with `Conn.rehome`, and runs an inline buffered body on
that worker's owner lane with the same private body-slot, stop-registration and worker-0 owner-poll accounting
as `Runtime.serveShared`. This page pins that route's placement, body, direct/fallback, refusal, stop-drain and
terminal behavior, together with its limits. It does not claim a throughput or scheduling guarantee.

The actor is a compiled client/caller program that owns an acceptor loop through `Runtime.withCarrierLoop`,
starts carriers for chosen workers, and runs `Runtime.serveRehomed` against deterministic same-host loopback
Python clients, plus caller-owned fixture gates, promises, marker and announce files. The boundary is public
`Runtime.serveRehomed`, `Runtime.RehomedServeFailure`, `Runtime.WorkerPlacementRefusal`, `Runtime.Hooks`,
`Runtime.loopback`, `Runtime.withCarrierLoop`, `Runtime.runOn`, `Runtime.Listener.bind`/`Listener.close`/
`Listener.sockName`/`ListenerRoute`, `Runtime.Conn`, `Runtime.Conn.acceptedLoopId?`, `Runtime.Conn.setDelivery`,
`LeanIn.Async.CompletionOf`, raw leaves `Io.recvRaw`/`Io.sendRaw`/`Io.sendAllRaw`/`Io.closeRaw`, public
`Io.CarrierLoop.directOpCounts`/`ownerTid?`/`nativeHandle`/`newUnbound`/`shutdownAndFree`,
`Runtime.startCarriersFrom`, `Runtime.Carriers.loopFor?`/`loopObservations`/`stop`/`join`/`anyFinished`,
`Runtime.Spawn.spawnOn`, `Sched.Executor.stop`/`clearHomeWake` and `IO.getTID`. No private routing, slot,
session or handle field is read, and no scenario uses a live clock assertion, external service, network peer
outside same-host loopback, or model call.

## The fixture

`tests/rehomed-serve-contract.sh` selects exactly one scenario `RR1`–`RR9`. `RR1`–`RR7` and `RR9` build
`controls` once, copy its link response without the executable's root object, append the runtime, task and
executor objects the temporary public caller needs, build the interpreter loader in `mktemp` scratch, compile
one embedded public-API Lean caller with `lake env lean --load-dynlib=<loader> --stdin -c`, link it with
`lake env leanc`, and run it under a bounded watchdog. `RR8` is a pure text and selector check; it builds and
runs no Lean code. Every invocation cleans its temporary directory.

Each server phase receives announce-file paths in argv. Its `announce` callback writes the bound loopback
address text (the existing `addrText` helper shape) to that phase's file and increments the phase's announce
counter; the shell waits for the announced address (a bounded setup wait) and runs that phase's deterministic
Python client. Multi-phase scenarios use distinct announce files: the caller performs the phases sequentially
and the shell waits for each file and runs the matching client. For phases whose record names a peer outcome
(`launchPeer`, `peerA`/`peerB`, `peer`), the client writes its `client|result=...|len=...|hex=...` line to a
fixture-owned result file; the caller reads that result file through a bounded setup wait and records the
observed result, so a non-EOF peer outcome fails the scenario's own assertion rather than a setup check. For the
post-stop connection the client writes a fixture-owned connected marker; its presence together with the
stop-issued marker establishes the ordering the record names. A watchdog expiry or an unreadable fixture file is
a setup error (exit 2), never a scenario failure.

A serving phase's acceptor loop is fresh for that phase: `Io.Listener.close` marks the loop's listener table
accept-stopped and a later `Io.startListener` on the same carrier loop does not clear it, so a second serve on
a closed acceptor loop accepts nothing. RR1 and RR2 therefore run the rehomed phase and the `serveSingleOwner`
control in two sequential `Runtime.withCarrierLoop` calls in the same compiled caller process on the same
caller thread: the first loop serves the rehomed phase and rebind and then returns, and a second fresh loop
supplies the control acceptor loop while the executor, worker-`1` carrier and target loop stay live. Nesting
`withCarrierLoop` is refused and is not used. No other RR control reuses a closed acceptor loop: RR3's arms are
separate caller processes and loops; RR4 refuses invalid calls before `Listener.bind` and only the accepted
control binds once; RR5 runs launch on `mainLoop` and control on a fresh `ctrlLoop`; RR6 closes its probe only
after the refused call; RR7 phase C already uses a fresh second `withCarrierLoop`; RR9 runs its arms in
separate process and loop phases; RR8 is static.

Synchronization uses fixture-owned one-shot `Std.Mutex`/`Std.Condvar` events, `IO.Promise` gates, public
`Spawn.spawnOn` tasks and dedicated OS threads only where cross-thread fallback or a concurrent stop is the arm.
Carrier thread ids are read from public `Carriers.loopObservations` rows bound by `workerIndex`, and a loop is
obtained from `Carriers.loopFor?` by exact worker index. Body and callback thread ids are read with
`IO.getTID`; accepted-loop ids come from public `Conn.acceptedLoopId?`. Byte comparisons use exact lowercase
hex of the fixture's deterministic bytes. No elapsed time or throughput value is asserted; the only sleeps are
bounded setup polls (carrier `ownerTid?` and fixture result files) whose expiry is a setup error, and the
bounded `IO.sleep` never orders a scenario outcome.

Every scenario emits `|`-separated records with the exact field lists below; field values never contain `|`.
Absent observations use the sentinel `none` (or `0` for counts where declared), so a wrong-thread or wrong-arm
outcome fails at the scenario's own assertion. The shell verifies each record's exact shape (missing or extra
fields are setup errors) and prints the validated record lines. Exit status is 0 when the selected scenario's
assertions and same-run controls hold, 1 when the scenario's own assertion fails, and 2 on a setup, build,
compile, link, run, watchdog, malformed/missing record or detector self-control error.

## Records

```
rr1|phase=rehomed|serve=<ok|failed:text|refused:reason>|announceCount=<n>|bodyBodies=<n>|doneCount=<n>|failCount=<n>|bodyTid=<tid|none>|acceptedLoop=<tid|none>|targetOwnerTid=<tid>|acceptorOwnerTid=<tid>|postServeTid=<tid>|requestHex=<hex|none>|responseHex=<hex|none>|rebind=<ok|failed:text|noaddr>
rr1|phase=control|serve=<ok|failed:text>|bodyBodies=<n>|bodyTid=<tid|none>|acceptorOwnerTid=<tid>|requestHex=<hex|none>|responseHex=<hex|none>
rr2|phase=rehomed|serve=<ok|failed:text|refused:reason>|announceCount=<n>|bodyBodies=<n>|bodyTid=<tid|none>|readTid=<tid|none>|writeTid=<tid|none>|acceptedLoop=<tid|none>|targetOwnerTid=<tid>|acceptorOwnerTid=<tid>|requestHex=<hex|none>|responseHex=<hex|none>|directSetDeliveryRejected=<0|1>|beforeHits=<n>|beforeFallbacks=<n>|afterHits=<n>|afterFallbacks=<n>|rebind=<ok|failed:text|noaddr>
rr2|phase=control|serve=<ok|failed:text>|bodyTid=<tid|none>|readTid=<tid|none>|writeTid=<tid|none>|acceptorOwnerTid=<tid>|requestHex=<hex|none>|responseHex=<hex|none>|beforeHits=<n>|beforeFallbacks=<n>|afterHits=<n>|afterFallbacks=<n>
rr3|arm=occupied|serve=<ok|failed:text|refused:reason>|bodyTid=<tid|none>|cb1Tid=<tid|none>|cb2Tid=<tid|none>|targetOwnerTid=<tid>|okCount=<n>|failText=<none|text>|beforeHits=<n>|beforeFallbacks=<n>|afterHits=<n>|afterFallbacks=<n>
rr3|arm=cross-thread|serve=<ok|failed:text|refused:reason>|bodyTid=<tid|none>|readTid=<tid|none>|writeTid=<tid|none>|foreignCallerTid=<tid|none>|targetOwnerTid=<tid>|readHex=<hex|none>|readOk=<0|1>|writeOk=<0|1>|failText=<none|text>|beforeHits=<n>|beforeFallbacks=<n>|afterHits=<n>|afterFallbacks=<n>
rr3|arm=direct-control|serve=<ok|failed:text|refused:reason>|bodyTid=<tid|none>|cbTid=<tid|none>|targetOwnerTid=<tid>|requestHex=<hex|none>|responseHex=<hex|none>|beforeHits=<n>|beforeFallbacks=<n>|afterHits=<n>|afterFallbacks=<n>
rr4|empty=<kind>|outOfRange=<kind>|workerZero=<kind>|dupPair=<kind>|dupHandle=<kind>|unbound=<kind>|unstarted=<kind>|announceCount=<n>|bodyBodies=<n>|controlServe=<ok|wrong:text>|controlAnnounce=<n>|controlBodyBodies=<n>|controlRequestHex=<hex|none>|controlResponseHex=<hex|none>|controlRebind=<ok|failed:text|noaddr>
rr5|noLoop=<kind>|foreignAcceptor=<kind>|otherExecutor=<kind>|otherWorker=<kind>|equalAcceptor=<kind>|preflightAnnounceCount=<n>|preflightBodyBodies=<n>|launchServe=<kind>|launchAnnounceCount=<n>|launchBodyBodies=<n>|launchPeer=<kind>|launchRebind=<ok|failed:text|noaddr>|controlServe=<ok|wrong:text>|controlAnnounceCount=<n>|controlBodyBodies=<n>|controlRequestHex=<hex|none>|controlResponseHex=<hex|none>|controlRebind=<ok|failed:text|noaddr>
rr6|phase=preflight-stopped|serve=<kind>|announceCount=<n>|bodyBodies=<n>
rr6|phase=stop-during-accept|serve=<kind>|announceCount=<n>|bodyBodies=<n>|bodyDone=<n>|bodyTid=<tid|none>|targetOwnerTid=<tid>|acceptorOwnerTid=<tid>|stopBeforeRelease=<0|1>|postStopAccepted=<0|1>|peerA=<eof|...>|peerB=<eof|...>|rebind=<ok|failed:text|noaddr>
rr7|phase=pre-terminal-throw|serve=<ok|failed|wrong:text>|cause=<text|none>|bodyBodies=<n>|doneCount=<n>|failCount=<n>|peer=<eof|...>
rr7|phase=completion-fail|serve=<ok|failed|wrong:text>|cause=<text|none>|bodyBodies=<n>|doneCount=<n>|failCount=<n>|peer=<eof|...>
rr7|phase=done-then-throw|serve=<ok|failed|wrong:text>|cause=<text|none>|bodyBodies=<n>|doneCount=<n>|failCount=<n>|peer=<eof|...>|anyFinished=<0|1>
rr7|phase=followup-clean|serve=<ok|failed:text|refused:reason>|bodyBodies=<n>|bodyTid=<tid|none>|targetOwnerTid=<tid>|requestHex=<hex|none>|responseHex=<hex|none>|peer=<eof|...>
rr7|phase=double-completion|serve=<ok|failed:text|refused:reason>|bodyBodies=<n>|doneCount=<n>|failCount=<n>|peer=<eof|...>
rr8|status=ok|checks=<n>|controls=<n>|awaitabilityRows=<n>|awaitabilityLeanInRows=<n>|awaitabilityClasses=<n>|perfNumbered=<n>|a255BeforeSec21=<0|1>|sec21BeforeSec22=<0|1>|sec22Last=<0|1>|l293BeforeA255=<0|1>|refusalRows=<n>|refusalSha=<hex>
rr9|phase=multi|serve=<ok|failed:text|refused:reason>|accepted=<n>|bodyBodies=<n>|w1Tid=<tid>|w2Tid=<tid>|acceptorOwnerTid=<tid>|tag0Tid=<tid|none>|tag0Accepted=<tid|none>|tag0ReqHex=<hex|none>|tag0RespHex=<hex|none>|tag1Tid=<tid|none>|tag1Accepted=<tid|none>|tag1ReqHex=<hex|none>|tag1RespHex=<hex|none>|tag2Tid=<tid|none>|tag2Accepted=<tid|none>|tag2ReqHex=<hex|none>|tag2RespHex=<hex|none>|tag3Tid=<tid|none>|tag3Accepted=<tid|none>|tag3ReqHex=<hex|none>|tag3RespHex=<hex|none>
rr9|phase=single|serve=<ok|failed:text|refused:reason>|accepted=<n>|bodyBodies=<n>|w1Tid=<tid>|w2Tid=<tid>|acceptorOwnerTid=<tid>|tag0Tid=<tid|none>|tag0Accepted=<tid|none>|tag0ReqHex=<hex|none>|tag0RespHex=<hex|none>|tag1Tid=<tid|none>|tag1Accepted=<tid|none>|tag1ReqHex=<hex|none>|tag1RespHex=<hex|none>
```

For `rr4` and `rr5` preflight outcomes, `<kind>` is `invalidWorker` or `foreignWorker` on the expected arm, and
`wrong:<kind>` for any other constructor (`wrong:ok`, `wrong:stoppedLane`, `wrong:failed:...`). For `rr5` the
launch arm expects `refused_foreignWorker`; for `rr6` the stopped-lane arms expect `refused_stoppedLane`; any
other outcome is recorded as `wrong:<kind>`. Client logs use the shape
`client|result=<eof|reset|connect-failed|missing-marker>|len=<n>|hex=<hex>` and, for the sequential RR9 client,
`client|tag=<n>|result=<...>|len=<n>|hex=<hex>`.

## RR1 — accept on the acceptor, rehome to the chosen worker, buffered body on the target owner

**Actor.** A compiled caller program that owns `acceptor` through `Runtime.withCarrierLoop` and later obtains
a fresh control acceptor loop through a second sequential `Runtime.withCarrierLoop` on the same caller
thread, creates a two-worker executor and starts the carrier for worker `1` with `startCarriersFrom e 1 1`,
waits for worker `1`'s public `ownerTid?` in `loopObservations`, obtains `target` through `Carriers.loopFor?
c 1`, and invokes `Runtime.serveRehomed e acceptor [(1, target)] hooks (Runtime.loopback 0) (some 1) announce
body`. A deterministic same-host loopback Python client connects and sends one framed request per phase.

**Boundary.** Public `Runtime.serveRehomed`, `Carriers.loopFor?`/`loopObservations`, `Listener.bind`/
`Listener.close`/announce/route, accept through the route, `Conn.acceptedLoopId?`, raw leaves `recvRaw`/
`sendAllRaw`, `CompletionOf`, `IO.getTID`, loopback peer bytes and EOF, and same-loop `Listener.bind` rebind
after return. No internal rehome/slot/session field is read.

**Given.** Worker `0` is the acceptor driver's reserved lane (no worker-0 carrier is started); worker `1`'s
carrier runs and its target loop is the `loopFor?` handle; the acceptor loop owner is the calling thread (the
control phase later uses a fresh acceptor loop owned by the same calling thread); the body accumulates the
request with `recvRaw` until the final newline, records its tid and `acceptedLoopId?`, sends the reply with
`sendAllRaw`, records request/response hex, and calls `completion.done ()` on send success.

**When.** Phase `rehomed`: the caller announces `serveRehomed`'s bound address, the client connects, sends
`rr1-request\n`, reads the reply and EOF, `serveRehomed` returns, the caller records its observations and
rebinds the announced address with `Listener.bind`/`Listener.close` on the same loop, then the first
`withCarrierLoop` returns and releases. Phase `control`: a second sequential `withCarrierLoop` supplies a fresh
control acceptor loop on the same caller thread while the same executor and worker-`1` carrier/target remain
live; the caller invokes `Runtime.serveSingleOwner controlAcceptor e hooks (Runtime.loopback 0) (some 1)` on a
second announce file, and the second client sends the same request and reads the expected reply and EOF.

**Then.**
- Rehomed phase: `serve=ok`; `announceCount=1`; `bodyBodies=1`; `doneCount=1`; `failCount=0`; `bodyTid ==
  targetOwnerTid`; `acceptedLoop == targetOwnerTid`; `bodyTid != acceptorOwnerTid` (and `targetOwnerTid !=
  acceptorOwnerTid`); `postServeTid == acceptorOwnerTid`; `requestHex == hex(rr1-request\n)`; `responseHex ==
  hex(rr1-request\nrr1-reply\n)`; the client reports `result=eof` with the exact reply bytes and length;
  `rebind=ok`.
- Control phase: `serve=ok`; `bodyBodies=1`; `bodyTid == acceptorOwnerTid`; exact request/response hex and
  client reply/EOF. The control proves the same fixture and body machinery detect acceptor-thread placement
  when the route is worker-0 local, while the rehomed body moves to the target owner.

**Why.** Accepting on the caller's loop must move a fresh connection to the chosen worker and run the supplied
body on that worker's owner lane without changing the client's bytes or losing the listener rebind.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — `Runtime.serveRehomed` and
`Runtime.RehomedServeFailure` are absent under any name (compile probes fail as unknown identifiers, base source
and repository searches are zero, and no alternative spelling exposes the route); the same compile/search
detector accepts existing `serveSingleOwner`, `serveShared`, `servePinned`, `Conn.rehome` and `CompletionOf`,
and existing base controls `tests/machine-direct-connection-contract.sh MD1` and `tests/rehome.sh RH21` are
green. No pre-fix assertion red exists for this boundary.

## RR2 — direct raw-slot admission on the target owner

**Actor.** The same rehomed route and target worker `1`; the inline body uses `recvRaw`/`sendAllRaw` on the
handed-out connection, records body/read/write tids, request/response hex, `acceptedLoopId?`, and attempts
`Conn.setDelivery` on the handed-out connection, catching its error. The same-run control phase runs
`serveSingleOwner` on a fresh acceptor loop supplied by a second sequential `withCarrierLoop` on the same
caller thread and executor, with the same body and framing.

**Boundary.** Public `serveRehomed`, `serveSingleOwner` (control), raw leaves, public
`CarrierLoop.directOpCounts` on the target and control loops, `Conn.setDelivery` direct-view refusal,
`Conn.acceptedLoopId?`, body/read/write tids, and loopback peer bytes/EOF.

**Given.** A two-worker executor with worker `1`'s carrier running; the body first attempts
`Conn.setDelivery` with two fixture pure pushes against the direct view and records whether the error is the
existing direct-view refusal (`direct single-owner view` and `no installable delivery route`), then proceeds
with `recvRaw`/`sendAllRaw`. The control phase gets a fresh acceptor loop from a second sequential
`withCarrierLoop` on the same caller thread while the executor and worker-`1` carrier stay live.

**When.** The caller reads target-loop `directOpCounts` before/after the rehomed phase, the client sends
`rr2-request\n` and reads the expected reply and EOF, then the first `withCarrierLoop` returns and releases.
The control phase's second sequential `withCarrierLoop` supplies a fresh control acceptor loop; the caller
reads that loop's counters before/after `serveSingleOwner` and exchanges the same framing.

**Then.** Rehomed: `serve=ok`; `announceCount=1`; `bodyBodies=1`; `bodyTid == readTid == writeTid ==
targetOwnerTid`; `acceptedLoop == targetOwnerTid`; `bodyTid != acceptorOwnerTid`; exact request/response hex
and client reply/EOF; `afterHits - beforeHits >= 2` and `afterFallbacks - beforeFallbacks == 0` on the target
loop; `directSetDeliveryRejected=1`; `rebind=ok`. Control: `serve=ok`; `bodyTid == readTid == writeTid ==
acceptorOwnerTid`; `afterHits - beforeHits >= 1` and `afterFallbacks - beforeFallbacks == 0` on the control
loop; exact bytes/EOF.

**Why.** A qualified rehomed connection must reach the existing owner-only direct raw-slot table on the target
owner, while the direct view still refuses `Conn.setDelivery` exactly as the existing single-owner route does.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — the route and typed result
are absent under any name (compile probes unknown, base source/repository search zero, equivalent-name check
zero); detector controls `serveSingleOwner`, `Io.CarrierLoop.directOpCounts`, `Conn.rehome` and
`CompletionOf` compile and are present in base source, and base `MD1`/`MD5` are green.

## RR3 — general fallback preserved and route publication

**Actor.** The rehomed route on target worker `1` with three arms in one selector, each with fresh
process/executor/loop: **A** occupied same-direction write (body issues `sendRaw` A then `sendRaw` B on the
target owner); **B** cross-thread raw leaf (body issues direct `recvRaw c 1`, a dedicated non-owner OS thread
created with `IO.asTask ... Priority.dedicated` waits on a fixture `IO.Promise` and calls `sendRaw` with the
foreign bytes; the client sends its byte after the read-armed marker); **C** direct-only control (one
`recvRaw`+`sendAllRaw` exchange on the target owner).

**Boundary.** Public `serveRehomed`, raw leaves `recvRaw`/`sendRaw`/`sendAllRaw`, `CarrierLoop.directOpCounts`
on the target loop, body/callback/foreign-caller tids, peer bytes/EOF, `CompletionOf`. No private route or slot
field is read.

**Given.** A fresh worker-0 acceptor loop and worker-1 carrier/target loop per arm; fixture gates/promises order
the foreign thread and client; deterministic bytes; the body calls `completion.done` only when its callbacks
have completed.

**When.** Arm A: client connects and reads exact ordered bytes `AB` then EOF; the body's two `sendRaw`
callbacks record their tids. Arm B: the body arms `recvRaw c 1`, writes the `rr3-read-armed` marker, and starts
the dedicated thread; the client waits for that marker, sends byte `Z` (`5a`), and reads the foreign bytes
`rr3-foreign\n` then EOF. Arm C: the body reads `rr3-request\n`, sends the reply, and the client receives exact
bytes and EOF. Each arm records target-loop `directOpCounts` before/after.

**Then.**
- Arm A: `serve=ok`; `okCount=2`; `bodyTid == cb1Tid == cb2Tid == targetOwnerTid`; client exact `AB` then EOF;
  `afterHits - beforeHits >= 1` and `afterFallbacks - beforeFallbacks >= 1`; `failText=none`.
- Arm B: `serve=ok`; `readOk=1`; `writeOk=1`; `readHex=5a`; `bodyTid == readTid == writeTid ==
  targetOwnerTid`; `foreignCallerTid != targetOwnerTid`; client exact foreign bytes then EOF;
  `afterHits - beforeHits >= 1` and `afterFallbacks - beforeFallbacks >= 1`; `failText=none`. A completion
  admitted through the published general delivery route runs on the target owner with exact bytes and no loss.
  The refused-push branch after stop is a code-review requirement, not separately staged here: no public seam
  parks a general-fallback completion refused after stop independently of loop-teardown ordering.
- Arm C: `serve=ok`; `bodyTid == cbTid == targetOwnerTid`; exact request/response hex and client bytes/EOF;
  `afterHits - beforeHits >= 1` and `afterFallbacks - beforeFallbacks == 0`.

**Why.** Non-qualifying raw calls must keep exact ordered bytes through the existing general fallback and
deliver their callbacks to the target owner through the published route, while a direct-only exchange stays on
the direct path.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — the route is absent under
any name; compile/search probes are zero. Detector controls: existing `serveSingleOwner`, raw leaves and
`directOpCounts` compile/grep present on base; base `MD2` and `MD3` are green.

## RR4 — invalid worker/target-list refusal

**Actor.** A caller inside `Runtime.withCarrierLoop` with fresh executors/carriers and an acceptor loop,
invoking `Runtime.serveRehomed` with each invalid target-list shape and then an accepted control.

**Boundary.** Public `serveRehomed` returning `.error (.refused .invalidWorker)`, announce/body counters, and
the accepted control's result and bytes. No private validation helper.

**Given.** Executor A has three workers with a carrier started for worker `1`; executor B has a started
worker-`1` loop used for the unstarted-worker shape; a third executor has workers `1` and `2` started for the
duplicate-handle shape; an unbound loop from `Runtime.CarrierLoop.newUnbound` is freed with
`shutdownAndFree` after the call; an announce/body pair counts any invocation on the invalid calls.

**When.** Each invalid call returns before any client or announce: empty `[]`; out-of-range worker `[(99, l1)]`;
reserved worker `0` `[(0, l1)]`; duplicate pair `[(1, l1), (1, l1)]`; duplicate handle across started workers
`[(1, lD1), (2, lD1)]`; unbound target `[(1, unbound)]`; and unstarted worker `[(2, lB)]` where executor A's
worker `2` has no started loop handle. The accepted control calls with `[(1, l1)]`, `count? = some 1`, an
announce file and a client sending `rr4-request\n` and reading the reply and EOF; it also rebinds the announced
address.

**Then.** Every invalid shape records `invalidWorker` (or `wrong:<kind>` sentinel); `announceCount=0`;
`bodyBodies=0`. The control records `controlServe=ok`; `controlAnnounce=1`; `controlBodyBodies=1`; exact
`controlRequestHex`/`controlResponseHex` for `rr4-request\nrr4-reply\n`; `controlRebind=ok`; and the client sees
exact bytes and EOF. The unbound loop is freed and executors/carriers are stopped and joined.

**Why.** Structural target-list refusal must be a typed value before bind/announce/body, while the same
fixture's accepted control proves the valid call reaches announce and body.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — the route and typed refusal
constructors are absent under any name; compile/search probes are zero. Detector controls: existing
`PinnedServeRefusal`/`servePinned` typed refusal and `MD1` route are green on base.

## RR5 — foreign worker/loop/acceptor refusal and launch-time handle mismatch

**Actor.** A caller with an acceptor loop and executors, invoking `serveRehomed` with foreign/invalid acceptor
and target shapes, then a launch-mismatch phase where `announce` calls public
`Sched.Executor.clearHomeWake e 1 target.nativeHandle` after preflight while the target loop is live, then an
accepted control phase on a fresh executor.

**Boundary.** Public `serveRehomed` returning `.refused .foreignWorker`, announce/body/peer observations,
`Sched.Executor.clearHomeWake` fixture fault injection, and same-loop `Listener.bind` rebind. No private
routing or validation helper.

**Given.** Executor A has workers `1` and `2` started for the wrong-worker shape; executor B has a started
worker-`1` loop; a helper thread creates its own registered loop through `withCarrierLoop` and stays parked
until the foreign-acceptor call returns; an unbound loop is the acceptor value for the no-loop call; a fresh
executor L has worker `1`'s carrier/target loop for the launch phase; a fresh executor C has worker `1`'s
carrier for the control phase.

**When.** Preflight cases call with: no registered carrier loop on the calling thread; a helper-thread acceptor
inside the main thread's `withCarrierLoop`; a target loop from another executor; a target loop from another
worker of the same executor; and the acceptor itself as the worker-`1` target with worker `1` started (starting
worker `1` is required to reach the foreign classification rather than `.invalidWorker`). Launch phase:
`announce` clears the started handle through `clearHomeWake` and writes the address; the client connects and
reads EOF; the route admits/moves the connection and the target-owner pre-check reports the handle mismatch;
the caller rebinds the announced address. Control phase: fresh executor/loop, request `rr5-request\n`, reply
`rr5-request\nrr5-reply\n`, EOF, rebind.

**Then.** Preflight: `noLoop`, `foreignAcceptor`, `otherExecutor`, `otherWorker`, `equalAcceptor` all equal
`foreignWorker`; `preflightAnnounceCount=0`; `preflightBodyBodies=0`. Launch: `launchServe=refused_foreignWorker`;
`launchAnnounceCount=1`; `launchBodyBodies=0`; `launchPeer=eof` (from the fixture result file); `launchRebind=ok`.
Control: `controlServe=ok`; `controlAnnounceCount=1`; `controlBodyBodies=1`; exact request/response hex;
`controlRebind=ok`; client sees exact bytes/EOF. No leak or hang.

**Why.** Foreign acceptor/executor/worker shapes must refuse before binding, and a launch-time handle mismatch
must close the moved connection once with no body, stop accepting and report `.refused .foreignWorker` while
leaving the loop rebindable.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — the route and typed
refusals are absent under any name; compile/search probes are zero. Detector controls: existing `servePinned`
foreign-worker refusal and compile/grep presence of `Runtime.servePinned`, `PinnedServeRefusal` behavior and
`tests/rehome.sh RH21` are green on base.

## RR6 — stopped lane, stop-during-accept and no-loss drain through the worker-0 session

**Actor.** A caller with an acceptor loop, target worker-`1` carrier, target loop, helper thread and fixture
gates: **A** stopped-executor preflight; **B** stop-during-accept with an admitted body terminal and a
post-stop accepted connection.

**Boundary.** Public `Runtime.serveRehomed`, `Sched.Executor.stop`, `Spawn.spawnOn` (blocker),
`CompletionOf`, `Carriers.loopObservations`/`loopFor?`, loopback peers, announce/body/peer observations, and
same-loop `Listener.bind`/close rebind. No private owner-poll inspection or direct `takeOwnerPoll` call.

**Given / When.**
- **A:** start worker `1`'s carrier; occupy it with a public `Spawn.spawnOn e 1` blocker body that signals
  started and waits on a fixture gate; call `Sched.Executor.stop e` while the blocker is still running (the
  started loop handle stays installed); bind a probe listener on the acceptor loop to get an in-use loopback
  address; call `serveRehomed e acceptor [(1, target)] hooks probeAddr (some 1)` with fixture announce/body
  counters; release the blocker and join the carrier; close the probe listener.
- **B:** fresh executor/worker-`1` carrier/target loop; `serveRehomed` with `count? = none`; body A records its
  tid and body count, signals a fixture gate and waits on a release gate; a dedicated helper thread waits for
  body-started, calls `Sched.Executor.stop e`, writes the `stop-issued` marker, records that stop preceded
  release, and releases the body gate; client A connects before the stop; the shell waits for the `stop-issued`
  marker and then starts client B (which writes a connected marker); body A resumes and calls
  `completion.done ()`; the accept loop sees stopping for connection B, closes it with no body, records closed
  admission and aborts accepts; the route drains A's slot through the worker-0 session and returns without
  hanging. The caller rebinds the announced address.

**Then.** A: `serve=refused_stoppedLane`; `announceCount=0`; `bodyBodies=0`; the probe bind was never reached
(the typed return is not a thrown bind failure). B: `serve=refused_stoppedLane` (bounded watchdog is setup, not
an assertion); `announceCount=1`; `bodyBodies=1`; `bodyDone=1`; `bodyTid == targetOwnerTid`; `bodyTid !=
acceptorOwnerTid`; `stopBeforeRelease=1`; `postStopAccepted=1` (the connected marker and stop-issued marker
establish the post-stop connection order); `peerA=eof`; `peerB=eof`; `rebind=ok`; no duplicate body or terminal,
and the route returns only after draining the admitted body. A route `.failed` mapping is covered in RR7; an
internal rehome-failure-stopped race branch is not scenario-driven because no public seam stages it
independently of accept/launch timing.

**Why.** A stopped lane must refuse before binding, and a stop during accept must close post-stop connections
with no body while draining admitted bodies to their actual terminal through the worker-0 owner-poll session
with no loss or hang.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — the route is absent under
any name; compile/search probes are zero. Detector controls: existing `servePinned`/`serveShared` stopped-lane
and stop-drain contracts (`tests/stop-drain-contract.sh`, `MD3`) and existing `Executor.stop`/`Spawn.spawnOn`
controls are green on base.

## RR7 — body failure, close and terminal precedence, and post-terminal throw safety (no cancel surface)

**Actor.** The rehomed route on target worker `1` with five body phases on fresh executors/loops (phase C
followed by a clean follow-up connection on the same target loop/carrier):
- **A** pre-terminal raw throw: body throws `IO.userError "rr7-pre-terminal"` before any completion.
- **B** completion failure: body calls `completion.fail (IO.userError "rr7-fail")`.
- **C** done-then-raw-throw: body calls `completion.done ()` then throws
  `IO.userError "rr7-post-terminal"`; after `serveRehomed` returns the caller records
  `Carriers.anyFinished`, then runs a follow-up `serveRehomed` clean connection on the same executor/target
  loop with a `completion.done` body and request/reply framing.
- **D** clean double completion: body calls `completion.done ()`, then `completion.done ()` again and
  `completion.fail (IO.userError "rr7-ignored")`, then returns.

**Boundary.** Public `CompletionOf`, `RehomedServeFailure.failed` (not `.refused`), body/done/fail counters,
peer EOF, `Carriers.anyFinished`, body tids, follow-up route result and bytes. No public OS close counter:
close-once is evidenced by one peer EOF, one route result, one terminal/close sequence and no duplicate slot
settlement or route completion.

**Given / When.** Each failure phase uses a fresh two-worker executor with worker `1`'s carrier started and
`count? = some 1`; the client connects (failure phases send nothing) and reads EOF. Phase C's follow-up uses a
second announce file and a client sending `rr7-request\n` and reading `rr7-request\nrr7-reply\n` then EOF.
For the double-completion phase both counters count body-side completion callback invocations: the two
`completion.done ()` calls record `doneCount=2` and the single `completion.fail` call records `failCount=1`;
the first done is the accepted terminal and the later done and fail calls are ignored, shown by `serve=ok`,
one peer EOF and no duplicate terminal, close or settlement.

**Then.**
- A: `serve=failed`; `cause=rr7-pre-terminal`; `bodyBodies=1`; `doneCount=0`; `failCount=0`; `peer=eof`.
- B: `serve=failed`; `cause=rr7-fail`; `bodyBodies=1`; `doneCount=0`; `failCount=1`; `peer=eof`.
- C: `serve=failed`; `cause=rr7-post-terminal`; `bodyBodies=1`; `doneCount=1`; `failCount=0`; `peer=eof`;
  `anyFinished=0` before follow-up; the post-terminal throw is reported once unchanged as the route failure,
  not swallowed and not rethrown to end the target carrier.
- Follow-up: `serve=ok`; `bodyBodies=1`; `bodyTid == targetOwnerTid`; exact request/response hex; `peer=eof`
  (the target carrier remains alive and serving).
- D: `serve=ok`; `bodyBodies=1`; `doneCount=2`; `failCount=1`; `peer=eof`; the first done is the accepted
  terminal (first-wins is shown by `serve=ok`, one peer EOF and no duplicate terminal, close or settlement).

No cancellation assertion is made: the route exposes no body cancel handle and never cancels an admitted
body; stop drains admitted bodies (RR6).

**Why.** Body failure or a pre-terminal raw throw must close once and report the original error; a raw throw
after the terminal must be reported once without killing the target carrier or overwriting the first-wins
terminal; later completions must be ignored.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — the route and typed result
are absent under any name; compile/search probes are zero. Detector controls: existing MD3 close-on-exit/failure
precedence, `serveSingleOwner` terminal behavior, and `CompletionOf` compile/grep presence are green on base.

## RR8 — documentation, limits and PERFORMANCE placement check (focused static)

**Actor.** The CLI running `tests/rehomed-serve-contract.sh RR8`, a pure text/selector mode (no Lean build,
run, client or clock).

**Boundary.** Text detectors over `docs/interface.md`, `docs/design/04-pinning.md`, `docs/PERFORMANCE.md`,
`AGENTS.md`, `README.md`, `tests/rehomed-serve-contract.md`/`.sh`, and existing fixture selector files; the
focused pin commands `EN1`, `MD7`, `CIG4`, `DM6`, `SCOPE`/`EVIDENCE`/`INJECT-EVIDENCE` and `EA1` are run
separately as their own checks.

**Given.** The final documentation revision carrying the new public entries, narrative and measurement
section.

**When.** Run `tests/rehomed-serve-contract.sh RR8` (static text/selector only); it extracts the awaitability
table rows and narrative passages, checks the design and performance pages, checks the fixture selectors and
its own refusal of an unknown selector, and checks the existing controls in the same run.

**Then.**
- `docs/interface.md` `serveRehomed` narrative paragraphs state: fixed preflight order and typed refusal
  classes and the acceptor precondition (`withCarrierLoop` loop, owner-tid check, same-thread other/released
  loop outside the contract); worker-0 acceptor reservation; non-empty unique started target workers `>= 1`;
  target-owner pre-check and handle mismatch mapping `.foreignWorker`/`.stoppedLane`/`.failed` with close-once;
  a target-owner home-lane pump that promptly applies a rehomed terminal close submission so peer EOF does
  not wait for another connection, wake, stop or loop teardown;
  multi-target round-robin by accepted ordinal (stop-retired connections consume no ordinal); direct
  `directViewPlan` before publication and the existing direct-view `setDelivery` refusal; stop-safe route
  publication, general fallback and existing MD limits; inline body shape `Conn → CompletionOf IO.Error Unit →
  IO Unit` and the async-handler limit; post-terminal raw throw caught and reported once without target-carrier
  death; no body cancellation; worker-0 owner-poll session no-loss; the target-carrier-alive limit; and no
  throughput guarantee.
- `docs/design/04-pinning.md` carries the design narrative equivalents (placement/wake, rehome round-robin,
  preflight, worker-0 acceptor, inline body, direct/fallback publication, terminal/throw, the target-owner
  home-lane close pump applying a terminal close submission promptly so peer EOF does not wait for another
  connection, wake, stop or loop teardown, and limits).
- `AGENTS.md` names `rehomed-serve-contract`, the RR selectors and the no-clock/loopback test decision.
- `README.md` is unchanged outside the single exact historical 0.29.0 changelog bullet line (`README.md`
  line 354 on the current tree, base `edc92e5` line 353), which must occur exactly once and is excluded
  by exact full-line equality before the forbidden-token regex runs (the forbidden-token regex is
  unchanged): no other line carries `L293`, `serveRehomed`, `RehomedServeFailure`, `Spawn.spawnOn` or
  `chosen-worker`.
- `docs/PERFORMANCE.md` has exactly 22 `^## [0-9]+\. ` numbered headings in numeric order 1..22 with no
  numbered heading after §22; the exact `## A255:` heading occurs once before the exact
  `## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)`
  heading, and the exact `## 22. Wake handshake, event-ready loop iteration and write-request allocation
  (measured on 02b4c9c against 0ced2e6)` heading occurs once after §21 as the last top-level `## ` heading;
  one unnumbered heading matching
  `^## .*L293` appears after the §20/P280 content and before `## A255:`; its
  section (extracted from the L293 heading line through the line before `## A255:`, so a measured commit or
  limits statement in the heading line itself counts) names a measured commit (hex ≥ 7 chars adjacent to
  `measured on`/`measured against` or equivalent) and limits. Existing §15–§20/P280/A255 presence and order
  are detected here; their prefix content pins remain with EA1/EVIDENCE/INJECT-EVIDENCE.
- The issue #338 re-pin on 2026-12-30 adds the two `io` rows `LeanIn.Runtime.servePinnedListener` and `LeanIn.Net.Unix.servePinnedListener` and moves the awaitability table extraction to 10 class headings, 701 table lines, 681 parsed `LeanIn.*` rows and sha256 `2754ca43138afae9c2a2b74b1cc068535663e1f64e97c4144dee2ae18b16be4f`, superseding the issue #337 699-line / 679-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` value below as history; the 21 machine-direct rows and 82-row refusal table/hash `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719` are unchanged.
- The issue #337 re-pin on 2026-12-30 pins the awaitability region at 10 class headings, 699 table rows, 679 parsed `LeanIn.*` rows and sha256 `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed`. `docs/interface.md`'s awaitability table has exactly 10 class headings, 699 table lines and 679 parsed
  `LeanIn.*` rows (the additive `LeanIn.Net.Unix.peerCredentials` `machine-op` and `LeanIn.Net.Unix.pinnedPeerCredentials` `pinned` rows move the extraction to the 699-line / 679-row / `1c85d950a6be98e82c17ecb810c13a5ed4bafcf0fca2539a900938e3d73625ed` value with the 10 class headings unchanged), with exactly one row each for `LeanIn.Runtime.Spawn.spawnOn` = `task-op`,
  `LeanIn.Runtime.serveRehomed` = `io`, `LeanIn.Runtime.Carriers.homeWakeCounts` = `io` and
  `LeanIn.Runtime.wakeCarrierLoopIfRegistered` = `plumbing`; no row exists for `Carriers.loopFor?` or the
  internal `LeanIn.Sched.Executor` helpers. The Submitted cancel/drain lifecycle adds the three `LeanIn.Runtime.Submitted.cancel`/`.drain`/`.cancelAndDrain` `task-op` rows and the two Runtime plumbing rows `LeanIn.Runtime.inCarrierTeardown` and `LeanIn.Runtime.ownerLanePush`; the 0.32.0 issue #317 re-pin adds the two `LeanIn.Runtime.PinnedConn.readinessAsync` (`machine-op`) and `LeanIn.Runtime.PinnedConn.observeReadiness` (`pinned`) rows, moving from the withdrawn 681-line / 661-row / `1ec15d56dd178d71d7b9f3f45918928d45f565bfd683c1642c2d447e4fc811b1` value through the 686-line / 666-row / `9b2d26408da8423f65d14146822ffdd7528a8450d574701469f52aa61f780f28` S316 value and   the 683-line / 663-row / `0759e8a7c31ea6237844785002edb855615ea8b62f927bac73e0723c3afd9e16` issue #317 value to the 688-line / 668-row / `6b327388ce17a4f25cf81347e968b0bb229b97ffc573e88bf06c2e4bbcab1529` value, reconciled to the measured 697-line / 677-row / `d2aac02a7e4ec2073eaeb62ca55ab894c6ce4062bda37de35f0869535d9bc67b` extraction after the issue #311 cooperative blocking cancellation rows and the #334 `Pinned.local`/`Pinned.withLocal` pinned rows. The refusal table stays 82 rows with sha256
  `1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719`.
- Same-run affirmative controls: the same detectors find `LeanIn.Runtime.serveSingleOwner`,
  `### Awaitability table`, `## 9. Refusal messages`, `## 20.`, `## P280:`, `## A255:`, `## 21.` (exact),
  `## 22.` (exact), the existing MD limits phrase, selectors `PE1`/`MD1` and the refusal hash; every
  absence regex is first matched against a fixture-owned positive line/document before asserting absence,
  the README forbidden-token regex is shown matching a fixture-owned token line, the exact historical
  README line exclusion (0.29.0 and 0.30.0, each asserted once) is controlled against a one-character
  near-miss line, an accompanying forbidden line, a history-only README fixture that passes after
  exclusion and a history-plus-new-forbidden fixture that still fails, and the exact-line filtered
  README detector accepts a fixture containing only the exact historical line and rejects a fixture
  carrying that line plus a separate forbidden-token
  line, with the historical line asserted to occur exactly once in `README.md`;
  the combined A255/§21/§22 detector accepts a fixture-owned properly placed document and rejects
  later-heading, A255-after-§21 and §22-before-§21 near-misses;
  selector mode exposes `RR1`–`RR9` and an unknown selector exits 2; no timing or throughput assertion is a
  pass condition.
- Output: `rr8|status=ok|checks=<n>|controls=<n>|awaitabilityRows=<n>|awaitabilityLeanInRows=<n>|awaitabilityClasses=<n>|perfNumbered=<n>|a255BeforeSec21=<0|1>|sec21BeforeSec22=<0|1>|sec22Last=<0|1>|l293BeforeA255=<0|1>|refusalRows=<n>|refusalSha=<hex>`,
  or exit 1 with failure lines.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `focused alternative` — no behavior
scenario is selected because this is a documentation/static check with no pre-fix runtime behavior. The new
route/limit/row/heading text is absent at base (`git show 260dfda...:docs/interface.md | grep -c
'serveRehomed\|RehomedServeFailure\|Spawn.spawnOn\|homeWakeCounts'` = 0; the same for the design page and the
L293 PERFORMANCE heading), while the same detectors find the existing headings, rows, MD limits phrase, A255
heading and refusal hash, and base focused commands are green (or their target docs/markers absent as
expected). No staged cut or assertion red is required; the static check is run green on the final bytes.

## RR9 — multi-target round-robin placement across workers 1 and 2, with single-target control

**Actor.** A caller with an acceptor loop and a three-worker executor whose workers `1` and `2` have started
carriers; `l1 := Carriers.loopFor? c 1`, `l2 := Carriers.loopFor? c 2`; `serveRehomed e acceptor [(1, l1), (2,
l2)] hooks (Runtime.loopback 0) (some 4) announce body`; a deterministic Python client opens four connections
sequentially, each sending a tagged framed request and waiting for the exact reply and EOF before the next
connection. The control arm uses a fresh executor/loop with `targets = [(1, l1)]`, `count? = some 2` and two
sequential tagged connections.

**Boundary.** Public `serveRehomed`, `Carriers.loopFor?`/`loopObservations`, `Conn.acceptedLoopId?`, body
tids, request/reply/EOF bytes, and the loopback peer. No private ordinal or queue state.

**Given.** Three-worker executor with worker `0` reserved for the acceptor (no worker-0 carrier started);
workers `1` and `2` carriers started with their owner tids recorded; the body echoes the exact request bytes
and records per-tag `bodyTid`, `Conn.acceptedLoopId?`, request hex and response hex in a fixture mutex table;
the client connects sequentially after the announce file so accepted ordinals match client tag order (`tag0`
first through `tag3` last). The control arm restarts carriers for workers `1` and `2` on a fresh executor so
`w2Tid` is a distinct live owner tid, but targets only worker `1`.

**When.** The shell waits for the multi announce file, runs the four-connection sequential client, the caller
returns and records the per-tag observations and owner tids; the single-target arm does the same with two tags.

**Then.** Multi arm: `serve=ok`; `accepted=4`; `bodyBodies=4`; `w1Tid != w2Tid`; for tags `0` and `2`,
`tagTid == tagAccepted == w1Tid`; for tags `1` and `3`, `tagTid == tagAccepted == w2Tid`; no tag tid or
accepted loop equals `acceptorOwnerTid`; all four request/response hex and client reply/EOF bytes are exact;
each worker receives two bodies. Control arm: `serve=ok`; `accepted=2`; `bodyBodies=2`; both tag tids and
accepted loop ids equal `w1Tid`; neither equals `w2Tid` or `acceptorOwnerTid`; exact bytes/EOF. No
reordering or fairness claim is made beyond round-robin by accepted ordinal; the sequential client makes the
accepted ordinal order unambiguous.

**Why.** A non-empty ordered target list must distribute accepted connections round-robin across the chosen
started workers, with the body and its accepted-loop identity on the selected worker's owner lane, and the
list length/order must be honored rather than hardwired.

**Reachability at base `260dfda1988fcfa342b0ff178bab494389675663`:** `new surface` — the multi-target route is
absent under any name; compile/search probes are zero. Detector controls: existing `serveShared`,
`serveSingleOwner` multi-connection loopback controls (`MD1`/`MD3` or `serveSingleOwner` loopback) and
`tests/rehome.sh RH21` are green on base; `Carriers.loopObservations` and `Conn.acceptedLoopId?` compile and
are present in base source.
