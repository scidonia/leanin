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

## Direct pinned receive contract (PinnedConn.recvWithPinned)

`LeanIn.Runtime.PinnedConn.recvWithPinned (pc : PinnedConn) (clock : Clock) (controls : PinnedRecvControls := {}) :
Pinned (Except LeanIn.Net.Error (Option (Option ByteArray)))` runs one controlled receive directly in the current
pinned step on the connection's owner lane and returns the typed outcome as the pinned value. It adds no
`Awaitable`/machine-op form, no `placeOn`, no compiled machine and no `awaitOp`. Its outcomes are `.ok (some (some
bytes))` for data (including a short read, one read per call, with no hidden retry or accumulation), `.ok (some
none)` for clean end of stream, `.ok none` for per-call deadline or stall expiry, and `.error e` for a typed
failure: `.error .cancelled` for a ready or fired caller stop arm or for the calling step's `ctx.cancel`
cancellation token; `.error .closed` when the connection owner's close wins the close registration; `.error
(.io ...)` for a raw read or loop failure or an absent/foreign owner-lane refusal before any socket submission.

The owner-lane check and the close registration precede socket work: an absent or foreign calling-lane identity
refuses `.error (.io ...)` first, then a close registration the owner's stop section already took settles
`.error .closed`, then a ready caller stop or already-set `ctx.cancel` settles `.error .cancelled` without
submitting a read. A fired read, deadline/stall, caller stop, `ctx.cancel` or owner close is arbitrated
first-wins; the single winner withdraws the Lean read registration exactly once where applicable, retires any
timer or stall slot, detaches the stop and context-cancellation observers (leaving `Join.waiterCount stop.cell =
0` where a stop cell was supplied), and settles once on the connection owner lane. Late completions and late
stop/cancel signals are inert.

When `controls.deadline = none` and `controls.stop = none`, the receive takes the lightweight owner-lane path:
one owner-close registration and one one-shot read/close/context-cancel winner with cleanup, no fresh mutex,
condition variable, timer or stop observer, and no timer arming. The calling context's cancellation observer is
the only cross-thread participant on that path and is detached when another winner settles or has already been
drained by the cancellation it observed. With `controls.deadline = none` and `controls.stop = none`,
`PinnedConn.recvWith?` also takes that lightweight path with `ctx.cancel` unobserved and keeps its Option-shaped
outcomes and existing behavior unchanged.

### Common fixture extension, mock/fake shape, harness pattern, and record rules

**Caller boundary.** A public Lean caller in a temporary executable compiled from
`tests/pinned-owner-lane/OWN2-caller.lean` and linked with the unchanged in-process peer fixture
`tests/pinned-owner-lane/OWN1-peer.c` (compiled from the same source into temporary scratch). It uses only public
`LeanIn.Runtime`, `LeanIn.Sched`, `LeanIn.Task`, and `Std` operations: `Runtime.connectPinned`,
`Runtime.PinnedConn.recvWithPinned`, `Runtime.PinnedConn.recvWith?` (only if used as an existing control; not
needed by these scenarios), `Runtime.PinnedConn.recv`, `Runtime.PinnedConn.liftIO`, `Runtime.PinnedConn.close`,
`Runtime.PinnedConn.acceptedLoopId?`, `Runtime.PinnedConn.awaitLeaf`, `Runtime.PinnedConn.route`,
`Runtime.Pinned.start`/`startOn`, `Runtime.PinnedEntry.await`, `Runtime.Pinned.handle`,
`Runtime.Pinned.placeOn`, `Runtime.PinnedRecvControls`, `Runtime.Clock`, `Runtime.HarnessClock` (`new`, `clock`,
`pending`, `advance`), `Runtime.connectPinned`, `Runtime.loopback`, `Runtime.runFresh`,
`Runtime.serveGroupCarriers`, `Runtime.sharedPush`, `Runtime.ownerIdentities`, `Runtime.Carriers.tids`,
`Sched.Executor.newMetered`, `Sched.Executor.stop`, `Sched.Executor.metrics`, `Sched.Executor.ownerToken`,
`Sched.Executor.ownerStop`, `Sched.Executor.workerId`, `Sched.Executor.OwnerStop.*`,
`Sched.Executor.tryPushPinnedRaw`, `LeanIn.Task.Ctx.at`, `LeanIn.Task.Local`, `LeanIn.Task.Cancel.new`/`isSet`,
`LeanIn.Task.Task.mk`/`Task.cancel`, `LeanIn.Task.Join.new`/`resolveFirst`/`resolveFirst?`/`onReady`/
`waiterCount`, `LeanIn.Task.Async` helpers (`ofIO`, `await`), `IO.getTID`, `IO.asTask`, and one-shot
`Std.Mutex`/`Std.Condvar` fixture events. No private queue, environment, route table, flag, closed word, or test
hook is read; no private source is called.

**Mock/fake shape and connection episode pattern.** One in-process raw loopback TCP listener on `127.0.0.1` with
an ephemeral port from `tests/pinned-owner-lane/OWN1-peer.c` (`ol_peer_start`, accept thread into slots,
`ol_peer_write`, `ol_peer_shutdown`, `ol_peer_abort`, `ol_peer_close`; slot index assigned in accept order, slot
access synchronized on the fixture condvar). For `Runtime.connectPinned` scenarios the public caller dials the
loopback listener and the accepted connection slot is named by its accept order; for the routed-handler scenario
the public route binds an ephemeral loopback listener and the peer connects as an outbound client. Each connection
episode uses one fresh one-worker metered executor `e` and a caller program run by `Runtime.runFresh e caller` on
the calling thread (worker 0; no carrier threads started for worker 0), and a fresh `Runtime.HarnessClock hc`
when a deadline is involved (never a live clock). The caller program builds a public `Task.Ctx` with
`Task.Ctx.at` using: a fresh `Task.Cancel` token `ctxTok` as `cancel` unless the episode tests `ctx.cancel`;
`fun _ it => Runtime.sharedPush e` for the local route table; `Runtime.sharedPush e` as shared route;
`fun n it => Sched.Executor.tryPushPinnedRaw e n it` as owner-wake table; `Sched.Executor.ownerToken e`; `{}`
Local; index 0; `none` resumeSharedAdmission; `some (Sched.Executor.ownerStop e (Sched.Executor.workerId e 0))`;
and `Runtime.ownerIdentities e`. The caller program steps
`(Runtime.connectPinned e (Runtime.loopback port) 5000 body).step cb ctx` through `Task.Async.ofIO` so it
resumes immediately when the body parks, then performs the scenario's peer writes/shutdown/abort, stop-handle
firing, `ctx.cancel` token cancellation (`Task.Task.cancel {cell := dummyCell, token := ctxTok}
(Runtime.sharedPush e) ()` on a public `Task.Task` handle carrying `ctxTok`, which drains the cancellation
observers synchronously), or `HarnessClock.advance`; it then awaits a public `Task.Join` result cell resolved by
`cb` with `Runtime.sharedPush e` through a public `Task.Join.onReady` Async await helper, and finally records
the scenario's fields. `cb` records the `connectPinned` outcome (`done`/`lost`/`refused`), the receive outcome
and the continuation TID, and resolves the result cell exactly once.

Body type convention: `body : PinnedConn → Pinned (Except IO.Error RecvOutcome)` with
`RecvOutcome := Except LeanIn.Net.Error (Option (Option ByteArray))`; a body returning a single receive ends
`pure (.ok r)` so `connectPinned` returns `.done r`; a multi-call body returns `.ok ()` and records intermediate
outcomes through `PinnedConn.liftIO` while the owner route is live and the connection is open. Where a scenario
must interleave a late peer write, harness advance, stop or cancel while the connection is still open after a
first result, the caller uses one dedicated `IO.asTask` helper thread with one-shot `Std.Mutex`/`Std.Condvar`
events: the body records its result, signals `resDone`, and waits `gate` inside one `liftIO`; the helper waits
`resDone`, performs the late peer write/advance/stop/cancel, records any after-event fields, and signals `gate`.
The helper never drives the executor; the calling thread remains the only driver. No live clock, elapsed sleep,
external network, non-loopback address, language model, HTTP, or TLS is used; `timeout` in the shell only bounds
a hang and is never a `Then`.

**Record rules.** Every scenario invocation prints exactly one line starting
`record:pinnedOwnerLane|case=<selected id>|...|done=1` on stdout; no other stdout line. The existing shell loader
checks prefix/case/exact key order/exact key count/final `done=1`, rejects missing/repeated/extra/malformed
records and fields as exit 2, and runs a shell subshell self-test before parsing the real record (failure exit
2). The common grammar is extended as follows:

- `*Class` is one of `data|eof|none|error` (`data` = `.ok (some (some bytes))`, `eof` = `.ok (some none)`,
  `none` = `.ok none` deadline or stall expiry, `error` = `.error e`).
- `*ErrKind` is one of `none|connect|dns|deadline|cancelled|busy|closed|io` (the typed `LeanIn.Net.Error`
  constructor tag; `none` when the outcome is not `.error`).
- `*Exit` is one of `done|lost|refused` (`done` = `connectPinned` `.ok (.done _)`, `lost` = `.ok (.lost _)`,
  `refused` = `.error _` connect failure).
- `*Settlement` keeps the existing `none|refused|completed|failed|cancelled|laneStopped` domain.
- `*Tid` fields are optional observations (`none` or a non-negative decimal; assertions require a present
  decimal and numeric equality); counters, lengths, sizes, detail lengths, and pending/waiter counts are
  non-negative decimal; `*Hex` is lower-case hex paired with a `*Len` whose shell assertion checks
  `hex length == 2 * len`; `*Class`/`*ErrKind`/`*Exit` are validated by their domain; every record ends
  `done=1`.
- The caller flattens `|` and newlines in recorded text to `/` and space and never prints any other stdout line;
  startup failures print to stderr and exit nonzero.
- Shell assertions check affirmative/present observations and armed controls before absence/inertness
  assertions (`count = 1`, `pending = 0`, `waiter = 0`, after-late counts unchanged). Numeric relations use
  `-eq`/`-gt`/`-ne`/`-lt` on parsed named fields, not string token presence.

Exit 0: all selected scenario relations hold. Exit 1: the scenario's own `Then`/affirmative relation fails. Exit
2: setup condition (usage, missing repository file or built tree, build/compile/link failure, peer/route startup
failure, watchdog timeout, caller nonzero exit, missing/repeated/extra/malformed record or field, or loader
self-test failure).

### Common Reachability / Base observation — `new surface` at `d90ca0e`

At the nominated base `d90ca0e3f1e9e9a5de3e66c8f8b666367389c473`, `PinnedConn.recvWithPinned` does not exist
under any name. The observation was taken in an isolated throwaway archive outside the repository, with
`tests/pinned-owner-lane/OWN2-base-probe.lean` and `tests/pinned-owner-lane/OWN2-base-control.lean` copied into
the archive's `tests/pinned-owner-lane/`, on the same search and public-import/elaboration detectors:

```bash
git -C <repo> archive d90ca0e3f1e9e9a5de3e66c8f8b666367389c473 | tar -x -C <fresh mktemp dir>
mkdir -p <base>/tests/pinned-owner-lane
cp tests/pinned-owner-lane/OWN2-base-probe.lean \
   tests/pinned-owner-lane/OWN2-base-control.lean \
   <base>/tests/pinned-owner-lane/
flock -x /tmp/leanin-heavy-build.lock -c 'cd <base> && nix develop -c lake build LeanIn'
flock -x /tmp/leanin-heavy-build.lock -c 'cd <base> && nix develop -c lake build controls'
flock -x /tmp/leanin-heavy-build.lock -c 'cd <base> && cc -shared -fPIC -o <base>/lp-atomic.so .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv'
```

`lake build LeanIn` exited `0` (`Build completed successfully (77 jobs)`); `lake build controls` exited `0`
(`Build completed successfully (151 jobs)`); the `cc -shared` loader command exited `0`.

**Absence evidence (search + public-import elaboration probe).**

- `grep -rn 'recvWithPinned' LeanIn/ docs/` in the archive exited `1` with zero output lines.
- `grep -rnE '(^|[^A-Za-z0-9_])def recvWithPinned([^A-Za-z0-9_]|$)' LeanIn/Runtime/Net.lean` in the archive
  exited `1` with zero output lines.
- The public-import elaboration probe `nix develop -c lake env lean
  tests/pinned-owner-lane/OWN2-base-probe.lean` without the interpreter loader exited `1` at the import with
  `tests/pinned-owner-lane/OWN2-base-probe.lean:1:0: error: Could not find native implementation of external
  declaration 'LeanIn.Runtime.AtomicUInt64.new' (symbols
  'lp_leanin_LeanIn_Runtime_AtomicUInt64_new___boxed' or
  'lp_leanin_LeanIn_Runtime_AtomicUInt64_new').` — that is the loader prerequisite, not a name-resolution
  result.
- With the loader, `nix develop -c lake env lean --load-dynlib=<base>/lp-atomic.so
  tests/pinned-owner-lane/OWN2-base-probe.lean` exited `1` with:

  ```
  tests/pinned-owner-lane/OWN2-base-probe.lean:3:27: error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.recvWithPinned`
  ```

  The probe carries only `import LeanIn.Runtime.Net` and `def probeRecvWithPinned :=
  LeanIn.Runtime.PinnedConn.recvWithPinned`; it does not touch private state.

**Detector-validity control (separate role, same detectors).** On the same base archive, with the same search
and public-import/elaboration detectors:

- `grep -rnF 'PinnedConn.recvWith?' LeanIn/` exited `0` with `LeanIn/Runtime/Net.lean:1818` (controls
  docstring), `:2072` and `:2075` (lane-refusal messages).
- `grep -rn 'PinnedConn\.recvAsync' LeanIn/` exited `0` with `LeanIn/Runtime/Net.lean:2288` (cleanup docstring),
  `:2348` and `:2351` (lane-refusal messages).
- `grep -rn 'def recv ' LeanIn/Runtime/Net.lean` exited `0` with `LeanIn/Runtime/Net.lean:1932:def recv (pc :
  PinnedConn) (size : UInt64 := 65536) : Pinned (Option ByteArray) :=`.
- `nix develop -c lake env lean --load-dynlib=<base>/lp-atomic.so
  tests/pinned-owner-lane/OWN2-base-control.lean` exited `0` and printed:

  ```
  LeanIn.Runtime.PinnedConn.recvWith? (pc : LeanIn.Runtime.PinnedConn) (clock : LeanIn.Runtime.Clock)
    (controls : LeanIn.Runtime.PinnedRecvControls := { }) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))
  LeanIn.Runtime.PinnedConn.recvAsync (pc : LeanIn.Runtime.PinnedConn) (size : UInt64 := 65536) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Option ByteArray)
  LeanIn.Runtime.PinnedConn.recv (pc : LeanIn.Runtime.PinnedConn) (size : UInt64 := 65536) :
    LeanIn.Runtime.Pinned (Option ByteArray)
  ```

This control carries only the detector-validity role; it does not establish absence.

**Equivalent-exposure check (no existing public direct Pinned controlled receive with typed outcomes).** On the
same base archive, public declaration anchors in `LeanIn/Runtime/Net.lean`:

- `recv?` at `:1970` (`Pinned (Option (Option ByteArray))`) is a `Pinned` monad operation with no per-call
  deadline, stop or typed `LeanIn.Net.Error` outcome (owner-close outer `none`; read errors on the pinned
  `IO.Error` channel).
- `recvWith?` at `:2065` is a machine-awaitable `Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))`
  taking `PinnedRecvControls` (`size`, `deadline`, `stop`) and observing no `ctx.cancel`; it needs
  `awaitOp`/a compiled machine or a direct `await`/step bridge and is not a `Pinned` monad spelling.
- `recvAsync` at `:2342` is a plain machine-awaitable `Task.EAsync LeanIn.Net.Error (Option ByteArray)` with
  no controls, deadline, timer, clock or caller stop, and is not a `Pinned` monad spelling.
- `recvTimeout` at `:2811` and `recvTimeoutAfterSubmit` at `:2833`
  (`Pinned (Option (Option ByteArray))`) have no caller stop and no `ctx.cancel`.
- `recv` at `:1932` (`Pinned (Option ByteArray)`) has neither deadline nor stop nor typed errors/close
  settlement.

No public declaration under `LeanIn.Runtime` is a `Pinned` monad controlled receive returning
`Except LeanIn.Net.Error (Option (Option ByteArray))` with deadline, stop, `ctx.cancel` and owner-close
settlement in one direct call. No reconstructed baseline or staged cut is used; the intended boundary is
present on the implemented bytes and is pinned green by OWN2a–OWN4b.

## OWN2a — direct default-control short data, late-data fence, one settlement, owner-lane continuation

**Actor.** A public Lean caller in the temporary `OWN2-caller` executable driving one `Runtime.connectPinned`
episode on `Runtime.runFresh` with one loopback peer connection, and one dedicated helper thread for the late
peer write handshake.

**Boundary.** Public `Runtime.connectPinned`, public `PinnedConn.recvWithPinned` with `controls := { size := 64,
deadline := none, stop := none }` (no-controls fast path), public `PinnedConn.liftIO` for bookkeeping, public
`Runtime.HarnessClock` passed as the `Clock` (no deadline armed), peer fixture `OWN1-peer.c`.

**Given.** One fresh one-worker metered executor `e`, one fresh `HarnessClock hc`, one accepted loopback
connection slot 0 from `ol_peer_start` listener, `dataSize = 64`; body signals `firstDone` and waits
`lateGate` after call 1; helper thread waits `firstDone`, writes late payload `own2a-late` to the slot, signals
`lateGate`.

**When.** The body (1) records `ownerTid` via `PinnedConn.liftIO`; (2) calls `recvWithPinned pc clock controls`
and records resume TID, outcome classification/bytes/count via liftIO; (3) signals `firstDone`, waits
`lateGate`, then calls `recvWithPinned` a second time on the same connection as the late-data fence and records
its resume TID, outcome/bytes/count; returns `.ok ()` to `connectPinned`; the caller writes the short payload
`own2a-short` after the body parks and awaits completion, records `callerTid` at caller start and
`firstCountAfterLate` from the counter after both calls.

**Then.** Affirmative controls first: `ownerTid`, `callerTid`, `resumeTid1`, `resumeTid2` present and equal
(single owner-lane continuation on the same thread); `exit = done`; `dataSize = 64`; `dataClass = data`;
`dataLen = 11` and `dataLen < dataSize`; `dataHex = hex("own2a-short")`; `dataCount = 1`; `lateClass = data`;
`lateLen = 10`; `lateHex = hex("own2a-late")`; `lateCount = 1`; hex lengths equal twice their lengths.
Absence/inertness: `firstCountAfterLate = 1` (the first call settled once; late data neither retried nor
accumulated into the first result nor produced a second settlement; the fence read the late payload only in the
separate second call).

**Why.** A default-control direct receive must return a short read exactly, settle once on the owner lane, and
leave late bytes for a later call rather than retrying or accumulating them.

**Record line:**
```
record:pinnedOwnerLane|case=OWN2a|ownerTid=<n|none>|callerTid=<n|none>|resumeTid1=<n|none>|resumeTid2=<n|none>|dataClass=<data|eof|none|error>|dataHex=<hex>|dataLen=<n>|dataSize=<n>|dataCount=<n>|lateClass=<data|eof|none|error>|lateHex=<hex>|lateLen=<n>|lateCount=<n>|firstCountAfterLate=<n>|exit=<done|lost|refused>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above.

## OWN2b — direct default-control clean EOF and reset/io error, owner-lane continuation

**Actor.** Same public caller/harness as OWN2a (no helper thread needed), two sequential connection episodes on
slots 0 and 1 of the same listener.

**Boundary.** Public `Runtime.connectPinned`, public `PinnedConn.recvWithPinned` with default controls
`{ size := 64, deadline := none, stop := none }`, public `PinnedConn.liftIO`, `Runtime.HarnessClock` passed as
`Clock` (unarmed), peer fixture `OWN1-peer.c` (`ol_peer_shutdown`, `ol_peer_abort`).

**Given.** Fresh executor/`runFresh` caller per scenario; two loopback connections. Episode EOF: peer is silent
while body parks, then caller calls `ol_peer_shutdown` on slot 0. Episode reset: peer is silent while body parks,
then caller calls `ol_peer_abort` on slot 1 (`SO_LINGER` reset).

**When.** Each body records its `ownerTid` via liftIO, calls `recvWithPinned` once, returns the outcome; the
caller awaits completion, records the resume TID and outcome fields; `eofOwnerTid`/`resetOwnerTid` are the
body-entry TIDs and `eofResumeTid`/`resetResumeTid` the caller-side continuation/next-step TIDs.

**Then.** Affirmative controls first: all five TIDs present and equal (`callerTid = eofOwnerTid = eofResumeTid =
resetOwnerTid = resetResumeTid`); `eofExit = done`, `resetExit = done`; `eofClass = eof`, `eofErrKind = none`,
`eofCount = 1`; `resetClass = error`, `resetErrKind = io`, `resetErrDetailLen > 0`, `resetCount = 1`. Each
receive settled once on the owner lane with the Option-shaped EOF outcome and typed io failure respectively.

**Why.** End of stream must map to `.ok (some none)` and a transport reset to a typed `.error (.io ...)` with a
non-empty detail, both settling once on the owner lane.

**Record line:**
```
record:pinnedOwnerLane|case=OWN2b|callerTid=<n|none>|eofOwnerTid=<n|none>|eofResumeTid=<n|none>|eofClass=<data|eof|none|error>|eofErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|eofCount=<n>|eofExit=<done|lost|refused>|resetOwnerTid=<n|none>|resetResumeTid=<n|none>|resetClass=<data|eof|none|error>|resetErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|resetErrDetailLen=<n>|resetCount=<n>|resetExit=<done|lost|refused>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above.

## OWN2c — foreign owner-lane refusal at the public boundary, owner bytes preserved

**Actor.** Owner side: a public `Runtime.serveGroupCarriers` handler on a one-worker metered executor `e1` (one
loopback peer client connection) holding the `PinnedConn` in a public `Std.Mutex` cell. Foreign side: a public
Lean caller in `Runtime.runFresh` on a separate one-worker metered executor `e2`, running a
`Runtime.Pinned.start e2` body that names the captured connection. No private lane/owner state is read.

**Boundary.** Public `Runtime.serveGroupCarriers` handler with public `PinnedConn`/`PinnedConn.liftIO`/
`PinnedConn.recvWithPinned`; public `Runtime.Pinned.start e2`, `Runtime.PinnedEntry.await`; public
`Runtime.runFresh e2`; peer fixture `OWN1-peer.c` outbound client (`ol_peer_connect`/`ol_peer_write`/
`ol_peer_close`); public `Runtime.HarnessClock` passed as `Clock` (unarmed).

**Given.** `e1` route accepted one connection; handler stores `pc` into a public `Std.Mutex (Option PinnedConn)`
and signals `pcReady`, then blocks inside `PinnedConn.liftIO (Event.wait foreignDone)` (the owner carrier thread
is idle while the foreign body runs). Main caller connects the peer slot to the route, writes `own2c-keep`
(10 bytes) to the slot (queued unread), waits `pcReady`, creates `e2` and runs the foreign caller.

**When.** Foreign caller records `foreignCallerTid`, creates body:
`let _ ← PinnedConn.liftIO (do record foreignBodyTid; pure ()); let r ← PinnedConn.recvWithPinned pc clock
{ size := 64, deadline := none, stop := none }; liftIO (bump foreignCount 1); pure r`, calls
`Runtime.Pinned.start e2 body`, awaits `Runtime.PinnedEntry.await`, and records `foreignSettlement` and the
outcome (`foreignClass`/`foreignErrKind`/`foreignErrDetailLen`). After the foreign `runFresh` returns, main
signals `foreignDone`; the owner handler unblocks and calls `recvWithPinned` with the same default controls,
records the outcome and `ownerResumeTid`, signals `ownerDone`; main waits `ownerDone`, closes the peer slot
(`peerSlotClosed`), stops `e1`, waits the route task, and records `metric0Tid` from `e1.metrics` worker 0.

**Then.** Affirmative controls first: `ownerTid`, `metric0Tid`, `ownerResumeTid`, `foreignCallerTid`,
`foreignBodyTid` present; `ownerTid = metric0Tid` (handler ran on the route's worker 0 carrier) and
`ownerResumeTid = ownerTid`; `foreignBodyTid = foreignCallerTid` (foreign body ran on `e2`'s caller lane);
`ownerTid != foreignBodyTid` (distinct lanes/executors); `foreignSettlement = completed`; `foreignCount = 1`;
`peerSlotClosed = 1`; `ownerClass = data`; `ownerLen = 10`; `ownerHex = hex("own2c-keep")`; `ownerSize = 64`;
`ownerCount = 1`. Refusal: `foreignClass = error`; `foreignErrKind = io`; `foreignErrDetailLen > 0`. The
foreign-lane call refused through `.error (.io ...)` before touching the socket, and the queued owner payload
was read unchanged by the subsequent owner-lane receive (no bytes consumed, no read retry/accumulation).

**Why.** A connection is owned by one lane; a receive from another executor's lane must refuse `.error (.io ...)`
before touching the socket, leaving the queued bytes for the owner.

**Record line:**
```
record:pinnedOwnerLane|case=OWN2c|ownerTid=<n|none>|metric0Tid=<n|none>|foreignCallerTid=<n|none>|foreignBodyTid=<n|none>|foreignSettlement=<none|refused|completed|failed|cancelled|laneStopped>|foreignClass=<data|eof|none|error>|foreignErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignErrDetailLen=<n>|foreignCount=<n>|peerSlotClosed=<0|1>|ownerResumeTid=<n|none>|ownerClass=<data|eof|none|error>|ownerHex=<hex>|ownerLen=<n>|ownerSize=<n>|ownerCount=<n>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above. Absent-lane
refusal is not reachable at the public boundary (limits below); foreign-lane refusal is publicly reachable
through the separate-executor `Pinned.start` body and is pinned here.

## OWN3a — per-call deadline: swept and scheduled branches identical, no timer with deadline none

**Actor.** Public Lean caller in the `OWN2-caller` executable driving direct `recvWithPinned` episodes on
`Runtime.runFresh` with loopback peer connections and `Runtime.HarnessClock`; no machine await and no live
clock.

**Boundary.** Public `Runtime.connectPinned`, public `PinnedConn.recvWithPinned` with `controls := { size := 64,
deadline := some d, stop := none }`, `Runtime.HarnessClock` (`swept := true` vs `swept := false` clock record;
`pending`; `advance`), peer fixture `OWN1-peer.c`.

**Given.** Three independent branch runs with fresh executor/`runFresh`/`HarnessClock` each:
1. `sw` — `clock := { HarnessClock.clock hc with swept := true }`; before arming, body performs the harness
   loop attachment handshake: arm a 600000 ms marker on the harness clock and immediately retire it
   (`HarnessClock.clock hc` `scheduleCancel` with a fresh token and invoke the returned retirement action), so
   the fresh loop's wheel has the harness clock's time base; for the stall episode schedule a 10 ms harness
   marker (`HarnessClock.clock hc` `schedule` 10 ms) before the arm so `HarnessClock.advance` has the 10 ms
   instant to move to.
2. `sc` — `clock := HarnessClock.clock hc` (`swept := false`).
3. `nd` — `controls := { size := 64, deadline := none, stop := none }` with
   `clock := HarnessClock.clock hc` (`swept := false`), no deadline.
For `sw` and `sc`, three sequential connections per branch: data with `deadline := some 1000ms`, EOF with
`deadline := some 1000ms`, stall with `deadline := some 10ms`; peer writes `own3a-data` in the data episode,
shuts its write side in the EOF episode, and stays silent in the stall episode until after expiry. For `nd`,
one connection with peer writing `own3a-data`.

**When.** Each body records the outcome of one `recvWithPinned`; the caller records `HarnessClock.pending`
after the body parks (`*PendArmed`) and after completion (`*PendAfter`). In the stall episodes, the caller
advances the harness clock to the 10 ms deadline (or, for `sw`, the loop sweeps its stall slot after the 10 ms
marker moves the instant), then writes late payload `own3a-late` and advances again over a later marker while
recording the settlement count after the late events (`*StallAfterLate`). In the `sc` data and stall episodes
the armed pending count is the same-run affirmative control for the pending detector; in `nd` the pending count
must be zero while parked and after completion.

**Then.** Affirmative controls first: `swDataClass = scDataClass = data` with exact `own3a-data` bytes/length
10 and each count 1; `swEofClass = scEofClass = eof` and each count 1; `swStallClass = scStallClass = none`,
each `*StallErrKind = none`, each count 1 and each `*StallAfterLate = 1`; the swept and scheduled relations
bind identical class/hex/len/count/after-late values on both branches. Timer/stall retirement: all of
`swDataPendAfter`, `swEofPendAfter`, `swStallPendAfter`, `scDataPendAfter`, `scEofPendAfter`,
`scStallPendAfter` are 0; same-run armed controls `scDataPendArmed > 0` and `scStallPendArmed > 0` (the
pending detector saw the armed scheduled deadlines). No-deadline arm: `ndDataClass = data` with exact
`own3a-data` bytes/length 10 and count 1; `ndDataPendArmed = 0` and `ndDataPendAfter = 0` (no timer armed with
`deadline = none`). Expiry maps to outer `none` on both branches (never `.deadline`/error), settled once, and a
later harness advance and late payload leave the count at one.

**Why.** Per-call deadline expiry must map to outer `none` on both swept and scheduled branches, retire every
timer or stall slot, remain inert to later advances/data, and arm no timer when `deadline = none`.

**Record line:**
```
record:pinnedOwnerLane|case=OWN3a|swDataClass=<data|eof|none|error>|swDataHex=<hex>|swDataLen=<n>|swDataCount=<n>|swDataPendArmed=<n>|swDataPendAfter=<n>|swEofClass=<data|eof|none|error>|swEofCount=<n>|swEofPendArmed=<n>|swEofPendAfter=<n>|swStallClass=<data|eof|none|error>|swStallErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|swStallCount=<n>|swStallPendArmed=<n>|swStallPendAfter=<n>|swStallAfterLate=<n>|scDataClass=<data|eof|none|error>|scDataHex=<hex>|scDataLen=<n>|scDataCount=<n>|scDataPendArmed=<n>|scDataPendAfter=<n>|scEofClass=<data|eof|none|error>|scEofCount=<n>|scEofPendArmed=<n>|scEofPendAfter=<n>|scStallClass=<data|eof|none|error>|scStallErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|scStallCount=<n>|scStallPendArmed=<n>|scStallPendAfter=<n>|scStallAfterLate=<n>|ndDataClass=<data|eof|none|error>|ndDataHex=<hex>|ndDataLen=<n>|ndDataCount=<n>|ndDataPendArmed=<n>|ndDataPendAfter=<n>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above.

## OWN3b — caller stop arm ready and parked (token and direct cell), read-win late stop inert

**Actor.** Public Lean caller driving direct `recvWithPinned` on `Runtime.runFresh` with loopback peer
connections, `Runtime.HarnessClock` scheduled deadlines, public `Task.Task Unit` stop handles (public
`Task.Join Unit` cell + `Task.Cancel` token), and one dedicated helper thread per parked episode for late
events.

**Boundary.** Public `PinnedConn.recvWithPinned` with `controls := { size := 64, deadline := some 1000ms,
stop := some stop }`; public `Task.Task.mk`, `Task.Task.cancel stop push ()`, `Task.Join.resolveFirst
stop.cell push ()`, `Task.Cancel.isSet`, `Task.Join.waiterCount stop.cell`, `Runtime.HarnessClock.pending`;
peer fixture `OWN1-peer.c`.

**Given.** Four episodes with fresh executors/`runFresh`/`HarnessClock`:
1. `tok` — parked token firing: body calls `recvWithPinned` with deadline 1000 ms and `stop` armed; after the
   body parks the caller reads `tokPendArmed` and `tokWaiterArmed`, then calls `Task.Task.cancel stop
   (Runtime.sharedPush e) ()`; immediately after it returns the caller reads `tokWaiterAfterCancel` and
   `tokPendAfterCancel`; a helper thread waits for the body's result-record event, writes late payload
   `own3b-late`, advances the harness clock once, and signals the body's gate.
2. `cell` — parked direct cell resolution: same controls; caller reads `cellPendArmed`, `cellWaiterArmed`,
   `cellWaiterBefore` while parked, then calls `Task.Join.resolveFirst stop.cell (Runtime.sharedPush e) ()`
   without setting the token, records `cellTokenUnset`; helper writes late data and advances as above.
3. `ready` — ready firing: the stop handle is fired by `Task.Task.cancel` before the body invokes
   `recvWithPinned`; body controls carry deadline 1000 ms and `stop`; after `.step` returns the caller reads
   `readyPendArmed` and `readyWaiterArmed` (no read/timer/observer should have been armed); body records the
   ready outcome.
4. `rw` — read-win then late stop: controls deadline 1000 ms and `stop`; caller writes `own3b-win` to the slot
   after the body parks; helper waits for the body's result-record event, reads `rwWaiterAfterResult` and
   `rwPendAfter`, fires the stop through both `Task.Task.cancel stop ... ()` and `Task.Join.resolveFirst
   stop.cell ... ()`, records `rwWaiterAfterStop`, `rwPendDone` and `rwAfterStop` (settlement count), and
   signals the gate.
Each parked body records its result fields and count after `recvWithPinned` returns via `PinnedConn.liftIO`,
signals the helper, waits on the gate via one `liftIO`, reads the after-late count, returns `.ok ()`; the
caller awaits completion and reads `tokPendAfter`/`tokWaiterAfter`, `cellPendAfter`/`cellWaiterAfter`,
`readyTokenSet`/`readyWaiterDone`/`readyPendDone`.

**Then.** Affirmative controls first:
- `tok`: `tokPendArmed > 0`, `tokWaiterArmed >= 1`, `tokClass = error`, `tokErrKind = cancelled`,
  `tokErrDetailLen = 0`, `tokCount = 1`, `tokWaiterAfterCancel = 0`, `tokPendAfterCancel = 0`,
  `tokPendAfter = 0`, `tokWaiterAfter = 0`, `tokAfterLate = 1`.
- `cell`: `cellPendArmed > 0`, `cellWaiterArmed >= 1`, `cellWaiterBefore >= 1`, `cellClass = error`,
  `cellErrKind = cancelled`, `cellErrDetailLen = 0`, `cellCount = 1`, `cellTokenUnset = 1`,
  `cellPendAfter = 0`, `cellWaiterAfter = 0`, `cellAfterLate = 1`.
- `ready`: `readyClass = error`, `readyErrKind = cancelled`, `readyErrDetailLen = 0`, `readyCount = 1`,
  `readyPendArmed = 0`, `readyWaiterArmed = 0`, `readyTokenSet = 1`, `readyWaiterDone = 0`,
  `readyPendDone = 0`.
- `rw`: `rwPendArmed > 0`, `rwWaiterArmed >= 1`, `rwClass = data`, `rwLen = 9`, `rwSize = 64`,
  `rwHex = hex("own3b-win")`, `rwCount = 1`, `rwPendAfter = 0`, `rwWaiterAfterResult = 0`,
  `rwWaiterAfterStop = 0`, `rwPendDone = 0`, `rwAfterStop = 1` (the read won; the late stop is inert and did
  not replace the data result; waiter/timer counts are zero).

**Why.** A ready or fired caller stop arm must settle `.error .cancelled` once, detach both stop observers and
retire its timer, and leave late data/stop/advance inert; a read that wins first keeps its data result.

**Record line:**
```
record:pinnedOwnerLane|case=OWN3b|tokPendArmed=<n>|tokWaiterArmed=<n>|tokClass=<data|eof|none|error>|tokErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|tokErrDetailLen=<n>|tokCount=<n>|tokWaiterAfterCancel=<n>|tokPendAfterCancel=<n>|tokPendAfter=<n>|tokWaiterAfter=<n>|tokAfterLate=<n>|cellPendArmed=<n>|cellWaiterArmed=<n>|cellWaiterBefore=<n>|cellClass=<data|eof|none|error>|cellErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|cellErrDetailLen=<n>|cellCount=<n>|cellTokenUnset=<0|1>|cellPendAfter=<n>|cellWaiterAfter=<n>|cellAfterLate=<n>|readyPendArmed=<n>|readyWaiterArmed=<n>|readyClass=<data|eof|none|error>|readyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|readyErrDetailLen=<n>|readyCount=<n>|readyTokenSet=<0|1>|readyWaiterDone=<n>|readyPendDone=<n>|rwPendArmed=<n>|rwWaiterArmed=<n>|rwClass=<data|eof|none|error>|rwHex=<hex>|rwLen=<n>|rwSize=<n>|rwCount=<n>|rwPendAfter=<n>|rwWaiterAfterResult=<n>|rwWaiterAfterStop=<n>|rwPendDone=<n>|rwAfterStop=<n>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above.

## OWN3c — deadline vs stop precedence: ready no timer, stop wins before deadline, deadline wins before stop

**Actor.** Public Lean caller driving direct `recvWithPinned` on `Runtime.runFresh` with loopback peer
connections, public stop handles, scheduled `Runtime.HarnessClock`, and one helper thread for the deadline-first
late events.

**Boundary.** Public `PinnedConn.recvWithPinned` with `controls := { size := 64, deadline := some d, stop :=
some stop }`; public `Task.Task.cancel`, `Task.Join.resolveFirst`, `Task.Join.waiterCount`,
`Runtime.HarnessClock.pending`/`advance`; peer fixture `OWN1-peer.c`.

**Given.** Three episodes with fresh executors/`runFresh`/`HarnessClock`:
1. `ready` — stop is fired before the call (`Task.Task.cancel`), controls deadline `some 1000ms` and `stop`
   armed. After `.step` returns the caller reads `readyPendArmed`/`readyWaiterArmed`; after completion it reads
   `readyPendAfter`/`readyWaiterAfter` and calls `HarnessClock.advance hc` (`readyAdvanceMoved`).
2. `stopFirst` — deadline `some 1000ms`, stop armed; body parks; caller reads `stopPendArmed`/`stopWaiterArmed`,
   calls `Task.Task.cancel stop ... ()`, immediately reads `stopPendAfterCancel`/`stopWaiterAfterCancel`,
   calls `HarnessClock.advance hc` (`stopAdvanceAfter`), writes late payload `own3c-late` to the still-open
   connection before awaiting, and records the settlement count after late (`stopAfterLate`).
3. `deadlineFirst` — deadline `some 10ms`, stop armed; body parks; caller reads
   `deadlinePendArmed`/`deadlineWaiterArmed`, advances the harness clock to expiry (`deadlineAdvanceMoved`),
   awaits the outcome; body records the result and count, then signals the helper and waits the gate; helper
   writes late payload `own3c-late`, calls `HarnessClock.advance hc` (`deadlineAdvanceAfterLate`), fires the
   stop through both token and cell, reads `deadlineWaiterAfterStop` and `deadlineStopCount`, signals gate;
   caller reads `deadlinePendAfter`/`deadlineWaiterAfter` after completion.

**Then.** Affirmative controls first:
- `ready`: `readyPendArmed = 0`, `readyWaiterArmed = 0`, `readyClass = error`, `readyErrKind = cancelled`,
  `readyErrDetailLen = 0`, `readyCount = 1`, `readyPendAfter = 0`, `readyWaiterAfter = 0`,
  `readyAdvanceMoved = 0` (ready stop precedes any timer arm; no timer/stall armed or pending).
- `stopFirst`: `stopPendArmed > 0`, `stopWaiterArmed >= 1`, `stopClass = error`, `stopErrKind = cancelled`,
  `stopErrDetailLen = 0`, `stopCount = 1`, `stopPendAfterCancel = 0`, `stopWaiterAfterCancel = 0`,
  `stopAdvanceAfter = 0` (stop retired the armed timer before deadline), `stopAfterLate = 1`.
- `deadlineFirst`: `deadlinePendArmed > 0`, `deadlineWaiterArmed >= 1`, `deadlineAdvanceMoved = 1`,
  `deadlineClass = none`, `deadlineErrKind = none`, `deadlineErrDetailLen = 0`, `deadlineCount = 1`,
  `deadlinePendAfter = 0`, `deadlineWaiterAfter = 0`, `deadlineAfterLate = 1`,
  `deadlineAdvanceAfterLate = 0`, `deadlineWaiterAfterStop = 0`, `deadlineStopCount = 1` (deadline won first
  as outer `none`; stop detached/retired and later stop/late data/advance are inert).

**Why.** A ready stop must arm no timer; a stop fired while parked must retire the deadline and win; an
expiry that wins first must map to outer `none`, detach the stop, and leave late stop/data/advance inert.

**Record line:**
```
record:pinnedOwnerLane|case=OWN3c|readyClass=<data|eof|none|error>|readyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|readyErrDetailLen=<n>|readyCount=<n>|readyPendArmed=<n>|readyWaiterArmed=<n>|readyPendAfter=<n>|readyWaiterAfter=<n>|readyAdvanceMoved=<0|1>|stopPendArmed=<n>|stopWaiterArmed=<n>|stopClass=<data|eof|none|error>|stopErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|stopErrDetailLen=<n>|stopCount=<n>|stopPendAfterCancel=<n>|stopWaiterAfterCancel=<n>|stopAdvanceAfter=<0|1>|stopAfterLate=<n>|deadlinePendArmed=<n>|deadlineWaiterArmed=<n>|deadlineClass=<data|eof|none|error>|deadlineErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|deadlineErrDetailLen=<n>|deadlineCount=<n>|deadlinePendAfter=<n>|deadlineWaiterAfter=<n>|deadlineAdvanceMoved=<0|1>|deadlineAfterLate=<n>|deadlineAdvanceAfterLate=<0|1>|deadlineWaiterAfterStop=<n>|deadlineStopCount=<n>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above.

## OWN4a — context cancellation (`ctx.cancel`): parked and ready, fast and general paths, read-win late cancel

**Actor.** Public Lean caller driving direct `recvWithPinned` on `Runtime.runFresh` with loopback peer
connections, public synthetic `Task.Ctx` carrying a public `Task.Cancel` token, scheduled `HarnessClock` and
public stop handles where noted; one helper thread for the read-win episode.

**Boundary.** Public `Runtime.connectPinned`, public `PinnedConn.recvWithPinned`, public `Task.Task.cancel` on a
public handle carrying the ctx token, `Task.Cancel.isSet`, `Task.Join.waiterCount`,
`HarnessClock.pending`/`advance`; peer fixture `OWN1-peer.c`.

**Given.** Three episodes with fresh executors/`runFresh` and fresh synthetic ctx/cancel token `ctxTok`:
1. `fast` — default controls (`deadline = none`, `stop = none`, fast path). Body records `ownerTid`, call 1
   parks. Caller fires `ctxTok` by `Task.Task.cancel {cell := dummyCell, token := ctxTok}
   (Runtime.sharedPush e) ()`, writes late payload `own4a-late` while the connection is open, and awaits
   completion. Body's call 1 continuation records `fastResumeTid1`,
   `fastParkedClass`/`ErrKind`/`ErrDetailLen`/`Count`, then calls `recvWithPinned` a second time with controls
   `{ size := 64, deadline := some 1000ms, stop := none }` (this observes the already-set `ctxTok` on the
   general path without arming a read or timer), records `fastResumeTid2`,
   `fastReadyClass`/`ErrKind`/`ErrDetailLen`/`Count`, `fastReadyPend` (`HarnessClock.pending hc`), and
   `fastAfterLate` (call-1 count after the second call/late payload), returns `.ok ()`.
2. `gen` — general path with `controls := { size := 64, deadline := some 1000ms, stop := some stop }` and
   scheduled `HarnessClock`. Body records `ownerTid`, call 1 parks. Caller records `genPendArmed` and
   `genWaiterArmed`, fires `ctxTok` via `Task.Task.cancel`, immediately records
   `genPendAfterCancel`/`genWaiterAfterCancel`, records `genStopTokenUnset` (`Task.Cancel.isSet stop.token`),
   calls `HarnessClock.advance hc` (`genAdvanceAfterCancel`), writes late payload `own4a-late`, awaits
   completion. Body call 1 continuation records `genResumeTid1`/`genParkedClass`/`ErrKind`/`ErrDetailLen`/
   `Count`; call 2 with controls `{ size := 64, deadline := some 1000ms, stop := none }` records
   `genResumeTid2`/`genReadyClass`/`ErrKind`/`ErrDetailLen`/`Count`/`genReadyPend`; caller records
   after-completion `genPendAfter`/`genWaiterAfter` and body records `genAfterLate`.
3. `rw` — read wins, then late context cancel (fast default controls). Peer writes payload `own4a-win`
   (9 bytes) after body parks; body records the data result via liftIO, signals `resDone`, waits gate; helper
   cancels `ctxTok` through a public `Task.Task` handle, records `rwTokenSet` and `rwCountAfterCancel`
   (settlement count after cancel), signals gate; body returns `.ok ()`; cb records `rwResumeTid`, `rwExit`.

**Then.** Affirmative controls first: `ownerTid`, `callerTid`, `fastResumeTid1`, `fastResumeTid2`,
`genResumeTid1`, `genResumeTid2`, `rwResumeTid` present and all equal; `fastParkedClass = error`,
`fastParkedErrKind = cancelled`, `fastParkedErrDetailLen = 0`, `fastParkedCount = 1`; `fastReadyClass =
error`, `fastReadyErrKind = cancelled`, `fastReadyErrDetailLen = 0`, `fastReadyCount = 1`;
`fastReadyPend = 0`; `fastAfterLate = 1`; `fastExit = done`; `genPendArmed > 0`; `genWaiterArmed >= 1`;
`genPendAfterCancel = 0`; `genWaiterAfterCancel = 0`; `genStopTokenUnset = 1`; `genAdvanceAfterCancel = 0`;
`genParkedClass = error`, `genParkedErrKind = cancelled`, `genParkedErrDetailLen = 0`, `genParkedCount = 1`;
`genPendAfter = 0`; `genWaiterAfter = 0`; `genAfterLate = 1`; `genReadyClass = error`,
`genReadyErrKind = cancelled`, `genReadyErrDetailLen = 0`, `genReadyCount = 1`, `genReadyPend = 0`;
`genExit = done`; `rwClass = data`, `rwLen = 9`, `rwSize = 64`, `rwHex = hex("own4a-win")`, `rwCount = 1`,
`rwTokenSet = 1`, `rwCountAfterCancel = 1`, `rwExit = done` (the read won; late `ctx.cancel` did not replace
the data result or re-settle). Both parked `ctx.cancel` paths (fast one-shot claim and general mutex
arbitration) map to `.error .cancelled` once, clean up read/timer/observers once, and the second call observes
the already-set context token (`ready` branch) with `.error .cancelled` and zero pending timer.

**Why.** The calling step's `ctx.cancel` must cancel a parked receive on both the default-control and general
paths, settle `.error .cancelled` once, clean up and detach observers, and let a receive that already won its
read keep its data result against a late cancellation.

**Record line:**
```
record:pinnedOwnerLane|case=OWN4a|ownerTid=<n|none>|callerTid=<n|none>|fastResumeTid1=<n|none>|fastResumeTid2=<n|none>|fastParkedClass=<data|eof|none|error>|fastParkedErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|fastParkedErrDetailLen=<n>|fastParkedCount=<n>|fastReadyClass=<data|eof|none|error>|fastReadyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|fastReadyErrDetailLen=<n>|fastReadyCount=<n>|fastReadyPend=<n>|fastAfterLate=<n>|fastExit=<done|lost|refused>|genResumeTid1=<n|none>|genResumeTid2=<n|none>|genPendArmed=<n>|genWaiterArmed=<n>|genPendAfterCancel=<n>|genWaiterAfterCancel=<n>|genStopTokenUnset=<0|1>|genAdvanceAfterCancel=<0|1>|genParkedClass=<data|eof|none|error>|genParkedErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|genParkedErrDetailLen=<n>|genParkedCount=<n>|genPendAfter=<n>|genWaiterAfter=<n>|genAfterLate=<n>|genReadyClass=<data|eof|none|error>|genReadyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|genReadyErrDetailLen=<n>|genReadyCount=<n>|genReadyPend=<n>|genExit=<done|lost|refused>|rwResumeTid=<n|none>|rwClass=<data|eof|none|error>|rwHex=<hex>|rwLen=<n>|rwSize=<n>|rwCount=<n>|rwTokenSet=<0|1>|rwCountAfterCancel=<n>|rwExit=<done|lost|refused>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above. Ready
`ctx.cancel` is reached deterministically as the second call in the same pinned continuation after the first
call's parked cancellation has set the body context token; no public Pinned start route allows starting a new
body with an already-set context token (the dial/entry would park under that token) — stated limit below.

## OWN4b — owner close parked and taken, post-close admitted ready call, explicit close, read-win close

**Actor.** Public Lean caller driving direct `recvWithPinned` on `Runtime.runFresh` with loopback peer
connections, scheduled `HarnessClock`, public stop handles, and one helper thread for the read-win episode.

**Boundary.** Public `Runtime.connectPinned`, public `PinnedConn.recvWithPinned`, public `PinnedConn.close`,
public `Sched.Executor.stop e`, public `Task.Task.cancel`/`Task.Join.resolveFirst`, public `Task.Cancel.isSet`,
`Task.Join.waiterCount`, `HarnessClock.pending`/`advance`; peer fixture `OWN1-peer.c`.

**Given.** Five episodes with fresh executors/`runFresh` (and fresh `HarnessClock` where deadlines are used):
1. `parked` — default controls (`deadline = none`, `stop = none`, fast path). Body records `ownerTid`, parks;
   caller calls `Sched.Executor.stop e`, writes late payload `own4b-late` to the still-open peer slot
   (`parkedLateWrite`), awaits completion, records `parkedPendAfter`; body returns the outcome value to `cb`
   (no `liftIO` after stop).
2. `ready` — ready owner close with retained admitted-lane registration and ready stop: a stop handle is
   fired by `Task.Task.cancel` before the body runs; body records `ownerTid` via liftIO, calls
   `PinnedConn.liftIO (Sched.Executor.stop e)`, then calls `recvWithPinned` with controls `{ size := 64,
   deadline := some 1000ms, stop := some stop }` and returns the outcome to `cb`. After `.step` returns (body
   parked on its commit) caller records `readyPendArmed` and `readyWaiterArmed`; after completion records the
   outcome.
3. `take` — close publication takes the parked registration before ready stop/cancel settle: controls
   `{ size := 64, deadline := some 1000ms, stop := some stop }`, scheduled `HarnessClock`, synthetic ctx token
   `ctxTok`. Body parks; caller records `takePendArmed`/`takeWaiterArmed`, calls `Sched.Executor.stop e`,
   then fires the stop handle via `Task.Task.cancel stop ... ()` and `ctxTok` via `Task.Task.cancel` on a
   public handle, immediately records `takePendAfterCancel`/`takeWaiterAfterCancel`/`takeStopTokenSet`/
   `takeCtxTokenSet`, calls `HarnessClock.advance hc` (`takeAdvanceAfter`), writes late payload `own4b-late`
   (`takeLateWrite`), awaits completion, records `takePendAfter`/`takeWaiterAfter`; body returns the outcome to
   `cb`.
4. `explicit` — explicit connection close: body records `ownerTid` via liftIO, calls public
   `PinnedConn.close pc`, then calls `recvWithPinned` with default controls and returns the outcome to `cb`;
   caller records `explPendAfter`.
5. `rw` — read wins then owner close: default controls; caller writes payload `own4b-rw` (8 bytes) after body
   parks; body records the data outcome/count via liftIO, signals `resDone`, waits gate; helper calls
   `Sched.Executor.stop e`, records `rwAfterClose` (settlement count after close), signals gate; body returns
   the outcome to `cb`; `cb` records `rwExit`/`rwResumeTid`; caller records `rwResumeTid`.

**Then.** Affirmative controls first: `ownerTid`, `callerTid` and all `*ResumeTid` present and equal
(`ownerTid = callerTid = parkedResumeTid = readyResumeTid = takeResumeTid = explResumeTid = rwResumeTid`);
all `*Exit = done`; `parkedClass = error`, `parkedErrKind = closed`, `parkedErrDetailLen = 0`,
`parkedCount = 1`, `parkedPendAfter = 0`, `parkedLateWrite = 1`; `readyClass = error`,
`readyErrKind = cancelled`, `readyErrDetailLen = 0`, `readyCount = 1`, `readyPendArmed = 0`,
`readyWaiterArmed = 0` (the ready stop settled `.cancelled` through the retained admitted-lane registration
with no timer/observer armed; owner close already published does not yield `.closed` inline from an admitted
lane — limit below); `takePendArmed > 0`, `takeWaiterArmed >= 1`, `takeClass = error`,
`takeErrKind = closed`, `takeErrDetailLen = 0`, `takeCount = 1`, `takePendAfterCancel = 0`,
`takeWaiterAfterCancel = 0`, `takeStopTokenSet = 1`, `takeCtxTokenSet = 1`, `takePendAfter = 0`,
`takeWaiterAfter = 0`, `takeAdvanceAfter = 0`, `takeLateWrite = 1` (once close took the registration, ready
stop/cancel could not replace `.closed`; timer retired); `explClass = error`, `explErrKind = io`,
`explErrDetailLen > 0`, `explCount = 1`, `explPendAfter = 0` (explicit connection close observes the read-path
`.error (.io detail)`, not `.closed`); `rwClass = data`, `rwLen = 8`, `rwSize = 64`,
`rwHex = hex("own4b-rw")`, `rwCount = 1`, `rwAfterClose = 1` (read completion won; later owner close inert).

**Why.** The owner's close (`Sched.Executor.stop`) must settle a parked or registration-taken receive
`.error .closed` once and retire timers/observers; an admitted-lane post-close ready stop settles
`.error .cancelled`; an explicit `PinnedConn.close` observes the read-path `.error (.io ...)`; and a read that
wins keeps its data against a later owner close.

**Record line:**
```
record:pinnedOwnerLane|case=OWN4b|ownerTid=<n|none>|callerTid=<n|none>|parkedResumeTid=<n|none>|parkedClass=<data|eof|none|error>|parkedErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|parkedErrDetailLen=<n>|parkedCount=<n>|parkedPendAfter=<n>|parkedLateWrite=<0|1>|parkedExit=<done|lost|refused>|readyResumeTid=<n|none>|readyClass=<data|eof|none|error>|readyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|readyErrDetailLen=<n>|readyCount=<n>|readyPendArmed=<n>|readyWaiterArmed=<n>|readyExit=<done|lost|refused>|takePendArmed=<n>|takeWaiterArmed=<n>|takeResumeTid=<n|none>|takeClass=<data|eof|none|error>|takeErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|takeErrDetailLen=<n>|takeCount=<n>|takePendAfterCancel=<n>|takeWaiterAfterCancel=<n>|takeStopTokenSet=<0|1>|takeCtxTokenSet=<0|1>|takePendAfter=<n>|takeWaiterAfter=<n>|takeAdvanceAfter=<0|1>|takeLateWrite=<0|1>|takeExit=<done|lost|refused>|explResumeTid=<n|none>|explClass=<data|eof|none|error>|explErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|explErrDetailLen=<n>|explCount=<n>|explPendAfter=<n>|explExit=<done|lost|refused>|rwResumeTid=<n|none>|rwClass=<data|eof|none|error>|rwHex=<hex>|rwLen=<n>|rwSize=<n>|rwCount=<n>|rwAfterClose=<n>|rwExit=<done|lost|refused>|done=1
```

**Reachability / Base observation.** `new surface` at `d90ca0e` — common base observation above.
Parked/taken `.closed` and explicit-close `.io` are reachable at the public boundary; the non-admitted "ready
close refused inline" start state is not publicly reachable for `recvWithPinned` (limit below), and the
admitted-lane post-close ready-stop outcome is pinned as `.cancelled` (`ready`).

### Direct receive scenario limits

1. **Absent-lane refusal is not reachable at the public boundary.** Every public `Pinned` execution route
   constructs a firing-lane identity for the body (`Pinned.start`/`startOn`, `serveGroupCarriers`,
   `connectPinned`, `PinnedConn.route.run`), and the `Pinned` token has no public constructor, eliminator, or
   run-with-env; no public entry supplies a `Pinned` computation with an absent firing lane. The absent-lane
   branch is checked by source inspection only; OWN2c pins the reachable foreign-lane refusal (a body on
   another executor naming a captured connection). The same condition applies to the required "absent" half of
   the owner-lane check.
2. **Admitted-lane post-close owner close does not settle `.closed` inline.** `Executor.onStopItem` retains a
   post-stop registration from an admitted lane (`Executor.callerIsAdmitted` is true for every public Pinned
   step on the owner executor's lane), so a call started after the owner executor already published its close
   from an admitted lane gets a retained registration, not `none`; `.error .closed` is pinned when the close
   took an already-installed registration (parked close; close published before ready stop/cancel could
   commit) and the admitted-lane post-close ready-stop path is pinned as `.error .cancelled` (OWN4b `ready`).
   The non-admitted "ready close refused inline" start state cannot be staged through public Pinned routes
   (a foreign-lane body is refused `.io` by the lane check first) and is stated as a limit; no scenario claims
   `.error .closed` for that start state. Existing `recvWith?` `PR-e` covers the non-admitted ready path
   through its public `.step` boundary.
3. **Ready `ctx.cancel` is reached through the same pinned continuation.** A public Pinned body cannot be
   started with an already-cancelled context token (its dial/entry would park under the cancelled token and
   never resume), so OWN4a/OWN4b-style ready `ctx.cancel` observations call `recvWithPinned` a second time in
   the continuation of the first call whose parked cancellation has set the token; the second call observes
   `ctx.cancel` already set and returns `.error .cancelled` with no read submitted and no timer armed. No claim
   is made about starting a fresh Pinned body with a pre-set context token.
4. **No lossless-cancelable receive promise.** Withdrawing the Lean read registration makes a later completion
   inert and retires any timer/stall slot, but a native libuv read request already accepted by a loop cannot
   be recalled; a later native completion is consumed into a discarded outcome. The scenarios assert late
   events do not produce a second settlement (`count = 1`, after-late counts unchanged) and do not assert byte
   preservation after cancellation. OWN2c's queued owner payload preservation is for a refusal that submitted
   no read, not a cancellation promise.
5. **One read per call; no hidden retry/accumulation.** A short read is returned as data; late bytes require a
   separate call. OWN2a pins the short payload exactly and reads the late payload only in the separate fence
   call with the first count unchanged; OWN3a pins blank expiry mapping to outer `none` (never `.deadline`),
   not a retry loop.
6. **Explicit `PinnedConn.close` vs owner close.** Explicit `PinnedConn.close` does not take owner-stop
   registrations; a subsequent default-control receive observes `.error (.io detail)` with a non-empty carrier
   description (read-path/close refusal), not `.error .closed`; `.error .closed` is the owner-stop-registration
   close settlement (`Sched.Executor.stop`). OWN4b pins both; exact detail text is not asserted, only
   `ErrKind = io` and `ErrDetailLen > 0`.
7. **Owner-lane identity observation.** Continuation TID equalities use `IO.getTID` on the single-thread
   `Runtime.runFresh` caller driver (and the route worker-0 carrier TID in OWN2c); they demonstrate the
   continuation stays on the connection's owner lane for these single-lane episodes, not a general scheduling
   or placement guarantee. No live clock, elapsed sleep, language model, HTTP, TLS, non-loopback address, or
   private state is used.
8. **No reader-facing docs/pin assertions.** These scenarios do not read `docs/`, `AGENTS.md`, CIG4/DM6/MD7,
   or `tests/formal-impact-*`; documentation and pin updates are deferred. No `recvWithPinned`
   `Awaitable`/machine-op classification is promised; it is a Pinned monad operation returning the typed
   outcome as a value. Existing `recvWith?` observable behavior is preserved (`PR-a`–`PR-i` green); generic
   default-control path differences are resource-only and not asserted by these behavior scenarios.
9. **Fresh harness clock per branch/episode.** Each branch/episode that arms timers uses a fresh
   `Runtime.HarnessClock` on a fresh `runFresh` loop; the swept branch repeats the existing controlled-receive
   harness attachment handshake and 10 ms marker so no live clock/timer is used. `HarnessClock.pending` counts
   the harness clock's remote/wheel markers; the same-run armed scheduled controls (`scDataPendArmed`,
   `scStallPendArmed`, `genPendArmed`, `takePendArmed`, etc.) establish that the pending/waiter detectors are
   non-vacuous before zero pending/waiter absence assertions.

## Direct pinned send contract (PinnedConn.sendOnDeliverRoute / sendAllOnDeliverRoute)

`LeanIn.Runtime.PinnedConn.sendOnDeliverRoute (pc : PinnedConn) (data : ByteArray) :
Pinned (Except LeanIn.Net.Error Unit)` and `LeanIn.Runtime.PinnedConn.sendAllOnDeliverRoute (pc : PinnedConn)
(chunks : Array ByteArray) : Pinned (Except LeanIn.Net.Error Unit)` run a direct send or vectored sendAll in the
calling `Pinned` step on the connection's owner lane and return the typed outcome as the pinned value. They add no
`placeOn`, no compiled machine, no `awaitOp`, no `Join` cell or task await and no `Awaitable`/machine-op form. Their
outcomes are `.ok ()` for a completed write, `.error (.io ...)` for a raw write or loop failure, registration-ticket
exhaustion, a refused submission, or an absent/foreign owner-lane refusal before any socket submission,
`.error .closed` for the owner-stop settlement, and `.error .cancelled` for the calling step's `ctx.cancel`
cancellation token. An empty buffer or empty chunks array settles `.ok ()` once on the calling owner-lane step as an
explicit no-op after the owner-lane check and before any stop registration or write submission; a non-empty array of
zero-length chunks follows the normal write path. Each call is one submission in program order with no hidden
coalescing, reordering, retry or resend. Existing `sendAsync`, `sendAllAsync`, `send` and `sendAll` keep their
signatures and behavior.

### Common fixture extension, mock/fake shape, harness pattern, and record rules

**Caller boundary.** A public Lean caller in a temporary executable compiled from
`tests/pinned-owner-lane/OWN5-caller.lean` and linked with the unchanged in-process peer fixture
`tests/pinned-owner-lane/OWN1-peer.c` (compiled from the same source into temporary scratch). It uses only public
`LeanIn.Runtime`, `LeanIn.Sched`, `LeanIn.Task`, and `Std` operations: `Runtime.PinnedConn.sendOnDeliverRoute`,
`Runtime.PinnedConn.sendAllOnDeliverRoute`, `Runtime.PinnedConn.awaitLeaf`, `Runtime.PinnedConn.liftIO`,
`Runtime.PinnedConn.close`, `Runtime.PinnedConn.send`, `Runtime.PinnedConn.sendAll` (if used as a compiled/shape
contrast only), `Runtime.connectPinned`, `Runtime.loopback`, `Runtime.runFresh`, `Runtime.serveGroupCarriers`,
`Runtime.sharedPush`, `Runtime.ownerIdentities`, `Runtime.Carriers.tids`, `Runtime.Pinned.start`,
`Runtime.Pinned.spawn`, `Runtime.Pinned.cancel`, `Runtime.PinnedEntry.await`, `Runtime.Pinned.handle`,
`Sched.Executor.newMetered`, `Sched.Executor.stop`, `Sched.Executor.metrics`, `Sched.Executor.ownerToken`,
`Sched.Executor.ownerStop`, `Sched.Executor.workerId`, `Sched.Executor.tryPushPinnedRaw`, `LeanIn.Task.Ctx.at`,
`LeanIn.Task.Local`, `LeanIn.Task.Cancel.new`/`isSet`, `LeanIn.Task.Task.mk`/`Task.cancel`,
`LeanIn.Task.Join.new`/`resolveFirst?`/`onReady`/`waiterCount`, `LeanIn.Task.Async` helpers (`ofIO`, `await`),
`LeanIn.Task.Item.ofAction`, `IO.getTID`, `IO.asTask`, and one-shot `Std.Mutex`/`Std.Condvar` fixture events.
`PinnedConn.awaitLeaf` may be used solely as a public parking/continuation gate whose stored `LeafResult` resume is
invoked by the same run to let the owner lane continue; its register callback performs bookkeeping. No private
queue, environment, route table, flag, closed word, raw socket, or test hook is read; no private source is called.

**Mock/fake shape.** One in-process raw loopback TCP fixture from the unchanged `OWN1-peer.c` on `127.0.0.1`
with an ephemeral port (`ol_peer_start`, `ol_peer_write`, `ol_peer_shutdown`, `ol_peer_abort`,
`ol_peer_close`, `ol_peer_read_all_hex`, `ol_peer_last_eof`) plus the routed-handler form
`Runtime.serveGroupCarriers` on a fresh one-worker metered executor and outbound `ol_peer_connect` to the route
port. Each connection episode uses a fresh one-worker metered executor (and a fresh `Runtime.runFresh` caller for
the `connectPinned` episodes); routed episodes drive the owner carrier from the route's own carrier thread while
the off-carrier caller/coordinator reads events or drains the peer. Synchronization uses one-shot
`Std.Mutex`/`Std.Condvar` events, public `Task.Join` cells, owner-lane `Task.Item.ofAction` fences pushed through
`Sched.Executor.tryPushPinnedRaw`, and `Std.Mutex` cells for public `awaitLeaf` resume handles. No live clock,
timer, deadline, elapsed sleep, external network, non-loopback address, language model, HTTP or TLS is used. A
watchdog (`timeout`) only bounds a hang and is never the `Then`. Peer drains for the `connectPinned` episodes run
after the `Runtime.runFresh` driver returns, so the driver loop that owns the connection transport is free to
process its close before the peer reads to EOF; a blocking peer read inside the driver step would stall that loop.

**Large parked payloads.** For parked write-staging episodes the caller builds a fixed large payload of
`16 * 1024 * 1024` bytes (`16777216`) of a repeated byte (`'a'`, `'c'`, `'d'` as named below) in a fresh local
`ByteArray`/chunks value. The peer does not read until the scenario's drain point, so the write remains pending;
the owner-lane fence after the submitting step proves the submission step has run and parked before the
coordinator acts. The payload is never printed; only length, fixed head/tail hex samples and a uniform-byte bit
are recorded. The `16 MiB` size is chosen to exceed ordinary loopback send/receive socket buffers; if a host
buffers the entire payload and the write completes before the fence, the scenario reports that observed non-parked
outcome as its own `Then` failure (exit 1), not a setup error.

**Record rules.** Every scenario invocation prints exactly one line starting
`record:pinnedOwnerLane|case=<selected id>|...|done=1` on stdout; no other stdout line. The shell loader checks
prefix/case/exact key order/exact key count/final `done=1`, rejects missing/repeated/extra/malformed records and
fields as exit 2, and runs a shell subshell self-test before parsing the real record (failure exit 2). The common
grammar is extended as follows:

- `*Result` is one of `ok|error|none` (`ok` = `.ok ()`, `error` = `.error e` with the accompanying `*ErrKind`
  and `*ErrDetailLen`, `none` = not observed). `*ErrKind` keeps
  `none|connect|dns|deadline|cancelled|busy|closed|io`; `*Exit` keeps `done|lost|refused`; `*Settlement` keeps
  `none|refused|completed|failed|cancelled|laneStopped`; `*Kind` keeps `none|userError|other`.
- Full payload `*Hex` fields are lower-case `[0-9a-f]*` paired with a decimal `*Len`; the shell asserts
  `hex length == 2 * len`. Fixed-size sample fields named `*HeadHex`/`*TailHex` are lower-case hex for the exact
  fixed head/tail byte strings and are asserted equal to the shell-computed expected hex (`expected_hex_of`)
  rather than paired with their own length field.
- `*Uniform` fields are `0|1`; the caller sets `1` only when every byte of the named middle fill region equals the
  expected repeated byte. Counters, lengths, sizes and detail lengths are non-negative decimal; `*Tid` fields are
  optional (`none` or a non-negative decimal; assertions require a present decimal and numeric equality); `*Text`
  fields never contain `|` or newline (caller flattens); every record ends `done=1`.
- Shell assertions check affirmative/present observations, nonzero counts/detail lengths, armed controls and
  successful outcomes before absence/inertness assertions (empty peer, zero counters, late counts unchanged).
  Numeric relations use `-eq`/`-gt`/`-ne`/`-lt` on parsed named fields, not string token presence; relations bind
  both operands to their named fields (for example peer head/tail against the caller's constructed head/tail, or
  peer hex against the exact combined payload expected byte string).

**Per-scenario field validators.** The shell loader applies these exact domain checks before assertions:

- **OWN5:** `check_nat_or_none` on `emptyCallerTid`, `emptyOwnerTid`, `emptyByteContTid`, `emptyVecContTid`,
  `ownerTid`, `metric0Tid`, `foreignCallerTid`, `foreignBodyTid`, `foreignContTid`, `zeroChunkContTid`,
  `send1ContTid`, `sendAllContTid`, `ownerByteEmptyContTid`, `ownerVecEmptyContTid`; `check_result` on
  `emptyByteResult`, `emptyVecResult`, `foreignNonEmptyResult`, `foreignEmptyByteResult`, `foreignVectoredResult`,
  `foreignEmptyChunksResult`, `zeroChunkResult`, `send1Result`, `sendAllResult`, `ownerByteEmptyResult`,
  `ownerVecEmptyResult`; `check_err_kind` on `foreignNonEmptyErrKind`, `foreignEmptyByteErrKind`,
  `foreignVectoredErrKind`, `foreignEmptyChunksErrKind`; `check_nat` on `emptyByteCount`, `emptyVecCount`,
  `foreignCount`, `foreignNonEmptyDetailLen`, `foreignEmptyByteDetailLen`, `foreignVectoredDetailLen`,
  `foreignEmptyChunksDetailLen`, `zeroChunkCount`, `send1Count`, `sendAllCount`, `ownerByteEmptyCount`,
  `ownerVecEmptyCount`, `send1CountAfterLater`, `sendAllCountAfterLater`, `emptyPeerLen`, `send1Len`, `sendAllLen`,
  `peerLen`; `check_hex` on `emptyPeerHex`, `send1Hex`, `sendAllHex`, `peerHex`; `check_bit` on `emptyPeerEof`,
  `peerEof`; `check_exit` on `emptyExit`; `check_settlement` on `foreignSettlement`; `check_done`.
- **OWN6:** `check_nat_or_none` on `closeCallerTid`, `closeOwnerTid`, `stopOwnerTid`, `stopMetricTid`,
  `cancelOwnerTid`, `cancelMetricTid`, `cancelParkedContTid`, `cancelReadyContTid`, `cancelParentResumeTid`;
  `check_result` on `closeByteResult`, `closeAllResult`, `closeEmptyByteResult`, `closeEmptyChunksResult`,
  `cancelParkedResult`, `cancelReadyResult`; `check_err_kind` on `closeByteErrKind`, `closeAllErrKind`,
  `cancelParkedErrKind`, `cancelReadyErrKind`; `check_nat` on `closeByteDetailLen`, `closeAllDetailLen`,
  `closePeerLen`, `cancelParkedDetailLen`, `cancelParkedCount`, `cancelReadyDetailLen`, `cancelReadyCount`,
  `cancelParkedCountAfterReady`, `cancelParkedCountFinal`, `cancelReadyCountFinal`; `check_bit` on
  `stopSendStarted`, `stopFence`, `cancelParentResume`, `cancelDone`, `closePeerEof`; `check_kind` on
  `stopRouteKind`; `check_text` on `stopRouteText`; `check_exit` on `closeExit`; `check_hex` on `closePeerHex`;
  `check_done`.
- **OWN7:** `check_nat_or_none` on `vecCallerTid`, `vecOwnerTid`, `vecContTid`, `dropOwnerTid`, `dropMetricTid`,
  `dropContTid`, `dropParentResumeTid`, `nativeOwnerTid`, `nativeMetricTid`, `nativeContTid`,
  `nativeParentResumeTid`; `check_result` on `vecResult`, `dropResult`, `nativeResult`; `check_err_kind` on
  `nativeErrKind`; `check_nat` on `vecCount`, `vecSentLen`, `vecPeerLen`, `dropSentLen`, `dropCount`,
  `dropAllocRuns`, `dropPeerLen`, `dropCountFinal`, `nativeSentLen`, `nativeDetailLen`, `nativeCount`,
  `nativePeerLen`, `nativeCountFinal`; `check_hex` on `vecSentHex`, `vecPeerHex`, `dropSentHeadHex`,
  `dropSentTailHex`, `dropPeerHeadHex`, `dropPeerTailHex`, `nativeSentHeadHex`, `nativeSentTailHex`,
  `nativePeerHeadHex`, `nativePeerTailHex`; `check_bit` on `vecPeerEof`, `dropSentUniform`, `dropParentResume`,
  `dropPeerUniform`, `dropDone`, `nativeSentUniform`, `nativeParentResume`, `nativePeerUniform`, `nativeLateFence`,
  `nativeDone`; `check_exit` on `vecExit`; `check_done`.
- **OWN9:** `check_nat_or_none` on `ownerTid`, `metric0Tid`, `foreignCallerTid`, `foreignBodyTid`,
  `zeroChunkContTid`, `emptyByteContTid`, `directSendContTid`, `directSendAllContTid`, `pinnedSendContTid`,
  `pinnedSendAllContTid`; `check_settlement` on `foreignSettlement`; `check_result` on
  `foreignNonEmptyResult`, `foreignEmptyByteResult`, `foreignVectoredResult`, `foreignEmptyChunksResult`,
  `zeroChunkResult`, `emptyByteResult`, `directSendResult`, `directSendAllResult`, `pinnedSendResult`,
  `pinnedSendAllResult`; `check_err_kind` on `foreignNonEmptyErrKind`, `foreignEmptyByteErrKind`,
  `foreignVectoredErrKind`, `foreignEmptyChunksErrKind`; `check_nat` on `foreignCount`,
  `foreignNonEmptyDetailLen`, `foreignEmptyByteDetailLen`, `foreignVectoredDetailLen`,
  `foreignEmptyChunksDetailLen`, `zeroChunkCount`, `emptyByteCount`, `directSendCount`, `directSendAllCount`,
  `pinnedSendCount`, `pinnedSendAllCount`, `directSendLen`, `directSendAllLen`, `pinnedSendLen`,
  `pinnedSendAllLen`, `peerLen`, `directSendCountAfterLater`, `directSendAllCountAfterLater`,
  `pinnedSendCountAfterLater`, `pinnedSendAllCountAfterLater`; `check_hex` on `directSendHex`,
  `directSendAllHex`, `pinnedSendHex`, `pinnedSendAllHex`, `peerHex`; `check_bit` on `peerEof`; `check_done`.
- **OWN10:** `check_nat_or_none` on `ownerTid`, `metric0Tid`, `foreignCallerTid`, `foreignBodyTid`,
  `zeroChunkContTid`, `emptyByteContTid`, `vecContTid`, `closeCallerTid`, `closeOwnerTid`, `stopOwnerTid`,
  `stopMetricTid`, `cancelOwnerTid`, `cancelMetricTid`, `cancelContTid`, `cancelParentResumeTid`;
  `check_settlement` on `foreignSettlement`; `check_result` on `foreignNonEmptyResult`, `foreignEmptyByteResult`,
  `foreignVectoredResult`, `foreignEmptyChunksResult`, `zeroChunkResult`, `emptyByteResult`, `vecResult`,
  `closeResult`, `closeAllResult`, `closeEmptyByteResult`, `closeEmptyChunksResult`, `cancelResult`;
  `check_err_kind` on the four foreign kinds plus `closeErrKind`, `closeAllErrKind`, `cancelErrKind`;
  `check_nat` on `foreignCount`, the four foreign detail lengths, `zeroChunkCount`, `emptyByteCount`, `vecCount`,
  `vecSentLen`, `vecPeerLen`, `vecCountAfterLater`, `closeDetailLen`, `closeAllDetailLen`, `closePeerLen`,
  `cancelDetailLen`, `cancelCount`, `cancelSentLen`, `cancelPeerLen`, `cancelCountFinal`; `check_hex` on
  `vecSentHex`, `vecPeerHex`, `closePeerHex`, `cancelSentHeadHex`, `cancelSentTailHex`, `cancelPeerHeadHex`,
  `cancelPeerTailHex`; `check_bit` on `vecPeerEof`, `stopSendStarted`, `stopFence`, `cancelSentUniform`,
  `cancelPeerUniform`, `cancelParentResume`, `cancelLateFence`, `cancelDone`; `check_kind` on `stopRouteKind`;
  `check_text` on `stopRouteText`; `check_done`.

Exit 0: all selected scenario relations hold. Exit 1: the scenario's own `Then`/affirmative relation fails.
Exit 2: setup condition (usage, missing repository file or built tree, build/compile/link failure, peer/route
startup failure, watchdog timeout, caller nonzero exit, missing/repeated/extra/malformed record or field, or
loader self-test failure).

### Common Reachability / Base observation — `new surface` at `ceb8988`

At the nominated base `ceb8988179e93196f99c182677cdea6aacb39cc3`, neither
`PinnedConn.sendOnDeliverRoute` nor `PinnedConn.sendAllOnDeliverRoute` exists under any name. The observation was
taken in an isolated throwaway archive outside the repository, with `OWN5-base-probe.lean` and
`OWN5-base-control.lean` copied into the archive's `tests/pinned-owner-lane/`:

```bash
git -C <repo> archive ceb8988179e93196f99c182677cdea6aacb39cc3 | tar -x -C <fresh mktemp dir>
mkdir -p <base>/tests/pinned-owner-lane
cp tests/pinned-owner-lane/OWN5-base-probe.lean \
   tests/pinned-owner-lane/OWN5-base-control.lean \
   <base>/tests/pinned-owner-lane/
flock -x /tmp/maren-heavy-build.lock -c 'cd <base> && nix develop -c lake build LeanIn'
flock -x /tmp/maren-heavy-build.lock -c 'cd <base> && nix develop -c lake build controls'
flock -x /tmp/maren-heavy-build.lock -c 'cd <base> && cc -shared -fPIC -o <base>/lp-atomic.so .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv'
```

`lake build LeanIn` exited `0` (`Build completed successfully (77 jobs)`); `lake build controls` exited `0`
(`Build completed successfully (151 jobs)`); the `cc -shared` loader command exited `0`.

**Absence evidence (search + public-import elaboration probe).**

- `grep -rn 'sendOnDeliverRoute\|sendAllOnDeliverRoute' LeanIn/` in the archive exited `1` with zero output lines.
- `grep -rnE '(^|[^A-Za-z0-9_])def (sendOnDeliverRoute|sendAllOnDeliverRoute)([^A-Za-z0-9_]|$)' LeanIn/Runtime/Net.lean`
  in the archive exited `1` with zero output lines.
- The public-import elaboration probe
  `lake env lean tests/pinned-owner-lane/OWN5-base-probe.lean` without the interpreter loader exited `1` at the
  import with:

  ```
  tests/pinned-owner-lane/OWN5-base-probe.lean:1:0: error: Could not find native implementation of external declaration 'LeanIn.Runtime.AtomicUInt64.new' (symbols 'lp_leanin_LeanIn_Runtime_AtomicUInt64_new___boxed' or 'lp_leanin_LeanIn_Runtime_AtomicUInt64_new').
  ```

  That is the loader prerequisite, not a name-resolution result. With the loader,
  `lake env lean --load-dynlib=<base>/lp-atomic.so tests/pinned-owner-lane/OWN5-base-probe.lean` exited `1` with:

  ```
  tests/pinned-owner-lane/OWN5-base-probe.lean:3:31: error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.sendOnDeliverRoute`
  tests/pinned-owner-lane/OWN5-base-probe.lean:5:34: error(lean.unknownIdentifier): Unknown constant `LeanIn.Runtime.PinnedConn.sendAllOnDeliverRoute`
  ```

  The probe carries only `import LeanIn.Runtime.Net` and the two `def probe...` bindings; it does not touch private
  state.

**Detector-validity control (separate role, same detectors).** On the same base archive, with the same searches and
public-import/elaboration detector:

- `grep -rn 'PinnedConn\.send\b' LeanIn/` exited `0` with 18 matching lines, including
  `LeanIn/Runtime/Net.lean:3104` (`PinnedConn.requireOwner pc "PinnedConn.send"`) and `LeanIn/Exe/TcpClient.lean:576`.
- `grep -rn 'PinnedConn\.sendAll\b' LeanIn/` exited `0` with matching lines at `LeanIn/Runtime/Net.lean:3111`
  and `LeanIn/Test/Control.lean:1118`.
- `grep -rn 'PinnedConn\.sendAsync' LeanIn/` exited `0` with `LeanIn/Runtime/Net.lean:2984`.
- `grep -rn 'PinnedConn\.sendAllAsync' LeanIn/` exited `0` with `LeanIn/Runtime/Net.lean:3019`.
- `grep -rn 'PinnedConn\.recvOnDeliverRoute' LeanIn/` exited `0` with `LeanIn/Runtime/Net.lean:3034`.
- `lake env lean --load-dynlib=<base>/lp-atomic.so tests/pinned-owner-lane/OWN5-base-control.lean` exited `0` and
  printed:

  ```
  LeanIn.Runtime.PinnedConn.send (pc : LeanIn.Runtime.PinnedConn) (data : ByteArray) : LeanIn.Runtime.Pinned Unit
  LeanIn.Runtime.PinnedConn.sendAll (pc : LeanIn.Runtime.PinnedConn) (data : Array ByteArray) : LeanIn.Runtime.Pinned Unit
  LeanIn.Runtime.PinnedConn.sendAsync (pc : LeanIn.Runtime.PinnedConn) (data : ByteArray) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit
  LeanIn.Runtime.PinnedConn.sendAllAsync (pc : LeanIn.Runtime.PinnedConn) (chunks : Array ByteArray) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit
  LeanIn.Runtime.PinnedConn.recvOnDeliverRoute (pc : LeanIn.Runtime.PinnedConn) (size : UInt64 := 65536) :
    LeanIn.Runtime.Pinned (Option ByteArray)
  ```

This control carries only the detector-validity role; it does not establish absence.

**Equivalent-exposure check (no existing public direct Pinned typed-outcome send/sendAll).** On the same base
archive, public declaration anchors in `LeanIn/Runtime/Net.lean`:

- `sendAsync` at `:2982` (`Task.EAsync LeanIn.Net.Error Unit`) calls `sendAsyncCore` and
  `Io.sendWithdrawable`; it is a plain machine-awaitable operation needing `awaitOp`/a compiled machine or a
  direct `await`/step bridge, not a `Pinned` monad spelling returning a typed outcome as the Pinned value.
- `sendAllAsync` at `:3017` (`Task.EAsync LeanIn.Net.Error Unit`) is the same machine-awaitable shape over
  `Io.sendAllWithdrawable`.
- `recvOnDeliverRoute` at `:3032` is a `Pinned` receive returning `Pinned (Option ByteArray)` with errors on the
  pinned `IO.Error` channel; there is no send counterpart in the base API.
- `send` at `:3102` and `sendAll` at `:3109` are `Pinned Unit` operations calling `Io.send`/`Io.sendAll`, which
  use the connection write-phase/close refusal and throw `IO.Error` on the pinned failure channel; they do not
  return `Except LeanIn.Net.Error Unit` as a value, do not watch `ctx.cancel` for `.cancelled`, and do not expose
  the raw-withdrawable settlement shape.
- `grep -rn 'Pinned (Except LeanIn.Net.Error Unit)' LeanIn/` exited `1` with zero output lines. No public
  declaration under `LeanIn.Runtime` returns `Pinned (Except LeanIn.Net.Error Unit)` for a send or sendAll, and no
  direct Pinned send spelling accepts `ctx.cancel` and owner-stop typed settlement. No reconstructed baseline or
  staged cut is used; the intended boundary is present on the implemented bytes and is pinned green by OWN5–OWN7.

### OWN5 — owner-lane direct send and vectored sendAll: affinity, empty no-op, foreign refusal, exact bytes and order

**Actor.** Two connection episodes executed by one public Lean caller: (a) a `Runtime.connectPinned` body on a
fresh one-worker metered executor over an accepted loopback peer slot; (b) a `Runtime.serveGroupCarriers`
handler on `e1` (one-worker) over one loopback peer connection, plus a foreign public Lean caller in
`Runtime.runFresh` on a separate one-worker executor `e2` running a `Runtime.Pinned.start e2` body naming the
handler's captured `PinnedConn`.

**Boundary.** Public `Runtime.connectPinned`, `Runtime.PinnedConn.sendOnDeliverRoute`,
`Runtime.PinnedConn.sendAllOnDeliverRoute`, `Runtime.PinnedConn.liftIO`, `Runtime.Pinned.start`,
`Runtime.PinnedEntry.await`, `Runtime.serveGroupCarriers`, `Runtime.runFresh`; peer fixture `OWN1-peer.c`
(`ol_peer_start`, `ol_peer_connect`, `ol_peer_read_all_hex`, `ol_peer_last_eof`, `ol_peer_close`).

**Given.** Episode (a): one fresh executor `e0`, loopback listener slot 0, no data written by the peer; body calls
`sendOnDeliverRoute pc ByteArray.empty` and `sendAllOnDeliverRoute pc #[]` once each and returns. Episode (b): fresh
`e1` handler route, one outbound peer slot to the route, handler stores `pc` in a public `Std.Mutex (Option
PinnedConn)` cell and signals `pcReady`, then blocks in `PinnedConn.liftIO (Event.wait foreignDone)` while the owner
carrier is idle; foreign caller on `e2` runs one `Pinned.start e2` body naming the captured `pc` and calls four
operations: non-empty single-buffer send `"own5-forbidden"`, empty `ByteArray` send, non-empty vectored send
`#[ "own5-forbidden-vec".toUTF8 ]`, and empty chunks `sendAllOnDeliverRoute pc #[]`, recording each typed outcome.
After the foreign run returns, the main caller signals `foreignDone`; the owner handler unblocks and calls, in
order: non-empty zero-length chunk array `sendAllOnDeliverRoute pc #[ByteArray.empty]`, single-buffer send payload
`"own5-a-"` (7 bytes), vectored send chunks `#[ "own5-b-".toUTF8, ByteArray.empty, "own5-c".toUTF8 ]` (13 bytes,
concatenation `"own5-b-own5-c"`), then empty single-buffer send and empty chunks send again; records continuation
TIDs and the count after all later calls. Peer does not read until the route closes; main then drains the peer
slot, records exact hex/length/EOF and closes it.

**When.** Episode (a) records `emptyCallerTid`, `emptyOwnerTid`, `emptyPeerHex`/`Len`/`Eof` and `emptyExit`
from the `connectPinned` result. Episode (b) records owner/foreign TIDs, each operation's result/error
kind/detail length/count/continuation TID, `send1Hex`/`Len`, `sendAllHex`/`Len`, `send1CountAfterLater`,
`sendAllCountAfterLater`, and final peer hex/length/EOF after the route task completes. The coordinator waits
for the owner completion signal, stops `e1` with `Sched.Executor.stop e1`, waits the route task, drains the
peer slot with `ol_peer_read_all_hex` (cap 64), closes the peer and records `metric0Tid` from `e1.metrics`
worker 0. In the same episode the foreign body's `Pinned.start` settlement and body/continuation TIDs are
recorded.

**Then.** Affirmative controls first:

- Empty-only episode: `emptyCallerTid`, `emptyOwnerTid`, `emptyByteContTid`, `emptyVecContTid` present and all
  equal; `emptyByteCount = 1`, `emptyVecCount = 1`; `emptyByteResult = ok`, `emptyVecResult = ok`;
  `emptyExit = done`. Peer absence after the calls: `emptyPeerLen = 0`, `emptyPeerHex = ""`,
  `emptyPeerEof = 1` (hex length relation checked).
- Route episode lanes: `ownerTid`, `metric0Tid`, `foreignCallerTid`, `foreignBodyTid`, `foreignContTid`
  present; `ownerTid = metric0Tid`; `foreignBodyTid = foreignCallerTid`; `foreignContTid = foreignCallerTid`;
  `ownerTid != foreignBodyTid`; `foreignSettlement = completed`; `foreignCount = 4`.
- Foreign refusals (all before any socket write, including empties): each of
  `foreignNonEmptyResult`, `foreignEmptyByteResult`, `foreignVectoredResult`, `foreignEmptyChunksResult` is
  `error`; each corresponding `*ErrKind = io`; each corresponding `*DetailLen > 0`.
- Owner-lane continuations and outcomes: `zeroChunkResult = ok`, `zeroChunkCount = 1`,
  `zeroChunkContTid = ownerTid`; `send1Result = ok`, `send1Count = 1`, `send1ContTid = ownerTid`;
  `sendAllResult = ok`, `sendAllCount = 1`, `sendAllContTid = ownerTid`; `ownerByteEmptyResult = ok`,
  `ownerByteEmptyCount = 1`, `ownerByteEmptyContTid = ownerTid`; `ownerVecEmptyResult = ok`,
  `ownerVecEmptyCount = 1`, `ownerVecEmptyContTid = ownerTid`.
- Exact payload/order relations: `send1Len = 7`, `send1Hex = hex("own5-a-")`; `sendAllLen = 13`,
  `sendAllHex = hex("own5-b-own5-c")`; `peerLen = 20`, `peerHex = hex("own5-a-own5-b-own5-c")` (all hex
  length relations checked); `peerEof = 1`.
- Inertness/no-resend: `send1CountAfterLater = 1` and `sendAllCountAfterLater = 1` after the later empty
  calls and submissions; the single peer byte string carries no duplicated payload.

**Why.** Direct Pinned send/sendAll must run on the connection's owner lane with the typed outcome as the
Pinned value and a single owner-lane continuation; a foreign-lane call (including an empty call) must refuse
`.error (.io ...)` before touching the socket; empty ByteArray/chunks are no-ops after the owner-lane check;
a non-empty zero-length chunk array follows the normal path; and exact bytes/order reach the peer with no hidden
coalescing, retry or resend.

**Record line:**
```
record:pinnedOwnerLane|case=OWN5|emptyCallerTid=<n|none>|emptyOwnerTid=<n|none>|emptyByteResult=<ok|error|none>|emptyByteCount=<n>|emptyByteContTid=<n|none>|emptyVecResult=<ok|error|none>|emptyVecCount=<n>|emptyVecContTid=<n|none>|emptyPeerHex=<hex>|emptyPeerLen=<n>|emptyPeerEof=<0|1>|emptyExit=<done|lost|refused>|ownerTid=<n|none>|metric0Tid=<n|none>|foreignSettlement=<none|refused|completed|failed|cancelled|laneStopped>|foreignCallerTid=<n|none>|foreignBodyTid=<n|none>|foreignContTid=<n|none>|foreignCount=<n>|foreignNonEmptyResult=<ok|error|none>|foreignNonEmptyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignNonEmptyDetailLen=<n>|foreignEmptyByteResult=<ok|error|none>|foreignEmptyByteErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignEmptyByteDetailLen=<n>|foreignVectoredResult=<ok|error|none>|foreignVectoredErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignVectoredDetailLen=<n>|foreignEmptyChunksResult=<ok|error|none>|foreignEmptyChunksErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignEmptyChunksDetailLen=<n>|zeroChunkResult=<ok|error|none>|zeroChunkCount=<n>|zeroChunkContTid=<n|none>|send1Result=<ok|error|none>|send1Count=<n>|send1ContTid=<n|none>|send1Hex=<hex>|send1Len=<n>|sendAllResult=<ok|error|none>|sendAllCount=<n>|sendAllContTid=<n|none>|sendAllHex=<hex>|sendAllLen=<n>|ownerByteEmptyResult=<ok|error|none>|ownerByteEmptyCount=<n>|ownerByteEmptyContTid=<n|none>|ownerVecEmptyResult=<ok|error|none>|ownerVecEmptyCount=<n>|ownerVecEmptyContTid=<n|none>|send1CountAfterLater=<n>|sendAllCountAfterLater=<n>|peerHex=<hex>|peerLen=<n>|peerEof=<0|1>|done=1
```

**Reachability / Base observation.** `new surface` at `ceb8988` — common base observation above.

### OWN6 — error precedence and settlement: explicit close, parked owner stop, child cancellation (parked and ready)

**Actor.** Three episodes in the `OWN5-caller` executable, each with a fresh one-worker metered executor and
loopback peer: (a) a `Runtime.connectPinned` body; (b) a `Runtime.serveGroupCarriers` handler on a one-worker
executor with the off-carrier caller acting as coordinator; (c) another served handler with a child spawned by
public `Pinned.spawn` and cancelled by public `Pinned.cancel`, using a public `PinnedConn.awaitLeaf` gate.

**Boundary.** Public `Runtime.connectPinned`, `PinnedConn.sendOnDeliverRoute`,
`PinnedConn.sendAllOnDeliverRoute`, `PinnedConn.close`, `PinnedConn.liftIO`, `PinnedConn.awaitLeaf`,
`Runtime.serveGroupCarriers`, `Runtime.Pinned.spawn`, `Runtime.Pinned.cancel`, `Sched.Executor.stop`,
`Sched.Executor.tryPushPinnedRaw`, `Task.Item.ofAction`, peer fixture `OWN1-peer.c`.

**Given.** (a) `connectPinned` body on executor `ec`: records `closeOwnerTid` via liftIO, calls
`PinnedConn.close pc`, then calls in order `sendOnDeliverRoute pc "own6-close".toUTF8`,
`sendAllOnDeliverRoute pc #[ "own6-close-a".toUTF8, "own6-close-b".toUTF8 ]`, then
`sendOnDeliverRoute pc ByteArray.empty` and `sendAllOnDeliverRoute pc #[]`; returns the tuple of four outcomes
to the connect callback (no `liftIO` after the close) and the peer is drained after the connection closes.
(b) parked owner stop: handler on fresh `es` records `stopOwnerTid` and `stopSendStarted = 1` via liftIO, then
calls `sendOnDeliverRoute pc` with a fresh `16 MiB` ByteArray (all `'a'`) while the outbound peer does not
read. The coordinator waits for `stopSendStarted`, pushes a public owner-lane fence item via
`Sched.Executor.tryPushPinnedRaw es 0 (Task.Item.ofAction (Event.signal stopParkedFence))`, waits for the fence
signal (recording `stopFence = 1`; the handler's step has now submitted and parked), and then calls
`Sched.Executor.stop es`. After the send returns its typed closed outcome, the handler (with no further liftIO,
because the owner route is stopped) throws a pure `IO.userError` carrying the classification text
`"OWN6-stop:err:closed"`, which the route reports as its terminal outcome. The coordinator waits the route task,
closes the peer, and records the route outcome and `stopMetricTid` from `es.metrics` worker 0.
(c) parked and ready context cancellation: handler on fresh `ek` records `cancelOwnerTid`, creates a public
`Std.Mutex` resume cell, spawns a child with `Pinned.spawn` whose body constructs a fresh `16 MiB`
`ByteArray` (all `'a'`), calls `sendOnDeliverRoute pc large`, records the first outcome via liftIO (after the
call returns), then calls `sendOnDeliverRoute pc "own6-ready-cancel".toUTF8` again (the child's context token is
now already set, exercising the ready context-cancellation branch), records that outcome, bumps a count,
records its continuation TID, reads the stored `awaitLeaf` resume from the mutex and invokes it with
`LeafResult.value ()`. After spawning the child, the handler queues an owner-lane fence item through
`Sched.Executor.tryPushPinnedRaw ek 0`, parks in a public `PinnedConn.awaitLeaf` gate whose resume the
coordinator invokes once the fence item runs (the child's first step has submitted and parked before the fence
item), then calls `Pinned.cancel child (IO.userError "own6-cancel")` and waits in `PinnedConn.awaitLeaf pc
(fun resume => store resume in the mutex)`; when resumed it records `cancelParentResume = 1`,
`cancelParentResumeTid`, reads the two recorded counts (after-ready and final), and signals completion before
returning. The coordinator waits for the gate fence, resumes the gate, waits for the completion signal, closes
the peer, stops `ek`, waits the route task and records `cancelMetricTid`. The staged owner-lane order is child
first step (submit and park), gate continuation (issue cancellation), cancellation item, then the parent's
parked continuation; the peer does not read until the scenario ends.

**When.** Episode (a) records close fields and peer hex/len/EOF; episode (b) records stop fields and the route
classification; episode (c) records both cancellation results, counts, continuation TIDs, parent resume field,
counts after the ready second call and after final resume, and route completion.

**Then.** Affirmative controls first:

- Explicit close (a): `closeCallerTid`, `closeOwnerTid` present and equal; `closeExit = done`;
  `closeByteResult = error`, `closeByteErrKind = io`, `closeByteDetailLen > 0`;
  `closeAllResult = error`, `closeAllErrKind = io`, `closeAllDetailLen > 0`;
  `closeEmptyByteResult = ok`, `closeEmptyChunksResult = ok` (empty no-op after the lane check even after
  close); absence: `closePeerLen = 0`, `closePeerHex = ""`, `closePeerEof = 1` (hex length relation checked).
- Parked owner stop (b): `stopOwnerTid`, `stopMetricTid` present and equal; `stopSendStarted = 1`;
  `stopFence = 1`; `stopRouteKind = userError`; `stopRouteText = "OWN6-stop:err:closed"`. The closed outcome
  is the owner-stop registration's `.error .closed`, not the explicit-close `.io` or success.
- Child cancellation, parked and ready (c): `cancelOwnerTid`, `cancelMetricTid` present and equal;
  `cancelParkedResult = error`, `cancelParkedErrKind = cancelled`, `cancelParkedDetailLen = 0`,
  `cancelParkedCount = 1`, `cancelParkedContTid = cancelOwnerTid`; `cancelReadyResult = error`,
  `cancelReadyErrKind = cancelled`, `cancelReadyDetailLen = 0`, `cancelReadyCount = 1`,
  `cancelReadyContTid = cancelOwnerTid`; `cancelParentResume = 1`, `cancelParentResumeTid = cancelOwnerTid`;
  single-settlement/late inertness: `cancelParkedCountAfterReady = 1`, `cancelParkedCountFinal = 1`,
  `cancelReadyCountFinal = 1`; `cancelDone = 1`.

**Why.** Explicit connection close makes a subsequent non-empty direct send/sendAll fail on the write path with
a typed `.error (.io detail)` (non-empty detail), while empty calls remain explicit no-ops; the owner-stop
registration settlement on a parked write is `.error .closed`; a spawned child's parked write cancelled through
its task token, and a subsequent ready call on the already-set context token, each settle `.error .cancelled`
once on the owner lane; and the first winner holds against late completions/cancellation with no resend.

**Record line:**
```
record:pinnedOwnerLane|case=OWN6|closeCallerTid=<n|none>|closeOwnerTid=<n|none>|closeExit=<done|lost|refused>|closeByteResult=<ok|error|none>|closeByteErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|closeByteDetailLen=<n>|closeAllResult=<ok|error|none>|closeAllErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|closeAllDetailLen=<n>|closeEmptyByteResult=<ok|error|none>|closeEmptyChunksResult=<ok|error|none>|closePeerHex=<hex>|closePeerLen=<n>|closePeerEof=<0|1>|stopOwnerTid=<n|none>|stopMetricTid=<n|none>|stopSendStarted=<0|1>|stopFence=<0|1>|stopRouteKind=<none|userError|other>|stopRouteText=<text>|cancelOwnerTid=<n|none>|cancelMetricTid=<n|none>|cancelParkedResult=<ok|error|none>|cancelParkedErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|cancelParkedDetailLen=<n>|cancelParkedCount=<n>|cancelParkedContTid=<n|none>|cancelReadyResult=<ok|error|none>|cancelReadyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|cancelReadyDetailLen=<n>|cancelReadyCount=<n>|cancelReadyContTid=<n|none>|cancelParentResume=<0|1>|cancelParentResumeTid=<n|none>|cancelParkedCountAfterReady=<n>|cancelParkedCountFinal=<n>|cancelReadyCountFinal=<n>|cancelDone=<0|1>|done=1
```

**Reachability / Base observation.** `new surface` at `ceb8988` — section above. Parked owner stop `.closed`,
explicit-close `.io` and parked/ready child-context `.cancelled` are reachable at the public boundary; the
non-admitted "ready owner close refused inline" start state is not reachable at the public Pinned boundary
(limit below), and no scenario claims it.

### OWN7 — vectored chunks exact order/bytes, chunk lifetime, withdrawn native write survival and late-completion inertness

**Actor.** Three episodes in `OWN5-caller`, each with a fresh one-worker metered executor and loopback peer:
(a) a `Runtime.connectPinned` body; (b) a `Runtime.serveGroupCarriers` handler with a spawned child and
public `PinnedConn.awaitLeaf` gates, plus the off-carrier coordinator; (c) another served handler with a
spawned, cancelled child and coordinator-drained peer.

**Boundary.** Public `Runtime.connectPinned`, `PinnedConn.sendAllOnDeliverRoute`, `PinnedConn.sendOnDeliverRoute`,
`PinnedConn.liftIO`, `PinnedConn.awaitLeaf`, `Runtime.Pinned.spawn`, `Runtime.Pinned.cancel`,
`Runtime.serveGroupCarriers`, `Sched.Executor.tryPushPinnedRaw`, `Task.Item.ofAction`, peer fixture
`OWN1-peer.c` (`ol_peer_read_all_hex`, `ol_peer_close`, `ol_peer_last_eof`).

**Given.** (a) vectored normal path: body on fresh executor `ev` constructs local chunks
`#[ "OWN7-a-".toUTF8, ByteArray.empty, "OWN7-b-".toUTF8, ByteArray.empty, "OWN7-c".toUTF8 ]`
(20 bytes concatenated), records their hex/length, calls `sendAllOnDeliverRoute pc chunks` once, records outcome,
count and continuation TID, returns; peer drains after close. (b) accepted vectored write with chunk/buffer
lifetime: route handler on `ed` spawns a child whose body builds local chunks
`#[ "OWN7-drop-head-".toUTF8, ByteArray.empty, <16 MiB of byte 0x64 ('d')>, ByteArray.empty,
"-OWN7-drop-tail".toUTF8 ]` (total `16777246` bytes), records the sent length, fixed 15-byte head/tail hex and
uniform bit, calls `sendAllOnDeliverRoute pc chunks` once, records the outcome and count, then reads the stored
`awaitLeaf` resume and invokes it. The handler pushes an owner-lane fence item after spawning the child via
`Sched.Executor.tryPushPinnedRaw ed 0 (Task.Item.ofAction (...))`; the fence allocates and immediately discards
two fresh 4 MiB byte arrays (incrementing `dropAllocRuns`) and signals `dropParked`, then the handler parks in
`PinnedConn.awaitLeaf pc` storing its resume. The coordinator waits `dropParked` (child submission has run and
parked; local chunks are no longer referenced by the caller), then reads the peer with
`ol_peer_read_all_hex` cap `16777246` while the connection remains open, recording peer length, fixed
head/tail hex and middle uniform-byte bit. After the child completes and invokes the stored resume, the handler
resumes, records parent resume field/TID and final count, signals `dropDone` and returns; coordinator closes the
peer, stops `ed`, waits the route task and records `dropMetricTid`. (c) withdrawn/cancelled native write: route
handler on `en` spawns a child that builds local chunks
`#[ "OWN7-cancel-head-".toUTF8, ByteArray.empty, <16 MiB of byte 0x63 ('c')>, ByteArray.empty,
"-OWN7-cancel-tail".toUTF8 ]` (total `16777250` bytes), calls `sendAllOnDeliverRoute pc chunks` once, and
after it returns records outcome/count/continuation TID, then resumes the handler's parked `awaitLeaf`. After
spawning the child, the handler queues an owner-lane fence item through `Sched.Executor.tryPushPinnedRaw en 0`,
parks in a public `PinnedConn.awaitLeaf` gate whose resume the coordinator invokes once the fence item runs
(the child's first step has submitted and parked before the fence item), then calls
`Pinned.cancel child (IO.userError "own7-cancel")`, parks in another `awaitLeaf` (resume stored), and after
resuming records `nativeParentResume`, its TID, signals `nativeChildDone`, then parks in a further
`awaitLeaf` whose register callback stores the resume in another mutex cell and signals `nativeReady` before
parking. The coordinator waits for the gate fence, resumes the gate, then waits `nativeChildDone` then
`nativeReady` (the child's cancelled settlement and bookkeeping are done and the handler is parked while the
native write is still pending and the peer silent), drains the peer with `ol_peer_read_all_hex` cap `16777250`
while the connection remains open, records peer length/head/tail/uniform, pushes an owner-lane fence item to `en`
worker 0 and waits for its `nativeLateFence` signal after the drain, then invokes the second stored `awaitLeaf`
resume; the handler records the final count, signals `nativeDone`, returns; coordinator closes the peer, stops
`en`, waits the route task and records `nativeMetricTid`.

**When.** Episode (a) records vec fields and peer exact hex/len/EOF. Episode (b) records sent len/head/tail/
uniform, outcome/count/cont TID, `dropAllocRuns`, peer len/head/tail/uniform, parent resume fields, final count
and completion. Episode (c) records sent len/head/tail/uniform, outcome/err kind/detail len/count/cont TID,
parent resume fields, peer len/head/tail/uniform, late fence, final count and completion.

**Then.** Affirmative controls first:

- Vectored exact order/bytes (a): `vecCallerTid`, `vecOwnerTid`, `vecContTid` present and all equal;
  `vecResult = ok`, `vecCount = 1`; `vecSentLen = 20`,
  `vecSentHex = hex("OWN7-a-OWN7-b-OWN7-c")`; `vecPeerLen = 20`,
  `vecPeerHex = hex("OWN7-a-OWN7-b-OWN7-c")`; `vecPeerEof = 1`; `vecExit = done`. Multiple chunks including
  two empty chunks arrive in exact array order with one completion and no coalescing/reordering/resend.
- Accepted vectored write and chunk lifetime (b): `dropOwnerTid`, `dropMetricTid` present and equal;
  `dropSentLen = 16777246`; `dropSentHeadHex = hex("OWN7-drop-head-")` (15 bytes);
  `dropSentTailHex = hex("-OWN7-drop-tail")` (15 bytes); `dropSentUniform = 1`; `dropAllocRuns > 0`;
  `dropResult = ok`, `dropCount = 1`, `dropContTid = dropOwnerTid`; `dropParentResume = 1`,
  `dropParentResumeTid = dropOwnerTid`; `dropPeerLen = dropSentLen`,
  `dropPeerHeadHex = dropSentHeadHex`, `dropPeerTailHex = dropSentTailHex`, `dropPeerUniform = 1`;
  `dropCountFinal = 1`; `dropDone = 1`. The peer sees the complete exact payload after the child's local chunks
  are released and after the owner-lane allocation fence, so the shim-copied block owns the accepted write.
- Cancelled accepted native write (c): `nativeOwnerTid`, `nativeMetricTid` present and equal;
  `nativeSentLen = 16777250`; `nativeSentHeadHex = hex("OWN7-cancel-head-")` (17 bytes);
  `nativeSentTailHex = hex("-OWN7-cancel-tail")` (17 bytes); `nativeSentUniform = 1`;
  `nativeResult = error`, `nativeErrKind = cancelled`, `nativeDetailLen = 0`, `nativeCount = 1`,
  `nativeContTid = nativeOwnerTid`; `nativeParentResume = 1`,
  `nativeParentResumeTid = nativeOwnerTid`; `nativePeerLen = nativeSentLen`,
  `nativePeerHeadHex = nativeSentHeadHex`, `nativePeerTailHex = nativeSentTailHex`, `nativePeerUniform = 1`;
  `nativeLateFence = 1`; `nativeCountFinal = 1`; `nativeDone = 1`. Withdrawing the Lean registration cannot
  recall the accepted native write: the peer still receives the complete exact submitted bytes, while the
  canceled operation settled once and the late completion after the drain fence changes no count and causes no
  resend.

**Why.** Vectored sendAll must submit all chunks as one write in array order, including zero-length chunks,
with no hidden coalescing/reordering/retry/resend; the native shim must copy the bytes/chunks so the caller's
buffers may be dropped after submission; an accepted native write survives cancellation/withdrawal of the Lean
registration and still reaches the peer; and the single first-wins settlement leaves late completions inert.

**Record line:**
```
record:pinnedOwnerLane|case=OWN7|vecCallerTid=<n|none>|vecOwnerTid=<n|none>|vecSentHex=<hex>|vecSentLen=<n>|vecResult=<ok|error|none>|vecCount=<n>|vecContTid=<n|none>|vecPeerHex=<hex>|vecPeerLen=<n>|vecPeerEof=<0|1>|vecExit=<done|lost|refused>|dropOwnerTid=<n|none>|dropMetricTid=<n|none>|dropSentLen=<n>|dropSentHeadHex=<hex>|dropSentTailHex=<hex>|dropSentUniform=<0|1>|dropResult=<ok|error|none>|dropCount=<n>|dropContTid=<n|none>|dropAllocRuns=<n>|dropPeerLen=<n>|dropPeerHeadHex=<hex>|dropPeerTailHex=<hex>|dropPeerUniform=<0|1>|dropParentResume=<0|1>|dropParentResumeTid=<n|none>|dropCountFinal=<n>|dropDone=<0|1>|nativeOwnerTid=<n|none>|nativeMetricTid=<n|none>|nativeSentLen=<n>|nativeSentHeadHex=<hex>|nativeSentTailHex=<hex>|nativeSentUniform=<0|1>|nativeResult=<ok|error|none>|nativeErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|nativeDetailLen=<n>|nativeCount=<n>|nativeContTid=<n|none>|nativeParentResume=<0|1>|nativeParentResumeTid=<n|none>|nativePeerLen=<n>|nativePeerHeadHex=<hex>|nativePeerTailHex=<hex>|nativePeerUniform=<0|1>|nativeLateFence=<0|1>|nativeCountFinal=<n>|nativeDone=<0|1>|done=1
```

**Reachability / Base observation.** `new surface` at `ceb8988` — section above.

### Direct send scenario limits

1. **Absent-lane refusal is not reachable at the public boundary.** Every public `Pinned` execution route
   constructs a firing-lane identity for the body (`Pinned.start`/`startOn`, `serveGroupCarriers`,
   `connectPinned`, `PinnedConn.route.run`), and the `Pinned` token has no public constructor, eliminator, or
   run-with-env; no public entry supplies a `Pinned` computation with an absent firing lane. OWN5 pins the
   reachable foreign-lane refusal (a body on another executor naming a captured connection), including the
   foreign empty calls; the absent-lane half is checked by source inspection only.
2. **Ready post-close owner stop does not settle `.closed` inline.** `Executor.onStopItem` retains a
   post-stop registration from an admitted lane, so OWN6 pins `.error .closed` on the parked owner-stop path
   (the close takes an installed registration); an explicit `PinnedConn.close` is distinct and yields the
   write-path `.error (.io detail)` for non-empty sends, while empty sends remain explicit no-ops after the
   owner-lane check. The non-admitted "ready close refused inline" start state is not reachable through public
   Pinned routes and is not claimed.
3. **Ready context cancellation is reached through the same child continuation.** A public Pinned body cannot
   be started with an already-cancelled context token (its entry would park under the cancelled token), so
   OWN6's ready cancellation is the second `sendOnDeliverRoute` call in the continuation of the first parked
   cancellation whose token is now set; the second call observes `ctx.cancel` already set and returns
   `.error .cancelled` once. No claim is made about starting a fresh Pinned body with a pre-set token. The
   child cancellation uses the public same-owner `Pinned.cancel` request; `Pinned.cancelShared` is the
   cross-lane spelling of the same `Task.cancel` path and is not separately staged because this scenario's
   cancelling step and child share the owner lane.
4. **No lossless-cancelable write promise.** Withdrawing the Lean write registration makes later completion
   callbacks inert, but a native libuv write already accepted by a loop cannot be recalled. The peer may still
   receive the submitted bytes after cancellation or explicit close; OWN7's withdrawn-native-write episode
   pins that accepted bytes still reach the drained peer and that no second settlement or resend occurs. No
   scenario asserts that cancellation prevents bytes from being delivered.
5. **No hidden retry/coalescing/reordering; one submission per call.** A single call is one raw submission in
   program order; zero-length chunks contribute no bytes; a non-empty array of zero-length chunks follows the
   normal write path; a short write is completed by the loop as part of the same submission, with no hidden
   retry or accumulation. OWN5/OWN7 pin exact peer bytes/order and count = 1; OWN7's large parked payloads pin
   no duplicated resend.
6. **Native shim copy, not zero-copy/borrowed-writev.** The shim copies the bytes or all chunks into one owned
   block at submission; the caller's buffers may be dropped after submission. OWN7's drop episode builds
   chunks in a local binding, lets that binding leave scope after the parked submission, runs an owner-lane
   allocation/discard fence, and then requires exact peer bytes; the allocation count is an affirmative
   activity control, not a GC assertion. There is no native zero-copy or borrowed-writev malloc-avoidance
   promise, no general weak-memory proof, and no claim that allocated bytes were observed freed.
7. **Owner-lane identity observation.** Continuation TID equalities compare recorded `IO.getTID` values against
   worker-0 carrier metrics or the single-thread `Runtime.runFresh`/served route owner; they demonstrate the
   continuation stays on the connection's owner lane for these single-lane episodes, not a general scheduling
   or placement guarantee. No live clock, elapsed sleep, language model, HTTP, TLS, non-loopback address, or
   private state is used.
8. **No reader-facing docs/pin assertions.** These scenarios do not read `docs/`, `AGENTS.md`, CIG4/DM6/MD7,
   or `tests/formal-impact-*`; documentation and pin updates are not part of this contract. No
   `Awaitable`/machine-op classification is promised for the direct send operations; they are Pinned monad
   operations returning the typed outcome as a value. Existing `send`, `sendAll`, `sendAsync` and
   `sendAllAsync` signatures and behavior are preserved.
9. **Parked staging uses a fixed large payload and an owner-lane fence.** The 16 MiB payloads are intended to
   exceed ordinary loopback socket buffering while the peer does not read; the owner-lane fence after the
   submitting step orders the coordinator's stop/drain after submission. If a host's socket buffering completes
   the write before the fence, the observed record fails its own parked-write `Then` as exit 1 rather than a
   setup error.
10. **Error detail text is diagnostic except the fixed stop classification.** For `.io` errors the shell asserts
    `ErrKind = io` and `DetailLen > 0` (not the carrier's exact text). For the owner-stop episode the handler's
    own fixed classification text `OWN6-stop:err:closed` is the route's terminal outcome and is asserted exactly.
11. **Parked child cancellation uses a public `awaitLeaf` gate.** A spawn and a cancel issued in the same
    handler step enter the worker's local queue with the newer cancel item first, which would cancel the child
    before its first step runs; OWN6(c) and OWN7(c) therefore queue an owner-lane fence item after spawning the
    child and park the handler in a public `PinnedConn.awaitLeaf` gate whose resume the coordinator invokes once
    the fence item has run. The fence item can only run after the child's first step has submitted and parked,
    so the child's write is pending when the cancel item executes. No private scheduling state is read.
12. **Connect episodes drain the peer after the driver returns.** The `connectPinned` episodes close their
    connection during the body exit step and the `Runtime.runFresh` driver owns the transport loop; the peer's
    blocking read to EOF runs after `Runtime.runFresh` returns so the loop can process the close first.

## Owner-lane eager send fast path (OWN9 / OWN10)

`PinnedConn.sendOnDeliverRoute`, `PinnedConn.sendAllOnDeliverRoute`, `PinnedConn.send` and
`PinnedConn.sendAll` attempt one owner-thread borrowed eager write on the native connection before the
existing queued/stop machinery when the connection is open, the owner route is live, the calling step's
context token is unset and the native per-connection write-order guard admits; a decline, an occupied or
non-admitted state, a partial prefix remainder, explicit close, owner stop or context cancellation preserves
or hands off to the existing engine unchanged. OWN9 and OWN10 pin the caller-visible behavior and a
deterministic callgrind observation over the public-API-only `OWN9-measure` executable. They add no new
consumer API, typed-outcome shape, `Awaitable` instance or machine-op form.

**Focused commands.** After `nix develop -c lake build controls`, run
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN9`,
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN10`,
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN12`,
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN13` and
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN14` (the OWN12/OWN14 selectors also exercise the
new OWN9-measure receive modes below).

### Measurement executable, callgrind parser and symbol map

`tests/pinned-owner-lane/OWN9-measure.lean` is a public-API-only executable built into `mktemp` scratch with
the existing `lake env lean --load-dynlib=... --stdin -c` and `lake env leanc` recipe and `OWN1-peer.o`; no
tracked executable or Lake target is added. Its command is `OWN9-measure measure <N> <mode>` with modes
`direct-byte` (`N` × `sendOnDeliverRoute` 64-byte `0x61` payload), `direct-vector` (`N` ×
`sendAllOnDeliverRoute` chunks `[32 bytes 0x61, ByteArray.empty, 32 bytes 0x61]`), `pinned-byte` (`N` × `send`
64-byte payload), `pinned-vector` (`N` × `sendAll` same chunks), `fallback-control` (`PinnedConn.close`
then `N` × `sendOnDeliverRoute` 64-byte payload on the closed connection), and the receive modes
`recv-fast` (`recvOnDeliverRoute` direct), `recv-q-fast` (`recv?` direct), `recv-with-fast` (default
no-controls `recvWithPinned` direct), `recv-with-query-fast` (`recvWith?` awaited in one `route.run` body),
`recv-async-fast` (`recvAsync` awaited in one `route.run` body), `recv-compiled-with-fast` (compiled
`async def` on a carried `PinnedConn` awaiting `recvWith?`), `recv-compiled-async-fast` (same compiled form for `recvAsync`) and `recv-fallback` (`PinnedConn.close`, one
warm-up `recvWithPinned` requiring `.error .io`, then `N` × `recvOnDeliverRoute` on the closed connection
requiring a pinned error each time). Every
eager receive mode performs one unmeasured size-1 warm-up read through its public API/compiled await, then
`N` measured 8-byte `0x62` reads through its API or inside one wrapper/compiled body, and reports `sent=N`.
Every receive mode, including the seven eager receive modes, drives one `Runtime.connectPinned` body in
`Runtime.runFresh` on a fresh one-worker executor over one `OWN1-peer.c` loopback listener; `Runtime.runFresh`
drives the sole Lean carrier on the calling thread (the peer fixture's accept thread is the only C thread).
The receive body writes one constant N-independent 8192-byte `0x62` peer payload and peer shutdown through the
fixture on slot 0, signals the one-shot gate, waits it, and enters the gated warm-up/read loop. This synchronous
staging puts the peer write strictly before the gate and read loop without a concurrent Lean task-manager
thread, so the callgrind process sees only the deterministic carrier and fixture threads. Each prints one
strict record line `pinnedSendMeasure|n=<N>|mode=<mode>|sent=<okCount>|done=1` (`sent=N` for fast modes,
`sent=0` for fallback-control and recv-fallback) after verifying the received bytes/count relations.
A timeout, nonzero exit, missing or empty `.cg`, missing/repeated/extra/malformed measurement record or
unresolved callgrind function id is a setup error (exit 2); a symbol or call arc absent from a well-formed
`.cg` is the observed value `0`.

The shell runs each measurement in a fresh process under
`valgrind --tool=callgrind --quiet --callgrind-out-file=<scratch>/cg-<tag>.cg <scratch>/OWN9-measure measure <n> <mode>`
with raw `.cg`/logs only in `mktemp` scratch. The parser resolves compressed `fn=`/`cfn=` ids and sums `calls=`
counts into per-symbol totals and caller→callee arcs. The exact discovered symbols pinned in the shell are:
`l_Std_Mutex_new___redArg`, `lean_io_basemutex_new`, `lean_io_basemutex_lock`, `lean_io_basemutex_unlock`,
`pthread_mutex_lock@@GLIBC_2.2.5`, `pthread_mutex_unlock@@GLIBC_2.2.5`, `uv_mutex_lock` (mutex/lock);
`lean_io_condvar_new`, `lean_io_condvar_wait`, `lean_io_condvar_notify_all` (condvar);
`np_ctx_raw_register_t`, `np_ctx_raw_register`, `np_ctx_raw_take_t`, `np_raw_take_t`, `np_uv_ctx_write_t`,
`np_uv_ctx_writev_t`, `np_ctx_direct_write`,
`np_ctx_direct_writev`, `np_ctx_direct_register` (raw/direct);
`lp_leanin_LeanIn_Sched_Executor_OwnerStop_register___boxed`,
`lp_leanin_LeanIn_Sched_Executor_OwnerStop_commitOwner___boxed`,
`lp_leanin_LeanIn_Sched_Executor_OwnerStop_identifies___redArg`,
`lp_leanin_LeanIn_Task_Join_new___redArg`, `lp_leanin_LeanIn_Task_Join_resolveFirst___redArg`,
`lp_leanin___private_LeanIn_Task_Basic_0__LeanIn_Task_Join_deliverWaiters___redArg` (stop/join);
`np_ctx_owner_try_write`, `np_ctx_owner_try_writev`, `uv_try_write` (fast export and try-write); and the
forbidden fast-export call arcs `malloc`, `calloc`, `realloc`, `memcpy`, `__memcpy_chk`, `uv_mutex_lock`,
`uv_async_send`. The record loader, measurement-record loader, callgrind parser and comparison helper are
checked by subshell self-controls before use: missing/repeated/extra/reordered record fields, a non-decimal
count, malformed/empty/no-header/bad-calls/unresolved-id `.cg` files (exit 2), an absent symbol or arc parsed
as `0`, and a wrong count relation (exit 1).

### OWN9 — owner-lane eager fast-path caller and deterministic callgrind/lock/allocation contract

**Actor.** One downstream H1P/H2A-style public Lean caller (`tests/pinned-owner-lane/OWN9-caller.lean`) driving
the public pinned sends over one synchronized in-process loopback peer, plus the fresh-process public-API-only
`OWN9-measure` executable for the callgrind relations and concrete probe.

**Boundary.** Public `PinnedConn.sendOnDeliverRoute`, `PinnedConn.sendAllOnDeliverRoute`, `PinnedConn.send`,
`PinnedConn.sendAll` and `PinnedConn.close` at the compiled caller and peer bytes; callgrind `.cg` symbol
totals and call arcs over the compiled measurement process. No private field, test hook, live clock, external
network or model is reached.

**Given.** One owner-lane served-route handler on a fresh one-worker metered executor `e1` and one foreign
`Runtime.Pinned.start e2` body naming the captured connection on a separate one-worker executor `e2`; one
`OWN1-peer.c` loopback peer on `127.0.0.1`; one-shot `Std.Mutex`/`Std.Condvar` events and owner-lane fences; no
live clock.

**When.** The foreign body runs on `e2` and calls, in order, `sendOnDeliverRoute pc "OWN9-foreign"`,
`sendOnDeliverRoute pc ByteArray.empty`, `sendAllOnDeliverRoute pc #["OWN9-foreign-vec".toUTF8]` and
`sendAllOnDeliverRoute pc #[]`, recording each result, error kind and detail length; after foreign completes
the owner performs, in order, `sendAllOnDeliverRoute pc #[ByteArray.empty]` (non-empty all-zero-length vector),
`sendOnDeliverRoute pc ByteArray.empty` (empty no-op), `sendOnDeliverRoute pc "owner9-direct\n".toUTF8`,
`sendAllOnDeliverRoute pc #["owner9-da\n".toUTF8, ByteArray.empty, "owner9-db\n".toUTF8]`,
`PinnedConn.send pc "owner9-pinned\n".toUTF8` and
`PinnedConn.sendAll pc #["owner9-pa\n".toUTF8, ByteArray.empty, "owner9-pb\n".toUTF8]`, then repeats empty
single/vector calls and records the counts after the later calls; the peer drains after the handler returns.

**Then (caller).** Affirmative relations first: `ownerTid = metric0Tid` present; `foreignCallerTid =
foreignBodyTid` present and distinct from `ownerTid`; `foreignSettlement = completed`; `foreignCount = 4`;
all four foreign outcomes `Result = error`, `ErrKind = io`, `DetailLen > 0`; `zeroChunkResult = ok`,
`zeroChunkCount = 1`, `zeroChunkContTid = ownerTid`; `emptyByteResult = ok`, `emptyByteCount = 1`,
`emptyByteContTid = ownerTid`; all four owner-lane sends `Result = ok`, `Count = 1`,
`ContTid = ownerTid`; exact sent hex/len values (`owner9-direct\n` 14 bytes, `owner9-da\nowner9-db\n` 20,
`owner9-pinned\n` 14, `owner9-pa\nowner9-pb\n` 20) and `peerHex`/`peerLen` equal the exact 68-byte
concatenation `owner9-direct\n` + `owner9-da\nowner9-db\n` + `owner9-pinned\n` + `owner9-pa\nowner9-pb\n`, with
paired hex-length relations and `peerEof = 1`; all four `*CountAfterLater = 1`.

**Then (deterministic callgrind/numeric).** Same-run affirmative fallback control first: records
`fallback-control` N=0 and N=1 have `sent = 0`; the N=1 minus N=0 increment is positive for at least one
pinned mutex, condvar, raw-registry and stop-registration symbol; both fast-export increments are `0`. Fast
probes: `measure 1 direct-byte` has `fastWriteCalls(np_ctx_owner_try_write) = 1`, `uvTryWriteCalls = 1`,
`fastWritevCalls = 0` and every fast-export→forbidden arc `0`; `measure 1 direct-vector` has
`fastWritevCalls = 1`, `uvTryWriteCalls = 1`, `fastWriteCalls = 0` and every fast-export→forbidden arc `0`.
For each of `direct-byte`, `direct-vector`, `pinned-byte`, `pinned-vector` at N=0 and N=1000: every pinned
mutex/condvar/lock symbol and every raw/direct/stop/join symbol has per-send increment `count(N=1000) -
count(N=0) = 0` except the paired raw pthread setup-floor symbols `pthread_mutex_lock@@GLIBC_2.2.5` and
`pthread_mutex_unlock@@GLIBC_2.2.5`, each asserted within the bounded setup-floor relation `-1 <= increment
<= 1` (recorded 221/222 floor; no per-send lock/unlock growth and a per-send regression such as +1000 fails);
the matching fast export increments by `1000`, the other by `0`, `uv_try_write` by `1000`;
fast-export→forbidden arcs are `0` in both runs; each strict record is `n=N|mode=<mode>|sent=N|done=1`.

**Record line.**
```
record:pinnedOwnerLane|case=OWN9|ownerTid=<n|none>|metric0Tid=<n|none>|foreignSettlement=<none|refused|completed|failed|cancelled|laneStopped>|foreignCallerTid=<n|none>|foreignBodyTid=<n|none>|foreignCount=<n>|foreignNonEmptyResult=<ok|error|none>|foreignNonEmptyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignNonEmptyDetailLen=<n>|foreignEmptyByteResult=<ok|error|none>|foreignEmptyByteErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignEmptyByteDetailLen=<n>|foreignVectoredResult=<ok|error|none>|foreignVectoredErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignVectoredDetailLen=<n>|foreignEmptyChunksResult=<ok|error|none>|foreignEmptyChunksErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignEmptyChunksDetailLen=<n>|zeroChunkResult=<ok|error|none>|zeroChunkCount=<n>|zeroChunkContTid=<n|none>|emptyByteResult=<ok|error|none>|emptyByteCount=<n>|emptyByteContTid=<n|none>|directSendResult=<ok|error|none>|directSendCount=<n>|directSendContTid=<n|none>|directSendHex=<hex>|directSendLen=<n>|directSendAllResult=<ok|error|none>|directSendAllCount=<n>|directSendAllContTid=<n|none>|directSendAllHex=<hex>|directSendAllLen=<n>|pinnedSendResult=<ok|error|none>|pinnedSendCount=<n>|pinnedSendContTid=<n|none>|pinnedSendHex=<hex>|pinnedSendLen=<n>|pinnedSendAllResult=<ok|error|none>|pinnedSendAllCount=<n>|pinnedSendAllContTid=<n|none>|pinnedSendAllHex=<hex>|pinnedSendAllLen=<n>|peerHex=<hex>|peerLen=<n>|peerEof=<0|1>|directSendCountAfterLater=<n>|directSendAllCountAfterLater=<n>|pinnedSendCountAfterLater=<n>|pinnedSendAllCountAfterLater=<n>|done=1
```

**Reachability / Base observation.** `red` at the nominated pre-slice base
`494592a7937e45527a676d200f78b5e298e671c5`. In an isolated throwaway archive outside the repository
(`git -C <worktree> archive 494592a7937e45527a676d200f78b5e298e671c5 | tar -x -C <mktemp dir>`), with
`.lake/packages` created and the five test paths (`tests/pinned-owner-lane-contract.{md,sh}`,
`tests/pinned-owner-lane/OWN9-caller.lean`, `OWN9-measure.lean`, `OWN10-caller.lean`) copied in, `lake build
controls` completed `163` jobs (exit 0) and `nix develop -c bash tests/pinned-owner-lane-contract.sh OWN9`
exited `1` with the scenario's own assertion:
`pinned-owner-lane-contract: OWN9 assertion failed: fast single probe fastWriteCalls (value 0, want 1)`.
The fallback-control affirmative control and parser/loader self-controls passed first; the base probes parse
`np_ctx_owner_try_write`/`np_ctx_owner_try_writev` as observed `0` because the fast exports are absent, and
the base non-eager per-send slopes are nonzero (for example `direct-byte` N=0→N=1000 increments:
`l_Std_Mutex_new___redArg` `55→1055`, `lean_io_basemutex_new` `57→1057`, `lean_io_condvar_new` `7→1007`,
`pthread_mutex_lock@@GLIBC_2.2.5` `221→33221`, `np_ctx_raw_register_t` `0→1000`,
`OwnerStop_register___boxed` `0→1000`). On the implemented tree the same command exits `0` and prints the
one validated OWN9 record line; measured head probe counts are `fastWriteCalls = 1`, `uvTryWriteCalls = 1`,
`fastWritevCalls = 0`, all fast-export→forbidden arcs `0`, and the four eager modes have per-send increments
`0` for every pinned mutex/condvar/lock/raw/direct/stop/join symbol except the paired raw pthread setup-floor
symbols `pthread_mutex_lock@@GLIBC_2.2.5` and `pthread_mutex_unlock@@GLIBC_2.2.5`, each asserted within the
bounded setup-floor band `-1 <= increment <= 1` (recorded 221/222 floor), `1000` for the matching fast export
and
`uv_try_write`, with `fallback-control` N=1 minus N=0 increments `+1` for `l_Std_Mutex_new___redArg`/
`lean_io_basemutex_new`/`lean_io_condvar_new`/`np_ctx_raw_register_t`/`OwnerStop_register___boxed` and `+0`
for both fast exports. A recorded setup failure, timeout, missing build, malformed `.cg` or a vacuous pass is
not valid base evidence; no reconstructed cut is used.

### OWN10 — concurrent close/stop/cancel, refused foreign lane, no-resend, zero-length chunks and accepted partial-prefix write residual

**Actor.** The same public Lean caller/peer boundary in synchronized episodes (`tests/pinned-owner-lane/OWN10-caller.lean`,
fresh one-worker metered executor/connection/peer per episode, one-shot gates/fences and no live clock), plus
the concrete same-run eager fast-path probe shared with OWN9 (`OWN9-measure measure 1 direct-byte` under
callgrind).

**Boundary.** Public `PinnedConn.sendOnDeliverRoute`, `PinnedConn.sendAllOnDeliverRoute`, `send`, `sendAll`,
`PinnedConn.close`, `PinnedConn.awaitLeaf`, `PinnedConn.liftIO`, `Runtime.Pinned.spawn`/`cancel`/`start`,
`Runtime.connectPinned`, `Runtime.serveGroupCarriers`, `Sched.Executor.stop`,
`Sched.Executor.tryPushPinnedRaw`, `Task.Item.ofAction`, loopback peer bytes and the callgrind probe.

**Given / When.** Episode A: served route on fresh `e1`, captured `pc`, foreign `Pinned.start e2` body calling
four operations (`sendOnDeliverRoute pc "OWN10-foreign"`, `sendOnDeliverRoute pc ByteArray.empty`,
`sendAllOnDeliverRoute pc #["OWN10-foreign-vec".toUTF8]`, `sendAllOnDeliverRoute pc #[]`), then the owner
calling `sendAllOnDeliverRoute pc #[ByteArray.empty]`, `sendOnDeliverRoute pc ByteArray.empty`,
`sendOnDeliverRoute pc "OWN10-zero\n".toUTF8`,
`sendAllOnDeliverRoute pc #["OWN10-va\n".toUTF8, ByteArray.empty, "OWN10-vb\n".toUTF8]`, repeating later empty
calls and recording the vector count after later; peer drains exact bytes/EOF. Episode B: `connectPinned`
body recording `closeCallerTid`/`closeOwnerTid`, calling `PinnedConn.close pc`, then single `"OWN10-close-byte\n"`,
vector `#["OWN10-close-a\n","OWN10-close-b\n"]`, empty `ByteArray` and empty chunks; peer drained after close
has 0 bytes/EOF. Episode C: served route handler records `stopOwnerTid`/`stopSendStarted`, calls
`sendOnDeliverRoute pc` with a fixed 16 MiB `0x61` ByteArray while the peer does not read; coordinator waits
the start signal, pushes an owner-lane fence via `Sched.Executor.tryPushPinnedRaw es 0 (Task.Item.ofAction ...)`
and waits, then calls `Sched.Executor.stop es`; the send returns `.error .closed` and the handler throws pure
`IO.userError "OWN10-stop:err:closed"`. Episode D: served route handler spawns a child that builds chunks
`["OWN10-cancel-head-", ByteArray.empty, 16 MiB of 0x63, ByteArray.empty, "-OWN10-cancel-tail"]`, records sent
length/head/tail/uniform, calls `sendAllOnDeliverRoute` once and records outcome/count/continuation, then
resumes the handler's parked `awaitLeaf`; coordinator waits the submission fence, calls `Pinned.cancel child`,
waits child done and parent parked, drains the peer while the connection remains open, pushes an owner-lane
late fence and waits, invokes the final resume, and stops the executor.

**Then.** Affirmative relations first: Episode A owner/foreign TIDs present and distinct,
`foreignSettlement = completed`, `foreignCount = 4`, all four foreign outcomes `error/io/detailLen > 0`;
owner `zeroChunkResult = ok`/`zeroChunkCount = 1`/`zeroChunkContTid = ownerTid`;
`emptyByteResult = ok`/`emptyByteCount = 1`/`emptyByteContTid = ownerTid`; `vecResult = ok`/`vecCount = 1`/
`vecContTid = ownerTid`; `vecSentHex/Len` record the exact 29-byte payload
`"OWN10-zero\n" + "OWN10-va\n" + "OWN10-vb\n"`; `vecPeerHex/Len` equal that same concatenation, paired
hex-length relation, `vecPeerEof = 1`, `vecCountAfterLater = 1`. Episode B `closeCallerTid = closeOwnerTid`;
`closeResult = error`/`closeErrKind = io`/`closeDetailLen > 0`; `closeAllResult = error`/`closeAllErrKind = io`/
`closeAllDetailLen > 0`; `closeEmptyByteResult = ok`; `closeEmptyChunksResult = ok`; `closePeerLen = 0`,
`closePeerHex = ""`, `closePeerEof = 1`. Episode C `stopOwnerTid = stopMetricTid`, `stopSendStarted = 1`,
`stopFence = 1`, `stopRouteKind = userError`, `stopRouteText = "OWN10-stop:err:closed"`. Episode D
`cancelOwnerTid = cancelMetricTid`; `cancelResult = error`, `cancelErrKind = cancelled`, `cancelDetailLen = 0`,
`cancelCount = 1`, `cancelContTid = cancelOwnerTid`; `cancelSentLen` equals the shell-computed total of the
fixed labels plus 16 MiB (`16777252`), exact `cancelSentHeadHex`/`cancelSentTailHex`, `cancelSentUniform = 1`;
`cancelPeerLen = cancelSentLen`, exact peer head/tail hex, `cancelPeerUniform = 1`;
`cancelParentResume = 1`, `cancelParentResumeTid = cancelOwnerTid`, `cancelLateFence = 1`,
`cancelCountFinal = 1`, `cancelDone = 1`. Probe: the measurement stdout line is exactly
`pinnedSendMeasure|n=1|mode=direct-byte|sent=1|done=1` (`probeRecordExact = 1`), parsed
`fastWriteCalls = 1`, `uvTryWriteCalls = 1`, `fastToForbiddenArcs = 0`. No assertion uses elapsed time.

**Record line.**
```
record:pinnedOwnerLane|case=OWN10|ownerTid=<n|none>|metric0Tid=<n|none>|foreignSettlement=<none|refused|completed|failed|cancelled|laneStopped>|foreignCallerTid=<n|none>|foreignBodyTid=<n|none>|foreignCount=<n>|foreignNonEmptyResult=<ok|error|none>|foreignNonEmptyErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignNonEmptyDetailLen=<n>|foreignEmptyByteResult=<ok|error|none>|foreignEmptyByteErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignEmptyByteDetailLen=<n>|foreignVectoredResult=<ok|error|none>|foreignVectoredErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignVectoredDetailLen=<n>|foreignEmptyChunksResult=<ok|error|none>|foreignEmptyChunksErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignEmptyChunksDetailLen=<n>|zeroChunkResult=<ok|error|none>|zeroChunkCount=<n>|zeroChunkContTid=<n|none>|emptyByteResult=<ok|error|none>|emptyByteCount=<n>|emptyByteContTid=<n|none>|vecResult=<ok|error|none>|vecCount=<n>|vecContTid=<n|none>|vecSentHex=<hex>|vecSentLen=<n>|vecPeerHex=<hex>|vecPeerLen=<n>|vecPeerEof=<0|1>|vecCountAfterLater=<n>|closeCallerTid=<n|none>|closeOwnerTid=<n|none>|closeResult=<ok|error|none>|closeErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|closeDetailLen=<n>|closeAllResult=<ok|error|none>|closeAllErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|closeAllDetailLen=<n>|closeEmptyByteResult=<ok|error|none>|closeEmptyChunksResult=<ok|error|none>|closePeerHex=<hex>|closePeerLen=<n>|closePeerEof=<0|1>|stopOwnerTid=<n|none>|stopMetricTid=<n|none>|stopSendStarted=<0|1>|stopFence=<0|1>|stopRouteKind=<none|userError|other>|stopRouteText=<text>|cancelOwnerTid=<n|none>|cancelMetricTid=<n|none>|cancelResult=<ok|error|none>|cancelErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|cancelDetailLen=<n>|cancelCount=<n>|cancelContTid=<n|none>|cancelSentLen=<n>|cancelSentHeadHex=<hex>|cancelSentTailHex=<hex>|cancelSentUniform=<0|1>|cancelPeerLen=<n>|cancelPeerHeadHex=<hex>|cancelPeerTailHex=<hex>|cancelPeerUniform=<0|1>|cancelParentResume=<0|1>|cancelParentResumeTid=<n|none>|cancelLateFence=<0|1>|cancelCountFinal=<n>|cancelDone=<0|1>|done=1
```

**Reachability / Base observation.** `red` at the nominated pre-slice base
`494592a7937e45527a676d200f78b5e298e671c5`. In the same isolated archive (five test paths copied, `.lake/packages`
created, `lake build controls` exit 0 with `163` jobs), `nix develop -c bash
tests/pinned-owner-lane-contract.sh OWN10` exited `1` with the scenario's own assertion:
`pinned-owner-lane-contract: OWN10 assertion failed: OWN10 eager probe fastWriteCalls (value 0, want 1)`.
The semantic caller record and its controls held on the base; the shared probe printed its exact record line
and parsed `fastWriteCalls = 0` because the fast export is absent, while the malformed-`.cg`/missing-record
setup checks remained exit 2. On the implemented tree the same command exits `0`, prints the one validated
OWN10 record line, and the probe's parsed values are `fastWriteCalls = 1`, `uvTryWriteCalls = 1`,
`fastToForbiddenArcs = 0`. A setup failure, timeout, missing build or semantic-only vacuous pass is not valid
base evidence; no reconstructed cut is used.

### OWN9/OWN10 scenario limits

1. **No lossless-cancelable write promise; accepted prefix is non-recallable.** A native eager prefix or
   partial write accepted by the connection is not recalled by cancellation, owner stop or explicit close and
   may still reach the peer; OWN10 Episode D pins that the complete fixed submitted byte string reaches the
   drained peer after cancellation while the typed outcome settles once and late completion remains inert. The
   accepted-prefix residual is stated as a limit, not a promise of rollback.
2. **No elapsed-time assertion; watchdog setup-only.** Synchronization uses one-shot events and owner-lane
   fences; the 16 MiB parked payloads assume ordinary loopback socket buffering while the peer does not read.
   If a host buffers the complete payload so a send completes before the fence, the observed record fails its
   own parked-write relation (exit 1), not setup; a watchdog expiry is setup (exit 2).
3. **Callgrind deterministic relations are count relations, not a wall-time or memory-safety proof.**
   Callgrind serializes execution and models no cache hierarchy; the OWN9/OWN10 assertions are exact parsed
   symbol call counts and call arcs after same-side N=0 floor subtraction (every pinned forbidden symbol exact
   zero except the paired raw pthread setup-floor symbols `pthread_mutex_lock@@GLIBC_2.2.5` and
   `pthread_mutex_unlock@@GLIBC_2.2.5`, each asserted within the bounded setup-floor band `-1 <= increment <=
   1`), with the same-run fallback affirmative control showing the lock/raw/stop detectors respond to a
   non-fast send. No threshold, ratio or cross-host claim is made; a malformed `.cg` or missing record is
   setup, never a relaxed count.
4. **Foreign-lane refusal and absent-lane limit.** A foreign lane is staged through a separate-executor
   `Pinned.start` body naming the captured connection; the absent-lane half remains unreachable at the public
   boundary as in the direct-send limits. Empty calls from the foreign lane refuse `.error (.io ...)` before
   any socket work, including the empty no-op cases.
5. **Eager-path scope.** The deterministic zero slopes (with the bounded setup-floor band for the paired raw
   pthread symbols `pthread_mutex_lock@@GLIBC_2.2.5` and `pthread_mutex_unlock@@GLIBC_2.2.5`) cover the four
   pinned send APIs over an open
   owner-lane connection with the native guard admitting; `sendAsync`/`sendAllAsync` and explicit-close,
   stop, cancel, partial-prefix fallback transitions retain their existing path and are not claimed to take
   the eager route. The fallback control `fallback-control` exercises the closed-connection non-fast path as
   the same-run detector control.
6. **No reader-facing docs/pin assertions by OWN9/OWN10.** These runtime scenarios read no `docs/`,
   `AGENTS.md`, CIG4/DM6/MD7 or `tests/formal-impact-*`; documentation and pin updates remain separate
   selectors.

## Owner-lane direct receive fast path (OWN12)

`PinnedConn.recvOnDeliverRoute` and `PinnedConn.recv?` take the owner-lane direct raw read path through
`Io.recvRaw` when the connection's owner delivery route is open. Default no-controls `recvWithPinned` /
`recvWith?` take the matching owner-lane admission through `fastControlledRecv -> Io.recvWithdrawable`;
`recvAsync` calls `Io.recvWithdrawable` directly with its own mutex/condvar arbiter and its underlying read
can take the same owner-lane admission. A decline (foreign/closed/busy/stopped), a timed or stall receive,
a direct view, or an awaited Join receive (`Conn.recv`/`PinnedConn.recv`) keeps the existing
ticketed/general path; a stop-only no-deadline controlled receive uses `generalControlledRecv`, whose
`deadline = none` arm calls `Io.recvWithdrawable` and may still take the owner-read fast path, and
`recvAsync`'s own withdrawal uses `np_ctx_owner_read_take` for an admitted read. All surfaces keep the same
ticket and error voices. OWN12 pins the caller-visible behavior and the eager-path callgrind evidence over
the public-API-only `OWN9-measure` receive modes. No public API, signature, typed-outcome shape or semantic
change is made.

**Focused commands.** After `nix develop -c lake build controls`, run
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN12`. The measurement modes can be invoked
directly as `OWN9-measure measure <N> <mode>` with `mode` in `recv-fast | recv-q-fast |
recv-with-fast | recv-with-query-fast | recv-async-fast | recv-compiled-with-fast |
recv-compiled-async-fast | recv-fallback` (the shared warm-up staging and full mode/slope contract live in
OWN14 below).

**Actor and boundary.** A downstream Lean server-engine consumer supplying a public
`PinnedConn -> Pinned Unit` handler through `Runtime.serveGroupCarriers` (one worker, bounded `count? = some 1`
per episode) and a same-host raw loopback TCP peer from `OWN1-peer.c`, plus for the foreign-refusal episode a
second metered executor with a `Runtime.Pinned.start` body. Public surfaces only:
`Runtime.serveGroupCarriers`, `PinnedConn.recvOnDeliverRoute`, `PinnedConn.recv?`, `PinnedConn.recvWith?`,
`PinnedConn.recvWithPinned`, `PinnedConn.recvAsync`, `PinnedConn.close`, `PinnedConn.liftIO`, `PinnedConn.route`,
`PinnedConn.awaitLeaf`, `Runtime.connectPinned`/`Pinned.start`/`PinnedEntry.await`, `Sched.Executor.stop`,
`Task.Join`/`Task.Task`/`Task.Cancel`, `Runtime.HarnessClock` (never advanced or read for ordering),
`Runtime.sharedPush`, and the peer's own observed state. No private field, queue, registry, flag, test hook or
private source is read or called.

**Mock/fake shape and no-clock/no-network.** One in-process loopback listener on `127.0.0.1` with an ephemeral
port per episode; one `OWN1-peer.c` outbound client slot per episode (returned index, not assumed 0); one-shot
`Std.Mutex`/`Std.Condvar` events and `Task.Join` cells for handshakes; `Runtime.HarnessClock` only as the public
`Clock` parameter where a receive requires one; no live clock, external network, model or filesystem outside
mktemp scratch. The watchdog bounds a hang as setup (exit 2), never as `Then`.

**Episodes (Given / When / Then).**
- **A — `recvOnDeliverRoute` exact/short/no-loss/EOF.** Peer writes `"OWN12-abcd-efgh"` (15 bytes), shuts down
  its write side, signals the gate; the handler waits the gate and calls `recvOnDeliverRoute pc 8`, `pc 64`,
  `pc 64`. Then: all four route TIDs present and equal; exact = `data`/hex(`OWN12-ab`)/len 8/size 8/count 1;
  short = `data`/hex(`cd-efgh`)/len 7/size 64/count 1; eof = `eof`/count 1 (short read leaves the remainder,
  no bytes lost).
- **B — `recv?`.** Peer writes `"recv?-ok"` (8 bytes), shuts down, signals the gate; handler calls
  `recv? pc 4`, `pc 64`, `pc 64`. Then: all four recvQ TIDs present and equal; data1
  `data`/hex(`recv`)/len 4/size 4/count 1; data2 `data`/hex(`?-ok`)/len 4/size 64/count 1; eof `eof`/count 1.
- **C — `recvWithPinned` default no-controls.** Peer writes `"withp-a"` (7 bytes), shuts down, signals gate;
  handler creates a public stop handle, calls `recvWithPinned pc clock { size := 4, deadline := none, stop :=
  some stop }`, cancels the handle through `Task.Task.cancel` and records token set/count after stop, then
  calls size 64 `stop := none` for data and EOF. Then: all four withP TIDs present and equal; data1
  `data`/hex(`with`)/len 4/size 4/count 1; late stop token set 1 and data1 count after stop 1; data2
  `data`/hex(`p-a`)/len 3/size 64/count 1; eof `eof`/count 1.
- **D — `recvWith?` through `PinnedConn.route.run`.** Peer writes `"withq"` (5 bytes), shuts down, signals
  gate; handler awaits `recvWith? pc' clock { size := 4, deadline := none, stop := none }` through
  `route.run`/`awaitEAsync`, then size 64 for data and EOF. Then: all four withQ TIDs present and equal;
  data1 `data`/hex(`with`)/len 4/size 4/count 1; data2 `data`/hex(`q`)/len 1/size 64/count 1; eof `eof`/count 1.
- **F — `recvAsync` through `route.run`.** Peer writes `"async-ok"` (8 bytes), shuts down, signals gate;
  handler awaits `recvAsync pc' 4`, `pc' 64`, `pc' 64` through `route.run`/`awaitEAsync`. Then: all four async
  TIDs present and equal; data1 `data`/hex(`asyn`)/len 4/size 4/count 1; data2 `data`/hex(`c-ok`)/len 4/size
  64/count 1; eof `eof`/count 1.
- **E1 — explicit close then receive.** Handler records `closeOwnerTid`, calls `PinnedConn.close pc`, then
  `recvWithPinned pc clock { size := 64, deadline := none, stop := none }`. Then: `closeOwnerTid` present;
  `closeClass = error`, `closeErrKind = io`, `closeDetailLen > 0`, `closeCount = 1`.
- **E2 — parked receive settled by coordinator stop.** Peer connects and sends no data. Handler records
  `stopOwnerTid` via `liftIO` and signals `recvStarted`, then parks in default no-controls
  `recvWithPinned pc clock { size := 64, deadline := none, stop := none }`; after the receive settles it
  throws a pure classification string (`OWN12-stop:ok` or
  `OWN12-stop:err:<kind>:<detailLen>`), with no `liftIO`/`awaitLeaf` after the stop. Main waits `recvStarted`,
  pushes the owner-lane fence `Sched.Executor.tryPushPinnedRaw e 0 (LeanIn.Task.Item.ofAction (Event.signal
  fenceEv))` (requiring `.accepted`) and waits it, calls `Sched.Executor.stop e` from the coordinator thread,
  awaits the route task and decodes its terminal `.error (.userError "OWN12-stop:err:closed:0")`, then closes
  the peer slot. Then: `stopOwnerTid` present; `stopClass = error`, `stopErrKind = closed`,
  `stopDetailLen = 0`, `stopCount = 1` (one terminal settlement; no hang).
- **E3 — cancel ready first-wins, `recvWith?` cancel, no-loss after canceled consumer.** Handler creates and
  fires a public stop handle, records token set, calls `recvWithPinned` and `recvWith?` with the same stop,
  signals `cancelGate`, waits `afterWriteGate`; peer writes `"OWN12-keep"` (10 bytes); handler then calls
  `recvOnDeliverRoute pc 64`. Then: `cancelOwnerTid` present; cancel `error`/`cancelled`/detailLen 0/count 1/
  tokenSet 1; withQCancel `error`/`cancelled`/detailLen 0/count 1; keep `data`/hex(`OWN12-keep`)/len 10/size
  64/count 1 and `keepTid = cancelOwnerTid`.
- **E4 — foreign-lane refusal.** Handler on `e1` records `foreignOwnerTid`, publishes its `PinnedConn`, signals
  `pcReady`, waits `foreignDone`; main runs `Runtime.runFresh e2` caller recording `foreignCallerTid` and a
  `Runtime.Pinned.start e2` body recording `foreignBodyTid` and calling `recvWithPinned`; awaits
  `PinnedEntry`. Then: all three TIDs present, `foreignBodyTid = foreignCallerTid`, `foreignOwnerTid !=
  foreignBodyTid`, `foreignSettlement = completed`, `foreignClass = error`, `foreignErrKind = io`,
  `foreignDetailLen > 0`, `foreignCount = 1`.

**Then (callgrind evidence, after the behavior relations).** The three eager modes use the shared warm-up
staging: one unmeasured size-1 warm-up read (a constant N=0 floor) then N measured 8-byte `0x62` reads, with
`recv-with-query-fast` looping N awaited reads inside one `route.run` body. Each mode's N=1 probe prints its
exact record line (`recv-fast`, `recv-with-fast`, `recv-with-query-fast`, `sent=1|done=1`), and its N=0/N=1000
records carry `sent=0`/`sent=1000`. Probes compare N=1 minus N=0 increments, not absolute warm-up-inclusive
totals: `np_ctx_owner_read_buffered` increases by exactly `1` at N=0 to N=1 and by `1000` at N=0 to N=1000;
`np_ctx_owner_read`, `np_ctx_owner_read_take` and `np_uv_ctx_take_t` have increment `0` and slope `0`. On the
two direct eager modes (`recv-fast`, `recv-with-fast`) the Lean mutex family (`l_Std_Mutex_new___redArg`,
`lean_io_basemutex_new`/`lock`/`unlock`), condvar family, `uv_mutex_lock`, raw registry
(`np_ctx_raw_register_t`, `np_ctx_raw_register`, `np_ctx_raw_take_t`, `np_raw_take_t`), direct
read/take/register/write and direct-slot symbols, stop/stop-extra (`OwnerStop.register`/`commitOwner`/
`identifies`, `commitStopItemCore`, `onStopItem`), `Leaf.watchCancel`/`unwatchCancel`,
`Task.Cancel.new`/`Cancel.mint`, Join, pinned-cell take/push/executor take and the ICF-folded generic
`Std_Mutex_atomically` `ProcessWaits.register` symbol have zero increments and slopes, with only
`pthread_mutex_lock@@GLIBC_2.2.5`, `pthread_mutex_unlock@@GLIBC_2.2.5`, `lean_io_condvar_wait` and
`lean_io_condvar_notify_all` permitted within the bounded startup setup-floor band `-1 <= increment <= 1`
(a per-read regression fails). `recv-with-query-fast` uses one `route.run` body looping N reads; its N=0 floor
records a positive `route.run`/`Pinned.placeOn`/route/stop/join wrapper baseline separately and every per-read
increment and slope stays zero, with the constant wrapper floor routed to #298. `recv-fallback` N=0 vs N=1:
`np_ctx_owner_read_buffered` increment `0` (fast export declined on the closed general path),
`np_ctx_owner_read = 1` (one declined admission), `np_ctx_owner_read_take = 0`, `np_uv_ctx_take_t = 0`,
`np_uv_ctx_read_t = 1`, and a positive increment in the raw-registry family (general-path affirmative
control). The earlier positive owner-read/stop assertions from the P297 measurement record are superseded for
the current eager path; the historical P297 record remains recorded in `docs/PERFORMANCE.md`. No assertion
uses elapsed time; all relations are exact count comparisons after same-side floor subtraction.

**Record line (exact key order).**
```
record:pinnedOwnerLane|case=OWN12|routeOwnerTid=<n|none>|routeExactTid=<n|none>|routeShortTid=<n|none>|routeEofTid=<n|none>|routeExactClass=<data|eof|none|error>|routeExactHex=<hex>|routeExactLen=<n>|routeExactSize=<n>|routeExactCount=<n>|routeShortClass=<data|eof|none|error>|routeShortHex=<hex>|routeShortLen=<n>|routeShortSize=<n>|routeShortCount=<n>|routeEofClass=<data|eof|none|error>|routeEofCount=<n>|recvQOwnerTid=<n|none>|recvQData1Tid=<n|none>|recvQData2Tid=<n|none>|recvQEofTid=<n|none>|recvQData1Class=<data|eof|none|error>|recvQData1Hex=<hex>|recvQData1Len=<n>|recvQData1Size=<n>|recvQData1Count=<n>|recvQData2Class=<data|eof|none|error>|recvQData2Hex=<hex>|recvQData2Len=<n>|recvQData2Size=<n>|recvQData2Count=<n>|recvQEofClass=<data|eof|none|error>|recvQEofCount=<n>|withPOwnerTid=<n|none>|withPData1Tid=<n|none>|withPData2Tid=<n|none>|withPEofTid=<n|none>|withPData1Class=<data|eof|none|error>|withPData1Hex=<hex>|withPData1Len=<n>|withPData1Size=<n>|withPData1Count=<n>|withPLateStopTokenSet=<0|1>|withPData1CountAfterStop=<n>|withPData2Class=<data|eof|none|error>|withPData2Hex=<hex>|withPData2Len=<n>|withPData2Size=<n>|withPData2Count=<n>|withPEofClass=<data|eof|none|error>|withPEofCount=<n>|withQOwnerTid=<n|none>|withQData1Tid=<n|none>|withQData2Tid=<n|none>|withQEofTid=<n|none>|withQData1Class=<data|eof|none|error>|withQData1Hex=<hex>|withQData1Len=<n>|withQData1Size=<n>|withQData1Count=<n>|withQData2Class=<data|eof|none|error>|withQData2Hex=<hex>|withQData2Len=<n>|withQData2Size=<n>|withQData2Count=<n>|withQEofClass=<data|eof|none|error>|withQEofCount=<n>|asyncOwnerTid=<n|none>|asyncData1Tid=<n|none>|asyncData2Tid=<n|none>|asyncEofTid=<n|none>|asyncData1Class=<data|eof|none|error>|asyncData1Hex=<hex>|asyncData1Len=<n>|asyncData1Size=<n>|asyncData1Count=<n>|asyncData2Class=<data|eof|none|error>|asyncData2Hex=<hex>|asyncData2Len=<n>|asyncData2Size=<n>|asyncData2Count=<n>|asyncEofClass=<data|eof|none|error>|asyncEofCount=<n>|closeOwnerTid=<n|none>|closeClass=<data|eof|none|error>|closeErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|closeDetailLen=<n>|closeCount=<n>|stopOwnerTid=<n|none>|stopClass=<data|eof|none|error>|stopErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|stopDetailLen=<n>|stopCount=<n>|cancelOwnerTid=<n|none>|cancelClass=<data|eof|none|error>|cancelErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|cancelDetailLen=<n>|cancelCount=<n>|cancelTokenSet=<0|1>|keepClass=<data|eof|none|error>|keepHex=<hex>|keepLen=<n>|keepSize=<n>|keepCount=<n>|keepTid=<n|none>|withQCancelClass=<data|eof|none|error>|withQCancelErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|withQCancelDetailLen=<n>|withQCancelCount=<n>|foreignOwnerTid=<n|none>|foreignCallerTid=<n|none>|foreignBodyTid=<n|none>|foreignSettlement=<none|refused|completed|failed|cancelled|laneStopped>|foreignClass=<data|eof|none|error>|foreignErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignDetailLen=<n>|foreignCount=<n>|done=1
```

**Reachability / Base observation.** `red` at the nominated item base
`f9f2456d9c563628c08cf2b2bd275c703e232d55`. The receive surfaces and their semantics already exist at base under
the same public names, so the behavior record passes unchanged on the isolated base archive with the final
contracted paths copied byte-identically; the valid assertion red is the revised eager-path evidence assertion
inside OWN12's own Then. The base archive measurement prints the exact N=1 record lines
(`pinnedSendMeasure|n=1|mode=...|sent=1|done=1`) and parses `np_ctx_owner_read_buffered` as observed `0` at
both N=0 and N=1 because the buffered receive export is absent, while `np_uv_ctx_take_t` and the existing
owner-read symbols remain present/nonzero as the detector-validity controls on the same parser/detector. The
first failing OWN12 Then assertion on base is
`pinned-owner-lane-contract: OWN12 assertion failed: OWN12 recv-fast N=0->N=1 fast export increment for np_ctx_owner_read_buffered is 0, want 1 (base=0, target=0)`.
No staged cut is used. On the implemented tree the same command exits `0`, prints the one validated OWN12
record line, and every probe, increment and slope assertion passes. A behavior-record failure on base, a
timeout, a missing build, malformed `.cg` or a missing probe record is not acceptable base evidence; no
reconstructed cut is used.

**OWN12 scenario limits.**
1. **No live clock; deterministic handshakes.** All synchronization uses one-shot mutex/condvar events, gated
   peer writes and `Task.Join` cells; `Runtime.HarnessClock` is supplied as the public `Clock` and never
   advanced or read for ordering. A watchdog only bounds a hang as setup (exit 2), never as `Then`.
2. **No-loss staging limit.** Episodes A/B/C/D/F stage deterministic short-read remainder/no-loss, and E3
   stages canceled-without-submission bytes retained for the next read; a racy "native completion after
   withdrawal" race is not staged without a deterministic public fence. That invariant is anchored in
   `ownerReadDone`/`readDone` source and existing OWN3/OWN4 late-completion scenarios, not a fabricated cut.
3. **Eager path removes per-read first-wins overhead; fallback retains it.** On the eager buffered path
   (`recv-fast`, `recv-with-fast`) no per-read `onStopItem`/`commitStopItemCore`, `Leaf.watchCancel`/
   `unwatchCancel`, `Task.Cancel.new`/`Cancel.mint`, Join, pinned-cell or native owner-read registration is
   counted; those families have zero N=0->N=1 and N=0->N=1000 increments. The typed fallback, controls-present
   and parked paths preserve the fresh token, stop registration, commit, cancel watch and owner-read cost
   (OWN13 and OWN14 pin those controls). The historical P297 H1P measurement record (observed against 200
   requests: `onStopItem`/`commitStopItemCore` 3.0/req, `Leaf.watchCancel` 8.0/req, `ProcessWaits.register`
   4.07/req, basemutex group 9.07/req, `pthread_mutex` group 15.18/req, `Task.Cancel.new` inline 1/req, mailbox
   2/req, `pinnedTaken` steady 2/req, broadcasts 0, `gettid` 1.19) remains recorded in `docs/PERFORMANCE.md`
   as the pre-eager baseline and is not asserted on the current eager path.
4. **Out of scope / routed to #298.** Pinned scheduling, mailbox mutex/pthread residuals, and the constant
   `route.run`/`Pinned.placeOn` wrapper floor on `recv-with-query-fast` are outside the direct eager read
   contract and are routed to #298; this contract does not claim their elimination.
5. **Eager-path scope and fallback.** The zero-slope `recv-fast` claim covers `recvOnDeliverRoute` (and
   `recv?` through the same `Io.recvRaw` owner branch) over an open owner-lane route with no controls;
   `recv-with-fast` covers default no-controls `recvWithPinned` (`fastControlledRecv ->
   Io.recvWithdrawable`) with `recvWith?` sharing that path; buffered data ends and observed EOF settle from
   the owner-thread buffered take (`np_ctx_owner_read_buffered`) inline. Timed/stalled controlled receives
   (`recvTimeoutWithdrawable`/`recvStallWithdrawable`), direct views, awaited Join receives
   (`Conn.recv`/`PinnedConn.recv`), and any decline/foreign/closed/busy/occupied state retain the existing
   ticketed/general path; a stop-only no-deadline controlled receive uses `generalControlledRecv`, whose
   `deadline = none` arm calls `Io.recvWithdrawable` and may still admit the owner fast path; `recvAsync`
   calls `Io.recvWithdrawable` directly with its own mutex/condvar arbiter and its underlying read can take
   that admission, while its own withdrawal uses `np_ctx_owner_read_take` for an admitted read.
   `recv-fallback` is the same-run general-path affirmative control.
6. **No lossless-cancel promise, no semantic/API change.** A native read already accepted by libuv cannot be
   recalled; a completion with no consumer leaves bytes in the shim buffer for a later read, and late
   completions/stops are inert. No public API/signature/semantic change is made.
7. **Callgrind count relations, not wall time.** Callgrind serializes execution and models no cache hierarchy;
   the assertions are exact parsed symbol-call counts after same-side N=0 floor subtraction, with no wall-time,
   ratio or cross-host threshold claim. The startup setup-floor band `-1 <= increment <= 1` covers only
   `pthread_mutex_lock@@GLIBC_2.2.5`, `pthread_mutex_unlock@@GLIBC_2.2.5`, `lean_io_condvar_wait` and
   `lean_io_condvar_notify_all`; every other forbidden symbol remains exact zero on the eager path, and a
   per-read regression (+1000) is rejected. The receive harness uses the `connectPinned`/`runFresh` staging
   above, where the peer payload is written synchronously before the gate and the sole Lean carrier runs on
   the calling thread; that keeps the non-per-read thread setup floor within the stated `-1..1` pthread and
   condvar exception, while a per-read regression (+1000) is rejected.

## OWN13 — owner-lane eager buffered receive zero pinned-lane take delta and fallback controls

`PinnedConn.recvOnDeliverRoute`, `PinnedConn.recv?` and default no-controls `PinnedConn.recvWithPinned`
settle already-buffered bytes or repeatable end of stream inline on the connection's owner lane without taking a
pinned-lane item, while a parked receive, a ready caller-stop control, an explicit connection close and a
foreign-lane call keep the existing typed controlled/fallback path and a positive pinned-lane take count. The
same run records the behavior-only `recvWith?` and `recvAsync` outcomes through `PinnedConn.route.run`, exact
loopback bytes/end of stream, owner-lane TIDs and the `Sched.Executor.snapshot`/`Snapshot.pinnedTaken` deltas.
Compiled pinned-body `async def` machines on a carried `PinnedConn` await `PinnedConn.recvWith?` and
`PinnedConn.recvAsync` through public `LeanIn.Async.awaitOp`/`Machine.awaitOp` on pre-buffered bytes: carried
forms lower to the internal eager helper with zero per-read pinned take and N=4 delta equal to N=1 delta,
controls-present and parked calls keep the typed fallback with a positive delta, and stored/aliased/ascribed or
different-connection operands keep the generic `PinnedConnRoute.awaitOp` lowering and positive pinned cost.
An exact lowering probe inspects the generated declarations for carried helper emission and generic/absence
controls. No existing public API, signature, awaitability row, typed-outcome shape, field or consumer semantic
change is made; additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`,
`ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `awaitEagerRecvWith?`, `awaitEagerRecvAsync`) adds no
awaitability row or effect verb and is excluded by the effect-naming EN1 rule.

**Focused command.** After `nix develop -c lake build controls`, run
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN13`. The scenario builds
`tests/pinned-owner-lane/OWN13-caller.lean` and `tests/pinned-owner-lane/OWN1-peer.c` into `mktemp` scratch
with the same `lake env lean --load-dynlib=... --stdin -c` and `lake env leanc` recipe as OWN1/OWN2/OWN5/OWN9/
OWN10/OWN12, compiles the lowering probe `tests/pinned-owner-lane/OWN13-compiled-probe.lean` with
`lake env lean --stdin -c` and reads its emitted `own13probe|` declaration records, links the peer object and
runs the caller under the watchdog
(`LEANIN_PINNED_OWNER_LANE_WATCHDOG`, default 300; build watchdog
`LEANIN_PINNED_OWNER_LANE_BUILD_WATCHDOG`, default 1800). No tracked executable or Lake target is added.

**Actor and boundary.** A downstream Lean server-engine consumer supplying a public
`PinnedConn -> Pinned Unit` handler through `Runtime.serveGroupCarriers` on a fresh one-worker
`Sched.Executor.newMetered LeanIn.Task.Item 256 1` per episode, plus a same-host raw loopback TCP peer from
`OWN1-peer.c` and, for the foreign-refusal episode, a second one-worker executor with a `Runtime.Pinned.start`
body. Public surfaces only: `Runtime.PinnedConn.recvOnDeliverRoute`, `Runtime.PinnedConn.recv?`,
`Runtime.PinnedConn.recvWithPinned`, `Runtime.PinnedConn.recvWith?`, `Runtime.PinnedConn.recvAsync`,
`Runtime.PinnedConn.close`, `Runtime.PinnedConn.liftIO`, `Runtime.PinnedConn.awaitLeaf`,
`Runtime.PinnedConn.route`, `Runtime.Pinned.start`, `Runtime.PinnedEntry.await`,
`Runtime.HarnessClock` (public `Clock`, never read or advanced for ordering), `Sched.Executor.snapshot`,
`Sched.Executor.Snapshot.pinnedTaken`, `Sched.Executor.tryPushPinnedRaw`, `LeanIn.Task.Item.ofAction`,
`Task.Join`/`Task.Task`/`Task.Cancel`, `Runtime.sharedPush`, and the peer's own observed bytes. Compiled
episodes additionally use public `LeanIn.Async` (`LeanIn.Async.awaitOp` and `LeanIn.Async.Machine.awaitOp`),
compiled `async def` declarations on a carried `Runtime.PinnedConn`, and `(Runtime.PinnedConn.route pc).run`
over a compiled machine. No private field, queue, registry, flag, test hook or private source is read or
called.

**Mock/fake shape and no-clock/no-network.** One in-process loopback listener on `127.0.0.1` with an ephemeral
port per episode; one `OWN1-peer.c` client slot per episode (returned index, not assumed 0); one-shot
`Std.Mutex`/`Std.Condvar` fixture events, gates and owner-lane fences; `Runtime.HarnessClock` only as the public
`Clock` where a receive takes one; no live clock, external network, model or filesystem outside mktemp scratch.
The watchdog only bounds a hang as setup (exit 2), never as `Then`.

**Deterministic buffered staging.** For an eager episode the peer connects, writes a fixed short payload string
with one blocking peer write and shuts down its write side before the coordinator signals the handler gate. The
handler waits the gate, then performs one unmeasured warm-up default receive of size 1 that arms the shim read
(the first read is necessarily fallback because no read has been armed before it) and leaves the remainder
buffered by the keep-armed read-ahead. The peer shutdown's EOF is observed by the native loop only on a later
iteration, so the first EOF after draining the buffered bytes declines and takes the preserved typed fallback
path; once that fallback observes EOF, the repeated EOF takes the eager buffered path. After the warm-up
returns the handler records the owner TID and takes `Snapshot.pinnedTaken` immediately before and after each
direct eager receive call. No live sleep or elapsed-time ordering is used.

**Episodes (Given / When / Then).**

1. **Eager `recvOnDeliverRoute`.** Peer payload `"ZOWN13-route"`, shutdown, gate; handler warm-up size 1, then
   `recvOnDeliverRoute` size 4, size 64 and size 64. Then: `routeWarmClass = data`; all route TIDs present and
   equal; exact = `data`/hex(`OWN1`)/len 4/size 4, short = `data`/hex(`3-route`)/len 7/size 64, eof = `eof`;
   paired hex-length relations; eager data deltas `routeExactDelta` and `routeShortDelta` are `0`; the first
   EOF `routeEofDelta` is `> 0` (preserved fallback until EOF is observed).
2. **Eager `recv?`.** Peer payload `"QOWN13-recvq"`, shutdown, gate; handler warm-up size 1, then `recv?`
   size 4, size 64 and size 64. Then: `recvQWarmClass = data`; all recvQ TIDs present and equal; data1 =
   `data`/hex(`OWN1`)/len 4/size 4, data2 = `data`/hex(`3-recvq`)/len 7/size 64, eof = `eof`; paired hex-length
   relations; eager data deltas `recvQData1Delta` and `recvQData2Delta` are `0`; the first EOF `recvQEofDelta`
   is `> 0`.
3. **Eager `recvWithPinned` default controls.** Peer payload `"POWN13-withp"`, shutdown, gate; handler warm-up
   size 1, then default controls `{ size := 4, deadline := none, stop := none }`, size 64, size 64 and a
   repeated size 64 EOF. Then: `withPWarmClass = data`; all withP TIDs present and equal; data1 =
   `data`/hex(`OWN1`)/len 4/size 4, data2 = `data`/hex(`3-withp`)/len 7/size 64, `withPEofClass = eof`,
   `withPEofAgainClass = eof`; paired hex-length relations; eager data deltas `withPData1Delta` and
   `withPData2Delta` are `0`; the first EOF `withPEofDelta` is `> 0`; the repeated EOF `withPEofAgainDelta` is
   `0` (eager repeated EOF after the EOF state is observed).
4. **Behavior-only `recvWith?` through `PinnedConn.route.run`.** Peer payload `"withq"`, shutdown, gate;
   handler awaits `recvWith?` size 4, size 64 and size 64 through `route.run`/`awaitEAsync`. Then: all withQ TIDs
   present and equal; data1 = `data`/hex(`with`)/len 4/size 4, data2 = `data`/hex(`q`)/len 1/size 64,
   `withQEofClass = eof`. No pinned-lane zero assertion is made for the `route.run` wrapper.
5. **Behavior-only `recvAsync` through `PinnedConn.route.run`.** Peer payload `"async-ok"`, shutdown, gate;
   handler awaits `recvAsync` size 4, size 64 and size 64 through `route.run`/`awaitEAsync`. Then: all async TIDs
   present and equal; data1 = `data`/hex(`asyn`)/len 4/size 4, data2 = `data`/hex(`c-ok`)/len 4/size 64,
   `asyncEofClass = eof`.
6. **Parked no-bytes fallback control.** Peer connects without writing. Handler records `fallbackOwnerTid`,
   signals `fbReady`, takes the before snapshot and calls default `recvWithPinned` size 64; coordinator waits
   `fbReady`, pushes the public owner-lane fence
   `Sched.Executor.tryPushPinnedRaw e 0 (LeanIn.Task.Item.ofAction ...)` (requiring `.accepted`), waits the
   fence action, writes `"OWN13-fallback"` and shuts down; handler resumes with data and takes the after
   snapshot. Then: `fallbackFence = 1`; data = `data`/hex(`OWN13-fallback`)/len 14/size 64; paired hex-length
   relation; `fallbackDelta > 0` (same-run affirmative control that the snapshot detector observes the non-fast
   fallback item path).
7. **Ready caller-stop fallback with buffered remainder.** Peer payload `"COWN13-keep"`, shutdown, gate;
   handler warm-up size 1 (leaving `"OWN13-keep"` buffered), creates and cancels a public caller-owned stop task,
   calls `recvWithPinned` with `{ size := 64, deadline := none, stop := some stop }`, then calls default
   `recvWithPinned` size 64. Then: controls = `error`/`cancelled`/detailLen 0, `controlsDelta > 0`; retained =
   `data`/hex(`OWN13-keep`)/len 10/size 64, `controlsRetainTid = controlsOwnerTid`, `controlsRetainDelta = 0`
   (no loss and controls-before-eager preservation).
8. **Explicit-close fallback.** Handler takes the before snapshot, calls public `PinnedConn.close pc`, then
   default `recvWithPinned` size 64, and records through public `PinnedConn.awaitLeaf` the after snapshot and
   outcome. Then: `closedClass = error`, `closedErrKind = io`, `closedDetailLen > 0`, `closedDelta > 0`.
9. **Foreign-lane refusal control.** Handler on `e1` records `foreignOwnerTid`, publishes its `PinnedConn`,
   signals `pcReady`, waits `foreignDone`; main runs `Runtime.runFresh e2` recording `foreignCallerTid` and a
   `Runtime.Pinned.start e2` body recording `foreignBodyTid` and calling default `recvWithPinned` on the captured
   connection with `e2`'s clock. Then: all three TIDs present, `foreignBodyTid = foreignCallerTid`,
   `foreignOwnerTid != foreignBodyTid`, `foreignSettlement = completed`, `foreignClass = error`,
   `foreignErrKind = io`, `foreignDetailLen > 0`. No positive-delta requirement is made for the refusal.

**Record line (exact key order).**
```
record:pinnedOwnerLane|case=OWN13|routeOwnerTid=<n|none>|routeWarmClass=<data|eof|none|error>|routeExactTid=<n|none>|routeExactClass=<data|eof|none|error>|routeExactHex=<hex>|routeExactLen=<n>|routeExactSize=<n>|routeExactDelta=<n>|routeShortTid=<n|none>|routeShortClass=<data|eof|none|error>|routeShortHex=<hex>|routeShortLen=<n>|routeShortSize=<n>|routeShortDelta=<n>|routeEofTid=<n|none>|routeEofClass=<data|eof|none|error>|routeEofDelta=<n>|recvQOwnerTid=<n|none>|recvQWarmClass=<data|eof|none|error>|recvQData1Tid=<n|none>|recvQData1Class=<data|eof|none|error>|recvQData1Hex=<hex>|recvQData1Len=<n>|recvQData1Size=<n>|recvQData1Delta=<n>|recvQData2Tid=<n|none>|recvQData2Class=<data|eof|none|error>|recvQData2Hex=<hex>|recvQData2Len=<n>|recvQData2Size=<n>|recvQData2Delta=<n>|recvQEofTid=<n|none>|recvQEofClass=<data|eof|none|error>|recvQEofDelta=<n>|withPOwnerTid=<n|none>|withPWarmClass=<data|eof|none|error>|withPData1Tid=<n|none>|withPData1Class=<data|eof|none|error>|withPData1Hex=<hex>|withPData1Len=<n>|withPData1Size=<n>|withPData1Delta=<n>|withPData2Tid=<n|none>|withPData2Class=<data|eof|none|error>|withPData2Hex=<hex>|withPData2Len=<n>|withPData2Size=<n>|withPData2Delta=<n>|withPEofTid=<n|none>|withPEofClass=<data|eof|none|error>|withPEofDelta=<n>|withPEofAgainClass=<data|eof|none|error>|withPEofAgainDelta=<n>|withQOwnerTid=<n|none>|withQData1Tid=<n|none>|withQData1Class=<data|eof|none|error>|withQData1Hex=<hex>|withQData1Len=<n>|withQData1Size=<n>|withQData2Tid=<n|none>|withQData2Class=<data|eof|none|error>|withQData2Hex=<hex>|withQData2Len=<n>|withQData2Size=<n>|withQEofTid=<n|none>|withQEofClass=<data|eof|none|error>|asyncOwnerTid=<n|none>|asyncData1Tid=<n|none>|asyncData1Class=<data|eof|none|error>|asyncData1Hex=<hex>|asyncData1Len=<n>|asyncData1Size=<n>|asyncData2Tid=<n|none>|asyncData2Class=<data|eof|none|error>|asyncData2Hex=<hex>|asyncData2Len=<n>|asyncData2Size=<n>|asyncEofTid=<n|none>|asyncEofClass=<data|eof|none|error>|fallbackOwnerTid=<n|none>|fallbackClass=<data|eof|none|error>|fallbackHex=<hex>|fallbackLen=<n>|fallbackSize=<n>|fallbackDelta=<n>|fallbackFence=<0|1>|controlsOwnerTid=<n|none>|controlsClass=<data|eof|none|error>|controlsErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|controlsDetailLen=<n>|controlsDelta=<n>|controlsRetainTid=<n|none>|controlsRetainClass=<data|eof|none|error>|controlsRetainHex=<hex>|controlsRetainLen=<n>|controlsRetainSize=<n>|controlsRetainDelta=<n>|closedOwnerTid=<n|none>|closedClass=<data|eof|none|error>|closedErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|closedDetailLen=<n>|closedDelta=<n>|foreignOwnerTid=<n|none>|foreignCallerTid=<n|none>|foreignBodyTid=<n|none>|foreignSettlement=<none|refused|completed|failed|cancelled|laneStopped>|foreignClass=<data|eof|none|error>|foreignErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|foreignDetailLen=<n>|compiledWithN1OwnerTid=<n|none>|compiledWithN1WarmClass=<data|eof|none|error>|compiledWithN1Tid=<n|none>|compiledWithN1Class=<data|eof|none|error>|compiledWithN1Hex=<hex>|compiledWithN1Len=<n>|compiledWithN1Size=<n>|compiledWithN1Delta=<n>|compiledWithN1EofClass=<data|eof|none|error>|compiledWithN1EofDelta=<n>|compiledWithN1EofAgainClass=<data|eof|none|error>|compiledWithN1EofAgainDelta=<n>|compiledWithN4OwnerTid=<n|none>|compiledWithN4WarmClass=<data|eof|none|error>|compiledWithN4Tid=<n|none>|compiledWithN4Class=<data|eof|none|error>|compiledWithN4Hex=<hex>|compiledWithN4Len=<n>|compiledWithN4Size=<n>|compiledWithN4Delta=<n>|compiledWithN4EofClass=<data|eof|none|error>|compiledWithN4EofDelta=<n>|compiledWithN4EofAgainClass=<data|eof|none|error>|compiledWithN4EofAgainDelta=<n>|compiledAsyncN1OwnerTid=<n|none>|compiledAsyncN1WarmClass=<data|eof|none|error>|compiledAsyncN1Tid=<n|none>|compiledAsyncN1Class=<data|eof|none|error>|compiledAsyncN1Hex=<hex>|compiledAsyncN1Len=<n>|compiledAsyncN1Size=<n>|compiledAsyncN1Delta=<n>|compiledAsyncN1EofClass=<data|eof|none|error>|compiledAsyncN1EofDelta=<n>|compiledAsyncN1EofAgainClass=<data|eof|none|error>|compiledAsyncN1EofAgainDelta=<n>|compiledAsyncN4OwnerTid=<n|none>|compiledAsyncN4WarmClass=<data|eof|none|error>|compiledAsyncN4Tid=<n|none>|compiledAsyncN4Class=<data|eof|none|error>|compiledAsyncN4Hex=<hex>|compiledAsyncN4Len=<n>|compiledAsyncN4Size=<n>|compiledAsyncN4Delta=<n>|compiledAsyncN4EofClass=<data|eof|none|error>|compiledAsyncN4EofDelta=<n>|compiledAsyncN4EofAgainClass=<data|eof|none|error>|compiledAsyncN4EofAgainDelta=<n>|compiledCtrlOwnerTid=<n|none>|compiledCtrlWarmClass=<data|eof|none|error>|compiledCtrlClass=<data|eof|none|error>|compiledCtrlErrKind=<none|connect|dns|deadline|cancelled|busy|closed|io>|compiledCtrlDetailLen=<n>|compiledCtrlDelta=<n>|compiledCtrlTid=<n|none>|compiledCtrlRetainClass=<data|eof|none|error>|compiledCtrlRetainHex=<hex>|compiledCtrlRetainLen=<n>|compiledCtrlRetainSize=<n>|compiledCtrlRetainDelta=<n>|compiledFbOwnerTid=<n|none>|compiledFbTid=<n|none>|compiledFbClass=<data|eof|none|error>|compiledFbHex=<hex>|compiledFbLen=<n>|compiledFbSize=<n>|compiledFbDelta=<n>|compiledFbFence=<0|1>|lowerOwnerTid=<n|none>|lowerWarmClass=<data|eof|none|error>|lowerStoredTid=<n|none>|lowerStoredClass=<data|eof|none|error>|lowerStoredHex=<hex>|lowerStoredLen=<n>|lowerStoredSize=<n>|lowerStoredDelta=<n>|lowerAliasedTid=<n|none>|lowerAliasedClass=<data|eof|none|error>|lowerAliasedHex=<hex>|lowerAliasedLen=<n>|lowerAliasedSize=<n>|lowerAliasedDelta=<n>|lowerAscribedTid=<n|none>|lowerAscribedClass=<data|eof|none|error>|lowerAscribedHex=<hex>|lowerAscribedLen=<n>|lowerAscribedSize=<n>|lowerAscribedDelta=<n>|lowerDiffPcTid=<n|none>|lowerDiffPcClass=<data|eof|none|error>|lowerDiffPcHex=<hex>|lowerDiffPcLen=<n>|lowerDiffPcSize=<n>|lowerDiffPcDelta=<n>|done=1
```

**Reachability / Base observation.** `red` at the nominated pre-fix base
`f9f2456d9c563628c08cf2b2bd275c703e232d55`. All five public receive APIs, `Sched.Executor.snapshot`,
`Snapshot.pinnedTaken` and the peer/clock/gate fixtures exist at that base, so the boundary is reached and the
record parses strictly. In an isolated throwaway archive outside the repository
(`git archive f9f2456d9c563628c08cf2b2bd275c703e232d55 | tar -x -C <mktemp dir>`), with the contracted test paths
copied byte-identically (`tests/pinned-owner-lane/OWN13-caller.lean`, `tests/pinned-owner-lane-contract.{md,sh}`,
`tests/lock-executor-hotpath-contract.{md,sh}`, `tests/event-loop-seam-contract.sh`), `.lake/packages` created and
`lake build controls` completed (`163` jobs, exit 0), the command
`bash tests/pinned-owner-lane-contract.sh OWN13` exited `1` with the scenario's own assertion:

```text
pinned-owner-lane-contract: OWN13 assertion failed: OWN13 routeExact pinnedTaken delta is not zero (field routeExactDelta=1, want 0)
```

The behavior, owner-TID and typed-outcome relations held on the base; the base direct path takes pinned-lane
item(s) on each buffered direct receive, so the recorded zero-delta assertions fail at their own fields (for
example `routeExactDelta = 1`, `routeShortDelta = 1`, `routeEofDelta = 1`, `recvQData1Delta = 2`,
`recvQData2Delta = 2`, `recvQEofDelta = 2`). No staged cut is used. On the implemented tree the same command
exits `0` with the one validated `OWN13` record line: buffered data eager deltas and the repeated
`withPEofAgainDelta` are `0`, the first-EOF fallbacks `routeEofDelta`, `recvQEofDelta` and `withPEofDelta`
are positive, and the fallback controls remain positive. In the same base archive the compiled part also
reddens at its own eager relation: the compiled carried reads take per-read pinned-lane items, so the N=1 and
N=4 eager deltas are positive and the N=4 delta exceeds the N=1 delta (`compiledWithN4Delta !=
compiledWithN1Delta`), while the controls-present retained read has a positive delta; the lowerer itself is
genuinely absent at base (`awaitEagerRecvWith?`/`awaitEagerRecvAsync` have no matches under any name), so the
lowering probe reports zero helper emissions for the carried forms (the base probe emits
`own13probe|case=carriedWith|eagerWith=0|eagerAsync=0|routeAwait=1|route=1|machineAwait=0|asyncAwait=0` and the
same generic-route counters for carried `recvAsync` and `Machine.awaitOp`) and fails its own expected-helper
assertion. No reconstructed cut is staged for the helper: the existing public receive boundary exists and the
base observable per-read pinned cost fails the new assertions. A setup failure, timeout, missing build,
malformed record or a pass on the base is not valid base evidence.

10. **Compiled carried `recvWith?` N=1 and N=4.** Two fresh executors/connections: peer payload
    `"wABCDEFGH"` (N=1) and `"wABCDEFGHIJKLMNOPQRSTUVWXYZ012345"` (N=4), shutdown, gate; handler records its
    owner TID and runs one compiled carried `recvWith?` machine with one size-1 warm-up and N size-8 reads, then
    a first EOF and a repeated EOF. Then: owner/warm/read TIDs equal; warm class `data`; exact N=1 hex
    `"ABCDEFGH"`/len 8/size 8 and N=4 hex of all 32 read bytes/len 32/size 8; each eager read loop's
    `pinnedTaken` delta is `0` and the N=4 delta equals the N=1 delta; first EOF class `eof` with positive
    delta; repeated EOF class `eof` with zero delta.
11. **Compiled carried `recvAsync` N=1 and N=4.** Same fresh-executor staging with peer payloads
    `"vabcdefgh"` and `"vabcdefghijklmnopqrstuvwxyz012345"`; one compiled carried `recvAsync` machine with size
    1 warm-up and N size-8 awaits, then first/repeated EOF. Then: owner/read TIDs equal; exact `"abcdefgh"`/
    len 8/size 8 and 32 read bytes/len 32/size 8; eager loop deltas `0` with N=4 delta equal to N=1 delta;
    first EOF `eof` with positive delta; repeated EOF `eof` with zero delta.
12. **Compiled controls-present ready-stop fallback and retained bytes.** Peer payload `"sCOWN13-c13keep"`,
    shutdown, gate; handler records its owner TID, cancels a public caller-owned ready stop task, and runs one
    compiled carried `recvWith?` machine: size-1 warm-up, one size-64 receive with `stop := some stop`, then a
    default size-64 receive. Then: warm class `data`; stopped call `error`/`cancelled`/detailLen 0 with
    positive delta; retained call `data`/hex(`COWN13-c13keep`)/len 14/size 64 with `compiledCtrlTid` equal to
    the owner TID and zero delta (no loss, eager growth zero).
13. **Compiled parked default receive.** Peer connects without writing; handler records its owner TID and
    signals `compiledFbReady`; main pushes the public owner-lane fence, waits the fence action, writes
    `"OWN13-cwf"` and shuts down; the compiled carried `recvWith?` machine completes with data and takes the
    before/after snapshot. Then: `compiledFbFence = 1`; data = `data`/hex(`OWN13-cwf`)/len 9/size 64;
    `compiledFbTid = compiledFbOwnerTid`; `compiledFbDelta > 0`.
14. **Generic operand lowering behavior.** Peer payload `"lSTORALIAASCRDIFF"` (one warm-up byte plus four
    four-byte chunks), shutdown, gate; one compiled machine awaits a stored `recvWith?` operation value, an
    aliased connection (`let c2 := c`), an ascribed receive expression, and a different `PinnedConn` parameter
    (called with the same connection value). Then: warm class `data`; the four results are exact
    `data`/hex(`STOR`), `ALIA`, `ASCR`, `DIFF`/len 4/size 4 with TIDs equal to the owner TID; each has a
    positive `pinnedTaken` delta, evidencing the retained generic `PinnedConnRoute.awaitOp` path.
15. **Exact lowering probe.** `lake env lean --stdin -c` over `tests/pinned-owner-lane/OWN13-compiled-probe.lean`
    emits one `own13probe|` record per compiled form: carried `recvWith?`, carried `recvAsync` and carried
    `Machine.awaitOp` each emit exactly one eager helper (`awaitEagerRecvWith?`/`awaitEagerRecvAsync`) and no
    `PinnedConnRoute.awaitOp`, `PinnedConn.route` or Machine/Async awaitOp; stored, aliased, ascribed and
    different-`PinnedConn` forms for both receives each emit one `PinnedConnRoute.awaitOp` and one
    `PinnedConn.route`, no eager helper and no Machine/Async awaitOp; non-pinned-body receives emit one
    `LeanIn.Async.Machine.awaitOp`, no eager helper and no route lowering. A probe compile failure is a setup
    error (exit 2); a missing/duplicated record or wrong emitted-count relation is the scenario's own assertion
    failure (exit 1).

**Scenario limits.**
1. **Public-API-only behavioral detector.** The scenario uses only public runtime APIs, the loopback peer and
   deterministic `Runtime.HarnessClock` (never read or advanced for ordering); it reads no private field, queue,
   flag or registry and reaches no live clock, external network or model.
2. **Narrow `pinnedTaken` scope.** The `Snapshot.pinnedTaken` zero-delta assertion covers the direct pinned
   eager buffered data calls (`recvOnDeliverRoute`, `recv?`, default no-controls `recvWithPinned`) after the
   unmeasured warm-up and the repeated EOF (`withPEofAgainDelta = 0`); the first EOF after draining buffered
   bytes declines because EOF is not yet observed and takes the preserved typed fallback (`routeEofDelta`,
   `recvQEofDelta`, `withPEofDelta > 0`). It makes no zero assertion for the `route.run`/`placeOn` wrapper
   floors of `recvWith?`/`recvAsync`, and no positive-delta requirement for the foreign-lane refusal, which
   reports before submission.
3. **Fallback delta is a detector control, not a performance number.** The positive `fallbackDelta`,
   `controlsDelta` and `closedDelta` are same-run affirmative controls that the snapshot detector observes the
   non-fast fallback item path; they are not performance or timing claims.
4. **Existing scenarios own the other controls.** OWN12 E1/E2/E3, OWN4a, OWN6/OWN7 and PR-b–PR-f remain the
   pinned scenarios for owner-stop `.closed`, context-cancel first-wins, deadline/stall, no-loss and
   late-completion inertness; OWN13 covers the eager zero-delta path and the parked, ready-stop, closed and
   foreign-lane controls listed above.
5. **No timing or API claim.** No elapsed time, throughput, ratio or wall-time observation is asserted; no
   existing public API, signature, awaitability row, field or typed-outcome shape is added or changed, and no
   consumer semantic change is made. The additive internal non-consumer plumbing declarations
   (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`,
   `awaitEagerRecvWith?`, `awaitEagerRecvAsync`) carry no awaitability row or effect verb and are excluded by
   the effect-naming EN1 rule.
6. **Compiled lowering and operand limits.** The eager helper lowering recognizes only an awaited default
   `PinnedConn.recvWith?`/`recvAsync` whose connection operand is written as the carried `PinnedConn`
   identifier in a compiled pinned body; stored, aliased, ascribed, different-`PinnedConn` or non-pinned
   receives keep the existing generic `PinnedConnRoute.awaitOp`/`Machine.awaitOp` lowering and cost. Controls
   present, parked calls, close and EOF-unobserved first reads keep the exact typed fallback and fresh
   token/stop registration. The lowering probe is structural over generated declarations, not a proof of
   public declaration or classifier-table stability; EN1 and the machine-fast-path declaration detectors
   remain the checks for those surfaces. Inline eager continuations remain bounded by the buffered volume
   with no fairness or stack-depth promise.

## OWN14 — deterministic eager-receive callgrind/lock/registration/wake contract

`OWN14` is a measurement-only selector over the public-API-only `tests/pinned-owner-lane/OWN9-measure.lean`
executable. It requires no separate caller executable: the selector builds `OWN9-measure` in `mktemp` scratch
through the same `lake env lean --load-dynlib=... --stdin -c`/`leanc` recipe and runs fresh processes under
Valgrind callgrind. The actor is a downstream Lean server-engine consumer executing one of the eager receive
modes over a same-host `OWN1-peer.c` loopback peer, a fresh one-worker executor, public deterministic
`Runtime.HarnessClock` only where a receive takes one, and public one-shot Std.Mutex/Condvar gates/fences. The
receive modes drive one `Runtime.connectPinned` body in `Runtime.runFresh` on the calling thread with the peer
fixture writing the constant 8192-byte payload through slot 0 before the gate and read loop. Compiled helper
eager success does not evaluate `PinnedConn.route` or construct the fallback; the constant N=0
route.run/`Pinned.placeOn`/compiled-entry wrapper floor remains recorded separately and routed to #298, and
the per-read `PinnedConn.route` increment and slope are asserted zero for every eager mode.
No private field, queue, registry or flag is read; no live clock, external network or model is reached.

**Focused command.** After `nix develop -c lake build controls`, run
`nix develop -c bash tests/pinned-owner-lane-contract.sh OWN14`. The selector runs the seven eager modes
`recv-fast`, `recv-q-fast`, `recv-with-fast`, `recv-with-query-fast`, `recv-async-fast`,
`recv-compiled-with-fast` and `recv-compiled-async-fast` at N=0, N=1 and N=1000, and `recv-fallback` at
N=0 and N=1 (23 fresh callgrind processes; the bounded measurement watchdog is
`LEANIN_PINNED_OWNER_LANE_MEASURE_WATCHDOG`).

**Given / When / Then.** Peer writes the constant 8192-byte `0x62` payload before the gate; the handler runs
one unmeasured size-1 warm-up through its public API or compiled carried await, then N measured 8-byte reads
(wrapper and compiled modes loop N reads inside one `route.run`/compiled body so the wrapper entry stays in
the N=0 floor). After recording its result, the handler calls public `Sched.Executor.stop e` on its owner lane
and signals the coordinator; the coordinator awaits the route task and closes the peer, fixing the
termination order as an N-independent harness floor. The selector validates:
- **Probe records and N=1/N=0 increments.** Each eager mode's N=0, N=1 and N=1000 record lines carry
  `sent=N` and the exact mode; N=0->N=1 `np_ctx_owner_read_buffered` increment is `1`, and N=0->N=1000 slope is
  `1000`; `np_ctx_owner_read`, `np_ctx_owner_read_take` and `np_uv_ctx_take_t` have increment and slope `0`.
- **Forbidden families zero on every eager mode.** At both N=0->N=1 and N=0->N=1000:
  `l_Std_Mutex_new___redArg`/`lean_io_basemutex_new`/`lock`/`unlock`, `lean_io_condvar_new`/`wait`/
  `notify_all`, `pthread_mutex_lock@@GLIBC_2.2.5`/`unlock`/`uv_mutex_lock`, raw registry
  (`np_ctx_raw_register_t`/`np_ctx_raw_register`/`np_ctx_raw_take_t`/`np_raw_take_t`), direct/read/write and
  direct-slot symbols (`np_ctx_direct_read`/`take`/`register`/`write`/`writev`, `np_uv_ctx_read_t`/`write_t`/
  `writev_t`, `np_ctx_direct_take_all`/`np_ctx_raw_take_all`, event-loop tick/poll counters), `OwnerStop`
  register/commitOwner/identifies (`___boxed` and `___redArg`), `commitStopItemCore`, `onStopItem`,
  `Leaf.watchCancel`/`unwatchCancel`, `Task.Cancel.new`, `Cancel.mint`, Join new/onReady/resolveFirst/
  resolveFirst?/deliverWaiters/deliver/retireEntries/takeWaiters, pinned-cell `np_pinned_cell_take`/
  `np_pinned_cell_push_owner`/`Executor.pushPinnedOwnerRaw`/`popPinnedRaw`/`attemptPinned`, and the ICF-folded
  generic `lp_leanin_Std_Mutex_atomically___at___00__private_LeanIn_Runtime_Io_0__LeanIn_Runtime_ProcessWaits_register_spec__0___redArg`
  plus its `'2` and `___boxed` variants are exact `0`, with only the setup-floor band `-1 <= increment <= 1`
  for `pthread_mutex_lock@@GLIBC_2.2.5`, `pthread_mutex_unlock@@GLIBC_2.2.5`, `lean_io_condvar_wait` and
  `lean_io_condvar_notify_all`. A per-read regression fails the relation.
- **Wrapper floors recorded separately and zero route-accessor slope.** For `recv-with-query-fast`,
  `recv-async-fast` and both compiled modes, the N=0 floor has positive totals on the route/placeOn/stop/token/
  join wrapper symbols (`PinnedConn.route`, `Pinned.placeOn` lane, `OwnerStop.register`/`commitOwner`,
  `Task.Cancel.new`, `Join.new`) and positive stop-floor totals; the constant wrapper floor remains recorded
  and routed to #298 and is never asserted zero at N=0. For every eager mode, including both compiled modes,
  the per-read `lp_leanin_LeanIn_Runtime_PinnedConn_route` increment (N=0 to N=1) and slope (N=0 to N=1000)
  are asserted `0`: compiled helper eager success does not evaluate `PinnedConn.route` or construct the
  fallback, so no per-read route-accessor residual remains.
- **Fallback affirmative controls and positive family controls.** `recv-fallback` N=0->N=1 has
  `np_ctx_owner_read_buffered` increment `0`, `np_ctx_owner_read` increment `1` (declined admission),
  `np_ctx_owner_read_take`/`np_uv_ctx_take_t` `0`, `np_uv_ctx_read_t` increment `1` and positive raw-registry
  increment. The same fallback N=0 process supplies positive totals for every queried forbidden family
  (mutex, condvar, lock-extra, raw registry, receive read/direct-slot, stop, stop-extra, leaf-cancel,
  task-cancel, join, join-extra, pinned-cell and ICF-mutex); the receive-only harness exercises no write
  export, whose zero is on the same parser and query path validated by `np_uv_ctx_read_t` and the raw/direct
  totals.
- **Record line (exact key order).** `record:pinnedOwnerLane|case=OWN14|eagerModes=7|probeRecords=8|slopePairs=8|fallbackControls=1|helperPositive=1|ownerReadZero=1|forbiddenZero=1|wrapperFloorRecorded=1|done=1`.
  The selector validates it through the same strict record loader: `eagerModes`, `probeRecords` (one N=1 probe
  per eager mode plus the fallback N=1 probe) and `slopePairs` (one N=0/N=1000 pair per eager mode plus the
  fallback N=0/N=1 pair) are decimal counters; `fallbackControls` is a decimal count; `helperPositive`,
  `ownerReadZero`, `forbiddenZero` and `wrapperFloorRecorded` are `0|1`; `done=1` is final. Missing, repeated,
  extra, reordered or malformed keys/values are rejected with exit 2 by the loader self-tests; a failed
  count/relation is the selector's own assertion failure (exit 1).

**Reachability / Base observation.** `red` at the nominated pre-fix base
`f9f2456d9c563628c08cf2b2bd275c703e232d55`, with the final contracted test paths copied byte-identically into
the isolated base archive. Base has no `np_ctx_owner_read_buffered` export, so the eager modes' N=0->N=1
fast-export increment is `0` rather than `1` (and the base owner-read path takes per-read pinned items and
owner-read calls); the detector-validity controls show the existing owner-read/`OwnerStop`/leaf/cancel/join
and ICF symbols positive on base, and the strict callgrind parser self-test rejects malformed inputs before
the scenario runs. The exact base observation is that the base archive exits `1` with its own assertion:
`pinned-owner-lane-contract: OWN14 assertion failed: OWN14 recv-fast N=0->N=1 fast export increment for np_ctx_owner_read_buffered is 0, want 1 (base=0, target=0)`.
On the implemented tree the same command exits `0` and prints the one validated `OWN14` record line
`record:pinnedOwnerLane|case=OWN14|eagerModes=7|probeRecords=8|slopePairs=8|fallbackControls=1|helperPositive=1|ownerReadZero=1|forbiddenZero=1|wrapperFloorRecorded=1|done=1`.

**OWN14 limits.** Measurement-only: no behavior assertion is added beyond the shared `OWN9-measure` staging
records, and OWN12/OWN13 own behavior. Callgrind counts are deterministic call-count relations under the
public one-worker harness, not wall time, throughput or a cross-host threshold; condvar/pthread setup-floor
variance is bounded to `-1..1` and a per-read regression fails. The constant N=0 wrapper placement/route.run/
`Pinned.placeOn`/compiled-entry floor remains a recorded residual cost routed to #298 (#298 option 2+1),
never claimed zero at N=0; compiled helper eager success does not evaluate `PinnedConn.route` or construct
the fallback, and the per-read route-accessor increment/slope is asserted zero. The receive-only harness
exercises no direct-write export, so write symbols
are asserted zero on the same query/parser path whose positive reach is shown by the read/raw/direct-take
controls. No live clock, external network, LLM or private state is used.

## OWN8 — reader-facing documentation detector

**Scope and command.** The separate read-only documentation selector reads `docs/interface.md`,
`docs/pinned-conn.md`, `docs/async-guide.md`, `docs/design/12-machine-spec.md`, `docs/PERFORMANCE.md` and
`AGENTS.md` as ordinary text. It runs with:

```bash
bash tests/pinned-owner-lane-contract.sh OWN8
```

The selector is pure text: no `nix`, no `lake`, no compiler, no `.lake` tree or built artifact, no Lean import,
no network, no live clock, no peer and no C driver. A missing required documentation file is a setup error
(exit 2), never an assertion failure. This selector is additive: the runtime scenarios OWN1a–OWN10 read no
documentation, and the limits that state they read no documentation or pin assertions describe those runtime
scenarios; OWN8 is the separate reader-facing documentation detector for the retained direct receive/send and
P292 claims, and OWN11 (below) is the separate reader-facing documentation detector for the final eager
fast-path, P295, README/AGENTS and Net.lean doc-comment claims.

**Claims pinned.** Exact literal matches on the listed pages pin the four `pinned` awaitability rows in
`docs/interface.md` for `LeanIn.Runtime.PinnedConn.liftIO`, `LeanIn.Runtime.PinnedConn.recvWithPinned`,
`LeanIn.Runtime.PinnedConn.sendOnDeliverRoute` and `LeanIn.Runtime.PinnedConn.sendAllOnDeliverRoute`; the
owner-lane lift and direct receive/send limits (no general weak-memory proof, no lossless-cancelable receive
promise, withdrawal makes completion inert while an accepted native read cannot be recalled and a later native
completion is discarded, direct-send eager-borrow/kernel-copy and fallback-copy, no recall, a peer may receive
submitted bytes and the retained WH7 queued-copy decision; no lossless-cancelable write promise); the
evaluated-and-not-retained pinned combinator inlining status and the
residual per-bind closure and allocation limit with no promise; and the retained `PinnedConn` rows, notes and
PR-g/PR-i anchors across `docs/interface.md`, `docs/pinned-conn.md`, `docs/async-guide.md` and
`docs/design/12-machine-spec.md`. It also pins the `## P292:` record in `docs/PERFORMANCE.md`: heading
presence, top-level `## P280:` / `## P292:` / `## A255:` order, `## A255:` preceding the exact top-level
`## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)`
heading, the exact top-level `## 22. Wake handshake, event-ready loop iteration and write-request allocation
(measured on 02b4c9c against 0ced2e6)` heading as the last top-level heading, measured commit and base commits,
date, host and load, clean-archive extraction, paired, ordered, alternating and reversed measurement shape,
raw callgrind totals and slopes, paired and program-total
slopes, the four keep/reject decisions, per-section shared-host load limits, the `### P292.6 Common limits`
subsection including shared-host, instrument, pinned send/receive, owner-lane cell and paired-threshold
statements, and every no-threshold statement. It pins both AGENTS entries for the two owner-lane fixtures
(`tests/pinned-owner-lane-contract.md` with `tests/pinned-owner-lane-contract.sh`, and
`tests/pinned-owner-cell-contract.md` with `tests/pinned-owner-cell-contract.sh`). Pre-existing control anchors
are recorded first and asserted before every required literal; structural order and absence fields are asserted
last.

**Record line, loader and exit status.** The selector emits exactly one stdout line:

```text
record:pinnedOwnerLane|case=OWN8|<key>=<0|1>|...|done=1
```

No other stdout line is produced. The detector writes the record to a scratch file and passes it through a
strict loader before assertions. The loader requires exactly one stdout line, no empty member (`||`, leading or
trailing `|`), exact member count, first member `record:pinnedOwnerLane`, second member `case=OWN8`, the exact
key list in exact order with no missing, repeated, extra or out-of-order key, every field value exactly `0` or
`1`, and final member `done=1`. Before running the detector, the selector runs the loader self-test in
subshells over synthetic records and files: the all-1 valid record must exit 0, and the missing record file,
empty record file, repeated record, extra output line, wrong prefix, wrong case id, missing key, repeated key,
extra key, out-of-order key, empty member, non-bit values (`2`, `yes`, empty), `done=0` and missing `done` each
exit 2; a self-test failure is a setup error (exit 2). Exit 0 means every selected field holds and stdout is the
one validated record line; exit 1 means the scenario's own `Then` relation fails, with stderr beginning
`pinned-owner-lane-contract: OWN8 assertion failed:` naming the failed field and claim and no record line on
stdout; exit 2 is a setup error (usage or extra argument, missing documented file, loader self-test failure,
missing/repeated/extra/malformed record or field) with a stderr diagnostic and no record line on stdout.

**Reachability / Base observation.** `red` at `260dfda1988fcfa342b0ff178bab494389675663`. The documentation
files exist at that revision, so the pure-text boundary is reached and the selector's own required-literal
assertion fails there. In an isolated throwaway archive outside the repository (`BASE=$(mktemp -d);
git -C <worktree> archive 260dfda1988fcfa342b0ff178bab494389675663 | tar -x -C "$BASE"`), with the updated
`tests/pinned-owner-lane-contract.sh` and `tests/pinned-owner-lane-contract.md` copied into `$BASE/tests/`, the
command `(cd "$BASE" && bash tests/pinned-owner-lane-contract.sh OWN8)` exited `1`, printed no stdout, and wrote:

```text
pinned-owner-lane-contract: OWN8 assertion failed: ifaceLiftIORow=0: documentation claim does not hold
  claim: | `LeanIn.Runtime.PinnedConn.liftIO` | pinned | Pinned monad; not machine-awaitable (no Awaitable instance). |
  file: docs/interface.md
  mode: fxq
```

The pre-existing `ctl*` control anchors were evaluated and passed before that required P292 awaitability row
failed; no build command was run. The same selector exits `0` on the implemented tree with the single validated
record line all fields `1`.

### OWN11 — reader-facing documentation selector (eager fast-path, P302 bounded fast paths, README/AGENTS/Net doc comments, P295/P297 historical and P300 record)

**Actor.** A reader or consumer of the final documentation and source doc-comments: the repository's
documentation pages, `AGENTS.md`, `README.md`, the `LeanIn/Runtime/Net.lean` public send doc-comments and the
`docs/PERFORMANCE.md` P295/P297 historical records and P300 paired record summary.

**Boundary.** Pure-text reading of exactly `docs/interface.md`, `docs/pinned-conn.md`, `docs/async-guide.md`,
`docs/design/12-machine-spec.md`, `docs/design/06-io-and-timers.md`, `docs/design/14-direct-machine-fast-path.md`,
`docs/PERFORMANCE.md`, `AGENTS.md`, `README.md`, `LeanIn/Runtime/Net.lean`, `bench/results/callgrind-p300-df0a20b.txt`
and `bench/results/campaign-p300-df0a20b.md` as ordinary files, with no build tree, Lean import, compiler, peer,
clock, network or Git call.

**Given.** The final documentation, README/AGENTS entries, Net.lean doc-comment limits, the P295/P297 historical
performance records, the P300 PERFORMANCE section and the committed paired record and sidecar campaign record,
and the P302 bounded client-Pinned performance section with its fast-path/limit wording across the owned reader
pages, as present in the worktree, plus the retained pre-existing anchor text in those files.

**When.** The selector loads the exact key list, runs the record loader and detector self-controls in mktemp
scratch, evaluates every claim group and affirmative anchor across the twelve files, validates the emitted record
through the strict loader and asserts every field in key order. It runs with:

```bash
bash tests/pinned-owner-lane-contract.sh OWN11
```

**Then.** Every recorded field is `1`: all ten control anchors match first (direct-sends headings, direct-ops
headings, `## P280:`/`## P292:`/`## A255:` headings, the AGENTS owner-lane entry prefix, the README owner-lane
command prefix and both `def sendOnDeliverRoute`/`def sendAllOnDeliverRoute` definitions); the five docs groups
assert `**Owner-lane eager fast path.**` (where present), the strict lock-free gate readings, the no-per-send
work list, the borrowed-call/kernel-copy and fallback-copy limits with retained WH7 queued-copy decision, the
`OWN5–OWN7`/`OWN9–OWN10` or `OWN1a–OWN7`/`OWN9–OWN10` references, the eager failure voice and the old
`no native zero-copy or borrowed-writev malloc avoidance in this change` / shim-copy limits absent with an
affirmative `WH7 queued-copy decision` control; the AGENTS group asserts `OWN5–OWN7, OWN8, OWN9, OWN10, OWN11,
OWN12, OWN13, OWN14`, `OWN11 is the reader-facing documentation detector`, the eager fast-path summary, the
revised `OWN12` pin, the no-controls eager buffered receive-fast-path summary and the OWN9/OWN10/OWN11 pins; the
README group asserts the command range/index row with `OWN8`/`OWN9`/`OWN10`/`OWN11`/`OWN12`/`OWN13`/`OWN14`, the
eager single/vector fast-path summary and the no-controls eager buffered receive summaries; the Net.lean group
asserts both borrowed `uv_try_write`/`uv_try_writev` no-copy limits, `no per-send stop
registration/mutex/wake`, the `(WH7 unchanged)` fallback, `no general zero-copy or async-borrow promise`, the old
stale phrase absent with a `def sendOnDeliverRoute` affirmative control and line count `10190` (the final
`LeanIn/Runtime/Net.lean` line count: the P302 merge left it at `10042`, the P319 continuation added `30`
lines (`10042 -> 10072`), the merged P329/P332 local/lifecycle additions added `59` lines
(`10072 -> 10131`), the P327 hidden-Local/pinned-route changes added `21` lines
(`10131 -> 10152`), and the Pinned.local/Pinned.withLocal entry/context changes added `38` lines
(`10152 -> 10190`); base `13f76e66` is `9641` and P302 item head `04014d2` was `9650` under
`wc -l LeanIn/Runtime/Net.lean`); the P295/P297
group asserts the exact P295 and P297 headings once each, the top-level order `## P280:` < `## P292:` <
`## O290:` < `## P295:` < `## P297:` < `## P300:` < `## P302:` < `## A255:` < exact `## 21.` < exact `## 22.` as the last
top-level heading, numbered headings `## 1.`..`## 22.` in order, the measured commits
`2ecbab4af5491b26519e597522b139350da65455` and `1141cf43eb44188f6f35176e4cd71dced090b129`, P297
provenance/date/host/load/commands/scratch, the P297 callgrind Ir table including `| recv-fast | 0/1000 | head
`2ecbab4` | 171,331,824 | 195,707,581 | 24,375.757 |`, the P297 symbol increments and probe records, the base
red observation `pinned-owner-lane-contract: OWN12 assertion failed: OWN12 eager probe recv-fast ownerReadCalls
(value 0, want 1)`, the remaining locks/registry/H1P/#298/metered-executor/no-lossless-cancelable-receive/no-threshold
limits, and `**Decision:** keep the owner-lane eager pinned receive fast path on the deterministic
callgrind/lock/registry evidence and OWN12 contracts; no public API/signature/semantic change is made, no wall
time was measured, and no throughput claim is made.`; the P300 group asserts the exact P300 heading once, the
top-level order `P297 < P300 < A255`, measured commits
`df0a20b826bbed3242a86c0f5bbd783fe651447f` and `f9f2456d9c563628c08cf2b2bd275c703e232d55`, provenance/date/host/kernel/CPU/load
averages, record/campaign links and fixture hash, `LeanIn/Runtime/Net.lean` line count `8681`, the build and
fresh-process `timeout 600 valgrind --tool=callgrind --quiet` commands, 46 measurements over seven eager modes
and `recv-fallback`, the paired Ir table rows, probe records and symbol families, limits (no wall/throughput/H1P
claim, no lossless-cancelable receive promise, `MAX_BUF`/no fairness guarantee, wrapper floors and residual
#298 routing, EL8 handoff note), source hashes and P297/§18.5 supersession, and the decision sentence; the
committed `bench/results/callgrind-p300-df0a20b.txt` asserts its exact `P300-CALGRIND` header and validates the
46 `P300-RUN` rows (exact side/commit/mode/N/sent/record/totalIr fields and unique mode/N combinations), every
`P300-SYMBOL` row and every `P300-DELTA` row schema; the PERFORMANCE P300 table pins the split base
`Leaf.watchCancel` and `Leaf.unwatchCancel` slopes and the compiled eager-mode floor sentence (constant
`OwnerStop`/`Task.Cancel.new`/`Task.Join.new`/pinned-cell take floors, constant `Leaf.watchCancel` only on
`recv-compiled-async-fast`, no `Leaf.watchCancel`/`Leaf.unwatchCancel` on `recv-compiled-with-fast`); the
sidecar `bench/results/campaign-p300-df0a20b.md` asserts its heading, provenance, commands, paired Ir rows,
the split Leaf rows and compiled floor sentence, limits and supersession/EL8 notes; and the updated
`docs/pinned-conn.md` owner-lane direct raw receive fast-path subsection literals (`## The owner-lane direct raw
receive fast path`, the eager buffered `np_ctx_owner_read_buffered`/`OwnerBufferedReadPlan` path, the
typed fallback/ticket voices, remaining locks/direct-gate/drain, H1P residual absence and #298 routing,
no-lossless/no-recall/original-data-loss limit, first-EOF-fallback/repeated-EOF-eager statement and
no-public-API/no-threshold/no-speedup statement) are pinned, together with the updated `docs/interface.md`,
`docs/async-guide.md`, `docs/design/04-pinning.md`, `docs/design/06-io-and-timers.md`,
`docs/design/12-machine-spec.md`, `docs/decisions.md`, `docs/design/14-direct-machine-fast-path.md`, `AGENTS.md`
and `README.md` P300 receive/internal-lowering and record-summary literals (including the additive internal
non-consumer plumbing EN1 exclusion, the AGENTS OWN8/OWN11 pure-text versus OWN14 build-scope sentence and the
AGENTS standalone per-side staging plus OWN14 fresh-run recomputation provenance), while all existing
P295/P292/Net/AGENTS/README anchors and the `OWN8` range/controls remain intact. The P302 group asserts the
exact P302 heading once, the top-level order `P300 < P302 < A255`, measured commits
`04014d249e25f75430a60b20ac71ec0012ad2f0a` and `13f76e660bbb507f457554f43a2f143ff64610a5`, the host snapshot
sentence `Host snapshot collected on 2026-12-23T00:15:34Z UTC`, the wrapper-symbol zero-sum and owner-cell
slope literals, the deferred-limits wording and the decision sentence, together with the new fast-path/limits
wording in `docs/interface.md`, `docs/pinned-conn.md`, `docs/async-guide.md`, `docs/transport.md`,
`docs/design/06-io-and-timers.md`, `docs/design/13-runtime-contract.md`, `docs/decisions.md`, `AGENTS.md` and
`README.md`. A missing
required file, malformed record or failed self-control is a setup error
(exit 2); any claim/order/absence mismatch is the scenario's own assertion failure (exit 1) naming the key and
literal. The selector prints one `record:pinnedOwnerLane|case=OWN11|...|done=1` line on success.

**Mock/fake shape.** No external system and no runtime mock: the twelve repository files are read directly as
text; synthetic files under mktemp scratch are used only for the self-controls.

**Near-miss and detector self-controls.** Before evaluating the real files, the selector runs in mktemp
scratch:

- the strict record-loader self-test: a valid synthetic all-1 record is accepted, while a missing record file,
  empty record, repeated record, extra line, wrong prefix, wrong case id, missing/repeated/extra/out-of-order
  key, empty member, non-bit values, `done=0` and missing `done` each exit 2;
- the PERFORMANCE order self-control: a valid synthetic file with `## 1.`..`## 22.`,
  `P280` < `P292` < `O290` < `P295` < `P297` < `P300` < `P302` < `A255` < exact `## 21.` < exact `## 22.`
  last and one exact P295, P297, P300 and P302 heading is accepted, while mutations
  moving P295 after A255, P297 after A255, P300 after A255, P302 after A255, A255 after `## 21.`, `## 22.` before
  `## 21.`, adding a heading after `## 22.`, duplicating the P295, P297, P300 or P302 heading,
  and swapping numbered headings are each rejected with exit 1;
- the literal checker: two required phrases are accepted and a removed phrase is rejected with exit 1;
- the stale-absence control: the old phrase absent with its affirmative control present is accepted and the
  injected old phrase is rejected with exit 1;
- the line-count control: 10190 lines are accepted and 10189 lines are rejected with exit 1;
- the Net.lean stale-absence control: a file with only `def sendOnDeliverRoute` is accepted and injecting the
  old phrase is rejected with exit 1;
- the P300 record schema self-control: a synthetic 46-run record with the exact header, all seven eager modes
  at `N=0`/`N=1`/`N=1000` and `recv-fallback` at `N=0`/`N=1` for both sides plus one symbol and delta row is
  accepted, while a missing run and a mismatched head commit are each rejected with exit 1.

Any self-control malfunction or accepted near-miss is a setup error (exit 2).

**Record grammar.** One stdout line:

```text
record:pinnedOwnerLane|case=OWN11|<key>=<0|1>|...|done=1
```

The exact keys in order are `ctlIfaceDirectSendsHeading`, `ctlPconnDirectSendsHeading`,
`ctlAsyncDirectOpsHeading`, `ctlSpecDirectOpsHeading`, `ctlPerfP280Heading`, `ctlPerfP292Heading`,
`ctlPerfA255Heading`, `ctlAgentsLaneEntry`, `ctlReadmeOwnerLaneCommand`, `ctlNetSendDefs`,
`ifaceEagerHeading`, `ifaceEagerGate`, `ifaceEagerNoPerSend`, `ifaceEagerBorrowFallbackLimit`,
`ifaceEagerOwnRefs`, `ifaceStaleAbsent`, `pconnEagerHeading`, `pconnEagerGate`, `pconnEagerNoPerSend`,
`pconnEagerBorrowFallbackBullet`, `pconnEagerBorrowFallbackLimit`, `pconnEagerFailureVoice`, `pconnStaleAbsent`,
`pconnRecvEagerHeading`, `pconnRecvEagerPath`, `pconnRecvEagerFallback`, `pconnRecvEagerRemaining`,
`pconnRecvEagerH1P`, `pconnRecvEagerLimit`, `pconnRecvEagerNoApiChange`, `asyncEagerHeading`, `asyncEagerGate`,
`asyncEagerNoPerSend`, `asyncEagerBorrowFallbackLimit`, `asyncEagerOwnRefs`, `asyncStaleAbsent`,
`specEagerHeading`, `specEagerGate`, `specEagerNoPerSend`, `specEagerLimits`, `specEagerOwnRefs`,
`specStaleAbsent`, `design06EagerHeading`, `design06EagerGate`, `design06EagerNoPerSend`,
`design06EagerBorrowFallbackLimit`, `agentsOwnRange`, `agentsOwn11Detector`, `agentsEagerSummary`,
`agentsOwn9Pin`, `agentsOwn10Pin`, `agentsOwn11Pin`, `agentsOwn12Pin`, `agentsRecvEagerSummary`,
`readmeOwnRange`, `readmeEagerSummary`, `readmeRecvEagerSummary`, `readmeIndexOwnRange`,
`readmeIndexEagerSummary`, `readmeIndexRecvEagerSummary`, `netSendLimitBorrowed`, `netSendAllLimitBorrowed`,
`netEagerNoPerSend`, `netFallbackWh7`, `netNoZeroCopyAsyncBorrow`, `netStaleAbsent`, `netLineCount`,
`perfP295Heading`, `perfP295HeadingUnique`, `perfP295Order`, `perfNumberedOrder`, `perfA255BeforeSec21`,
`perfSec22Last`, `perfP295MeasuredCommit`, `perfP295BaseCommit`, `perfP295Provenance`, `perfP295Slopes`,
`perfP295Symbols`, `perfP295FallbackControl`, `perfP295WallInconclusive`, `perfP295DecisionKeep`,
`perfP295P292Historical`, `perfP295CommentOnlyProof`, `perfP295NoThreshold`, `perfP295Limits`,
`perfP292Retained`, `perfP297Heading`, `perfP297HeadingUnique`, `perfP297Order`, `perfP297MeasuredCommit`,
`perfP297BaseCommit`, `perfP297Provenance`, `perfP297Slopes`, `perfP297Symbols`, `perfP297BaseRed`,
`perfP297Probes`, `perfP297RemainingLocks`, `perfP297H1PResiduals`, `perfP297Metered`, `perfP297NoLossless`,
`perfP297DecisionKeep`, `perfP297NoThreshold`, `perfP297Limits`, `perfP300Heading`, `perfP300HeadingUnique`,
`perfP300Order`, `perfP300MeasuredCommit`, `perfP300BaseCommit`, `perfP300Provenance`, `perfP300Slopes`,
`perfP300Limits`, `perfP300Supersession`, `perfP300RecordHeader`, `perfP300RecordSchema`, `campaignP300Heading`,
`campaignP300Provenance`, `campaignP300Commands`, `campaignP300LimitsSupersession`, `ifaceRecvEager`,
`ifaceRecvInternal`, `interfaceSocketOwnershipP300`, `asyncRecvInternal`, `asyncRecvEager`, `design04RecvEager`,
`design06RecvEager`, `specRecvWithRowEager`, `specRecvAsyncRowEager`, `specRecvStatusEager`, `decisionsP300Note`,
`agentsP300Record`, `readmeP300Summary`, `perfP302Heading`, `perfP302HeadingUnique`, `perfP302Order`,
`perfP302MeasuredCommit`, `perfP302BaseCommit`, `perfP302Provenance`, `perfP302Slopes`, `perfP302Limits`,
`perfP302Decision`, `ifaceP302Heading`, `ifaceP302Send`, `ifaceP302Recv`, `ifaceP302Occupied`, `ifaceP302Limits`, `pconnP302Heading`,
`pconnP302Mutex`, `asyncP302Heading`, `asyncP302Limits`, `transportP302Heading`, `transportP302Limits`,
`design06P302Heading`, `design13P302Heading`, `decisionsP302Note`, `readmeP302Summary`, `agentsP302Record`
and final `done=1`.

**Line-count provenance (P302 re-pin).** The owned `netLineCount` field had been pinned at `9613`, stale against
the item base; `wc -l LeanIn/Runtime/Net.lean` reports `9641` at base `13f76e660bbb507f457554f43a2f143ff64610a5`
and `9650` at implementation head `04014d249e25f75430a60b20ac71ec0012ad2f0a` after the private identity-lowering
comments, so the field and the detector self-control literal are re-pinned to `9650` with the line-count
control checking `9650` accepted and `9649` rejected. P295/P297/P300 historical headings and records are
unchanged.

**Reachability / Base observation.** `red` at the pre-docs nominated base
`02a6d90b0e4389238d728316c33d6890be3d507b` with the updated `tests/pinned-owner-lane-contract.{md,sh}` copied
into an isolated archive. The old documentation still carries the pre-existing anchors, so the controls,
record loader and detector self-controls pass; the selector's own claim assertion fails at the first new
literal (`ifaceEagerHeading=0`, or the first failing claim in key order) with exit 1, no record line on stdout
and no build command run. The same selector exits 0 on the final tree with every field `1`.

For the P302 revision, the same detector bytes were also run against an isolated archive of the pre-docs base
tree `13f76e660bbb507f457554f43a2f143ff64610a5` with the updated contract files copied in: the retained P300
record and P295/P297 historical anchors pass, the record loader and detector self-controls pass, and the
selector fails its own first re-pinned claim with exit 1 and no record line on stdout:
`pinned-owner-lane-contract: OWN11 assertion failed: netLineCount=0: documentation claim does not hold`
(`LeanIn/Runtime/Net.lean :: linecount :: 9650`, because the base file is `9641` lines and the P302 docs/literals
are absent there); on the final docs tree the same bytes exit 0 with every field `1` and the updated linecount
`9650`. For the P300
revision, the same detector bytes were also run against an isolated archive of the
pre-docs tree `df0a20b826bbed3242a86c0f5bbd783fe651447f` with the unchanged historical P295/P297 docs and the
two new `bench/results/callgrind-p300-df0a20b.txt` and `bench/results/campaign-p300-df0a20b.md` files copied
beside the updated contract bytes; the record loader and detector
self-controls passed and the selector failed at its own first P300 claim,
`pinned-owner-lane-contract: OWN11 assertion failed: pconnRecvEagerPath=0: documentation claim does not hold`,
with exit 1, no record line on stdout and no build command run. On the final tree it exits 0 with one
validated `record:pinnedOwnerLane|case=OWN11|...|done=1` line and every field `1`.

**Scenario limits.** OWN11 is a documentation-text detector only: it does not compile, run Lean, read the
runtime code for behavior beyond the exact doc-comment text it checks, measure any performance, or read any
external network, clock or retrospection corpus. It checks exact literal, order and stale-absence claims; it
does not prove that the documentation is complete or semantically sufficient beyond those claims.
