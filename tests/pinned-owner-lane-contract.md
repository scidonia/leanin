# Pinned owner-lane synchronous IO lift contract

`LeanIn.Runtime.PinnedConn.liftIO {α : Type} (act : IO α) : Pinned α` runs one `IO` action synchronously and inline on the carrier executing the current pinned step, returns the action's value, forwards a raised `IO.Error` onto the pinned failure channel so `Pinned.handle` can catch it, and refuses before the action runs with the pinned closed error when the owner route has stopped and with `Io.connClosedError` when the connection has been explicitly closed. The actor is a downstream Lean server-engine consumer supplying a `PinnedConn → Pinned Unit` handler through the public `Runtime.serveGroupCarriers` route (or, for the connectionless scenario, a public Lean caller driving `Runtime.runFresh` and `Runtime.Pinned.start`/`startOn`), plus one same-host raw loopback peer where a connection is involved. The boundary is the public `LeanIn.Runtime` surface only: no private queue, environment, route table, closed flag, or test hook is read.

## Common fixture, mock/fake shape, and record rules

**Caller boundary.** A public Lean caller in a temporary executable, using only public `LeanIn.Runtime` / `LeanIn.Sched` / `LeanIn.Task` operations: `Runtime.serveGroupCarriers`, `Runtime.PinnedConn.liftIO`, `Runtime.PinnedConn.awaitLeaf`, `Runtime.PinnedConn.acceptedLoopId?`, `Runtime.PinnedConn.close`, `Runtime.PinnedConn.send`, `Runtime.Pinned.handle`, `Runtime.Pinned.ret`/`bind`, `Runtime.Pinned.start`/`startOn`, `Runtime.PinnedEntry.await`, `Runtime.startCarriersFrom`, `Runtime.runFresh`, `Sched.Executor.newMetered`, `Sched.Executor.stop`, `Runtime.Carriers.tids`, `Runtime.Io.isConnClosed`, `IO.getTID`, and one-shot `Std.Mutex`/`Std.Condvar` fixture events. No private queue, environment, route table, flag, or test hook is read; no private source is called.

**Mock/fake shape.** For connection scenarios (OWN1a/b/c/e/f) one real in-process raw loopback TCP peer on `127.0.0.1` with an ephemeral port (no external network, no non-loopback address) and one metered executor through the public `Runtime.serveGroupCarriers` route. For OWN1d no socket, listener, or peer: two-worker metered executor with worker 1 carrier started via `Runtime.startCarriersFrom e 1 1` and the caller driven by `Runtime.runFresh e caller` on worker 0. No live clock, timer, deadline, elapsed sleep, language model, HTTP, or TLS is used in any scenario; synchronization uses one-shot `Std.Mutex`/`Std.Condvar` events, `Task.Join` cells, and `IO.ref`/mutex counters. A watchdog (`timeout`) only bounds a hang and is never the `Then`.

**One structured record per invocation.** Every scenario invocation prints exactly one line starting `record:pinnedOwnerLane|case=OWN1<name>|...|done=1` on stdout. No other stdout line. The shell reads the selected scenario's output under the watchdog and treats a missing, repeated, extra, or malformed record or field, a wrong key/order/type/domain, caller nonzero exit, or timeout as a setup error (exit 2). The shell loader validates:

- prefix exactly `record:pinnedOwnerLane`, then `case=<selected id>`, exact expected keys in exact expected order, no missing/repeated/extra key, and final `done=1` as the last member;
- decimal fields are non-negative decimal (`is_nat`); optional-observation Nat fields accept `none` or a Nat and are parsed numerically for relations; counters are decimal;
- hex fields (`*Hex`) are lower-case `[0-9a-f]*`, always paired with a decimal `*Len`; a length relation is asserted by the shell (`hex length == 2 * len`);
- enumerated fields: `*Kind` in `none|userError|other`; `*Settlement` in `none|refused|completed|failed|cancelled|laneStopped`; `*Eof`, `*IsConnClosed`, `*Caught`, `closed`, `caught`, `peerEof` in `0|1`; `postResult` in `value|error|none`;
- `*Text` fields never contain `|` or newline (the caller flattens and the fixed payloads contain neither);
- the loader rejects synthetic missing/repeated/extra/malformed records in a small shell subshell self-test before parsing the real record; failure of that self-test is exit 2.

**Shell assertions.** Affirmative controls (present value/observation, nonzero counters where an action must have run, nonempty byte fields, expected reply) are asserted before absence assertions (`*Runs=0`, post-close refusal, absent missing observation). Numeric comparisons use `-eq`/`-gt` on parsed numbers, not string token presence; relations bind both operands to their named fields. Exit 0: all selected scenario relations hold. Exit 1: the scenario's own `Then` relation fails (including an affirmative control failure). Exit 2: setup condition (usage, missing repository files or built tree, build/compile/link failure, peer/route startup failure, watchdog timeout, caller nonzero exit, missing/repeated/extra/malformed record or field, or loader self-test failure).

## Build and run

The shell fixture requires `lakefile.lean`, `lake-manifest.json`, and `LeanIn/Runtime/Net.lean`, plus the built `.lake` or `.lake/packages` tree (`nix develop -c lake build controls`). It builds `controls`, compiles `tests/pinned-owner-lane/OWN1-peer.c` and `tests/pinned-owner-lane/OWN1-caller.lean` into `mktemp` scratch with the established `lake env lean --load-dynlib=... --stdin -c` and `lake env leanc` recipe, links the temporary caller with the peer object, and runs it under the watchdog (`LEANIN_PINNED_OWNER_LANE_WATCHDOG`, default 300; build watchdog `LEANIN_PINNED_OWNER_LANE_BUILD_WATCHDOG`, default 1800). No tracked executable, Lake target, or `lakefile.lean` change is added.

```
nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1a
nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1b
nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1c
nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1d
nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1e
nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1f
```

## Scenario limits

1. **No cancellation/preemption of a running lifted action.** `liftIO` runs `act` inline synchronously; it offers no stop registration, `Task.Item`, mutex/condvar, commit, await, cancellation, or preemption. A blocking lifted action stalls its owner carrier. No scenario stages preemption.
2. **Owner-lane/absent-lane refusal is not reachable at the public boundary.** Every public `Pinned` route constructs a `PinnedEnv` whose `owner` is the lane that executes the body (`Pinned.startOnCore`, `serveGroupCarriers`/`groupLaunchedPinned`, `pinnedInstallAccepted`, `connectPinned`/`connectPipePinned`, and `PinnedConn.route.run`'s `requireOwner` plus `Pinned.placeOn`), and the `Pinned` token has no public constructor, eliminator, or run-with-env. No public entry supplies a `Pinned` computation with an env owner different from the firing lane, so the first guard's refusal branch is checked by source inspection only, and the scenarios' owner-TID equalities prove the guard admits the real owner.
3. **Route-stopped refusal is reachable at the public boundary.** The public `Sched.Executor.stop e` can be called inside a lifted action, after which a later `PinnedConn.liftIO` in the same synchronous pinned chain observes `env.routeLive = false` and throws the pinned closed error (`pinnedClosedMessage`). OWN1e pins this on a connection-backed handler; OWN1f pins that the route-live check precedes the explicit-connection-close check when both flags are true. In a connectionless `Pinned.start`/`startOn` env `connClosed` is always `false`, so only route-live applies; OWN1d pins successful connectionless lift/catch, and OWN1e/OWN1f pin the route-live refusal on a connection-backed env with the executor later stopped.
4. **No reader-facing docs/pin assertions.** No scenario reads `docs/`, `AGENTS.md`, CIG4/DM6/MD7, or `tests/formal-impact-*`. Only the runtime behavior and public signatures are observed.

## Common Reachability / Base observation — `new surface` at `260dfda`

At the nominated base `260dfda1988fcfa342b0ff178bab494389675663`, `PinnedConn.liftIO` does not exist under any name. The observation was taken in an isolated throwaway archive outside the repository, with `OWN1-base-probe.lean` and `OWN1-base-control.lean` copied into the archive's `tests/pinned-owner-lane/`, on the same search and public-import/elaboration detectors:

```bash
git -C <repo> archive 260dfda1988fcfa342b0ff178bab494389675663 | tar -x -C <fresh mktemp dir>
mkdir -p <base>/tests/pinned-owner-lane
cp tests/pinned-owner-lane/OWN1-base-probe.lean tests/pinned-owner-lane/OWN1-base-control.lean <base>/tests/pinned-owner-lane/
flock -x /tmp/leanin-heavy-build.lock -c 'cd <base> && nix develop -c lake build LeanIn'
```

`lake build LeanIn` exited `0` (`Build completed successfully (77 jobs)`).

**Absence evidence (search and elaboration probe).**

- `grep -rn 'PinnedConn\.liftIO' LeanIn/` in the archive: exit status `1`, zero output lines.
- `grep -rnE '(^|[^A-Za-z0-9_])def liftIO([^A-Za-z0-9_]|$)' LeanIn/Runtime/Net.lean` in the archive: exit status `1`, zero output lines. The base `LeanIn/` contains unrelated private `liftIO` helpers in other modules (`Net/BufWriter.lean`, `Net/Tcp.lean`, `Exe/HandlerService.lean`, `Exe/PinAcceptTest.lean`, `Exe/RehomeTest.lean`); they do not define `PinnedConn.liftIO` or a public Pinned IO lift, which is why the detector is the exact qualified name plus the elaboration probe rather than a bare `liftIO` substring.
- `lake env lean tests/pinned-owner-lane/OWN1-base-probe.lean` without the interpreter loader exited `1` at the import with `Could not find native implementation of external declaration 'LeanIn.Runtime.AtomicUInt64.new'`; that is the loader prerequisite, not a name-resolution result. The loader was then built in the archive:

  ```bash
  flock -x /tmp/leanin-heavy-build.lock -c 'cd <base> && nix develop -c lake build controls'   # exit 0 (151 jobs)
  flock -x /tmp/leanin-heavy-build.lock -c 'cd <base> && cc -shared -fPIC -o <base>/lp-atomic.so .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv'   # exit 0
  ```

  The same public-import probe run with that library as
  `nix develop -c lake env lean --load-dynlib=<base>/lp-atomic.so tests/pinned-owner-lane/OWN1-base-probe.lean`
  exited `1` with:

  ```
  tests/pinned-owner-lane/OWN1-base-probe.lean:3:19: error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.liftIO`
  ```

  The probe carries only `import LeanIn.Runtime.Net` and `def probeLiftIO := LeanIn.Runtime.PinnedConn.liftIO`; it does not touch private state.

**Detector-validity control (separate role, same detectors).** On the same base archive, with the same search and public-import/elaboration detectors:

- `grep -rn 'PinnedConn\.awaitLeaf' LeanIn/` exited `0` with 24 matching lines.
- `grep -rn 'PinnedConn\.recv' LeanIn/` exited `0` with 38 matching lines.
- `nix develop -c lake env lean --load-dynlib=<base>/lp-atomic.so tests/pinned-owner-lane/OWN1-base-control.lean` exited `0` and printed:

  ```
  LeanIn.Runtime.PinnedConn.awaitLeaf {α : Type} (pc : LeanIn.Runtime.PinnedConn)
    (register : (LeanIn.Runtime.PinnedConn.LeafResult α → IO Unit) → IO Unit) :
    LeanIn.Runtime.Pinned (LeanIn.Runtime.PinnedConn.LeafResult α)
  LeanIn.Runtime.PinnedConn.recv (pc : LeanIn.Runtime.PinnedConn) (size : UInt64 := 65536) :
    LeanIn.Runtime.Pinned (Option ByteArray)
  LeanIn.Runtime.Pinned.ret {α : Type} (v : α) : LeanIn.Runtime.Pinned α
  ```

This control carries the detector-validity role only; it does not establish absence.

**Equivalent-exposure check (no existing public Pinned/PinnedConn synchronous arbitrary-IO lift).** On the same base archive:

- `grep -rnE ': IO α\) : Pinned' LeanIn/` exited `1` with zero output lines.
- `LeanIn/Runtime/Net.lean` at base has `private def ofRun` (`:513`) and `private def run` (`:518`), and public pure/monadic combinators `ret` (`:525`), `bind` (`:531`), `fail` (`:538`), and `handle` (`:544`). The `Pinned` structure has a private constructor and opaque private spec; no public `run`, constructor, or eliminator takes an environment or runs arbitrary IO.
- `PinnedConn.awaitLeaf` (`:2898`) takes `register : (LeafResult α → IO Unit) → IO Unit`, allocates a one-shot atomic and mutex, registers an owner-stop settlement item, and resumes through `commitStop`; it is a callback-plus-close-settlement asynchronous escape, not a synchronous inline lift returning a value or forwarding a thrown `IO.Error` on the pinned channel. `PinnedConn.recv`/`recv?`/`recvWith?`/`send` are socket operations. `Pinned.placeOn` (`:1677`) takes `Task.EAsync IO.Error α`; `Pinned.start`/`startOn` (`:4294`) take `Pinned α`.
- A caller could compose `Pinned.awaitShared (Shared.ofEAsync (EAsync.ofAsync (Async.ofIO act)))`, but it crosses through `Shared`/`EAsync` and `awaitShared`'s foreign cleanup push, and carries no synchronous owner-lane inline execution and no route/connection-close check; it is not an equivalent public `Pinned`/`PinnedConn` operation.
- The five private `liftIO` definitions found in the base archive are `private`, outside `PinnedConn`/`Pinned`, and return `Task.EAsync`, not `Pinned`.

No reconstructed baseline is staged; the intended boundary is present on the implemented tree and pinned green by OWN1a–OWN1f.

## OWN1a — liftIO owner-lane value, synchronous bookkeeping, continuation, loopback reply

**Actor.** A downstream Lean server-engine consumer supplying a `PinnedConn → Pinned Unit` handler through the public `Runtime.serveGroupCarriers` route, plus one same-host raw loopback peer.

**Boundary.** Public `Runtime.serveGroupCarriers` with one carrier, one accepted connection, and public `PinnedConn.liftIO` called inside the handler; public `PinnedConn.acceptedLoopId?` and `PinnedConn.send`; the peer's own observed bytes.

**Given.** One carrier metered executor; one loopback peer connects and holds; a test-owned mutable cell (mutex/`IO.ref` Nat) starts at 0; `acceptedLoop` from `acceptedLoopId?`, `metric0Tid` from executor metrics worker 0.

**When.** The handler (1) reads `acceptedLoopId?`; (2) calls `PinnedConn.liftIO` to record `IO.getTID` (`ownerTid`); (3) calls `PinnedConn.liftIO` whose action reads the cell 0, writes 1, increments an `actRuns` counter, reads `IO.getTID`, and returns value `7`; (4) calls `PinnedConn.liftIO` again to read the cell and `IO.getTID` on the continuation; (5) builds a reply from the lifted value and continuation cell (`"OWN1a-v7-c1\n"` bytes), sends it with public `PinnedConn.send`, and records the sent bytes; (6) returns so the route closes the connection. The peer reads to EOF after the route completes.

**Then.** `acceptedLoop`, `metric0Tid`, `ownerTid`, `liftTid`, `continuationTid` are present decimal identities and all equal (`acceptedLoop = metric0Tid = ownerTid = liftTid = continuationTid`); `value = 7`; `cellBefore = 0`; `cellAfter = 1`; `continuationCell = 1`; `actRuns = 1`; `sentLen > 0`, `sentHex = hex("OWN1a-v7-c1\n")`, `sentLen = 12`; `peerLen = sentLen`, `peerHex = sentHex`, `peerEof = 1`. Affirmative present fields are checked before any relation/absence.

**Why.** `liftIO` must run synchronously on the owner lane, return the action's value, mutate owner-lane state that a later step observes, keep the continuation on the owner lane, and let the handler continue to reply to a real peer.

**Record line:**
```
record:pinnedOwnerLane|case=OWN1a|acceptedLoop=<n|none>|metric0Tid=<n|none>|ownerTid=<n|none>|liftTid=<n|none>|continuationTid=<n|none>|value=<n|none>|cellBefore=<n|none>|cellAfter=<n|none>|continuationCell=<n|none>|actRuns=<n>|sentHex=<hex>|sentLen=<n>|peerHex=<hex>|peerLen=<n>|peerEof=<0|1>|done=1
```

**Reachability / Base observation.** `new surface` at `260dfda` — common base observation above.

## OWN1b — liftIO thrown `IO.userError` caught by `Pinned.handle`, act ran once, handler continues

**Actor.** Same server-engine consumer and route/peer boundary as OWN1a.

**Boundary.** Public `Runtime.serveGroupCarriers`, public `PinnedConn.liftIO` wrapped in public `Pinned.handle`, public `PinnedConn.send`, one loopback peer.

**Given.** One carrier; peer connects and holds; an `actRuns` counter starts 0; fixed thrown payload `IO.userError "ol-lift-boom"`.

**When.** The handler (1) records `ownerTid` via liftIO; (2) builds `attempt : Pinned (Except IO.Error Unit) := do PinnedConn.liftIO (do actRuns++; throw (IO.userError "ol-lift-boom")); pure (.ok ())` and wraps it with `Pinned.handle attempt (fun e => pure (.error e))`; (3) continues with another `PinnedConn.liftIO` that records the caught constructor kind (`userError`/`other`) and message text, increments a `postLiftRuns` counter, records sent reply bytes derived from the caught kind (`"OWN1b-caught-userError\n"`), and sends that reply with `PinnedConn.send`; (4) returns so the route closes the connection; the peer reads to EOF after the route completes.

**Then.** `ownerTid = metric0Tid` and present; `actRuns = 1` (act ran once before throwing); `caught = 1`; `caughtKind = userError`; `caughtText = ol-lift-boom`; `postLiftRuns = 1` (handler continued on the owner lane after catching); `sentLen = 23`, `sentHex = hex("OWN1b-caught-userError\n")`; `peerLen = sentLen`, `peerHex = sentHex`, `peerEof = 1`.

**Why.** A lifted action's thrown `IO.Error` must travel on the pinned failure channel and be catchable by `Pinned.handle`, with the action's side effect counted once and the handler able to continue and reply.

**Record line:**
```
record:pinnedOwnerLane|case=OWN1b|ownerTid=<n|none>|metric0Tid=<n|none>|actRuns=<n>|caught=<0|1>|caughtKind=<none|userError|other>|caughtText=<text>|postLiftRuns=<n>|sentHex=<hex>|sentLen=<n>|peerHex=<hex>|peerLen=<n>|peerEof=<0|1>|done=1
```

**Reachability / Base observation.** `new surface` at `260dfda` — common base observation above.

## OWN1c — explicit `PinnedConn.close` then `liftIO` refuses with `Io.isConnClosed`, act unrun; pre-close control

**Actor.** Same server-engine consumer and route/peer boundary as OWN1a.

**Boundary.** Public `Runtime.serveGroupCarriers`, public `PinnedConn.close`, then public `PinnedConn.liftIO` caught by public `Pinned.handle`, plus public `PinnedConn.awaitLeaf` used only to record the caught pure classification after the close (it does not check connection close); one loopback peer.

**Given.** One carrier; peer connects and holds; `preRuns`, `postActRuns` counters; `preValue = 33`.

**When.** The handler (1) calls `PinnedConn.liftIO` whose action increments `preRuns`, records `ownerTid` and `preValue=33`, and returns `33` (affirmative pre-close lift control); (2) calls public `PinnedConn.close pc`; (3) builds `attempt : Pinned (Except IO.Error Unit) := do PinnedConn.liftIO (do postActRuns++; pure ()); pure (.ok ())` and wraps it with `Pinned.handle attempt (fun e => pure (.error e))`; (4) after the close, records the attempt's outcome through public `PinnedConn.awaitLeaf pc (fun resume => do ...; resume (.value ()))`: `closed=1`, `postResult` (`value` if `.ok`/`error` if `.error`), `*Kind`, `IsConnClosed` via public `LeanIn.Runtime.isConnClosed`, text diagnostic, and `postActRuns` read from the counter; the register callback never touches the socket/connection close state; (5) returns. The peer connects to admit the handler; route outer completion is observed only, not asserted.

**Then.** Affirmative controls: `ownerTid` present and `ownerTid = metric0Tid`; `preRuns = 1`; `preValue = 33`; `closed = 1`. Absence/refusal: `postResult = error`; `postErrKind = userError`; `postErrIsConnClosed = 1`; `postActRuns = 0`; `postErrText` is diagnostic (recorded; the stable voice assertion is `IsConnClosed = 1` and `userError`). No assertion is made about the route outer completion.

**Why.** An explicitly closed connection must refuse a subsequent `liftIO` with the stable `Io.connClosedError` voice before running the action, while a pre-close `liftIO` in the same handler still runs normally and is the affirmative control.

**Record line:**
```
record:pinnedOwnerLane|case=OWN1c|ownerTid=<n|none>|metric0Tid=<n|none>|preRuns=<n>|preValue=<n|none>|closed=<0|1>|postResult=<value|error|none>|postErrKind=<none|userError|other>|postErrIsConnClosed=<0|1>|postErrText=<text>|postActRuns=<n>|done=1
```

**Reachability / Base observation.** `new surface` at `260dfda` — common base observation above.

## OWN1d — connectionless `Pinned.start` / `Pinned.startOn` body lifts IO and catches thrown error

**Actor.** A public Lean caller driving public `Runtime.runFresh e caller` on worker 0 of a fresh two-worker metered executor (worker 1 carrier started via `Runtime.startCarriersFrom e 1 1`), starting connectionless `Pinned` bodies with public `Pinned.start` and `Pinned.startOn e 1`; no listener, peer, socket, clock, or connection.

**Boundary.** Public `Runtime.Pinned.start`, `Runtime.Pinned.startOn`, `Runtime.PinnedEntry.await`, public `PinnedConn.liftIO` inside those bodies (ambient connectionless `PinnedEnv` with `owner := target`, `routeLive := !e.isStopping`, `connClosed := noConnectionClosed`), public `Pinned.handle`, public `Runtime.startCarriersFrom`, `Runtime.runFresh`, `Runtime.Carriers.tids`.

**Given.** Two-worker metered executor; worker 1 carrier started; caller runs on worker 0 via `runFresh`; distinct test cells and counters per body (`startActRuns`, `startThrowRuns`, `startOnActRuns`, `startOnThrowRuns`, cell values start 0).

**When.** Both bodies (worker 0 current lane via `Pinned.start`, worker 1 via `Pinned.startOn e 1`) (1) lift IO that increments the act counter, sets the cell 0->1, reads `IO.getTID`, records the lifted TID/value (`41` for start, `42` for startOn), and returns the value; (2) invoke a second `liftIO` that increments the throw counter and throws `IO.userError` (`"ol-start-boom"` / `"ol-start-on-boom"`), wrapped in `Pinned.handle` returning `Except IO.Error Unit`; (3) after catching, call another `liftIO` that records the caught kind/text, the continuation TID, and the cell value; then return unit. The caller awaits each `PinnedEntry` with public `PinnedEntry.await` and records `*Settlement`.

**Then.** `callerTid` present; `worker1Tid` present (from `Carriers.tids`); for both start and startOn: settlement `completed`; `*LiftTid` and `*ContTid` present and equal their target lane (`startLiftTid = startContTid = callerTid`; `startOnLiftTid = startOnContTid = worker1Tid`); values `41`/`42`; cell `1`; act counters `1`; throw counters `1`; caught kind `userError` and exact texts `ol-start-boom` / `ol-start-on-boom`. Both bodies run on their target owner lanes without any connection close check (connectionless env `connClosed = false`); the peer is absent.

**Why.** `liftIO` must work in a connectionless `Pinned.start`/`startOn` body (no connection exists; only route-live applies) and its thrown error is catchable through `Pinned.handle`, with the continuation on the owning worker lane.

**Record line:**
```
record:pinnedOwnerLane|case=OWN1d|callerTid=<n>|worker1Tid=<n>|startSettlement=<none|refused|completed|failed|cancelled|laneStopped>|startLiftTid=<n|none>|startContTid=<n|none>|startValue=<n|none>|startCell=<n|none>|startActRuns=<n>|startThrowRuns=<n>|startCaughtKind=<none|userError|other>|startCaughtText=<text>|startOnSettlement=<none|refused|completed|failed|cancelled|laneStopped>|startOnLiftTid=<n|none>|startOnContTid=<n|none>|startOnValue=<n|none>|startOnCell=<n|none>|startOnActRuns=<n>|startOnThrowRuns=<n>|startOnCaughtKind=<none|userError|other>|startOnCaughtText=<text>|done=1
```

**Reachability / Base observation.** `new surface` at `260dfda` — common base observation above.

## OWN1e — route-stopped refusal via public `Sched.Executor.stop` inside a lifted action (connection-backed)

**Actor.** Same server-engine consumer/handler and loopback peer as OWN1a, with the handler capturing the metered executor `e`.

**Boundary.** Public `Runtime.serveGroupCarriers`, public `PinnedConn.liftIO`, public `Sched.Executor.stop e`, public `Pinned.handle`, one loopback peer.

**Given.** One carrier; peer connects and holds; `preActRuns`, `stopActRuns`, `refusedActRuns` counters; handler `ownerTid` recorded by the pre-stop lift; `metric0Tid` read from executor metrics after announce before the peer connects.

**When.** The handler (1) calls `PinnedConn.liftIO` to increment `preActRuns` and record `ownerTid` (affirmative control); (2) calls `PinnedConn.liftIO` whose action increments `stopActRuns` and calls public `Sched.Executor.stop e`, returning normally; (3) then runs `attempt : Pinned String := PinnedConn.liftIO (do refusedActRuns++; pure "ran")` wrapped in `Pinned.handle`, whose handler returns a pure classification string built from the caught `IO.Error`: `"err:<kind>:closed:<isConnClosed>:matchesPinned:<errorText == pinnedClosedMessage>"`; (4) fails the pinned body with `throw (IO.userError ("OL1E:" ++ classification))` (pure, no further IO after stop). The group route records the terminal handler error and returns it in its outer route outcome; the caller awaits the route task and records the route error kind/text from the `Except` result.

**Then.** Affirmative controls first: `ownerTid` present and `ownerTid = metric0Tid`; `preActRuns = 1`; `stopActRuns = 1`; `refusedActRuns = 0`; `routeKind = userError`; `routeText = "OL1E:err:userError:closed:0:matchesPinned:1"`. This pins that route-live false refuses a subsequent `liftIO` with the pinned closed error (`pinnedClosedMessage`, not `connClosedError`) before running the refused action. The route-level error is the route's recorded terminal handler error; no timing sleep is used.

**Why.** A stopped owner route must refuse later lifted work with the pinned closed error before the action runs; calling public `Sched.Executor.stop` inside a lifted action makes this branch reachable at the public boundary.

**Record line:**
```
record:pinnedOwnerLane|case=OWN1e|ownerTid=<n|none>|metric0Tid=<n|none>|preActRuns=<n>|stopActRuns=<n>|refusedActRuns=<n>|routeKind=<none|userError|other>|routeText=<text>|done=1
```

**Reachability / Base observation.** `new surface` at `260dfda` — common base observation above. The route-live refusal itself is reached by the lifted stop call, and the body's terminal error is the observable output on the route outcome.

## OWN1f — route-live refusal precedes explicit connection-close refusal when both are true

**Actor.** Same server-engine consumer/handler and loopback peer as OWN1a, with handler capturing `e`.

**Boundary.** Public `Runtime.serveGroupCarriers`, public `PinnedConn.close`, public `PinnedConn.awaitLeaf`, public `Sched.Executor.stop e`, public `PinnedConn.liftIO`, public `Pinned.handle`.

**Given.** One carrier; peer connects and holds; `preActRuns`, `postActRuns` counters; `ownerTid` recorded by pre-close lift.

**When.** The handler (1) calls `PinnedConn.liftIO` to increment `preActRuns` and record `ownerTid` (affirmative control); (2) calls public `PinnedConn.close pc`; (3) calls public `PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do rec.put "closed" "1"; Sched.Executor.stop e; resume (.value ()))` — the register callback records that the close returned, stops the executor while the route-stop registration is live, then resumes; the stopped stop section delivers the recorded outcome back to the awaiting pinned body on the owner lane; (4) runs `attempt : Pinned String := PinnedConn.liftIO (do postActRuns++; pure "ran")` wrapped in `Pinned.handle` and classifies the caught error into the same pure `"err:<kind>:closed:<isConnClosed>:matchesPinned:<text == pinnedClosedMessage>"` form; (5) fails with `throw (IO.userError ("OL1F:" ++ classification))`. The caller awaits the route task and reads its error kind/text.

**Then.** Affirmative/control first: `ownerTid` present and `ownerTid = metric0Tid`; `closed = 1`; `preActRuns = 1`. Refusal/precedence: `postActRuns = 0`; `routeKind = userError`; `routeText = "OL1F:err:userError:closed:0:matchesPinned:1"`. Because the connection was explicitly closed before the executor stop, both `routeLive = false` and `connClosed = true` hold at the refused lift; a `closed:1` classification would mean the connection-close check ran first, and `matchesPinned:1`/`closed:0` pins the route-live pinned closed error's precedence.

**Why.** The documented precedence is lane -> route-live -> explicit connection-close -> act; this scenario pins the route-live-before-connection-close ordering at the public boundary.

**Record line:**
```
record:pinnedOwnerLane|case=OWN1f|ownerTid=<n|none>|metric0Tid=<n|none>|closed=<0|1>|preActRuns=<n>|postActRuns=<n>|routeKind=<none|userError|other>|routeText=<text>|done=1
```

**Reachability / Base observation.** `new surface` at `260dfda` — common base observation above.
