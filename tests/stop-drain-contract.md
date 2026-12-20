# The stop/drain admission boundary

This contract pins the public decisions that linearize with executor shutdown: a foreign push on an owner's
pinned lane, a foreign push on the shared list, the drain-owned sink's continuing use, the opaque owner-stop
capability's one-settlement-per-registration arbitration, and the settlement of a parked computation at the
close. In the first two the executor's stop has already published the close, the owner loop
has left, and nothing will read either queue again; the contract is that the push is refused at the door rather
than appended behind a drain that has already passed, and that accepted work queued before the close is
delivered exactly once by the owner. The third pins the capability's register/cancel/commit outcomes, including a
commit or cancel minted for another worker and the closed admission after the stop.

The actors are foreign clients of a public executor: a producer thread that holds no owner identity, a
capability holder for one worker, a channel caller holding a context it built itself, an off-carrier caller
using the runtime's `Handle`, a caller owning its carrier loop that awaits one stall read on a live loopback
connection, a caller that starts a real worker-0 carrier and reads its loopback pinned closes' own outcomes
after `Carriers.join` (SD43), a serving caller driving `Runtime.serveShared` on its own carrier loop whose
accepted body awaits one ordinary read across a stop (SD44), a served pinned body that stops its own
executor and then enters a public `Pinned.sleep` on a never-firing clock (SD45), and a caller-owned carrier-loop
caller with pending direct/general raw reads and a foreign steward thread invoking public `Runtime.Io.stop`
(SD46/SD47). The boundary is the
public surface — the executor's `newMetered`, `pushPinnedRaw`, `pushInjectRaw`, `stop`,
`Runtime.startCarriers`/`Carriers.join`, `snapshot`, `ownerStop` and the capability's
`register`/`cancel`/`commit`; the `Channel` operations stepped under a public `Task.Ctx`;
`Runtime.handle`/`Handle.spawn`; the public `OwnerStop` capability's
`register`/`firesOnRegisteredLane?`/`commit`/`commitOwner` on the real worker-`1` carrier (SD42);
`LeanIn.Net.Tcp.PinnedClient.connect`/`close` and public `Task.Ctx.at` with `Runtime.ownerIdentities` for the
capability-less leader context; public `Pinned.sleep`/`Pinned.await`/`Pinned.handle` on a served pinned route;
and `Runtime.withCarrierLoop`/`Runtime.serveShared`/`Runtime.serveSingleOwner`/
`Runtime.Io.recvStall`/`Runtime.Io.recvRaw`/`Runtime.Io.closeRaw` and foreign `Runtime.Io.stop` with the
`Runtime.npUvConnect` submission fill — with the snapshot's `pinned`, `inject`
and `stopping`, the operations' returned results, the fill's same-run refusal, the raised `IO.Error`, the close
outcome cells and completion counts, the body's recorded read outcome, `stopping` at its return, and the
serving call's or route's result as the observable outcome. No scenario reads a private lane, readiness word,
queue internal, waiter list or test-only hook, and none uses an elapsed time or a timeout to decide an
outcome. SD24, SD26 and SD44's flag files synchronise the caller and its loopback client peer; they carry no
outcome and never substitute for an assertion.

Run one scenario, from the repository root:

```sh
nix develop -c bash tests/stop-drain-contract.sh SD1
nix develop -c bash tests/stop-drain-contract.sh SD8
nix develop -c bash tests/stop-drain-contract.sh SD8S
nix develop -c bash tests/stop-drain-contract.sh SD8T
nix develop -c bash tests/stop-drain-contract.sh SD9
nix develop -c bash tests/stop-drain-contract.sh SD13
nix develop -c bash tests/stop-drain-contract.sh SD14
nix develop -c bash tests/stop-drain-contract.sh SD18
nix develop -c bash tests/stop-drain-contract.sh SD18T
nix develop -c bash tests/stop-drain-contract.sh SD18TN
nix develop -c bash tests/stop-drain-contract.sh SD18TO
nix develop -c bash tests/stop-drain-contract.sh SD20
nix develop -c bash tests/stop-drain-contract.sh SD21
nix develop -c bash tests/stop-drain-contract.sh SD4N
nix develop -c bash tests/stop-drain-contract.sh SD23
nix develop -c bash tests/stop-drain-contract.sh SD24
nix develop -c bash tests/stop-drain-contract.sh SD26
nix develop -c bash tests/stop-drain-contract.sh SD28
nix develop -c bash tests/stop-drain-contract.sh SD29
nix develop -c bash tests/stop-drain-contract.sh SD30
nix develop -c bash tests/stop-drain-contract.sh SD27
nix develop -c bash tests/stop-drain-contract.sh SD11
nix develop -c bash tests/stop-drain-contract.sh SD12
nix develop -c bash tests/stop-drain-contract.sh SD15
nix develop -c bash tests/stop-drain-contract.sh SD17
nix develop -c bash tests/stop-drain-contract.sh SD39
nix develop -c bash tests/stop-drain-contract.sh SD40
nix develop -c bash tests/stop-drain-contract.sh SD41
nix develop -c bash tests/stop-drain-contract.sh SD42
nix develop -c bash tests/stop-drain-contract.sh SD43
nix develop -c bash tests/stop-drain-contract.sh SD44
nix develop -c bash tests/stop-drain-contract.sh SD45
nix develop -c bash tests/stop-drain-contract.sh SD46
nix develop -c bash tests/stop-drain-contract.sh SD47
```

The pinned settlement scenarios (SD11, SD12, SD15, SD17, SD45) serve one real local loopback peer through the
public `Runtime.serveGroupCarriers` route; the fixture starts the peer after the route announces its address.
SD18T, SD18TN (which also carries the SD18TNC subcase) and SD43 run loopback `PinnedClient` closes against a
local listener whose connections the fixture's peer holds: SD18T and SD18TN on a caller-owned carrier loop, and
SD43's gated pair and capability-less leader phase on a real worker-0 carrier started with
`Runtime.startCarriers` and read after `Carriers.join`, with the ungated pair as the same-run both-`ok` control.
SD23 drives the public `Handle.spawn` against a stopped executor. SD24, SD26 and SD44 drive the public
`Runtime.serveShared` route with a real loopback client peer and stop the executor from a steward thread: SD24's
refused root is a later accepted connection, SD26's accepted body finishes after the stop, and SD44's accepted
non-pinned body's awaited `Conn.recv` completes from the peer's post-stop byte. SD4N steps the public `Channel`
operations under caller-built contexts, so the stoppable no-capability refusal and the synthetic control are read
at their own step. SD24, SD26 and SD44's client peer waits on contract-owned flag files between its connections;
those waits order the fixture's own actions and never decide an outcome. SD2,
SD3, SD4, SD4C, SD4M, SD6, SD7, SD10, SD12N, SD16, SD18TC, SD19 and SD25 are selectable too; each answers the
setup error naming the public boundary that cannot schedule its distinguishing observation, rather than
reporting an assertion result. SD39 fills one caller-owned carrier's native submission queue from the loop step
that awaits a stall read, so the refused read's cleanup close is read at its own public error and the stopped
owner's lane is read afterwards. SD40 parks a public `Channel.recv` on the owner carrier at worker `1` and
drives the public `Channel.send` from the caller root on worker `0` under a caller-built `Task.Ctx.at` context
that claims lane `1`, so the settlement classifies as the foreign-safe one and the public broadcast counter is
read once before and once after it. SD41 is a compile-time boundary: it builds a consumer module per name
against each supported public import and reads the compiler's own answer, so it runs no caller driver and reads
no runtime state. SD42 runs the public owner-stop provenance route on one real worker-`1` carrier: a
same-owner `commitOwner` from the carrier's genuine firing lane and a direct `commitOwner` from the
unregistered caller thread, each measured by the public broadcast counter against its own before/after readings.
SD46 and SD47 compile a public Lean caller on a caller-owned carrier loop serving loopback connections through
`Runtime.serveSingleOwner` with a foreign steward thread invoking `Runtime.Io.stop`: SD46's one direct-view
`Io.recvRaw`, one general ticketed `Io.recvRaw` (non-owner fallback) and same-process silent loopback peer observe
settlement, admission closure, post-stop refused admissions and a usable cleanup close; SD47 adds two throwing
general ticketed raw callbacks around one normal direct callback to observe all-settlement aggregation. Their
test-only private externs `np_ctx_raw_live_t` and `np_ctx_direct_live` name existing production exports; no
production export or private registry/list is added or read. The silent loopback peer records only that it held
the declared number of connections open and sent no bytes.

Exit status: `0` the selected scenario's `Then` and its staged prerequisites hold; `1` the selected scenario's
own `Then` does not hold; `2` a setup error before the assertion (the fixture's `controls` link inputs did not
build from this tree, the temporary caller did not compile or link, the caller did not run or exit normally, the
record is absent, repeated or malformed, or a staged public state — the pre-close detector reading, exactly-once
delivery of the accepted item, or `stopping` — is not the one the fixture set up). A build, link, invocation or
watchdog failure is never the scenario's own assertion failure.

The shell compiles a temporary Lean caller from the heredoc in `tests/stop-drain-contract.sh` and links it
against this checkout's objects, the way `tests/pinned-cross-executor-cancel-contract.sh` does. Building the
fixture's `controls` target first is what produces the `.c.o.export` objects for the module closure; a library
module build alone does not. No source file is edited and no `LeanIn/Test/Control.lean` mode is added.

## Records

One record line per run, printed by the caller after the executor has stopped and its owner loop has returned:

```
sd|scenario=SD1|preItem=<n>|postItem=<n>|laneAfterPrePush=<n>|deliveredIds=<ids>|deliveredCount=<n>|laneAfterLoop=<n>|stopping=<0|1>|laneBeforePost=<n>|laneAfterPost=<n>|deliveredAfterPost=<ids>|deliveredCountAfterPost=<n>|done=1
```

```
sd|scenario=SD8|preItem=<n>|postItem=<n>|injectAfterPrePush=<n>|deliveredIds=<ids>|injectAfterLoop=<n>|stopping=<0|1>|injectBeforePost=<n>|injectAfterPost=<n>|deliveredAfterPost=<ids>|done=1
```

```
sd|scenario=SD8S|prePushResult=<ok|error>|injectAfterPrePush=<n>|deliveredAfterPre=<n>|injectAfterLoop=<n>|stopping=<0|1>|postPushResult=<ok|error>|postPushKind=<userError|other|->|injectAfterPost=<n>|deliveredAfterPost=<n>|done=1
```

```
sd|scenario=SD8T|preItem=<n>|postItem=<n>|preAdmission=<accepted|refused>|injectAfterPrePush=<n>|deliveredIds=<ids>|injectAfterLoop=<n>|stopping=<0|1>|postAdmission=<accepted|refused>|injectAfterPost=<n>|deliveredAfterPost=<ids>|done=1
```

```
sd|scenario=SD18|workers=<n>|ownerCancel=<ok|none>|wrongOwnerCancel=<ok|none>|wrongOwnerCommit=<accepted|refused>|ownerCommit=<accepted|refused>|repeatCommit=<accepted|refused>|laneAfterWrongOwnerCommit=<n>|laneAfterOwnerCommit=<n>|laneAfterRepeatCommit=<n>|postStopRegister=<some|none>|postStopCommit=<accepted|refused>|laneAfterStop=<n>|laneWorker1AfterStop=<n>|delivered0=<n>|delivered1=<n>|pairs=<id@worker,...|->|stopping=<0|1>|laneAfterPostCommit=<n>|done=1
```

```
sd|scenario=SD9|preItem=<n>|postItem=<n>|injectAfterPre=<n>|deliveredIds=<ids>|injectAfterLoop=<n>|stopping=<0|1>|injectAfterPost=<n>|deliveredAfterPost=<ids>|done=1
```

```
sd|scenario=SD13|preRegister=<some|none>|laneBeforeStop=<n>|laneAfterStop=<n>|postRegister=<some|none>|laneAfterPostRegister=<n>|postCommit=<accepted|refused>|laneAfterPostCommit=<n>|stopping=<0|1>|done=1
```

```
sd|scenario=SD14|workers=<n>|register0=<some|none>|register1=<some|none>|lane0=<n>|lane1=<n>|delivered0=<n>|delivered1=<n>|pairs=<id@worker,...|->|stopping=<0|1>|done=1
```

```
sd|scenario=SD18T|connect1=<ok|error:kind>|connect2=<ok|error:kind>|ungatedA=<ok|error:kind>|ungatedB=<ok|error:kind>|ungatedSettles=<n>|gatedA=<ok|error:kind>|gatedB=<ok|error:kind>|gatedSettles=<n>|done=1
```

```
sd|scenario=SD4N|stoppableToken=<some|none>|syntheticToken=<some|none>|readySend=<sent|full|closed>|readyRecv=<value:n|empty|closed>|closedSend=<sent|full|closed>|closedRecv=<value:n|empty|closed>|stoppableSend=<sent|full|closed|none>|sendDrained=<value:n|empty|closed>|sendResidue=<value:n|empty|closed>|stoppableRecv=<value:n|empty|closed|none>|recvQueued=<value:n|empty|closed>|syntheticSendBefore=<sent|full|closed|none>|syntheticSendLater=<sent|full|closed|none>|syntheticSendQueued=<value:n|empty|closed>|syntheticRecvBefore=<value:n|empty|closed|none>|syntheticRecvLater=<value:n|empty|closed|none>|done=1
```

```
sd|scenario=SD18TN|connect=<ok|error:kind>|leader=<ok|error:kind>|follower=<ok|error:kind>|followerSettles=<n>|second=<ok|error:kind>|secondNow=<ok|error:kind|none>|leaderAtSecond=<ok|error:kind|none>|stoppingAtSecond=<0|1>|programRuns=<n>|ncConnect=<ok|error:kind>|ncLeader=<ok|error:kind|none>|ncCanceledTerminal=<ok|error:kind|none>|ncCanceledContinuations=<n>|ncLiveTerminal=<ok|error:kind|none>|ncLiveContinuations=<n>|ncParkedBeforeStop=<0|1>|ncStopping=<0|1>|done=1
```

```
sd|scenario=SD18TO|connect=<ok|error:kind>|toForgedClose=<ok|error:kind|none>|toOwnerClose=<ok|error:kind|none>|done=1
```

`secondNow` and `leaderAtSecond` are the second close's outcome and the leader's, read at the instant the
second close returned and before the leader's native completion can run; the local refusal is therefore
distinguished from a parked follower that later receives the leader result. The `nc` fields are the SD18TNC
subcase on its second loopback connection: `ncCanceledTerminal` and `ncLiveTerminal` are the two typed-sidecar
followers' outcome cells, and their continuation counters are read beside them. The scenario does not read
`closeWaiters` or any OwnerStop registry — those are private — so the record carries no waiter or hook count.

```
sd|scenario=SD39|submissionRefused=<0|1>|recvError=<cleanup-close-refused|ok|userError|other>|calibrationHook=<0|1>|ownerLaneItems=<n>|done=1
```

```
sd|scenario=SD40|forgedMatch=<some:true|some:false|none>|control=<some:true|some:false|none>|route=<commitStop|commitStopOwner|other>|beforeWake=<n>|afterWake=<n>|wakeDelta=<n>|done=1
```

```
sd|scenario=SD41|withFiringLane=<available|unavailable>|workerLoop=<available|unavailable>|noteTid=<available|unavailable>|ownerRead=<OptionBool>|done=1
```

```
sd|scenario=SD42|ownerMatch=<some:true|some:false|none>|ownerAdmission=<accepted|refused>|ownerBefore=<n>|ownerAfter=<n>|ownerWakeDelta=<n>|detectorParked=<n>|detectorAdmission=<accepted|refused>|detectorBefore=<n>|detectorAfter=<n>|detectorWakeDelta=<n>|detectorConsumed=<0|1>|directParked=<n>|directMatch=<some:true|some:false|none>|directAdmission=<accepted|refused>|directBefore=<n>|directAfter=<n>|foreignWakeDelta=<n>|done=1
```

`withFiringLane`, `workerLoop` and `noteTid` are `available` only when the name compiles against at least one
supported public import, and `unavailable` only when every one of them refuses it with the unknown-identifier
error that names it. The absence is about these three exact caller-controlled lane/TID helper names only: the
runtime still records and publishes its own TID metrics (`Carriers.tids` and the per-carrier counter entries),
which are runtime-populated readings rather than a caller-facing registration call. `ownerRead` is `OptionBool`
only when the safe classifier resolves and the signature the compiled module reports is exactly
`BaseIO (Option Bool)`; another return type is reported as its own text and makes the record a setup error, never
an assertion result.

`ownerMatch` and `directMatch` are `OwnerStop.firesOnRegisteredLane?` readings; `detectorParked` and
`directParked` are the public `Snapshot.parked` readings at the two staged foreign calls; each `*WakeDelta` is
its own `after - before` public `Snapshot.pinnedBroadcasts` difference; and `detectorConsumed = 1` is the
detector action's own consumption before the measured call.

`forgedMatch` and `control` are `Ctx.matchesCurrentOwnerStop` readings against the owner lane's capability, on
the caller-built context that evaluates the send on worker `0` and on the owner-issued control. `beforeWake` and
`afterWake` are the public `Snapshot.pinnedBroadcasts` readings around the send, and
`wakeDelta = afterWake - beforeWake`. `route` is the recorded classifier of that public delta alone: exactly one
increment is `commitStop`, no increment is `commitStopOwner`, and any other delta is `other`. It is not a
caller-owned label, a receiver-delivery timing reading, or a claim about which branch inside the fixture ran;
`wakeDelta` stays the separate numeric witness.

```
sd|scenario=SD23|liveSpawn=handle|liveRuns=<n>|stopping=<0|1>|stoppedSpawn=<closed|handle|userError|other>|done=1
```

```
sd|scenario=SD27|stoppable=<none|error:kind>|synthetic=<none|ok:none|ok:bytes:n|error:kind>|serve=<ok|error>|done=1
```

SD27's loopback client record is the three-field form (`client first second third`); its `first` is the accepted
connection read to the server's close after the peer's one byte.

```
sd|scenario=SD24|serve=<ok|error>|serveKind=<userError|other|->|serveText=<text>|bodyRuns=<n>|stopping=<0|1>|stoppingAtBodyReturn=<0|1>|steward=<text|->|done=1
```

SD26's caller record adds only `releasedBeforeServed=<0|1>` after `stoppingAtBodyReturn` and otherwise uses the
same shape with `scenario=SD26`. SD26 claims only the accepted body's post-stop outcome and the serving call's
clean return; the owner-poll sink's positive→post-zero detector belongs solely to SD25E's already-settled child,
because SD26's gated body has not reached its commit and produces no prompt before the release. `serveText`
and `steward` are one line with `|` and newlines replaced by `/`; an absent text is `-`. The loopback client peer writes its own record, read beside
the caller's:

```
client|first=<closed|timeout|none>|second=<closed|timeout|none>|third=<refused|open|error>|releasedBeforeServed=<0|1>
```

SD26's client record carries the first three fields only. `first` is the prior accepted connection read to the
server's close; `second` is the connection whose root is refused (SD24 only; `none` otherwise), read to close;
`third` is a connect attempted after the serving call returned; and SD24's `releasedBeforeServed` is the client's
reading of the served marker at the instant it releases the pending prior body through that connection's I/O.

```
sd|scenario=SD11|armed=<0|1>|routeOutcome=<text>|control=<n|none>|outcome=<error|value|none>|outcomeKind=<closed|userError|otherError|none>|settles=<n>|contWorker=<n|none>|laneResidue=<n>|stopping=<0|1>|done=1
```

```
sd|scenario=SD12|timerWins=<value|closed|userError|otherError|none>|timerWinsSettles=<n>|stopWins=<value|closed|userError|otherError|none>|stopWinsSettles=<n>|lateAdds=<0|1>|laneResidue=<n>|stopping=<0|1>|routeOutcome=<text>|done=1
```

```
sd|scenario=SD43|connect1=<ok|error:kind>|ungatedA=<ok|error:kind>|ungatedB=<ok|error:kind>|ungatedSettles=<n>|connect2=<ok|error:kind>|gatedA=<ok|error:kind>|gatedB=<ok|error:kind>|gatedSettles=<n>|connect3=<ok|error:kind>|capLeader=<ok|error:kind>|capFollower=<ok|error:kind>|capLeaderSettles=<n>|capFollowerSettles=<n>|done=1
```

```
sd|scenario=SD44|serve=<ok|error>|serveKind=<userError|other|->|bodyRuns=<n>|recv=<ok:bytes<n>:<text>|ok:none|error:kind>|stopping=<0|1>|stoppingAtBodyReturn=<0|1>|steward=<text|->|done=1
```

SD44 uses the same three-field client record as SD26 (`client first second third`). Its `first` is the accepted
connection read to the server's close after the peer sends its post-stop byte; `second` is `none` and `third` is
the connect attempted after the serving call returned.

```
sd|scenario=SD45|bodyRuns=<n>|stopping=<0|1>|outcome=<error|value|none>|outcomeKind=<closed|userError|otherError|none>|settles=<n>|contWorker=<n|none>|routeOutcome=<text>|done=1
```

The SD43 `connect1`, `connect2` and `connect3` fields are the three loopback connects (ungated control, gated
pair, capability-less leader phase). `ungatedA`/`ungatedB`, `gatedA`/`gatedB` and `capLeader`/`capFollower` are
the closes' own `Net.Error` outcome cells, read after `Carriers.join`; `gatedA` is the ring follower and `gatedB`
the slot leader, exactly as in SD18T. `ungatedSettles` and `gatedSettles` count both closes' completion
continuations; `capLeaderSettles` and `capFollowerSettles` count the capability-less leader's and
capability-bearing follower's own completions. SD45's `outcome`/`outcomeKind`/`settles`/`contWorker`/`routeOutcome`
use the same labels as SD11: the body records the `Pinned.handle` outcome, `settles` counts its settlement
continuations, `contWorker` is the carrier index that ran the settled continuation, and `routeOutcome` is the
pinned serving route's own result.

```
sd|scenario=SD46|stop=<ok|error>|stopErrorKind=<kind|->|stopErrorText=<text|->|rawSettled=<n>|rawErrorKind=<kind|->|rawErrorText=<text|->|rawLiveBefore=<n>|rawLiveAfter=<n>|directSettled=<n>|directErrorKind=<kind|->|directErrorText=<text|->|directLiveBefore=<n>|directLiveAfter=<n>|postRawAdmission=<refused|accepted>|postRawErrorKind=<kind|->|postRawLive=<n>|postDirectAdmission=<refused|accepted>|postDirectErrorKind=<kind|->|postDirectLive=<n>|cleanupClose=<0|1>|steward=<text|->|done=1
```

```
sd|scenario=SD47|stop=<ok|error>|stopErrorKind=<kind|->|stopErrorText=<text|->|rawAInvoked=<0|1>|rawBInvoked=<0|1>|rawOrder=<A-first|B-first|->|directSettled=<n>|directErrorKind=<kind|->|directErrorText=<text|->|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=<message|->|done=1
```

`kind` is `userError` or `other`; absent text is `-`; error text and steward messages are one line with `|` and
newlines replaced by `/`. SD46's `postRawAdmission=refused`/`postDirectAdmission=refused` mean the post-stop
`Io.recvRaw` attempt delivered an error, whose kind is `postRawErrorKind`/`postDirectErrorKind`; `accepted` means
it delivered success. `rawLiveBefore`/`rawLiveAfter`/`postRawLive` come from the existing production
`np_ctx_raw_live_t` export, and `directLiveBefore`/`directLiveAfter` from the owner-thread `np_ctx_direct_live`
query; the pre-stop readings and the post-stop absences use the same detector. SD47's `rawOrder` names which
throwing raw callback was invoked first and `stopErrorText` carries the first-thrown sentinel first and the other
sentinel as well. The silent loopback peer's separate record is `peer|connected=<n>|sent=0`.

In SD11's `outcomeKind` (and in SD15's and SD17's), `closed` labels exactly the contract's designated closed
message (`Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle`); any other user error
is `userError`, and a non-user error is `otherError`. SD12's `stopWins` uses the same labels. The SD11 record
shape is used by SD15 and SD17. `routeOutcome` is the public route's own outcome text,
`outcome` is the body's recorded result, `settles` counts the settlement continuations that ran, `contWorker` is
the carrier index that ran the settled continuation (from the executor's own carrier counters), and
`laneResidue` is the owner's lane length after the route returned (and, for SD17, after the recorded foreign
completion was fired).

Every `lane`-named field is a scalar depth read from the public `Snapshot.pinned`: one `Nat` per worker, with no
payloads, so a lane's contents are not recoverable from a snapshot. A depth of `0` is an empty lane; a payload's
own identity is observable only through delivery, which the scenarios that run a carrier record as
`deliveredIds`.

`deliveredIds` and `deliveredAfterPost` are the fire callback's own list of item identities, comma separated in
fire order; an empty list is written as the empty string. The shell requires exactly one complete record for the
selected scenario, with exactly the fields above in that order, each once. A missing, repeated, extra, reordered
or non-decimal field is a setup error.

`laneAfterPrePush` and `injectAfterPrePush` are the same public detector the post-close absence is read with,
taken while the accepted pre-close item is known to be queued and no loop is running: they are the affirmative
control that the detector sees work in the same invocation, so `laneAfterPost = 0` and `injectAfterPost = 0` are readings
rather than absences of a detector that cannot fire.

## SD1 — a post-close foreign pinned enqueue is refused and leaves no owner-lane entry

**Actor.** A foreign producer thread using the public executor's raw pinned enqueue; the executor's owner is the
worker `0` carrier.

**Boundary.** The scenario creates one metered executor over `Task.Item` with one carrier
(`Sched.Executor.newMetered LeanIn.Task.Item 256 1`), calls the public `pushPinnedRaw` on worker `0`, calls the
public `stop`, starts the worker-`0` carrier with `Runtime.startCarriers` and joins it with `Carriers.join`, and
reads the public `Snapshot.pinned[0]` and `Snapshot.stopping`.

**Given.** One accepted pre-close pinned item (`11`, the affirmative control) queued before the loop is started,
and a fire callback that appends every fired identity to a caller-owned list.

**When.** In order:

1. `pushPinnedRaw 0 11` — accepted, because no close has been published. The item is a `Task.Item.ofIndexed`
   action that invokes the caller's recorder. The caller samples `Snapshot.pinned[0]` (`laneAfterPrePush`, the
   same detector's positive reading) and starts the worker-`0` carrier with `Runtime.startCarriers e 1`.
1. `stop` — publishes the close. The owner loop takes and fires `11` exactly once, sees `isStopping`, and
   returns; the caller joins it and samples the lane again (`laneAfterLoop`) and the fired list
   (`deliveredIds`).
1. `pushPinnedRaw 0 22` — the measured boundary: the executor is stopping, the owner loop has returned, and no
   carrier will read the lane again. The caller samples `Snapshot.pinned[0]` and the fired list once more
   (`laneAfterPost`, `deliveredAfterPost`).

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`, a setup error before the Then):* `preItem = 11` and `postItem = 22`; the public lane
  detector read `laneAfterPrePush = 1` with the accepted item queued; `deliveredIds = 11` with
  `deliveredCount = 1`, so the accepted item was delivered exactly once and the loop drained before the close
  was measured; `laneAfterLoop = 0` and `laneBeforePost = 0`; and `stopping = 1`.
- `laneAfterPost = 0`: after the stop, a foreign pinned enqueue leaves no entry on the owner's lane. This is the
  scenario's own `Then`.
- `deliveredAfterPost = 11` and `deliveredCountAfterPost = 1`: the post-close item was never delivered, and the
  accepted item was not delivered a second time.

**Limitations.** The scenario pins the raw enqueue's visible outcome, not its return value: the public spelling
returns `Unit`, and the contract reads the lane and the fire list. It does not claim anything about a typed
admission result for pinned pushes, about a runtime connection's own pinned route, or about the owner-keyed stop
registrations.

## SD8 — a best-effort caller's post-close shared push appends nothing

**Actor.** A foreign producer thread using the public shared inject as a best-effort caller: it issues the push
and discards the admission result, which the raw push's spelling allows.

**Boundary.** One metered executor with one carrier; the public `pushInjectRaw` issued as a statement, `stop`,
`Runtime.startCarriers`/`Carriers.join`, and the public `Snapshot.inject` and `Snapshot.stopping`.

**Given.** The item identities `11` (the affirmative control) and `22` (the measured push), and a fire callback
recording every fired identity.

**When.** In order:

1. `pushInjectRaw 11` through the public push — the result is discarded. The item is a `Task.Item.ofIndexed`
   action that invokes the caller's recorder. The caller samples `Snapshot.inject` (`injectAfterPrePush`, the
   detector's positive reading), then starts the worker-`0` carrier with `Runtime.startCarriers e 1`.
1. `stop` — the owner loop takes and fires `11` exactly once, sees `isStopping`, and returns. The caller joins it
   and samples `Snapshot.inject` (`injectAfterLoop`) and the fired list (`deliveredIds`).
1. `pushInjectRaw 22` through the public push, its result discarded, and then samples `Snapshot.inject` and the
   fired list.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `preItem = 11` and `postItem = 22`; `injectAfterPrePush = 1`;
  `deliveredIds = 11`; `injectAfterLoop = 0` and `injectBeforePost = 0`; and `stopping = 1`.
- `injectAfterPost = 0`: nothing was appended behind a drain that has already passed. This is the scenario's own
  `Then`.
- `deliveredAfterPost = 11`: the post-close item was never delivered.

**Limitations.** This scenario is the best-effort caller's effect contract; the acceptance caller's typed
admission is pinned by SD8T. It does not cover a synthetic or unbound context that has no typed route.

## SD8S — the `Task.Send` route reports a refused shared admission in its public result

**Actor.** A producer using the cross-carrier send route.

**Boundary.** `Sched.Executor.pushInject` (the `Task.Send` route), the executor's `stop`,
`Runtime.startCarriers`/`Carriers.join`, `Snapshot.inject` and `Snapshot.stopping`. The route's current return is
`BaseIO (Except IO.Error Unit)`: an accepted admission is `.ok ()` and a refused one is `.error e`, with the
refusal carried as the designated typed `IO.Error` in the value rather than raised outside it. The `BaseIO Unit`
route that consumes the send maps `.error` into its own `IO.Error` channel; it does not widen its signature and
never turns a refusal into a best-effort no-op.

**Given.** One metered executor over `Task.Item`, a `Task.Item` action that increments the caller's fired
counter, and a pre-close send that the owner loop drains.

**When.** The pre-close send runs and its `Except` value is recorded; the owner loop starts; the executor is
stopped; the loop returns; a second send is issued after the close and its `Except` value is recorded.

**Then.** The pre-close send is `.ok ()`, is not delivered before the loop runs, and is drained to exactly one
delivery. The post-close send is `.error e` with the designated typed kind, appends nothing
(`injectAfterPost = 0`), and does not deliver.

**Classification.** The `Except` return is not present on every tree this contract can compile against, so the
fixture compiles this scenario only when it is selected and its result on a tree without that return is a setup
failure, never an assertion result. The admitted/refused value and the empty-append consequence are the
scenario's own `Then`.

## SD8T — an acceptance caller observes the raw shared push's typed admission

**Actor.** A foreign producer thread using the public shared inject as an acceptance caller: it observes the
admission the raw push answers.

**Boundary.** One metered executor with one carrier; the public `pushInjectRaw`'s typed result, `stop`,
`Runtime.startCarriers`/`Carriers.join`, and `Snapshot.inject`, `Snapshot.stopping`.

**Given.** The item identities `11` (the affirmative control) and `22` (the measured push).

**When.** In order:

1. `pre ← pushInjectRaw 11`, the item being a `Task.Item.ofIndexed` action that invokes the caller's recorder;
   the caller samples `Snapshot.inject` (`injectAfterPrePush`) and starts the worker-`0` carrier with
   `Runtime.startCarriers e 1`.
1. `stop`; the owner loop fires `11` exactly once and returns. The caller joins it and samples `deliveredIds` and
   `Snapshot.inject` (`injectAfterLoop`).
1. `post ← pushInjectRaw 22`; the caller samples `Snapshot.inject` and the fired list.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `preItem = 11` and `postItem = 22`; `preAdmission = accepted`;
  `injectAfterPrePush = 1`; `deliveredIds = 11` with `injectAfterLoop = 0`; and `stopping = 1`.
- `postAdmission = refused`: the post-close push answers the refusal instead of accepting. This is the scenario's
  own `Then`.
- `injectAfterPost = 0` and `deliveredAfterPost = 11`: the refusal appended nothing and delivered nothing.

**Limitations.** This scenario needs the raw push's typed admission, so it is compiled only when it is selected;
SD1 and SD8's caller carries the push in its best-effort form and does not depend on it. The scenario asserts the
admission value and does not cover a synthetic or unbound context that has only the ordinary route.

## SD18 — the owner-stop capability arbitrates one settlement per registration

**Actor.** A foreign client holding an opaque `OwnerStop` capability minted for one worker of a public executor.

**Boundary.** The public `Sched.Executor.ownerStop`, `OwnerStop.register`, `OwnerStop.cancel`, `OwnerStop.commit`,
`stop`, and `Snapshot.pinned` and `Snapshot.stopping`. The capability binds the executor token and the worker
index, so a capability minted for another worker is a different owner and cannot be forged into a pair.

**Given.** This is the same-executor, different-index case: one metered executor with two workers, `cap0`
minted for worker `0` and `cap1` for worker `1`. Three registrations are made through `cap0`: item `11` (the
owner-cancelled control), item `22` (cancelled through `cap1`), and item `33` (the committed item). The
cross-executor equal-index case is SD21, not this scenario.

**When.** In order:

1. `register 11` through `cap0`, then `cancel` it through `cap0`.
1. `register 22` through `cap0`, then `cancel` it through `cap1`.
1. `register 33` through `cap0`; `commit 33` through `cap1`, and sample worker `0`'s lane
   (`laneAfterWrongOwnerCommit`); `commit 33` through `cap0`, and sample again (`laneAfterOwnerCommit`); `commit
   33` through `cap0` a second time, and sample again (`laneAfterRepeatCommit`).
1. `stop`, then sample both lanes. The stop places every still-registered settlement on its registered owner's
   lane inside the section that publishes `stopping`; the pinned admission closes before that publication, so a
   commit or push after the stop is refused.
1. `register 44` through `cap0` after the close, then `commit 44` with the retired registration's id; sample the
   lane again (`laneAfterPostCommit`).

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`, a setup error before the Then):* `workers = 2`; both `cancel` calls ran
  (`ownerCancel = ok`, `wrongOwnerCancel = ok`); and `stopping = 1`.
- `wrongOwnerCommit = refused` and `laneAfterWrongOwnerCommit = 0`: a commit through the other worker's
  capability is refused before any lane mutation. This is the scenario's own `Then` first.
- `ownerCommit = accepted` and `laneAfterOwnerCommit = 1`: the owning capability's commit succeeds and places its
  one item.
- `repeatCommit = refused` and `laneAfterRepeatCommit = 1`: the registration is retired by the first commit, so a
  repeat places no duplicate.
- `laneAfterStop = 2` and `laneWorker1AfterStop = 0`: the stop leaves exactly the two still-live registrations on
  worker `0`'s lane and nothing on worker `1`'s.
- `delivered0 = 2`, `delivered1 = 0` and `pairs` holding `22@0` and `33@0` in either order: delivering each lane
  through the public take makes every surviving settlement report its own identity and the worker it fired on.
  The two survivors are `22` — the registration the wrong-owner cancel left live — and `33` — the accepted
  commit — both on worker `0`. The owner-cancelled `11` and a `44` placed by the refused post-close commit are
  absent, so the arbitration is pinned by identity, and the depths above are its depth evidence.
- `postStopRegister = none`, `postStopCommit = refused`, and `laneAfterPostCommit = laneAfterStop`: after the
  close, registration is answered `none`, a commit with a retired id is refused, and neither mutates a lane.

**Limitations.** The scenario pins the capability's arbitration, not its use by a TCP follower: registration
when a follower parks, commitment of the leader's result, retirement, and the admission-window order in which the
pinned admission is closed before `stopping` is published are not constructed here. It also does not cover the
committed-but-unresumed connection await, whose delivery runs through the connection's own join route.

## SD9 — the drain-owned sink stays open after the close

**Actor.** A foreign producer transferring work that was already accepted in a local queue.

**Boundary.** The public `pushItems`, `stop`, `Runtime.startCarriers`/`Carriers.join` and `Snapshot.inject`.

**Given.** A transfer of `11` queued before the close, and a transfer of `22` issued after the owner loop has
returned.

**When.** `pushItems [11]`; the inject detector reads it; `stop`; the owner loop takes and fires `11` exactly
once and returns; `pushItems [22]`; the inject list and the fired list are sampled again.

**Then.** The pre-close transfer is delivered exactly once, the post-close transfer is appended (`injectAfterPost
= 1`) rather than refused — the drain-owned sink is not a foreign admission door — and it is not delivered
(`deliveredAfterPost = 11`).

**Classification.** This is a preservation control, not a changed-behaviour observation: the drain-owned sink is
deliberately independent of the foreign admission decisions, so the scenario holds whether or not the admission
gates exist. Its pass is a regression guard for the sink's continued openness, and the fixture reports it as such
rather than as a changed-behaviour observation.

## SD2 / SD3 — the runtime carrier's final drain

The runtime's carrier shift takes before it consults `stopping`, so
work visible to `takeFor` is served by the ordinary take; the accepted item that only the final drain can serve
appears after the loop's own empty take and before its stopping check, or is placed on the lane by the stop
section itself. The fixture cannot place an item inside that window from a public boundary, so the selector
answers the scheduling gap as a setup error rather than a result. The behaviour the drain owes — registered
settlements placed on their owner's lane and served exactly once — is pinned by SD11-SD18.

## SD4 — channel send/receive across a stopped carrier

`Task.Sync` commits the enqueue/dequeue before it issues the wake, so `.sent` and `.value` are the committed
results and a refused wake never rolls them back. A Channel waiter whose carrier has stopped settles `.closed`
through its **pre-registered `OwnerStop` item**, delivered on that waiter's owner lane; the refusal **enqueues no
retry and re-parks nothing**, and the sender's or accepted receiver's committed result stays accepted.

The served-branch race has the same arbitration. After a waiter registers its `OwnerStop` item, the second state
checks in `sendStep`/`recvStep` are **read-only**, so they may report a served `.sent`/`.value` instead of
parking without mutating channel state. That result must arbitrate through the **same one-shot
`OwnerStop.commit` before `k r`** — never a Unit cancel or a direct result — because the stop may already have
queued `.closed`. The commit queues a **deferred retry before any enqueue/dequeue**; a refusal leaves channel
state untouched and the pre-registered `.closed` item sole, while an accepted retry runs on the owner lane,
re-checks state under the lane lock, and then commits `.sent`/`.value`, or re-registers and settles closed if the
state is unavailable after the stop. No mutation precedes arbitration, so no rollback exists. The same rule
covers both the send order (stop versus a served `.sent`) and the receive order (stop versus a served
`.value`). The
public-scheduling limitation is explicit: the fixture must have the relevant waiters parked before the operation,
but their registration instant is not publicly observable, so the stop-versus-operation ordering cannot be
staged deterministically; the selector answers that gap as a setup error, with no assertion result claimed. The
capability's register/commit path is pinned by SD13/SD18/SD21.

## SD4M — a mixed accepted/refused channel wake

For a mixed accepted/refused wake at the public `Channel` boundary, the sender's (and the accepted receiver's)
committed result stays accepted: a value committed by `send` remains `.sent`, and a value dequeued by `recv`
stays `.value`, whatever happens to the individual wakes. The refused waiter's captured public send/recv result
continuation gets `.closed` on **that waiter's owner lane**, via a pre-registered `OwnerStop` closed item; the
internal `Waiter.wake : Join Unit` is only the retry/wake signal and is not the result channel. The refusal never
enqueues a retry for the refused waiter. A live waiter's wake is accepted and resumes normally.

**State-acceptance law (pre-arbitration shape).** No state mutation precedes arbitration, so there is no
rollback. The cap-path second checks are read-only; the one-shot `OwnerStop.commit` queues a deferred retry
before any enqueue/dequeue. A refusal leaves channel state untouched and the pre-registered `.closed` item sole;
an accepted retry runs on the owner lane, re-checks state under the lock, and then commits `.sent`/`.value` — or
re-registers and settles closed if the state is unavailable after the stop. A send or receive whose state commit
completes remains `.sent`/`.value` if a stop follows; `.closed` is reported only when no state commit occurred.
The served-branch result obeys the same shape: a served `.sent`/`.value` arbitrates before `k r`, and a stop that
wins leaves the closed item sole.

**Continuation before visibility.** A fresh waiter installs its retry continuation on its `Join` before the state
section can publish its entry under `ChanState`, so any wake that takes the visible entry finds that continuation
registered and delivers it through `settleRoute` to the same one-shot `OwnerStop.commit` the stop's closed item
arbitrates. The resolver's push is never skipped and the retry never runs inline ahead of it, so the registration
cannot stay live behind an accepted wake for the stop's closed item to invoke the public `.closed` again. The
installed continuation is the internal `Waiter.wake : Join Unit` retry signal, retry-only as above; the public
continuation's `.closed` result remains the pre-registered owner-stop item's, a committed enqueue/dequeue remains
`.sent`/`.value`, `.closed` is reported only when no state commit occurred, and a second check that does not park
still commits its one retry through the same registration without resolving the closed item or installing the
continuation twice.

**No capability: the would-park second check reports closed.** A step whose context carries an executor identity
but no `OwnerStop` capability (`executorToken = some` with `ownerStop = none`, as a `Task.Ctx.at` context can be
built) cannot install a stop settlement, so it does not park a waiter that the stop could never release.
Its ready and already-closed outcomes are unchanged: a closed channel reports `.closed`, a send that finds room
commits `.sent`, and a receive that finds a value commits `.value`. Only when the second state check would insert
a waiter — the open channel is full for a send, or the open channel is empty for a receive — does that step
report `.closed` in its own continuation, before any waiter entry is installed, so no settlement is left for a
stop to retire and no owner-lane or shared-route delivery is made. Only the synthetic non-stoppable contexts
keep the no-capability parking: `Ctx.unbound` and its siblings store `executorToken = none`, carry no executor
identity or capability, and their waiter and retry are woken on the routes the caller supplied, as before. This
branch is distinct from the cap-bearing waiter's pre-registered closed item, which settles `.closed` on the
owner lane when the stop takes the registration, and from a state-committed `.sent`/`.value`, which stays
accepted: the no-capability `.closed` is reported only where the second check did not commit and no waiter was
inserted.

**Scheduling.** The fixture cannot stage either mixed case deterministically. A mixed send needs both receivers
parked before the send, and a mixed receive needs the waiting senders parked before the receive; in both cases a
waiter's registration instant is publicly unobservable, so the operation can race the registration and the
observed mix would depend on which side wins. The served-branch race (stop versus the second state check serving
`.sent`/`.value` instead of parking) has the same limit: placing the stop between registration and that second
check is not publicly schedulable. A bounded wait would not be an assertion result. The selector therefore
answers that scheduling gap as a setup error, never an assertion result or a timeout.

The no-capability branch's servable shape is contracted separately as SD4N: stepping the public operation under
a caller-built context makes the a-priori-closed result a synchronous observation, so that distinction is not
setup-blocked. SD4M's remaining mixed cases stay blocked.

**Same-executor cross-worker served waiter (prerequisite-blocked).** The order this contract names is: a
waiter registers under worker `0`'s `OwnerStop` capability, and the delivering step fires under worker `1`'s
context in the same executor, so the waiter's retry must be committed with a *foreign* origin — the rebound
`stepCap` is the firing worker, not the waiter's owner — and the owner carrier must be woken rather than left
stranded. The public `Channel` operations can build both contexts, but no public gate exposes the owner carrier's
parked instant: while that carrier is busy, an owner-only commit still serves the lane item and the order passes;
while it is parked, the wrong commit becomes a watchdog rather than the scenario's `Then`. Neither reading is a
deterministic assertion, so this subcase is prerequisite-blocked and asserts nothing. PL1, PCX1-PCX3 and SD21 do
not substitute for it: they exercise other routes, and SD21 is capability-level only.

## SD4N — a stoppable no-capability channel step refuses before parking

**Actor.** A public `Channel` caller that steps one send or receive under a context it built itself with the
public `Ctx.unbound` constructor, plus one genuinely synthetic control context.

**Boundary.** `Task.Sync.Channel.new`/`send`/`recv`/`trySend`/`tryRecv`/`close`, `Task.Async.step` under a
caller-built `Task.Ctx`, `Task.Ctx.unbound`, `Sched.Executor.ownerToken`, and the caller's own push route. No
channel state, waiter list or registration number is read.

**Given.** Two contexts. The synthetic one has no executor token and no close registration. The stoppable one is
the same unbound context with only the executor's minted token filled in (`executorToken = some`,
`ownerStop = none`), the shape a public `Task.Ctx.at` context can have. Each operation is stepped on the caller's
thread, so a continuation that runs during the step is a synchronous observation and one that does not is the
park.

**When.** Under the stoppable context the caller sends on a ready channel, receives from a ready channel, sends on
a closed channel, receives from a closed channel, attempts a send on a full open channel, and attempts a receive
on an empty open channel. Under the synthetic context it attempts the same would-park send and receive, then
wakes each parked waiter through the next public channel operation and fires the queued retry on its own push.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* the record's fields are exactly
  `scenario stoppableToken syntheticToken readySend readyRecv closedSend closedRecv stoppableSend sendDrained
  sendResidue stoppableRecv recvQueued syntheticSendBefore syntheticSendLater syntheticSendQueued
  syntheticRecvBefore syntheticRecvLater done`; `stoppableToken = some` and `syntheticToken = none`; the ready
  send is `sent` and the ready receive `value:5`; both closed-channel operations are `closed`; and both
  synthetic would-park steps read `none` at their own step.
- `stoppableSend = closed`: the stoppable no-capability send reports closed at its own step instead of parking.
  This is the scenario's own `Then`.
- `sendDrained = value:11` and `sendResidue = empty`: the refused send enqueued nothing and installed no waiter
  that could later enqueue the value.
- `stoppableRecv = closed`: the stoppable no-capability receive likewise reports closed before parking.
- `recvQueued = value:33`: the refused receive installed no waiter that could consume the next value.
- `syntheticSendLater = sent` and `syntheticSendQueued = value:22`; `syntheticRecvLater = value:44`: the
  genuinely synthetic context keeps its park-and-wake route.

**Limitation.** The record observes the operation's own continuation and the next public channel operation; it
does not read the private waiter list or any hook registry. The contrasted old behaviour is the park itself: a
parked step leaves no result at that instant, and the following wake lands the value the record then sees.



## SD4C — a canceled Channel waiter retires its owner-stop hook (SD4M subcase)

This is a subcase of SD4M, not an independent promise. When a canceled Channel waiter is pruned, its stored
`OwnerStop` capability and registration id are canceled. If the stop has already taken the registration, the item
the stop queued is the closed settlement and it must not invoke the user continuation. The required affirmative
control is a **live hook in the same run**: an uncancelled Channel waiter whose registration the stop does place,
beside the canceled waiter whose registration it must not place. No capacity-level or cross-selector control
substitutes — SD18's owner-cancel case is a different boundary and is not this control. The assertion would be
that canceled-hook retirement leaves **no stop-lane residue** for that waiter and runs no continuation for it,
while the same-run live hook is placed.

**Scheduling.** A Channel waiter's stored owner-stop registration and its prune/cancel instant relative to the
stop are internal: neither is observable or placeable from the public boundary, so the cancel-before-stop
retirement and its same-run live-hook control cannot be staged deterministically. The selector is setup-blocked
and asserts nothing: no assertion result and no timeout.

## SD6 — a TCP follower observes the leader's committed close result

A follower parks with its close waiter registered, and the leader's committed result is its outcome; the
stop-first order closes it with the designated closed error, and a context with no registration keeps the
ordinary route. The leader's own refusal path is the same promise: a task-level error at ticket creation/registration or
native submission clears `closing` and detaches and clears the waiters atomically, leaves `closed = false`,
delivers that exact error to the leader and to every follower through the owner-keyed registration unless the
stop wins and closes them, and leaves a later close retry possible; no follower stays parked and no hook is
retained. The fixture
cannot separate the leader and follower roles of a single pinned client publicly, so the selector answers the
scheduling gap as a setup error. The registration/commit arbitration the follower uses is pinned by SD18.

## SD7 — a late refused connect settles the captured continuation on its owner's lane

A pinned connect registers its captured continuation `k` through the one-shot `WorkerId`/`OwnerStop`
capability **before native submission**. That registration is for the connect's own `k` and is distinct from
the established connection's delivery route (`Conn.setDelivery.stopPush`), which is installed only once a
connection exists. The registration arbitrates the completion exactly once:

- an **accepted or refused completion** commits the registration one-shot and places `k`'s result on the
  owner's lane — success, or the captured refusal error — where the awaiting continuation observes it once;
- **the stop may win**: when it takes the registration first, the designated closed settlement is what reaches
  the owner's lane, and the late completion places nothing;
- one settlement reaches the owner's lane in every order, no attempt is left unresolved, and no foreign
  callback runs the continuation inline.

A pinned connect with `ctx.ownerStop = none` is **refused loudly at preflight, before any ticket creation or
native submission**: there is no `.plain` connect, no `resumeSharedAdmission` fallback, and no raw
`ctx.resume`/`resumeShared` fallback for it. A synthetic or unbound caller therefore receives an explicit error
and no native work is started. A context that holds the capability keeps its one-shot pre-register/commit
branch, and the foreign callback still never runs `k` inline. A local
owner-context submission failure — already on the owner's thread — uses the direct
`k (.error loopGoneError)` form instead and issues no wheel wake; the accepted path keeps its loop wake. The
fixture cannot schedule a native connect whose completion lands after the owning admission closes (a loopback
connect either completes or refuses immediately), so the selector answers that gap as a setup error.

## SD10 — a committed-but-unresumed connection await

`ConnImpl.joinPush` and the producer cells that publish a completion register the waiter and close before or
atomically with parking, and the connection's shape selects the settlement route:

1. **An owner-keyed stop-capability path**: a step carrying `ctx.ownerStop` outside the non-pinned
   no-capability provider route below, or a born-pinned carrier-context connection whose published route
   carries a stop capability, registers the waiter and its closed settlement through that capability's
   `OwnerStop` register/commit; a stop that takes the registration first closes it, and a committed result
   resumes the caller on the owner's route.
2. **A non-pinned connection with a published provider route carrying no stop capability**: a context with
   `ctx.ownerStop` follows that route's non-deferred `foreignPush` and installs no stop hook, so an admitted
   operation stays live through the stop; a context with `ctx.ownerStop = none` follows it only when it is
   token-less (synthetic or compiled-operation context), while a token-bearing no-capability context answers
   `none` and returns its pre-park user error before any registration or submission. On the default context
   (`c.ctx == 0`) or a missing route, a runtime token-bearing context with no step capability answers `none`
   and returns its own pre-park error before any register or native submission; a pinned connection whose
   published route carries no stop capability answers `none`; and only a token-less synthetic context keeps
   the shared Unit route.

No synthetic-live route stands in for a real pinned route, and no refused path returns without an outcome. The
fixture does not construct a live native completion, so the selector answers that gap as a setup error.

## SD11 — a pending await settles closed exactly once at the close

**Actor.** A pinned connection body awaiting a never-completing child.

**Boundary.** A public `Runtime.serveGroupCarriers` route, `Pinned.spawn`, `Pinned.await`, `Pinned.handle`, the
executor's `stop`, the public `Snapshot` and the carrier counters.

**Given.** One metered executor with one carrier; the body spawns a child on a never-firing clock, signals its
staged point, and awaits it.

**When.** The caller stops the executor after the staged point and awaits the route's return.

**Then.** The body's await settles with the designated closed error exactly once — `outcomeKind = closed`, which
labels only the exact message `Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle`
(any other user error stays `userError`) — the settling continuation runs on the owner's carrier
(`contWorker = 0`), no settlement remains on the lane (`laneResidue = 0`), and the route returns a clean outcome.

## SD12 — a pending sleep: timer-versus-stop, both orders

**Actor.** A pinned connection body asleep on a public pending `Pinned.sleep`, with the sleep's timer fire
recorded so the caller can drive either side.

**Boundary.** The same public route as SD11, with two sleeps in one body and the recorded timer actions; the
sleep value slot and its owner-keyed registration are installed before `Join.resolveFirst?` arbitrates.

**When — timer wins.** The body arms the first sleep; the caller fires its recorded timer while the close is
open. The sleep's value slot commits the result and the registration retires, so the body resumes with its value
exactly once.

**When — stop wins.** The body arms the second sleep; the caller stops the executor, awaits the route, and fires
the second timer only after the drain has passed.

**Then.** Order one: `timerWins = value` and `timerWinsSettles = 1`. Order two: `stopWins = closed` — the
designated closed outcome, labelled `closed` only for the exact message
`Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle` while any other user error stays
`userError` — and `stopWinsSettles = 1`; the stop section places the registered `closedItem`, and the late
timer's one-shot commit refuses, so `lateAdds = 1` (no second settlement, no lane entry) and
`laneResidue = 0`. The late timer never takes a path that calls a late `ownerStopPush` and then silently returns
`pure ()`.

**Group-result delivery.** The route must return the group's settled outcome, not `no result`. The group
driver's `done` executes **on the finishing carrier** and must resolve the result through **its own
`ctx.resume`** — the local continuation route — not through `ctx.worker?`/`pinnedOwnerPush` and not through the
shared `sharedPush`. The finishing-carrier invariant is what makes that safe: the carrier that finishes the
program is the one whose running step holds the local route, so the resolution is a local delivery that a stop
cannot refuse or strand. The driver contract is wait → wake → re-check → drain: the wake reaches the driver, the
re-check observes the settled result, and the carrier drain completes before the group returns. `routeOutcome`
is `ok` because the body's handler captures the exact designated closed error, so the route's clean return is
expected rather than the evidence: the scenario's evidence is `stopWins = closed` together with exactly one
settlement before the route returns (`stopWinsSettles = 1`), and `routeOutcome` is not read as evidence on its
own.

**Cancel-retire order.** When `watchCancel` returns `none` — the token was already cancelled before the sleep
could arm — the sleep cancels and retires its pre-registered owner-stop hook before returning, so a sleep that
never arms or parks leaves no registration behind and a later close has nothing to place. The public fixture
cannot pre-set a pinned child's cancel token before its first step (`Pinned.cancel` enqueues after the child's
own first item, and the handle exposes no token), so this subcase (`SD12N`) is selectable but answers the setup
error naming that scheduling gap rather than an assertion result.

## SD13 — a registration after the close is answered none

**Actor.** A client using the public owner-stop capability.

**Boundary.** `Sched.Executor.ownerStop`, `OwnerStop.register`, `OwnerStop.commit`, `stop`, `Snapshot.pinned`.

**Given.** One registration before the close.

**When.** The registration is made, the executor is stopped, then a second registration and a commit with the
first registration's id are issued.

**Then.** The pre-close registration is placed by the stop (`laneAfterStop = 1`); the post-close registration is
answered `none` and mutates no lane; the commit with the taken id is refused and mutates no lane.

## SD14 — a settlement lands only on its registered owner's lane

Two registrations, one for each of two workers, are placed by the close, and each is then delivered: the public
snapshot reports a scalar depth per lane, so the placement reads as `lane0 = 1` and `lane1 = 1` — a settlement
delivered to the wrong worker's lane would read as `2` and `0`. Each payload is a step that records its own
identity beside the worker it fires on, so taking a lane's entries through the public `takePinned` and firing
them yields one `id@worker` pair per entry: `11@0` and `22@1`. That pair, not the depth, is what binds a
registration to the worker that named it.

## SD15 — an ordinary child resolution and a close-race settlement

The body first awaits a child that completes normally (`control = 42`), then awaits a pending child when the
executor closes: the control returns its value, and the pending await settles with the designated closed error
exactly once on the owner's carrier with no residue — `outcomeKind = closed` labels only the exact designated
message, and any other user error stays `userError`.

## SD16 — a refused connect close settles an unpolled owner result

A refused connect's close carries an owner-keyed result for a caller that is never polled again; the
pre-registered close settlement must reach the owner's lane and settle the parent once, and the refused child
callback must not claim or cancel it. The fixture cannot place a live refused connect completion from the public
boundary, so the selector answers that gap as a setup error.

## SD17 — a foreign completion after the drain adds nothing

**Actor.** A pinned connection body asleep on a recording clock, plus a foreign completion fired by the caller
after the close.

**Boundary.** The same public route as SD11, with the clock's recorded fire action invoked by the caller after
the route returned.

**Given.** A sleep whose timer the caller can fire.

**When.** The body arms the sleep and signals; the caller stops the executor and awaits the route; then it fires
the recorded timer.

**Then.** The close settles the sleep with the designated closed error exactly once on the owner's carrier —
`outcomeKind = closed`, labelling only the exact message, so any other user error stays `userError`; the late
foreign completion neither delivers a second settlement nor appends to the lane (`laneResidue = 0`), and the
route returned a clean outcome.

## SD20 — the service-affinity fence refuses after a stop

**Actor.** A service integrator driving the public `controls` executable's service-affinity selector.

**Boundary.** `nix develop -c bash tests/service-affinity-contract.sh SA1` (run through this runner as
`nix develop -c bash tests/stop-drain-contract.sh SD20`, which delegates to that focused selector).

**Given.** The service-affinity fixture's two-carrier setup, with the handler's carrier held behind the pinned
hold item and the driver about to fence the shared route.

**When.** The driver calls `stop` before the fence push, then releases `blockerRelease` and the remaining gates
before the carriers are stopped and joined.

**Then.** The fence push answers `.error` (the typed admission refusal); the held carrier is released and the
fixture's gates are signalled before the carrier stop/join, so the invocation returns without a hang and without
leaving the hold item waiting on a release that never comes. On a tree without the typed admission the Control
mode is a setup failure, never an assertion result.

## SD19 — the generic after-stop `Join.deliver` case (not covered)

The generic `Join.deliver` is unchanged in this work. This contract makes **no promise about generic `Join`
behaviour**: a resolve issued after the owner's admission has closed is not asserted here, and the fixture does
not imply that the generic delivery path was altered.

The selected settlements are the connection's own `ConnImpl.joinPush` and producer-cell path (SD10), and the
pinned `Pinned.await` / `Pinned.sleep` capabilities (SD11/SD12), which carry an owner-keyed registration or the
post-close strict refusal for an entry made after the stop (SD45). For `joinPush`, delivery uses the route the
connection shape selects: an owner-keyed stop capacity whose stop has already published refuses the register and
returns the designated closed error with no append and no duplicate; for a non-pinned connection with a
published provider route carrying no stop capability, a context with `ctx.ownerStop` follows that route's
non-deferred `foreignPush` and installs no stop hook, and a context with `ctx.ownerStop = none` follows it only
when it is token-less (synthetic or compiled-operation context), while a token-bearing no-capability context
answers `none` and returns its pre-park user error before any registration or submission; a runtime
token-bearing context with no step capability on the default context (`c.ctx == 0`) or a missing route answers
`none` and returns its own pre-park error before any register or native submission, a pinned connection whose
published route carries no stop capability answers `none`, and only a token-less synthetic context keeps the
shared Unit route. No synthetic-live route stands in for a real pinned route, and no refused path returns
without an outcome.

The fixture can reach the generic after-stop case only by resolving after `stop`, and whether the settlement item
is drained before the carrier's exit drain is a race with no public gate between the admission closure and that
drain; an unresolved waiter would be observable only by bounding the wait. The selector therefore answers that
scheduling gap as a setup error, and the generic boundary is recorded as not covered rather than asserted.

## SD21 — an equal numeric worker index on another executor is a different owner

**Actor.** A client holding two opaque `OwnerStop` capabilities minted for worker index `0` of two distinct
executors.

**Boundary.** `Sched.Executor.ownerStop`, `OwnerStop.same`, `OwnerStop.register`, `OwnerStop.commit`, `stop`,
and the public `Snapshot.pinned` lanes.

**Given.** Two metered executors, each with one worker; `cap1` is minted for executor 1's worker `0` and `cap2`
for executor 2's worker `0`, so the numeric indices are equal but the capabilities bind different executor
tokens.

**When.** `OwnerStop.same cap1 cap2` is read; an item is registered through `cap1` and committed through
`cap2`; the lane is sampled; the same registration is then committed through `cap1`; a second registration is
made through `cap1`; executor 1 is stopped; both lanes are sampled.

**Then.** `sameIndex = 1` but `sameOwner = 0`: equal numeric indices are not the same owner. The foreign commit
is `refused` with no lane mutation (`laneAfterForeign = 0`), while the owning commit is `accepted` and places one
item; after the stop the owner's lane's scalar depth counts the committed item and the still-registered one
(`laneAfterStop = 2`), and the other executor's lane is empty (`laneOtherExecutor = 0`). Delivering each lane
through the public take then binds the identities: the registering executor's lane yields `deliveredOwner = 2`
entries and `pairs` holding `11@0` and `22@0` in either order — the committed settlement and the one the stop
placed, both on the owner that named them — while the other executor yields `deliveredOther = 0`, so the refused
equal-index commit left nothing to deliver there. What the capability-level case shows is exactly this: an
equal-index capability from another executor is a different owner (`same = false`), and a commit through it is
refused with no lane mutation or retirement. It does not observe which internal commit path the implementation
takes.

**Availability.** This is capability-level identity and lane coverage: capability identities, the `same`
comparison, admits/refusals, the per-lane scalar depth and each settlement's own delivery identity are all read
through public operations — the depth from `Snapshot.pinned`, the identities from the payloads' own actions when
their lane is delivered. Neither reading claims anything about lane storage. It is **not** an exercise of
`ConnImpl.settlementCommit`'s private route-selection branch: that choice has no public staging seam, because a
foreign completion cannot be injected into a live connection from the public surface. On a tree without the
opaque capability or `same`, this scenario is a setup failure, never an assertion result.

## SD18T — a parked TCP follower settles through the close arbitration

**Actor.** A real loopback `PinnedClient` on a caller-owned carrier loop, with two of its own closes queued.

**Boundary.** `Runtime.withCarrierLoop`, `Runtime.runOn`, `PinnedClient.connect`, `PinnedClient.close`, the
executor's `submit`/`spawn` and `stop`, and the public `Net.Error` outcome of each close.

**Given.** One metered executor with one worker and a local listener whose peer holds two connections. In one
step the program places every queue item before any is taken: `closeA` on the ring, the gate on the ring, and
`closeB` in the LIFO slot. The worker then processes `closeB` (leader), `closeA` (follower), and the gate last,
so the stop the gate performs happens after all three items are placed and after both closes have parked.

**When.** The ungated pair uses a no-op gate: both closes are produced on a live executor. The gated pair uses a
gate that calls `stop`. Each close's outcome is read from the caller's own cells, and the pair's completion count
from its shared counter, as soon as `runOn` returns.

**Then.** The ungated pair reports `ungatedA = ok` and `ungatedB = ok`. In the gated pair both closes report
exactly `error:closed`, the designated closed `Net.Error` — the follower's registered closed settlement wins if
the stop takes the registration first, and the leader's refused completion settles closed on its owner's lane, so
neither close returns `ok` after the stop; another `error:<kind>` is not the arbitration's closed result. With
both distinct outcome cells populated, the ungated pair's shared completion counter reads `ungatedSettles = 2`
and the gated pair's reads `gatedSettles = 2`, so each pair's two queued closes produced one finish callback
apiece. The count is read when the pair's `runOn` returns, so it is the exactly-once reading at that observation
point and not a claim about a callback that could run later; any other count fails this scenario's `Then`. Each
close's completion releases the fixture's barrier on its own owner-local route
(`ctx.resume`), which carries no admission gate and is taken by the still-driving caller loop after the close;
the fixture never uses a shared push after the stop.



**SD18TN — a capability-less leader context commits to a capability-bearing follower.** A public `PinnedClient`
leader close runs under an otherwise-valid context built with the public `Task.Ctx.at`: the live executor
token, the live worker route table, the **typed `resumeSharedAdmission` sidecar preserved from the runtime
context**, the live foreign-safe owner-wake table, worker `0`, the caller's local context,
**`ownerStop := none`**, and the runtime's identity-only helper `Runtime.ownerIdentities e`, so the context
names the lane it fires on through its current firing identity while carrying no settlement capability. No
`OwnerStop` capability is minted for identity and no public Ctx factory is used. One follower close parks with
**its own** `OwnerStop` capability and registration id.
A second close runs under an owner-bearing `Task.Ctx.at` with **both** `ownerStop := none` and
`resumeSharedAdmission := none`; it must be refused with a local `.io` route error **before** it inserts or
parks a `CloseWaiter`, so its Unit route is never given a settlement. The leader then commits its exact result
to the first follower through that follower's stored capability; the settlement item is built from the
follower's own token and ambient context, so it carries the follower's identity rather than the leader's.

**Boundary.** `Runtime.withCarrierLoop`/`Runtime.runOn`, `PinnedClient.connect`/`close`, `Task.Ctx.at`, the
executor's `spawn` and `isStopping`, and the existing loopback peer. The first follower is a queued close item
with a runtime context (so it registers with its own capability); the leader is a close step run under the
constructed capability-less context; the second close is invoked directly while the leader is in flight, and
its outcome and the leader's are read before the program yields.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `connect = ok`; `leader = ok` (the live loopback close produced its result
  under the constructed context); `programRuns = 1`; `stoppingAtSecond = 0`; `leaderAtSecond = none`, so the
  second close's reading was taken while the executor was live and before the leader result existed; and
  The SD18TNC stage on its own second connection reads `ncConnect = ok`,
  `ncParkedBeforeStop = 1` (neither typed-sidecar follower's continuation ran at its own step, so both were
  parked before the stop) and `ncStopping = 1` (admission was closed for the refusal).
- *SD18TNC, same selector:* `ncCanceledTerminal = none` and `ncCanceledContinuations = 0`: the canceled
  typed-sidecar follower produced no user-visible terminal and ran no user continuation. Its local cancellation
  gate, not a fabricated result, is what the refused closed fallback observes there.
- `ncLiveTerminal = error:closed` and `ncLiveContinuations = 1`: the otherwise identical live-token follower
  received the designated closed `Net.Error` from the refused delivery exactly once.

**Limitation.** The follower's park is the fixture's documented queue-before-native-poll order (the order
SD18T uses): the queued follower close runs while the leader's native close is still in flight. The public
record observes the resulting exact result, not the private registration. `closeWaiters` and the OwnerStop
registry are private, and the public snapshot's queue lengths are not a witness about either; the scenario
therefore claims the public ordering — a synchronous local refusal before the leader result — plus the
follower's exact, once-only result, and not a waiter or hook count.



**SD18TC — leader token cancelled before the committed item fires.** After a follower registers with its own
`OwnerStop` and the leader commit accepts the exact result item, the leader token is cancelled **before the item
fires**, while the follower token remains live; the follower must still receive the result exactly once. The
result item and its continuation must use the **follower's `Task.Ctx`** in both the capability route and the
no-capability route, so the delivery and any closed fallback land on the follower's owner lane. This is not
staged: the leader's token and the firing instant of the committed item are internal, and no public gate sits
between the leader's commit and the item firing. The selector is setup-blocked with no assertion result and no
timeout, and adds no seam.

**SD18TNC — a canceled typed-sidecar follower runs no continuation while its live control receives the refused
delivery.** Inside the same selector, a second loopback connection carries a typed-sidecar leader close and two
typed-sidecar follower closes under public `Task.Ctx.at` contexts that carry the runtime's typed shared-admission
sidecar, the live owner-wake table and the executor's owner token, with `ownerStop := none`. The actor is one of
those parked typed-sidecar no-cap followers; the boundary is `PinnedClient.close`'s step under that context, the
public `Task.Cancel.set` on one follower's own token, the executor's `stop`, and each follower's own `Net.Error`
outcome cell and continuation count. Both followers park at their own step — read as both continuation counts
still zero — then the canceled follower's token is set and the executor is stopped. The leader's later result
delivery is refused once admission has closed, and its closed fallback is fired through the item's own token
gate at the follower's worker. **Then:** the canceled follower reports `ncCanceledTerminal = none` and
`ncCanceledContinuations = 0`, while the otherwise identical live-token control reports
`ncLiveTerminal = error:closed` and `ncLiveContinuations = 1`. The record reads the public outcome cells, not
the close-waiter list or any OwnerStop registry, and it does not assert the leader's own recorded outcome.



**Capability and role-order reasoning, not staged by this fixture.** A pinned close classifies its caller as
leader, follower or done before it parks; the direct-`k` closed item exists only in the follower branch, after
that classification and before the park, while the other branches either route `k` through the one-shot commit
or install nothing. A cancel is never relied on to retract a hook the stop has already drained. The orders
stop-before-classify, done and leader, and a leader's task-level-error refusal (clearing `closing`, detaching and
clearing the waiters atomically, leaving `closed = false`, delivering the exact error unless the stop wins
closed, allowing a later retry), are stated as the capability's own arbitration and are pinned by SD18; the
non-stop task-level-error follower is not publicly constructible. The SD18TN caller stages the ungated and gated
close pairs of SD18T plus, on its second connection, the capability-less typed leader with its
capability-bearing follower and unroutable second close (SD18TN) and the canceled typed-sidecar follower beside
its live control (SD18TNC). SD18TO is a separate selector with its own one-connection caller.

## SD18TO — writable worker metadata and a settlement capability do not confer ownership

**Actor.** A public `PinnedClient` connected on worker `0`'s lane, invoked by closes under constructed contexts.

**Boundary.** `Runtime.withCarrierLoop`/`Runtime.runOn`, `PinnedClient.connect`/`close`, public `Task.Ctx.at` and
record updates on the public writable fields (`worker`, `ownerState`), the runtime identity map, and the public
`Net.Error` outcome of each close.

**Given.** Two executor versions of the caller. The pre-change caller (`variant=old`) builds a context for
worker `1` and record-updates `worker := 0`. The identity caller (`variant=new`) uses: a valid identity map
context at key `1` record-updated to `worker := 0`; a runtime-built context whose `ownerState` is cleared and
whose writable `worker` is forged to the saved owner while `executorToken` and `ownerStop` are retained; and the
same runtime context with its identity intact as the live control.

**When.** Each close step is invoked on the same connected client. A refused close elects nothing, so the next
arm is still the leader.

**Then.** `variant=old`: `toForgedClose = error:io`, `toOwnerClose = ok`. `variant=new`: `toForgedClose =
error:io` (writable worker forged, identity names worker `1`), `invalidLane = none` and `toInvalidClose =
error:io` (token-bearing context with no current identity refuses even though `ownerStop` is present and the
writable worker names the saved owner - the token→ownerStop fallback is synthetic-only), and `liveLane = some:0`
with `toLiveClose = ok` (the live identity control still closes the client). `invalidOwnerStop`,
`invalidToken` and `liveOwnerStop` are staged as `1`.

**Token-bearing identity.** A context whose `executorToken` is present and whose current firing identity is
absent refuses, even when `ownerStop` is present and the writable `worker` names the saved owner; the
`ownerStop` fallback applies only to a token-less synthetic context. The live current-identity control still
closes the client.

**Limitations.** The contexts are built with public `Task.Ctx.at`/record updates or captured runtime steps; no
private identity value or `OwnerStop` is minted. The forged `worker` alone is not an identity claim.

## SD28 / SD29 / SD30 — `Local.onOwner` stop, pre-callback error and callback-then-throw

These selectors run the Control fixture's stop-drain mode (`controls --stop-drain-contract <ID>`) and read one
`sd|scenario=<ID>|...|done=1` record.

```
sd|scenario=SD28|faultKind=<closed|handler|publish|other>|faults=<n>|continuationsBefore=<n>|continuationsAfter=<n>|outstanding=<n>|done=1
sd|scenario=SD29|arm=commitWins|faultKind=<closed|handler|publish|other>|error=<text>|faults=<n>|outstanding=<n>|done=1
sd|scenario=SD29|arm=stopWins|faultKind=<closed|handler|publish|other>|faults=<n>|outstanding=<n>|done=1
sd|scenario=SD30|continuationsRan=<n>|publicationsRan=<n>|faultsBefore=<n>|faultsAfter=<n>|caseFaults=<n>|sentinelReported=<n>|outstanding=<n>|done=1
```

- **SD28 - stop before the callback.** `faultKind = closed`, `faults = 1`, the same-counter live control ran
  (`continuationsBefore = 1`), the held entry's continuation is suppressed (`continuationsAfter =
  continuationsBefore`), `outstanding = 0`.
- **SD29 - pre-callback `op.step` `IO.Error`, same-slot arbitration.** The handler catches the `Local.onOwner`
  error locally, so `runEntry`'s shell fallback cannot settle the entry; only the OwnerStop error/closed item
  settles it. Two terminal outcomes are contracted, emitted as two records:
  - `arm=commitWins`: the original op error (`faultKind = userError`, `error = SD29_OP_STEP_SENTINEL`,
    `faults = 1`, `outstanding = 0`);
  - `arm=stopWins`: the queued `.closed` item is the sole terminal (`faultKind = closed`, `faults = 1`,
    `outstanding = 0`).
  No fabricated error continuation and no duplicate terminal are contracted, and the commit-wins record is not a
  substitute for the stop-wins outcome.
- **SD30 - deferred-resume callback-then-throw on Local.onOwner, no stop.** The handler runs a first successful
  `Local.onOwner`, then the **deferred resume** - the second `Local.onOwner` - whose callback throws. No stop,
  close or drain step participates. The resumed throw is reported once through the public `onFault`: the
  same-reporter calibration shows `faultsBefore = 1` and a delta of one (`caseFaults = faultsAfter -
  faultsBefore = 1`), `sentinelReported = 1`, the committed continuation and publication each run once
  (`continuationsRan = 1`, `publicationsRan = 1`), and `outstanding = 0`. The record does not carry the exact
  sentinel text; the contract binds the observed report, not its private identity.

## SD35 — independent invocation-scoped Local.onOwner claims

**Actor.** A LocalService entry that starts two `Local.onOwner` invocations on the same entry, each held at its
own gate; both registrations overlap before either result is supplied.

**Boundary.** The public `LocalService` accept/handler path, `Local.onOwner`, the two invocations' own
continuations/results, and `LocalService.outstanding`.

**When.** Both invocations are registered and pending before either resolves; then `h1` resolves with Nat `11`,
followed by `h2` resolving with Nat `22` - the fixture's deterministic order, with no reverse-order branch.

**Then.** Each invocation commits and settles independently: `firstValue` captures `11` in the first continuation and
`secondValue` captures `22` in the second, each continuation runs exactly once, neither callback is lost or duplicated, and `outstanding =
0`. There is no serial-use restriction on concurrent `Local.onOwner` invocations.

## SD36 — a blocked A reporter and an independent B throw on the same LocalService entry

**Actor.** One public LocalService entry with two same-entry `Local.onOwner` invocations: A's deferred resumed
step with its `onFault` reporter gate, and B's controlled synchronous pre-callback step (no separate B gate). The
handler captures the public Local capability handed to it.

**Boundary.** The public `LocalService` accept/handler path, `Local.onOwner`, the handler's captured Local
capability, `Task.Async.step` with `Ctx.unbound`, the entry's `onFault` reporter, and `LocalService.drain` with
`LocalService.outstanding`.

**When.** A's deferred resumed `Local.onOwner` step throws sentinel A and enters the `onFault` reporter, which
records A, signals `aActive` and blocks at its reporter gate. The in-process driver synchronously steps B's
controlled pre-callback error under public `Task.Async.step` with `Ctx.unbound` and the captured Local capability
(no separate B gate) - the exact input `IO.userError ("LeanIn.Service.escape:" ++ "SD36_B_SENTINEL")`, a
prefix-shaped literal with no genuine invocation tag - so B's pre-callback `op.step` throws that error and
triggers the entry's terminal; the driver releases A and drives the terminal. Admission is closed
(`carriers.stop`/executor stop) before the driver awaits `LocalService.drain`.

**Then.** The `onFault` fields are report attribution only: sentinel A exactly once and sentinel B exactly once,
with no cross-attribution or duplicate; the recorder compares the received `IO.Error` to that exact original input and
emits `bReport = SD36_B_SENTINEL` only on equality (otherwise `other`), with `bReports = 1`, so the report is
bound to that exact forged input; B still claims and settles. The accepted unit
terminates exactly once: `LocalService.drain` reports `drainDone = 1` and `outstanding = 0`; B's pre-callback
error is the sole terminal trigger. After A's `onFault` gate returns, A's accepted continuation runs
(`aContinued = 1`). The record is
`sd|scenario=SD36|aReport=<text>|aReports=<n>|bReport=<text>|bReports=<n>|drainDone=<0|1>|outstanding=<n>|aContinued=<0|1>|done=1`.

**Limitation.** The driver's synchronous step catches any escape only to reach stop/drain cleanup; whether that
step returned or escaped is not a record field, so this scenario asserts the `onFault` attribution and the drain
completion, not the step's own return kind.

## SD37 — a live A reporter error crosses a nested B Local.onOwner without a B-owned report or settlement

**Actor.** A public LocalService entry accepts one unit and runs B's `Local.onOwner` operation to its committed
callback; within the same accepted entry a nested A `Local.onOwner` operation then commits its callback and throws
its operation sentinel. A's `onFault` reporter records the report once and throws its distinct reporter sentinel.

**Boundary.** The public `LocalService` accept/handler path, `Local.onOwner` reached through the handler's Local,
the entry's `onFault` reporter, the executor's public carrier join, and `LocalService.outstanding`.

**When.** A positive control runs first on a distinct control LocalService `cSvc` that shares the same live
`onFault` reporter and observation record as the target service `svc`, through its own public carrier/join path.
`cSvc`'s known B-owned trigger error reaches that reporter; it records `bReportsControl = 1`, records the B-owned
error as the shared `bUnexpected` observation, and throws `SD37_B_CONTROL_SENTINEL`. The control service's public
carrier join observes the exact sentinel as `bUnexpectedControl`. Before the target arm, the `bUnexpected`
observation is confirmed non-`none` — the control trigger really recorded it — and is then reset to `none` along
with `bReports = 0`.

On the target arm, A's `onFault` observes the nested A operation sentinel, records the report once
(`aReports = 1`), and throws its distinct reporter sentinel. B neither reports that error nor settles on it, and
the error leaves B unchanged; the public carrier join observes it. `bBoundary` records the public
classification of what crossed B: `foreign` when a non-B-owned error left B, `other` otherwise.

**Then.** B does not claim A's error as its own report or settle on it: `bReports = 0` asserts no B-owned report,
`bUnexpected = none` is the same-run calibrated absence witness for B-owned unexpected reports, and the target
entry remains `outstanding = 1`, the independent observation that B never settled. `bBoundary = foreign` records
that A's reporter error crossed B unchanged without a B-owned report or settlement, and the public carrier join
independently observes the exact original A reporter sentinel unchanged as `outerError`. The control arm's
`bUnexpectedControl` equals `SD37_B_CONTROL_SENTINEL` and `bReportsControl = 1`, with `aReports = 1`. The record is
exactly
`sd|scenario=SD37|aReports=<n>|bReports=<n>|bUnexpected=<text|none>|bUnexpectedControl=<text|none>|bReportsControl=<n>|bBoundary=<foreign|other>|outerError=<text>|outstanding=<n>|done=1`;
the checker requires `aReports = 1`, `bReports = 0`, `bUnexpected = none` (the calibrated absence witness for a
B-owned unexpected report), `bUnexpectedControl = SD37_B_CONTROL_SENTINEL` exactly, `bReportsControl = 1`,
`bBoundary = foreign`, `outerError = SD37_A_REPORTER_SENTINEL` exactly, and `outstanding = 1` on the target
service.

## SD39 — a refused stall read reports the cleanup-close refusal and leaves only the known hook

**Actor.** A caller that owns its carrier loop, awaiting one public `Runtime.Io.recvStall` on a live loopback
connection while that carrier's native submission queue refuses submissions, and a capability holder for worker
`0` of the same executor that registers one known no-op close-hook item and commits it to that lane before the
read.

**Boundary.** `Runtime.withCarrierLoop` and `Runtime.runOn`, the public `Runtime.Io.recvStall` on the loopback
`Conn`, the public `Runtime.npUvConnect` submission fill, the executor's public `snapshot` (`pinned[0]`) and
`stop`, the public `Runtime.Io.ownsCarrierLoop` diagnostic witness, and the public `Executor.OwnerStop`
`register`/`commit` surface for one worker.

**Given.** One metered executor with one carrier and a real loopback listener. An initial public `runOn` creates
the loopback `Conn`. No carrier loop serves the executor.

**When.** A second `runOn` root step first checks the public `Runtime.Io.ownsCarrierLoop` diagnostic witness; it
must be true, and a false result prevents the queue test. The step then performs, in order: register the known
no-op hook for worker `0` through the public capability and `commitOwner` it to lane `0`; take the public
`Executor.snapshot` (`calibrationHook` is `1` only when worker `0`'s pinned depth counts the known lane item);
fill the calling carrier's native submission queue with the public `Runtime.npUvConnect` submissions, which then
target the caller context, until one returns `0` (`submissionRefused` is `1` only when that refusal was observed in
the same run); call public `Runtime.Io.recvStall` on the connection synchronously, with no
loop pump between the fill and the read, and catch the public `IO.Error` before returning control, so the stop
precedes lane service. The caught error is classified as `cleanup-close-refused` exactly when the refused read
submission's cleanup close refused, `ok` when the call raised nothing, `userError` for any other user error, and
`other` for any other error. The step then stops the executor and takes the public post-stop `Executor.snapshot`;
`ownerLaneItems` is worker `0`'s pinned-lane scalar depth after the stop: a count, not the lane's contents.

**Then.** Parse one structured record and assert, in this order:

- *Prerequisites (exit `2`, a setup error before the Then):* `submissionRefused = 1` - the fill's own same-run
  refusal; `calibrationHook = 1` - the public snapshot reports the known lane item as worker `0`'s pinned depth.
- `recvError = cleanup-close-refused`: a refused stall read reports the cleanup-close refusal, exactly, rather
  than a stall result or another error.
- `ownerLaneItems = 1`: the stopped owner's lane holds exactly the one known lane item and nothing the refused
  stall read left behind.

The record is exactly
`sd|scenario=SD39|submissionRefused=<0|1>|recvError=<cleanup-close-refused|ok|userError|other>|calibrationHook=<0|1>|ownerLaneItems=<n>|done=1`;
the checker requires `submissionRefused = 1`, `recvError = cleanup-close-refused`, `calibrationHook = 1` and
`ownerLaneItems = 1`.

**Limitation.** The call places only the one known lane registration. The contract pins the public stall read's
reported error and the public post-stop lane; it claims nothing about a second registration or a second lane.
## SD31 — the public Ctx identity map validates the firing key

**Actor.** A public caller that builds `Task.Ctx.at` contexts for one executor `e` at writable worker `1` — the
valid one with an identity map and that lane's `OwnerStop` capability — together with the genuine public
worker-1 driver that runs `e`'s lanes, and an unregistered caller thread that the runtime registers as no lane
at all. After the reads the caller record-updates only the public writable `executorToken` on the valid
context's retained opaque identity.

**Boundary.** The public `Task.Ctx.at` (executor token, worker-identity lookup, settlement capability), the
public `Executor.ownerStop` capability for `e`'s worker `1`, record updates on the public writable
`executorToken`, and the public `Ctx.currentOwnerLane?` and `Ctx.matchesCurrentOwnerStop` reads. The registered
reading is taken inside the genuine worker-1 driver; the unregistered reading is taken from the caller thread.
Those public reads are the only observation; no network and no clock participates.

**Given.** The valid identity map names this executor's `WorkerId` for index `1` under key `1`; the
same-executor wrong-index map names `WorkerId` `0` under key `1`; the wrong-token map names another executor's
`WorkerId` `1` under key `1`. The valid context carries the lane's runtime `OwnerStop` capability; a
capability-less context built through the same public constructor with `ownerStop = none` carries that identity
map alone. The valid context keeps its retained identity state across the two record updates, which touch no
field but `executorToken`.

**Why.** Owner-only treatment must follow the actual registered worker lane, not a caller-built identity claim or
a stale executor token.

**When.** In order:

1. Build the valid context at writable worker `1`, read `currentOwnerLane?` (`validLane`, `validToken`), and in
   the genuine worker-1 driver read `matchesCurrentOwnerStop` with the lane's runtime capability
   (`validStopMatch`, the same-run positive control). Read the capability-less context's `currentOwnerLane?`
   (`identityOnlyMatch`, the identity-only observation, comparing both token and lane to the expected executor
   and worker).
1. Evaluate the same runtime `OwnerStop` capability from the unregistered caller thread
   (`unregisteredCapMatch`).
1. Record-update only `executorToken` to the other executor's token, preserving the opaque identity state, and
   read `matchesCurrentOwnerStop` (`alteredTokenMatch`).
1. Record-update only `executorToken` to `none` and read `matchesCurrentOwnerStop` (`clearedTokenMatch`).
1. Build the same-executor wrong-index and the wrong-token contexts through the same public constructor and read
   their `currentOwnerLane?` (`wrongIndexLane`, `wrongTokenLane`).

**Then.** Parse one structured record:

```
sd|scenario=SD31|worker=<n>|validLane=<some:n|none>|wrongIndexLane=<some:n|none>|wrongTokenLane=<some:n|none>|validToken=<0|1>|validStopMatch=<some:true|some:false|none>|unregisteredCapMatch=<some:true|some:false|none>|identityOnlyMatch=<some:true|some:false|none>|alteredTokenMatch=<some:true|some:false|none>|clearedTokenMatch=<some:true|some:false|none>|done=1
```

and assert, in this order:

- *Fixture control requirements (exit `2`, a setup error before the Then):* `worker = 1`, and the same-run
  affirmative controls `validStopMatch = some:true` from the registered worker-1 driver and `identityOnlyMatch =
  some:true` from the capability-less identity observation — a detector that cannot report either cannot
  distinguish the mutated readings below.
- `unregisteredCapMatch = some:false`: a runtime `OwnerStop` capability for worker `1` used from a thread the
  runtime did not register as that lane is not the current owner stop, even when the retained identity and the
  capability agree. This is the scenario's own `Then`.
- `validLane = some:1` and `validToken = 1`, and `wrongIndexLane = none` with `wrongTokenLane = none`: the
  existing identity-map observations, unchanged.
- `alteredTokenMatch = some:false`: a retained identity whose recorded token belongs to another executor is not
  the current owner stop. This is the scenario's own `Then`.
- `clearedTokenMatch = some:false`: a retained identity with no recorded token is not the current owner stop.
  This is the scenario's own `Then`.

**Limitations.** The scenario reads the public identity-match decision only; it does not inspect the context's
retained identity payload, a stop registry, or the writable `worker` alone, and it mints no identity.
`identityOnlyMatch` is an identity observation of `Ctx.currentOwnerLane?` and never settlement authority: it
identifies a lane but does not authorize settlement. The wrong-token identity map that `Ctx.at` rejects before a
context exists is a distinct case from the retained-identity token mismatch above. The selector is
`nix develop -c bash tests/stop-drain-contract.sh SD31`.

## SD40 — a caller-built identity map that claims the owner lane does not take the owner-only settlement

**Actor.** A caller of one public executor that builds its own `Task.Ctx.at` context from an identity lookup it
supplies. The lookup carries the owner lane's `WorkerId`, but the step that settles runs from a different firing
lane, so the context's recorded current identity is that other lane. The owner-issued context the runtime built
for the settlement lane is the same-run positive control.

**Boundary.** The public `Task.Ctx.at` with the caller-supplied identity lookup, `Ctx.matchesCurrentOwnerStop`,
`Runtime.Handle.spawn` for the receiver, `Runtime.runFresh` for the caller root, the public `Channel.recv` on the
owner carrier at worker `1`, the public `Channel.send` evaluated on worker `0` under the forged context, and the
public `Executor.snapshot` (`parked`, `pinnedBroadcasts`). The settlement is classified only from the public
wake delta; no receiver-delivery timing, private commit branch, `commitSettlement`, route cell, stop registry or
thread id is read, and no elapsed time decides an outcome.

**Given.** One metered executor whose single carrier serves worker `1`; a receiver child started with
`Runtime.Handle.spawn` that parks in the public `Channel.recv` on that lane; the `Runtime.runFresh` caller root on
worker `0`; the forged `Task.Ctx.at` context the caller built to claim lane `1` while the send step is evaluated
on worker `0`; and the owner-issued control context for lane `1`.

**Parked precondition.** The receiver first runs in genuine worker-`1` context and enters the public
`Channel.recv`; the genuine `control` sample is stored after that step returns. The caller's finite no-sleep
setup proceeds to sample `beforeWake` and run the public `Channel.send` step only after both `control` has been
sampled and the public `Executor.snapshot` reports `parked > 0`; an exhausted read bound is a setup error
(exit `2`) before the assertion, never the scenario's own `Then`. No delivery, value or timing is observed or
claimed.

**When.** In order:

1. Read `matchesCurrentOwnerStop` on the forged context (`forgedMatch`) and on the control context (`control`)
   against worker `1`'s capability.
1. Read `Snapshot.pinnedBroadcasts` (`beforeWake`) and run the `Runtime.runFresh` caller root's public
   `Channel.send` step on worker `0` under the forged context while the receiver is parked in its public
   `Channel.recv`; no delivery is awaited or recorded.
1. Read `Snapshot.pinnedBroadcasts` again (`afterWake`), derive `wakeDelta = afterWake - beforeWake`, and
   classify `route` from that public delta alone: exactly one increment is `commitStop`, no increment is
   `commitStopOwner`, and any other delta is `other`.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `control = some:true` — the owner-issued context's identity names worker
  `1`'s lane, so the detector can report a match in this run; and the parked precondition above held.
- `forgedMatch = some:false`: a caller-built identity that claims lane `1` while the send is evaluated on worker
  `0` is a known foreign lane, not owner provenance. This is the scenario's own `Then`.
- `route = commitStop`: the public wake delta classifies the settlement as the foreign-safe one, not the
  owner-only one. This is the scenario's own `Then`.
- `wakeDelta = afterWake - beforeWake`: the numeric witness is the observed difference of the two public
  readings. This is the scenario's own `Then`.
- `wakeDelta = 1` and `afterWake = beforeWake + 1`: the settlement's public wake reading rose exactly once.
  This is the scenario's own `Then`.

**Limitations.** The record reads the public identity-match decision and the public broadcast delta; `route` is
the classification of that delta, not a delivery-timing or caller-owned label and not an observation of a commit
branch, and a zero or other delta classifies differently. It does not inspect the identity payload, a settlement
registry, a route cell or a thread id. The owner-issued context is a same-run control, so a detector that cannot
report a genuine match cannot present the forged reading as evidence.

## SD41 — the consumer boundary does not export the caller-controlled lane/TID helpers

**Actor.** A downstream library consumer compiling its own module against the supported public imports. It
imports `LeanIn`, `LeanIn.Sched.Executor` or `LeanIn.Runtime.Basic`, never the internal `LeanIn.Runtime.Driver`.

**Boundary.** The compiler is the consumer's public API boundary. Each probed name is compiled in its own
module against one surface at a time, so a name's absence cannot conceal a second failure in the same module.
The compared observation is the compiler's resolution of the name, not a value the fixture wrote down.

**Given.** Three public surfaces and three caller-controlled lane/TID helper names: the two lane-entry helpers,
which claim a lane on the calling thread, and the `noteTid` metric TID/index setter, which records a
caller-chosen measurement rather than owner provenance. Also given are the safe `OwnerStop.firesOnRegisteredLane?`
as the same-run control and a deliberately non-resolving spelling, so the probe's own classifier is exercised on
a name that cannot exist.

**When.** For each of the three helper names and each of the three surfaces, compile one module whose only
reference is that name and read the result: a successful compile is `available`, and the unknown-identifier
error naming that name is `unavailable`. A stage that does not reach the assertion — a compile that fails for
any other reason, a build watchdog, a malformed record — is a setup error (exit `2`), never the scenario's own
`Then`. Then compile the control module against the umbrella import and read the signature it prints for the
safe classifier.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisite (exit `2`):* `ownerRead = OptionBool` — the safe classifier resolved under the public
  import in this same invocation, so the probe surface is live and a consumer can resolve that name.
- `withFiringLane = unavailable`, `workerLoop = unavailable` and `noteTid = unavailable`: none of the three
  caller-controlled lane/TID helper names is exported by any of the three supported public imports — the two
  lane-entry helpers claim a lane on the calling thread, and the `noteTid` metric TID/index setter records a
  caller-chosen measurement, not owner provenance. This is the scenario's own `Then`.

**Limitations.** The check resolves four exact names; its exact-name probes are not a search for every
replacement lane-entry helper or metric-TID setter — that inventory belongs to the focused surface check — and it
makes no claim about a name reachable only through the internal `LeanIn.Runtime.Driver`, which the consumer
boundary excludes. The `available` reading is recorded in the same record shape, so an exported name is observed
as a failure of the required absence rather than as a broken probe. Removing the public `noteTid` call does not
remove the runtime's own TID metrics: `Carriers.tids` and the per-carrier counter entries stay populated by the
carrier launch, so a consumer that needs a carrier's thread identity still reads them rather than claiming a lane
or naming its own metric TID. A public no-arg carrier-TID recorder, `Executor.recordCarrierTid`, is an authorized
exception outside this exact-name probe set: the check neither requires nor rejects its presence.

## SD42 — a direct `commitOwner` from an unregistered caller takes the broadcast-safe route

**Actor.** A caller holding the public worker-`1` `OwnerStop` capability, plus the real runtime carrier that owns
worker `1`'s lane.

**Boundary.** Public `Executor.ownerStop`, `OwnerStop.register`, `OwnerStop.firesOnRegisteredLane?`,
`OwnerStop.commitOwner`, `OwnerStop.commit`, the public runtime-carrier entry and exit
(`Runtime.startCarriersFrom`, `Carriers.stop`/`Carriers.join`), and public `Executor.snapshot` readings of
`parked` and `pinnedBroadcasts`. No `Task.Ctx` wrapper is built, no identity is forged, and no provenance
registry, private queue or route cell is read.

**Given.** One metered executor with two worker identities, of which only the actual worker-`1` carrier is
started. Three distinct one-shot registrations carry ordinary public `Task.Item` actions: a same-owner control,
a known foreign-broadcast detector control, and the measured direct commit. The owner-control item is delivered
as ordinary work on worker `1`'s lane.

**Parked precondition.** The detector and measured calls are staged only after a finite no-sleep sequence of
public snapshots reports `parked > 0`: the detector control after the owner-control gate, and the measured call
after the detector action has been consumed and the carrier is parked again. An exhausted read bound is a setup
error (exit `2`) before the assertion, never the scenario's own `Then`.

**When.** In order:

1. The owner-control item's first firing runs on the carrier's genuine worker-`1` lane; it reads
   `firesOnRegisteredLane?` and commits its own registration with `commitOwner`. Its second firing is the
   committed item itself and performs no measurement.
2. From the unregistered caller thread, the ordinary `OwnerStop.commit` settles the detector control; the
   caller reads `pinnedBroadcasts` before and after, and waits for that action and a renewed park.
3. From the same thread, `firesOnRegisteredLane?` and a direct `OwnerStop.commitOwner` settle the measured
   registration, with `pinnedBroadcasts` read before and after.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* the field order above; every numeric field decimal; `detectorParked > 0`
  and `directParked > 0`; `detectorConsumed = 1`; and each `*WakeDelta` equal to its own `after - before`.
- `ownerMatch = some:true`, `ownerAdmission = accepted`, `ownerWakeDelta = 0`: the item ran on worker `1`'s
  registered owner lane, its commit was accepted, and the owner-origin commit left the broadcast counter
  unchanged. Positive control.
- `detectorAdmission = accepted` and `detectorWakeDelta = 1`: the ordinary `commit` raised the public counter
  exactly once while the carrier was parked. This is the affirmative control for the same counter detector.
- `directMatch = none`: the unregistered caller thread carries no runtime lane registration. SD42's own `Then`.
- `directAdmission = accepted`: the direct commit was admitted. SD42's own `Then`.
- `foreignWakeDelta = 1`: the direct `commitOwner` from the unregistered caller took the broadcast-safe route,
  not the owner-only one. This is SD42's own `Then`.

**Limitations.** The record reads the classifier and the public broadcast counter only; it does not inspect the
provenance registry, a commit branch, the lane's readiness word or a thread id. The same-run owner-lane and
ordinary-foreign controls are what make a zero delta on the measured call a route observation rather than an
unestablished detector.

## SD27 — a no-route awaited completion refuses before parking

**Actor.** A serving caller driving public `Runtime.serveShared` on a caller-owned carrier loop, its accepted
ordinary (non-pinned) connection's body, and a loopback client peer.

**Boundary.** `Runtime.withCarrierLoop`, `Runtime.serveShared`, the public `Runtime.Conn.recv`, a
`Task.Ctx` built with `Ctx.unbound` (one with only the executor token filled in, one genuinely synthetic), the
`Task.Async.step` of the returned `EAsync`, and the operation's own returned outcome. No private route cell,
`JoinDelivery`, parked list or admission word is read.

**Given.** One accepted connection from `serveShared` (ordinary, no installed owner settlement route). The body
holds two caller-built contexts: the stoppable no-capability shape (`executorToken = some`, no settlement
capability) and the token-less synthetic shape (`Ctx.unbound`, shared push = `Runtime.sharedPush e`). The client
sends one byte and holds the connection.

**When.** The body steps `Conn.recv c hooks 4096` under the stoppable context and records the result its
continuation receives at that step; then it steps the same receive under the synthetic context and awaits its
completion, which the peer's byte drives through the shared route.

**Then.** `stoppable = error:userError`: on the ordinary no-route path a token-bearing context without a
settlement capability settles through the operation's own pre-park error, so no read is submitted and nothing
parks. `synthetic = ok:bytes1`: the token-less synthetic context keeps the shared Unit route and completes from
the peer's byte. `serve = ok` and the client's `first = closed` stage the accepted connection.

**Limitation.** The check asserts the kind of the stoppable step's own result (a user error at the step) and the
synthetic completion, not the exact pre-park error text or any route internals. The contrasting pre-change
behaviour is the park itself, observed as no result at the step's return.



**Route-absent pinned no-capability subcase (prerequisite-blocked).** The other SD27 branch is a pinned connection
whose route cell carries no settlement capability: a token-bearing no-capability context there must also refuse
before parking, while a token-less synthetic context shares. No public constructor yields that state: every
public pinned connect installs the route's owner settlement capability, the private `Delivery.stopCap` and route
cell are not removable from the public surface, and a connection whose loop or route has gone fails at its own
preflight rather than presenting a route-absent pinned handle. Neither the refusal nor the synthetic sharing
control can be staged without a seam, so this subcase asserts nothing and claims no red.

## SD25 — the grace drain's child-finishes-after-stop case (prerequisite-blocked)

**Actor.** A driver invoking the public `serveUntilStoppedWithDeadlineWithClock` path with its own clock, a
staged accepted child that finishes after the stop, and the grace deadline's losing cancellation claim.

**Boundary.** The public `Runtime.serveUntilStoppedWithDeadlineWithClock` route with a caller-owned `Clock`, the
executor's `stop`, and the route's own return. The stop-safe route is a private drain-owned promise/waiter its
owner task awaits. Each accepted child's completion offers a **keyed `Task.Item` prompt** into the owner-poll
sink; the owner lane fires it, and the prompt's step **re-reads that child's actual terminal cell**. The drain
releases only once every child's cell is settled — never on the prompt alone. A foreign promise or `Clock`
callback therefore enqueues the keyed item (it does not run the continuation itself), and the owner-lane step is
what re-reads the terminal; a losing `after` may return before the winning claim settles its cell, and neither
the prompt nor the losing claim releases the drain.

**Setup-blocked reason (the selector's own text).** Selected, the runner exits `2` and prints the setup error
with this reason, verbatim:

> the lost-claim order the grace-drain decision names cannot be observed at this public boundary: the deadline's losing Task.cancel runs its after before the child's cell settles, but the public Registry.drain discards the awaited child's outcome and the private drain-owned waiter is not public, so no public gate sits between the losing claim and the child's terminal publication; a run that stays pending is only the watchdog, which is never the scenario's own Then

**Selector behavior.** It emits no `sd|scenario=SD25` record and reaches no assertion.

**Classification — prerequisite-blocked, not a red.** The selector asserts nothing, so it demonstrates nothing
about the promised behavior. A hang is only the watchdog (exit `2`) and is never the scenario's own `Then`,
and no timeout counts as evidence. The selector asserts nothing for SD25.

**Not covered by this selector.** The positive observables this path promises — the owner waiter's re-read,
the keyed prompt's owner-lane re-read of the actual terminal cell, and the hold that releases only after that
cell settles (not on the prompt or a losing claim) — remain unasserted in this contract. A public case for them would need a gate this fixture does not have, which the selector
cannot supply without a contract change.

**Membership order across the accept loop (prerequisite-blocked).** A public drain-order case would be: one
accepted child settles while the accept loop is still open, a later child is accepted and held, then the stop
must close membership before the all-settled release and await the later child's terminal. The membership
snapshot and the all-settled release are private to the drain; the only public distinguishers are a hang (the
correct drain awaiting the held child after a late release) or an elapsed-time observation (the defective drain
returning while the child is still pending). No public event orders the held child's release after the
membership closure without turning the defect into a watchdog, so this order asserts nothing and claims no red.

**`StopDrain.wait` cancellation cleanup (prerequisite-blocked).** The drain's promise waiter list, its
exactly-once removal and its `endOwnerPoll` handoff are private. Publicly, the `serveUntilStopped*` computation's
token cancels the whole serving computation, not an individual drain waiter, and the executor's public owner-poll
window (`ownerPollClosed`, `endOwnerPoll`, snapshot items) exposes no per-waiter occupancy or removal count. No
public gate orders the waiter's registration against a cancellation without a timeout, so no assertion is
claimed.

## SD25E — the drain's all-settled release and the owner-poll sink

**Actor.** A driver of `Runtime.serveUntilStoppedWithClock` on its own `Clock`, with one already-settled child in
the membership and a separate empty-membership (`hs = []`) phase.

**Boundary.** The public `Runtime.serveUntilStoppedWithClock` route, the harness clock's interval `sleep` gate,
`Sched.Executor.snapshot`'s `ownerPoll`/`held`, and `Runtime.handle`'s `Metrics.ready` (the same sample taken at
the frozen gate).

**Then.** The sink holds exactly one owner-poll prompt for the one settled child completion: `preOwnerPoll = 1`
exactly (a duplicate prompt fails), with `preHeld >= preOwnerPoll` and `preReady >= preOwnerPoll` from the same
sample; `serve = ok`; and after the drain `postOwnerPoll = 0`, `postHeld = 0`, `postReady = 0`. The empty phase
completes with `emptyServe = ok`, `emptyClockPolled = 1`, and `emptyOwnerPoll = 0`.

## SD25R — drain membership

`serveUntilStopped` waits for the bodies already in its drain membership. A body accepted by the listener but
outside that membership is outside this guarantee: the contract promises no ordering or completion for it.
## SD26 — an accepted `serveShared` body finishes after the stop

**Actor.** A serving caller driving `Runtime.serveShared` on a caller-owned carrier loop, a steward that stops
the executor while the single accepted body is parked, and a real loopback client peer.

**Boundary.** The same public `Runtime.withCarrierLoop` / `Runtime.serveShared` route and connection body as
SD24, the executor's `stop` and `isStopping`, the serving call's terminal result, and the client's connection
outcomes. The body parks at a deterministic gate the steward releases only after the stop, then returns.

**Given.** One accepted connection. The body bumps its run counter, signals entry, and parks on the release
event. The steward waits for the entry signal, stops the executor, writes the stop flag, and signals release.
The body then reads `isStopping` into its return cell and finishes.

**When.** The client opens the connection and reads it to the server's close (`first`); after the serving call
returns it attempts one more connect (`third`).

**Then.** Parse the caller record and the client record and assert, in this order:

- *Staged prerequisites (exit `2`):* the caller field set is SD24's plus `releasedBeforeServed`, and the client
  field set is `first second third`; `steward = -`; `stopping = 1`;
  `bodyRuns = 1`; `stoppingAtBodyReturn = 1` (the accepted body returned after admission closed);
  `releasedBeforeServed = 1` (the serving call had not returned before the gated release); and `first = closed`
  (its connection was closed after the body finished). The gate precedes the body's commit, so this scenario
  asserts no owner-poll pre/post reading at all; that detector belongs to SD25E.
- `serve = ok`: the serving program observed the accepted body's result after the stop and returned cleanly,
  with no lost wake and no hang. This is the scenario's own `Then`.
- `third = refused`: the listener cleanup ran after the body completed and the serving call returned.

**Limitation.** The public record carries one serving result and the client's readings; it does not count
private settlements, so exactly-once is stated as the single observed clean return, not as a callback count.
The scenario does not cover the refused root (SD24) or the grace-drain path (SD25).



**Carrier-wake attribution.** The public record cannot distinguish which internal wake delivered the body
completion; the contract asserts only the observable body/serve outcome, not the private route that woke it.

## SD43 — post-stop pinned close settlement continuation is delivered on the owner lane

**Actor.** A caller that starts a real worker-0 carrier (`Runtime.startCarriers e 1`), runs loopback
`PinnedClient` connections whose connect and closes execute on that carrier's lane (a public `Runtime.fired`
`Task.Item` root), and reads the closes' own outcome cells and completion counters after `Carriers.join`.

**Boundary.** Public `Runtime.startCarriers`/`Carriers.join`, `Sched.Executor.stop`, `LeanIn.Net.Tcp.PinnedClient`
`connect`/`close`, `Runtime.withCarrierLoop` for the ungated positive control's route, and public `Task.Ctx.at`
with `Runtime.ownerIdentities` for the capability-less leader phase. The fixture never awaits a close barrier in
the gated phases.

**Given.** Each phase uses one metered executor with one worker and a local loopback listener peer. The
carrier-driven program connects the pinned client and queues `closeB` in the worker-0 LIFO slot and `closeA`
then a stop-gate in the ring (the same documented order as SD18T), before any item is taken. The gate calls
`e.stop` after both closes have parked. The ungated pair uses the caller-owned carrier loop with a no-op gate
and is the same-run positive control: both closes are produced on a live executor. A third connection repeats
the stopped ordering with the leader close under a
capability-less `Task.Ctx.at` context carrying the live token, route table, typed shared admission, owner-wake
table and identity lookup but `ownerStop := none`, beside a capability-bearing follower close.

**When.** The carrier drains after `e.stop`; `Carriers.join` returns. The caller reads the two close outcome
cells and the shared completion counter for the ungated control and the gated pair, and the leader/follower
outcome cells and their own completion counts for the capability-less phase.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `connect1`, `connect2` and `connect3` are `ok`; the ungated pair reads
  `ungatedA = ok` and `ungatedB = ok` with `ungatedSettles = 2`.
- The gated pair reads `gatedA = error:closed` and `gatedB = error:closed` — the designated closed `Net.Error`
  for both the ring follower and the slot leader — and `gatedSettles = 2`, one completion per close.
- The capability-less leader phase reads `capLeader = error:closed` and `capFollower = error:closed`, with
  `capLeaderSettles = 1` and `capFollowerSettles = 1`, so each receives the designated closed error exactly
  once.

Any `none` outcome or count other than the stated one fails this scenario's own `Then`. Because the gated
program never awaits the close barrier, a lost continuation returns from `Carriers.join` with an empty outcome
cell or a short count and fails the assertion rather than timing out.

**Limitation.** The record reads only the closes' own public `Net.Error` cells and completion counters; it does
not read the stop registry, waiter list, or any private route. The peer's flag-free listener holds the three
loopback connections open for the scenario.

## SD44 — a non-pinned served body's awaited read stays live through stop and the provider route

**Actor.** A serving caller driving public `Runtime.serveShared` on a caller-owned carrier loop
(`Runtime.withCarrierLoop`/`runOn`), one accepted ordinary connection whose body awaits public
`Runtime.Conn.recv`, a steward thread that calls `e.stop`, and a deterministic loopback client peer that writes
one byte after the stop flag.

**Boundary.** Public `Runtime.withCarrierLoop`/`Runtime.serveShared`, `Runtime.Conn.recv`,
`Sched.Executor.stop`/`isStopping`, the body's outcome/return cells and the serving call's `Except`; no private
route or registry read.

**Given.** One metered executor with `serveShared` accepting one connection. The body bumps its run counter,
signals entry, and calls `Conn.recv c hooks 4096`. The steward waits for entry, calls `e.stop`, and writes the
stop flag. The client waits for the stop flag, sends one byte on the accepted connection, and reads to close.
The body records its recv outcome and `isStopping` at return; the serving call returns its `Except`.

**When.** Stop occurs while the body's read is awaiting the peer; the peer's byte arrives after the stop; the
serving call returns and the body drains.

**Then.** Parse one structured record and the client record and assert, in this order:

- *Staged prerequisites (exit `2`):* the client field set is `first second third`; `steward = -`;
  `bodyRuns = 1`; `stopping = 1`; `stoppingAtBodyReturn = 1`; and `first = closed`.
- `recv = ok:bytes1:x`: the body's recv result is the peer's one-byte data value, not a closed or loop-gone
  error; the body returned normally after the stop.
- `serve = ok`: the serving call returned cleanly after the accepted body completed post-stop.

**Limitation.** The record observes the body's own public recv outcome and the serving return; it does not
read the provider route cell or count private settlements. The flag files synchronise the caller and client
peer and carry no outcome.

## SD46 — foreign `Runtime.Io.stop` drains raw and direct, closes admission, and leaves cleanup usable

**Actor.** A temporary compiled public Lean caller owning a carrier loop through `Runtime.withCarrierLoop`,
serving two loopback connections through `Runtime.serveSingleOwner` and ordinary public raw operations, plus a
foreign steward thread that invokes public `Runtime.Io.stop` and same-process silent loopback peers.

**Boundary.** Public `Runtime.withCarrierLoop`, `Runtime.serveSingleOwner`, `Runtime.Io.recvRaw`,
`Runtime.Io.closeRaw`, foreign `Runtime.Io.stop`, the carrier loop's public `nativeHandle`, and the existing
production live detectors `np_ctx_raw_live_t` and owner-thread `np_ctx_direct_live` (test-only private externs
in the fixture); no private registry list/queue read and no live clock or external network.

**Given.** One carrier loop serving two loopback connections whose silent peer holds both open and sends nothing.
The owner-thread direct-view body registers a pending direct `Io.recvRaw`; the other connection's body submits a
general ticketed `Io.recvRaw` from a non-owner thread (the public direct-view fallback). Before the stop the same
detectors record `rawLiveBefore=1` from `np_ctx_raw_live_t` and `directLiveBefore=1` from the owner-thread
`np_ctx_direct_live` query. The foreign steward waits for both registration arming events, reads the raw live
control, then invokes `Runtime.Io.stop`.

**When.** Foreign `Runtime.Io.stop` runs while both raw reads are pending; each callback records its own settled
kind/text and settles its body, then the owner records the same live detectors, attempts one post-stop
`Io.recvRaw` on each connection (the direct attempt on the owner thread, the general attempt from a non-owner
thread), and calls `Runtime.Io.closeRaw` on the connection not closed by the refused admission.

**Then.** Parse one structured record and the silent peer record, and assert in this order:

- *Staged prerequisites (exit `2`):* the record shape and exact field order; `steward=-`; `rawLiveBefore=1` and
  `directLiveBefore=1`; decimal counters; the silent peer held exactly two connections and sent no bytes.
- `stop=ok` with `stopErrorKind=-` and `stopErrorText=-`: foreign stop itself returns cleanly because no callback
  throws in SD46.
- `rawSettled=1`, `rawErrorKind=userError`, `rawErrorText=Io: the loop was stopped while a raw operation was
  outstanding`; `directSettled=1`, `directErrorKind=userError`, the same exact stopped text.
- `rawLiveAfter=0` and `directLiveAfter=0`: the same detectors that read `1` before the stop read no live
  registration afterwards.
- `postRawAdmission=refused` with `postRawErrorKind=userError` and `postRawLive=0`;
  `postDirectAdmission=refused` with `postDirectErrorKind=userError` and `postDirectLive=0`.
- `cleanupClose=1`: the public cleanup close on the connection not closed by the refused admission was accepted.

**Controls.** The pre-stop live readings (`1`) are the affirmative control for the post-stop absence readings
(`0`) using the very same detectors; the post-stop admission attempt is the same public operation that succeeded
pre-stop. Parser/shape controls run in the same invocation and reject absent, repeated, reordered or malformed
record fields as setup errors (`2`). A watchdog timeout is invocation-only setup evidence, never a Then pass or a
red.

**Limitation.** The record observes the public callback outcomes, the two existing live detectors, the public
admission refusals and the public cleanup close on a same-process loopback fixture; it does not read the native
registries or any private queue/route. The silent peer carries no outcome beyond its held-connection count.

**Base observation (`boundary-hang`).** On the isolated pre-Slice-2 tree (base `b99e894f1af982c73e08485ae515a83efd967e69` plus the three Slice 1 `lean_mark_mt` lines in `c/netuv.c`, without the #287 admission fence, direct gate or Lean abort drains; the same fixture bytes), `LEANIN_SDC_WATCHDOG=15 LEANIN_SDC_BUILD_WATCHDOG=600 nix develop -c bash tests/stop-drain-contract.sh SD46` exited `2` after the fixture's bounded 15s invocation watchdog reported `the foreign-stop fixture did not return within 15s — a bounded invocation, never the scenario's own Then`. No `sd|scenario=SD46` record was produced: the pending raw and direct callbacks never settled and the serving/settlement wait never returned. That genuine unbounded hang at the driven boundary is the base observation; the watchdog is invocation-only setup evidence, never a Then red, and no cut is staged. The same fixture bytes run green on the fixed tree.

## SD47 — every drain callback settlement and later phase is attempted before the first failure is raised

**Actor.** The same public caller shape as SD46: a caller-owned carrier loop serving three loopback connections
through `Runtime.serveSingleOwner` with a foreign steward thread invoking public `Runtime.Io.stop` and
same-process silent loopback peers.

**Boundary.** Public `Runtime.withCarrierLoop`, `Runtime.serveSingleOwner`, `Runtime.Io.recvRaw`, foreign
`Runtime.Io.stop`, the carrier loop's public `nativeHandle`, and the existing production live detectors
`np_ctx_raw_live_t` and owner-thread `np_ctx_direct_live` (test-only private externs); no private registry
list/queue read and no live clock or external network.

**Given.** Two pending general ticketed raw reads on two connections, submitted from a non-owner thread, whose
callbacks each record their invocation and then throw distinct user errors `SD47_RAW_A`/`SD47_RAW_B`; one pending
direct read on the owner-thread direct-view connection whose callback records its exact stopped error and returns
normally. Before the stop the same detectors record `rawLiveBefore=1` and owner-thread `directLiveBefore=1`.

**When.** The foreign steward invokes `Runtime.Io.stop`, catches the raised aggregate error and records its
kind/text; each raw callback records invocation and order then throws its sentinel; the direct callback records
its stopped error; the owner records the post-stop live readings after all three callbacks have been attempted.

**Then.** Parse one structured record and the silent peer record, and assert in this order:

- *Staged prerequisites (exit `2`):* the record shape and exact field order; `steward=-`; `rawLiveBefore=1` and
  `directLiveBefore=1`; decimal counters; the silent peer held exactly three connections and sent no bytes.
- `rawAInvoked=1` and `rawBInvoked=1`: both throwing raw callbacks were attempted despite the first throw.
- `rawOrder` is `A-first` or `B-first`; `stop=error` with `stopErrorKind=userError`; `stopErrorText` carries the
  sentinel named by `rawOrder` first and also carries the other sentinel.
- `directSettled=1`, `directErrorKind=userError`, `directErrorText=Io: the loop was stopped while a raw operation
  was outstanding`: the direct drain phase ran despite the throwing raw phase.
- `rawLiveAfter=0` and `directLiveAfter=0`.

**Controls.** The two throwing callbacks are same-run negative controls for a failure skipping later callback
settlements; the direct normal callback is the cross-phase control; pre-stop live readings are affirmative
controls for the post-stop absence readings. Parser/shape controls run in the same invocation. A watchdog
timeout is invocation-only setup evidence, never a Then pass or a red.

**Limitation.** The record observes the callbacks' public invocations/order, the aggregate error from foreign
stop, the direct callback's exact stopped error and the two existing live detectors on a same-process loopback
fixture; it does not read private registries or queues.

**Base observation (`boundary-hang`).** On the same isolated pre-Slice-2 tree and same fixture bytes, `LEANIN_SDC_WATCHDOG=15 LEANIN_SDC_BUILD_WATCHDOG=600 nix develop -c bash tests/stop-drain-contract.sh SD47` exited `2` after the fixture's bounded 15s invocation watchdog reported `the foreign-stop fixture did not return within 15s — a bounded invocation, never the scenario's own Then`. No `sd|scenario=SD47` record was produced: the throwing raw callbacks and the direct callback were not invoked and the settlement wait was unbounded. That genuine unbounded hang at the driven boundary is the base observation; the watchdog is invocation-only setup evidence, never a Then red, and no cut is staged. The same fixture bytes run green on the fixed tree.

## SD45 — a pinned await entered after the owner close settles closed instead of retaining an undrained hook

**Actor.** A served pinned connection body running on its owner lane that stops its own executor (`e.stop`) and
then enters a public `Pinned.sleep` on a never-firing clock, reading the pinned computation's own outcome under
`Pinned.handle` and the route's terminal result.

**Boundary.** Public `Runtime.serveGroupCarriers`, `Sched.Executor.stop`, public
`Pinned.sleep`/`Pinned.await`/`Pinned.handle`, the body's recorded outcome cells, and the route's returned
outcome; no private stop-list read.

**Given.** One real loopback connection accepted through `serveGroupCarriers`. The body bumps its run counter,
calls `e.stop`, and then immediately awaits `Pinned.sleep idleClock 60000` under `Pinned.handle`. With the
stop already published and no stop section remaining, the sleep must settle closed inline on its owner lane.

**When.** The body stops its own executor and enters the public sleep; the route returns and the caller
records the body's outcome, settlement count, the carrier that ran the continuation, and the route result.

**Then.** Parse one structured record and assert, in this order:

- *Staged prerequisites (exit `2`):* `bodyRuns = 1` and `stopping = 1`.
- `outcome = error`, `outcomeKind = closed`, `settles = 1`, `contWorker = 0`, and `routeOutcome = ok`: the
  post-stop sleep settles with the designated closed error exactly once on the owner lane and the pinned
  serving route returns cleanly.

**Limitation.** The public record reads the body's recorded outcome and the route's return; it does not inspect
the stop registry or count hooks. The never-firing clock is a harness `Clock`; no elapsed time decides the
outcome.

