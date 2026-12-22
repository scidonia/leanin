# Pinned liftIO single-step and private spec/owner-token wrapper contract

`LeanIn.Runtime.Pinned.liftIO` and `LeanIn.Runtime.PinnedConn.liftIO` run one synchronous `IO` action
directly on the carrier executing the current pinned step, returning its value and carrying a raised
`IO.Error` on the pinned failure channel so `Pinned.handle` can catch it. Before the action runs, the
step refuses on the pinned error channel when the firing lane does not own the environment, when the
owner route is stopped, or when a connection-backed environment is explicitly closed; a connectionless
environment checks only the owner route. Alongside those two public lift entries, the private
`Pinned.ofRun`/`Pinned.run` and `OwnerToken.ofImpl`/`toImpl` wrapper definitions are eliminated from
compiled callers by private fast helpers and inlining while the public `Pinned`, `Pinned.Repr`,
`OwnerToken` and `OwnerStop` opacity and signatures stay unchanged.

This page records the public-boundary behavior contract and the deterministic callgrind wrapper/helper
call-count slopes for this change. It also records that `lean_alloc_closure` call counts are a detector
sanity signal only, not an allocation claim.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP3
```

The fixture builds `tcpClient`, compiles `tests/pinned-client-fastpath-contract.lean` as a temporary
downstream public-API caller against the built tree, compiles a separately compiled temporary provider
module (`Pfp3Provider`) for cross-module `Pinned`/`OwnerToken` controls, starts local loopback peers on
`127.0.0.1`, and runs the six behavior arms, the public-surface probes, and the fresh-process callgrind
measurement modes (`lift-connless-generic`, `lift-connless-conn`, `lift-conn-generic`,
`lift-conn-conn`, `control-retbind`) at fixed `N = 0` and `N = 100`. The callgrind parser reads
`calls=` totals by callee symbol and strips a trailing `'<digits>` clone suffix from `fn`/`cfn` names
before totaling, so repeated same-name clones aggregate. Its parser self-test includes a synthetic
split `foo`/`foo'2` dump queried as `foo` (total 18) and an absent-symbol zero control.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | every named behavior field, surface probe, parser self-test, positive detector control, positive symbol-detector control and all four normalized wrapper-symbol slope sums (`== 0`) hold |
| 1 | the scenario's own `Then` failed: a behavior-arm relation, a public-surface negative probe, or a lift mode's normalized wrapper/helper slope sum is nonzero |
| 2 | setup condition before the assertion: build/compile/link failure, peer or route startup failure, trigger failure, caller nonzero exit, malformed or absent record or field, callgrind parser failure, absent-symbol control nonzero, `control-retbind` `lean_alloc_closure` slope `<= 0`, positive symbol-detector control slope `!= 100`, or a bounded watchdog expiry |

A watchdog expiry bounds a hang and is reported as a setup error, never as the scenario's assertion.

## Common mock/fake shape and record rules

**Actor.** A downstream Lean caller compiled against the public tree modules only (`LeanIn.Runtime.Net`,
`LeanIn.Sched.Executor`, `LeanIn.Task`) with no private imports, no `Pinned` constructor or eliminator and
no internal name: a temporary public-API caller built from
`tests/pinned-client-fastpath-contract.lean` and a separately compiled provider module (`Pfp3Provider`).
The fixture supplies deterministic local loopback TCP peers on `127.0.0.1`.

**Boundary.** Public `LeanIn.Runtime.Net`, `LeanIn.Net`, `LeanIn.Sched.Executor` and `LeanIn.Task`
entries: `Runtime.serveGroupCarriers` handler over a loopback connection, `PinnedConn.liftIO`,
`Pinned.liftIO`, `PinnedConn.close`, `PinnedConn.awaitLeaf`, `Pinned.handle`, `Pinned.ret`/`bind`,
`Pinned.start`/`Pinned.startOn`, `PinnedEntry.await`, `Sched.Executor.stop`,
`Runtime.startCarriersFrom`, `Runtime.runFresh`, `Runtime.Carriers.tids`, public `PinnedConn.send`/`recv`
on a captured connection from a foreign `Pinned.startOn e2 1` body, public `Executor.ownerToken` and
`OwnerToken.same`, and the public-surface negative compile probes. No private queue, environment, route
table, flag, field or internal `PinnedEnv`/`spec`/`ofRun`/`run` is read or called.

**Mock/fake shape.** One or two real in-process loopback TCP peers on `127.0.0.1` with ephemeral ports
only (no external network, no non-loopback address); connectionless arms use no socket, listener or
peer; one/two fresh metered executor carriers through public `Runtime.serveGroupCarriers`,
`Runtime.startCarriersFrom`, `Runtime.runFresh`, `Runtime.Carriers.tids`; deterministic in-memory
`Std.Mutex`/`Std.Condvar` events, counters and records; no live clock, timer, deadline, sleep, language
model, HTTP or TLS. Callgrind runs are fresh processes with fixed `N` and deterministic synthetic parser
self-tests.

**Record rules.** Every behavior arm prints exactly one
`record:pinnedFastpath|case=PFP3|arm=<arm>|...` line whose expected keys are strictly ordered; a missing,
repeated, extra, empty, reordered or malformed field, a wrong `done` value, caller nonzero exit or
watchdog expiry is a setup error. Every measurement run prints exactly one
`pinnedFastpathMeasure|n=<N>|mode=<mode>|lifts=<N>|done=1` line. Synthetic valid and malformed records
and measure records are checked in shell self-tests before real records are parsed; a failed self-test is
exit 2.

## PFP3 — public lift behavior and normalized wrapper-helper elimination

**Given.** A fresh metered executor per arm. Connection-backed arms run a handler opened by
`Runtime.serveGroupCarriers` over one loopback peer; connectionless arms use a two-worker metered
executor with `Runtime.startCarriersFrom` and `Runtime.runFresh`. The peer for the foreign arm sends
`pfp3-peer` on connect and records every byte it receives.

**When.** The fixture runs six behavior arms, the public-surface probes, and the five fixed measurement
modes at `N = 0` and `N = 100` under `valgrind --tool=callgrind --quiet`.

**Then.**

1. **Value and error catch (`lift`).** Both `Pinned.liftIO` and `PinnedConn.liftIO` return value `7`,
   run the action exactly once, and continue on the owner TID (`gTid = cTid = ownerTid = metricTid`);
   a lifted action throwing `IO.userError "pfp3-lift-boom"` is caught by `Pinned.handle` with exact kind
   `userError` and message `pfp3-lift-boom`, ran once, and the handler continues with a second success
   control (value `11`, once, on the owner TID) for both lift entries. Public `Pinned` values cross the
   separately compiled `Pfp3Provider` module boundary: built value `42`, lift-through value `7`,
   caught-throw value `8`, and caller-passed `Pinned` through provider `42`. Route outcome is `.ok ()`
   with no route error.
2. **Explicit connection close (`close`).** A pre-close lift returns `33` once on the owner TID. After
   public `PinnedConn.close`, both `PinnedConn.liftIO` and `Pinned.liftIO` are refused before the action
   runs: caught error kind `userError`, `isConnClosed = 1`, message equals
   `LeanIn.Runtime.connClosedMessage`, message differs from `LeanIn.Runtime.pinnedClosedMessage`, and each
   refused action's counter is `0`.
3. **Route-stopped vs connection-closed order (`stop-closed`, `stop-open`).** In `stop-closed`, the
   connection is closed and `Sched.Executor.stop e` is called through the public
   `PinnedConn.awaitLeaf` resume path; in `stop-open`, only `Sched.Executor.stop e` is called. Both lift
   entries are then refused before acting with the pinned closed error: caught kind `userError`,
   `isConnClosed = 0`, message equals `LeanIn.Runtime.pinnedClosedMessage`, message differs from
   `LeanIn.Runtime.connClosedMessage`,
   refused action counters `0`, and the route reports `pc=userError:0:1:0;pn=userError:0:1:0`. Pre-stop
   lifts succeed (`7` once in `stop-closed`, `9` once in `stop-open`) and the arm marker is `1`.
4. **Connectionless `Pinned.start`/`Pinned.startOn` vs connection-backed (`connless`).** With no socket,
   `Pinned.start` (worker 0) and `Pinned.startOn e 1` (worker 1) bodies lift values `41`/`42` for generic
   `Pinned.liftIO` and `43`/`44` for `PinnedConn.liftIO`, catch exact `IO.userError` messages
   `pfp3-start-lift-boom`, `pfp3-start-on-lift-boom`, `pfp3-start-conn-boom`, `pfp3-start-on-conn-boom`
   through `Pinned.handle`, run each throwing action once, continue on their owning TID (`start*Tid`
   equals `start*ContTid` and equals `callerTid` for `start`, `worker1Tid` for `startOn`), with cell `1`
   and settlements `completed`. `callerTid` and `worker1Tid` are decimal and distinct.
5. **Lane refusal exact message/order and public reachability (`foreign`).** A captured `PinnedConn` from
   worker 0's handler is used from a foreign `Pinned.startOn e2 1` body. The body's TID equals the
   recorded worker-1 carrier TID and differs from worker 0's owner TID; the foreign body settles
   `completed`. Foreign `PinnedConn.send` and `PinnedConn.recv` are refused with exact kind `userError`
   and messages equal to `Runtime.laneOwnerWrongWorkerMessage "PinnedConn.send" 1 0` and
   `Runtime.laneOwnerWrongWorkerMessage "PinnedConn.recv" 1 0`. The owner's recv receives exactly the
   peer's `pfp3-peer` bytes (hex `706670332d70656572`, length `9`) and the owner's send succeeds
   (`ok`/`none`/`none`); the peer's recorded bytes are exactly `owner-ok` (hex `6f776e65722d6f6b`,
   length `8`), proving the foreign calls did not touch the socket. The liftIO-specific owner-lane
   refusal branch is source-inspected with the public reachability limit stated under Limits.
6. **Representation/opacity controls (`connless` provider and surface probes).** `Pinned.ret`/`bind`/
   `liftIO`/`handle` values execute across the separately compiled `Pfp3Provider` module boundary;
   `OwnerToken.same` of two public tokens from the same executor is `1` and from two fresh executors is
   `0`, both directly and through the provider module. Eleven public-surface probes hold: the exact
   signature/awaitability probe compiles; nine negative probes (`Pinned.run`, `Pinned.ofIO`, `Pinned.mk`,
   `Pinned.ofRun`, `Runtime.PinnedEnv`, `PinnedConn.mk`, `PinnedConn.adopt`, `OwnerToken.toImpl`,
   `OwnerToken.serial`) each resolve their positive control and fail name resolution with exactly one
   error for the forbidden name; the `Pinned` and `OwnerToken` raw-lowering probes fail with the full
   type-mismatch relation against their positive controls.
7. **Deterministic normalized wrapper-helper assertion and controls.** For each of the four lift modes
   (`lift-connless-generic`, `lift-connless-conn`, `lift-conn-generic`, `lift-conn-conn`), the fixture
   runs fresh callgrind processes at `N = 0` and `N = 100`, reads normalized per-symbol call counts from
   both dumps, prints one `PFP3-slope|mode=...|symbol=...|n0=...|n100=...|slope=...` row per symbol and
   one `PFP3-wrapper|mode=...|symbols=...|sumSlope=...` row, and requires the mode's slope sum over its
   assigned wrapper/helper symbol set to be exactly `0`.
   - Common to all four lift modes: `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_specImpl___redArg___lam__0___boxed`,
     `lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_OwnerToken_specImpl___lam__0___boxed`,
     `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_laneOwns`,
     `lp_leanin_LeanIn_Sched_Executor_OwnerToken_same`,
     `lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__0___boxed`,
     `lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__1`,
     `lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0`,
     `lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0___boxed`,
     `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_stepOwnerLane_x3f___lam__0___boxed`.
   - Every lift mode also includes
     `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_liftIOError___redArg___lam__0`
     (observed in both `Pinned.liftIO` and `PinnedConn.liftIO` base bodies).
   - Both connectionless modes include
     `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_noConnectionClosed___boxed`.
   - Both `PinnedConn.liftIO` modes include
     `lp_leanin_LeanIn_Runtime_PinnedConn_liftIO___redArg___lam__7___boxed`.
   - Both connection-backed modes include
     `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed`,
     `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed___boxed`, and
     `lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_specImpl___lam__0___boxed`.
   - The same-run positive symbol-detector control, in each lift mode on base and head, is the normalized
     slope of `lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed`; it must equal `100` at
     `N = 100` (printed as `PFP3-symctl|mode=...|symbol=...|n0=...|n100=...|slope=100|expected=100`). A
     zero or other slope is a setup failure, not a pass.
   - `lean_alloc_closure` is retained as a detector sanity signal only: `PFP3-control|mode=control-retbind|...`
     requires a positive slope (`> 0`), and `PFP3-alloc|mode=<lift-mode>|...` records the lift-mode slopes
     as observations with no ceiling and no allocation or regression claim. The absent-symbol control is
     `0` after normalization.
   - The parser self-test aggregates a suffixed clone split (`foo` and `foo'2` queried as `foo` gives
     `18`); malformed callgrind files, unresolved ids, bad calls lines and missing headers remain setup
     errors.

**Why.** The public lift entries are synchronous owner-lane steps whose refusal order and error kind are
part of the public contract, and the private spec/owner-token wrapper calls are observable through
compiled callers. Summing normalized per-symbol slopes over the wrapper/helper set binds the assertion
to the exact compiler-emitted calls this change removes rather than to a fragile allocation count, while
the same-run bind-lambda control and behavior arms keep the detector from passing on an empty or broken
callgrind graph.

## Reachability / Base observation — `red` at `13f76e660bbb507f457554f43a2f143ff64610a5`

At base `13f76e660bbb507f457554f43a2f143ff64610a5`, the public boundary exists and all six behavior arms
and eleven public-surface probes are green. The scenario's own `Then` fails on base at the normalized
wrapper/helper slope-sum assertion: the base compiled `Pinned.ret`/`bind`/`liftIO`/`PinnedConn.liftIO`
call the wrapper/helper lambdas per operation and base `OwnerToken.same` calls its wrapper/helper path,
so every lift mode's slope sum is positive, while on the present source tree the same contract bytes
read zero for every assigned wrapper/helper symbol.

Base observation taken in an isolated copy outside the repository:

```sh
git -C <repo> archive 13f76e660bbb507f457554f43a2f143ff64610a5 | tar -x -C <scratch>
cp tests/pinned-client-fastpath-contract.sh tests/pinned-client-fastpath-contract.lean <scratch>/tests/
cd <scratch>
flock -x <lockfile> bash -c \
  'timeout 900 nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP3'
```

The run exits `1` with:

```text
PFP3|Then failed|PFP3 normalized wrapper-symbol slope sum is nonzero: lift-connless-generic wrapper slope sum 2400 != 0; lift-connless-conn wrapper slope sum 2500 != 0; lift-conn-generic wrapper slope sum 2600 != 0; lift-conn-conn wrapper slope sum 2700 != 0
```

Base behavior and control lines:

```text
PFP3 arm lift ok
PFP3 arm close ok
PFP3 arm stop-closed ok
PFP3 arm stop-open ok
PFP3 arm foreign ok
PFP3 arm connless ok
PFP3-control|mode=control-retbind|n0=5|n100=105|slope=100
PFP3-alloc|mode=lift-connless-generic|n0=5|n100=105|slope=100
PFP3-alloc|mode=lift-connless-conn|n0=5|n100=105|slope=100
PFP3-alloc|mode=lift-conn-generic|n0=3|n100=103|slope=100
PFP3-alloc|mode=lift-conn-conn|n0=3|n100=103|slope=100
PFP3-symctl|mode=lift-connless-generic|symbol=lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed|n0=0|n100=100|slope=100|expected=100
PFP3-symctl|mode=lift-connless-conn|symbol=lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed|n0=0|n100=100|slope=100|expected=100
PFP3-symctl|mode=lift-conn-generic|symbol=lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed|n0=0|n100=100|slope=100|expected=100
PFP3-symctl|mode=lift-conn-conn|symbol=lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed|n0=0|n100=100|slope=100|expected=100
```

Base per-symbol normalized slopes and mode sums:

```text
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_specImpl___redArg___lam__0___boxed|n0=2|n100=402|slope=400
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_OwnerToken_specImpl___lam__0___boxed|n0=23|n100=423|slope=400
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_laneOwns|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin_LeanIn_Sched_Executor_OwnerToken_same|n0=11|n100=211|slope=200
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__0___boxed|n0=13|n100=313|slope=300
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__1|n0=2|n100=302|slope=300
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0|n0=12|n100=212|slope=200
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0___boxed|n0=11|n100=211|slope=200
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_stepOwnerLane_x3f___lam__0___boxed|n0=1|n100=101|slope=100
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_liftIOError___redArg___lam__0|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-connless-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_noConnectionClosed___boxed|n0=0|n100=100|slope=100
PFP3-wrapper|mode=lift-connless-generic|symbols=11|sumSlope=2400
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_specImpl___redArg___lam__0___boxed|n0=2|n100=402|slope=400
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_OwnerToken_specImpl___lam__0___boxed|n0=23|n100=423|slope=400
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_laneOwns|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin_LeanIn_Sched_Executor_OwnerToken_same|n0=11|n100=211|slope=200
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__0___boxed|n0=13|n100=313|slope=300
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__1|n0=2|n100=302|slope=300
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0|n0=12|n100=212|slope=200
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0___boxed|n0=11|n100=211|slope=200
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_stepOwnerLane_x3f___lam__0___boxed|n0=1|n100=101|slope=100
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_liftIOError___redArg___lam__0|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_noConnectionClosed___boxed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-connless-conn|symbol=lp_leanin_LeanIn_Runtime_PinnedConn_liftIO___redArg___lam__7___boxed|n0=0|n100=100|slope=100
PFP3-wrapper|mode=lift-connless-conn|symbols=12|sumSlope=2500
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_specImpl___redArg___lam__0___boxed|n0=6|n100=406|slope=400
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_OwnerToken_specImpl___lam__0___boxed|n0=39|n100=439|slope=400
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_laneOwns|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin_LeanIn_Sched_Executor_OwnerToken_same|n0=19|n100=219|slope=200
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__0___boxed|n0=27|n100=327|slope=300
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__1|n0=27|n100=327|slope=300
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0|n0=22|n100=222|slope=200
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0___boxed|n0=22|n100=222|slope=200
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_stepOwnerLane_x3f___lam__0___boxed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_liftIOError___redArg___lam__0|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed___boxed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-generic|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_specImpl___lam__0___boxed|n0=3|n100=103|slope=100
PFP3-wrapper|mode=lift-conn-generic|symbols=13|sumSlope=2600
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_specImpl___redArg___lam__0___boxed|n0=6|n100=406|slope=400
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_OwnerToken_specImpl___lam__0___boxed|n0=39|n100=439|slope=400
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_laneOwns|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin_LeanIn_Sched_Executor_OwnerToken_same|n0=19|n100=219|slope=200
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__0___boxed|n0=27|n100=327|slope=300
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__1|n0=27|n100=327|slope=300
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0|n0=22|n100=222|slope=200
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0___boxed|n0=22|n100=222|slope=200
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_stepOwnerLane_x3f___lam__0___boxed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_liftIOError___redArg___lam__0|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin_LeanIn_Runtime_PinnedConn_liftIO___redArg___lam__7___boxed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed___boxed|n0=0|n100=100|slope=100
PFP3-slope|mode=lift-conn-conn|symbol=lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_specImpl___lam__0___boxed|n0=3|n100=103|slope=100
PFP3-wrapper|mode=lift-conn-conn|symbols=14|sumSlope=2700
```

Head observation (current worktree head with uncommitted source changes) exits `0` with the same
behavior arms and probes green, `control-retbind` `5 -> 305` (slope `300`), lift-mode
`lean_alloc_closure` `5 -> 205` or `3 -> 203` (slope `200`), every assigned wrapper/helper slope `0`,
and every mode sum `0` (`symbols=11/12/13/14`, `sumSlope=0`); the positive symbol control reads `0 -> 100`
(slope `100`) in each mode. The full head slope rows are the same symbol sets above with
`n0=n100` and `slope=0` (including `PinnedConn_specImpl...lam__0___boxed` at `4 -> 4` in the
connection-backed modes).

## Limits

1. **No wall-time, throughput, ratio or threshold claim.** Only exact symbol call-count slopes and
   syntactic relations are asserted. `lean_alloc_closure` callgrind totals are recorded as detector
   sanity only (`control-retbind` slope `> 0`) and are not used as an allocation, ceiling or
   pre-change/post-change claim: `lean_alloc_closure` is `static inline` in `lean.h`, so callgrind `calls=`
   for it is an inlining artifact (base and head closure allocations at the call sites are the same
   after accounting for inlining). No elapsed-time assertion participates.
2. **LiftIO-specific owner-lane refusal branch is source-inspected only.** Every public route
   (`Pinned.start`/`startOn`, `serveGroupCarriers`, connection routes) constructs a `PinnedEnv` whose
   owner is the lane that executes the body, and there is no public `Pinned` constructor, eliminator,
   `run` or run-with-env; the negative probes confirm those public names are absent. The refusal branch
   for a mismatched firing lane is therefore recorded as source-inspected on the same `laneOwns` +
   `laneRefusal` path as the public `foreign` control, which exercises the shared lane refusal with the
   exact `laneOwnerWrongWorkerMessage` messages on public `PinnedConn.send`/`recv`.
3. **No private state or internal names are read.** The caller imports only public tree modules; the
   provider module is a separately compiled public-API module; the fixture never reads `PinnedEnv`,
   `spec`, `ofRun`, `run`, a route table, a listener field or a private flag. Callgrind symbol names are
   observations of the compiled binary, not calls made by the caller.
4. **Representation/unsafe-cast qualification stays at the public boundary.** The contract verifies
   `Pinned`/`Pinned.Repr` and `OwnerToken`/`OwnerStop` opacity through the PA1 negative probes, public
   `Pinned` operation values across the separate provider module boundary, and public `OwnerToken.same`
   for two tokens from one executor and two fresh executors. It does not claim a kernel proof of the
   private `unsafeCast`/`implemented_by` helpers; the generated-C representation observation is recorded
   outside this behavior fixture.
5. **Scope.** Connectionless arms use no socket and check only the route-live gate; connection-backed
   arms check owner, route-live, connection-close and action order against one local loopback peer.
   No cancellation/preemption of a running lifted action, timer, deadline, external network or service
   participates.
