# Withdrawable swept receive contract

`Runtime.Io.recvStallWithdrawable` is the public swept-stall read seam on a connection whose owner is a carrier loop. A normal read completion resumes once with the data (a short read is still data), a clean end of stream resumes once with `none` inside the result, a sweep expiry resumes once with the outer `none`, and the returned withdrawal action is idempotent, never resumes, erases exactly that registration's stall slot and ticket, and leaves a separate slot or later read unaffected. A public refusal resumes once with an error carrying a non-empty detail and returns an inert withdrawal action.

The actor is a public Lean caller running in a temporary executable compiled by the shell fixture, using only public `LeanIn.Runtime` operations. The boundary is the public `LeanIn.Runtime.Io.recvStallWithdrawable (c : Conn) (d : Std.Time.Millisecond.Offset) (size : UInt64) (resume : Option (Except IO.Error (Option ByteArray)) -> IO Unit) : IO (IO Unit)` over a real local loopback TCP connection on a carrier loop, with the stall slot swept by the carrier loop under a `Runtime.HarnessClock` installed on that loop's wheel and the returned `IO Unit` action invoked at the public boundary. No private field, internal table or test-only hook is reached.

**Mock/fake shape.** An in-process loopback peer (`tests/pinned-recv/PR-a-peer.c`) listens on `127.0.0.1` with an ephemeral port and accepts connections on a dedicated thread; the caller writes a fixed payload, shuts down the write side for a clean EOF, or remains silent. A real `Runtime.HarnessClock` is installed on the carrier loop's own wheel through `HarnessClock.clock` and `Clock.schedule`, so a wheel advance is deterministic and no live clock is read. Synchronization uses explicit completion cells, harness markers and wheel advances, not elapsed sleeps. A watchdog only bounds a hang and is never the `Then`.

## Record

The caller prints one structured line; the shell rejects a missing, repeated, extra or malformed record or field, and every comparison binds a named field.

```
record:pinnedRecv|case=PR-a|dataCount=<n>|dataClass=<data|eof|error|none>|dataHex=<hex>|dataLen=<n>|dataSize=<n>|eofCount=<n>|eofClass=<...>|sweepCount=<n>|sweepClass=<...>|sweepAfterAdvanceCount=<n>|sweepAfterLateCount=<n>|withdrawImmediateCount=<n>|withdrawRepeatCount=<n>|withdrawSweepCount=<n>|withdrawLateCount=<n>|withdrawLaterSweepCount=<n>|slotACount=<n>|slotAAfterFirstAdvance=<n>|slotBAfterFirstAdvance=<n>|slotBCount=<n>|slotBClass=<...>|slotALater=<n>|refusalRoute=<retired-loop>|refusalCount=<n>|refusalClass=<...>|refusalDetailLen=<n>|refusalRepeatCount=<n>|done=1
```

Numeric fields are decimal; `dataHex` is lower-case hexadecimal of the bytes the read callback received and is paired with `dataLen`; `dataSize` is the requested size passed to the read. `resume` is recorded once per call with its classification (`none` for outer `none`, `data` for `some (some bytes)`, `eof` for `some none`, `error` for `some (.error e)`); the first call's classification and payload are kept while the count accumulates.

## PR-a — swept stall read, withdrawal and refusal on an owner carrier loop

**Actor.** A public Lean caller in a temporary executable compiled from the shell fixture, using only public `LeanIn.Runtime` operations.

**Boundary.** Public `Runtime.Io.recvStallWithdrawable` on a `Conn` opened by `Runtime.Io.connect` from a carrier loop established with `Runtime.withCarrierLoop`, with a `Runtime.HarnessClock` installed on that loop's wheel. A second connection's read and a second read on the same connection provide the same-run slot controls.

**Given.** One fresh carrier loop, one in-process loopback listener/peer, one harness clock installed on the loop's wheel, and fresh connections whose owner is the loop. Each episode has its own resume record cell.

**When.** In separate synchronized episodes the caller invokes `Runtime.Io.recvStallWithdrawable`:

1. The peer sends a short payload (fewer bytes than the requested `size`) before expiry.
2. The peer sends a clean write-side EOF.
3. The peer stays silent and the harness wheel is advanced to the stall deadline; later a wheel advance and a late peer payload are applied.
4. A parked read is withdrawn; the returned withdrawal action is called twice; the wheel is advanced to the deadline and later a late peer payload arrives; another advance follows.
5. Two reads are parked on one connection at 10 ms (A, withdrawn) and 20 ms (B, kept); the wheel is advanced to 10 ms and then to 20 ms.
6. A connection created on a fresh loop is retained after that loop is shut down and retired, and the public receive is invoked on the retained connection.

**Then.**

1. The data read resumes exactly once with `data` and the peer's exact short payload (`dataLen < dataSize`); the EOF read resumes exactly once with `eof`.
2. The swept read resumes exactly once with `none`; a later wheel advance and a late native completion each leave the count at one.
3. The withdrawal action invoked twice resumes nothing; advancing the wheel to the deadline and a late native completion both leave the withdraw resume count at zero; the withdrawn 10 ms slot does not stop the separate 20 ms slot from sweeping once with `none`, and the withdrawn slot remains silent across that sweep. The later wheel sweep after the late payload also leaves the withdraw count unchanged.
4. The retired-loop refusal resumes exactly once with `error` and a non-empty detail; calling its returned withdrawal action twice leaves the count at one.
5. The same record's affirmative fields (the present short data completion, the present EOF, the present swept expiry and the present 20 ms slot sweep) are checked before the absence fields (all withdraw counts zero), so an inert detector cannot pass.

**Why.** A swept read that can be withdrawn must make its exact slot and ticket inert without disturbing a sibling or later read, must report expiry as the inner `none` rather than data or an error, and must refuse a retired loop through the same public result channel without leaving a live registration behind.

**Reachability / Base observation — new surface.** At the nominated pre-slice base `49ebd33477b703bfaa97b43cea1ac25f2f06feb8`, the intended boundary is absent under any name. The base observation has two separately named roles on the same public-import/compile probe and the same exact-name search detector, plus an equivalent-exposure check:

- *Absence evidence.* The exact-name search over `LeanIn/` finds zero occurrences of `recvStallWithdrawable` (grep exit 1), and the elaboration probe importing `LeanIn.Runtime.Io` and naming `LeanIn.Runtime.Io.recvStallWithdrawable` fails with `error(lean.unknownIdentifier): Unknown identifier 'LeanIn.Runtime.Io.recvStallWithdrawable'` (exit 1). See `tests/pinned-recv/PR-a-base-probe.lean`.
- *Detector-validity control.* On the same base revision, the same search finds `LeanIn.Runtime.Io.recvTimeoutWithdrawable` and `LeanIn.Runtime.Io.recvStallRaw`, and the same elaboration probe naming those two resolves both signatures (exit 0): `recvTimeoutWithdrawable` returns `IO (IO Unit)` with a `scheduleCancel` argument, and `recvStallRaw` returns `IO Unit`. See `tests/pinned-recv/PR-a-base-control.lean`.
- *Equivalent exposure check.* At base, `recvStallRaw` has no returned withdrawal action (`IO Unit`); `recvWithdrawable` and `recvTimeoutWithdrawable` return withdrawal actions for plain and scheduled reads but carry no swept stall slot (`recvTimeoutWithdrawable` takes an external `scheduleCancel` and `recvWithdrawable` has no deadline). No public declaration under `LeanIn/Runtime` combines a swept stall bound with an idempotent withdrawal action.

The intended boundary is established at the S1 change.

## S2 scenarios PR-b through PR-f

The S2 scenarios exercise the public machine-awaitable receive surface on `LeanIn.Runtime.PinnedConn`: the per-call control record `PinnedRecvControls` (`size`, `deadline`, `stop`) and `PinnedConn.recvWith? (pc : PinnedConn) (clock : Clock) (controls : PinnedRecvControls := {}) : Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))`. Each scenario prints one `record:pinnedRecv|case=<id>|...|done=1` line; the shell rejects a missing, repeated, extra or malformed record or field, validates every numeric field, checks affirmative controls before absence assertions, and binds every comparison to a named field. Numeric fields are decimal; `*Hex` fields are lower-case hexadecimal paired with their `*Len` field; `*Class` is `data` (`some (some bytes)`), `eof` (`some none`), `none` (outer `none`), or `error` with its typed `*ErrKind` constructor (`cancelled`, `closed`, `deadline`, `io`, ...). All S2 scenarios use an in-process local loopback TCP fixture (`tests/pinned-recv/PR-bf-peer.c`) on `127.0.0.1` only, explicit condition-variable completion events, and real `Runtime.HarnessClock` values; no live clock, external network, private field, internal table or test-only hook is reached. A watchdog only bounds a hang and is never the `Then`.

### Common S2 base observation — new surface at `94604e0`

The nominated pre-S2 base is the S1 commit `94604e0` (`94604e0f4e917640f3ebd6f068e0930affeb6180`). In an isolated throwaway archive copy of that revision the public-import/elaboration probe and the exact-name search detector establish both roles, with the equivalent-exposure check beside them:

- *Absence evidence.* The exact-name search over `LeanIn/` finds zero occurrences of `PinnedRecvControls` and zero occurrences of `PinnedConn.recvWith?` (grep exit 1 for each), and the elaboration probe importing `LeanIn.Runtime.Net` and naming `LeanIn.Runtime.PinnedRecvControls` and `LeanIn.Runtime.PinnedConn.recvWith?` (`tests/pinned-recv/PR-bf-base-probe.lean`) fails with `error(lean.unknownIdentifier): Unknown identifier 'LeanIn.Runtime.PinnedRecvControls'` and `Unknown constant 'LeanIn.Runtime.PinnedConn.recvWith?'` (exit 1). The only `recvWith` names in `LeanIn/` at base are `Io.recvWithdrawable`.
- *Detector-validity control.* On the same base revision, the same search finds `PinnedConn.recv?` (10 matches), `PinnedConn.recvTimeout` (4) and `PinnedConn.recvTimeoutAfterSubmit` (1), and the same public import/compile probe naming those three (`tests/pinned-recv/PR-bf-base-control.lean`) resolves all three signatures and exits `0`: each returns `Pinned (Option (Option ByteArray))`. This control is on the same detector the absence evidence used and carries the separate control role; it does not itself establish absence.
- *Equivalent exposure check.* At base, `PinnedConn.recv?`, `PinnedConn.recvTimeout` and `PinnedConn.recvTimeoutAfterSubmit` are `Pinned`-monad operations (not machine-awaitable `Task.EAsync`) and expose no per-call caller stop plus per-call deadline control: `recv?` races owner close rather than a caller `Task.Task Unit`, `recvTimeout` has no caller stop, and `recvTimeoutAfterSubmit` has no caller stop. No public `PinnedConn` declaration returns `Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))` with per-call deadline and stop controls. The intended boundary is established at S2 and is pinned green on the S2 bytes with no reconstructed cut or waiver.

### PR-b — machine-op data, short read, clean EOF and typed transport failure through compiled pinned-body await

**Actor.** A public Lean caller in the temporary `PR-bf-caller` executable, running a compiled pinned-body machine whose carried connection parameter is `PinnedConn` on a carrier loop, served through the public `Runtime.serveGroupCarriers` route with one local loopback client peer on `127.0.0.1` only.

**Boundary.** Public `PinnedConn.recvWith?` awaited inside the compiled pinned body as `await (LeanIn.Async.awaitOp push (PinnedConn.recvWith? pc clock controls))`, lowered through `PinnedConnRoute.awaitOp` on the connection owner lane, inside `(PinnedConn.route pc).run`.

**Given.** One fresh carrier loop/executor and owner-lane connection with a real `Runtime.HarnessClock`; one local loopback peer with synchronized episodes; records of the handler's owner thread identity (`ownerTid`), the executor worker-0 carrier identity (`metric0Tid`), and each resumed continuation's thread identity.

**When.** In separate synchronized episodes the peer (1) sends a short payload (`prb-short`, 9 bytes) for a requested size of 64, (2) shuts down its write side for a clean EOF, and (3) aborts the connection with no data in flight (`SO_LINGER` reset). Each episode counts every continuation call and records its result; episode 1 also sends late data after completion.

**Then.** Episode 1 completes once as `.ok (some (some bytes))` with the peer's exact payload and `len < size` (no hidden retry or accumulation); episode 2 completes once as `.ok (some none)`; episode 3 completes once as `.error (.io detail)` with a non-empty carrier description (`errKind = io`, `errDetailLen > 0`). The resumed continuation's thread identity equals the connection owner lane's recorded identity (`resumeTidN = ownerTid = metric0Tid`) in every episode, and each continuation count is one after the late peer data. The affirmative data and EOF fields are checked before the duplicate-result assertions.

**Reachability / Base observation.** `new surface` at `94604e0`: the common S2 absence evidence (`PR-bf-base-probe.lean` failing unknown identifier for `PinnedRecvControls`/`PinnedConn.recvWith?`, zero exact-name grep hits), detector-validity control on existing `PinnedConn.recv?`/`recvTimeout`/`recvTimeoutAfterSubmit` (`PR-bf-base-control.lean`, exit 0), and equivalent-exposure check above.

**Mock/fake shape.** Real local loopback TCP peer and harness clock; explicit condition-variable readiness/completion cells; no live clock or non-loopback address. A watchdog only bounds a hang.

### PR-c — per-call deadline: swept and scheduled branches identical, and no-deadline arms no timer

**Actor.** A public Lean caller in the temporary `PR-bf-caller` executable on an owner carrier-loop connection, exercising `PinnedConn.recvWith?` through its public machine-op/monadic boundary with both the swept and scheduled clock branches.

**Boundary.** Public `PinnedConn.recvWith? pc clock controls` with `controls.deadline = some d` and `controls.stop = none`, plus a separate `deadline = none` episode, over local loopback connections on fresh owner carrier-loop routes. For the swept branch the supplied clock has `swept = true` and the read uses the carrier loop's swept stall slot under a `Runtime.HarnessClock` installed on the loop wheel; for the scheduled branch `swept = false` and the read uses `Io.recvTimeoutWithdrawable` with `clock.scheduleCancel` on the harness clock.

**Given.** Fresh loop/connection and harness clock for each branch with no live clock; a scripted loopback peer; `HarnessClock.pending` and settlement counts captured before and after completion; a fresh clock/loop reserved for the `deadline = none` timer-absence control.

**When.** For each branch, in separate synchronized connections the peer drives (1) data before expiry, (2) clean EOF before expiry, and (3) silence until the harness wheel/timer reaches `d`; after the stall episode the peer sends late data and the harness is advanced again over a marker. The `deadline = none` arm completes one data read and records pending while parked and after completion.

**Then.** The swept and scheduled branches produce identical observable classifications and settlement counts for data (`some (some bytes)`), EOF (`some none`) and stall expiry (outer `none`, once); stall expiry is never `.deadline`, and a later advance and late payload leave the count at one. Every branch returns `HarnessClock.pending` to `0` after completion (the losing timer/stall marker is retired). With `deadline = none` the pending count is `0` while parked and after completion; the same-run affirmative control shows the pending detector non-zero while the scheduled deadline is armed (`scDataPendArmed > 0`, `scStallPendArmed > 0`). No branch leaves an accepted read or cell unsettled.

**Reachability / Base observation.** `new surface` at `94604e0`: common S2 absence evidence, detector-validity control, and equivalent-exposure check above; the existing `Io.recvTimeoutWithdrawable`/`Io.recvStallWithdrawable` seams are the same-run controls for the branch behavior, not the absence evidence.

**Mock/fake shape.** Local loopback peer plus real `Runtime.HarnessClock` values with `swept := true` and `swept := false`; deterministic wheel/timer advance and explicit completion barriers; no live clock or network.

### PR-d — caller stop arm `Task.Task Unit` on ready and parked paths

**Actor.** A public Lean caller in the temporary `PR-bf-caller` executable, using a caller-owned `Task.Task Unit` stop handle (cell plus token) against `PinnedConn.recvWith?` on an owner carrier-loop loopback connection, with stop firing from another thread and from the same synchronized caller.

**Boundary.** Public `PinnedConn.recvWith? pc clock { controls with stop := some stop }` on the owner lane; the caller's stop handle is `Task.Task.mk stopCell stopToken`, and firing is observed through both public surfaces: `Task.Task.cancel stop push ()` (sets/drains the token and resolves the cell) and direct `Join.resolveFirst stop.cell push ()` without setting the token.

**Given.** Fresh stop cell/token and connection per episode; loopback peer initially silent then driven to send late data; a harness clock, `HarnessClock.pending` and `Join.waiterCount stop.cell` captured before and after firing; one ready-fire episode, one parked-token episode, one parked direct-cell episode, and one read-win episode whose stop is fired afterward through both token and cell.

**When.** (1) Parked token firing from the caller thread: `Task.Task.cancel stop push ()` is invoked while the receive is parked and the markers are read immediately when it returns. (2) Parked direct-cell firing: `Join.resolveFirst stop.cell push ()` is invoked with the token left unset. (3) Ready firing: stop is fired before `recvWith?` is invoked. (4) Read-win: peer data completes the receive first, then stop is fired through both token and cell.

**Then.** Token firing returns only after the accepted read's ticket and timer are cleaned up and the single `.error .cancelled` settlement is committed/queued: immediately after `Task.Task.cancel` returns `Join.waiterCount stop.cell = 0` and `HarnessClock.pending = 0`, the result is typed `.error .cancelled` once (`tokCount = 1`), and late data plus a later advance leave the count at one. Direct cell resolution yields the same typed `.cancelled` once with `cellTokenUnset = 1`, zero waiter count and zero pending. Ready firing returns `.error .cancelled` once with no read submitted and no observer left (`readyPendArmed = 0`, `readyWaiterArmed = 0`, `readyWaiterDone = 0`, `readyPendDone = 0`). After a read win, the data result arrives once, `Join.waiterCount stop.cell = 0`, the losing timer is retired (`rwPendAfter = 0`), and firing stop through both token and cell afterward leaves the count at one. Each episode asserts the affirmative armed waiter/timer controls before firing.

**Reachability / Base observation.** `new surface` at `94604e0`: common S2 absence evidence, detector-validity control, and equivalent-exposure check above; the existing `Task.Task Unit` stop-handle behavior at `PinnedConn.recv?` is a same-run affirmative control that the stop-cell waiter observer can be populated, not evidence for the new API's absence.

**Mock/fake shape.** Local loopback peer, harness clock/timer counter, explicit barriers and a dedicated stop-firing task where needed; no live clock or network.

### PR-e — owner executor close: `.closed`, cleanup once, and preserved compiled-route abort

**Actor.** A public Lean caller in the temporary `PR-bf-caller` executable on an owner carrier-loop connection, invoking `PinnedConn.recvWith?` through the public direct/monadic and route-run owner-lane paths, plus a compiled pinned-body machine control for the existing route closed-abort behavior.

**Boundary.** Public `PinnedConn.recvWith?` awaited directly/monadically on the owner lane (including an owner-lane `PinnedConn.route.run` step) with a local loopback connection; the close event is produced by the public owner-executor close path `Sched.Executor.stop`; a compiled pinned-body `PinnedConnRoute.awaitOp` control is driven for the existing route closed-abort semantics.

**Given.** A fresh owner connection/executor per episode with a harness clock and optional stop/deadline controls; a synchronized close barrier; records for result classification/count, timer pending, stop waiter count, and the route's outer closed settlement. The ready episode takes the owner close before registration; the parked episode has a parked read with deadline and stop armed so multiple losers exist; the route-run episode steps `recvWith?` directly inside `route.run`; the compiled episode awaits through `route.awaitOp` and records the abort destination.

**When.** (1) The owner executor is stopped before the direct call registers, then equal `recvWith?` is stepped on the owner-lane context. (2) The owner executor is stopped while a direct/monadic receive is parked with deadline and stop armed. (3) The same operation is stepped inside an owner-lane `route.run` step while the owner closes. (4) The same operation is awaited by a compiled pinned-body machine through `route.awaitOp` while the owner closes.

**Then.** On the direct/monadic and route-run paths the operation's own arbitration returns typed `.error .closed` exactly once on both ready and parked paths; on the parked path the read ticket is withdrawn, timer retired and stop observer detached (`parkedPendAfter = 0`, `parkedWaiterAfter = 0`), and a later stop or late peer completion produces no second result (`parkedCountAfterLate = 1`). The route-run step observes the operation's `.error .closed` once while the route's outer settlement is the typed `userError` closed error with a non-empty detail. The compiled pinned-body control preserves the existing `PinnedConnRoute.awaitOp` closed abort: the abort destination runs once with the typed route closed error, the machine body is not resumed (`abortResumeCount = 0`), and the route body reports its closed settlement; no `.cancelled` or `.io` replaces `.closed`, and no double settlement occurs.

**Reachability / Base observation.** `new surface` at `94604e0`: common S2 absence evidence, detector-validity control, and equivalent-exposure check above; the existing compiled-route closed behavior is preserved under the same-run compiled control and cited by `tests/machine-await-contract.sh MA8`/MA10/MA11.

**Mock/fake shape.** Local loopback peer, owner executor close barrier, harness clock, explicit stop/cancel cells; no live clock or network. A watchdog only bounds a hang.

### PR-f — typed expiry preservation and retained PinnedConn APIs

**Actor.** A public Lean caller in the temporary `PR-bf-caller` executable driving both the existing typed TCP/pinned-client deadline path and the new `PinnedConn.recvWith?` path against the same silent local loopback peer under a harness clock.

**Boundary.** Public `Tcp.PinnedClient.connect`/`Tcp.PinnedClient.recv?` (the existing typed idle-deadline path) and public `PinnedConn.recvWith?` on separate fresh connections to the same silent loopback peer, plus the existing public `PinnedConn.recv?`, `PinnedConn.recvTimeout` and `PinnedConn.recvTimeoutAfterSubmit` operations on a retained connection.

**Given.** One local loopback peer that accepts connections and stays silent; a harness clock driving deadlines on the carrier loop; separate connections for the typed path, the new receive's deadline/data/EOF/transport-failure/stop/close outcomes, and the retained operations; records binding each result's constructor name (`*Class`/`*ErrKind`), not printed message text.

**When.** The caller arms `Tcp.PinnedClient.recv?` with an idle deadline on the silent peer and advances the harness to expiry; it arms `PinnedConn.recvWith?` with a per-call deadline on the same silent peer/clock and advances to expiry; it exercises data, clean EOF, transport reset, caller stop, and owner close on the new receive; and it runs retained `PinnedConn.recv?` (data), `PinnedConn.recvTimeout` (expiry) and `PinnedConn.recvTimeoutAfterSubmit` (expiry) checks.

**Then.** The existing typed path reports typed `.error .deadline` (`typedClass = error`, `typedErrKind = deadline`), while `PinnedConn.recvWith?` reports outer `.ok none` on the same silent peer/clock (`newDeadlineClass = none`, `newDeadlineErrKind = none`, count one). `PinnedConn.recvWith?` preserves the Option shape (`newDataClass = data` with the peer bytes, `newEofClass = eof`, outer `none` for deadline) and typed `.cancelled`/`.closed`/`.io` constructors with a non-empty `.io` description (`newErrErrDetailLen > 0`), each settled once. The retained `PinnedConn.recv?` returns the peer data, and `recvTimeout`/`recvTimeoutAfterSubmit` expiry map to `none`; existing `Io.connectPinnedChecked`/`classifyPinnedConnect` mapping to `ConnectFailure.timedOut` and the CS1 connect-budget `.deadline` route remain green and are cited in the verification record (`tests/clock-seam-contract.sh CS1`), as are `PRS1`, `RV2`–`RV5`, and `PL1`–`PL2`. No receive change collapses typed `.deadline` into the new receive's stall/none.

**Reachability / Base observation.** `new surface` for `PinnedConn.recvWith?` at `94604e0` (common S2 absence evidence, detector-validity control, and equivalent-exposure check above); the existing typed `.deadline` routes are present-and-green controls at base, not new-surface rows.

**Mock/fake shape.** Local loopback silent peer, harness clock, explicit completion barriers; no live clock or external network. Retained checks use their existing public fixtures; no private access.

## S3 docs scenario PR-g

The S3 scenario exercises the reader-facing documentation itself. It is a literal docs detector invoked by the shell fixture over the three tracked public pages; no Lean caller, loop, clock or network is involved, and no row or paragraph is asserted byte-for-byte beyond the named required rows, headings and claim phrases.

### PR-g — documentation records the controlled machine-awaitable receive and retained pinned operations

**Actor.** A reader of the repository's public documentation and the docs-contract detector: the tracked reader-facing pages `docs/interface.md`, `docs/async-guide.md` and `docs/design/12-machine-spec.md` at their public paths, evaluated by the literal docs detector.

**Boundary.** The three docs files `docs/interface.md`, `docs/async-guide.md` and `docs/design/12-machine-spec.md` read by the literal docs detector invoked from `tests/pinned-recv-contract.sh PR-g`. The detector reads only those files and the existing anchors already present in them; no runtime API, network, clock, private source or test-only hook is reached.

**Given.** The S3 docs implementation at the worktree: `docs/interface.md` adds the machine-op row `| \`LeanIn.Runtime.PinnedConn.recvWith?\` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |`, the cps-only row `| \`LeanIn.Runtime.Io.recvStallWithdrawable\` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |`, and the localized pinned-connection note; `docs/async-guide.md` adds the `**Controlled pinned receive through the op route.**` note; and `docs/design/12-machine-spec.md` adds the await-entry row `Controlled pinned receive (\`PinnedConn.recvWith?\`)` and the channel-matrix status note `**Controlled pinned receive machine-op status.**`. Existing pinned rows and surrounding text remain present.

**When.** The actor invokes the public docs detector through `nix develop -c bash tests/pinned-recv-contract.sh PR-g` in two ordered passes over the same files: first the affirmative control pass reads the existing pinned-operation anchor (`| \`LeanIn.Runtime.PinnedConn.recv?\` | pinned |` in `docs/interface.md`, the existing `**Pinned-body machines.**` text in `docs/async-guide.md`, and the existing `| Op-route await |` row in `docs/design/12-machine-spec.md`) with the same literal detector; then the required-new-row pass reads each new row/note and the retained-anchor assertions. The detector reports one structured record naming each checked file and whether its required literal and affirmative control were found; the shell rejects a missing, repeated, extra or malformed field.

**Then.**

1. `docs/interface.md` contains the exact new `LeanIn.Runtime.PinnedConn.recvWith?` machine-op row and the exact new `LeanIn.Runtime.Io.recvStallWithdrawable` cps-only row, the localized pinned-connection note records the machine-op awaitability, controls, Option-shaped result typing, typed errors and the withdrawal/native-read discarded-outcome limit, and the existing pinned rows (`PinnedConn.recv?`, `recvTimeout`, `recvTimeoutAfterSubmit` and another pinned operation) remain present and unchanged in their required text, as does the pinned stream note.
2. `docs/async-guide.md` contains the `**Controlled pinned receive through the op route.**` note naming `PinnedConn.recvWith?`, the `route.awaitOp` lowering with no compiler or classifier change, `PinnedRecvControls` (`size`/`deadline`/`stop`), the Option-shaped result and typed `.error .cancelled`/`.error .closed`/`.error (.io ...)` channel, and the withdrawal/native-read limit, while the existing `**Pinned-body machines.**` note, pinned-only lowering text and refused-registration closed-error close text remain present.
3. `docs/design/12-machine-spec.md` contains the controlled-pinned-receive await-entry row as a structured six-column table row, and the channel-matrix status note recording no new channel or compiler form, the unchanged pinned-body `route.awaitOp` lowering, the swept/scheduled per-call deadline mapping (outer `none`, `deadline = none` arming no timer), caller stop and owner-close behavior, and the preserved compiled route closed-abort semantics, while the existing `| Op-route await |` row, channel matrix heading, matrix row and raw-IO exclusion row remain present.
4. The detector's affirmative control fields are present and true before the required-new-row fields are read; a missing new row/note or a missing retained anchor fails the scenario's own `Then`. Whitespace-only formatting differences are not a content change, but a missing or semantically narrowed claim is.

**Why.** Documentation is the advertisement of the new public machine-awaitable receive and its retained pinned operations; a missing or narrowed row, note, limit or retained-anchor claim leaves the route advertised incorrectly or silently drops the existing pinned receive contract.

**Reachability / Base observation — red at S3 base `bd03612` (S2 commit).** The scenario's own `Then` fails on the unfixed docs in an isolated throwaway archive copy of `bd03612`; the detector's same-run affirmative control matches the existing anchors on the same base.

- *Absence evidence on unfixed docs.* At `bd03612`, the exact literal search in `docs/interface.md` for `LeanIn.Runtime.PinnedConn.recvWith?` and `LeanIn.Runtime.Io.recvStallWithdrawable` finds no such row, the exact search in `docs/async-guide.md` for `**Controlled pinned receive through the op route.**` finds no such note, and the exact search in `docs/design/12-machine-spec.md` for `Controlled pinned receive (\`PinnedConn.recvWith?\`)` and `**Controlled pinned receive machine-op status.**` finds no such row or status. The detector's required-new-row assertion therefore fails at its own `Then` on the unfixed docs, reproducing the missing documentation.
- *Detector-validity control.* On the same `bd03612` base and the same literal detector and files, the existing anchors `| \`LeanIn.Runtime.PinnedConn.recv?\` | pinned |` in `docs/interface.md`, `**Pinned-body machines.**` in `docs/async-guide.md`, and `| Op-route await |` in `docs/design/12-machine-spec.md` are found (true in the same run), proving the detector finds present documentation while the new rows are absent. This control is on the same detector and carries the separate control role; it does not establish absence.
- *Expected failure.* The scenario's own `Then` fails on the unfixed docs because the required new rows and notes are absent; a setup failure, a missing fixture or a grep-detector malfunction is not a valid red. After the docs change the same bytes run green.

**Mock/fake shape.** A literal docs detector only: shell/read-only text checks (`grep`, `awk`) over the three tracked Markdown files, never a live service, clock, model or network. The structured detector record names each required literal and its observed present/absent state plus the affirmative-control fields; the shell rejects a missing, repeated, extra or malformed field. No runtime mock is needed; the docs files themselves are the observable artifact. The detector runs the affirmative control before reading the new-row fields and uses no test-only hook.

## Command and exit status

In a clean checkout run the setup step once; it resolves local dependencies and builds the executable the fixture links against, without `lake update` or manifest changes:

```bash
nix develop -c lake build controls
```

Then run a scenario:

```bash
nix develop -c bash tests/pinned-recv-contract.sh PR-a
nix develop -c bash tests/pinned-recv-contract.sh PR-b
nix develop -c bash tests/pinned-recv-contract.sh PR-c
nix develop -c bash tests/pinned-recv-contract.sh PR-d
nix develop -c bash tests/pinned-recv-contract.sh PR-e
nix develop -c bash tests/pinned-recv-contract.sh PR-f
nix develop -c bash tests/pinned-recv-contract.sh PR-g
```

PR-g is a literal docs detector over the three tracked Markdown pages and needs no `lake build controls` setup step or Lean caller; it exits `1` at its own assertion when a required row, note or retained anchor is absent.

Exit status: `0` when the record and every assertion hold; `1` when the scenario's own `Then` does not hold; `2` on a setup condition before the assertion (build, compile, link, caller failure, watchdog or a missing, repeated, extra or malformed record or field).
