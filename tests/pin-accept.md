# The pin-at-accept contract for ordinary accepted connections

An ordinary/exclusive listener's accepted connection can be pinned to the carrier that accepted it before its
body starts. A downstream Lean consumer opts in by calling the public `Listener.accept` from a caller-owned
`Runtime.Spawn.spawnCallerLane`; that route's `callerRootPush` preserves the accepting executor and worker. The
consumer then calls the public `Conn.servePinned` on the accepted connection, which runs the body and its
receive and send completions on that carrier. `Conn.servePinned` refuses a step that is not authenticated as the
accepting carrier — a foreign worker, an accept continuation that resumed off the owner lane, a caller from a
different executor at the same worker index — and it refuses an already-served connection and a connection
accepted directly from the group route, all before body entry or socket work.

The actor in every scenario is a downstream Lean consumer using the public listener, `Conn.servePinned` and
`Conn.pinsOwner?` surface, with an in-process loopback peer. The boundary is one invocation of
`nix develop -c bash tests/pin-accept.sh PA<N>`, which drives `lean_exe pinAcceptTest`. Every peer is a second
computation in the same process over same-host loopback, so the bytes each side observes are recorded together.
No scenario enters private queue state, a route table or a construction-marker field as an assertion, changes
production behavior to make a record appear, or reaches HTTP, TLS, another protocol layer, a remote service, an
external model or a live clock. Gates and one-shot latches are in-process, so no scenario waits on elapsed time.

**Limits.** The accepting thread identity is `IO.getTID`, a thread, not a worker index; the scenarios compare it
only by equality against the connection's recorded accepting loop and against the body and completion readings of
the same connection. `Conn.servePinned`'s refusals are asserted by their observable outcome — the body-entry
count, the peer's stream and the typed `IO.Error.userError` constructor — not by a message, a route cell or the
construction-time marker. The message text is recorded as a diagnostic and is not asserted. The executable's
own record is printed once the scenario's staging completed; the shell fixture is what asserts the relations.
When a refused connection's cleanup `Io.close` fails, the record carries that failure and the fixture does not
await the peer's end of stream, so a failed cleanup is reported rather than masked by a wait.

## Records

Each scenario prints exactly one `pa|scenario=PA<N>|...` record. Numeric fields are decimal, hex fields are
lower-case hexadecimal, and every hex byte field is paired with a decimal length. `-` is an absent thread
identity; `none` is a value that was not recorded. `failure` is the scenario's own staging failure, and
`done=1` closes a complete record.

```
pa|scenario=PA1|acceptedLoop=<tid|->|ownerTid=<tid|->|bodyEntry=<tid>|recvCompletion=<tid>|sendCompletion=<tid>|handlerRecvHex=<hex>|handlerRecvLen=<n>|handlerSentHex=<hex>|handlerSentLen=<n>|clientSentHex=<hex>|clientSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|clientFailure=<none|kind:text>|serve=<ok|refused|none>|serveKind=<kind>|serveText=<text>|serveCloseFailure=<none|kind:text>|failure=<none|kind:text>|done=1
pa|scenario=PA2|controlAcceptedLoop=<tid|->|controlEntries=<n>|controlBodyRecvHex=<hex>|controlReplyHex=<hex>|controlClientRecvHex=<hex>|controlClientEof=<0|1>|controlClientFailure=<none|kind:text>|attemptAcceptedLoop=<tid|->|attemptEntries=<n>|attemptResult=<ok|refused|none>|attemptKind=<kind>|attemptText=<text>|attemptClientRecvHex=<hex>|attemptClientRecvLen=<n>|attemptClientEof=<0|1>|attemptClientFailure=<none|kind:text>|sharedAcceptedLoop=<tid|->|sharedEntries=<n>|sharedResult=<ok|refused|none>|sharedKind=<kind>|sharedText=<text>|sharedClientRecvHex=<hex>|sharedClientRecvLen=<n>|sharedClientEof=<0|1>|sharedClientFailure=<none|kind:text>|sharedCloseFailure=<none|kind:text>|attemptCloseFailure=<none|kind:text>|failure=<none|kind:text>|done=1
pa|scenario=PA3|controlAcceptedLoop=<tid|->|controlEntries=<n>|controlBodyRecvHex=<hex>|controlReplyHex=<hex>|controlClientRecvHex=<hex>|controlClientEof=<0|1>|controlClientFailure=<none|kind:text>|attemptAcceptedLoop=<tid|->|attemptEntries=<n>|attemptResult=<ok|refused|none>|attemptKind=<kind>|attemptText=<text>|attemptClientRecvHex=<hex>|attemptClientRecvLen=<n>|attemptClientEof=<0|1>|attemptClientFailure=<none|kind:text>|attemptCloseFailure=<none|kind:text>|failure=<none|kind:text>|done=1
pa|scenario=PA4|acceptedLoop=<tid|->|bodyEntries=<n>|firstResult=<ok|refused|none>|firstReceivedHex=<hex>|clientRecvHex=<hex>|clientEof=<0|1>|clientFailure=<none|kind:text>|secondResult=<ok|refused|none>|secondKind=<kind>|secondText=<text>|serveCloseFailure=<none|kind:text>|failure=<none|kind:text>|done=1
pa|scenario=PA5|controlAcceptedLoop=<tid|->|controlEntries=<n>|controlReplyHex=<hex>|controlClientRecvHex=<hex>|controlClientEof=<0|1>|controlClientFailure=<none|kind:text>|groupPinned=<0|1|->|groupAcceptedLoop=<tid|->|groupResult=<ok|refused|none>|groupKind=<kind>|groupText=<text>|groupEntries=<n>|groupClientRecvHex=<hex>|groupClientRecvLen=<n>|groupClientEof=<0|1>|groupClientFailure=<none|kind:text>|groupCloseFailure=<none|kind:text>|failure=<none|kind:text>|done=1
```

`acceptedLoop` is `Conn.acceptedLoopId?` read on the accepted connection, `ownerTid` the same check as the
route holds it, and `bodyEntry`/`recvCompletion`/`sendCompletion` are `IO.getTID` read inside the body at entry
and after a completed receive and send. `handlerRecvHex`/`handlerRecvLen` are the bytes the body read;
`handlerSentHex`/`handlerSentLen` name the fixed reply the body sends; `clientSentHex`/`clientSentLen` and
`clientRecvHex`/`clientRecvLen` are the peer's own record of what it sent and read. A `control`, `attempt` or
`shared` prefix binds that member to its own connection. `...CloseFailure` records a refused connection's
cleanup `Io.close` failure rather than discarding it.

## PA1 — the body and its completions stay on the accepting carrier

**Actor.** A downstream Lean consumer using public `Listener.accept` and `Conn.servePinned`, with one loopback
peer.

**Boundary.** One `Listener.accept` called from a caller-owned `Runtime.Spawn.spawnCallerLane`, followed by
`Conn.servePinned` on the accepted ordinary/exclusive connection.

**Given.** The peer connects and sends a fixed request, then reads to the end of stream.

**When.** The accepting route records the connection's accepting loop and calls `Conn.servePinned`; the body
enters, reads the peer's request, sends a fixed reply, and returns. The peer records its own bytes.

**Then.** `acceptedLoop` is present and `bodyEntry = recvCompletion = sendCompletion = acceptedLoop`: the body
entry and both completions ran on the thread that accepted this connection. The peer's sent bytes equal the
body's received bytes, and the fixed reply the body sends equals the peer's received bytes, each relation
binding the hex field and its length across the two records. Both directions are non-empty, `clientEof = 1`,
`serve = ok`, and `clientFailure`, `serveCloseFailure` and `failure` are all `none`.

**Why.** A server engine's accepted connection must keep its socket, child and cancellation work on the carrier
that admitted it; a body or completion that starts on another carrier performs owner-bound work on the wrong
one.

## PA2 — a foreign worker and a shared-root serve step are refused before body or socket work

**Actor.** The same consumer, with a control connection, a second ordinary accepted connection, and a
general shared-root serve task.

**Boundary.** The control is served on its caller-owned route. The second accepted connection is passed through
an in-process gate to worker 1 of the accepting executor, which calls `Conn.servePinned`. The control and
attempt connections have their own ordinary listener. The shared-root subcase uses a separate
`sharedExec`/`sharedListener`: that listener is bound and public `Listener.accept` runs on its real
caller/carrier loop, its peer connected before that accept, and the caller/carrier then hands the
already-accepted `Conn` to a general shared-root task, which calls `Conn.servePinned` and is refused. This is
the shared-root subcase of the same selector.

**Given.** The control and attempt connections use their own ordinary listener on worker 0: the control peer
connects and is served, and the attempt peer connects before its own accept, so which connection is which never
depends on accept order. The attempt peer holds silent. The shared-root subcase uses a separate
`sharedExec`/`sharedListener`; after the foreign-worker phase its peer connects, that listener is bound and
public `Listener.accept` runs on its real caller/carrier loop, and only the accepted `Conn` is handed to the
shared-root task.

**When.** The control connection is served, then the foreign-worker step calls `Conn.servePinned` and records
the outcome. For the shared-root subcase, the separate `sharedListener` is bound on its real caller/carrier loop
and that loop accepts the queued connection, then hands the already-accepted `Conn` to a general shared-root
task, which calls `Conn.servePinned`. Each refused connection is then closed.

**Then.** The control body ran once, read the fixed request, and its reply is exactly the peer's received bytes.
Both refusals have `attemptEntries = 0` and `sharedEntries = 0`, `attemptResult = sharedResult = refused`,
`attemptKind = sharedKind = userError`, an empty peer stream, `attemptClientEof = sharedClientEof = 1`, and
`attemptClientFailure = sharedClientFailure = none`: the wrapper refused the foreign step before body entry or
socket work, and the refused connections were closed cleanly. The shared-root connection records a present
`sharedAcceptedLoop` for the caller/carrier loop that bound the listener, and the shared-root continuation is
refused by the same wrapper because it is not authenticated as that accepting carrier. `attemptCloseFailure`,
`sharedCloseFailure`, `controlClientFailure`, `failure` and the staging fields are `none`.

**Why.** Pinning is only meaningful if a step that is not the accepting step is refused rather than served;
otherwise a foreign carrier runs the body while the connection believes it is pinned.

## PA3 — a different executor at the same worker index is refused

**Actor and boundary.** PA2's consumer and selector, with the second accepted connection handed to worker `0`
of a distinct executor.

**Given.** The control connection and the second connection are accepted sequentially from one ordinary listener
on worker 0, each peer connecting before its own accept. The accepting executor's worker 0 and the distinct
executor's worker 0 share a worker index but not an executor token; the accepting route retains the accepting
executor and worker.

**When.** The control is served on its route; the foreign-executor step calls `Conn.servePinned`, which names
the accepting executor.

**Then.** The control relation holds as in PA2. The attempt has `attemptEntries = 0`,
`attemptResult = refused`, `attemptKind = userError`, an empty peer stream and `attemptClientEof = 1`; the
wrapper refuses at the lane/executor validation despite the equal worker index, and `attemptCloseFailure` and
`attemptClientFailure` are `none`.

**Why.** A worker index is not an identity. Accepting a caller's index as proof would let a second executor's
carrier run owner-bound work for a connection it never accepted.

## PA4 — an already-served connection is refused without a second body entry

**Actor and boundary.** The public consumer accepts one ordinary connection on its caller-owned route and calls
`Conn.servePinned` twice with the retained accepting worker and supplied executor.

**Given.** The first serve runs the body, which reads the peer's request and answers with the fixed reply.

**When.** The second serve is attempted on the same connection.

**Then.** `bodyEntries = 1` — the body ran exactly once — `firstResult = ok`, `firstReceivedHex` is the fixed
request, `clientRecvHex` is the fixed reply, and `clientEof = 1`. `secondResult = refused` with
`secondKind = userError`, and `clientFailure`, `serveCloseFailure` and `failure` are all `none`.

**Why.** A second serve would run the body twice against one connection and double-publish its delivery route;
the refusal must leave the first serve's body count untouched.

## PA5 — Conn.servePinned refuses a direct group-listener connection

**Actor.** A downstream consumer that obtains a `Conn` from the public low-level group-listener accept surface
and invokes `Conn.servePinned` on it.

**Boundary.** One ordinary connection is accepted by public `Listener.accept` inside a caller-owned
`Runtime.Spawn.spawnCallerLane` and served as the positive control. A second connection is accepted directly from the
public group listener and offered to `Conn.servePinned`.

**Given.** The group listener is started on its own ephemeral loopback port; both peers are connected before the
accepts are offered, and the group peer holds silent.

**When.** The control is pinned and served on its route; the group-route connection is offered to the same
wrapper and then closed.

**Then.** The control body ran once, its reply is exactly the peer's received bytes, and the control peer reached
`eof = 1`. The group-route call has `groupEntries = 0`, `groupResult = refused`, `groupKind = userError`, an
empty peer stream, and `groupClientEof = 1`; `controlClientFailure`, `groupClientFailure` and
`groupCloseFailure` are all `none`. `groupPinned` is recorded as a diagnostic of the connection's
construction-time marker and is not asserted: the wrapper's observable refusal is the contract.

**Why.** A connection accepted from a group listener carries pinned-owner metadata and is not an ordinary
connection for this wrapper to serve.

## Command

Build the executable once in a clean checkout, then run one scenario:

```bash
nix develop -c lake build pinAcceptTest
nix develop -c bash tests/pin-accept.sh PA1
```

Substitute `PA2`, `PA3`, `PA4` or `PA5` for `PA1`. The fixture creates the ignored `.lake/packages` directory
itself when `lake-manifest.json` declares an empty package list, so a zero-package checkout needs no separate
package step; a manifest that declares packages still requires them resolved first. Exit 0 means the selected
scenario's record holds; exit 1 is the scenario's own assertion; exit 2 is a setup error — a missing executable
or manifest, a failed build, a caller that does not run or exceeds its watchdog, or an absent, repeated or
malformed record. The fixture builds only `pinAcceptTest`, runs it once for the selected scenario, and reads one
record.
