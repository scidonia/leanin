# The pinned-awaited owner-lane contract

A downstream Lean application hands `Runtime.serveGroupCarriers` a `PinnedConn → Pinned Unit` handler on a two-worker metered executor and awaits a public connection operation inside it. This page pins what the accepted handler may rely on when an awaited completion is resolved while the owner's LIFO allowance is exhausted and a sibling carrier is ready to take shared work: the continuation resumes on the connection's owner thread and worker rather than on the sibling carrier, the following owner-gated operation is not refused, and the run completes without a hang for the awaited `recv`, `send`, `sendAll` and `shutdown` operations.

The actor in every scenario is a downstream Lean application caller supplying the handler. The boundary is the public `Runtime.serveGroupCarriers` route with a `PinnedConn → Pinned Unit` body, the public `PinnedConn` awaited operations (`recv`, `send`, `sendAll`, `shutdown`, `peerAddr`, `awaitLeaf`) and one same-host raw loopback client as peer. Thread and worker observations come only from public `IO.getTID`, `Sched.Executor.metrics`, `Sched.Executor.snapshot`, `Runtime.PinnedConn.route`'s `newOpCtx` context and the peer's own bytes. No scenario reads private queue or route state, changes production behavior to make a record appear, or reaches HTTP, TLS, H1, another protocol layer, a remote service or a live clock.

**Mock and synchronization shape.** The peer is a local loopback Python client. Coordination is fixture-owned one-shot `Std.Mutex Bool`/`Std.Condvar` events: `flushDone` and `markerRelease`. The owner's marker item signals `flushDone` and waits for `markerRelease`; a pre-queued worker-1 probe waits on `flushDone`, pushes a release item onto the shared inject through public `Runtime.sharedPush`, and returns; the release item signals `markerRelease` and records `releaseRan`. No elapsed-time assertion is made. A bounded loop over public `Sched.Executor.snapshot` and `Runtime.Io.driveOnce true` is a staging fence waiting for the public pinned-lane depth to show the awaited completion's resolution item; its exhaustion is a setup error, never the scenario's Then. The watchdog only bounds a hang into a setup error.

**Shared staging (PA1–PA4).** Two carriers start on a two-worker metered executor (`Sched.Executor.newMetered Task.Item 256 2`). Before the route starts, the fixture queues a probe item on worker 1's pinned lane with public `Sched.Executor.pushPinnedRaw e 1`. The route is `Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true announce body`; the single accepted connection is owned by worker 0, and worker 1 is the sibling carrier.

In the handler's first `PinnedConn.awaitLeaf` owner IO, the fixture records `ownerTid` from `IO.getTID`, `ownerWorker` from `(PinnedConn.route pc).newOpCtx (Runtime.sharedPush e)`'s `worker?`, and worker 0 and worker 1's recorded carrier thread ids from `Sched.Executor.metrics`. It submits a marker item into worker 0's ring with public `Sched.Executor.submitInto e 0`, resets worker 0's LIFO allowance with public `Sched.Executor.tickFor e 0`, and spawns the root of a three-item `.high` chain with public `Runtime.Spawn.spawn e .high`. Each chain link except the last spawns the next via `Runtime.Spawn.spawn e .high` and returns; the last link repeatedly calls the public carrier-loop pump `Runtime.Io.driveOnce true` until public `Sched.Executor.snapshot` reports worker 0's pinned depth greater than zero. The three consecutive slot serves bring worker 0's `lifoPolls` to `Pool.lifoCap = 3` while the marker stays in the ring. The completion's resolution item then lands on worker 0's pinned lane.

When the owner takes that resolution item, the awaited completion's waiter is either committed through the connection route's `ownerPush` onto worker 0's pinned lane (the fixed owner-lane route) or, on the unfixed route, delivered through `ctx.routeAt` into worker 0's LIFO slot while `lifoPolls = 3`. On the unfixed route the next ordinary take flushes the waiter to the shared inject and serves the ring marker in the same decision; the marker signals `flushDone` and waits on `markerRelease`. The worker-1 probe wakes, pushes the release item onto the shared inject and returns; the inject order is `[flushed waiter, release]` on the unfixed route and `[release]` on the fixed route, so worker 1 runs the flushed waiter first on the unfixed route and only the release item on the fixed route, and the marker wakes in both worlds without depending on the handler continuation.

After the awaited operation returns, the handler calls the owner-gated public `PinnedConn.peerAddr` under `Pinned.handle`, recording `peerRefused = 1` if it is refused and `0` if it returns; the same call was run once earlier on the owner and recorded as `ownerPeer = some`, the same-run affirmative control for the refusal detector. The handler then awaits `Runtime.Pinned.awaitShared` over a `Runtime.Shared.ofEAsync`/`LeanIn.Task.EAsync.ofAsync` step that records `resumeTid` from `IO.getTID` — the thread the handler's continuation runs on after the awaited operation returns — and the awaited operation's class and bytes, before `awaitShared` hands the continuation back to the connection owner. The handler returns normally in both worlds, so the route's clean completion is observed rather than hanging.

## Records

`pa|ready=127.0.0.1:<port>` publishes the ephemeral loopback port. Each scenario prints exactly one `pa|scenario=...` record; the route prints its own `pa|group=...` completion; the client prints its own record of what it sent and received. Numeric fields are decimal, hex fields are lower-case hexadecimal, and a hex byte field is always paired with its decimal length.

```
pa|scenario=PA1|ownerTid=<tid|none>|ownerWorker=<w|none>|metric0Tid=<tid|none>|metric1Tid=<tid|none>|ownerPeer=<some|none|refused>|markerRan=<0|1>|releaseRan=<0|1>|peerRefused=<0|1>|resumeTid=<tid|none>|recvClass=<data|eof|error>|recvHex=<hex>|recvLen=<n>|done=1
pa|scenario=PA2|ownerTid=<tid|none>|ownerWorker=<w|none>|metric0Tid=<tid|none>|metric1Tid=<tid|none>|ownerPeer=<some|none|refused>|markerRan=<0|1>|releaseRan=<0|1>|peerRefused=<0|1>|resumeTid=<tid|none>|sendClass=<done|error>|sentHex=<hex>|sentLen=<n>|done=1
pa|scenario=PA3|ownerTid=<tid|none>|ownerWorker=<w|none>|metric0Tid=<tid|none>|metric1Tid=<tid|none>|ownerPeer=<some|none|refused>|markerRan=<0|1>|releaseRan=<0|1>|peerRefused=<0|1>|resumeTid=<tid|none>|sendAllClass=<done|error>|sentHex=<hex>|sentLen=<n>|done=1
pa|scenario=PA4|ownerTid=<tid|none>|ownerWorker=<w|none>|metric0Tid=<tid|none>|metric1Tid=<tid|none>|ownerPeer=<some|none|refused>|markerRan=<0|1>|releaseRan=<0|1>|peerRefused=<0|1>|resumeTid=<tid|none>|shutdownClass=<done|error>|done=1
pa|group=<ok|error>[|errorKind=<userError|other>|errorText=<payload>]
client|sentHex=<hex>|sentLen=<n>|replyHex=<hex>|replyLen=<n>|eof=<0|1>
```

`ownerTid` is `IO.getTID` inside the handler's setup `PinnedConn.awaitLeaf` registration; `ownerWorker` is the public `newOpCtx` context's declared worker; `metric0Tid`/`metric1Tid` are the two carriers' recorded thread ids from the metered executor in worker order. `ownerPeer` is the owner-side `PinnedConn.peerAddr` affirmative control (`some` for a present loopback peer address). `markerRan` and `releaseRan` record that the marker and release items ran. `peerRefused` is `1` when the post-await `PinnedConn.peerAddr` was refused through the pinned error channel and `0` when it returned. `resumeTid` is `IO.getTID` where the continuation after the awaited operation resumed. `recvHex`/`recvLen` are the bytes the awaited `recv` returned; `sentHex`/`sentLen` are the bytes the awaited `send`/`sendAll` was given (`sendAll`'s two chunks concatenated); `shutdownClass` carries the awaited shutdown's outcome. The client's `sentHex`/`replyHex` are what the peer itself printed, so each byte relation binds the handler's record to the peer's record rather than to a value either side chose.

## PA1 — awaited `recv` resumes on the connection owner

**Actor.** A downstream Lean application caller supplying a pinned handler.

**Boundary.** Public `Runtime.serveGroupCarriers` with a `PinnedConn → Pinned Unit` body, public `PinnedConn.recv` and `PinnedConn.peerAddr`, and one loopback client peer.

**Given.** The accepted connection is owned by worker 0; worker 1 is a sibling carrier. The loopback peer sends the fixed payload `pinned-await-recv` immediately after connecting. The owner's LIFO allowance is exhausted by the three-item `.high` chain while the ring holds the marker, and the worker-1 probe/release scheme is staged.

**When.** The handler stages the chain, marker and probe gates in its first owner IO, awaits public `PinnedConn.recv pc 64`, then calls public `PinnedConn.peerAddr pc` under `Pinned.handle`, and finally runs a shared step recording the resumed thread before `Pinned.awaitShared` returns to the owner.

**Then.** The staging controls hold: one clean group completion, `ownerWorker = 0`, `ownerTid = metric0Tid`, `ownerPeer = some`, `markerRan = 1`, `releaseRan = 1`, and the two carrier thread ids are distinct. The operation controls hold: `recvClass = data`, the handler's received hex and length equal the peer's own sent hex and length of the fixed payload, and the peer read ends with `eof = 1`. The scenario's own Then holds when `resumeTid = ownerTid = metric0Tid` and `resumeTid ≠ metric1Tid` and `peerRefused = 0`: the continuation resumed on the connection's owner thread, not the sibling carrier's, and the following owner-gated call was not refused, with the run completing before the watchdog.

**Why.** A handler's connection operations are owner-bound. If an awaited completion's waiter is flushed off the owner lane by the LIFO allowance and taken by a sibling carrier, the handler resumes on the wrong thread and its next owner-gated operation is refused; the awaited completion must keep its continuation on the connection's owner lane.

## PA2 — awaited `send` resumes on the connection owner

**Actor.** A downstream Lean application caller supplying a pinned handler.

**Boundary.** Public `Runtime.serveGroupCarriers` with a `PinnedConn → Pinned Unit` body, public `PinnedConn.send` and `PinnedConn.peerAddr`, and one loopback client peer.

**Given.** The accepted connection is owned by worker 0; worker 1 is a sibling carrier. The loopback peer reads to EOF after connecting. The owner's LIFO allowance is exhausted by the three-item `.high` chain while the ring holds the marker, and the worker-1 probe/release scheme is staged.

**When.** The handler stages the chain, marker and probe gates in its first owner IO, awaits public `PinnedConn.send pc "pinned-await-send".toUTF8`, then calls public `PinnedConn.peerAddr pc` under `Pinned.handle`, and finally runs a shared step recording the resumed thread before `Pinned.awaitShared` returns to the owner.

**Then.** The staging controls hold as in PA1. The operation controls hold: `sendClass = done`, the handler's sent hex and length equal the fixed payload `pinned-await-send` and equal the peer's own received hex and length, and the peer read ends with `eof = 1`. The scenario's own Then holds when `resumeTid = ownerTid = metric0Tid`, `resumeTid ≠ metric1Tid` and `peerRefused = 0`.

**Why.** A write completion must resume the awaiting handler on the connection's owner lane for the same owner-bound reason as a read completion; a sibling carrier taking the waiter makes the following owner-gated call refuse.

## PA3 — awaited `sendAll` resumes on the connection owner

**Actor.** A downstream Lean application caller supplying a pinned handler.

**Boundary.** Public `Runtime.serveGroupCarriers` with a `PinnedConn → Pinned Unit` body, public `PinnedConn.sendAll` and `PinnedConn.peerAddr`, and one loopback client peer.

**Given.** The accepted connection is owned by worker 0; worker 1 is a sibling carrier. The loopback peer reads to EOF after connecting. The owner's LIFO allowance is exhausted by the three-item `.high` chain while the ring holds the marker, and the worker-1 probe/release scheme is staged.

**When.** The handler stages the chain, marker and probe gates in its first owner IO, awaits public `PinnedConn.sendAll pc #["pinned-await-".toUTF8, "send-all".toUTF8]`, then calls public `PinnedConn.peerAddr pc` under `Pinned.handle`, and finally runs a shared step recording the resumed thread before `Pinned.awaitShared` returns to the owner.

**Then.** The staging controls hold as in PA1. The operation controls hold: `sendAllClass = done`, the handler's sent hex and length equal the concatenated fixed chunks `pinned-await-send-all` and equal the peer's own received hex and length, and the peer read ends with `eof = 1`. The scenario's own Then holds when `resumeTid = ownerTid = metric0Tid`, `resumeTid ≠ metric1Tid` and `peerRefused = 0`.

**Why.** A vectored write completes through the same awaited waiter-delivery path as a single write; the continuation must remain on the connection's owner lane.

## PA4 — awaited `shutdown` resumes on the connection owner

**Actor.** A downstream Lean application caller supplying a pinned handler.

**Boundary.** Public `Runtime.serveGroupCarriers` with a `PinnedConn → Pinned Unit` body, public `PinnedConn.shutdown` and `PinnedConn.peerAddr`, and one loopback client peer.

**Given.** The accepted connection is owned by worker 0; worker 1 is a sibling carrier. The loopback peer reads to EOF after connecting. The owner's LIFO allowance is exhausted by the three-item `.high` chain while the ring holds the marker, and the worker-1 probe/release scheme is staged.

**When.** The handler stages the chain, marker and probe gates in its first owner IO, awaits public `PinnedConn.shutdown pc`, then calls public `PinnedConn.peerAddr pc` under `Pinned.handle`, and finally runs a shared step recording the resumed thread before `Pinned.awaitShared` returns to the owner.

**Then.** The staging controls hold as in PA1. The operation controls hold: `shutdownClass = done` and the peer observed EOF with `eof = 1` after the awaited shutdown. The scenario's own Then holds when `resumeTid = ownerTid = metric0Tid`, `resumeTid ≠ metric1Tid` and `peerRefused = 0`.

**Why.** A write-side shutdown completes through the same awaited waiter-delivery path as a write; the continuation must remain on the connection's owner lane.

## Limits

Each scenario exercises one connection and one cancellation-free awaited operation on a two-worker metered executor. It establishes thread and worker ownership of the resumed continuation, the no-refusal outcome of the following owner-gated call, and completion without a hang for the exercised operation. It does not establish throughput, latency, multi-connection ordering, or cancellation/close racing, which existing pinned-connection, owner-lane and cancellation contracts cover. `ownerWorker` is the `newOpCtx` context's declared worker checked against the recorded carrier thread ids; the resumed thread is compared by equality to the recorded `ownerTid` and `metric1Tid`, never used as an index. The loopback client is a real same-host TCP peer; no remote service is used. `Io.recvStall` and `Io.closeWaitWithRefusal` are not separately scenarioed here (the `PinnedConn` surface this fixture drives exposes no direct wrapper entry for them); they share the same awaited waiter-delivery path and remain covered by the existing close/cancel contracts. The staging fence and watchdog only bound setup or a hang; neither is the scenario's Then.

## Command

In a clean checkout, run the setup step once; it builds the executable the fixture links against, without `lake update` and without editing `lake-manifest.json`:

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/pinned-await-owner-contract.sh PA1
```

Substitute `PA2`, `PA3` or `PA4` for `PA1`. The fixture builds `controls`, copies its link response, appends the runtime, net, task and executor objects a caller may need, compiles the temporary caller, and links it with the socket shim. A missing `.lake` (or `.lake/packages` when the manifest declares packages), a tree without `lakefile.lean`, `lake-manifest.json` or `LeanIn/Runtime/Net.lean`, a failed build, compile or link, a caller or client that does not run, a watchdog expiry, an absent, repeated or malformed record, a route that did not complete cleanly, and a staging control that did not hold are setup errors and exit 2. A record whose asserted operation or owner-lane relation does not hold is the scenario's own assertion and exits 1. Exit 0 means the selected scenario's record and controls hold.
