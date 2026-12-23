# Pinned client streaming contract

The subject is the owner-lane streaming surface over `LeanIn.Net.Tcp.PinnedClient` plus the
`LeanIn.Runtime.Pinned` bridge verbs `liftIO` and `awaitTask`. Every scenario drives only public names from a
temporary downstream Lean caller (`tests/pinned-client-streaming-contract.lean`) that imports
`LeanIn.Net.Tcp`, `LeanIn.Runtime.Net` and `LeanIn.Async`: `Runtime.serveGroupCarriers`,
`Runtime.Pinned.liftIO`, `Runtime.Pinned.awaitTask`, `Runtime.Pinned.handle`, `Runtime.Pinned.cancel`,
`Runtime.Pinned.spawn`/`await`, `Runtime.Pinned.startOn`, `Runtime.PinnedEntry.await`, `Runtime.isConnClosed`,
`Runtime.PinnedConn.close`, `PinnedClient.connect`, `PinnedClient.openSession`,
`ClientSession.openStream`/`close`, `StreamHandle.*`, `PinnedBodySource`, `Sched.Executor.newMetered` and
`Sched.Executor.metrics`. Peers are local loopback Python processes under the fixture's temporary directory; no
external network, live clock, model or HTTP/TLS is touched.

`StreamHandle.requestBody` and `StreamHandle.responseBody` return owner-checked source wrappers over the stream
state. Request-source `next` and `close` run the stream's owner check and share `requestBusy` with `pumpRequest`
and `finishRequest`; a `next` that raises a raw pinned `IO.Error` from the request source is mapped to
`.error (.io (toString e))`. Response-source `next` runs the owner check and the response read/busy guard;
response-source `close` is the idempotent response-side close (refusing `.busy` while a read is in flight, then
making later response `next` refuse `.closed`) and does not cancel or close the stream handle or connection.

Run one scenario with:

```bash
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS1
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS2
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS3
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS4
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS5
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS6
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS7
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS8
```

Exit status 0 is every parsed field and relation holding; exit 1 is the scenario's own `Then`; exit 2 is setup
only (build, compile, link, peer staging, malformed or absent subject record shape, or a bounded watchdog
expiry; a watchdog is never an assertion). The fixture builds `tcpClient` (`.lake/build/bin/tcpClient.rsp`),
compiles `tests/pinned-client-streaming-contract.lean` as a temporary caller with
`lake env lean --load-dynlib=<loader> --stdin -c` and links it with `lake env leanc` against the response file
minus `LeanIn/Exe/TcpClient.c.o.export` — no new Lake target. The caller prints one structured
`record:pinnedStream|case=<PCSn>|field=value|...` line; the shell fixture parses named fields, validates hex and
length pairs, and owns every assertion. Local FIFOs and `Task.Sync.Channel` gates carry ordering; the fixture
creates the FIFOs, peers write one record and a done marker, and a trigger connection to the
`Runtime.serveGroupCarriers` listener starts each handler.

## Base observation at `edc92e5`

The nominated base is `edc92e5d20eb927b45a1247c6b07ac4ce715be4e`. The base observation is `new surface` for every
scenario: the intended public boundary is absent at that revision under any name, so no pre-fix assertion red or
reconstructed cut is staged.

**Absence evidence.** In an isolated throwaway archive:

```bash
base_tmp=$(mktemp -d /tmp/p304-base.XXXXXX)
git archive edc92e5d20eb927b45a1247c6b07ac4ce715be4e | tar -x -C "$base_tmp"
grep -rnE 'LeanIn\.Runtime\.Pinned\.(liftIO|awaitTask)|LeanIn\.Net\.Tcp\.(PinnedBodySource|ClientSession|StreamHandle|PinnedClient\.openSession)\b' "$base_tmp/LeanIn"
grep -rnE '^[[:space:]]*(def|structure)[[:space:]]+(PinnedBodySource|ClientSession|StreamHandle|openSession)\b' "$base_tmp/LeanIn"
```

Both searches return zero matches. The only similarly named base declarations are `PinnedConn.liftIO`
(`LeanIn/Runtime/Net.lean:1889`, inside `namespace PinnedConn` at line 1836 — the connection-bound companion, not
`LeanIn.Runtime.Pinned.liftIO`), `LeanIn.Runtime.Leaf.awaitTask` (`LeanIn/Runtime/Leaf.lean:173`, a hooks-taking
leaf helper, not `LeanIn.Runtime.Pinned.awaitTask`), and no `PinnedBodySource`, `ClientSession`, `StreamHandle`
or `PinnedClient.openSession` structure or definition exists anywhere in the base `LeanIn` tree. The equivalent
exposure check therefore finds no existing public streaming/session or `Pinned` bridge under another name, and a
public-import elaboration probe cannot name those identifiers at the base.

**Detector-validity control (separate role, same detectors).** On the same base archive and tree, the search
detector finds the existing public pinned/pinned-client surfaces:

- `LeanIn.Runtime.PinnedConn.liftIO`: `LeanIn/Runtime/Net.lean:1889` (`def liftIO`) inside `namespace PinnedConn`;
- `LeanIn.Net.Tcp.PinnedClient.connect`: `LeanIn/Net/Tcp.lean:2762` (`def connect`);
- `LeanIn.Net.Tcp.PinnedClient.recv`: `LeanIn/Net/Tcp.lean:3031` (`def recv`).

The same record parser, loopback peer and typed-refusal detector are shown able to see those existing surfaces:
`nix develop -c bash tests/pinned-client-contract.sh PC2` exits 0 with
`PC2|ok|key=...|connect=ok|send=ok|received=echo:probe`, and
`nix develop -c bash tests/pinned-client-contract.sh PC3R` exits 0 with
`PC3R|ok|op=recv|result=io|ownerReceived=recv-control`. A detector that cannot find the existing pinned and
pinned-client operations cannot establish any negative, and the control is one separate affirmative role, not
the absence evidence.

## Common mock shape and limits

- Local loopback TCP peer (Python) and a metered `Sched.Executor` route through `Runtime.serveGroupCarriers`
  with `count? = some 1` and `forceHandoff = true` (worker 0 owns the listener and dispatches the first accept
  to worker 0; PCS2, PCS6 and PCS7 use two workers and two carriers so worker 1's pinned lane exists).
- Ordering uses `Task.Sync.Channel` gates, one-shot mutex/condition-variable events, and local FIFOs; no live
  clock or elapsed-time assertion, no external network, model or HTTP/TLS.
- Same-host loopback, one active stream per session, no real H2/H3 framing, scripted in-process request
  sources; the records bind bytes across caller and peer by hex and length.

## PCS1 — carrier-group Pinned owner-lane streaming exchange

**Actor:** a downstream `PinnedConn → Pinned Unit` handler supplied to `Runtime.serveGroupCarriers` on a
one-worker metered executor, plus a local loopback TCP peer.

**Boundary:** public `Runtime.Pinned.awaitTask` awaiting `PinnedClient.connect`; `PinnedClient.openSession`;
`ClientSession.openStream` with a scripted `PinnedBodySource`; `StreamHandle.requestBody`/`responseBody`;
`StreamHandle.pumpRequest`/`finishRequest`; `StreamHandle.responseBody` `next`; `StreamHandle.close` and
`ClientSession.close`; the peer's own byte record.

**When:** the handler records its owner TID and the worker-0 metric TID, lifts a value through
`Pinned.liftIO`, catches a thrown `IO.Error` through `Pinned.handle`, awaits a gated `Task.Sync.Channel.recv`
through `Pinned.awaitTask` completed by a foreign thread, then connects out to the loopback peer, opens a session
and stream with a source whose `next` yields `ab`, `cd`, then `.ok none` (counting pulls and recording the
continuation TID), pumps three times (each call pulls exactly one chunk; the third half-closes), waits for the
peer's ready handshake and observes the peer's pre-pump progress `seen=0`, releases the peer to read the request
to EOF, drains `responseBody.next` to `.ok none`, runs a further `next` after EOF, and closes the stream and
session.

**Then:** the caller record binds `pump1 = ok:some:6162`, `pump2 = ok:some:6364`, `pump3 = ok:none` with pull
counts `1, 2, 3`, `peerProgressBeforePumps = seen=0`, and `sourceTids` equal to the handler TID repeated for all
three pulls; the handler, lift, await resumption, post-pump, post-drain and body-source continuations all share
the owner TID equal to `metric0Tid`; `liftValue = 41`, `liftCaught = caught:userError:lift-boom`,
`awaitValue = value:7` with equal before/after TIDs and `awaitBeforeTid = awaitAfterTid = handlerTid`; the
request body accessor is `ok`; the peer's request hex+length (`61626364`, 4) equals the concatenated pumped
chunks and its response hex+length (`706373312d72657370`, 9) equals the caller's drained `responseHex`/`responseLen`;
the peer observed request EOF (`eof = 1`); the extra response `next` is `.ok:none`; source close count is 1;
`closeStream = ok`, `closeSession = ok`, `route = ok`, `handlerError = none`. Because the peer only reads after
the handler's post-pump gate, the bytes it observes arrive after the pumps.

**Why:** the owner-lane bridge must keep every continuation on the accepting carrier's thread, pump one chunk per
call under backpressure, and bind the request/response byte relation on the same connection.

**Reachability:** `new surface` (common base observation at `edc92e5`).

## PCS2 — wrong-lane typed refusal with owner exchange control

**Actor:** owner worker 0 in a `Runtime.serveGroupCarriers` handler on a two-worker/two-carrier metered executor,
plus a foreign worker 1 body started with `Runtime.Pinned.startOn e 1`, and a loopback peer.

**Boundary:** public `StreamHandle.cancel`, `StreamHandle.responseBody` and `StreamHandle.pumpRequest` called
from worker 1 on the owner's opaque `StreamHandle`, beside the owner's public streaming exchange on the same
handle and connection.

**When:** the owner opens the client, session and stream, publishes the opaque `StreamHandle` in a mutex cell,
and starts a `Pinned` body on worker 1 through `Pinned.awaitTask (Pinned.startOn e 1 ...)` and
`Pinned.awaitTask (PinnedEntry.await ...)`. The worker-1 body reads the handle and calls `cancel`, `responseBody`
and `pumpRequest`; the owner then pumps the queued `ab`, `cd` chunks, half-closes, drains the peer's `resp2`
response and closes the stream and session.

**Then:** each foreign call returns `.error (.io ...)` whose exact message is
`pinnedClientOwnerRefusalMessage` for that operation (`StreamHandle.cancel`, `StreamHandle.responseBody`,
`StreamHandle.pumpRequest`, naming the PinnedClient's owning carrier); the worker-1 TID equals `metric1Tid` and
differs from the owner `handlerTid = metric0Tid`; the owner's affirmative exchange on the same handle returns
`ownerPump1 = ok:some:6162`, `ownerPump2 = ok:some:6364`, `ownerPump3 = ok:none`, `ownerRespHex = 7265737032`
(length 5) equal to the peer's own response record, `ownerReqTid = handlerTid`, `closeStream = ok`,
`closeSession = ok`; the peer's request hex+length (`61626364`, 4) and EOF match, so the refused foreign calls
did not close the connection or reach the socket.

**Why:** a foreign lane must be refused with the exact typed owner message before state or socket work, while
the owner handle and connection remain usable.

**Reachability:** `new surface` (common base observation at `edc92e5`).

## PCS3 — backpressure and busy refusals, one chunk per call

**Actor:** owner caller with a request `PinnedBodySource` gated on `Task.Sync.Channel`s and a peer that
withholds its response until a FIFO gate opens.

**Boundary:** public `StreamHandle.pumpRequest` called twice while the first pump parks in the gated source;
`StreamHandle.responseBody` `next` called twice while the first parks; `ClientSession.openStream` while a stream
is active.

**When:** after opening session and stream (and observing a second `openStream` on the same session), the
handler spawns `Pinned.spawn (StreamHandle.pumpRequest h)`, awaits the source's `entered` channel, records the
pull count, calls a second `pumpRequest`, releases the source's `release` channel and `Pinned.await`s the child;
it then finishes the request, spawns a parked response `next` through `Pinned.spawn`, signals/awaits its
entered channel, calls a second `next`, releases the peer's response gate FIFO, awaits the parked response and
reads the following EOF.

**Then:** `pump1 = ok:some:6368756e6b33` (the single `chunk3`), `pullBeforeSecond = 1`,
`pullAfterChild = 1` (no background pull, one chunk per call), `pumpSecond = error:busy`,
`openStream2 = error:busy`, `finish = ok`, `respSecond = error:busy`, `respFirst = ok:some:7265737033` equal to
the peer's own response hex+length, `respEof = ok:none`, `closeStream`/`closeSession` are `ok`, and
`afterReleaseTid = handlerTid = metric0Tid`; the peer's request hex+length (`6368756e6b33`, 6) and EOF bind the
pumped chunk exactly.

**Why:** concurrent operations in the same direction and a second active stream must refuse with `.busy`
without pulling or sending extra chunks, while releasing the gate completes the parked work with the exact
control bytes on the owner lane.

**Reachability:** `new surface` (common base observation at `edc92e5`).

## PCS4 — cancel and close lifecycle, idempotence, and post-terminal refusals

**Actor:** owner stream with a parked pump child on a gated, close-counted request source, and a loopback peer
accepting two connections; a second clean exchange runs on a fresh client/session.

**Boundary:** public `StreamHandle.cancel`, `StreamHandle.responseBody`, `StreamHandle.pumpRequest`,
`StreamHandle.finishRequest`, `StreamHandle.requestBody`, `StreamHandle.close`, `ClientSession.openStream` and
`ClientSession.close`; the peer's EOF observation.

**When:** the handler opens the stream, spawns a pump child parked on the gated source (`entered` channel),
calls `cancel` twice, checks `responseBody`, `pumpRequest`, `finishRequest`, `requestBody`, `ClientSession.openStream`
and `close` after cancel, releases the source gate and awaits the child, closes the session, then opens a second
connection/session/stream whose source yields `clean` then EOF, pumps it to completion, drains `resp4`, closes
the stream cleanly and then calls `requestBody`, `pumpRequest` and `ClientSession.close`.

**Then:** `cancel1 = ok`, `cancel2 = ok`, the counted request source is closed once after the cancel
(`closeCountAfterCancel = closeCountAfterChild = 1`), the parked child settles with a typed failure
(`childResult` is `error:closed`, `error:io` or `error:cancelled`, not a hang or success), `responseAfterCancel =
error:cancelled`, `pumpAfterCancel = error:cancelled`, `finishAfterCancel = error:cancelled`,
`requestAfterCancel = error:cancelled`, `openStreamAfterCancel = error:closed`, `closeAfterCancel = ok`,
`sessionCloseAfterCancel = ok`; the peer observes connection EOF on arm 1 (`arm1Eof = 1`, zero request bytes)
and the same detector shows arm 2's healthy request (`636c65616e`, 5) and response `7265737034` (5) with
`arm2Eof = 1`; arm 2 returns `arm2Pump1 = ok:some:636c65616e`, `arm2Pump2 = ok:none`, `arm2CloseStream = ok`, and
then the post-close refusals `arm2RequestAfterClose = error:closed`, `arm2PumpAfterClose = error:closed`,
`arm2SessionClose = ok`.

**Why:** cancel must be idempotent and terminal for parked work and the connection, a clean close must succeed
and turn later operations typed `.closed`, and the peer must observe the teardown EOF.

**Reachability:** `new surface` (common base observation at `edc92e5`).

## PCS5 — source error, EOF, response close, and idempotent finish/close

**Actor:** owner stream with a scripted request `PinnedBodySource` whose `next` raises a raw pinned
`IO.Error` (`Pinned.fail (IO.userError "source-raise")`) and whose `close` increments a counter, followed by a
healthy second connection/session control; loopback peer accepts both connections.

**Boundary:** public `StreamHandle.pumpRequest`, `finishRequest`, `responseBody.next`, `responseBody.close`,
`requestBody`, `StreamHandle.close`, `ClientSession.close`, `ClientSession.openStream`.

**When:** arm A pumps the raising source, calls `finishRequest` twice, calls `pumpRequest` after finish, drains
the response body, calls a repeated `next` after EOF twice, closes the response source twice, calls response
`next` after that close, closes the stream, probes `requestBody`/`responseBody`/`pumpRequest` after close, closes
the session twice and opens a stream on the closed session. Arm B connects again with a healthy `ok5` source,
pumps to EOF, drains `resp5b`, and closes the stream and session.

**Then:** arm B's healthy pump/EOF exchange is present first in the assertions: `armBPump1 = ok:some:6f6b35`,
`armBPump2 = ok:none`, `armBRespHex = 726573703562` (length 6) equal to the peer's conn2 response,
`armBCloseStream`/`armBCloseSession` `ok`, peer `conn2ReqHex = 6f6b35` (length 3) with `conn2Eof = 1`. Arm A
records `pump1 = error:io`, `pump1Msg = source-raise` (mapped from the raw pinned `IO.Error`), `pullCountAfterError = 1`,
`closeAfterPump = 1`, `finish1 = ok`, `finish2 = ok` (idempotent), `closeAfterFinish = closeAfterPump + 1`
(repeated source close is safe and counted), `pumpAfterFinish = ok:none`, `pullAfterFinish = 1`,
`responseBody = ok`, `responseHex = 7265737035` (length 5) equal to the peer's conn1 response,
`afterEof = afterEof2 = ok:none` (repeated next after EOF), `responseClose1 = responseClose2 = ok` (idempotent
response-side close), `responseNextAfterClose = error:closed`, `closeStream = ok`,
`postCloseRequestBody = error:closed`, `postCloseResponseBody = error:closed`, `postClosePump = error:closed`,
`sessionClose = ok`, `sessionClose2 = ok`, `openStreamAfterClose = error:closed`; the peer observed conn1
request EOF with zero request bytes.

**Why:** a request source error must propagate with its typed `.io` value and close the source once without
half-closing, the response source close must be idempotent and terminal for its own `next` without closing the
stream, and finish/EOF/close transitions stay idempotent and terminal operations refuse `.closed`.

**Reachability:** `new surface` (common base observation at `edc92e5`).

## PCS6 — Pinned bridge verbs across owner-lane await, cancellation, and closed connection

**Actor:** an owner handler over the accepted `PinnedConn` on a two-worker/two-carrier metered executor (the
accepted connection is dispatched to worker 0), a worker-1 child started with `Runtime.Pinned.startOn e 1`, and
a local loopback peer for the outgoing `PinnedClient` connection.

**Boundary:** public `Runtime.Pinned.liftIO`, `Runtime.Pinned.handle`, `Runtime.Pinned.awaitTask`,
`Runtime.Pinned.spawn`/`await`, `Runtime.Pinned.startOn`, `Runtime.PinnedEntry.await`,
`Runtime.Pinned.cancel`, `Runtime.PinnedConn.close`, `Runtime.isConnClosed`, plus the owner-gated
`PinnedClient.connect`/`openSession`/`ClientSession.openStream`/`StreamHandle.pumpRequest`/`responseBody`/`close`
exchange.

**When:** the handler records its owner TID and worker metric TIDs, lifts `7` through `Pinned.liftIO`, catches
`Pinned.liftIO (throw (IO.userError "bridge-lift-boom"))` through `Pinned.handle`, and parks a helper on
`Pinned.awaitTask (Task.Sync.Channel.recv ch)` behind gated channels; a worker-1 `Pinned.startOn e 1` child is
released after the receive parks and sends `42` on `ch`. The handler records the continuation TID, the child's
TID and the awaited value, awaits the entry settlement, then performs an owner-gated `PinnedClient` connection,
session, stream and `pcs6`/`resp6` exchange with the loopback peer. It next spawns a Pinned child parked in
`Pinned.awaitTask (Task.Sync.Channel.recv neverCh)`, signals and receives its entered gate, calls
`Pinned.cancel child (IO.userError "bridge-cancel")`, observes settlement through `Pinned.handle`/`Pinned.await`,
and continues on the owner lane. Last, it calls `PinnedConn.close` on the accepted connection, runs
`Pinned.liftIO (pure ())` under `Pinned.handle`, and requires the caught error to satisfy
`Runtime.isConnClosed` (a wrong error or a lift that does not refuse fails the route).

**Then:** `liftValue = 7`, `liftCaught = caught:userError:bridge-lift-boom`; `startOn = started`,
`awaitValue = value:42`, `awaitEntry = completed`, `awaitContTid = awaitOwnerTidAfter = afterCancelTid =
handlerTid = metric0Tid`, `childTid = metric1Tid` and differs from `handlerTid`; the owner-gated stream exchange
returns `streamConnect = streamOpenSession = streamOpenStream = ok`, `streamPump1 = ok:some:70637336`,
`streamPump2 = ok:none`, `streamRespHex = 7265737036` (length 5) equal to the peer's response, `streamClose =
sessionClose = ok`, peer request hex+length (`70637336`, 4) and `eof = 1`; `cancelEntered = value:()`,
`cancelSettlement = caught:userError:bridge-cancel` (the parked child settled rather than hanging), and the
owner continued (`afterCancelTid = handlerTid`); `closedLift = refused` with `route = ok` and
`handlerError = none`.

**Why:** the bridge verbs must keep continuations on the owner lane while a worker-1 child resumes an
`awaitTask`, cancellation must settle a parked child and leave the owner running, and a closed accepted
connection must make `Pinned.liftIO` refuse with the typed connection-closed error.

**Reachability:** `new surface` (common base observation at `edc92e5`).

## PCS7 — request source wrapper foreign refusal, busy, cancelled, and closed

**Actor:** owner worker 0 on a two-worker/two-carrier metered executor with a gated scripted request
`PinnedBodySource`, a foreign worker-1 child started with `Runtime.Pinned.startOn e 1` calling the previously
obtained request source, and a loopback peer.

**Boundary:** public `StreamHandle.requestBody` returned source (`next`/`close`) inside `StreamHandle.pumpRequest`
/`finishRequest`/`cancel`/`close` and `ClientSession.openStream`/`close`, plus the peer's byte record.

**When:** the owner opens the connection, session and stream with the gated source, obtains the request source
through `StreamHandle.requestBody`, and starts a worker-1 child that calls that source's `next`. After the child
settles, the owner pumps the first chunk (`a1`), spawns a second `pumpRequest` that parks in the gated second
pull, calls the source's `next` concurrently (expected `.busy`), releases the gate and awaits the parked pump
(`b2`), finishes the request, drains `resp7`, closes the stream cleanly and calls the source's `next` after the
clean close. On the same session it then opens a second stream, obtains its request source, cancels the stream
twice, and calls the source's `next` and `close` after the cancel, then closes the session.

**Then:** `connect = openSession = openStream = requestBody = ok`; `startOn = completed`, `childTid = metric1Tid`
and differs from `handlerTid = metric0Tid`; `foreignKind = error:io` with `foreignMsg` equal to
`pinnedClientOwnerRefusalMessage` for `StreamHandle.requestBody.next` naming the PinnedClient's owning carrier;
the owner affirmative pump after that refusal returns `pump1 = ok:some:6131` with `pullAfterPump1 = 1`;
`pumpEntered = value:()`, `pullBeforeBusy = 2`, `busyNext = error:busy`, `pump2 = ok:some:6232`,
`pullAfterPump2 = 2`, `finish = ok`, `responseBody = ok`, `responseLen = 5`, `responseHex = 7265737037`
equal to the peer's response, `closeStream = ok`, `postCloseNext = error:closed`; the cancel arm records
`cancelOpenStream = cancelRequestBody = ok`, `cancel1 = cancel2 = ok`, `cancelNext = error:cancelled`,
`cancelClose = error:cancelled`, `sessionClose = ok`; the peer observed request hex+length (`61316232`, 4) and
connection `eof = 1`.

Foreign-executor same-worker-index and unbound-caller refusals are inherited from the `PinnedClient` owner
check (`ownerHere?` in client operations and the direct `ownerGateP` session/stream gate over the registered
lane) and are already covered by `tests/pinned-client-contract.sh` `PC3X` and `PC3U`; they are not duplicated
here.

**Why:** the request source wrapper must enforce the PinnedClient owner check, share the request busy guard with
`pumpRequest`, and refuse typed `.cancelled` and `.closed` after the stream leaves the open phase, while the
owner's own request work and the peer bytes remain intact.

**Reachability:** `new surface` (common base observation at `edc92e5`).

## PCS8 — clean stream close releases the active slot; dirty close tears down the connection

**Actor:** owner caller with a scripted `PinnedBodySource` on one connection and a loopback peer that waits for
request EOF, sends a fixed response, then waits for the client close EOF.

**Boundary:** public `StreamHandle.pumpRequest`, `StreamHandle.responseBody`, `StreamHandle.close`,
`requestBody`/`responseBody` accessors after close, `ClientSession.openStream` on the same session,
`ClientSession.close`, and the peer's connection EOF.

**When:** the handler opens the connection, session and stream, pumps `pcs8` then EOF, drains the response to
`.ok none`, closes the stream cleanly, and probes the request and response accessors after that close. It then
opens a second stream on the same session, immediately closes that fresh stream (dirty close), probes another
`openStream` on the now-closed session, and calls `ClientSession.close` twice.

**Then:** `connect = openSession = openStream = ok`, `pump1 = ok:some:70637338`, `pump2 = ok:none`,
`responseBody = ok`, `responseLen = 5`, `responseHex = 7265737038` equal to the peer's response,
`closeStream = ok`, `postCloseRequestBody = postCloseResponseBody = error:closed`; `openStream2 = ok` (the clean
close released the active slot), `dirtyClose = ok`, `openStreamAfterDirty = error:closed` (the dirty close closed
the session), `sessionClose = sessionClose2 = ok` (idempotent), and the peer observed request hex+length
(`70637338`, 4) with connection `eof = 1`.

**Why:** a clean stream close must free the session's active slot without closing the session, while a dirty
stream close must close the session and connection, and session close remains idempotent.

**Reachability:** `new surface` (common base observation at `edc92e5`).
