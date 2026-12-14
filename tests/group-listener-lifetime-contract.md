# The group carrier wait-failure contract

The public group routes start carriers whose accept loops run a consumer-supplied handler or body. A carrier can leave without recording a served-program result in two ways these scenarios pin: a handler raises a raw `IO.Error` instead of returning a pinned or shared outcome, or the executor is stopped while the accept loop is parked. Both exits must reach the route's own result the same way: the call returns the `(Carriers, Except IO.Error Unit)` pair it already returns, with the failure in the pair's inner `.error`, rather than throwing out of carrier wait/join. On a raw exit the whole listener group is aborted and closed before the carrier loop is released.

The boundary is a temporary native caller compiled against this checkout's library, the shape `tests/pinned-conn-contract.sh` and `tests/pinned-lane-contract.sh` already use. The caller starts one public group entry on a fresh one-worker executor (`p = 1`, `count? = some 1`, `forceHandoff = true`, an ephemeral `Runtime.loopback 0` address) on its own task and publishes the bound address from the route's `announce` callback through a one-shot `Std.Mutex`/`Std.Condvar` event. The raw-exit scenarios then admit their handler through one local loopback client connection; the no-result scenarios connect no client at all and stop the executor through public `Sched.Executor.stop` once the route has announced. Only public operations are used: `Runtime.serveGroupCarriers`, `Runtime.serveGroupCarriersShared`, `Runtime.Hooks.new`, `Runtime.loopback`, `Runtime.PinnedConn.awaitLeaf`, `Runtime.Shared.ofEAsync`, `LeanIn.Task.EAsync.ofAsync`, `LeanIn.Task.Async.ofIO`, `Sched.Executor.newMetered`, `Sched.Executor.stop`, and `IO.asTask`/`IO.wait`. No production behavior is changed to make a record appear, and the local loopback client is the only peer: no remote service, model or live clock.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/group-listener-lifetime-contract.sh F5G1
nix develop -c bash tests/group-listener-lifetime-contract.sh F5G2
nix develop -c bash tests/group-listener-lifetime-contract.sh F5G3
nix develop -c bash tests/group-listener-lifetime-contract.sh F5G4
```

Exit status: `0` the selected scenario's `Then` holds; `1` the selected scenario's own `Then` does not hold — in the no-result scenarios F5G3/F5G4, a caller that dies before printing its `gl|scenario=` record (as on the recorded teardown panic) fails the scenario's own `Then`, which reads that record; `2` a setup error before the assertion (the controls executable did not build, the caller did not compile or link, a raw-exit caller or a caller that exited `0` left no complete record, the route published no address for the caller to act on, the handler marker is absent, the observed outer error is not the raw-exit scenario's own sentinel, or the caller did not finish within the watchdog). A watchdog expiry is a setup error, never evidence.

## Records

`gl` records are `|`-separated. `gl|ready=127.0.0.1:<port>` names the address the route bound. In the no-result scenarios the caller waits on the same one-shot event that produces this line before it stops the executor, so the record also shows the announcement it acted on. One `gl|scenario=` record follows route-task completion, and the shell detector reads every asserted field from that one record.

```
gl|scenario=F5G1|handlerReached=<0|1>|outer=returned|carriers=<n>|inner=ok
gl|scenario=F5G1|handlerReached=<0|1>|outer=returned|carriers=<n>|inner=error|innerText=<text>
gl|scenario=F5G1|handlerReached=<0|1>|outer=raised|errorText=<text>
gl|scenario=F5G3|outer=returned|carriers=<n>|inner=ok
gl|scenario=F5G3|outer=returned|carriers=<n>|inner=error|innerText=<text>
gl|scenario=F5G3|outer=raised|errorText=<text>
```

`handlerReached` is `1` when the raw-exit handler's registration ran; the no-result records carry no such field, because no handler runs. `outer` is `returned` when the route task returned a value and `raised` when `IO.wait` raised instead. `carriers` and `inner` are read from the returned pair's own fields, and `innerText` is the message of its inner `IO.Error`; a record with `outer=raised` carries neither, because there is no returned pair to read. `errorText` is the message of the raised `IO.Error`. `innerText` is recorded for observation only: none of these scenarios asserts that the returned error is the handler's, because cleanup or teardown may replace it. The raw sentinels are `F5G1_RAW_EXIT` and `F5G2_RAW_EXIT`, distinct per scenario so one scenario's exit can never be read as the other's; they are the stimulus the handler raises, and a raised outer error carrying a different message means the raw exit was not the one observed.

## F5G1 — the pinned public group route returns a raw handler exit in its existing pair

**Actor.** A downstream Lean server-engine consumer calling `Runtime.serveGroupCarriers`, with one same-host loopback TCP client.

**Boundary.** The public `Runtime.serveGroupCarriers` call, its consumer-supplied `PinnedConn → Pinned Unit` handler, and the client connection that admits that handler.

**Given.** A fresh one-worker executor; `p = 1`, `count? = some 1`, `forceHandoff = true`, and `Runtime.loopback 0`. The caller starts the public route on a separate task; the route's `announce` publishes the ephemeral address and signals a one-shot `Std.Mutex`/`Std.Condvar` readiness event. The handler reaches the public `PinnedConn.awaitLeaf`; its registration sets a mutex-protected `handlerReached` marker and immediately throws the raw `IO.Error` `F5G1_RAW_EXIT` without calling `resume`. The stimulus is not routed through `ownerIO`, `Pinned.fail`, or a callback that catches the error and turns it into a typed leaf result.

**When.** The loopback client connects once, and the caller observes completion of the public route task.

**Then.** `handlerReached` is `1`; the outer task result is a normal return containing `(carriers, outcome)`; `carriers.count` is `1`; and `outcome` is `.error _`. The caller pattern-matches the outer task result separately from the returned tuple and derives both the carrier count and the inner error from that tuple's fields. The identity of the returned error is not asserted: cleanup or teardown may replace the handler's own error before the pair is returned.

**Expected failure on the unfixed route.** Once the marker is set and the route's outer completion is the raw `F5G1_RAW_EXIT`, the exact-base route has raised instead of returning `(Carriers, Except.error ...)`, so F5G1's own `Then` fails on the missing returned pair: there is no carrier count and no inner `.error` to assert. A missing marker, a different outer error, a build or startup failure, or a watchdog expiry is a setup failure, not this failure.

**Fixed-route expectation.** The same call returns the existing pair with one carrier and an inner `.error`, and the same `Then` passes.

**Why.** A consumer that starts a group route reads the route's failure from the result it already returns; a handler that exits raw must not turn that reading into an uncatchable throw at a boundary the consumer cannot answer.

## F5G2 — the shared public group route returns a raw handler exit in its existing pair

**Actor.** A downstream Lean server-engine consumer calling `Runtime.serveGroupCarriersShared`, with one same-host loopback TCP client.

**Boundary.** The public shared route call, its consumer-supplied `Conn → Shared (Except IO.Error Unit)` body, and the client connection that admits that body.

**Given.** The same fresh one-worker, one-connection loopback setup as F5G1. The body is `Shared.ofEAsync (Task.EAsync.ofAsync (Task.Async.ofIO act))`; `act` sets a separate mutex-protected `handlerReached` marker and immediately throws the raw `IO.Error` `F5G2_RAW_EXIT`, without returning an `Except.error` value. The caller records whether the outer task returned or raised, and inspects a carrier count and inner `Except` only for a returned pair.

**When.** The loopback client connects once, and the caller observes completion of the public route task.

**Then.** `handlerReached` is `1`; the outer task result is a normal return of `(carriers, outcome)`; `carriers.count` is `1`; and `outcome` is `.error _`. A raised outer error cannot satisfy the assertion, because the returned tuple and its inner `Except` are what it reads. The identity of the returned error is not asserted.

**Expected failure on the unfixed route.** Once the marker is set and the outer error is the raw `F5G2_RAW_EXIT`, the exact-base route has raised rather than returning the pair, so F5G2's own `Then` fails specifically on the missing returned tuple. A missing marker, a different outer error, a setup or build failure, or a watchdog expiry is a setup failure, not this failure.

**Fixed-route expectation.** The public call returns the existing pair with one carrier and an inner `.error`, and the same `Then` passes.

**Why.** The shared route is the explicit counterpart of the pinned one, and a shared body that exits raw must reach the same returned `.error` instead of ending the carrier and the caller's wait with a throw.

## F5G3 — the pinned route returns a no-result carrier failure in its existing pair

**Actor.** A downstream consumer calling public `Runtime.serveGroupCarriers`.

**Boundary.** The public route call, its `announce` callback, and the caller's public `Sched.Executor.stop` operation on the same executor.

**Given.** A fresh one-worker executor and the valid pinned-route setup of F5G1: `p = 1`, `count? = some 1`, `forceHandoff = true`, and `Runtime.loopback 0`. The `announce` callback publishes the ephemeral address and signals a one-shot `Std.Mutex`/`Std.Condvar`. No client connection is made and no handler stimulus is needed; the route's carrier sits parked in its accept loop.

**When.** After observing the readiness event, the caller invokes `e.stop` and observes completion of the public route task.

**Then.** The outer task result is a normal return of `(carriers, outcome)`; `carriers.count` is `1`; and `outcome` is `.error _`, parsed from the returned pair. No error message or error identity is asserted: the route reports that a carrier left without a recorded result, whatever error its cleanup produced.

**Expected failure on the unfixed route.** On exact base the caller dies on the teardown panic (`INTERNAL PANIC: PinnedCell: an owner push reached a destroyed cell`) before printing the `gl|scenario=F5G3|` record the `Then` reads, so F5G3's own `Then` fails: there is no returned pair to read a carrier count or an inner `.error` from. The fixture's assertion branch names the missing record, quotes the ready line and the panic, and exits `1` (recorded verbatim at base `d70aa71f1f3507cbbd90848af5bf00548165bc35`). A missing announcement, a build or startup failure, or a watchdog expiry is a setup failure, not this failure.

**Fixed-route expectation.** The route returns its existing pair with one carrier and an inner `.error`.

**Why.** A group whose carrier stops without completing the served program is still a failed run, and the consumer must read that from the result the route returns rather than from a throw.

## F5G4 — the shared route returns a no-result carrier failure in its existing pair

**Actor.** A downstream consumer calling public `Runtime.serveGroupCarriersShared`.

**Boundary.** The public shared route call, its `announce` callback, and the caller's public `Sched.Executor.stop` operation on the same executor.

**Given.** A fresh one-worker executor and the valid shared-route setup of F5G2. The `announce` callback signals readiness through a one-shot `Std.Mutex`/`Std.Condvar`. No client connection is made and no body stimulus is needed.

**When.** After observing the readiness event, the caller invokes `e.stop` and observes completion of the public route task.

**Then.** The outer task result is a normal return of `(carriers, outcome)`; `carriers.count` is `1`; and `outcome` is `.error _`, parsed from the returned pair. No error message or error identity is asserted.

**Expected failure on the unfixed route.** On exact base the caller dies on the teardown panic (`INTERNAL PANIC: PinnedCell: an owner push reached a destroyed cell`) before printing the `gl|scenario=F5G4|` record the `Then` reads, so F5G4's own `Then` fails: there is no returned pair to read a carrier count or an inner `.error` from. The fixture's assertion branch names the missing record, quotes the ready line and the panic, and exits `1` (recorded verbatim at base `d70aa71f1f3507cbbd90848af5bf00548165bc35`). A missing announcement, a build or startup failure, or a watchdog expiry is a setup failure, not this failure.

**Fixed-route expectation.** The route returns its existing pair with one carrier and an inner `.error`.

**Why.** The shared route must report a carrier that leaves without a result the same way the pinned route does: in the pair its consumer already receives.

## Limits

- None of these scenarios asserts that the listening socket is gone. Native loop teardown closes the listener on both trees, so an absent listener after the route returns is true before the change as well and is not evidence. They do not observe listener closure or ordering from outside.
- None of them asserts thread ids, carrier reuse or fallback, or any per-carrier retirement order. The whole group is closed before the carrier loop is released on a raw exit; the record does not attempt to observe that ordering.
- The returned error's identity is not asserted anywhere. A raw-exit scenario uses its sentinel only to classify the base run's raised error as the handler's own; its `Then` accepts any inner `.error`, because cleanup or teardown may replace the handler's own error. The no-result scenarios assert no message at all.
- These are group-route failures only. They do not claim general handler or body exception support: other raw `IO` exceptions escaping a handler remain outside what the route promises.
- No scenario drives a `c.stop` failure: public `Sched.Executor.stop` exposes no deterministic failure input, and no test hook is added to manufacture one. The route's catch around its carrier wait is inspected as the focused alternative for that branch.
- One carrier and at most one connection keep the setup deterministic; the scenarios do not exercise fanout, partial group closure, or more than one accepted connection.
