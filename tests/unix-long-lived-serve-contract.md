# Unix long-lived pinned serve contract

The subject is the additive long-lived listener-generic pinned serve route in `LeanIn.Runtime` and its
path-listener wrapper in `LeanIn.Net.Unix`: `Runtime.servePinnedListener` accepts one already-bound runtime
`Listener` on the caller's own carrier loop with a caller-supplied endpoint value, a `count? : Option Nat`, an
`announce` callback receiving the endpoint and `ListenerRoute`, and a `PinnedConn → Pinned Unit` body, returning
`IO (Except PinnedServeFailure Unit)`; `Unix.servePinnedListener` wraps it for a path `Unix.Listener`, announcing
the exact `ByteArray` path stored at bind with the listener's route and never querying or fabricating an IP
address. Both entries share the established serving lifecycle: pre-start refusals in the order `.nonOwner`,
`.unregisteredThread`, `.stoppedLane` before any announce, close or body; `count? = some 0` announces and returns
without accepting; `count? = some n` admits at most `n` connections; `count? = none` accepts until failure or
stop; each accepted connection's body runs on the accepting worker's owner lane with close-on-return and
close-on-failure; the listener closes exactly once after the drain; a Unix path listener's applied close unlinks
the bound path only when it still resolves to the bind's recorded identity; and a startup announce failure
propagates unchanged with a single listener rollback.

The scenarios drive the public entries with local Python `AF_UNIX` peers inside the fixture's temporary
directory, caller-owned marker files and one-shot events, and no live-clock elapsed assertion. No scenario
reaches a remote network service, a language model, or a live clock; a watchdog only bounds an invocation that
does not finish.

The driver is the temporary native executable built from `tests/unix-long-lived-serve-contract.lean`.
`tests/unix-long-lived-serve-contract.sh` builds the interpreter loader from
`LeanIn/Runtime/AtomicUInt64.c.o.export` plus `libnetuv.a`, builds `LeanIn.Net.Unix`, `LeanIn.Net.Pipe` and
`tcpClient`, compiles the driver source from stdin with `lake env lean --load-dynlib=… --stdin -c`, and links it
with `lake env leanc` against a copy of `.lake/build/bin/tcpClient.rsp` with `tcpClient`'s own root object
removed and the `LeanIn.Net.Unix` and `LeanIn.Net.Pipe` objects prepended. The driver writes its single record
line to a fixture-provided record file, so a scenario's stdout is not a record carrier. Nothing tracked is added
and no Lake target or executable changes.

Run one selector from the repository root:

```sh
nix develop -c bash tests/unix-long-lived-serve-contract.sh BASE
nix develop -c bash tests/unix-long-lived-serve-contract.sh UL1
nix develop -c bash tests/unix-long-lived-serve-contract.sh UL2
nix develop -c bash tests/unix-long-lived-serve-contract.sh UL3
nix develop -c bash tests/unix-long-lived-serve-contract.sh UL4
nix develop -c bash tests/unix-long-lived-serve-contract.sh UL5
nix develop -c bash tests/unix-long-lived-serve-contract.sh PROBE
```

## Exit status

| status | classification |
| --- | --- |
| `0` | the scenario's `Then` and same-run controls hold, or `PROBE`'s detector-validity control holds |
| `1` | the scenario's own `Then` failed, including a shape-valid record whose bound values disagree with the peer, control or expected relation, a driver that did not elaborate, or `BASE` observing the intended boundary present |
| `2` | setup only: unknown or missing selector, build/link/loader failure, missing `python3`, staging failure, missing/repeated/malformed record or field, a failed parser or detector self-control, or a failed fixture control |
| `3` | `BASE` confirmed the intended boundary absent with its compile probe, equivalent-exposure search and detector-validity control; no scenario record was produced |
| `124` | the subject outlived the bounded invocation (watchdog expiry; neither `Then` nor setup) |
| `137` | the subject was terminated by `SIGKILL` (neither `Then` nor setup) |

The invocation is bounded by `LEANIN_WATCHDOG` seconds (default `60`) and each build by
`LEANIN_BUILD_WATCHDOG` seconds (default `300`).

## Record grammar and strict parser

The driver writes exactly one line `ul|<SCENARIO>|k=v|k=v|...|done=1` to its fixture-provided record file. Each
Python peer writes `ulPeer|<SCENARIO>|k=v|...|done=1` lines to its stdout, captured by the fixture; the
detector-validity control writes `ulProbe|PROBE|k=v|...|done=1`. The fixture's strict parser requires exactly the
expected keys in the expected order, each as `key=value` with a nonempty value, a `[A-Za-z][A-Za-z0-9]*` key, no
duplicate, no extra field, no reordering, and a terminal `done=1`. A malformed or missing record or field is a
setup failure (`2`); a shape-valid record whose arm/value is inconsistent or whose values disagree with a peer,
control or expected relation is a `Then` failure (`1`).

Every scenario invocation runs the parser self-control: it accepts canonical driver, peer and probe records and
rejects a missing, duplicated, empty, reordered or extra field, a malformed key, a missing terminal `done=1` and
a terminal `done=0`. A false self-control is setup (`2`).

Outcome groups are encoded as four ordered fields `<prefix>Outcome`, `<prefix>Refusal`,
`<prefix>FailureKind`, `<prefix>FailureText`. The outcome is exactly `ok`, `refused`, `failed` or `io-error`:
`ok` carries `-/-/-`; `refused` carries one of `nonOwner`, `unregisteredThread`, `stoppedLane` and `-/-`;
`failed` carries `-`, `userError` or `otherError`, and the nonempty failure text; `io-error` carries the same as
`failed` for an outer exception escaping the call. An unknown arm or an arm/field mismatch is malformed and is
rejected before any `Then` assertion.

Exact ordered driver field sets per scenario:

- `UL1`: `loopOwnerTid callerTid announceCalls announcePathHex announcePathLen announceRoute serveOutcome
  serveRefusal serveFailureKind serveFailureText body1Runs body1EntryTid body1Parked body1ParkResult body1RecvTid
  body1SendTid body1RequestHex body1RequestLen body1SentHex body1SentLen body2Runs body2Entered body2EntryTid
  body2RecvTid body2SendTid body2RequestHex body2RequestLen body2SentHex body2SentLen overlap pathAbsentAfter
  rebindOutcome rebindPathMatches rebindPathHex rebindPathLen error done`
- `UL2`: `loopOwnerTid callerTid failLoopOwnerTid retServeOutcome retServeRefusal retServeFailureKind
  retServeFailureText retAnnounceCalls retAnnouncePathHex retAnnouncePathLen retAnnounceRoute retBodyRuns
  retBodyTid retRecvTid retSendTid retRequestHex retRequestLen retSentHex retSentLen retPathAbsent
  retRebindOutcome retRebindPathMatches retRebindPathHex retRebindPathLen failServeOutcome failServeRefusal
  failServeFailureKind failServeFailureText failAnnounceCalls failAnnouncePathHex failAnnouncePathLen
  failAnnounceRoute failBody1Runs failBody1Tid failBody1Parked failBody1RequestHex failBody1RequestLen
  failBody2Runs failBody2Tid failBody2Parked failBody2RequestLen failBodyRuns failRunsAtMarker
  failReturnedBeforeRelease failBody2DoneAtReturn failPathAbsent failRebindOutcome failRebindPathMatches
  failRebindPathHex failRebindPathLen error done`
- `UL3`: `loopOwnerTid callerTid serveAOutcome serveARefusal serveAFailureKind serveAFailureText aAnnounceCalls
  aAnnouncePathHex aAnnouncePathLen aAnnounceRoute aBodyRuns aPathExistsAfter rebindOutcome rebindPathMatches
  rebindPathHex rebindPathLen serveBOutcome serveBRefusal serveBFailureKind serveBFailureText bAnnounceCalls
  bAnnouncePathHex bAnnouncePathLen bAnnounceRoute bBodyRuns bPathExistsAfter bReplacementHex bReplacementLen
  error done`
- `UL4`: `loopOwnerTid callerTid announceCalls announcePathHex announcePathLen announceRoute serveOutcome
  serveRefusal serveFailureKind serveFailureText bodyRuns bodyEntryTid firstAwaitResult stoppingAtBodyReturn
  bodyPendingWhileStopped returnedBeforeRelease bodyDoneAtReturn stoppingAfter pendingAfter pathAbsentAfter error
  done`
- `UL5`: `loopOwnerTid callerTid helperTid probePathHex probePathLen probeSockNameHex probeSockNameLen
  probeOccupied probeCloseOutcome probeRebindOutcome probeRebindPathMatches probeRebindPathHex probeRebindPathLen
  nonOwnerOutcome nonOwnerRefusal nonOwnerFailureKind nonOwnerFailureText nonOwnerAnnounceCalls nonOwnerBodyRuns
  unboundOutcome unboundRefusal unboundFailureKind unboundFailureText unboundAnnounceCalls unboundBodyRuns
  unregisteredOutcome unregisteredRefusal unregisteredFailureKind unregisteredFailureText
  unregisteredAnnounceCalls unregisteredBodyRuns stoppedOutcome stoppedRefusal stoppedFailureKind stoppedFailureText
  stoppedAnnounceCalls stoppedBodyRuns announceFailureKind announceFailureText announceFailurePathHex
  announceFailurePathLen announceFailureAnnounceCalls announceFailureBodyRuns announceFailurePathAbsent
  announceFailureRebindOutcome announceFailureRebindPathMatches announceFailureRebindPathHex
  announceFailureRebindPathLen controlServeOutcome controlServeRefusal controlServeFailureKind
  controlServeFailureText controlAnnounceCalls controlAnnouncePathHex controlAnnouncePathLen controlAnnounceRoute
  controlBodyRuns controlBodyTid controlPathAbsent controlRebindOutcome controlRebindPathMatches
  controlRebindPathHex controlRebindPathLen error done`

Peer record field sets:

- Echo peers (`UL1` peer 1/2, `UL2` return peer and failure peers 1/2, `UL5` control peer, `PROBE`):
  `peer pathHex pathLen sentHex sentLen replyHex replyLen state done`.
- `UL4` peer: `peer pathHex pathLen stopSeen secondDone servedSeen first second third done`.

The detector-validity control record has `ulProbe|PROBE|role=detector-validity-control|result=ok|pathMatch=1|
bodyRuns=1|pathHex=…|pathLen=…|done=1`.

## BASE and PROBE selectors

`BASE` checks the tree the fixture sits in. It builds the Lean modules and loader, compiles a probe naming
`.check LeanIn.Runtime.servePinnedListener` and `.check LeanIn.Net.Unix.servePinnedListener` with the same
interpreter-loader invocation the scenario driver uses, and searches `LeanIn` for the literal
`servePinnedListener` plus an `awk` scan over `def` signatures in `LeanIn/Runtime/Net.lean` and
`LeanIn/Net/Unix.lean` for any definition taking `Listener` with `count?` and `announce`. It then runs a positive
search control over the existing serving entries (`Runtime.servePinned`, `Runtime.servePinnedJoin`,
`Conn.servePinned`, `serveShared`, `serveSingleOwner`, `serveRehomed`, and `Unix.servePinned`) and the
detector-validity control: a temporary public-API caller built and linked through the same compile/link/run
detector drives the existing fixed-`n` `Unix.servePinned` with one local Python `AF_UNIX` echo peer and emits a
strict `ulProbe|PROBE|` record. When the probe names are present or either search finds a match, `BASE` reports
`classification=present` and exits `1`; when both names are absent with `unknownIdentifier` diagnostics, the
searches are empty and every control holds, it prints the absence diagnostics, the search counts and the control
record and exits `3`. Extraction, search, compile or control failures exit `2`. `PROBE` runs the same
detector-validity control alone and exits `0` when it holds or `2` on setup failure.

## Scenarios

### UL1 — bounded listener-generic pinned serve accepts on the owner carrier loop and runs bodies on the accepting lane

**Actor:** a compiled LeanIn caller inside `Runtime.withCarrierLoop` on a fresh single-worker metered executor
plus two deterministic local Python `AF_UNIX` clients.

**Boundary:** public `Unix.servePinnedListener lp e hooks l (some 2) announce body` on a path listener bound with
`Unix.listener.bind` on that same loop.

**Given:** a fresh temporary socket path; `announce` records its received `ByteArray` path and `ListenerRoute`;
client 1 connects and sends `ul1-request-one\n`, client 2 connects and sends `ul1-request-two\n`; the first body
records its entry thread, parks on a public `PinnedConn.awaitLeaf` gate and signals a steward; the second body
records its entry and signals while the first is still parked; the steward then posts the first body's stored
resume callback through `Sched.Executor.pushPinnedOwnerRaw` over `Task.Item.ofAction`.

**When:** the route serves both connections and returns.

**Then:** result is `ok`; `announce` called exactly once with path bytes equal to the fixture path, the peers' own
recorded path, and route `exclusive` (no IP-address announcement); both body run counts are 1; both bodies'
entry, recv and send thread ids equal the loop owner tid and the caller tid; `overlap = 1` (the second body
entered while the first was still parked); each body's received length/hex equals its client's sent bytes, its
sent length/hex equals the peer's received bytes and its own received bytes, and each client connection ends
closed; after return the path is absent and rebinding the same path succeeds with `sockName` equal to the path.

**Why:** a long-lived listener-generic route must accept on the caller-owned carrier loop and launch each
accepted pinned body on the accepting lane without blocking acceptance on a parked body, while retiring and
rebinding the bound path cleanly.

**Limits:** one loop, one executor, two local peers; no throughput or timing assertion.

### UL2 — body return and body failure close connections; failure stops accepting, drains, and reports the typed failure

**Actor:** a compiled LeanIn caller running one return arm and one failure arm on separate fresh
`Runtime.withCarrierLoop` calls and one-worker metered executors, with deterministic local Python `AF_UNIX`
clients and caller-owned marker files.

**Boundary:** `Unix.servePinnedListener` with `count? = some 1` on a clean echo body, and (`some 1` replaced by
`none`, i.e. `count? = none`) on a body that fails after two connections have been admitted.

**Given:** the return-arm client sends `ul2-return-request\n` and reads to EOF. On the failure arm, client 1 sends
`ul2-fail-one\n` and client 2 sends `ul2-fail-two\n`; body 1 reads its request and parks on a public
`PinnedConn.awaitLeaf` gate; body 2 reads its request, records its entry and parks on an `awaitLeaf` gate while
body 1 is still parked; the steward resumes body 1, which writes the failure marker and throws
`IO.userError "ul2-body-failure"`; after client 1 observes its connection close, the steward records whether the
route already returned, resumes body 2, and the route drains and returns.

**When:** both arms run to return.

**Then:** return arm result is `ok`, `announce` called once with the exact path and `exclusive`, body ran once on
the loop owner tid, peer received the exact echoed bytes and ended closed, and the path is absent and rebindable.
Failure arm result is `failed` with kind `userError` and exact text `ul2-body-failure`, `announce` called once
with the exact path and `exclusive`, body 1 and body 2 each ran once on the loop owner tid, `failBodyRuns = 2`,
`failRunsAtMarker = 2` (no further body launched after the failure marker), both clients' connections ended
closed, `failReturnedBeforeRelease = 0`, `failBody2DoneAtReturn = 1` (the already-admitted second body drained to
its actual terminal before return), and the path is absent and rebindable after return.

**Why:** body return and failure must close their connections; a body failure must stop accepting, drain every
already-admitted body to its terminal, report the first typed failure, and still retire the listener exactly
once. The return arm is the same-run affirmative control that the body, echo and close detectors accept a clean
body on a fresh path before the failure-arm assertions are read.

**Limits:** two admitted connections on the failure arm; no raw-throw arm and no timing assertion.

### UL3 — listener close unlinks the bound path only by bind identity; `count? = some 0` announces and returns without accepting

**Actor:** a compiled LeanIn caller inside `Runtime.withCarrierLoop` on a fresh loop, with scripted announce and
body counters; no peer is needed beyond the filesystem controls.

**Boundary:** `Unix.servePinnedListener` with `count? = some 0` on two fresh temporary paths.

**Given:** path A is a normally bound path; on path B the caller unlinks the bound socket entry and creates a
regular file with the recorded content `ul3-replacement\n` while the listener is still live, before calling the
route.

**When:** the route runs `some 0` to return and apply listener close on each path.

**Then:** each call returns `ok`; `announce` called once per call with exact path bytes and `exclusive`; body run
count is 0 for each; path A is absent after the applied close (positive removal control); path B still exists
with exactly its replacement content and length (identity-mismatch preservation); a subsequent bind on path A
succeeds and its `sockName` reports path A exactly. The shell's path-presence detector is checked in the same
invocation against near-miss records claiming path A present or path B absent or changed.

**Why:** the applied close must remove only the identity the bind recorded, leaving a replacement entry at the
same name untouched, while `some 0` announces and returns without accepting and leaves the path reusable.

**Limits:** two paths, one replacement regular file; no directory replacement and no timing assertion.

### UL4 — stop-safe drain: accepted bodies reach their terminal, closed-admission connection closes with no body, listener closes once and path is unlinked

**Actor:** a compiled LeanIn caller inside `Runtime.withCarrierLoop` on a fresh one-worker executor, a dedicated
steward thread, and a deterministic local Python `AF_UNIX` client script with caller-owned flag files.

**Boundary:** `Unix.servePinnedListener lp e hooks l none announce body`; the steward calls `Sched.Executor.stop
e` while the first body is pending on a public owner-lane `PinnedConn.awaitLeaf` gate.

**Given:** connection 1 sends `ul4-first\n` and its body records entry and parks on a first stop-aware
`awaitLeaf`; the steward waits for body entry, calls `e.stop` and writes the stop flag; the client then opens
connection 2, sends `ul4-second\n`, reads it to close, writes the second-done flag, and waits for the served flag,
then reads connection 1 to close and attempts a third connection. The body's first await sees the stop's closed
error, records its stopping state, and parks on a second `awaitLeaf` whose register callback stores the resume
callback and signals the steward. The steward waits for that pending marker and the second-done flag, checks
whether the served flag is already present, and posts the stored resume callback through
`Sched.Executor.pushPinnedOwnerRaw 0` over `Task.Item.ofAction`.

**When:** the route drains and returns.

**Then:** result is `refused` with refusal `stoppedLane`; `announce` called once with the exact path and
`exclusive`; body ran once (`bodyRuns = 1`), its entry thread id equals the loop owner tid, its first await
result is `error`, and `stoppingAtBodyReturn = 1`; `bodyPendingWhileStopped = 1`; `returnedBeforeRelease = 0` and
`bodyDoneAtReturn = 1` (the serve returned only after the first body's terminal); connection 2 was accepted and
closed by the route with no body launched; connection 3 is refused; `pathAbsentAfter = 1`; `stoppingAfter = 1`,
`pendingAfter = 0`; `loopOwnerTid = callerTid`.

**Why:** stop during serve must drain every admitted body to its actual terminal through the owner-lane path
rather than releasing on the stop mark; a later accepted connection must close with no body, the listener must
close exactly once and unlink the path, and the typed stopped-lane refusal must be reported after the drain.

**Limits:** one stop, one admitted body and one closed-admission connection; no live-clock elapsed assertion.

### UL5 — pre-start refusals leave the supplied listener untouched; announce failure rolls the listener back once with the original error

**Actor:** a compiled LeanIn caller with a helper thread owning a probe carrier loop and a live probe path
listener, an owned but unregistered raw loop, an unbound loop, a fresh stopped executor, scripted announce/body
counters, and one deterministic local Python `AF_UNIX` client for the accepted control.

**Boundary:** public `Unix.servePinnedListener` with `count? = some 0` and the already-bound probe listener for
`.nonOwner` (helper-owned loop and unbound loop), `.unregisteredThread` (owned raw loop) and `.stoppedLane`
(stopped executor); on a live registered loop, an `announce` callback that records the path and raises
`IO.userError "ul5-announce-refused"`; and a live accepted control with `count? = some 1`.

**Given:** the probe listener stays open while all four refusals run; the helper then verifies that the probe
listener's `sockName` is still the exact probe path, that a bind at the probe path is occupied (so the listener
was not closed), then closes it, pumps the loop, and rebinds the same path cleanly.

**When:** each refusal, the announce-failure call and the accepted control execute.

**Then:** each pre-start refusal returns `refused` with the expected constructor, announce count 0 and body count
0; the probe listener is still bound/usable after the refusals (probe `sockName` exact, occupied bind = 1,
close and rebind succeed); the announce-failure call raises an `IO.Error` whose kind is `userError` and whose
text is exactly `ul5-announce-refused` with no cleanup error replacing or appended, its announce count is 1 and
body count 0, and after one no-op `Runtime.runOn` the path is absent and rebindable; the accepted control returns
`ok`, announces once with the exact path and `exclusive`, runs one body on the loop owner tid, and its path is
absent and rebindable after return.

**Why:** pre-start refusals must have no side effect on a caller-supplied listener, an announce failure must
propagate the original error and roll the bound listener back exactly once, and the same call must work on a
live loop for a live path with a real accepted connection.

**Limits:** one helper-owned probe listener and one live control; no timing assertion.

## Contract limits

- All peers are local `AF_UNIX` scripts inside the fixture's temporary directory; no remote network service,
  language model or live clock is used, and no scenario asserts elapsed time.
- The watchdog bounds each build and invocation; expiry is reported as `124` and never as a scenario outcome.
- A malformed, missing or repeated driver/peer record or field is setup (`2`); a shape-valid record whose bound
  values disagree with its peer, control or expected relation is the scenario's own `Then` failure (`1`).
- `BASE` and `PROBE` run the same compile/link/run detector as the scenarios against the existing public
  `Unix.servePinned` route; they do not record a scenario result and their failure is setup rather than `Then`.
