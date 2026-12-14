# The accepted-connection rehome contract

An accepted connection can be moved to a chosen carrier loop before any read or write. The connection's
descriptor is duplicated on the loop that owns it and adopted by the target, whose loop then owns and
services the socket; a successful move consumes the original handle and returns the moved `Conn`. An
already-used connection, a stopped or gone source or target loop, an unbound target loop, a target that
cannot admit the descriptor, and a descriptor that cannot be duplicated are reported as the step's
`IO.Error`. Success is reported only after the target's loop has applied the adoption.

This contract specifies twenty-three scenario records: RH1-RH16, RH18, RH19, RH20, RH21, RP2 and RP3, with
RH10a included. RH10a is a same-mode control over the public accept path; it is not part of the move surface.

The actor in every scenario is a runtime client holding a fresh accepted `Conn` and invoking the public
`Conn.rehome` route (RH1-RH14 and RH19), or, for RH19's pinned-route and delivery-stop subcases, a caller
holding a fresh `Conn` from public `Io.connectPinnedChecked` and requesting a target worker's stop through
the fixture's `LoopWorker.finish` control, or, for RH19's standalone-stop-after-the-handoff subcase, a
caller holding a fresh accepted `Conn` and running the target owner's public `CarrierLoop.stop` on its own
lane, or
holding a live listener whose carrier-thread registry entry was
replaced (RH15/RH16), or two public accepts admitted in a known order (RH18), or a distinct foreign thread
invoking the private fixture-local test-only alias in `LeanIn/Exe/RehomeTest.lean`, which wraps the existing
public `CarrierLoop.stop`, to reach the stop path of an owner-held loop (RH20), or a public downstream consumer
that accepts a fresh `Conn` from a plain listener and rehomes it before any I/O to a distinct target loop,
then calls public `Conn.servePinned` on the target owner's registered lane (RH21), or, for RP2, a runtime
client holding a plain listener bound on the default context, staging a default-pump failure through the
public test seam and invoking public `Conn.rehome` twice with default-context sources, or, for RP3, a runtime
client with a plain default-context listener, a gated target loop worker, two fresh default-source connections
for two moves, and a fresh default-source connection for the restart echo. The alias is a test seam,
not a public route. The boundary is one
`lake exe rehomeTest RH<N>` process driven by
`nix develop -c bash tests/rehome.sh RH<N>`. Each case uses real same-host loopback peers, real per-loop
executors, and in-process gates and latches; no scenario reaches an external network, a model, a live
clock, or a filesystem outside the process. A watchdog bounds a hang during setup.

The executable prints the values the public operations produced and exits 0 once its record is printed.
It asserts no relation itself; the shell fixture is what asserts the relations.

## Records

Each scenario prints exactly one `rh|scenario=RH<N>|...` record. Numeric fields are decimal, hex fields
are lower-case hexadecimal, and every hex byte field is paired with a decimal length; RH19's eight round
trips each carry `sent`/`read` and `reply`/`recv` hex fields with the matching decimal length fields, all
listed in its section. `-` is an absent thread identity or absent value, `none` is a value that was not
recorded, and `failure` is the scenario's own staging failure.

```
rh|scenario=RH1|sourceTid=<tid>|targetTid=<tid>|sourceParked=<0|1>|targetParked=<0|1>|sourceWakes=<n>|targetWakes=<n>|movedLoop=<tid|->|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientFailure=<none|kind:text>|sourceFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH2|sourceTid=<tid>|callerTid=<tid>|movedLoop=<tid|->|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|movedRecvHex=<hex>|movedRecvLen=<n>|requestLen=<n>|oldRecv=<ok|refused|none>|oldRecvKind=<kind>|oldRecvText=<text>|oldSend=<ok|refused|none>|oldSendKind=<kind>|oldSendText=<text>|closeFailure=<none|kind:text>|clientRecvHex=<hex>|clientEof=<0|1>|clientFailure=<none|kind:text>|sourceFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH3|targetTid=<tid>|firstReadHex=<hex>|firstReadLen=<n>|secondReadHex=<hex>|secondReadLen=<n>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|closeFailure=<none|kind:text>|clientSentLen=<n>|clientEof=<0|1>|clientFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH4|targetTid=<tid>|targetStopped=<0|1>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH5|targetTid=<tid>|acceptsStopped=<0|1>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientSentHex=<hex>|clientSentLen=<n>|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH6|targetTid=<tid>|maxSubmitExpected=<n>|fillSubmitted=<n>|targetQueueFull=<0|1>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientSentHex=<hex>|clientSentLen=<n>|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH7|targetTid=<tid>|fdLimit=<n>|finalConnectError=<EMFILE|text|ok>|finalConnectText=<text>|pendingAcceptsAtFail=<n>|fillConnected=<n>|targetAccepted=<n>|targetRetained=<n>|fillersHeldAtRehome=<n>|targetHeldAtRehome=<n>|allClientConnected=<n>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|fillersClosed=<n>|targetConnsClosed=<n>|targetReleased=<0|1>|fillResourcesReleased=<0|1>|clientSentHex=<hex>|clientSentLen=<n>|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH8|sourceTid=<tid>|sourceOwner=<tid|->|targetArgOwner=<tid|->|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientFailure=<none|kind:text>|sourceFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH9|targetTid=<tid>|written=<0|1>|writtenLen=<n>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|closeFailure=<none|kind:text>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|clientFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH10|targetTid=<tid>|maxConnExpected=<n>|filledSlots=<n>|targetQueueIdle=<0|1>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientSentHex=<hex>|clientSentLen=<n>|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH10a|targetTid=<tid>|maxConnExpected=<n>|filledSlots=<n>|acceptedAfterSlotReject=<n>|targetQueueIdle=<0|1>|slotAcceptOutcome=<ok|refused|none>|slotAcceptKind=<kind>|slotAcceptText=<text>|slotAcceptDone=<0|1>|slotAcceptReturnedConn=<0|1>|extraPeerConnected=<0|1>|slotPeerClosed=<0|1>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH11|sourceTid=<tid>|targetTid=<tid>|maxSubmitExpected=<n>|fillSubmitted=<n>|sourceParked=<0|1>|fillAfterParked=<0|1>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientSentHex=<hex>|clientSentLen=<n>|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|sourceFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH12|sourceTid=<tid>|targetTid=<tid>|sourceGone=<0|1>|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientFailure=<none|kind:text>|sourceFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH13|sourceTid=<tid>|targetTid=<tid>|movedLoop=<tid|->|close=<ok|refused|none>|closeKind=<kind>|closeText=<text>|closeMoveFirst=<ok|refused|none>|closeMoveFirstKind=<kind>|closeMoveFirstDone=1|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|rehomeMoveFirst=<ok|refused|none>|rehomeMoveFirstDone=1|admissionPending=<0|1>|clientSentHex=<hex>|clientSentLen=<n>|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|oldRecv=<ok|refused|none>|oldRecvKind=<kind>|oldRecvText=<text>|closeFirstClose=<ok|refused|none>|closeFirstCloseKind=<kind>|closeFirstDone=1|closeFirstRehome=<ok|refused|none>|closeFirstRehomeKind=<kind>|closeFirstRehomeText=<text>|closeFirstRehomeDone=1|client2RecvLen=<n>|client2Eof=<0|1>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|sourceFailure=<none|kind:text>|source2Failure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH14|sourceTid=<tid>|sourceOwner=<tid|->|targetOwner=<tid|->|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|clientSentHex=<hex>|clientSentLen=<n>|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|closeFailure=<none|kind:text>|clientFailure=<none|kind:text>|sourceFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH15|ownerTid=<tid>|acceptOutcome=<ok|refused|none>|acceptKind=<kind>|acceptText=<text>|acceptDone=<0|1>|abortFailure=<none|kind:text>|sourceFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH16|ownerTid=<tid>|acceptRawOutcome=<ok|refused|none>|acceptRawKind=<kind>|acceptRawText=<text>|acceptRawDone=<0|1>|acceptRawFailure=<none|kind:text>|abortFailure=<none|kind:text>|sourceFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH18|targetTid=<tid>|firstAcceptPeerTag=<text>|secondAcceptPeerTag=<text>|firstAcceptHex=<hex>|secondAcceptHex=<hex>|firstAcceptOutcome=<ok|refused|none>|secondAcceptOutcome=<ok|refused|none>|peerSentAHex=<hex>|peerSentBHex=<hex>|clientFailureA=<none|kind:text>|clientFailureB=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RH19|targetTid=<tid>|maxConn=<n>|preApplyPending=<0|1>|preCancelKind=<kind>|preCancelText=<text>|clientSentHex=<hex>|sourceReadHex=<hex>|sourceSentHex=<hex>|clientRecvHex=<hex>|clientSentLen=<n>|sourceReadLen=<n>|sourceSentLen=<n>|clientRecvLen=<n>|fillConnected=<n>|targetAccepted=<n>|targetRetained=<n>|postCommitSourceDrove=<0|1>|postCommitTargetDrove=<0|1>|taskPendingAtCancel=<0|1>|postCommitCancelResult=<none|ok|kind>|postCommitMovedLoop=<tid|->|postCommitSentHex=<hex>|postCommitReadHex=<hex>|postCommitReplyHex=<hex>|postCommitRecvHex=<hex>|postCommitSentLen=<n>|postCommitReadLen=<n>|postCommitReplyLen=<n>|postCommitRecvLen=<n>|reuseSourceTid=<tid>|reuseTargetTid=<tid>|reuseSourceDrove=<0|1>|reuseTargetDrove=<0|1>|reuseCommitDrove=<0|1>|reuseAcceptDrove=<0|1>|reuseTaskPendingAtCancel=<0|1>|reuseAcceptOutcome=<ok|refused|none>|reuseAcceptKind=<kind>|reuseAcceptText=<text>|reuseAcceptDone=<0|1>|reuseAcceptReturnedConn=<0|1>|reuseAcceptLoop=<tid|->|reuseCancelResult=<none|ok|kind>|reuseMovedLoop=<tid|->|reuseSentHex=<hex>|reuseReadHex=<hex>|reuseReplyHex=<hex>|reuseRecvHex=<hex>|reuseSentLen=<n>|reuseReadLen=<n>|reuseReplyLen=<n>|reuseRecvLen=<n>|reuseAcceptCloseFailure=<none|kind:text>|reuseCloseFailure=<none|kind:text>|reuseFailure=<none|kind:text>|teardownSourceDrove=<0|1>|teardownTargetDrove=<0|1>|teardownTaskPending=<0|1>|teardownSourceFinished=<0|1>|teardownResult=<none|ok|kind>|teardownMovedLoop=<tid|->|teardownSentHex=<hex>|teardownReadHex=<hex>|teardownReplyHex=<hex>|teardownRecvHex=<hex>|teardownSentLen=<n>|teardownReadLen=<n>|teardownReplyLen=<n>|teardownRecvLen=<n>|teardownWorkerFailure=<none|kind:text>|teardownCloseFailure=<none|kind:text>|targetAbortSourceDrove=<0|1>|targetAbortTargetDrove=<0|1>|targetAbortTaskPendingAtTeardown=<0|1>|targetAbortWorkerFinished=<0|1>|targetAbortTaskPendingAfterTargetFinish=<0|1>|targetAbortWorkerFinishedBeforeResult=<0|1>|targetAbortResult=<none|ok|refused>|targetAbortKind=<kind>|targetAbortText=<text>|targetAbortPeerEof=<0|1>|targetAbortWorkerFailure=<none|kind:text>|targetAbortPeerFailure=<none|kind:text>|targetAbortCloseFailure=<none|kind:text>|pinnedSourceTid=<tid>|pinnedTargetTid=<tid>|pinnedPinsBefore=<0|1>|pinnedPinsAfter=<0|1>|pinnedRouteBeforeTid=<tid|->|pinnedRouteAfterTid=<tid|->|pinnedRouteFailure=<none|kind:text>|pinnedResult=<none|ok|kind>|pinnedMovedLoop=<tid|->|pinnedSentHex=<hex>|pinnedReadHex=<hex>|pinnedReplyHex=<hex>|pinnedRecvHex=<hex>|pinnedSentLen=<n>|pinnedReadLen=<n>|pinnedReplyLen=<n>|pinnedRecvLen=<n>|pinnedCloseFailure=<none|kind:text>|pinnedPeerFailure=<none|kind:text>|stopSourceTid=<tid>|stopTargetTid=<tid>|stopTaskPendingAtRequest=<0|1>|stopHeldAtRequest=<0|1>|stopRequestIssued=<0|1>|stopResult=<none|ok|kind>|stopMovedLoop=<tid|->|stopRouteTid=<tid|->|stopRouteFailure=<none|kind:text>|stopWorkerFinished=<0|1>|stopWorkerFailure=<none|kind:text>|stopBeforeSourceTid=<tid>|stopBeforeTargetTid=<tid>|stopBeforeSourceDrove=<0|1>|stopBeforeTargetDrove=<0|1>|stopBeforeTaskPendingAtRequest=<0|1>|stopBeforeStopStarted=<0|1>|stopBeforeStopPendingBeforeRelease=<0|1>|stopBeforeStopSettledAfterRelease=<0|1>|stopBeforeResult=<none|ok|refused>|stopBeforeMovedLoop=<tid|->|stopBeforeKind=<kind>|stopBeforeText=<text>|stopBeforePeerEof=<0|1>|stopBeforePeerFailure=<none|kind:text>|stopBeforeCloseFailure=<none|kind:text>|parkTargetTid=<tid|->|parkedAck=<0|1>|parkTaskPendingAtCancel=<0|1>|parkCancelIssued=<0|1>|parkPendingAfterCancel=<0|1>|parkGateReleased=<0|1>|parkTaskSettled=<0|1>|parkResult=<none|ok|refused>|parkMovedLoop=<tid|->|parkSentHex=<hex>|parkReadHex=<hex>|parkReplyHex=<hex>|parkRecvHex=<hex>|parkSentLen=<n>|parkReadLen=<n>|parkReplyLen=<n>|parkRecvLen=<n>|parkCloseFailure=<none|kind:text>|parkPeerFailure=<none|kind:text>|postCancelResult=<none|ok|kind>|postCancelMovedLoop=<tid|->|movedSentHex=<hex>|movedReadHex=<hex>|movedReplyHex=<hex>|clientReplyHex=<hex>|movedSentLen=<n>|movedReadLen=<n>|movedReplyLen=<n>|clientReplyLen=<n>|pumpBefore=<some tid|none>|pumpAfterClose=<some tid|none>|defaultMovedLoop=<tid|->|defaultClientSentHex=<hex>|defaultMovedReadHex=<hex>|defaultMovedSentHex=<hex>|defaultClientRecvHex=<hex>|defaultClientSentLen=<n>|defaultMovedReadLen=<n>|defaultMovedSentLen=<n>|defaultClientRecvLen=<n>|preFailure=<none|kind:text>|postFailure=<none|kind:text>|defaultFailure=<none|kind:text>|closeFailure=<none|kind:text>|postCloseFailure=<none|kind:text>|defaultCloseFailure=<none|kind:text>|workerFailures=<none|kind:text,...>|failure=<none|kind:text>|done=1
rh|scenario=RH20|ownerTid=<tid>|callerTid=<tid>|heldBefore=<n>|parkedBefore=<n>|stopOutcome=<ok|refused|none>|stopKind=<kind>|stopText=<text>|ownerCleanup=<ok|refused|none>|ownerCleanupKind=<kind>|ownerCleanupText=<text>|ownerFinished=<0|1>|heldAfter=<n>|parkedAfter=<n>|failure=<none|kind:text>|done=1
rh|scenario=RH21|sourceTid=<tid>|targetTid=<tid>|listenerLoop=<tid|->|acceptedBefore=<tid|->|rehome=<ok|refused|none>|rehomeKind=<kind>|rehomeText=<text>|movedLoop=<tid|->|serve=<ok|refused|none>|serveKind=<kind>|serveText=<text>|pinnedLoop=<tid|->|bodyEntries=<n>|bodyEntryTid=<tid|->|serverReadHex=<hex>|serverReadLen=<n>|serverSentHex=<hex>|serverSentLen=<n>|clientSentHex=<hex>|clientSentLen=<n>|clientRecvHex=<hex>|clientRecvLen=<n>|clientEof=<0|1>|clientFailure=<none|kind:text>|closeFailure=<none|kind:text>|sourceFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RP2|targetTid=<tid>|pumpBefore=<none|some tid>|pumpAfterFault=<none|some tid>|echoRound=<0|1>|echoFailure=<none|kind:text>|rehome1Cell=<resolved|pending>|rehome1=<ok|refused|none>|rehome1Kind=<kind>|rehome1Text=<text>|rehome2Cell=<resolved|pending>|rehome2=<ok|refused|none>|rehome2Kind=<kind>|rehome2Text=<text>|movedLoop=<tid|->|movedReadHex=<hex>|movedReadLen=<n>|movedReplyHex=<hex>|movedReplyLen=<n>|movedPeerSentHex=<hex>|movedPeerSentLen=<n>|movedPeerRecvHex=<hex>|movedPeerRecvLen=<n>|oldProbed=<0|1>|oldReadHex=<hex>|oldReadLen=<n>|oldReplyHex=<hex>|oldReplyLen=<n>|oldPeerSentHex=<hex>|oldPeerSentLen=<n>|oldPeerRecvHex=<hex>|oldPeerRecvLen=<n>|movedCloseFailure=<none|kind:text>|oldCloseFailure=<none|kind:text>|movedPeerFailure=<none|kind:text>|oldPeerFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
rh|scenario=RP3|targetTid=<tid>|callerTid=<tid>|pumpBefore=<none|some tid>|pumpAfterFault=<none|some tid>|echoRound=<0|1>|echoFailure=<none|kind:text>|rehome1Cell=<resolved|pending>|rehome1=<ok|refused|none>|rehome1Kind=<kind>|rehome1Text=<text>|rehome2Cell=<resolved|pending>|rehome2=<ok|refused|none>|rehome2Kind=<kind>|rehome2Text=<text>|restartCell=<resolved|pending>|restartEcho=<ok|refused|none>|restartEchoKind=<kind>|restartEchoText=<text>|restartMovedLoop=<tid|->|restartReadHex=<hex>|restartReadLen=<n>|restartReplyHex=<hex>|restartReplyLen=<n>|restartPeerSentHex=<hex>|restartPeerSentLen=<n>|restartPeerRecvHex=<hex>|restartPeerRecvLen=<n>|restartPeerEof=<0|1>|restartPeerFailure=<none|kind:text>|restartCloseFailure=<none|kind:text>|targetLive=<0|1>|peerCell=<resolved|pending>|peerEof=<0|1>|peerFailure=<none|kind:text>|peerCloseFailure=<none|kind:text>|targetFailure=<none|kind:text>|failure=<none|kind:text>|done=1
```

`sourceTid`, `targetTid` and `callerTid` are the loop workers' and the caller's `IO.getTID` readings.
`movedLoop` is `Conn.acceptedLoopId?` read on the moved connection. `sourceOwner` and `targetArgOwner`
are read independently: the accepted connection's recorded loop owner and the owner of the exact loop
value passed as the target argument. `maxConnExpected` and `maxSubmitExpected` are the capacities the
shell derived from `c/netuv.c`; the fixture never carries a Lean copy. RH10's `filledSlots` is the
number of live accepted `Conn`s the target's public listener returned and the fixture retained;
`targetQueueIdle` is the observation that the target owner has parked with no queued work left after
those accepts. RH6's `fillSubmitted` is the number of submissions the target owner queued before its
submission call refused more, and `targetQueueFull` records that refusal. RH11's `sourceParked` is
published by the source worker itself from inside the blocking gate it holds, before the separate
caller fills anything; `fillAfterParked` records that the caller filled the source context to
`MAX_SUBMIT - 1` only after awaiting that acknowledgement. RH13's `admissionPending` records that the
public move's completion cell was still unresolved after its launch barrier while the source owner was
gated; `closeMoveFirst*` and `rehomeMoveFirst*` are the rehome-admitted-first subcase, `closeFirst*` is
the close-admitted-first subcase, and `client2RecvLen`/`client2Eof` are the no-data peer's stream.

RH7's `fdLimit` is the process's soft descriptor limit, which the shell lowers to 256.
`finalConnectError` is `EMFILE` when the final public connect failed with that errno (its full text is
`finalConnectText`). `pendingAcceptsAtFail` is the number of public accept tasks still outstanding when
that connect was attempted. `fillConnected` counts the completed public `Io.connect` calls that were
paired with a completed target `Listener.accept`; `targetAccepted` and `targetRetained` count the accepts
and the accepted `Conn`s kept open through the move. `fillersHeldAtRehome` and `targetHeldAtRehome` are
the clients and accepted `Conn`s still open at the move attempt; `allClientConnected` is every client
the fill's connects produced. `fillersClosed` and `targetConnsClosed` count the explicit closes after the
refusal; `targetReleased` records that the target owner finished, and `fillResourcesReleased` that both
counts equal the sets that were held.

RH10a's `extraPeerConnected` records that the extra public peer's connect completed, and
`acceptedAfterSlotReject` is the retained count plus any connection the fresh accept returned.
RH14's `targetOwner` is `-` for the never-bound target, which is the public observation that the loop
has no owner; `sourceOwner` is the owner of the already-bound source loop read through the same public
`CarrierLoop.ownerTid?`, so the same getter reports a present owner in the same run. RH15's and RH16's
`abortFailure` records only the abort control itself failing; a completed typed refusal carries no `Conn`,
so there is no returned-connection marker to record.

RH19's `reuse*` fields are its source-slot-reuse subcase, recorded between the post-commit cancellation and
the source-worker teardown. `reuseSourceTid` and `reuseTargetTid` are the source and target loop workers.
`reuseSourceDrove`, `reuseTargetDrove`, `reuseCommitDrove` and `reuseAcceptDrove` record the ordered drives:
the `SUB_REHOME` apply that queues the duplicated descriptor, the target's `SUB_REHOME_FD` apply that admits
the commit, the source's `SUB_REHOME_COMMIT` apply whose poll runs the source close, and the later drive that
processes the replacement accept into the freed slot. `reuseTaskPendingAtCancel` records that the public task
cell was still unresolved immediately before the cancellation. `reuseAcceptOutcome` is the replacement
public accept's outcome — `ok` when it returns a connection, `refused` with `reuseAcceptKind`/`reuseAcceptText`
when it fails — `reuseAcceptDone` that it completed,
`reuseAcceptReturnedConn` that it returned a `Conn`, and `reuseAcceptLoop` that connection's
`Conn.acceptedLoopId?`; `reuseAcceptCloseFailure` is that connection's own close. `reuseCancelResult`,
`reuseMovedLoop`, the `reuseSentHex`/`reuseReadHex`/`reuseReplyHex`/`reuseRecvHex` and `*Len` fields and
`reuseCloseFailure` are the same task cell's selected outcome, the moved connection's loop, its target round
trip and its own close, and `reuseFailure` is the original peer's exchange failure.

RH19's `teardown*` fields are its source-worker-teardown subcase. `teardownSourceDrove` and
`teardownTargetDrove` record the same ordered source-then-target drive gate as `postCommitSourceDrove`
and `postCommitTargetDrove`, and `teardownTaskPending` records that the public task cell was still
unresolved immediately before the source worker's stop was requested. `teardownSourceFinished` records
the worker's own exit and `teardownWorkerFailure` the failure that exit reported. `teardownResult` is the
cell's selected outcome, `teardownMovedLoop` the moved connection's `Conn.acceptedLoopId?`, the
`teardown*SentHex`/`ReadHex`/`ReplyHex`/`RecvHex` and `*Len` fields its target round trip, and
`teardownCloseFailure` only the moved connection's close. None of these is reused by the post-commit
cancellation case, whose fields are `postCommit*`.

RH19's `pinned*` fields are its pinned-outbound-route subcase. Its source is a fresh `Conn` from public
`Io.connectPinnedChecked`, pinned to a distinct source loop's owner lane (`pinnedSourceTid`), and its target
is a distinct loop worker (`pinnedTargetTid`); the two are equality-only thread ids. `pinnedPinsBefore` and
`pinnedPinsAfter` are public `Conn.pinsOwner?` before the move and on the moved `Conn`.
`pinnedRouteBeforeTid` and `pinnedRouteAfterTid` are the thread ids the public `Conn.deliverOnOwner` callback
ran on before the move and on the moved `Conn` (`-` when a delivery did not run), and `pinnedRouteFailure`
records only a `deliverOnOwner` failure. `pinnedResult` is the move cell's selected outcome,
`pinnedMovedLoop` the moved connection's `Conn.acceptedLoopId?`, the `pinnedSentHex`/`pinnedReadHex`/
`pinnedReplyHex`/`pinnedRecvHex` and `*Len` fields its target round trip on the `Conn` the cell returned,
`pinnedCloseFailure` that connection's own close, and `pinnedPeerFailure` the peer's exchange failure.

RH19's `stop*` fields are its delivery-stop subcase, whose source is likewise a fresh pinned outbound `Conn`
on a distinct source loop's owner lane (`stopSourceTid`) and whose target is a distinct loop worker
(`stopTargetTid`). `stopTaskPendingAtRequest` records that the public task cell was unresolved when the stop
request was made, `stopHeldAtRequest` that the held caller continuation was still unreleased at that moment,
and `stopRequestIssued` that the fixture's `LoopWorker.finish` request had then been issued. `stopResult`
and `stopMovedLoop` are that same continuation's selected outcome and the moved connection's
`Conn.acceptedLoopId?`; `stopRouteTid` is the thread id the public `Conn.deliverOnOwner` callback ran on
after the held-continuation latch is released and before the reservation is released (`-` when it did not
run), and `stopRouteFailure` only that delivery's failure.
`stopWorkerFinished` records the worker's own exit and `stopWorkerFailure` the failure that exit reported.
The subcase asserts no round trip after the stop: public I/O parks while the drain owns the target gate, so
its record carries no I/O hex or length field. The stopped-target observable is the target-worker-teardown
subcase's `targetAbortResult = refused` with `targetAbortPeerEof = 1`, not a post-stop I/O probe. None of
these is shared with the source- or target-teardown subcases.

RH19's `stopBefore*` fields are its standalone-stop-after-the-handoff subcase. `stopBeforeSourceTid` and
`stopBeforeTargetTid` are the source and target loop workers, and `stopBeforeSourceDrove`/
`stopBeforeTargetDrove` record the ordered source-then-target public `CarrierLoop.driveOnce` calls that
queue the handoff and admit the commit. `stopBeforeTaskPendingAtRequest` records that the public task cell
was unresolved before the stop. `stopBeforeStopStarted` records that the target owner's public
`CarrierLoop.stop` call had started; `stopBeforeStopPendingBeforeRelease` records that the nonblocking
`Join.value?` reading of the same public stop-completion cell was `none` while the caller latch was still
held, and `stopBeforeStopSettledAfterRelease` that the same cell was settled once the caller had been
released, which is the affirmative control for that pending sample. `stopBeforeResult`/`stopBeforeKind`/
`stopBeforeText` are the post-release reading of the original rehome task's public cell with `Join.value?`,
and `stopBeforeMovedLoop` is the moved connection's `Conn.acceptedLoopId?`, compared with
`stopBeforeTargetTid` when the result is `ok`. `stopBeforePeerEof` is the peer's end-of-stream read after
the fixture's later loop teardown, and `stopBeforePeerFailure`/`stopBeforeCloseFailure` record only the
peer's exchange and close failures; that end-of-stream bit does not identify which native descriptor closed
first.

RH19's `park*` fields are its composed park-then-cancel subcase, whose source is a fresh public
`Listener.accept` `Conn` and whose target is a distinct loop worker (`parkTargetTid`), with an in-process
loopback peer for the target round trip. The composed task rehomes the connection and, once `.ok moved`
reaches that continuation, resolves a public `Task.Join` named `parked` and then awaits a separate,
unresolved public `Task.Join` gate. `parkedAck` records that the controller awaiting `parked` on the same
one-worker shared FIFO received it, which can happen only after the composed item has registered the gate
waiter and returned. `parkTaskPendingAtCancel` and `parkPendingAfterCancel` record that the same public task
cell read `none` with `Join.value?` immediately before and after the public `Task.Task.cancel` returned;
`parkCancelIssued` records that the cancellation was then issued, and `parkGateReleased` that the gate was
resolved afterwards. The controller then awaits that same cell with public `Task.Async.await`, which returns
once the admitted terminal continuation has run or scheduled its publisher; `parkTaskSettled` records that
this await returned. Only after it returns does the fixture read the cell again with `Join.value?` and select
`parkResult` from that reading (`ok` for the move, `refused` for a cancellation or refusal, `none` if the
cell is still unresolved), with `parkMovedLoop` the moved connection's `Conn.acceptedLoopId?`. The
`parkSentHex`/`parkReadHex`/`parkReplyHex`/`parkRecvHex` and `*Len` fields are that returned Conn's target
round trip, `parkCloseFailure` its own close, and `parkPeerFailure` the peer's exchange failure. The eventual
await observes publication without assuming which queued item performs it.

RH19's `targetAbort*` fields are its target-worker-teardown subcase, distinct from both `postCommit*`
and `teardown*`. `targetAbortSourceDrove` and `targetAbortTargetDrove` record the same ordered
source-then-target drive gate as the other two subcases. `targetAbortTaskPendingAtTeardown` records that
the public task cell was still unresolved immediately before the target worker's finish was requested,
and `targetAbortTaskPendingAfterTargetFinish` that it was still unresolved once that worker had finished
and been joined. `targetAbortWorkerFinished` records the target worker's own exit and
`targetAbortWorkerFailure` the failure that exit reported; `targetAbortWorkerFinishedBeforeResult`
records that the worker's finish was observed before the source was released and the public result read.
`targetAbortResult` is the cell's selected outcome, with `targetAbortKind`/`targetAbortText` its typed
refusal, `targetAbortPeerEof` the peer's end-of-stream read after the source commit,
`targetAbortPeerFailure` that read's failure, and `targetAbortCloseFailure` only the fixture peer
connection's own close.

RH20's `heldBefore` and `parkedBefore` are the same executor's held-work and parked-waiter readings in
the same run before cleanup: `heldBefore` is read while one queued no-op item is held, and `parkedBefore`
once that item has completed and the owner executor is parked. Both are positive controls for the two
counters the scenario later reads at zero, so their exact positive values are not asserted. `stopOutcome`,
`stopKind` and `stopText` are the foreign thread's stop result; a refusal is `stopOutcome = refused` with
`stopKind = userError` and the owner-required text. `ownerCleanup` is the owner thread's own stop and
release outcome after it is released; success is `ownerCleanup = ok` with `ownerCleanupKind = ok` and
`ownerCleanupText = -`, while a failure is `ownerCleanup = refused` with its kind and text.
`ownerFinished` records that the owner thread was joined. `heldAfter` and `parkedAfter` are the same
executor's held-work and parked-waiter readings after that join. The scenario creates no listener and no
connection, so no adopted handle is held.

RH21's `sourceTid` is the source loop worker's thread id and `targetTid` the target carrier loop's own bound
owner (`CarrierLoop.ownerTid?`) captured inside `Runtime.withCarrierLoop`. `listenerLoop` is the plain
listener's `Listener.acceptedLoopId?` and `acceptedBefore` the accepted connection's `Conn.acceptedLoopId?`
before the move; both name the source loop as the affirmative control for the moved-loop observation.
`movedLoop` is `Conn.acceptedLoopId?` on the connection `Conn.rehome` returned, `serve` the public
`Conn.servePinned` call's outcome, `pinnedLoop` the handler's `PinnedConn.acceptedLoopId?`, and `bodyEntryTid`
the thread id recorded at handler entry; `bodyEntries` is the handler entry count. `serverReadHex`/
`serverReadLen` are the bytes the handler read from the peer and `serverSentHex`/`serverSentLen` the literal
reply passed to `PinnedConn.send`; `clientSentHex`/`clientSentLen`, `clientRecvHex`/`clientRecvLen` and
`clientEof` are the loopback peer's own record. `closeFailure` records a refused cleanup close of a connection
whose `servePinned` was refused, and `sourceFailure` the source loop worker's exit failure.

RP2's `targetTid` is the target loop worker's thread id and `pumpBefore` is the public `Io.pumpTid?`
reading after the echo round trip (`some <tid>`) and before the staged fault; `pumpAfterFault` is the same
reading after the pump's exit (`none`). `echoRound` records that the default-context echo round trip
completed with the fixed bytes in both directions and `echoFailure` only its peer or close failure.
`rehome1Cell` and `rehome2Cell` are the same non-blocking `Task.Join.value?`-isSome detector read after
move #2 completes, reported as `resolved` or `pending`; move #2's settled cell is the affirmative control
for that detector, so move #1's reading is not an unexercised detector. `rehome1`, `rehome1Kind` and
`rehome1Text` are move #1's public task cell outcome, carrying the typed
`Io.rehome: the default loop's pump failed before the move settled:` prefix when the pump failure settled
it. `rehome2`, `rehome2Kind` and `rehome2Text` are move #2's outcome, `movedLoop` its moved connection's
`Conn.acceptedLoopId?`, and the `movedRead*`/`movedReply*`/`movedPeerSent*`/`movedPeerRecv*` fields its
target round trip, binding the request and reply bytes each side saw. `oldProbed` records whether move #1's
cell resolved and the original connection was probed; the `old*` fields are that connection's own
request/reply round trip after the rollback, bound on both sides the same way. `movedCloseFailure`,
`oldCloseFailure`, `movedPeerFailure`, `oldPeerFailure`, `targetFailure` and `failure` are `none` when the
scenario completes cleanly.

RP3's `targetTid` is the target loop worker's thread id and `callerTid` is the caller's `IO.getTID` reading,
which is also the caller-owned carrier loop's owner named by `restartMovedLoop = Conn.acceptedLoopId?` on the
restart-moved connection. `pumpBefore` and `pumpAfterFault` are the public `Io.pumpTid?` readings before the
fault and after the pump's exit (`some <tid>` then `none`). `echoRound` and `echoFailure` record the default
pump's sync echo round trip. `rehome1Cell` and `rehome2Cell` are the same non-blocking `Task.Join.value?`
detector read after the pump exits, and `rehome1`/`rehome2` with their kind and text fields are the cells'
outcomes, each carrying the typed `Io.rehome: the default loop's pump failed before the move settled:`
prefix. `restartCell` is that same detector read on the restart rehome's public task cell, which settles on
both the fixed and cut trees; `restartEcho` is the restart move plus its echo round trip outcome, and its
`restartEchoKind`/`restartEchoText` carry the `Io.rehome: the default loop's driver could not be restarted:`
rethrow on the cut tree. The `restartRead*`/`restartReply*`/`restartPeerSent*`/`restartPeerRecv*` fields bind
the restart round trip on both sides to the peer's own record and the shell-derived literals, with
`restartPeerEof`, `restartPeerFailure` and `restartCloseFailure` for the peer and moved close. `targetLive`
records that the target loop still has its bound owner after the gated close drive; `peerCell` and `peerEof`
are the first connection's peer read detector and end-of-stream observation, non-blocking so the scenario
completes on both trees, with `peerFailure` and `peerCloseFailure` for that peer. `targetFailure` and
`failure` are stale fixture or target-worker failures.

## Limits

Thread identities are thread ids, not worker indexes, and are compared only by equality. A refusal is
asserted as `rehome=refused` with `rehomeKind=userError`: the public route reports every refusal as
`IO.Error.userError`. RH10 additionally requires the refusal text to name the missing connection slot
rather than the submission queue, because the two capacity boundaries are otherwise indistinguishable
from the record. RH10 does not inspect native occupancy: its fullness comes from the accepted `Conn`s
the public listener returned and retained, and the record carries no native probe. RH6 and RH11 fill
the target and source submission queues through the runtime's submission calls as fixture setup, never
as the scenario action.

RH5, RH6 and RH10 assert the exact request and reply bytes in both directions; they make no end-of-stream
claim about the peer, and `clientEof` in their records is informational only. The source connection's
continued usability is the round trip itself, bound operand by operand to its literal and length.

RH13's `admissionPending` is the public EAsync suspension barrier, not a post-handoff close race: a
launch barrier is queued after the move's first step and the move's completion cell is still unresolved
while the source owner is gated, so the close is attempted after source admission and before handoff.
The two orders are deterministic gate-and-barrier cases, not a scheduler race.

RH15 and RH16 replace the listener's registry entry from the same carrier thread while the first
listener stays live and unstopped. `registerCarrierLoop` documents one loop per thread and replaces by
thread id, so this is a reachable stale-registry state, not a claim that two loops per thread are
supported. No peer is used: the public accept is started first, a caller-side FIFO barrier follows its
initial step, and the actor then aborts the listener.

RH18 holds the target owner outside native polling while two public accepts are admitted in order, then
connects uniquely tagged peers A and B, releases the owner, and reads the tag each accepted connection
received. It preserves the existing admission order for the current owner queue; it is not a broader
new ordering promise. The peers' connects are awaited before release, so the connection order is known
and the assertion does not depend on which thread wins.

## RH1 — an idle-but-live target loop applies the move and names itself

**Actor.** A runtime client holding a fresh accepted `Conn`, with a source loop worker and a distinct
target loop worker.

**Boundary.** `lake exe rehomeTest RH1`, then public `Conn.rehome` to the target loop.

**Given.** The connection is accepted on the source worker's loop. Both owners are parked in their
executor condition variables before the call; both loops are live.

**When.** The client calls `Conn.rehome` with the target loop and waits for its completion.

**Then.** `sourceParked = targetParked = 1`, `sourceWakes` and `targetWakes` are positive deltas for
the call, `sourceTid` differs from `targetTid`, `rehome = ok`, and `movedLoop = targetTid`: the move
reached both owners and the target loop owns the moved connection. The peer and worker failure fields
and the staging failure are `none`.

**Why.** Table registration or a native wake alone does not reach an owner already parked in its
executor; the move must wake both owners and report success only for the ownership it observed.

## RH2 — a successful move consumes the original handle

**Actor.** The same client, moving a fresh accepted connection to the caller's own loop.

**Boundary.** `lake exe rehomeTest RH2`, then public `Conn.rehome` to the caller-owned loop, followed by
reads and a write on the returned connection and the original handle.

**Given.** The connection is accepted on a source worker; the peer sends a fixed request after the
client's gate and reads to the end of stream.

**When.** The client rehomes to its own loop, reads the request from the moved connection, then tries a
read and a write on the original handle.

**Then.** `rehome = ok`, `movedLoop = callerTid`, and the moved connection read exactly the peer's
request: `movedRecvHex` and `movedRecvLen` are the fixed request bytes and `requestLen`. Both
`oldRecv` and `oldSend` are `refused` with `userError`. The close, peer, source-worker and staging
failure fields are `none`.

**Why.** A successful move that leaves the old handle usable would publish two live paths to one
connection; the target loop must be the only owner of the moved socket.

## RH3 — a connection that has already read is refused and stays usable

**Actor.** The same client, with a phased loopback peer.

**Boundary.** `lake exe rehomeTest RH3`, then public `Conn.rehome` after one read.

**Given.** The peer sends the first payload immediately and the second after a gate; the client accepts
the connection and reads exactly the first payload.

**When.** The client attempts to rehome the connection to a live target loop.

**Then.** The move is `refused` with `userError`; `firstReadHex` and `firstReadLen` are the first
payload, and after the refusal `secondReadHex` and `secondReadLen` are the distinct second payload.
The close, peer, target-worker and staging failure fields are `none`.

**Why.** Moving a connection after I/O would carry a partially consumed stream to a new owner; the
refusal must leave the original connection readable.

## RH4 — a stopped target loop refuses the move

**Actor.** The same client, with a target loop stopped through its own owner.

**Boundary.** `lake exe rehomeTest RH4`, then public `Conn.rehome` to the stopped loop.

**Given.** The target worker stops its loop and resolves the fixture's stop control before the attempt;
the source connection and its peer are live.

**When.** The client calls `Conn.rehome` with that target.

**Then.** `targetStopped = 1` and the move is `refused` with `userError`. The cleanup, peer, target
worker and staging failure fields are `none`.

**Why.** A stopped loop cannot adopt or service the descriptor; reporting success or waiting would
strand the connection.

## RH5 — a stopped accept side refuses loudly and the source still serves both directions

**Actor.** The same client, with a live target whose accept side has been stopped.

**Boundary.** `lake exe rehomeTest RH5`, then public `Conn.rehome`, then the original connection's
receive and send.

**Given.** The target loop binds a listener and aborts its accept before the attempt, resolving
`acceptsStopped = 1`. The source connection's peer sends a fixed request after the client's gate, then
reads the connection's reply.

**When.** The client rehomes to the target; on refusal it reads the request and replies on the original
connection.

**Then.** `acceptsStopped = 1` and the move is `refused` with `userError`. `clientSentHex` equals
`serverReadHex` and both are the request literal, with matching lengths; `serverSentHex` equals
`clientRecvHex` and both are the reply literal, with matching lengths. No end-of-stream behavior is
claimed. The cleanup, peer, target-worker and staging failure fields are `none`.

**Why.** A target whose accept side is stopped must not silently discard the descriptor while the
caller sees success; the refused move must leave the original connection usable in both directions.

## RH6 — a target whose submission queue is full refuses the move

**Actor.** The same client, with a target loop whose submission queue is saturated.

**Boundary.** `lake exe rehomeTest RH6`, then public `Conn.rehome`.

**Given.** The target owner queues public runtime submissions until the next submission is refused:
`fillSubmitted = maxSubmitExpected = MAX_SUBMIT` and `targetQueueFull = 1`. The source connection's
peer sends a fixed request and reads the connection's reply.

**When.** The client attempts to transfer a fresh connection to that target.

**Then.** The move is `refused` with `userError`. The original connection then carries the round trip:
`clientSentHex` equals `serverReadHex` and both are the request literal, with matching lengths;
`serverSentHex` equals `clientRecvHex` and both are the reply literal, with matching lengths. No
end-of-stream behavior is claimed. The cleanup, peer, target-worker and staging failure fields are
`none`.

**Why.** A target that cannot admit the transfer must refuse before it loses the descriptor, and the
source connection must remain usable.

## RH7 — descriptor duplication fails while every completed pair is held

**Actor.** A runtime client holding a fresh accepted source `Conn` and its peer, under a lowered
descriptor limit, after consuming the process's descriptors with completed public connect/accept pairs.

**Boundary.** `lake exe rehomeTest RH7` under `ulimit -n 256`, with the shell passing
`REHOME_FD_LIMIT=256`, then public `Conn.rehome` while every filler pair is still held.

**Given.** Each public `Io.connect` to the target listener is paired with a completed target
`Listener.accept`; both returned `Conn`s are retained, and no accept is started after the final pair.
This continues until the next public `Io.connect` fails with the actual `EMFILE`; any other outcome is a
setup failure. The source connection and its peer stay open through the fill, and no accept is
outstanding when the final connect is attempted.

**When.** While every client `Conn`, every accepted target `Conn` and the source connection remain open,
the client invokes public `Conn.rehome` on the source connection. Only after the refusal does it
explicitly close the retained clients and accepted connections and release the target.

**Then.** `fdLimit = 256` and `finalConnectError = EMFILE`; `pendingAcceptsAtFail = 0`, so no accept was
outstanding for the failed connect. The duplicate-specific text below is the move's refusal, not the
connect's error. Every completed pair is accounted for:
`fillConnected = targetAccepted = targetRetained > 0`. At the attempt,
`fillersHeldAtRehome = fillConnected`, `targetHeldAtRehome = targetRetained`, and
`allClientConnected = fillConnected`. The move reports the duplicate-specific refusal
`rehome = refused`, `rehomeKind = userError`, and
`rehomeText = "Io.rehome: the connection's descriptor could not be duplicated"`. Afterward
`fillersClosed = fillConnected`, `targetConnsClosed = targetRetained`, `targetReleased = 1` and
`fillResourcesReleased = 1`; only then the original connection carries the round trip:
`clientSentHex` equals `serverReadHex` and both are the request literal, with matching lengths;
`serverSentHex` equals `clientRecvHex` and both are the reply literal, with matching lengths. The
cleanup, peer, target-worker and staging failure fields are `none`.

**Why.** Descriptor duplication must fail while every filler descriptor is still held, with no pending
accept that could consume the connection instead. The release is the fixture's explicit close of the
client and accepted `Conn`s followed by the target's own shutdown — never a finalizer, a raw socket, a
dropped value, or an awaited `Listener.close`. The scenario reads no `/proc` and holds no guard
listener; the pair count comes from the public connect/accept results.

## RH8 — a move to the connection's own loop is refused

**Actor.** The same client, with the accepted connection's source loop offered as the target.

**Boundary.** `lake exe rehomeTest RH8`, then public `Conn.rehome` whose target argument is the source
loop value.

**Given.** The connection is accepted on a loop worker. `sourceOwner` is captured from the accepted
connection's recorded loop, and `targetArgOwner` is captured separately from the exact loop value
passed as the target argument.

**When.** The client calls `Conn.rehome` with that same loop.

**Then.** Both owners are present and `sourceOwner = targetArgOwner`, and the move is `refused` with
`userError` rather than reported as a move. The peer, source-worker and staging failure fields are
`none`.

**Why.** A same-loop request is invalid input, not a transfer; accepting it would report a move that did
not happen.

## RH9 — a connection that has already written is refused

**Actor.** The same client, with a connection that has sent bytes to its peer.

**Boundary.** `lake exe rehomeTest RH9`, then public `Conn.rehome`.

**Given.** The client writes a fixed payload on the fresh accepted connection before the attempt; the
peer reads to the end of stream after the client's gate.

**When.** The client attempts to rehome the connection to a live target loop.

**Then.** `written = 1`, `writtenLen` is the payload length, and the move is `refused` with
`userError`. The peer received exactly the written bytes: `clientRecvHex` and `clientRecvLen` are that
payload. The cleanup, peer, target-worker and staging failure fields are `none`.

**Why.** A written connection may hold a partially acknowledged output stream; the refusal must not
lose or duplicate the bytes the peer already read.

## RH10 — a target with no free connection slot refuses the move

**Actor.** The same client, with a target whose connection-slot table is full.

**Boundary.** `lake exe rehomeTest RH10`, then public `Conn.rehome`.

**Given.** The target binds a public listener and keeps one parked accept registered until it has
returned `MAX_CONN` live loopback `Conn`s; the fixture retains every returned `Conn`, so
`filledSlots = maxConnExpected = MAX_CONN` is the count of public listener returns. After those
accepts the target owner is parked with no queued work left (`targetQueueIdle = 1`). The source
connection's peer sends a fixed request and reads the connection's reply.

**When.** The client attempts to rehome a fresh source connection to that target.

**Then.** The move is `refused` with `userError`, and the error text names the missing connection slot
rather than a full submission queue. The original connection then carries the round trip:
`clientSentHex` equals `serverReadHex` and both are the request literal, with matching lengths;
`serverSentHex` equals `clientRecvHex` and both are the reply literal, with matching lengths. No
end-of-stream behavior is claimed. The cleanup, peer, target-worker and staging failure fields are
`none`.

**Why.** Slot exhaustion is a distinct admission boundary from queue exhaustion; both must refuse
loudly, and the refusal must be identifiable at the public boundary without reading native state.

## RH10a — a full slot table refuses one fresh public accept

**Actor.** A runtime client holding a target `Listener` that has already returned and retained
`MAX_CONN` live connections.

**Boundary.** `lake exe rehomeTest RH10a`, then one fresh public `Net.Listener.accept` on that target
and one extra public `Io.connect` peer. No move is involved.

**Given.** The target's public accept pump has filled the table to `MAX_CONN` and handed every
returned `Conn` to the fixture, which retains them; the target owner has parked with no queued work
(`targetQueueIdle = 1`). A fresh public accept is then parked on the full listener.

**When.** One extra public peer connects.

**Then.** The extra peer's connect completes (`extraPeerConnected = 1`). The parked accept settles with
`slotAcceptOutcome = refused`, `slotAcceptKind = userError`, the exact text
`slotAcceptText = "Io: no free connection slot (the shim's slot table is full)"`, and
`slotAcceptDone = 1`, returning no `Conn` (`slotAcceptReturnedConn = 0`). The table is unchanged:
`acceptedAfterSlotReject = filledSlots = maxConnExpected = MAX_CONN`. The target-worker and staging
failure fields are `none`.

**Why.** This is the reachable status-0 `EV_NO_SLOT` refusal on a full table: an affirmative same-mode
control for the public accept path, and the public outcome above is its distinction from the move
surface.

## RH11 — a source with no room to reserve the commit refuses before handoff

**Actor.** The same client, with a source loop worker that has accepted the connection, and a separate
caller.

**Boundary.** `lake exe rehomeTest RH11`, then public `Conn.rehome` from the caller while the source
owner is parked.

**Given.** The source worker enters a blocking gate on its own shift. Inside the gate the worker itself
publishes `sourceParked = 1` and acknowledges, and it cannot return to native polling while the gate is
held. Only after the separate caller awaits that acknowledgement does the caller fill exactly
`MAX_SUBMIT - 1` records on the explicit source context, recording `fillAfterParked = 1` and
`fillSubmitted + 1 = maxSubmitExpected = MAX_SUBMIT`. The source connection's peer sends a fixed
request and reads to the end of stream.

**When.** The caller invokes public `Conn.rehome` while the owner remains gated with exactly one source
queue slot left.

**Then.** `sourceParked = 1`, `fillAfterParked = 1`, and
`fillSubmitted + 1 = maxSubmitExpected = MAX_SUBMIT`; the move is `refused` with `userError` before
any target success is reported. After the caller releases the gate and the source queue drains, the
original connection reads the peer's payload and the peer reads the reply: `clientSentHex` equals
`serverReadHex` and `clientSentLen` equals `serverReadLen`, `serverSentHex` equals `clientRecvHex` and
`serverSentLen` equals `clientRecvLen`, both directions are non-empty, and `clientEof = 1`. The
cleanup, peer, source-worker, target-worker and staging failure fields are `none`.

**Why.** Admission must reserve room for both the initial rehome submission and its future commit
before it enqueues either; with one slot left it must refuse before the target adopts, leaving the
source connection usable.

## RH12 — a connection whose source owner is gone refuses without hanging

**Actor.** The same client, retaining a connection after releasing its source owner.

**Boundary.** `lake exe rehomeTest RH12`, then public `Conn.rehome` to a live distinct target.

**Given.** The connection is accepted on a source loop worker; the client then stops and waits for that
owner, recording `sourceGone = 1`, while the retained `Conn` still names the released source.

**When.** The client calls `Conn.rehome` with a live distinct target.

**Then.** `sourceGone = 1`, the move is `refused` with `userError`, and `done = 1`; the API reports
neither success nor an indefinite wait for an owner that no longer exists. The peer, source-worker,
target-worker and staging failure fields are `none`.

**Why.** A retained handle whose owner is gone must fail loudly at the public boundary rather than
hang or report a move the dead loop cannot apply.

## RH13 — explicit close and rehome arbitrate source admission in both orders

**Actor.** A runtime client holding two fresh accepted source `Conn`s and two live loopback peers.

**Boundary.** `lake exe rehomeTest RH13`, then public `Conn.rehome` to the caller's loop and public
`Io.closeWait` on the original handle, in two controlled subcases.

**Given.** Each source owner is held in a non-polling fixture gate, and the target is the caller's live
loop. Source admission atomically publishes the in-flight mark and reservation, so a gated source owner
cannot apply the submission or hand the descriptor to the target; the close is therefore attempted
after move admission and before handoff, never as a post-handoff race.

**When — rehome admitted first.** The client starts `Conn.rehome` and waits for a deterministic harness
barrier: a launch barrier is queued after the move's first step, and the move's completion cell is
still unresolved with the source owner gated, so the public EAsync has received source admission and is
suspended awaiting completion (`admissionPending = 1`). While the owner is still gated, the client calls
`Io.closeWait` on the original handle, then releases the owner.

**Then — rehome admitted first.** The close returns an ordinary refusal (`closeMoveFirst = refused`,
`closeMoveFirstKind = userError`, `closeMoveFirstDone = 1`) and completes. The released move then
succeeds (`rehomeMoveFirst = ok`, `rehomeMoveFirstDone = 1`) with `movedLoop = targetTid`, and the
returned connection carries the peer round trip: `clientSentHex` equals `serverReadHex` and both are
the request literal, with matching lengths; `serverSentHex` equals `clientRecvHex` and both are the
reply literal, with matching lengths.

**When — close admitted first.** With the second source owner gated, the client starts `Io.closeWait`
and waits for the close-launch barrier, then starts `Conn.rehome` on the same handle and waits for its
launch barrier before releasing the owner.

**Then — close admitted first.** `closeFirstClose = ok`. The queued move returns an ordinary refusal
(`closeFirstRehome = refused`, `closeFirstRehomeKind = userError`) with the exact text
`closeFirstRehomeText = "Io.rehome: the connection is already closed or closing"`, not the text that
says a read or write already occurred. Both waiters complete (`closeFirstDone = 1`,
`closeFirstRehomeDone = 1`). The no-data peer receives no bytes (`client2RecvLen = 0`) and reaches EOF
(`client2Eof = 1`), the affirmative control that no duplicated or adopted connection remains live. The
cleanup, peer, both source-worker and staging failure fields are `none`.

**Why.** Explicit close and rehome contend for the same source-slot admission. Each order must produce
its own ordinary error and leave no second live path; the controlled gates make the two orders
deterministic, and no post-handoff close race is claimed.

## RH14 — an unbound target refuses before the source owner is released

**Actor.** A runtime client holding a fresh source `Conn` and a source-owner gate.

**Boundary.** `lake exe rehomeTest RH14`, then public `Conn.rehome` whose target is a distinct loop from
public `CarrierLoop.newUnbound` that no thread ever bound.

**Given.** The source owner is held in a non-polling gate, so it cannot drive or poll. `targetOwner` is
read from the target through `CarrierLoop.ownerTid?` and is absent, the public observation that the
loop has no bound owner.

**When.** The client invokes public `Conn.rehome` with the unbound target before releasing the source
owner.

**Then.** The move completes with `refused`, `rehomeKind = userError`, the exact text
`rehomeText = "Io.rehome: the target carrier loop has no bound owner"`, and `done = 1`, before the gate
is released. `sourceOwner`, read from the already-bound source loop through the same public
`CarrierLoop.ownerTid?`, equals `sourceTid`: the same getter reports a bound owner in this run, so
`targetOwner = -` is the absence that getter can report. After release, the original source connection
completes the round trip:
`clientSentHex` equals `serverReadHex` and both are the request literal, with matching lengths;
`serverSentHex` equals `clientRecvHex` and both are the reply literal, with matching lengths. The
cleanup, peer, source-worker and staging failure fields are `none`.

**Why.** A target with no owner will never apply the adoption. The move must refuse from its own check
instead of registering work that no thread will drive and waiting for it.

## RH15 — a displaced registry owner refuses a foreign public accept

**Actor.** A foreign caller holding a `Listener` bound on a carrier thread whose registry entry was
replaced by a second loop registered from that same thread.

**Boundary.** `lake exe rehomeTest RH15`, then public `Net.Listener.accept` on the displaced listener,
followed by public `L1.abortAccept`.

**Given.** Listener L1 is bound on carrier thread T. A second loop L2 is bound and registered on the
same thread, which replaces L1's entry in the thread registry while L1 stays live and unstopped. A
foreign caller starts the public accept; a caller-side FIFO barrier follows its initial step, so the
claim has been admitted (or refused) before the abort. No peer is used.

**When.** After the barrier, the actor invokes public `L1.abortAccept`.

**Then.** The accept settles with `acceptOutcome = refused`, `acceptKind = userError`, the exact text
`acceptText = "Io: the listener's carrier loop is no longer registered"`, and `acceptDone = 1`. The
completed typed refusal is an `.error`, so it carries no `Conn`. The abort control and the worker and
staging failure fields are `none` (`abortFailure = none`).

**Why.** With no resolvable owner, a foreign accept must not direct-claim or park work that no owner
will drive. It must refuse immediately with the missing-owner error.

## RH16 — the same displaced registry refuses a foreign raw accept callback

**Actor.** The same foreign caller, using the raw accept callback form.

**Boundary.** `lake exe rehomeTest RH16`, then public `Io.acceptRaw` on the displaced listener, followed
by public `L1.abortAccept`.

**Given.** A fresh L1/L2 registry-replacement setup on carrier thread T, exactly as RH15. The foreign
caller invokes `Io.acceptRaw` with its callback; a caller-side FIFO barrier follows the call, then the
actor aborts the listener. No peer is used.

**When.** After the barrier, the actor invokes public `L1.abortAccept`.

**Then.** The callback settles with `acceptRawOutcome = refused`,
`acceptRawKind = userError`, the exact text
`acceptRawText = "Io: the listener's carrier loop is no longer registered"`, and
`acceptRawDone = 1`. The completed typed refusal is an `.error`, so it carries no `Conn`. The call's own
failure field, the abort control, and the worker and staging failure fields are `none`
(`acceptRawFailure = none`, `abortFailure = none`).

**Why.** The callback form reaches the same admission decision. It must refuse with the same typed
missing-owner error rather than accept a direct claim whose outcome only an abort can settle.

## RH18 — two admitted accepts keep their admission order

**Actor.** A runtime client holding a target `Listener` whose owner is held outside native polling, and
two uniquely tagged loopback peers.

**Boundary.** `lake exe rehomeTest RH18`, then two public `Net.Listener.accept` calls and two public
peer connects.

**Given.** The target owner binds its listener and then blocks in a fixture gate, so it cannot drain
registrations or poll natively. A caller starts the first public accept and a caller-side FIFO launch
barrier after its initial step, then the second public accept and its own launch barrier. Both
registrations are therefore admitted in that order while the owner is held. Peers A and B then connect
in that order, each connect awaited before the next step.

**When.** The owner is released and both accepts settle.

**Then.** `firstAcceptPeerTag = "A"` and `secondAcceptPeerTag = "B"`: each accept is bound to the peer
whose tag it read. `firstAcceptOutcome` and `secondAcceptOutcome` are `ok`;
`firstAcceptHex` and `secondAcceptHex` are the tag bytes actually read, `peerSentAHex` and
`peerSentBHex` are the bytes the peers sent, and each accepted connection's bytes equal its peer's.
The peer, target-worker and staging failure fields are `none` (`clientFailureA = none`,
`clientFailureB = none`, `targetFailure = none`, `failure = none`).

**Why.** The owner queue is the admission order for foreign accepts. Draining it in a different order
would hand the first admitted accept the second connection, which the peer-tag binding detects without
depending on a thread race.

## RH19 — cancellation, source and target teardown, source-slot reuse, the pinned route, delivery stop, the standalone stop after the handoff, the composed park and the default source driver

**Actor.** A client holding fresh accepted source `Conn`s, a fresh pinned outbound `Conn` from public
`Io.connectPinnedChecked`, and local loopback peers.

**Boundary.** Public `Conn.rehome`, public `Task.Async.await`, public `Task.Join` and `Join.value?`, public
`Task.Task.cancel`, public `Listener.accept`, public
`Io.connectPinnedChecked` with `Conn.pinsOwner?` and `Conn.deliverOnOwner`, public `CarrierLoop.driveOnce`,
the source worker's own stop and exit through the fixture's `LoopWorker.finish` control, the target
worker's own finish through the same control, the target owner's public `CarrierLoop.stop` run through the
existing owner-lane item control, the peer's `Conn.recv` end-of-stream read, and the subsequent connection
I/O.

**Given — admitted, not applied.** The source owner is held in a non-polling gate, so the queued move
cannot be applied. The client spawns `Conn.rehome` and passes a caller-side launch barrier after the
task's first step; `Task.Join.value? rehomeTask.cell = none` with the owner gated establishes that the
move is admitted and still unapplied, and the fixture records `preApplyPending = 1`. No sleep, native
probe or fixture acknowledgement is used.

**When — before commit.** The client sets the sentinel
`.error (.userError "RH19 cancellation sentinel")`, calls `Task.Task.cancel` on the rehome task, awaits
the same cell as the cleanup barrier, and only then releases the source owner. It then uses the
original source connection.

**Then — before commit.** The task result is the sentinel (`preCancelKind = userError`,
`preCancelText = "RH19 cancellation sentinel"`), and the source round-trips:
`clientSentHex = sourceReadHex = hex("rh19-request\n")` with
`clientSentLen = sourceReadLen` equal to that literal's decimal byte length, and
`sourceSentHex = clientRecvHex = hex("rh19-reply\n")` with
`sourceSentLen = clientRecvLen` equal to its decimal byte length; the shell derives both lengths from
the literals, so no length is retyped. The target is then filled
with retained public `Io.connect` clients and public `Listener.accept` `Conn`s until
`fillConnected = targetAccepted = targetRetained = maxConn`, where the shell derives `maxConn` from
`MAX_CONN` in `c/netuv.c` and passes it as `REHOME_MAX_CONN`; no Lean capacity literal is used. This
rules out a surviving late moved connection or slot leak, not a transient target adoption.

**Given — commit admitted, delivery pending.** The target owner is gated before it can apply the
adoption, and the client then spawns public `Conn.rehome` and confirms after its first step that the
public task cell is still unresolved. The source owner calls `CarrierLoop.driveOnce` once: the move's
`SUB_REHOME` is applied and the duplicated descriptor queued, and the fixture records
`postCommitSourceDrove = 1` before gating the owner ahead of another drive. The target owner then calls
`driveOnce` once: `SUB_REHOME_FD` is applied and the commit admitted, and it acknowledges after return
with `postCommitTargetDrove = 1`. The source has not finished, so the caller's task cell is still
unresolved and the fixture records `taskPendingAtCancel = 1` immediately before the cancellation. No
sleep, native-state read or new public seam is used; `commit_owned` is constructed by this ordered public
gate sequence, not observed.

**When — after admission, before delivery.** The client calls `Task.Task.cancel` on the rehome task with
the same sentinel while the task cell is still pending, and only then releases the source owner and lets
it finish.

**Then — after admission, before delivery.** Cancellation loses: `postCommitCancelResult = ok`, the cell
yields the moved `Conn`, and that Conn reports `postCommitMovedLoop = targetTid`. The moved Conn carries
the target round trip: `postCommitSentHex = postCommitReadHex = hex("rh19-post-commit-request\n")` with
`postCommitSentLen = postCommitReadLen` equal to that literal's decimal byte length, and
`postCommitReplyHex = postCommitRecvHex = hex("rh19-post-commit-reply\n")` with
`postCommitReplyLen = postCommitRecvLen` equal to its decimal byte length, the shell deriving both
lengths from the literals. A refusal, a sentinel result or a rollback here fails this `Then`;
completion wins once the source commit is admitted.

**Given — source slot reused after the commit, before delivery.** A fresh source loop accepts exactly one
public connection on its listener, so that loop's table holds it in the only occupied slot; a distinct target
loop, a one-worker caller executor and the connection's loopback peer are live. The source owner is gated
before the move starts, and the client spawns public `Conn.rehome` on the caller executor and passes a
caller-side launch barrier with the public task cell still unresolved. The source owner drives once, applying
`SUB_REHOME` and queuing the duplicated descriptor, and the fixture records `reuseSourceDrove = 1` before
gating the owner ahead of another drive. The caller executor is then held at a plain latch item,
acknowledged before the target drive, so no completion the adoption queues can run, and the target owner
drives once: `SUB_REHOME_FD` is applied and the commit admitted, recorded as `reuseTargetDrove = 1` after the
drive returns. The source owner then drives once more:
`SUB_REHOME_COMMIT` is applied, the original connection is closed on its own loop, and that drive's poll runs
the close callback that frees its slot before the drive returns, recorded as `reuseCommitDrove = 1`. Only
after that return does the replacement peer connect, and only after that connect completes is a public
`Listener.accept` registered on the same source listener; the source owner drives once more, the accept is
processed into the loop's first free slot, and the fixture records `reuseAcceptDrove = 1` after the drive
returns. The accept's completion is delivered to the held caller executor, and the public task cell is still
unresolved, recorded as `reuseTaskPendingAtCancel = 1`. No sleep, native-state read or new public seam is
used; the freed-slot relation is constructed by this ordered public gate sequence, not observed.

**When — after the commit and the slot reuse, before delivery.** While the caller executor is still held and
the public task cell is still unresolved, the client calls public `Task.Task.cancel` on the rehome task with
the sentinel, then releases the held caller executor and waits for the same cell.

**Then — after the commit and the slot reuse, before delivery.** Cancellation loses to the admitted commit:
`reuseCancelResult = ok`, the cell yields the moved `Conn`, and that Conn reports
`reuseMovedLoop = reuseTargetTid`. The moved Conn carries the target round trip with the original peer:
`reuseSentHex = reuseReadHex = hex("rh19-reuse-request\n")` with `reuseSentLen = reuseReadLen` equal to that
literal's decimal byte length, and `reuseReplyHex = reuseRecvHex = hex("rh19-reuse-reply\n")` with
`reuseReplyLen = reuseRecvLen` equal to its decimal byte length, the shell deriving both lengths from the
literals. The replacement accept settles with a `Conn` (`reuseAcceptOutcome = ok`, `reuseAcceptDone = 1`,
`reuseAcceptReturnedConn = 1`) whose `Conn.acceptedLoopId?` names the same source loop
(`reuseAcceptLoop = reuseSourceTid`), so the replacement connection was accepted on the source loop whose
freed slot the drive made available. Both the moved Conn's close and the replacement Conn's close complete
(`reuseCloseFailure = reuseAcceptCloseFailure = none`), the original peer's exchange failure is `none`
(`reuseFailure = none`), and the staging failure is `none` (`failure = none`). A cancellation that wins, a
sentinel or a refusal in that cell, an accept that settles on another loop, or a missing target round trip
fails this `Then`.

**Why.** Reusing the freed source slot for a later connection must not change a committed move's outcome:
once the target has adopted the descriptor, a cancellation that arrives before delivery must still leave the
same cell `.ok moved` with a usable moved connection, and must not cancel the target's registration or drop
its acknowledgement.

**Given — commit admitted, source teardown pending.** A fresh source `Conn`, accepted on a distinct source
worker loop and rehomed to the caller's own live loop, follows the same ordered gate as the
cancellation case. The source owner is held outside native polling before the move starts, and the
client spawns public `Conn.rehome` and passes a caller-side launch barrier with the public task cell
still unresolved. The source owner then drives once, applying `SUB_REHOME` and queuing the duplicated
descriptor, and the fixture records `teardownSourceDrove = 1` before gating the owner ahead of another
drive. The target owner then drives once: `SUB_REHOME_FD` is applied and the commit admitted, and it
acknowledges after the drive returns with `teardownTargetDrove = 1`. The caller's task cell is still
unresolved, and the fixture records `teardownTaskPending = 1` immediately before the teardown. No sleep,
native-state read or new public seam is used; `commit_owned` is constructed by this ordered public gate
sequence, not observed.

**When — source-worker teardown, before delivery.** While the cell is still unresolved, the client
requests the source worker's stop and releases the gated item, then waits for the worker's own exit
through `LoopWorker.finish`. The stop is requested before the gate is released, so the worker's next
iteration observes it instead of driving the admitted commit; the worker exits and its
`CarrierLoop.shutdownAndFree` runs `CarrierLoop.stop`/`abortAll` teardown on the source loop.
`teardownSourceFinished = 1` records that worker exit and `teardownWorkerFailure = none` that the
teardown recorded no failure.

**Then — source-worker teardown, before delivery.** Teardown neither refuses nor rolls back the admitted
commit: the cell resolves `.ok moved` (`teardownResult = ok`), and `teardownMovedLoop = targetTid`. The
moved Conn carries the target round trip: `teardownSentHex = teardownReadHex =
hex("rh19-post-teardown-request\n")` with `teardownSentLen = teardownReadLen` equal to that literal's
decimal byte length, and `teardownReplyHex = teardownRecvHex = hex("rh19-post-teardown-reply\n")` with
`teardownReplyLen = teardownRecvLen` equal to its decimal byte length, the shell deriving both lengths
from the literals. That Conn's own close completes (`teardownCloseFailure = none`), so the target loop
still owns and services the adopted connection after the source loop is gone. A refusal, a sentinel
result, an abort error, or an orphaned adopted target fails this `Then`; the commit-owned outcome is the
only one this subcase selects.

**Given — target stop requested before its adoption drive.** A fresh source `Conn`, accepted on a
distinct source worker loop, and a distinct target `LoopWorker` follow the source side of the same ordered
gate as the source-teardown case. The target owner is gated before it can apply the adoption; the client
spawns public `Conn.rehome` and passes a caller-side launch barrier with the public task cell still
unresolved. The source owner drives once, applying `SUB_REHOME` and queuing the duplicated descriptor, and
records `targetAbortSourceDrove = 1` before gating the owner ahead of another drive. Before the target's
adoption/reservation drive, the client requests the public target stop on the target's own owner lane
through the fixture's owner-lane item control, with no delivery reservation outstanding; the target owner
then drives once after that request and records `targetAbortTargetDrove = 1`. That drive follows the stop,
so it cannot publish `.ok moved` or take a delivery reservation, and the handoff answers the typed teardown
refusal instead. The source has not finished, so the caller's task cell is still unresolved and the fixture
records `targetAbortTaskPendingAtTeardown = 1` immediately before it requests the target worker's finish.
No sleep, native-state read or new public seam is used; the stop-before-reservation order is constructed by
this ordered public gate sequence, not observed.

**When — target-worker teardown, before delivery.** While the cell is still unresolved and the source still
gated, the client requests the public target stop before the target's adoption/reservation drive, lets the
target owner drive once after that request, and only then waits for the worker's own exit through
`LoopWorker.finish`; only after that exit does it record `targetAbortWorkerFinished = 1` and
`targetAbortTaskPendingAfterTargetFinish = 1`, then release the source owner and read the public result.
The public stop settles the pending target-side handoff, whose later drive cannot publish `.ok`, and the
target's teardown closes the handle that drive adopted as the loop is destroyed before the public refusal
is read.

**Then — target-worker teardown, before delivery.** The worker's exit precedes any result
(`targetAbortWorkerFinishedBeforeResult = 1`), and the cell resolves a typed refusal, never `.ok moved`:
`targetAbortResult = refused` with `targetAbortKind = userError`. The public stop preceded the target's
adoption/reservation drive, so that drive published no `.ok moved` and took no delivery reservation: the
pending handoff is the typed teardown refusal, and the target's teardown closes the handle its drive
adopted as the loop is destroyed. The peer's `recv` after the source is released reads end of stream
(`targetAbortPeerEof = 1`); that read is the peer-side consequence of the teardown, not proof of which
native descriptor closed. `targetAbortWorkerFailure`, `targetAbortPeerFailure` and
`targetAbortCloseFailure` are `none`. Success, an untyped error, or a worker failure fails this `Then`.

**When — after delivery (supplementary).** On a second fresh `Conn`, the client awaits public rehome
success — the source commit and the moved `Conn` have been delivered and the delivery's reservation
released — and then calls `Task.Task.cancel` on the settled moved task with the same sentinel.

**Then — after delivery (supplementary).** A later cancellation of a task whose result is already settled
and whose reservation is released is ordinary cancellation: it sets the cancellation flag and leaves the
settled cell unchanged. The post-cancel task cell still reads `postCancelResult = ok`; the `Conn` read
back from that result reports `postCancelMovedLoop = targetTid`, and that Conn still carries the target
round trip: `movedSentHex = movedReadHex = hex("rh19-moved-request\n")` with
`movedSentLen = movedReadLen` equal to that literal's decimal byte length, and
`movedReplyHex = clientReplyHex = hex("rh19-moved-reply\n")` with
`movedReplyLen = clientReplyLen` equal to that literal's decimal byte length. This records that ordinary
cancellation after delivery leaves the settled result and the moved connection unchanged; it makes no
pre-delivery race claim, which the admitted and pending subcase above asserts.

**Given — default source.** The client binds and accepts on context zero and observes
`Io.pumpTid? = some tid` before the listener closes (`pumpBefore = some tid`). `Listener.close` alone
does not retire the default pump: its `loopRef` stays set and the pump keeps polling, so closing the
listener is not driver retirement. The fixture therefore uses the public `Io.takeover` and
`Io.releaseDriver` handoff — the control that retires the default driver — and then waits on
`Io.pumpTid?` until it returns `none` (`pumpAfterClose = none`), which only the pump's own exit
produces. No `Conn.rehome` and no restart begins before `none` is observed; a pump still present at the
RH19 watchdog is a setup failure.

**Then — default source.** The default source restarts and rehomes successfully to the target:
`defaultMovedLoop = targetTid`, and the target round trip binds
`defaultClientSentHex = defaultMovedReadHex = hex("rh19-default-request\n")` with
`defaultClientSentLen = defaultMovedReadLen` equal to that literal's decimal byte length, and
`defaultMovedSentHex = defaultClientRecvHex = hex("rh19-default-reply\n")` with
`defaultMovedSentLen = defaultClientRecvLen` equal to its decimal byte length.

**Given — pinned outbound route.** A fresh `Conn` is created by public `Io.connectPinnedChecked` to a local
loopback peer and pinned to a distinct source loop's owner lane, recorded as `pinnedSourceTid`. Public
`Conn.pinsOwner?` reads `true` before the move (`pinnedPinsBefore = 1`), and a public `Conn.deliverOnOwner`
call on that connection hands a callback to the pinned source-owner route as a same-run control; the thread
id the callback runs on is recorded as `pinnedRouteBeforeTid`. The target is a distinct live loop worker,
recorded as `pinnedTargetTid`.

**When.** The caller rehomes the pinned connection to the target with public `Conn.rehome` and awaits the
cell. On the `Conn` that cell returned, it calls public `Conn.deliverOnOwner` again, recording the thread id
the callback runs on as `pinnedRouteAfterTid`, and then uses that connection for the target round trip.

**Then.** `pinnedResult = ok` and `pinnedMovedLoop = pinnedTargetTid`: the move delivered a `Conn` whose
owner is the target worker. `pinnedPinsAfter = 1` keeps the construction-time pinned marker, and
`pinnedRouteAfterTid = pinnedRouteBeforeTid = pinnedSourceTid` with `pinnedSourceTid` distinct from
`pinnedTargetTid`: the delivery route a rehome preserves is the original pinned source-owner route, not the
target's. The moved `Conn` carries the target round trip:
`pinnedSentHex = pinnedReadHex = hex("rh19-pinned-request\n")` with `pinnedSentLen = pinnedReadLen` equal to
that literal's decimal byte length, and `pinnedReplyHex = pinnedRecvHex = hex("rh19-pinned-reply\n")` with
`pinnedReplyLen = pinnedRecvLen` equal to its decimal byte length. `pinnedRouteFailure`,
`pinnedCloseFailure`, `pinnedPeerFailure` and the staging `failure` are `none`.

**Why.** A pinned connection's completion route belongs to the owner that registered it, while a rehome
moves the socket to the target loop. The moved `Conn` must keep the original pinned route for
`deliverOnOwner` and still service I/O on its new owner; dropping the marker or rewriting the route to the
target would deliver completions to the wrong lane.

**Given — delivery held, stop requested.** A fresh pinned outbound `Conn`, pinned to a distinct source
loop's owner lane (`stopSourceTid`), is rehomed to a distinct target loop worker (`stopTargetTid`) through
the ordered owner gates: the source owner applies `SUB_REHOME` and queues the duplicate, and the target owner
applies `SUB_REHOME_FD` and admits the commit, so the move is past its irreversible commit and the `.ok`
handoff reservation is held. The caller's continuation is held at a plain latch item, so the reserved
delivery cannot run, and the public task cell is unresolved when the fixture records
`stopTaskPendingAtRequest = 1`. While that latch is still held, the caller issues the target worker's stop
through the fixture's `LoopWorker.finish` control; `stopRequestIssued = 1` records that the request was made
and `stopHeldAtRequest = 1` that the held continuation still had not run at that moment. The reservation's
acquisition point is not a public observation: the ordered gate and the held continuation construct it.

**When.** The caller releases the held continuation and waits for the same public cell. The continuation that
resumes runs public `Conn.deliverOnOwner` on the moved `Conn`, recording the thread id its callback runs on as
`stopRouteTid`; that delivery precedes the reservation's release, after which the stop proceeds and the
fixture observes the worker's own exit. No connection I/O follows the stop: a public I/O step parks while
the drain owns the target gate, so no public ordering holds a round trip through that gate.

**Then.** The stop request does not beat the reserved delivery: `stopResult = ok` and
`stopMovedLoop = stopTargetTid`, so the same continuation that was held at the delivery point receives the
moved `Conn`. `stopRouteTid = stopSourceTid`, with `stopSourceTid` distinct from `stopTargetTid`: the
retained delivery route is still the pinned source-owner route after the target's public stop request and
before the reservation is released. `stopWorkerFinished = 1` records the worker's own exit.
`stopRouteFailure`, `stopWorkerFailure` and the staging `failure` are `none`. No target round trip is
asserted after the stop: public I/O parks while the drain owns the target gate, so the stopped-target
behavior claimed here is the target-worker-teardown subcase's existing typed refusal and peer end of stream
(`targetAbortResult = refused`, `targetAbortPeerEof = 1`), not a post-stop I/O probe; the
reservation/stop arbitration and the owner-driving drain are owner-side and not publicly observed.

**Why.** A public stop request while a committed move's result is still reserved must finish
delivering that result: the reservation keeps the owner driving until the held continuation has the moved
`Conn`, and only then does the stop proceed to abort and native stop. A round trip after the stop is neither
required nor observable — with the drain owning the target gate, public I/O parks instead of completing —
so the subcase asserts the delivery, the retained route and the worker's exit, and leaves post-stop
servicing to the target-worker-teardown subcase's existing typed refusal and peer end of stream
(`targetAbortResult = refused`, `targetAbortPeerEof = 1`), not a post-stop I/O probe.

**Given — standalone stop after the handoff, caller held.** A fresh accepted source `Conn` on a distinct
source loop worker (`stopBeforeSourceTid`) and a local loopback peer are rehomed to a distinct target loop
worker (`stopBeforeTargetTid`). The caller's rehome task runs on a one-worker caller executor, and a plain
latch item is queued behind its first step and ahead of the delivery continuation the target drive later
queues, so the caller is held before that continuation. The source and target owners are each gated and
released for one public `CarrierLoop.driveOnce` in that order: the source applies `SUB_REHOME` and queues
the duplicated descriptor, and the target applies `SUB_REHOME_FD`, admits the commit, and takes the delivery
reservation before it publishes the handoff acknowledgement. The public task cell is unresolved after the
launch barrier (`stopBeforeTaskPendingAtRequest = 1`), and the two drives are recorded
(`stopBeforeSourceDrove = stopBeforeTargetDrove = 1`).

**When.** While the caller remains held, the target owner runs public `CarrierLoop.stop` on its own loop
through the existing owner-lane item control. The item records that the stop call started
(`stopBeforeStopStarted = 1`) before invoking the stop; the fixture then samples the same public
stop-completion `Join` nonblockingly with `Join.value?` (`stopBeforeStopPendingBeforeRelease = 1` because it
is `none`) and does not await the stop. It releases the caller latch, lets the reserved handoff continuation
run, and orders one public source `CarrierLoop.driveOnce` to apply the queued commit. Only after that does
it await the same stop-completion cell and read it again, then read the original rehome task's public cell
once more, both without blocking. No `shutdownAndFree` runs before those readings.

**Then.** The reservation wins the delivery: the stop cell is `none` before the release
(`stopBeforeStopPendingBeforeRelease = 1`), and after the release the same stop cell is settled
(`stopBeforeStopSettledAfterRelease = 1`) — the affirmative control for the earlier pending sample — while
the same rehome task cell is `.ok moved` (`stopBeforeResult = ok`) naming the target loop
(`stopBeforeMovedLoop = stopBeforeTargetTid`). A stop that completed while the caller was held, or a rehome
cell that is not `.ok moved` after the release, fails this `Then`. The loop teardown runs only after both
readings; the peer then reads end of stream (`stopBeforePeerEof = 1`), with `stopBeforePeerFailure` and
`stopBeforeCloseFailure` `none`.

**Why.** The target drive takes the atomic delivery reservation before the public `.ok` is published, so a
standalone stop requested afterward must wait or drive until the held continuation is released and the move
is delivered; it cannot be refused, and a delivery that waited for a later native free would hang. The same
public stop cell is the ordering witness: pending while the caller is held and settled only after the
release, with the same task cell yielding `.ok moved`. Holding the caller before the target drive, then
releasing it before either outcome is awaited, constructs that order without depending on which thread wins
a race and without a timeout.

**Given — composed park, committed move.** A fresh public `Listener.accept` supplies the source `Conn`, with a
distinct target loop and an in-process loopback echo peer live. Both owners are gated before the move starts,
and the client spawns the composed task on a one-worker caller executor: it awaits public `Conn.rehome`, and
after `.ok moved` reaches that continuation it resolves a public `Task.Join` named `parked` and then awaits a
separate, unresolved public `Task.Join` gate. A controller on the same one-worker shared FIFO awaits `parked`,
so it cannot run until the composed item has registered the gate waiter and returned; its acknowledgement
`parkedAck = 1` proves the task parked with its cell still unpublished. The source and target owners are
gated before the move. The source owner is released for one public `CarrierLoop.driveOnce` and re-gated;
the target owner is then released for its drive; the source owner is finally released for its final drive,
after which the composed continuation receives the public `Conn.rehome` result.

**When.** After the `parked` acknowledgement, the controller samples the public task cell with `Join.value?`
(`parkTaskPendingAtCancel = 1` because it is `none`), calls public `Task.Task.cancel` with the sentinel, and
samples the same cell again before releasing the gate (`parkPendingAfterCancel = 1` because it is still
`none`): the cancellation did not take the admitted outcome. It then resolves the gate
(`parkGateReleased = 1`) and awaits that same public cell with `Task.Async.await`; `parkTaskSettled = 1`
records that the await returned, whether the admitted terminal continuation ran or only scheduled its
publisher. Only after the await returns does the controller read the cell again with `Join.value?` and
select its outcome.

**Then.** Cancellation loses to the admitted completion: `parkResult = ok`, and the value read from that
same cell after the await is the moved `Conn`, whose `Conn.acceptedLoopId?` is
`parkMovedLoop = parkTargetTid`. That returned `Conn` carries the target round trip through the existing
public connection I/O:
`parkSentHex = parkReadHex = hex("rh19-composed-request\n")` with `parkSentLen = parkReadLen` equal to that
literal's decimal byte length, and `parkReplyHex = parkRecvHex = hex("rh19-composed-reply\n")` with
`parkReplyLen = parkRecvLen` equal to its decimal byte length, the shell deriving both lengths from the
literals. `parkCloseFailure` and `parkPeerFailure` are `none`. A sentinel, a refusal, or an unresolved cell
after the await fails this `Then`; the fixture serializes `parkResult = none` or `parkResult = refused` with
`parkMovedLoop = -` in that case and skips the round trip, rather than treating it as a setup failure, so
the assertion, not the record shape, is what fails.

**Why.** Once the irreversible commit has admitted completed settlement, setting the task's cancellation
flag must not discard the continuation that returns from the composed park and publishes the reserved
`.ok moved` result. The `none` sample before cancellation, the still-`none` sample after it, the value the
eventual await returns, and the `Join.value?` reading that follows it all come from the same public cell,
and the moved `Conn` must still serve its target loop.

**Public boundaries.** The API exposes no query for `commit_owned` or the commit-applied phase, so the
admitted/pre-delivery subcase constructs that phase with the ordered public gates above — gated target,
one source drive that applies `SUB_REHOME` and queues before the source gates, one acknowledged target
drive that admits the commit — with the caller's task cell still pending at the cancellation. It claims
no direct admission observation and adds no seam. The target-worker-teardown subcase reuses the source
side of that gate, requests the public target stop on the target's own owner lane before the target's
adoption/reservation drive, and finishes the target worker before the source is released, asserting a
typed refusal and the peer's end of stream. Its ordering is the opposite of the post-reservation stop
cases (`stop*`/`stopBefore*`): there the target drive takes the reservation before the public stop and the
held continuation still receives `.ok moved`, with the pending stop cell sampled nonblocking before the
caller release, the retained source-owner route asserted, and the stop and worker completing afterwards;
this subcase asserts the refusal and does not duplicate that `.ok moved` outcome. The
worker-finish-before-result order and that end-of-stream bit are the public observables, not proof of
which native descriptor closed first. The in-drive target-abortAll `conn=0` path —
adoption, commit, `EV_REHOME` dispatch and target-registration removal all inside one target
`driveOnce` — has no deterministic public trigger and no public phase seam. The adopted connection id is
unavailable to the abort at that point: the caller's `Task.Join` failure resolves without waiting for
that id, and the target's native free closes the adopted handle before the loop is destroyed. The peer's
end-of-stream observation after the target-worker teardown is the public consequence of that teardown; it
does not by itself establish which native descriptor closed. Registration/reservation flags, native
identifiers, and file descriptors are owner-side state and are not public properties. The
source-worker-teardown subcase
reuses that same ordered gate sequence and replaces the caller cancellation with the worker's own stop
and exit, asserting the commit-wins `.ok moved` result and the target round trip; the commit-owned
reserved completion must still deliver the moved Conn after the source loop is torn down.

The pinned outbound path is the only public input that carries a delivery route into a move:
`Io.connectPinnedChecked` builds a `Conn` whose `Conn.pinsOwner?` and `Conn.deliverOnOwner` expose the
published route, while a group-accepted `PinnedConn` is opaque and `Runtime.serveGroupCarriers` yields only
the serving function, so the group-accepted direct route has no public extractor into `Conn.rehome`. The
preserved route is observed through the thread a `deliverOnOwner` callback runs on, not through the private
route cell. No public query reports entry into the stop path's delivery gate: the delivery-stop subcase
observes the public stop request while the held continuation is unreleased, then the same cell's `.ok moved`
and the retained-route callback; a pending finish or join does not prove gate entry. The
standalone-stop-after-the-handoff subcase drives the existing public `CarrierLoop.stop` on the target's own
owner lane through the fixture's owner-lane item control, adding no stop route or phase seam. No public API
exposes reservation entry or the adopted native descriptor's close instant, so the ordering is constructed
by driving the target handoff before requesting the stop, sampling the same public stop-completion cell
while the caller is held, and then releasing the caller before the stop is awaited; the subcase asserts
that cell's pending-then-settled readings and the same rehome task's `.ok moved`, not which descriptor
closed first. The separate stop-wins/close-before-refusal branch is not publicly ordered by this subcase
and remains a source-review requirement. The reservation is acquired at the `.ok` handoff, not at the
rehome submission; that delivery precedes the reservation's release, and the reservation/stop arbitration
and the owner-driving drain are owner-side and not publicly observed. No target round trip is asserted
after the stop: public I/O parks while the drain owns the target gate, so no public ordering holds a
continuation through a round trip there. No public cleanup API injects a
throwing cancellation `after`: `Task.Cancel.registerCleanup` accepts only a `start` callback,
`Task.Async.withCleanup` is a finalizer, and public `Task.cancel` passes `pure ()`.

The source-slot-reuse subcase drives only public operations: public `Listener.accept`, public
`Conn.rehome`, public `CarrierLoop.driveOnce`, public `Task.Task.cancel` and connection I/O. A fresh source
loop's table holds the one accepted connection as its only occupied slot, at index 0, and `slot_alloc` takes
the first free index (`c/netuv.c:1506-1519`), so the replacement accept takes index 0. The commit drive
applies `SUB_REHOME_COMMIT` and then polls, so the close
callback that retires the old slot runs before that drive returns (`c/netuv.c:2419-2435,3463-3502`). The
replacement accept is registered only after the commit drive returns and its peer is already connected, so
the connection it processes necessarily takes the freed slot. `Conn` exposes no slot or generation getter,
so the exact index is not publicly readable; the record asserts the public outcomes — the accept's loop
identity, the same task cell's `.ok moved`, the moved loop and the target round trip — and the exact-index
relation follows from the first-free allocator and the fresh loop's single connection. The caller executor is
held at a plain latch item, acknowledged before the target drive, so the cancellation is observed while the
cell is unresolved and no queued completion can run first; no drive's join is awaited on that executor.

RH21 drives only public operations: public `Listener.bind` and `Listener.accept` on a plain listener bound to
a distinct source loop, public `Conn.rehome` before any read or write, and public `Conn.servePinned` from the
target loop's registered owner lane supplied by the fixture's existing `runOnCaller`
(`Runtime.withCarrierLoop`/`Runtime.runOn`). No public API, test hook or native access is added; the source
loop is an ordinary loop worker and the target loop is the caller's own registered carrier loop. It records
the target loop's own owner identity independently through `CarrierLoop.ownerTid?` and binds the listener's
and pre-move connection's accepted-loop ids to the source owner as controls for the moved-loop observation.

A process-wide move-record table admits at most 8192 concurrent in-flight rehome operations. When the table is exhausted, `Conn.rehome` returns a typed `userError` naming the exhausted move-record table; it does not misreport the move as pre-commit or silently drop the target handoff.

The implementation uses three non-private cross-module Lean declarations as in-repository internal
bridges: `CarrierLoop.installOwnerWake` installs the callback that ends a loop owner's executor park,
`Io.wakeCarrierLoop` ends both an idle owner's native poll and its installed executor park, and
`Task.Cancel.reserveCompleted` is the settlement bridge `Io.rehome` calls at its native commit point.
They are non-private because they cross module boundaries, not because they are advertised Lean-private
names; they are not supported consumer-facing API, carry no downstream stability promise, and are not
for downstream use. The fixture reaches `Io.wakeCarrierLoop` only through its private test-local
`wakeOwnerLoop` alias, which neither widens the helper nor promises anything about its shape: the
runtime helper is not a new supported user route. This change adds no new supported consumer-facing
API. The supported public rehome route is `Runtime.Net.Conn.rehome`, which delegates to `Io.rehome`;
`Io.rehome` is an internal implementation entry, not supported consumer-facing API, and carries no
downstream stability promise. RH20 uses the existing `CarrierLoop.stop` through the fixture's private
`carrierLoopStopAlias`; this adds no new public stop route.

## RH20 — an off-owner stop is refused and the owner still tears the loop down

**Actor.** A scenario driver thread and a distinct owner thread holding one live, bound carrier loop.

**Boundary.** `lake exe rehomeTest RH20`, then the private fixture-local test-only alias in
`LeanIn/Exe/RehomeTest.lean`, which wraps the existing public `CarrierLoop.stop`, invoked from the driver
thread while a different thread owns the loop. The alias only reaches the existing `CarrierLoop.stop`; it
adds no new stop entry point.

**Given.** The owner thread creates, binds, bootstraps and registers its carrier loop, records its
thread id, and waits on a one-shot latch. The driver thread is not the owner. While the owner is gated
on that latch, the driver queues one no-op executor item on the owner's executor and reads its held-work
count as `heldBefore`; the queued item makes that reading positive. The driver then releases the latch,
awaits the item's completion, and waits until the owner executor is parked, reading the parked-waiter
count as `parkedBefore`; that reading is positive too. Both readings come from the same executor in the
same run, so they are positive controls for the two counters the cleanup assertion later reads at zero.
No listener and no connection exists, so the scenario holds no adopted handle.

**When.** While the owner is parked, the driver thread invokes the alias, which reaches the stop path
from a thread other than the loop's owner and returns its refusal. The driver then requests the owner's
own stop; the owner wakes, performs its own stop and release, and the driver joins its exit.

**Then.** The foreign stop returns the typed owner-required refusal: `stopOutcome = refused`,
`stopKind = userError`, and `stopText` begins
`Io.CarrierLoop: a loop is driven only by its owning carrier thread` and names the owner's thread id.
Before cleanup the same executor reported `heldBefore > 0` and `parkedBefore > 0`. After the owner's own
stop and release complete (`ownerCleanup = ok`, `ownerCleanupText = -`) and the driver joins the owner
thread (`ownerFinished = 1`), that executor holds no work and no parked waiter
(`heldAfter = parkedAfter = 0`). The scenario holds no adopted handle throughout, and no parked entry is
stranded. The staging failure field is `none`.

**Why.** A second thread driving or stopping the loop would race the owner instead of widening it. The
refusal must happen before any stop effect, so the owner can still stop and free the loop normally
instead of leaving an adopted handle or a parked entry stranded. The positive readings establish that the
zero readings after cleanup come from an executor that first observed real held work and a real parked
waiter, not from an executor that was never exercised.

## RH21 — a fresh accepted Conn rehomes before I/O and serves pinned on the target owner

**Actor.** A public downstream consumer that accepts an ordinary `Conn` on a plain listener bound to a
distinct source loop and routes it to a chosen target loop; a local loopback peer supplies the request and
checks the response.

**Boundary.** The public sequence `Listener.accept` -> `Conn.rehome` -> `Conn.servePinned`, with the handler
started from the target loop's registered owner lane. The source listener is bound with public `Listener.bind`
on a separate loop worker, and the target loop is the caller's own registered carrier loop, created through
`Runtime.withCarrierLoop` inside the fixture's existing `runOnCaller` driver; the handler is invoked on that
driver's own lane through `Runtime.runOn`, which is the registered target-owner lane `Conn.servePinned` checks.
No public API or test hook is added, and no native state is read directly.

**Given.** One source loop worker with a plain exclusive listener on `127.0.0.1` port `0`, and the caller's
distinct target loop bound and registered on the calling thread. One in-process loopback peer connects to the
announced source address and waits at a gate before sending the fixed request `rh21-request\n`; the fixture
later releases that gate only after the accepted connection has been rehomed. The peer's read bounds it to the
exact reply and end of stream.

**When.** The caller accepts a fresh `Conn` with public `Listener.accept`, records its pre-move loop id, calls
public `Conn.rehome` to move it to the target loop before any read or write, releases the peer's gate, and
calls public `Conn.servePinned` on the moved connection with the target loop's executor. The handler records
its entry thread and its pinned connection's loop id, reads the peer's request line, and sends the literal
reply `rh21-reply\n`; the route then closes the connection.

**Then.** `sourceTid` and `targetTid` are numeric thread ids and differ, so the target loop is distinct from
the source loop. The affirmative controls hold: `listenerLoop = acceptedBefore = sourceTid`, showing the
accepted-loop detector names the source loop before the move. `rehome = ok`; `movedLoop`, `pinnedLoop` and
`bodyEntryTid` all parse as decimal thread ids and all equal `targetTid`. `serve = ok`, `bodyEntries = 1`, and
`serverSentHex`/`serverSentLen` are the literal reply. The peer's round trip is bound byte for byte:
`serverReadHex` = `clientSentHex` and their lengths equal, and `clientRecvHex` = `serverSentHex` and their
lengths equal, with both directions matched against the fixed request and reply literals by the shell.
`clientEof = 1`, and `clientFailure`, `closeFailure`, `sourceFailure` and `failure` are all `none`.

**Why.** The advertised route is the composition of an ordinary accept, a pre-I/O move and pinned serving on
the connection's new owner. Observing only the move or only a handler would leave open a route that refuses the
serve from the target owner or runs the handler elsewhere; binding the moved loop, the pinned loop and the
entry thread to the independently captured target owner, with both directions of the peer exchange, pins the
whole advertised composition.

## RP2 — a default-pump failure settles a pending move and the next move restarts the pump

**Actor.** A runtime client with a plain listener bound on the default context, a distinct target loop
worker, and local loopback peers; the default pump is parked after a completed echo round trip.

**Boundary.** `lake exe rehomeTest RP2`, driven at the public `Conn.rehome` completion cells: two public
`Conn.rehome` calls with default-context sources to the target loop, the original connection's post-rollback
round trip, and the second move's target round trip. The pump failure is staged through the public
test-support seam `Io.stageDefaultPumpFault` (paired with `Io.clearDefaultPumpFault`, which empties the
single-slot staged fault so a fault not taken by one pump cannot fire in a later pump).

The default-pump fault seam (`Io.stageDefaultPumpFault` / `Io.clearDefaultPumpFault`) is a test-support
surface for deterministic default-pump-failure coverage, not a consumer contract: it exists so the failure
settlement and restart paths can be reached deterministically without a native trigger, and it promises no
downstream API stability.

**Given.** A plain listener is bound on the default context, so the default pump is running. Two fresh
connections are accepted from it, each with its own loopback peer parked at a gate, and one echo round trip
completes with both directions matching the fixed literals; that completion is the sync point at which the
pump has serviced the connection and its submission queue is empty. A listener with a parked accept is
installed on the target worker loop so the target owner keeps driving while the moved connection's I/O is
outstanding. The client first clears any staged fault with `Io.clearDefaultPumpFault` before staging
`Io.stageDefaultPumpFault (.userError "rp2 staged pump fault")`.

**When.** The client spawns public `Conn.rehome` for the first fresh default-context connection to the
target loop and waits on a caller-side launch barrier behind its first step. That step registers the move
on the default and target tables, queues the native move, finds the live pump, and wheel-wakes the default
loop; the pump's next iteration takes the staged fault at its top before any native run, so the move is
never applied. The client waits for `Io.pumpTid?` to report `none` (the pump's own exit on both the fixed
and cut trees), then spawns public `Conn.rehome` for the second fresh default-context connection to the
same target loop and awaits its completion.

**Then.** After move #2 completes, the same non-blocking `Join.value?`-isSome detector reads both public
task cells: `rehome2Cell = resolved` is the affirmative control, and `rehome1Cell = resolved` with
`rehome1 = refused`, `rehome1Kind = userError` and `rehome1Text` carrying the typed prefix
`Io.rehome: the default loop's pump failed before the move settled: `. Because move #1's cell resolved,
the client awaits its public task (its cell settles only after the rollback ran) and probes the original
connection with one request/reply round trip: `oldProbed = 1`, `oldReadHex = oldPeerSentHex` = the fixed
request literal and `oldReplyHex = oldPeerRecvHex` = the fixed reply literal with the shell-derived
lengths. Move #2 succeeds on a fresh pump: `rehome2 = ok`, `movedLoop = targetTid`, and
`movedReadHex = movedPeerSentHex` = the fixed request literal and `movedReplyHex = movedPeerRecvHex` =
the fixed reply literal with the shell-derived lengths. `pumpBefore` is `some <tid>` and
`pumpAfterFault = none`; `echoRound = 1`; the peer, close, target-worker and staging failure fields are
`none`. A first move that resolves `ok` or stays pending, a second move that refuses, a wrong prefix or
missing round trip byte fails this `Then`.

**Why.** A pump failure must not strand a move whose registration was already parked: settlement must
deliver the typed error, run the rollback, and leave the original connection usable, while the failed pump's
entry must not block the next move from starting a fresh pump and carrying its own connection to the
target. Reading both cells with the same `Join.value?` detector shows that a pending reading comes from an
exercised detector, not from an unexercised one.

## RP3 — a default-pump failure after the target admitted a move's commit

**Actor.** A runtime client with a plain listener bound on the default context (the default pump parked
after a completed echo round trip), a target loop worker with ordered drive gates, two fresh default-source
connections each with a loopback peer parked at a gate, and a fresh default-source connection for the restart
echo.

**Boundary.** `lake exe rehomeTest RP3`, driven at the two public `Conn.rehome` completion cells for the
parked moves, the first moved connection's peer end-of-stream observed while the target loop stays live, and
a subsequent public `Conn.rehome` on a fresh default-source connection with its echo round trip. The pump
failure is staged through the public test-support seam `Io.stageDefaultPumpFault`.

**Given.** A plain listener is bound on the default context, so the default pump is running, and one echo
round trip completes with both directions matching fixed literals as the sync point. A target loop worker is
gated on its own drive latch. Two fresh default-source connections are accepted, each with a peer parked at
a gate; a third fresh default-source connection waits with a peer that carries the restart echo. The
client first clears any staged fault with `Io.clearDefaultPumpFault` before staging the fault.

**When.** The client spawns public `Conn.rehome` for the first fresh connection to the target loop and waits
on a launch barrier behind its first step. Accepting the second fresh connection requires a default-pump
iteration after the move was queued, syncing that the pump applied `SUB_REHOME` and queued the target
handoff. The client then holds the default loop in a public `Io.takeover` driver session, drives the target
owner once at its gate so it applies `SUB_REHOME_FD`, admits the commit and dispatches the adoption
acknowledgement, leaving move #1's waiting step parked at its finish await with the delivery reservation
taken and the commit still queued. The client stages `Io.stageDefaultPumpFault (.userError "rp3 staged pump
fault")`, releases the session, and spawns public `Conn.rehome` for the second fresh connection: its first
step queues the source move and starts a fresh pump, whose next iteration takes the staged fault at its top
and dies before applying anything. The client observes the pump's exit (`Io.pumpTid? = none`), reads both
public task cells non-blockingly with `Join.value?`, and spawns a restart `Conn.rehome` of the third fresh
default-source connection to the caller's live loop, performing its request/reply echo when the move
succeeds. Finally one gated target-owner drive services the settlement's queued `SUB_CLOSE`, and the first
connection's peer reads end of stream non-blockingly.

**Then.** On the fixed tree both `rehome1Cell = resolved` and `rehome2Cell = resolved`, each outcome refused
with `userError` and the typed prefix `Io.rehome: the default loop's pump failed before the move settled: `.
The restart rehome's `restartCell = resolved` and `restartEcho = ok`: `restartMovedLoop = callerTid`, and
`restartReadHex = restartPeerSentHex` is the fixed restart request literal while
`restartReplyHex = restartPeerRecvHex` is the fixed reply literal, with matching shell-derived lengths,
`restartPeerEof = 1` and clean restart failures. The first peer's `peerCell = resolved` and `peerEof = 1`
with `targetLive = 1` and clean target/peer failures. `pumpBefore = some <tid>`, `pumpAfterFault = none`,
`echoRound = 1`. On the unfixed cut tree both move cells stay pending, the restart cell resolves refused with
`Io.rehome: the default loop's driver could not be restarted:`, and the first peer's EOF stays pending. A
resolved `.ok` move, a pending first move, a wrong prefix, a non-matching restart byte or a false restart
cell fails this `Then`.

**Why.** A default pump that fails after a target adopted a move's commit must settle the waiting finish
registration with the typed failure and close the adopted handle, while a concurrently parked move must roll
back pre-commit rather than strand its cell; the pump must remain restartable so a later default-source move
succeeds, and the peer's end of stream while the target loop is live proves the settlement's close serviced
by the target drive closed the adopted handle.

## Close-refusal ownership boundary

When the target loop has adopted the rehomed descriptor but refuses the delivery reservation, the move is in
the close-before-refusal window: the target already began stopping, and the target loop owns the adopted
handle from the shim's adoption until `CarrierLoop.shutdownAndFree`'s native free closes it (`close_all`). The
handoff first attempts the close submission where the target's drive can still service it; an acknowledged
close reports the typed teardown refusal. A refused close submission falls back to waiting on the free — the
reclaimer — and settles from the free's recorded outcome: a successful free reports the typed teardown
refusal `Io.rehome: the target loop was torn down before the move was delivered`, because the free's
`close_all` proves closure; a refused or failed free is reported as that free error, distinct from the typed
refusal, so closure is never claimed. A thrown close submission's error is reported as a secondary diagnostic
while the free's recorded outcome remains the settlement: a successful free still reports the typed teardown
refusal, and a refused or failed free is reported as that free error.

The exact public boundary is the `Conn.rehome` completion cell, through which the caller observes the move's
`IO.Error`; the adopted handle is never returned, and the close submission refusal has no separate public
status. Closure is observable only through the adopted peer's end of stream after the target loop's
teardown. The target's queue and stopping state and the adopted descriptor are not exposed by public
operations.

## Dispatch-mode accept-error boundary

The public loopback API does not provide a deterministic way to trigger a dispatch-mode `on_conn_dispatch`
`uv_accept` failure. When that callback reports a negative status, the dispatch route forwards the actual
status through `EV_ACCEPT_FAIL` with `conn=0` and no ticket. The standard `on_conn` callback is unchanged
and makes no negative-status forwarding claim. On linked Linux libuv the accept callback reports status 0
for `EMFILE`, and the status-0 public no-slot path is separate. Event 13 may carry a callback status, a
standard/dispatch `uv_accept` result, or a shim reason; accept errors use `conn=0`/no ticket.

## Command

Build the executable once, then run the selected scenarios:

```bash
nix develop -c lake build rehomeTest
nix develop -c bash tests/rehome.sh RH1 RH2 RH3 RH4 RH5 RH6 RH8 RH9 RH10 RH10a RH11 RH12 RH13 RH14 RH15 RH16 RH18 RH19 RH20
nix develop -c bash tests/rehome.sh RH21
nix develop -c bash tests/rehome.sh RP2
nix develop -c bash tests/rehome.sh RP3
```

Omitting ids runs the command's supported selection. RH7 remains individually selectable with
`nix develop -c bash tests/rehome.sh RH7`; the shell applies `ulimit -n 256` only when RH7 is selected.
RH21, RP2 and RP3 are selected explicitly, as their focused checks; the shell's supported default union above
remains the nineteen scenarios that exclude RH7, RP2 and RP3.

The shell requires the built binary, reads `MAX_CONN` and `MAX_SUBMIT` from the `#define` lines in
`c/netuv.c`, and exports `REHOME_MAX_CONN` and `REHOME_MAX_SUBMIT`, so no capacity is copied into the
contract or the fixture. Exit 0 means every selected scenario's record holds; exit 1 is a scenario's own
`Then`; exit 2 is a setup error — a missing binary, an unreadable capacity, a scenario that does not
complete, or an absent, repeated or malformed record.
