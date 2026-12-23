# Owner-lane readiness contract

The owner-lane readiness surface extends `PinnedConn` with two public operations beside
`PinnedConn.readEvent` and `PinnedConn.state`: `PinnedConn.observeReadiness` takes an immediate
non-consuming readiness snapshot on a pinned connection, and `PinnedConn.readinessAsync` awaits one
readiness observation over the existing owner-lane receive machinery. `PinnedConnReadiness` names the
six observed fields: `readable`, `pendingBytes`, `peerHalfClosed`, `peerReset`, `closed`,
`writeShutdown`.

**Non-consuming observation.** Pending bytes observed by readiness are not consumed from the
consumer stream: when the connection-private lookahead is empty, the owner route is live, the
connection's existing closed flag is unset and (for context-observing calls) the calling operation context's
cancellation token is unset, both operations attempt at most one synchronous
`Io.ownerBufferedRead` buffered take. Bytes that the take returns move into the connection-private
lookahead in arrival order and are reported as `readable = true` with `pendingBytes` equal to the
lookahead length; every subsequent `PinnedConn` receive surface drains that lookahead first and
returns the same bytes in order. Clean end of stream is recorded as a repeatable readiness
half-close observation without consuming anything. An idle connection with no lookahead, no
observed flags and a declined buffered take returns an all-false snapshot inline.

**Limits and non-claims.** `pendingBytes` is a lower bound on the readable pending native bytes,
because the native read buffer may hold more and TCP segmentation may split a payload; no scenario
asserts an exact pending split for a multi-byte peer payload, only `0 < pendingBytes <= peer sentLen`
alongside exact reassembly by the consumer stream. Immediate `PinnedConn.observeReadiness` cannot
see a native reset while a failed read is buffered (`Io.ownerBufferedRead` declines on `rerr != 0`);
a reset becomes observable only when a receive or `PinnedConn.readinessAsync` surfaces it, after
which the readiness `peerReset` flag is sticky. A clean end of stream or reset-class `.io` failure
surfaced by any `PinnedConn` receive surface (`recv`, `recv?`, `recvWith?`, `recvWithPinned`,
`recvAsync`, `recvOnDeliverRoute`, `recvTimeout`, `recvTimeoutAfterSubmit`, `recvOnRegistered`,
and the compiled eager-await helpers) records the readiness half-close/reset sticky flag;
`readEvent` inherits the classification through its `recvAsync` delegation without writing
readiness flags in its own body, and the `PinnedConnState`/`readEvent` peer flags remain
`readEvent`-only. Reset classification matches the libuv
`ECONNRESET`/connection-reset message text; another `.io` failure is preserved unchanged. A clean
FIN cannot distinguish a peer full close from a half-close at the read side: clean end of stream is
classified as `peerHalfClosed`, and only a reset-class transport failure is `peerReset`. The
readiness `peerHalfClosed`/`peerReset` sticky flags stay separate from the `PinnedConn.readEvent`
sticky `peerClosed`/`peerReset` flags; `PinnedConnState`, `PinnedConn.state` and
`PinnedConn.readEvent` keep their existing semantics, and `readEvent` still consumes bytes. No
native readiness seam, blocking-pool thread, timer, mutex or condition variable is added to the
observation path; no lossless-cancelable native-read promise is made, and a native read already
accepted by a loop cannot be recalled. No new compiler form, classifier name, `Awaitable` instance
or awaitability class is added: `observeReadiness` is a `Pinned` operation (`pinned`, no
`Awaitable` instance) and `readinessAsync` is a plain `Task.EAsync` operation (`machine-op`, await
via `Machine.awaitOp push`, monadic via `Task.Async.await`).

**Owner guard and explicit-close/owner-stop mapping.** Both operations check the calling step's
opaque firing-lane identity against the connection's recorded owner lane (executor token and
normalized worker together; an absent identity or wrong worker is foreign) before any flag read,
lookahead touch, socket submission or flag mutation. `PinnedConn.observeReadiness` refuses through
the pinned error channel as a `userError` naming `PinnedConn.observeReadiness`;
`PinnedConn.readinessAsync` refuses foreign or unbound lanes as `.error (.io ...)` naming
`PinnedConn.readinessAsync`. `PinnedConn.readinessAsync` returns an already-observed snapshot
immediately (`.ok`) when `readable`, `peerHalfClosed`, `peerReset` or `closed` is set; otherwise it
delegates at most one read to `PinnedConn.recvAsync`. Data is stashed in the lookahead and reported
as readable; clean EOF marks readiness `peerHalfClosed`; a reset-class failure marks readiness
`peerReset`; an explicit local close returns `.ok` with `closed = true`. Explicit close is tracked
by a connection-private explicit-close flag set only by `PinnedConn.close` (after `Io.close`
succeeds, alongside the existing closed flag, on the owner lane); the readiness snapshot's
`closed` field and `readinessAsync`'s classification read that flag, whether the close is
observed immediately or while the delegated `recvAsync` returns `.io`/`.closed`. Owner-executor
stop or route teardown without explicit close remains `.error .closed` and does not set the
readiness `closed` field; operation-context cancellation settles `.error .cancelled`; other
`.io` failures are returned unchanged.

**Deadline-vs-already-observed lookahead.** On `recvTimeout`, `recvTimeoutAfterSubmit` and the
controlled receives `recvWith?`/`recvWithPinned`, with lookahead present and the eager gate open,
the lookahead is drained inline and settles data before any deadline timer is armed or submission
made: a deadline never beats an already-observed lookahead. On `recvTimeout` and
`recvTimeoutAfterSubmit`, when the lookahead is empty and the eager gate is open
(`eagerRecvGateOpen pc env none`), the operation also attempts one synchronous
`Io.ownerBufferedRead` take: buffered data settles `.ok (some (some bytes))` inline, repeatable
EOF marks the readiness half-close flag and settles `.ok (some none)` inline, and a declined take
runs the existing timed native seam; `schedule`/`clock.schedule` is armed only on the declined
path. A ready stop/cancel control on `recvWith?`/`recvWithPinned` still wins over lookahead
(existing first-wins). For
`recv`/`recvOnRegistered`/`recvOnDeliverRoute`/`recvTimeout`/`recvTimeoutAfterSubmit`, the lookahead
gate uses `eagerRecvGateOpen pc env none` (it does not observe the calling context's
cancellation token); machine-op/context-observing surfaces (`recvWith?`, `recvWithPinned`,
`recvAsync`) keep `ctx.cancel` in the gate.

**Composition.** `PinnedConn.readinessAsync` composes with `Submitted.start`,
`SelectArm.submitted`, `selectOwner`, `Mpsc.awaitOwner`, `Task.Join` and `StreamJobOwner` handlers on
the owning worker/lane. Losing select arms retain their results with no loss, foreign submitted
slots refuse `err:foreignSubmitted:selectOwner:...`, and a wrong-worker `StreamJobOwner` handler
refuses before socket work. There is no shared-route fallback.

## Interface boundary

```lean
namespace LeanIn.Runtime
structure PinnedConnReadiness where
  readable : Bool := false
  pendingBytes : Nat := 0
  peerHalfClosed : Bool := false
  peerReset : Bool := false
  closed : Bool := false
  writeShutdown : Bool := false
deriving BEq, Repr, Inhabited

namespace PinnedConn
  def observeReadiness (pc : PinnedConn) (size : UInt64 := 65536) :
      Pinned PinnedConnReadiness
  def readinessAsync (pc : PinnedConn) (size : UInt64 := 65536) :
      Task.EAsync LeanIn.Net.Error PinnedConnReadiness
end PinnedConn
end LeanIn.Runtime
```

Every scenario drives this boundary and existing public surfaces through the standalone linked
driver in `tests/owner-lane-readiness-contract.lean`, built and run by
`tests/owner-lane-readiness-contract.sh`. The driver uses only public operations:
`Runtime.connectPinned`, `PinnedConnReadiness`, `PinnedConn.observeReadiness`/`readinessAsync`,
`PinnedConn.recv`/`recv?`/`recvWith?`/`recvWithPinned`/`recvAsync`/`recvOnDeliverRoute`/
`recvTimeout`/`recvTimeoutAfterSubmit`/`recvOnRegistered`/`readEvent`/`state`/`shutdown`/`close`/
`sendAsync`/`route`/`awaitLeaf`/`liftIO`, `Submitted.start`/`take?`/`waiterCount`, `SelectArm.*`,
`selectOwner`, `OwnerArmRefusal`, `StreamJobOwner.*`, `StreamMailbox.Ticket.await`,
`WorkerBinding.forWorker`, `SharedWake`/`WakeRegistration`, `Mpsc`/`MpscControl`, `Task.Join`/
`Task.Async`/`Task.Cancel`/`Task.Ctx`, `Pinned.spawn`/`await`/`handle`/`awaitTask`, `HarnessClock`,
`Runtime.serveGroupCarriers`, `Runtime.Spawn.spawnCallerLane`/`spawnOn`, `Runtime.startCarriers`/
`Carriers.stop`/`Carriers.join`, `Sched.Executor` identity/stop and `Runtime.sharedPush`/
`Runtime.loopback`, plus the driver's own mutex/condvar gates and record writer. No private field,
`PinnedConnImpl`, internal helper (`ownerBufferedRead`/`readinessNow`/`awaitEagerRecv*`) or test hook
is inspected or called. OLR7's compiled-lowering subcase uses a public
`Runtime.serveGroupCarriers` handler with a compiled `async def` body awaiting public operations
through `LeanIn.Async.awaitOp push`.

## Actor, boundary and mock shape

**Actor.** A downstream Lean server-engine consumer driving public `Runtime`/`LeanIn.Net`
operations in a standalone compiled linked caller (`tests/owner-lane-readiness-contract.lean`) on
fresh metered executor(s)/owner lane, with one same-host loopback Python peer (ephemeral
`127.0.0.1` port) and application-owned `Mpsc`/`Task.Join`/fixture timer/`HarnessClock`/
`StreamMailbox`/`StreamJobOwner` actors.

**Boundary.** The public surface above plus the fixture's own peer/marker/record files and the local
loopback socket. No assertion reads a live clock or elapsed time.

**Mock shape.** Local loopback TCP peer only; deterministic marker/gate handshakes, fixture
mutex/condvar gates, `Task.Join` cells, strict `SharedWake`/`Mpsc`, `Runtime.HarnessClock` values
with explicit advances and one clock identity per carrier loop (OLR8 creates one shared
`HarnessClock` for bodyA and bodyB on the same carrier loop), same-process actors. No external
network, language model, live clock
or elapsed-time assertion. A bounded external watchdog only bounds hangs and is never a `Then`. Peer
marker polling and shell sleeps are setup handshakes only.

## Record grammar, parser and exit codes

The driver writes the baseline header `owner-lane-readiness-contract driver` and, for the selected
scenario, one record line `record:ownerlanereadiness|case=OLR<n>|<key>=<value>|...` with no stage
markers. It emits `record:ownerlanereadiness|case=OLR<n>|setupError=<ioKind>:<text>` instead when a
step raises before completion. One line, fields joined by `|` with no trailing `|`, each `<key>`
present once in the documented order, each value nonempty and free of `|` and newlines; booleans are
`yes`/`no`, `Nat` fields are decimal, byte hex is lowercase without `0x`, error/detail text is
one-line.

- **Group `R(p)`** expands in exact order to `pKind pReadable pPending pHalfClosed pReset pClosed
  pWriteShutdown`. `pKind` is `ok` for a successful `PinnedConnReadiness` or
  `error:<ioKind>`/`error:<netKind>`; on error the six snapshot fields are `no no 0 no no no`. For
  `observeReadiness` Pinned errors use `error:userError`/`error:other`; for `readinessAsync` Net
  errors use `error:connect|dns|deadline|cancelled|busy|closed|io`.
- **Group `S(p)`** expands to `pClosed pWriteShutdown pPeerClosed pPeerReset`.
- **Group `B(p)`** expands to `pHex pLen pErrKind`; `pErrKind` is `none` when the surface completed
  without error, else the `netKind`/`ioKind` text. The driver accumulates bytes across reads so
  `pHex`/`pLen` is the exact reassembled stream.
- **Refusal/detail fields** (`foreignDetail`, `wrongWorkerDetail`, etc.) are one-line text asserted
  only with `assert_contains`, never as relational operands.
- The peer writes `$tmp/peer-record` with the same `key=value|...` grammar; `peer_field` requires
  exactly one nonempty value. Peer bytes are bound to driver bytes by `check_hex_len` and exact
  hex/len equality; `pendingBytes` is asserted `> 0` and `<= peer sentLen`, never an exact split.

The shell selects lines with prefix `record:ownerlanereadiness|case=<id>|`, excluding `|setupError=`
and `|stage=`, and requires exactly one. `check_fields` applies `record_is` with the exact ordered
key list and a same-run `detector_control` parser self-control: a reordered record, repeated field,
missing field, empty value, repeated/absent/empty key lookup, non-decimal `Nat` sample or malformed
hex/hex-length predicate sample is rejected; a shape or self-control failure is setup exit `2`. A
malformed hex or length value inside a scenario record fails that scenario's own `Then` (exit `1`).

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario's `Then` and same-run controls holds |
| 1 | the selected scenario's own `Then` failed from its named fields: readiness flags/pending bounds/relations, bytes, outcome kind, refusal text/constructor, waiter/timer/continuation counts, schedule counts, malformed hex/length in a scenario record, source-anchor mismatch, or docs/pins literal or measured pin mismatch |
| 2 | a setup condition before the assertion: unknown selector, build/compile/link/run failure, missing baseline header, missing/repeated/malformed record, field missing/repeated/reordered/empty/malformed, non-decimal `Nat`, parser self-control failure, missing peer record, setup failure marker, external watchdog expiry, or a missing required tracked file in the docs/pins detector |

## Build, link and peer recipe

From the repository root, the script selects one scenario, builds the static LeanIn target and
native archives, compiles the standalone driver from stdin into a temporary directory, links it
there against the built archives, starts one Python loopback peer on an ephemeral `127.0.0.1` port
and runs the driver under an external watchdog. It tracks no executable and adds no Lake target.

```bash
build_targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core)
[ -f leanin-core/lakefile.lean ] && build_targets+=(@leanin-core/LeanInCore:static.export)
nix develop -c lake build "${build_targets[@]}"
nix develop -c lake env lean --stdin -c "$tmp/OwnerLaneReadiness.c" < tests/owner-lane-readiness-contract.lean
nix develop -c lake env leanc -o "$tmp/ownerLaneReadiness" "$tmp/OwnerLaneReadiness.c" \
  -L .lake/build/lib -L leanin-core/.lake/build/lib \
  .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export \
  .lake/build/lib/liblane_handoff_mpsc.a .lake/build/lib/liblane_handoff_spsc.a \
  leanin-core/.lake/build/lib/libsync_core.a .lake/build/lib/liblane_handoff_common.a \
  .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv
```

`LEANIN_OWNER_LANE_READINESS_BUILD_WATCHDOG` defaults to `1800` and
`LEANIN_OWNER_LANE_READINESS_WATCHDOG` to `120`; build and each driver run are `timeout`-bounded,
and a timeout is setup exit `2`, never a red or a pass. The peer fixture is a Python script in
`$tmp/peer.py` bound to `127.0.0.1:0` writing an ephemeral port file and one final peer record per
scenario, with fixed connection order, marker waits (`send_go`, `a_go`, `reset_arm`, `late_go`,
`reset2_arm`, etc.), fixed distinct payloads, send/shutdown/`SO_LINGER(1,0)` actions and reply
receipts. The script cleans the temporary directory and stops the peer on exit.

## Scenarios OLR1–OLR13

| ID | Scenario | Given / When | Then (observable) | Same-run controls |
| --- | --- | --- | --- | --- |
| **OLR1** | Immediate idle/readable observation and non-consuming snapshot | Fresh 2-worker metered executor/one loopback connection. Peer waits `send_go`, sends `OLR1-\x00\xff\x80-data`, records `sentHex`/`sentLen`/`action=send`. Driver observes idle (`R(idle)`), touches `send_go`, awaits `readinessAsync pc 64` (`R(arrive)`), calls `observeReadiness pc` twice (`R(obs1)`, `R(obs2)`), consumes the stream with `recvAsync` until the payload length (`B(recv)`), observes again (`R(final)`). | `idle` ok, all six flags false and pending `0`; `arrive` ok readable yes, `0 < Pending <= sentLen`, half/reset/closed/writeShutdown no; `obs1`/`obs2` ok readable yes, `Pending == arrive.Pending` (lookahead unchanged, no consumption), other flags no; `recv` no error with exact hex/len equal to peer; `final` idle all false/0. | Pre-send idle; affirmative readable+bytes relation; repeated observation leaves pending equal; final idle after consumption. |
| **OLR2** | Awaitable data arrival and already-observed immediate return | One connection; peer waits `send_go`, sends `OLR2-arrive`, keeps it open. Driver observes idle; touches `send_go`; awaits first `readinessAsync pc 64` counting continuations (`R(first)`, `firstCont`); submits a second `readinessAsync pc 64` with `Submitted.start` and selects `SelectArm.submitted slot readinessArm` against `SelectArm.deadline clock 0` on a fresh `HarnessClock` (`secondWinner`, `R(second)`, `secondTake` from `Submitted.take?`); consumes exact peer bytes (`B(recv)`); observes final (`R(final)`). | `idle` idle; `first` ok readable yes, `0 < Pending <= sentLen`, other flags no, `firstCont=1`; `secondWinner=ok:readiness` (not `deadline`), `second` ok readable yes, `Pending == first.Pending`; `secondTake=none`; `recv` exact peer bytes; `final` idle. | Pre-send idle; deadline arm is the negative control for immediate return; exact reassembly after two observations. |
| **OLR3** | Peer half-close after data, local write still works, repeated EOF, data-only control | Two connections. Peer c1 sends `OLR3-half-close-data`, `SHUT_WR`, records sent fields/`halfClose=1`, reads the driver reply and writes `replyHex`/`replyLen`. Peer c2 sends `OLR3-data-only` without shutdown, records `cSentHex`/`cSentLen`/`dataOnly=1`. Driver conn1 awaits `readinessAsync` (`R(first)`), consumes to EOF (`B(recv)`), observes twice (`R(half)`, `R(half2)`), calls `recvAsync` twice (`eof1`, `eof2`), sends fixed `OLR3-reply-ok` via `sendAsync` (`sendKind`); conn2 awaits `readinessAsync` (`R(cFirst)`), consumes exact payload (`B(cRecv)`), observes (`R(cPost)`). | `first` readable with `0<Pending<=sentLen`; `recv` exact peer bytes; `half` and `half2` ok `peerHalfClosed=yes`, `peerReset=no`, `closed=no`, `writeShutdown=no`, repeated pending equal; `eof1=eof`, `eof2=eof`; `sendKind=ok`, peer `replyHex`=`OLR3-reply-ok` hex and `replyLen=13`; `cFirst` readable; `cRecv` exact data-only payload; `cPost` idle including `peerHalfClosed=no`. | Distinct connections; peer `halfClose=1` vs `dataOnly=1`; repeated EOF; reply receipt. |
| **OLR4** | Reset/full-close-class peer via `SO_LINGER(1,0)` vs clean half-close control | Two connections. Reset conn: peer waits `reset_arm`, applies `SO_LINGER(1,0)` and closes, writes `reset=1`. Clean conn: peer sends `OLR4-clean-half-close`, `SHUT_WR`, writes `cleanSentHex`/`cleanSentLen`/`cleanHalfClose=1`. Driver reset conn observes initial (`R(rIdle)`), touches `reset_arm`, awaits `readinessAsync` (`R(rAwait)`), observes after (`R(rAfter)`). Clean conn awaits `readinessAsync` (`R(cAwait)`), consumes to EOF (`B(cRecv)`), observes (`R(cAfter)`). | `rIdle` idle; `rAwait` ok `peerReset=yes`, `peerHalfClosed=no`, `closed=no`, `writeShutdown=no`; `rAfter` same sticky reset; `cAwait` readable `0<Pending<=cleanSentLen`; `cRecv` exact clean bytes; `cAfter` ok `peerHalfClosed=yes`, `peerReset=no`, `closed=no`, `writeShutdown=no`; peer `reset=1` and `cleanHalfClose=1`. | Distinct reset and clean connections; clean control not misclassified reset; initial idle recorded before reset; reset sticky after `readinessAsync`; documented reset-visibility and FIN limits. |
| **OLR5** | Local write-shutdown vs explicit close vs owner-stop mapping | Four peer connections and a fresh 1-worker executor for (d). (a) c1 shutdown: `R(aPre)`; `shutdown` twice (`aShut1`, `aShut2`); `R(aPost1)`; `R(aPost2)`; touch `a_go`; `readinessAsync` (`R(aAwait)`); consume to EOF (`B(aRecv)`, `aEof`); observe (`R(aFinal)`). (b) c2 immediate close: `R(bPre)`; `close` (`bClose`); observe (`R(bObs)`); immediate `readinessAsync` stepped through a public `PinnedConn.route`/`.step` task after close (`R(bAsync)`); `shutdown` after close (`bShut`); the post-close fields are recorded through an `awaitLeaf` callback. (c) c3 close during parked `readinessAsync`: spawned child waits `closeGo` via `awaitLeaf` then closes; route body submits `readinessAsync` via `Submitted.start`, selects over `SelectArm.submitted` plus a `HarnessClock` timer whose `scheduleCancel` resolves `armedJoin` on arm, then signals `closeGo`; records `cWinner`, continuation `cCont`, `cWc`, `cPend`, `cTake`, `R(cSnap)`, then after route returns observes `R(cObs)` and records it through an `awaitLeaf` callback. (d) fresh 1-worker executor: route body steps `readinessAsync` recording `dResult`/`dCont`; after `.step` returns signals `armedGate`; external helper waits and calls `Sched.Executor.stop`. | (a) `aPre` idle; shutdowns ok; `aPost1`/`aPost2` ok `writeShutdown=yes` others no; `aAwait` ok readable with `0<Pending<=aSentLen`, `writeShutdown=yes`, closed/half/reset no; `aRecv` exact follow-up bytes, `aEof=eof`; `aFinal` ok `writeShutdown=yes`, `peerHalfClosed=yes`, closed/reset no; peer `eof1=1`, `aHalfClose=1`. (b) `bPre` idle; `bClose=ok`; `bObs` ok `closed=yes` others no; `bAsync` ok `closed=yes` immediate without blocking; `bShut=error:userError`; `closed` remains yes. (c) `cWinner=ok:readiness`, `cCont=1`, `cWc=0`, `cPend=0`, `cTake=none`, `cSnap` ok `closed=yes` others no, `cObs` ok `closed=yes`; peer `cClosed=1`. (d) `dResult=error:closed`, `dCont=1`; peer `dPeer=1`. | Owner stop and explicit close on distinct executors/connections; shutdown read-side preservation; peer EOF/replies; pre/post flags. |
| **OLR6** | Non-consuming stream preservation across direct receive surfaces and first-wins | Ten tagged connections in order (`recv`, `recvq`, `withq`, `withp`, `async`, `ev`, `part`, `stop`, `cancel`, `close`), each with a distinct fixed payload and `SHUT_WR`. Each connection awaits `readinessAsync` (`R(a<tag>)`), then consumes through its surface: `recv`, `recv?`, `recvWith?`, `recvWithPinned`, `recvAsync`, `readEvent`, `recvWith? { size := 2 }` (first chunk length recorded, then `R(partAfterFirst)` and exact reassembly), stop control (`recvWithPinned` with a set stop handle, then default-control drain), cancel control (`recvAsync` stepped under a set cancellation token, then normal drain), and close control (`close`, then `observeReadiness`, then handled `recv` attempt recording `closeRecvOutcome`). | Every `<tag>` readiness ok readable with `0<Pending<=peer sentLen`, other flags no; every `B(tag)` has no error and exact reassembled hex/len equal to its peer record; `partFirstLen=2` (and in `1..2`), `partAfterFirst` readable yes pending `>0`, `part` exact reassembly; `stopKind=error:cancelled` and `stopAfter` exact bytes; `cancelKind=error:cancelled` and `cancelAfter` exact bytes; `closeObs` ok `closed=yes`, half/reset/writeShutdown no, and `closeRecvOutcome=error`. | Per-surface exact peer bytes; partial-size bound and remainder readable; stop/cancel/close first-wins with explicit preservation controls. |
| **OLR7** | Remaining receive surfaces, deadline-vs-lookahead ordering, compiled lowering | Connections tagged `deliver`, `timeout`, `timeoutCtrl`, `timeoutSubmit`, `timeoutSubmitCtrl`, `registered`, plus compiled-lowering connections `lrWith`/`lrAsync`. Data connections send a distinct payload and `SHUT_WR`; controls stay silent. `deliver`: `readinessAsync` then `recvOnDeliverRoute` loop. `timeout`: `readinessAsync`, then `recvTimeout` loop accumulating to the peer payload length (`OLR7-timeout-data`), with a `HarnessClock` whose `schedule` counter wraps the base schedule and a far-future deadline; the loop stops once the peer payload bytes are accumulated. `timeoutCtrl`: silent control using a counting schedule that fires immediately when called. `timeoutSubmit`: `readinessAsync`, then `recvTimeoutAfterSubmit` loop accumulating to the peer payload length (`OLR7-timeoutSubmit-data`) with a counting schedule, stopping once the payload bytes are accumulated. `timeoutSubmitCtrl`: silent control with the same counting schedule. `registered`: `readinessAsync`, then `recvOnRegistered` loop counting calls and acks, recording `regCalls`, `regAckCount`, `B(registered)`, `regEof`. Compiled lowering: a compiled `async def` handler carried `PinnedConn` served through `Runtime.serveGroupCarriers` awaits `readinessAsync pc 64` via `LeanIn.Async.awaitOp push` (`R(lrWithSnap)`/`R(lrAsyncSnap)`) and two awaited `recvWith?`/`recvAsync` calls for `lrWith`/`lrAsync`, recording owner/resume tids (`lrOwnerTid`, `lrResumeTid`). | All readiness snapshots ok readable with `0<Pending<=peer sentLen`, other flags no; `B(deliver/timeout/timeoutSubmit/registered/lrWith/lrAsync)` exact peer bytes with ErrKind `none`; `timeoutScheduleCount=0` and `timeoutSubmitSchedule=0` over the payload-draining calls (lookahead and already-buffered data drained inline before deadline arming; the FIN-reaching call to an unread end of stream is excluded from the no-timer claim and may arm the timer, while the silent controls still exercise the timer path); `timeoutCtrlSchedule>=1` and `timeoutCtrlClass=none`; `timeoutSubmitCtrlSchedule=1` and `timeoutSubmitCtrlClass=none`; `regAckCount==regCalls>=2` and `regEof=eof`; `lrOwnerTid==lrResumeTid`. | Positive schedule-counter controls on silent connections; exact bytes; compiled path uses only public operations. |
| **OLR8** | `Submitted`/`selectOwner` composition, losing-arm retention, re-arm, foreign slot | Fresh 2-worker executor, strict `SharedWake`/`Mpsc`/`MpscControl`, one shared `HarnessClock` created once for the e0 carrier loop and used by both bodyA and bodyB (bodyB advances that same clock; one clock identity per carrier loop), connections cA/cB/cC. (a) submit `readinessAsync` and `Mpsc.awaitOwner`, select over both plus a timer whose `scheduleCancel` resolves `armedJoin`; record pre-winner counts (`aPreWcSock`, `aPreWcMail`, `aPrePend`, `aPreArmed`), touch `a_go`, record `aWinner`, `R(aSnap)`, continuation/post counts, consume `B(aRecv)`. (b) arm same waiters then advance the shared `HarnessClock` so timer wins; record pre counts, `bAdvanced`, `bWinner`, continuation/post counts; re-arm the readiness slot (`bRearmWinner`, `R(bRearmSnap)`, `bRearmWc`, `bRearmTake`), offer Mpsc control/data (`bOfferC`, `bOfferD`), re-arm mail slot (`bRearmMail`, `bRearmMailTake`), drain once (`bDrainC`, `bDrainD`, `bDrainCtl`, `bDrainData`), consume `B(bRecv)`. (c) from the foreign e1 owner lane select a submitted readiness slot owned by e0 (`foreignRefusal`), then owner re-arms it (`ownerRearmWinner`, `R(ownerRearmSnap)`, `ownerRearmTake`). | Pre-winner counts are positive (`a/bPreWcSock=1`, `a/bPreWcMail=1`, `a/bPrePend=1`, `a/bPreArmed=yes`); (a) `aWinner=ok:readiness`, `aSnap` ok readable `0<Pending<=aSentLen`, `aCont=1`, post waiter/timer counts 0 (`aPend=0`), `aRecv` exact peer bytes; (b) `bAdvanced=yes`, `bWinner=timer`, `bCont=1`, post counts 0 (`bPendPost=0`), `bRearmWinner=ok:readiness`, `bRearmSnap` readable, `bRearmWc=0`, `bRearmTake=none`, offers accepted, `bRearmMail=ok:mail:work`, `bRearmMailTake=none`, `bDrainC=1`, `bDrainD=1`, `bDrainCtl=101`, `bDrainData=201`, `bRecv` exact peer bytes; (c) `foreignRefusal` starts with `err:foreignSubmitted:selectOwner:` with decimal firing/owner indices, `ownerRearmWinner=ok:readiness`, `ownerRearmSnap` readable, `ownerRearmTake=none`. | Positive pre-winner readings (`bPrePend=1`); timer-win retention; exact bytes after re-arm; foreign refusal does not consume. |
| **OLR9** | `StreamJobOwner` composition and worker affinity | One connection owned on worker 0 of a fresh 2-worker executor. Connection body stores `pc`, signals `pcReady`, parks in `awaitLeaf` until `bodyRelease`. Witness `spawnOn e 0` records `ownerTid`. Wrong-worker `StreamJobOwner` bound `forWorker e 1` submits a handler that reads `Task.Async.currentOwnerLane?` and steps `readinessAsync pc 64` (`wwStart`, `wwWorker`, `wwKind`, `wwDetailHasOp`). Owner `StreamJobOwner` bound `forWorker e 0` submits a handler that touches `send_go`, awaits `readinessAsync pc 64` (`R(handlerSnap)`), records handler worker/token/tid, and signals `bodyRelease`; the connection body then consumes exact bytes and EOF (`B(bodyRecv)`, `bodyEof`, `bodyWorker`, `bodyTokenSame`, `bodyTid`). | `wwStart=ok`, `wwWorker=1`, `wwKind=error:io`, `wwDetailHasOp=yes`; `ownerStart=ok`, `ownerWorker=0`, `ownerTokenSame=yes`; `handlerWorker=0`, `handlerTokenSame=yes`, `handlerTid==ownerTid`; `handlerSnap` ok readable `0<Pending<=sentLen`; `handlerResult=ok`; `bodyRecv` exact peer bytes, `bodyEof=eof`, `bodyWorker=0`, `bodyTokenSame=yes`, `bodyTid==ownerTid`; peer `halfClose=1`. | Wrong-worker refusal before socket work; owner affinity tid/token/worker bound to loop observations; exact bytes afterward. |
| **OLR10** | Parked readiness stop/cancel/close first-wins and continuation once | Distinct connections/executors for explicit close, context cancel and owner stop. (a) child waits `closeGo` via `awaitLeaf` then closes while route body steps `readinessAsync`, recording `R(aResult)`/`aCont` in the continuation; after route returns the driver records `aResult`/`aCont` through an `awaitLeaf` callback, observes `R(aObs)`, re-arms `readinessAsync` stepped through a public `PinnedConn.route`/`.step` task (`R(aRearm)`), and records `aObs`/`aRearm` through an `awaitLeaf` callback. (b) a dedicated helper task is launched before the route body and waits `armedGate`; the route body steps `readinessAsync`, saves `ctx.cancel` into a fixture cell and signals `armedGate`; the helper reads the saved token, builds a public `Task.Task Unit` from a fresh `Join` plus that token and calls `Task.Task.cancel` twice with `Runtime.sharedPush e`; cancellation settles readiness, and its continuation records `R(bResult)`/`bCont` and completes the route; after the route returns and the helper finishes, `R(bObs)` is observed and recorded before `late_go` releases the late peer payload (`late=1`), and cancel is repeated (`bContAfter`). (c) fresh 1-worker executor route body steps `readinessAsync` (`R(cResult)`/`cCont`), external helper stops the executor, then the captured owner-lane context directly steps a re-arm (`R(cRearm)`/`cRearmCont`). | (a) `aResult` ok `closed=yes` others no, `aCont=1`, `aObs` ok `closed=yes`, `aRearm` ok `closed=yes`; (b) `bResult` `error:cancelled`, `bCont=1`, `bObs` idle all false/0, `bContAfter=1`; (c) `cResult` `error:closed`, `cCont=1`, `cRearm` `error:closed`, `cRearmCont=1`; peer `late=1`. | Distinct explicit close vs owner stop; continuation counters exactly one; repeated cancel and late data add no continuation (no lossless-cancellation claim for native reads). |
| **OLR11** | Foreign/unbound refusal for both new operations, no shared fallback | Two fresh 1-worker executors e0/e1 with connections on e0 worker 0 (`pc0`) and worker 1 (`pc1`); peer waits `owner_go` then sends `OLR11-owner-ok` on c0. e0 worker 0 records `R(pre)` and idle state. e1 worker 0 calls `observeReadiness pc0` through `Pinned.handle` (`foreignObs`, `foreignDetail`) and steps `readinessAsync pc0` under a proxy context with wrapped push counters (`foreignRead`, `foreignDetail2`, `sharedPushes`). e0 worker 1 does the same for `wrongWorkerObs`/`wrongWorkerRead` and details. An unbound `Task.Ctx.unbound` with wrapped push steps `readinessAsync pc0` (`unboundRead`, `unboundDetail`, `unboundPushes`). Then e0 worker 0 records `R(afterRefusal)`, touches `owner_go`, awaits `readinessAsync` (`R(ownerRead)`), observes `observeReadiness` (`R(ownerObs)`), consumes `B(ownerRecv)`, and records `S(ownerState)` (record field order unchanged). | Foreign/wrong-worker `observeReadiness` are `error:userError` with detail containing `PinnedConn.observeReadiness`; `readinessAsync` refusals are `error:io` with detail containing `PinnedConn.readinessAsync`; `unboundRead=error:io` with detail containing `PinnedConn.readinessAsync`; `sharedPushes=0`, `unboundPushes=0`; `pre` and `afterRefusal` idle all false/0; `ownerObs` and `ownerRead` ok readable `0<Pending<=sentLen` other flags no; `ownerRecv` exact peer bytes; `ownerState` all false. | Owner-lane success beside each refusal; refusal consumes nothing (exact owner bytes); foreign and unbound refusal share no fallback pushes. |
| **OLR12** | `readEvent`/`state` sticky flags stay readEvent-only; `readEvent` unchanged | Four peer connections. Half-close conn: `readinessAsync` (`R(hFirst)`), `S(hState1)`, consume via `recvAsync` (`B(hRecv)`), `readinessAsync` to surface EOF (`R(hHalf)`), `S(hState2)`, `readEvent` twice (`hEv`, `hEv2`), `S(hState3)`. Reset conn: touch `reset_arm`, `readinessAsync` (`R(rReset)`), `S(rState1)`, `observeReadiness` (`R(rAfter)`). Event conn: `readEvent` (`eEv1` plus hex/len/errKind), second `readEvent` (`eEv2`), `S(eState)`. Second reset conn: touch `reset2_arm`, `readEvent` (`rEv`), `S(rState2)`. | `hFirst` readable others no; `hState1` all false; `hRecv` exact peer bytes; `hHalf` ok `peerHalfClosed=yes`, reset/closed/writeShutdown no; `hState2` `peerClosed=no`, `peerReset=no`; `hEv=hEv2=ok:peerClose`; `hState3` `peerClosed=yes`, `peerReset=no`; `rReset` ok `peerReset=yes`, half/closed/writeShutdown no; `rState1` `peerReset=no`; `rAfter` ok sticky `peerReset=yes`; `eEv1=ok:readable` with exact peer bytes, `eEv2=ok:peerClose`, `eState` `peerClosed=yes`, `peerReset=no`; `rEv=ok:peerReset`, `rState2` `peerReset=yes`, `peerClosed=no`; peer `reset=1`, `reset2=1`, `halfClose=1`. | Separate readiness and readEvent reset connections; half-close control; both-direction readEvent detection. |
| **OLR13** | No-blocking/no-pool inline ordering, source anchors, docs/pins detector | Runtime: idle connection body spawns a queued `Pinned` child that increments a counter once, calls `observeReadiness` twice recording `obsBefore` and `obsAfter` immediately (before awaiting child), records `R(obsSnap)`, then awaits the child and records `obsAfterAwait`. Shell: source-region anchors over `LeanIn/Runtime/Net.lean`; pure-text docs/pins detector over the repository; detector self-controls; owned-pin selector runs; selector control. | Runtime: `obsBefore=0`, `obsAfter=0` (observation did not park or yield to the queued child), `obsAfterAwait=1` (queued child is live), `obsSnap` idle all false/0. Source anchors and docs/pins checks below hold. | Selector control: unknown selector exits `2` and usage names `OLR1`–`OLR13`; source/detector affirmative controls; descriptor self-control mutations each fail as specified. |

### Exact field orders

- **OLR1:** `exit | R(idle) | R(arrive) | R(obs1) | R(obs2) | B(recv) | R(final)`.
- **OLR2:** `exit | R(idle) | R(first) | firstCont | secondWinner | R(second) | secondTake | B(recv) | R(final)`.
- **OLR3:** `exit | R(first) | B(recv) | R(half) | R(half2) | eof1 | eof2 | sendKind | R(cFirst) | B(cRecv) | R(cPost)`.
- **OLR4:** `exit | R(rIdle) | R(rAwait) | R(rAfter) | R(cAwait) | B(cRecv) | R(cAfter)`.
- **OLR5:** `exit | R(aPre) | aShut1 | aShut2 | R(aPost1) | R(aPost2) | R(aAwait) | B(aRecv) | aEof | R(aFinal) | R(bPre) | bClose | R(bObs) | R(bAsync) | bShut | cWinner | cCont | cWc | cPend | cTake | R(cSnap) | R(cObs) | R(dResult) | dCont`.
- **OLR6:** `exit | R(aRecv) | B(recv) | R(aRecvq) | B(recvq) | R(aWithq) | B(withq) | R(aWithp) | B(withp) | R(aAsync) | B(async) | R(aEv) | B(ev) | R(aPart) | partFirstLen | R(partAfterFirst) | B(part) | R(aStop) | stopKind | B(stopAfter) | R(aCancel) | cancelKind | B(cancelAfter) | R(aClose) | R(closeObs) | closeRecvOutcome`.
- **OLR7:** `exit | R(aDeliver) | B(deliver) | R(aTimeout) | timeoutScheduleCount | B(timeout) | timeoutCtrlSchedule | timeoutCtrlClass | R(aTimeoutSubmit) | timeoutSubmitSchedule | B(timeoutSubmit) | timeoutSubmitCtrlSchedule | timeoutSubmitCtrlClass | R(aRegistered) | regCalls | regAckCount | regEof | B(registered) | R(lrWithSnap) | B(lrWith) | R(lrAsyncSnap) | B(lrAsync) | lrOwnerTid | lrResumeTid`.
- **OLR8:** `exit | aPreWcSock | aPreWcMail | aPrePend | aPreArmed | aWinner | R(aSnap) | aCont | aWcSock | aWcMail | aPend | B(aRecv) | bPreWcSock | bPreWcMail | bPrePend | bPreArmed | bAdvanced | bWinner | bCont | bPendPost | bWcSockPost | bWcMailPost | bRearmWinner | R(bRearmSnap) | bRearmWc | bRearmTake | bOfferC | bOfferD | bRearmMail | bRearmMailTake | bDrainC | bDrainD | bDrainCtl | bDrainData | B(bRecv) | foreignRefusal | ownerRearmWinner | R(ownerRearmSnap) | ownerRearmTake`.
- **OLR9:** `exit | wwStart | wwWorker | wwKind | wwDetailHasOp | ownerStart | ownerWorker | ownerTokenSame | ownerTid | handlerWorker | handlerTokenSame | handlerTid | R(handlerSnap) | handlerResult | B(bodyRecv) | bodyEof | bodyWorker | bodyTokenSame | bodyTid`.
- **OLR10:** `exit | R(aResult) | aCont | R(aObs) | R(aRearm) | R(bResult) | bCont | R(bObs) | bContAfter | R(cResult) | cCont | R(cRearm) | cRearmCont`.
- **OLR11:** `exit | foreignObs | foreignDetail | foreignRead | foreignDetail2 | sharedPushes | wrongWorkerObs | wrongWorkerDetail | wrongWorkerRead | wrongWorkerDetail2 | unboundRead | unboundDetail | unboundPushes | R(pre) | R(afterRefusal) | R(ownerObs) | R(ownerRead) | B(ownerRecv) | S(ownerState)`.
- **OLR12:** `exit | R(hFirst) | S(hState1) | B(hRecv) | R(hHalf) | S(hState2) | hEv | hEv2 | S(hState3) | R(rReset) | S(rState1) | R(rAfter) | eEv1 | eEv1Hex | eEv1Len | eEv1ErrKind | eEv2 | S(eState) | rEv | S(rState2)`.
- **OLR13:** `exit | obsBefore | obsAfter | obsAfterAwait | R(obsSnap)`.

### OLR13 source anchors

`LeanIn/Runtime/Net.lean` is split into deterministic text regions from a start regex to the next
region marker; each absence detector has a same-run affirmative control on the same region. A
missing anchor fails OLR13's own `Then` (exit `1`); a missing source file is setup exit `2`.

- Region `observeReadiness` (`^def observeReadiness \(` to the next `^/--` or `^def `): contains
  `PinnedConn.requireOwner pc "PinnedConn.observeReadiness"` and `readinessNow pc env size`, with
  affirmative control `requireOwner`; contains none of `BlockingPool`, `IO.sleep`, `Std.Mutex`,
  `Std.Condvar`, `Task.Join`, `Task.Cancel`.
- Region `readinessNow` (`^private def readinessNow` to the next `^/--` or `^private def `):
  contains `Io.ownerBufferedRead`, `stashLookahead` and `markFlag`, with affirmative control
  `ownerBufferedRead`; contains none of `BlockingPool`, `IO.sleep`, `Std.Mutex`, `Std.Condvar`,
  `Task.Join`, `Task.Cancel`.
- Region `recv` (`^def recv \(` to the next `^/--` or `^def `): contains
  `if ← eagerRecvGateOpen pc env none then` and `takeLookahead pc size`, with affirmative control
  `eagerRecvGateOpen`, and contains no `eagerRecvGateOpen pc env (some`.
- Region `recvOnRegistered` (`^def recvOnRegistered` to the next `^/--` or `^def `): contains
  `if ← eagerRecvGateOpen pc env none then` and `takeLookahead pc size`, with affirmative control
  `eagerRecvGateOpen`, and contains no `eagerRecvGateOpen pc env (some`.
- Region `readEvent` (`^def readEvent` to the next `^/--` or `^def `): contains `PinnedConn.readEvent`
  with its existing inline owner guard (`laneRefusal "PinnedConn.readEvent"` / `laneOwns (some lane)`)
  as affirmative control, and no `readinessHalfClosedFlag` or `readinessResetFlag`.
- Region `state` (`^def state \(` to the next `^/--` or `^def `): contains `PinnedConn.state` with
  affirmative control `requireOwner` (the existing `PinnedConn.requireOwner` owner guard), and no
  `readinessHalfClosedFlag` or `readinessResetFlag`.

### OLR13 docs/pins detector

The shell runs a pure-text detector over the repository root (no Lean build), with required tracked
files `docs/interface.md`, `docs/pinned-conn.md`, `docs/async-guide.md`,
`docs/design/06-io-and-timers.md`, `docs/design/13-runtime-contract.md`, `docs/decisions.md`,
`AGENTS.md`, `README.md`, `tests/pinned-owner-lane-contract.sh`,
`tests/pinned-owner-lane-contract.md`, `LeanIn/Runtime/Net.lean` and
`tests/lock-executor-hotpath-contract.sh`; a missing required file is setup exit `2`, a missing
literal or failed rule is `Then` exit `1`.

1. `docs/interface.md`: the two new exact row lines are present:
   ```text
   | `LeanIn.Runtime.PinnedConn.observeReadiness` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
   | `LeanIn.Runtime.PinnedConn.readinessAsync` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
   ```
   with the existing exact row line
   ```text
   | `LeanIn.Runtime.PinnedConn.readEvent` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
   ```
   as affirmative control; literal `**Owner-lane non-consuming readiness.**`; and narrative fragments `PinnedConnReadiness`, `observeReadiness`, `readinessAsync`, `pendingBytes`, `no blocking-pool thread, timer, mutex or condition variable`, `kept separate from the PinnedConn.readEvent sticky peer flags`, `explicit close reports an .ok snapshot with closed=true while owner stop remains .error .closed`, `reset classification matches the libuv ECONNRESET/connection-reset message text`, `already-observed lookahead is drained inline before any deadline timer is armed`.
2. `docs/pinned-conn.md`: heading `## The owner-lane non-consuming readiness observation`; field
   literals `readable`, `pendingBytes`, `peerHalfClosed`, `peerReset`, `closed`, `writeShutdown`;
   limit literals `lower bound`, `no blocking-pool thread, timer, mutex or condition variable`,
   `readEvent`, `separate`, `.ok`, `owner stop`, `.error .closed`, `ECONNRESET`, `message text`,
   `lookahead`, `before`, `timer`, `lossless`, `promise`.
3. `docs/async-guide.md`: heading `**Non-consuming readiness observation.**`; literals `selectOwner`,
   `Submitted`, `StreamJobOwner`, `no blocking pool`, `readinessAsync`, `PinnedConnReadiness`.
4. `docs/design/06-io-and-timers.md`: literals `**Owner-lane readiness observation.**`,
   `no new native readiness seam`, `lookahead`. `docs/design/13-runtime-contract.md`: literals
   `PinnedConn.observeReadiness`, `PinnedConn.readinessAsync`, `no new Awaitable instance`.
5. `docs/decisions.md`: literals `(issue #317)`, `PinnedConnReadiness`, and affirmative control
   `D42 is this register's last entry`; no heading matching `^###? D4[3-9]` is present.
6. `AGENTS.md`: the literal line
   ```text
   The owner-lane readiness contract is `tests/owner-lane-readiness-contract.md` with `tests/owner-lane-readiness-contract.sh`
   ```
   is present, plus literals `OLR1` and `OLR13`. `README.md`: literal `tests/owner-lane-readiness-contract.sh OLR1`,
   and every line carrying it contains none of `L293`, `serveRehomed`, `Spawn.spawnOn`,
   `chosen-worker`.
7. Measured OWN11 pin: with `n=$(wc -l < LeanIn/Runtime/Net.lean)`,
   `tests/pinned-owner-lane-contract.sh` must carry the exact TSV row
   `netLineCount<TAB>LeanIn/Runtime/Net.lean<TAB>linecount<TAB>$n`; its line-count self-control lines
   must use the same `n`/`n-1` (or shell `$n`/`$((n` variables) and carry no stale line-count
   literal; `tests/pinned-owner-lane-contract.md`'s OWN11 line-count narrative/control must state
   the same measured `n`.
8. `tests/lock-executor-hotpath-contract.sh` scope allowlist must contain
   `scope_allow[tests/owner-lane-readiness-contract.md]=1`,
   `scope_allow[tests/owner-lane-readiness-contract.sh]=1`,
   `scope_allow[tests/owner-lane-readiness-contract.lean]=1`,
   `scope_allow[tests/pinned-owner-lane-contract.md]=1` and
   `scope_allow[tests/pinned-owner-lane-contract.sh]=1`, with the existing
   `scope_allow[tests/proxy-owner-readiness-contract.md]=1` as affirmative control (missing control
   is setup exit `2`).
9. Owned pin selectors run pure-text and must exit `0`:
   `tests/compiled-item-guard-contract.sh CIG4`, `tests/direct-machine-fast-path-contract.sh DM6`,
   `tests/machine-direct-connection-contract.sh MD7`,
   `tests/chosen-worker-placement-contract.sh CW7`, `tests/rehomed-serve-contract.sh RR8`,
   `tests/dogfood-census-contract.sh DC1`, `tests/pinned-owner-lane-contract.sh OWN11`.
10. Detector self-controls build a canonical synthetic fixture under `$tmp` that passes the whole
    detector, then verify each mutation fails: a missing new interface row, an interface class
    change, a missing D42 sentence, an injected `D43` heading, an off-by-one OWN11 line count, and
    a missing allowlist path each return `1`; a missing required tracked file returns `2`. The
    detector setup returns `2` if the required existing readEvent control row or proxy allowlist
    control path is absent. The failure exit is setup exit `2` if the self-control itself fails.

## Shared base observation (Reachability: `new surface`)

The nominated base is `ed7cc1ee598508c60358b662ebe120fd9ebfa516`. All scenarios OLR1–OLR13 classify
as `new surface` at that revision: the intended external boundary (`PinnedConnReadiness`,
`PinnedConn.observeReadiness`, `PinnedConn.readinessAsync` and the new contract paths) is genuinely
absent under any name. No pre-fix assertion red, staged cut, reconstructed baseline or waiver is
manufactured; the approved contract is pinned green on final bytes. Base observation extracts a
fresh scratch directory outside the repository and removes it after observation:

```bash
base=$(mktemp -d)
git -C <repository-root> archive \
  ed7cc1ee598508c60358b662ebe120fd9ebfa516 | tar -x -C "$base"
cd "$base"
nix develop -c lake build LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc \
  lane_handoff_spsc sync_core
nix develop -c lake build LeanIn:shared
```

Both builds exit `0`. The base copy carries two separately named roles on the same detectors:

- **Absence evidence (compile probe, role 1).** A probe importing `LeanIn.Runtime.Net` and
  `LeanIn.Runtime.VM` from the base checkout and run with the base shared loader
  (`nix develop -c lake env lean --load-dynlib=.lake/build/lib/libleanin_LeanIn.so --stdin < "$base/absence.lean"`)
  `#check`s `LeanIn.Runtime.PinnedConnReadiness`, `LeanIn.Runtime.PinnedConn.observeReadiness` and
  `LeanIn.Runtime.PinnedConn.readinessAsync`. It exits `1` with
  `error(lean.unknownIdentifier): Unknown identifier` for `PinnedConnReadiness` and
  `error(lean.unknownIdentifier): Unknown constant` for `PinnedConn.observeReadiness` and
  `PinnedConn.readinessAsync`.
- **Absence evidence (declaration search, role 1).** Over base `LeanIn/Runtime/Net.lean`, `grep -n -F`
  for each of `PinnedConnReadiness`, `PinnedConn.observeReadiness` and
  `PinnedConn.readinessAsync` exits `1` with no lines; `ls tests/owner-lane-readiness-contract.*`
  exits `2`.
- **Detector-validity control (same compile probe and import path, role 2).** The same base copy,
  import path and shared loader `#check` existing declarations
  `LeanIn.Runtime.PinnedConn.recvAsync`, `LeanIn.Runtime.PinnedConn.readEvent`,
  `LeanIn.Runtime.PinnedConn.state`, `LeanIn.Runtime.PinnedConn.recv`,
  `LeanIn.Runtime.PinnedConn.shutdown`, `LeanIn.Runtime.PinnedConn.close`,
  `LeanIn.Runtime.selectOwner`, `LeanIn.Runtime.Submitted.start`,
  `LeanIn.Runtime.SelectArm.submitted`, `LeanIn.Runtime.StreamJobOwner.start`,
  `LeanIn.Runtime.LaneHandoff.Mpsc.awaitOwner` and `LeanIn.Task.Join.new`, exiting `0` with the
  signatures printed. This control is not evidence for the absence role.
- **Detector-validity control (same declaration search, role 2).** The same literal search over base
  `LeanIn/Runtime/Net.lean` and `LeanIn/Runtime/VM.lean` finds those existing declarations
  (`def recvAsync`, `def readEvent`, `def state`, `def close (pc : PinnedConn)`,
  `inductive SelectArm`, `def selectOwner`, `def start`, `def awaitOwner`, and `def new` in
  `LeanIn/Task/Join.lean`/`Task/Basic.lean`) with nonempty anchored hits. This control is not
  evidence for the absence role.
- **Equivalent-exposure check.** No base public boundary exposes the outcome under another name:
  `PinnedConn.recvAsync` consumes bytes and returns `Option ByteArray` with clean EOF as `none` and
  reset/errors as `.io` text, with no typed half-close/reset distinction and no non-consuming
  observation; `PinnedConn.readEvent` consumes bytes (one read), collapses clean EOF to `.peerClose`
  (bytes as `.readable`), and its `PinnedConnState` sticky flags are `readEvent`-only;
  `PinnedConn.state` only reports those flags; `PinnedConn.shutdown`/`close` expose only
  write-shutdown/close flags; no peek/observe/readiness operation exists;
  `selectOwner`/`Submitted`/`StreamJobOwner` are wait-any/job surfaces, not socket readiness. A
  consumer could manually hold bytes after a receive, but no non-consuming observation boundary
  exists. The new boundary is therefore `new surface`.
- **OLR13 docs/pins base evidence.** At the base, the two new `docs/interface.md` rows, the new
  narrative anchors/headings and the new contract files are absent (`grep -n -F` each exits `1`;
  `ls tests/owner-lane-readiness-contract.*` exits `2`). Same-run affirmative controls on the same
  text detector find the existing `LeanIn.Runtime.PinnedConn.readEvent` row and
  `D42 is this register's last entry`. At the base the existing pure-text owned pins
  CIG4/DM6/MD7/CW7/RR8/DC1 exit `0`, while OWN11 exits `1` from a pre-existing line-count drift
  (its pinned `9613` predates `60819ca6`, which grew base `LeanIn/Runtime/Net.lean` to `9641`
  lines); the new-surface absence evidence and controls are unchanged. OLR13's required-new-row and
  pin assertions fail at their own `Then` on unfixed docs and are recorded green on the final
  docs/pins bytes.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR1
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR2
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR3
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR4
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR5
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR6
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR7
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR8
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR9
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR10
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR11
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR12
nix develop -c bash tests/owner-lane-readiness-contract.sh OLR13
```

The selector names the scenario; no argument or an unknown selector is setup exit `2` with usage
naming `OLR1|OLR2|...|OLR13`.
