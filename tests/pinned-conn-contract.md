# The accepted `PinnedConn` server contract

A downstream Lean server engine hands `Runtime.serveGroupCarriers` a `PinnedConn → Pinned Unit` handler. This page pins what that handler may rely on at the accepted connection: the accepting loop is the handler's owner loop, bytes cross the connection exactly as the peer sent and received them, a connection the handler has explicitly closed refuses a send with a typed error, a clean peer half-close reads as `none` rather than as an error, an operation on the closed connection is refused with a typed error, an accepted-route finalizer's marker runs exactly once and its failure reaches the handler as a typed error, a shared crossing resumes the pinned continuation on the connection's owner, and a finalizer refused by a stopped owner lane runs inline on the registered owner lane during the stop drain, preserving the body's closed cause.

The actor in every scenario is a downstream Lean server-engine consumer supplying the handler. The boundary is the public `Runtime.serveGroupCarriers` route with a `PinnedConn → Pinned Unit` body and, where the scenario reads a peer, one same-host raw loopback client. The scenarios use only public operations: the group route, the public `PinnedConn` operations, `Pinned.handle`, and the public `Runtime.Shared.ofEAsync` over `LeanIn.Task.EAsync.ofAsync` that the SC6 cross places with `Sched.Executor.pushPinnedRaw` and awaits with `Pinned.awaitShared`. No scenario enters private queue state or a route table, changes production behavior to make a record appear, or reaches HTTP, TLS, H1, another protocol layer, a remote service or a live clock. The caller is a temporary native program linked against this tree's build output, the shape `tests/pinned-lane-contract.sh` already uses.

**Limits.** A handler failure travels as the pinned computation's `Except IO.Error` outcome. A raw handler exception exiting a carrier in either group route returns in its existing inner `.error` after group listeners are aborted and closed before carrier-loop shutdown; other raw `IO` exceptions remain unsupported. Calling `Runtime.serveGroupCarriers` on an executor that already has carriers remains unsupported; this contract does not establish that case. Thread `Runtime.PinnedConn.acceptedLoopId?` before the body's first operation; it is a thread identity, not a worker index. A worker index is computed only by **equality** against the metered executor's worker-ordered recorded thread ids (`metric0Tid` is worker 0's). The peer is a real local loopback TCP client, so no timing, ordering between threads, or clock reading is asserted: a scenario waits for the record it parses, and a caller or client that does not run, an absent or repeated record, or an incomplete record is a setup error rather than an assertion.

A handler that holds a pending submitted operation (for example `Submitted.start (PinnedConn.readEvent pc)`) cancels and drains it on the owner lane with `Submitted.cancel`/`drain`/`cancelAndDrain` before returning or closing the connection; losing select arms remain retained and are not auto-cancelled, and withdrawing the Lean registration never recalls an accepted native read (its late completion is inert, not lossless cancellation). The cancel/drain lifecycle is pinned by [`tests/submitted-cancel-contract.md`](submitted-cancel-contract.md) SCC1–SCC6.

## Records

`pc|ready=127.0.0.1:<port>` publishes the ephemeral loopback port. Each scenario prints one `pc|scenario=...` record; the route prints its own `pc|group=...` completion. Numeric fields are decimal, hex fields are lower-case hexadecimal, and a hex byte field is always paired with its decimal length.

```
pc|scenario=SC1|acceptedLoop=<tid>|handlerTid=<tid>|metric0Tid=<tid>|leaf=<value|error|abort>|done=1
pc|scenario=SC2|receivedHex=<hex>|receivedLen=<n>|sentHex=<hex>|sentLen=<n>|closed=<0|1>|done=1
pc|scenario=SC3|firstHex=<hex>|firstLen=<n>|second=<eof|read|error>|secondHex=<hex>|secondLen=<n>|done=1
pc|scenario=SC4|handlerRan=<0|1>|closed=<0|1>|sendAfterClose=<value|userError|other>|sendMessage=<text>|done=1
pc|scenario=SC5|handlerRan=<0|1>|finalizerCount=<n>|finalizeResult=<value|userError|other>|finalizeMessage=<text>|done=1
pc|scenario=SC6|ownerResult=<some|none>|ownerAddr=<host:port|none>|resumedAddr=<host:port|none>|ownerWorker=<w>|crossWorker=<w>|stepWorker=<w>|continuationWorker=<w|none>|done=1
pc|scenario=SC7|handlerRan=<0|1>|finalizerCount=<n>|finalizerTid=<tid|0>|ownerTid=<tid|none>|finalizeResult=<value|userError|other>|finalizeMessage=<text>|closedCausePreserved=<0|1>|done=1
pc|group=<ok|error>[|errorKind=<userError|other>|errorText=<payload>]
client|mode=<send|hold|halfclose>|sentHex=<hex>|sentLen=<n>|replyHex=<hex>|replyLen=<n>|eof=<0|1>
```

`acceptedLoop` is the accepting connection's recorded loop identity and `handlerTid` is read with `IO.getTID` inside the handler's `Runtime.PinnedConn.awaitLeaf` registration; `metric0Tid` is worker 0's recorded thread id from the metered executor. `receivedHex`/`receivedLen` are the bytes the handler read and `sentHex`/`sentLen` the bytes it sent; the client's `sentHex`/`replyHex` are what the peer itself printed, so each byte relation binds the handler's record to the peer's record rather than to a value either side chose. `closed` records that the handler ran `Runtime.PinnedConn.close`. `second` is the second `recv`'s outcome: `eof` for `none`, `read` for `some`, `error` for a typed failure. `handlerRan` records that the handler's own step executed before the route returned; `finalizerCount` is the test-owned counter a finalizer increments. `sendAfterClose` and `finalizeResult` are the constructors of the `IO.Error` the handler caught locally at that operation, and `sendMessage`/`finalizeMessage` are the payload of a `userError`; the messages are diagnostic. In SC7, `finalizerTid` is the finalizer's recorded thread and `ownerTid` is the handler's owner thread; `closedCausePreserved` is `1` only when `finalizeResult` is `userError` and `finalizeMessage` equals `Runtime.pinnedClosedMessage`. The separate `pc|group=` line is the route's own completion, recorded as observed.

## SC1 — the accepting loop is the handler's owner thread

**Actor.** A downstream Lean server-engine consumer supplying a pinned handler.

**Boundary.** The public one-carrier `Runtime.serveGroupCarriers` route, run on a metered executor; a local loopback client connects and holds.

**Given.** One carrier; the connection is accepted by worker 0's loop.

**When.** The route admits the connection and runs the handler, which reads `Runtime.PinnedConn.acceptedLoopId?` and then records `IO.getTID` inside a public `Runtime.PinnedConn.awaitLeaf` registration.

**Then.** The parsed record carries a present `acceptedLoop` and a present `handlerTid`, the registration completes with a value, and `acceptedLoop = handlerTid = metric0Tid`: the identity the connection recorded for its accepting loop is the thread that runs the handler, and that thread is the first carrier's recorded thread. The two thread identities are observed separately — one from the connection, one from the running step — so the comparison is not a restatement of a single reading.

**Why.** A handler's socket, child and cancellation work is owner-bound; the accepted connection's owner must be the loop that admitted it or those operations start work on the wrong carrier.

## SC2 — the peer's bytes cross unchanged

**Actor.** A downstream Lean server-engine consumer supplying a pinned handler.

**Boundary.** The public one-carrier `Runtime.serveGroupCarriers` route; a local loopback client is the peer.

**Given.** The peer sends a fixed byte sequence after it connects.

**When.** The accepted handler reads it, sends a fixed reply, calls the public `Runtime.PinnedConn.close` explicitly, and returns; the route completes after the body returns.

**Then.** `peerSent = handlerReceived` and `handlerSent = peerReceived`, each binding a hex byte field and its length across the handler's and the peer's own records; `closed = 1` records that the handler ran the explicit close; and the peer's read ends with `eof = 1` in the completed run — the route reported `group = ok` and the handler had returned before the record is asserted. The contract attributes that EOF to neither the handler's explicit `PinnedConn.close` nor the route's completion, uses it only as evidence that the peer read its side to the end, and claims no ordering between the peer's EOF and either of them; it asserts the two byte relations and `eof = 1`, and treats `closed = 1` as the staging precondition that the handler ran the explicit close. The explicit close's own observable effect is SC4's typed error on an operation after it.

**Why.** A server engine's byte-level transports must not alter the payloads they carry. The peer's end of stream is observed so that a completed run is pinned to a peer that read its side to the end, without crediting the explicit close or the route's completion with ending that read; the scenario says so explicitly instead of asserting an effect the fixture does not isolate.

## SC3 — a clean peer half-close is `none`, not an error

**Actor.** A downstream Lean server-engine consumer supplying a pinned handler.

**Boundary.** The public one-carrier `Runtime.serveGroupCarriers` route; a local loopback client is the peer.

**Given.** The peer sends a fixed payload and half-closes its write side.

**When.** The accepted handler records the payload from its first `Runtime.PinnedConn.recv` and then calls `recv` again.

**Then.** The first read carries exactly the peer's payload and length — the affirmative control that the channel delivered data before the close was observed — and the second result is `eof`. A second `read` (even of zero length) or an `error` fails, so the clean end of stream is distinct from both a typed failure and a buffer outcome.

**Why.** A server engine routes a clean peer close to its normal end-of-request path; reporting it as an error, or as an empty buffer that a read loop would retry, changes when a request is considered finished.

## SC4 — an operation after the connection's explicit close is refused with a typed error

**Actor.** A downstream Lean server-engine consumer supplying a pinned handler.

**Boundary.** The public one-carrier `Runtime.serveGroupCarriers` route; a local loopback client connects and holds.

**Given.** The accepted handler runs on the connection's owner.

**When.** The handler calls the public `Runtime.PinnedConn.close`, records that the close step ran, and then calls the public `Runtime.PinnedConn.send`; it catches the operation's `IO.Error` locally instead of letting it escape the handler.

**Then.** The handler's record shows `handlerRan = 1` and `closed = 1` (the handler's own step and its explicit close ran), and `sendAfterClose = userError`: the send after the close is an `IO.Error.userError`, not a value. The message is recorded as a diagnostic and is not asserted. The route's outer completion is recorded as observed only and is not part of this scenario's assertion.

**Why.** A body that closes the connection early must not have a later send reported as success: a write that cannot reach the peer is a failure the engine's own code needs to see, and it must arrive as the typed error the operation reports rather than as a value or a raw exception.

## SC5 — an accepted-route finalizer runs exactly once and its failure reaches the handler as a typed error

**Actor.** A downstream Lean server-engine consumer supplying a pinned handler.

**Boundary.** The public one-carrier `Runtime.serveGroupCarriers` route; a local loopback client connects and holds.

**Given.** The handler runs a successful body wrapped in the public `Pinned.finally`; the finalizer increments a test-owned counter and then raises a unique fixed `IO.Error.userError`. The handler catches the `finally`'s result locally.

**When.** The route admits the connection, runs the handler, runs the finalizer, and the handler records the outcome it caught.

**Then.** The parsed record shows `handlerRan = 1`, `finalizerCount = 1` — the finalizer ran exactly once for the body that succeeded — and `finalizeResult = userError`: the finalizer's failure is the typed error the handler caught, not a value. The message is recorded as a diagnostic and is not asserted. The route's outer completion is recorded as observed only and is not part of this scenario's assertion.

**Why.** A finalizer frees what the handler's body acquired; running it twice frees twice, and running it not at all leaks. Its failure belongs to the handler as far as the handler's own code is concerned, so the handler must receive it as the typed error it raised rather than as a swallowed value.

## SC6 — the shared crossing rejoins the connection's owner

**Actor.** A downstream Lean server-engine consumer supplying a pinned handler.

**Boundary.** The public two-carrier `Runtime.serveGroupCarriers` route. The handler crosses to worker 1 by building a public `Runtime.Shared.ofEAsync` over `LeanIn.Task.EAsync.ofAsync`, placing it on worker 1's pinned lane with the public `Sched.Executor.pushPinnedRaw` and awaiting it with `Pinned.awaitShared`, behind an in-memory gate that an owner-lane child signals. After the crossing it samples the continuation's worker with a public `PinnedConn.awaitLeaf` probe wrapped in `Pinned.handle`, then calls `Runtime.PinnedConn.peerAddr` from the resumed step under the same typed-error capture.

**Given.** The connection is owned by worker 0; the cross's resolver runs on worker 1, and the record names both workers and the continuation's own worker.

**When.** The handler first calls `Runtime.PinnedConn.peerAddr` on the owner (the affirmative control), then makes the gated cross, samples the continuation, and calls the same public operation on the resumed step.

**Then.** The owner call returns `some` peer address (`ownerAddr` is the loopback peer's address; the control shows the operation succeeds in this run), and the staged identities are `ownerWorker = 0`, `crossWorker = 1` and `stepWorker = 1`. The continuation after the crossing runs on the connection's owner — `continuationWorker = ownerWorker = 0` — and its own `peerAddr` returns that same loopback peer address (`resumedAddr = ownerAddr`). `continuationWorker = none` is the complete observation of an unfixed run in which the foreign step is refused before the probe registers, and it fails the owner relation rather than preventing the row.

**Why.** A shared crossing is a crossing, not a change of owner: the rest of the pinned computation must resume on the carrier that owns the connection, so its own connection-bound calls succeed there instead of being refused as foreign work. A continuation left on the resolver's worker would make every later owner-only socket operation refuse work the owner could have done.

## SC7 — a stopped owner lane runs the refused finalizer inline and preserves the closed cause

**Actor.** A downstream Lean server-engine consumer supplying a pinned handler.

**Boundary.** The public one-carrier `Runtime.serveGroupCarriers` route with the public `Sched.Executor.stop` called from an off-lane dedicated task; a local loopback client connects and holds.

**Given.** The handler runs on the connection's owner and wraps a body in the public `Pinned.finally`; the body calls the public `Runtime.PinnedConn.awaitLeaf` with a registration that signals an `armed` event and never resumes. An off-lane dedicated task waits for that event and calls `Sched.Executor.stop` on the executor.

**When.** The stop drain closes the awaited leaf's settlement with `Runtime.pinnedClosedMessage`, the handler's body throws that settlement, and the finalizer's first step is refused by the closed owner lane; the handler catches the `finally` outcome with the public `Pinned.handle` and records its constructor and message.

**Then.** The handler's record shows `handlerRan = 1` (the staging condition), `finalizerCount = 1` — the finalizer ran exactly once for the body whose awaited leaf closed — and `finalizerTid = ownerTid`: the finalizer ran on the connection's owner thread, separately recorded by the handler and by the finalizer. The finalizer itself succeeds: the caught outcome is the body's closed settlement, `finalizeResult = userError`, preserved because the cleanup is `.ok ()`, and `closedCausePreserved = 1` binds its message to exact equality with `Runtime.pinnedClosedMessage`; `finalizeMessage` is recorded as a diagnostic and is not asserted. `closedCausePreserved = 1` also establishes that the caught cause is the body's closed settlement rather than the owner-unavailable refusal (`pinnedFinallyRefusedMessage`), and it reaches the handler as the typed error `Pinned.handle` caught. The route's outer completion is recorded as observed only and is not part of this scenario's assertion.

**Why.** A stop drain closes the awaited work before the owner's lane stops admitting items; a finalizer that freezes at the refused first step leaks the cleanup and replaces the real closed cause with an owner-unavailable refusal. Running the refused finalizer inline on the registered owner lane lets it succeed and free what the body acquired exactly once, while the handler still sees the body's exact closed settlement.

**Base observation.** Without the inline owner-lane step, the same scenario reaches its handler and the stop drain closes the awaited leaf with `pinnedClosedMessage`, but the refused finalizer start reports `pinnedFinallyRefusedMessage`: the row has `handlerRan = 1`, `finalizerCount = 0`, `finalizerTid = 0`, `finalizeResult = userError`, `finalizeMessage = pinnedFinallyRefusedMessage` and `closedCausePreserved = 0`, and fails at the finalizer-count assertion with exit 1.

**Focused commands.** Build the fixture with `nix develop -c lake build controls`, then run `nix develop -c bash tests/pinned-conn-contract.sh SC7`. Exit 0 means the row above holds, exit 1 is the scenario's own Then failing, and exit 2 is a setup error.

## Command

In a clean checkout, run the setup step once; it resolves `.lake/packages` and builds the executable the fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/pinned-conn-contract.sh SC1
```

Substitute `SC2`, `SC3`, `SC4`, `SC5`, `SC6` or `SC7` for `SC1`. The fixture builds `controls`, copies its link response, appends the runtime, task and executor objects a caller may need, compiles the temporary caller, and links it with the socket shim. A missing `.lake/packages`, a tree without `lakefile.lean` or `lake-manifest.json`, a failed build, compile or link, a caller or client that does not run, a watchdog expiry, an absent, repeated or malformed record, a route that did not complete cleanly where the scenario expects a result, and a control the fixture could not stage are setup errors and exit 2. A record whose asserted relation does not hold is the scenario's own assertion and exits 1. Exit 0 means the selected scenario's record holds. The selected scenario runs against the tree it sits in.
