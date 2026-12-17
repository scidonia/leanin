# The accepted connection: `PinnedConn`

A downstream Lean server engine hands `Runtime.serveGroupCarriers` a handler of type `PinnedConn → Pinned Unit`, and the route runs that handler once for each connection its accepting loop admits. This page states what such a handler may rely on at the accepted side: that the connection stays on the carrier that accepted it, that the peer's bytes and the handler's bytes cross unchanged, that a clean peer half-close reads as end of stream rather than as an error, that a connection the handler has explicitly closed refuses a send with a typed error, that a finalizer registered with `Pinned.finally` runs exactly once, and that a shared crossing awaited with `Pinned.awaitShared` resumes the pinned continuation on the connection's recorded owner.

The connection and stream claims above are each observed by one scenario in [`tests/pinned-conn-contract.md`](../tests/pinned-conn-contract.md), driven by [`tests/pinned-conn-contract.sh`](../tests/pinned-conn-contract.sh) against the public route. The cancellation and owner-await boundary below is exercised by [`tests/pinned-cross-executor-cancel-contract.md`](../tests/pinned-cross-executor-cancel-contract.md) and [`tests/pinned-cross-executor-cancel-contract.sh`](../tests/pinned-cross-executor-cancel-contract.sh). These pages record their scenario evidence and fixture shapes; this page states the contract a consumer reads. The `PinnedConn` and `Pinned` declarations discussed here are in [`LeanIn/Runtime/Net.lean`](../LeanIn/Runtime/Net.lean).

The group route is the accepted side's pinned default; an ordinary/exclusive connection reaches the same `PinnedConn → Pinned Unit` handler type through `Runtime.Conn.servePinned` — an accepted `Conn`, or an unpinned child-process stdio end promoted before its first I/O ([Net:2977–3010](../LeanIn/Runtime/Net.lean#L2977-L3010)). The wrapper verifies the connection's current owner before installing that owner's pinned delivery route: this is the accepting carrier before a move, and the target carrier after `Conn.rehome` of a TCP connection ([Net:2898–2975](../LeanIn/Runtime/Net.lean#L2898-L2975)). A pipe or Unix-domain connection is refused by `Conn.rehome` with the typed refusal `Io.rehome: a pipe or Unix-domain connection has no TCP handle to move`, so for path listeners the promotion route is `Conn.servePinned` from the accepting carrier without a move. It refuses foreign steps, a continuation resumed on a carrier other than the current owner, and a connection constructed on a pinned owner route before body entry or socket work; an already-served connection is refused at route publication ([Net:2898–2975](../LeanIn/Runtime/Net.lean#L2898-L2975)). The PA scenarios exercise the ordinary, unmoved opt-in; `Runtime.Conn.pinsOwner?` reports only the construction-time marker ([Io:9370–9372](../LeanIn/Runtime/Io.lean#L9370-L9372), [pin-accept](../tests/pin-accept.md)).

`tests/pin-accept.md` measures that opt-in: PA1 reads the body entry and the receive and send completions against the accepting thread, PA2 and PA3 read the foreign-worker, shared-root-resume and foreign-executor refusals, PA4 reads the second-serve refusal, and PA5 reads the refusal of a connection the group route constructed ([pin-accept:52–172](../tests/pin-accept.md#L52-L172)). The byte, half-close, typed-send-refusal, finalizer and owner-await claims below remain the group route's scenarios; this page does not state them for the ordinary opt-in.

## The handler and its token

`PinnedConn` is an opaque token: it has no public constructor or eliminator, so a handler holds one and reaches the socket only through the pinned operations this file defines. A handler is a `Pinned` computation, not a raw `IO` one; the failure channel it carries is `IO.Error`, and `Pinned.handle` is the pinned computation's `tryCatch`, which lets a handler catch an operation's failure inside the body (SC4, SC5). The connection's owner-lane delivery route is the public `PinnedConn.route` accessor returning a `PinnedConnRoute`: its `run` places a `PinnedConn`-carried body on the connection owner lane with the fired owner-lane context bound, and its helpers deliver a compiled `PinnedConn`-carried machine's resumed caller effects on that lane ([interface:842](interface.md#L842), [`docs/async-guide.md:116`](async-guide.md#L116), [`tests/machine-await-contract.md`](../tests/machine-await-contract.md) MA1–MA11).

The body's operations that this contract covers are `recv`, `send`, `close`, `peerAddr`, `acceptedLoopId?` and the callback registration `awaitLeaf`. Their public docstrings in `Net.lean` state the declaration shapes and what each operation does; the sections below state only what the accepted-connection scenarios observe with them. The pinned connection's other receive operations are `recv?` — the stop-raced receive settled against the owner executor's close ([Net:1241–1302](../LeanIn/Runtime/Net.lean#L1241-L1302)) — `recvWith?` (the controlled machine-awaitable receive described in [The controlled, machine-awaitable receive](#the-controlled-machine-awaitable-receive-pinnedconnrecvwith)), `recvTimeout`, `recvOnDeliverRoute`, `recvTimeoutAfterSubmit` and `recvOnRegistered`; `Net.lean` states their shapes and guarantees, [`tests/tcp-client-contract.md`](../tests/tcp-client-contract.md) observes `recv?` in PRS1, and [`tests/raw-vm-multi-carrier-contract.md`](../tests/raw-vm-multi-carrier-contract.md) observes `recvOnDeliverRoute`, `recvTimeoutAfterSubmit` and `recvOnRegistered` in RV2–RV4.

## The group handler runs on the accepting loop

The group route's connection belongs to the loop that accepted it. That is the group route's guarantee: `PinnedConn` is opaque and `Conn.rehome` accepts a `Conn`, so a group handler has no path to move its connection. An ordinary accepted TCP `Conn` is a different handle and may be rehomed before `Conn.servePinned`; after a move, `Conn.acceptedLoopId?` names the target loop and `servePinned` must run on that target's owner carrier. A spawn-created stdio end has no rehome path (it is not TCP-backed) and is promoted where it was created ([Net:119–121](../LeanIn/Runtime/Net.lean#L119-L121), [Net:146–148](../LeanIn/Runtime/Net.lean#L146-L148), [Net:1995–2009](../LeanIn/Runtime/Net.lean#L2086-L2100), [Io:7275–7276](../LeanIn/Runtime/Io.lean#L7328-L7329)). A pipe or Unix-domain connection is refused by `Conn.rehome` with the typed refusal `Io.rehome: a pipe or Unix-domain connection has no TCP handle to move`, so for path listeners the promotion route is `Conn.servePinned` from the accepting carrier without a move, and the single-listener pinned serve `Runtime.servePinnedJoin`/`Unix.servePinned` installs that carrier's route in one entry. `Runtime.PinnedConn.acceptedLoopId?` reports the accepting loop's own identity—a thread identity, not a worker index—and it is read-only and pinned. In the single-carrier route that SC1 drives, the route accepts the connection on worker 0's loop, the handler reads `acceptedLoopId?`, and then separately records `IO.getTID` inside a public `PinnedConn.awaitLeaf` registration. The two thread identities are therefore distinct observations rather than one reading compared with itself.

SC1 asserts that both identities are present, that the registration completes with a value, and that

- `acceptedLoopId?` is the thread that runs the handler, and
- that thread is the first carrier's recorded thread.

So in the tested route the accepting loop is the handler's owner. A handler's socket, child and cancellation work is owner-bound; the accepted connection's owner must be the loop that admitted it or that work would start on the wrong carrier.

SC1 measures the one-carrier route: it establishes the identity for the connection worker 0 accepted there, not an identity rule for every connection a multi-carrier fan-out can produce.

## Owner-only operations

Connection-bound operations are owner-only. On the owner, `peerAddr` returns the peer's address when the shim can report it. SC6 makes that call on the owner as its affirmative control: it returns `some` address, and the recorded address is the loopback peer's `127.0.0.1:<port>`.

SC6 then crosses the pinned step to worker 1 by constructing it as a public `Runtime.Shared.ofEAsync` over a `LeanIn.Task.EAsync.ofAsync`, placing it on worker 1's pinned lane with the public `Sched.Executor.pushPinnedRaw`, and marking its resumption with a gate; the handler joins it with the public `Runtime.Pinned.awaitShared`. The shared value resolves on worker 1, and `Pinned.awaitShared` hands the pinned continuation to the connection owner's pinned lane — the connection's foreign-safe enqueue, carrying the waiting step's token and ambient context, so a cancelled waiter's continuation is skipped before it runs. The staged identities are owner worker 0, crossing worker 1 and continuation worker 0, so the continuation's resumption on the owner is observed on a genuinely different carrier rather than inferred from a routing label. That continuation then calls `PinnedConn.peerAddr` and receives the loopback peer's address, the same address the owner-side control returned.

The source still gives every connection-bound operation the same owner check before it touches the socket. That guard stays private to the pinned route: it is an invariant the route maintains, not a public refusal operation, and SC6 makes no such claim. The scenario's record carries no separate refusal field; what the contract establishes at the public boundary is the owner-route lift above.

## A non-owner carrier requests cancellation through `Pinned.cancelShared`

`Pinned.cancel` is owner-only: the caller must be on both the pinned task's executor and its owner worker. A foreign executor's worker `0` is refused even when the target owner is also worker `0`. The public crossing `Pinned.cancelShared (t : PinnedTask α) (e : IO.Error) : Shared (Except IO.Error Unit)` is the request a non-owner carrier of the same executor makes instead. CS1 in [`tests/cancel-shared-owner-contract.md`](../tests/cancel-shared-owner-contract.md) drives it through the public route: the worker-0 handler spawns one `Pinned.sleep` child on a clock that never fires and parks in `PinnedConn.awaitLeaf`; the worker-1 handler invokes one `cancelShared` on that pending handle, rejoins the shared computation with `Pinned.awaitShared` to read the detached child's outcome.

For that call the request is enqueued as an action on the target task owner's pinned lane, so the owner's carrier takes and runs the cancellation; the requester writes no owner-local state. `.ok ()` means the request was admitted and enqueued, not that the target has settled. The target task then terminates with the supplied cancellation error. CS1 binds the enqueue to the owner's lane with `Snapshot.pinnedTaken` read before the request and after the detached outcome: exactly one item was taken from the target owner's pinned lane, and the child's outcome is `.error`.

CS1 covers one request from a non-owner carrier of the same executor against a pending target. PCX1 and PCX2 in [`tests/pinned-cross-executor-cancel-contract.md`](../tests/pinned-cross-executor-cancel-contract.md) extend that public surface across two one-carrier executors whose workers are both `0`. PCX1 shows that a foreign `Pinned.cancel` on a completed child is refused while a cross-executor `cancelShared` on a pending child is admitted: the target owner takes one pinned-lane item and records one `pinnedBroadcasts` increment, and the detached child settles with the supplied error. A second pending target binds exact-once behavior: its finalizer runs once and its detached settlement is observed once; a duplicate terminal request is `.ok` without another queued item. After the target route returns and its carrier has stopped, a stale shared request is `.error` and enqueues nothing.

PCX2 covers a foreign `cancelShared` when exactly one target-owner `Pinned.await` waiter is registered: the continuation runs on the target owner's carrier thread and the owner records one foreign wake before a separate recovery connection is used.

PCX3 covers the ordinary `Pinned.await` boundary itself. `Pinned.await` admits only a step on the child's executor that is also both the connection and child owner worker; a same-number caller on another executor is refused through the pinned error channel even when the target owner worker is also `0`. The scenario drives two one-carrier executors whose workers are both `0`: the owner's own `Pinned.await` on a completed child returns its value, and the foreign worker-0 `Pinned.await` is refused as a `userError`. A foreign direct `Pinned.await` is not a supported route; only an admitted owner await's pending continuation is delivered, and PCX2 remains the one-waiter shape that measures that delivery.

Together PCX1 and PCX2 establish cross-executor cancellation for a detached requester and for exactly one owner-side `Pinned.await` waiter; PCX3 pins the direct-await admission those cases rely on. This page makes no guarantee for multiple owner-side waiters or arbitrary concurrent `Pinned.await` and `cancelShared`. The owner-only default and CS1's same-executor non-owner route remain unchanged.

## Bytes cross unchanged, and the peer's read ends with EOF in the completed run

SC2 drives one accepted connection with a same-host loopback client as the peer. The peer sends a fixed byte sequence; the handler's `recv` returns exactly those bytes. The handler sends a fixed reply; the peer receives exactly those bytes. Each relation binds the handler's record to the peer's own record — the hex byte field and its decimal length on both sides — rather than comparing a value either side chose.

After the reply, the handler calls the public `PinnedConn.close`, records that the close step ran, and returns; the route completes. In that run the peer's read ends with `eof=1`; SC2 asserts the two byte relations and `eof=1`, and treats `closed=1` as the staging condition that the handler ran the explicit close. This contract attributes the peer's EOF to neither the handler's explicit `PinnedConn.close` nor the route's close, and claims no ordering between the peer's EOF and the earlier close. The explicit close's observable evidence in this contract is SC4's typed `send` refusal.

The byte claims are about the fixed payloads SC2 sends and receives. They do not assert a framing rule, a message boundary, or that one `recv` returns a whole stream.

## A clean peer half-close is `none`, not an error

SC3 has the peer send a fixed payload and half-close its write side. The handler records its first `recv`, then calls `recv` again. The first read carries exactly the peer's payload and length — the affirmative control that the channel delivered data before the end of stream was observed — and the second result is `none`.

SC3 distinguishes `none` from a typed failure and from a buffer outcome: a second read (even a zero-length one) or an error fails the scenario. The public `recv` docstring states the same reading: `none` is end of stream, which is not a failure.

## A send after an explicit close is a typed error

SC4's handler runs on the connection's owner, calls the public `PinnedConn.close`, records that the close step ran, and then calls the public `PinnedConn.send`. It catches the send's `IO.Error` locally with `Pinned.handle` rather than letting it escape the handler.

The record shows that the handler's own step ran and that the close ran, and the caught result is `IO.Error.userError` — not a value. The error message is a diagnostic only and is not asserted; a consumer should not match on its text. The route's outer group result is recorded as observed and is not part of SC4's assertion, so this contract makes no claim that a handler's caught error reaches the route's result.

## A successful body's finalizer runs exactly once, and its failure is the handler's typed error

SC5 wraps a successful handler body in the public `Pinned.finally`. The finalizer increments a test-owned counter and then raises a fixed `IO.Error.userError`; the handler catches the composed computation's result locally with `Pinned.handle`.

The record shows that the handler's own step ran, that the finalizer's counter is exactly one, and that the caught result is `IO.Error.userError` — not a value. The finalizer ran once for the body that succeeded, and its failure reached the handler as the typed error it raised. The message is a diagnostic only and is not asserted. As in SC4, the route's outer group result is recorded as observed only; this page makes no claim that the finalizer's error propagates to the route.

**Refusal voices.** Refusals on the accepted-connection and pinned routes follow the three-clause refusal-message contract — attempted operation or action, missing capability or shape, and supported alternative — pinned against recorded old voices in [`tests/refusal-message-contract.md`](../tests/refusal-message-contract.md) (RM1–RM6) and listed completely in [`docs/interface.md`](interface.md) §9 (MT01–MT48). `Conn.servePinned` installation refusals are MT33a–MT33g (for example a connection constructed on a pinned owner route is routed through its existing serving route, and a connection already carrying a delivery route is served once on its current owner route); owner-guard refusals on pinned connection operations are MT27–MT32 (run the operation on the connection's owner lane, and use `Pinned.cancelShared` for cross-carrier cancellation); a strict `Pinned.placeOn` refusal is MT22 (alternative `PlacementPolicy.rerouteShared` or place while pinned work is admitted); `Pinned.finally`'s refused delivery is MT23; `Pinned.cancelShared` refusals are MT24/MT25; and the `Pinned` closed settlement is MT26. The deliberate bounded-route waits keep their semantics with `Home.tryOffer` and `Runtime.serveGroupCarriers` / `Runtime.serveGroupCarriersShared` with `count? = some n` as the non-waiting alternatives. SC4's send-after-close message remains a diagnostic only and is not a stable-voice contract.

## Limits

- The evidence is public-boundary and same-host: one accepted connection at a time, a real loopback TCP peer, and no remote peer, live clock, timing assertion, or ordering between threads. A scenario waits for the record it parses.
- A handler failure travels as the pinned computation's `Except IO.Error` outcome. A raw handler exception exiting a carrier in either group route returns in that route's existing inner `.error` after the group listeners are aborted and closed before carrier-loop shutdown; other raw `IO` exceptions remain unsupported. Calling `Runtime.serveGroupCarriers` on an executor that already has carriers remains unsupported; this page does not establish that case.
- SC2 observes the peer's read ending with `eof=1` in the run where the handler returned and the route completed. This page attributes that EOF to neither the handler's explicit `PinnedConn.close` nor the route's close and claims no ordering between that close and the peer's EOF; the explicit close's observable evidence is SC4's typed `send` refusal.
- The route's outer group result is reported only as observed in SC4 and SC5. This page does not state that a handler error, a finalizer error, or a caught operation failure propagates to it.
- Finalizer behavior for a cancelled child is not part of this page; it is pinned by [`tests/cancel-finalizer-contract.md`](../tests/cancel-finalizer-contract.md) CF1/CF2 — the finalizer runs exactly once on the connection's owner, and the handle settles only after that counted cleanup.
- `acceptedLoopId?` is a thread identity, not a worker index. The worker identity SC6 records is computed by equality against the executor's worker-ordered recorded thread ids; it is not the thread id used as an index.
- `PinnedConn.recvWith?` makes one read per call with no hidden retry or accumulation; withdrawing its Lean registration retires its timer or stall slot and makes completion inert, but cannot recall an already accepted native read, whose later completion is consumed into a discarded outcome.
- This page says nothing about HTTP, TLS, or any other protocol layer.

## Running the evidence

In a clean checkout, resolve the local packages and build the executable the fixture links against once:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/pinned-conn-contract.sh SC1
```

Substitute `SC2`, `SC3`, `SC4`, `SC5` or `SC6` for `SC1`. The fixture builds `controls`, compiles a temporary caller against the tree, and links it with the socket shim; a missing `.lake/packages`, an absent manifest, a failed build, compile or link, a caller or client that does not run, a watchdog expiry, or an absent, repeated or malformed record is a setup error and exits 2. A record whose asserted relation does not hold is the scenario's own assertion and exits 1. Exit 0 means the selected scenario's record holds, against the tree the scenario sits in.

## The controlled, machine-awaitable receive (PinnedConn.recvWith?)

`PinnedConn.recvWith?` is the controlled pinned receive with a machine-op surface beside the pinned-monad receives:

```lean
PinnedConn.recvWith? (pc : PinnedConn) (clock : Clock)
    (controls : PinnedRecvControls := {}) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))
```

Its signature and controls are in `LeanIn/Runtime/Net.lean` ([Net:1196–1204](../LeanIn/Runtime/Net.lean#L1196-L1204) for `PinnedRecvControls`, [Net:1343–1368](../LeanIn/Runtime/Net.lean#L1343-L1368) for the declaration and its contract). **Awaitability:** machine-op — inside a compiled machine whose carried parameter is `PinnedConn`, `await (LeanIn.Async.awaitOp push (PinnedConn.recvWith? pc clock controls))` lowers through `(PinnedConn.route c).awaitOp` with no compiler or classifier change ([Net:1953–1990](../LeanIn/Runtime/Net.lean#L1953-L1990)); a direct or monadic caller awaits the same operation through `Machine.awaitOp push` or `Task.Async.await`. It has no `Awaitable` instance of its own.

`controls : PinnedRecvControls` carries `size : UInt64` (default 65536), an optional per-call `deadline : Option Std.Time.Millisecond.Offset`, and an optional caller-owned `stop : Option (Task.Task Unit)`. `deadline = none` arms no timer; with a deadline the supplied `clock` selects the swept stall branch (`clock.swept`, using `Io.recvStallWithdrawable`'s stall bound, [Io:8025](../LeanIn/Runtime/Io.lean#L8025)) or the scheduled branch (`Io.recvTimeoutWithdrawable` with `clock.scheduleCancel`, [Io:8247](../LeanIn/Runtime/Io.lean#L8247)). The stop arm observes both the stop token through `Task.Cancel.watch` and the stop cell through `Join.onReady`, under a private arm token.

The result is Option-shaped directly: `some (some bytes)` is data, including a short read — one read per call, with no hidden retry or accumulation; `some none` is clean end of stream; outer `none` is per-call deadline or stall expiry; `.error .cancelled` is the caller stop arm firing; `.error .closed` is the connection owner's close, arbitrated through the connection's `onStopItem`/`commitStop` close registration; and `.error (.io ...)` is a raw read or loop failure with its carrier description, or a foreign/absent-lane refusal before any socket submission.

Settlement is single and committed on the connection owner lane. Cleanup withdraws the accepted Lean read registration, retires the timer or stall slot, detaches both stop observers (leaving `Join.waiterCount stop.cell = 0`), and commits through the owner-close arbitration; a refused commit means the owner close already owns the closed settlement. **Limit:** withdrawing the Lean registration makes this operation's completion inert and retires its timer or stall slot, but an already accepted native libuv read cannot be recalled; a later native completion is consumed into a discarded outcome.

`PinnedConn.recv?` is the contrasting pinned-monad receive: it returns `Pinned (Option (Option ByteArray))` on the pinned `IO.Error` channel and its only stop is the owner executor's close ([Net:1241–1302](../LeanIn/Runtime/Net.lean#L1241-L1302)). `recvWith?` adds the per-call deadline and caller-owned stop and the typed `LeanIn.Net.Error` machine-op path. The interface, authoring and machine-spec statements are in [docs/interface.md](interface.md#machine-op), [docs/async-guide.md](async-guide.md#awaiting-an-operation-from-another-package) and [docs/design/12-machine-spec.md](design/12-machine-spec.md#the-await-story-context-independence-and-delivery); the public-boundary evidence is [`tests/pinned-recv-contract.md`](../tests/pinned-recv-contract.md) PR-a–PR-g.
