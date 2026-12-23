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

# Pinned client owner-lane and session/stream fast-path contracts (PFP1, PFP2, PFP4)

The same caller file, build setup and loopback peer idiom carry three further selectors. From the
repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP1
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP2
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP4
```

Each selector builds `tcpClient`, the interpreter loader and native dependencies, a separately compiled
provider module (`Pfp3Provider`), compiles `tests/pinned-client-fastpath-contract.lean` as a temporary
downstream caller, starts only same-host `127.0.0.1` loopback Python peers, and exits `0` only when
every named behavior field, peer record, parser self-test, control and symbol-count assertion holds;
exit `1` is the scenario's own `Then` failure and exit `2` is setup only (build, compile, link, peer
staging, malformed or absent record, parser failure, absent-symbol control failure, positive control
failure, or a bounded watchdog expiry). No live clock, timer, sleep, language model, HTTP, TLS or
external service participates; the deadline control uses the public virtual `HarnessClock`.

All scenario behavior records are one strict line
`record:pinnedFastpath|case=PFP<n>|arm=<arm>|...` with ordered nonempty fields and `done=1`. All
measurement records are the five-member
`pinnedFastpathMeasure|n=<N>|mode=<mode>|lifts=<N>|done=1`. Fresh callgrind runs use
`valgrind --tool=callgrind --quiet`, normalize a trailing `'<digits>` clone suffix in `fn`/`cfn`
names, check the absent symbol is `0`, and require the same-run positive symbol-detector control
`lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed` to read slope `100` in its
`control-retbind` measurement (a zero control is a setup error).

## PFP1 — `PinnedClient.send`/`sendAll` owner-lane eager write fast path

**Actor.** A downstream public-API-only Lean caller on the owning carrier lane of one fresh metered
executor, holding a public `PinnedClient` connected to a local loopback Python peer that drains and
records exact bytes.

**Boundary.** Public `PinnedClient.connect`, `PinnedClient.send`, `PinnedClient.sendAll`,
`PinnedClient.close`, `PinnedClient.connectedStream` with public
`LeanIn.Net.ConnectedStream.finish`, `PinnedClient.recv`, public `Pinned.awaitTask`/`Task.Async`,
and the peer's byte/EOF records.

**Given.** One loopback peer per arm: a byte-draining peer for `send-eager`; a gated peer with a
small receive window that withholds reads until a FIFO release for `send-partial`; and a
six-connection sequential peer for `send-controls` (busy parked write, closing window, released
handle, write-side finish, reset after synchronized marker, fresh success control). Deterministic
in-memory gates/counters and FIFOs only; no private state is read.

**When.** The caller connects on the owner lane and drives the public calls in one process per arm;
the peer records exact bytes/EOF or reset state.

**Then.** All behavior controls and the callgrind assertion hold:

1. **`send-eager`.** `connect`, `send("pfp1-alpha")`, `sendAll(["pfp1-","beta"])`,
   `send(ByteArray.empty)`, `sendAll(#[])` and
   `sendAll([empty; "pfp1-"; empty; "x"])` return `.ok ()`; `close` returns `.ok ()`; the peer's
   complete record is exactly the concatenated bytes
   `pfp1-alphapfp1-betapfp1-x` (hex
   `706670312d616c706861706670312d62657461706670312d78`, length 25), with no duplicate, omitted or
   extra bytes and EOF after them. The byte-record detector is itself checked in the same run: the
   exact expected hex/len is accepted and a synthetic duplicated-prefix or omitted-tail record is
   rejected.
2. **`send-partial`.** The peer is gated and a small receive buffer withholds `sendAll` of a
   patterned 16 MiB payload (`16 * 1 MiB` of byte `0x5a`); while the first write is parked the second
   `send("busy-probe")` returns `.error .busy`; releasing the gate lets the first `sendAll` return
   `.ok ()`; a following `send("after-partial")` returns `.ok ()`; `close` returns `.ok ()`; the
   peer records length `16777229`, prefix length `16777216` all `0x5a`, suffix exactly
   `after-partial`, no `busy-probe` bytes, and EOF. If the first write completed before the second
   call, the fixture exits `2` (setup), not `0`.
3. **`send-controls`.** Busy parked write returns `.error .busy` and the parked write succeeds;
   closing-window (PC4L order) gives `close = .ok`, send during close = `.error .busy`, send after
   release = `.error .closed`; a released handle refuses `send`/`sendAll` as `.error .closed` with
   no peer bytes; `ConnectedStream.finish` on `PinnedClient.connectedStream` returns success and is
   idempotent, later `send`/`sendAll` return exact
   `.error (.io "PinnedClient: the write side is shut down")`, a peer byte `0x46` is still
   receivable, and `close` returns `.ok`; after a synchronized `SO_LINGER=0` reset both sends return
   typed `.io` write-failure errors (observed first
   `a socket write failed: ECONNRESET (-104)`, second `Io: the connection is closed`) with no extra
   peer bytes; a fresh-handle success control sends `control-ok` and closes cleanly. Every peer
   connection's byte record is checked.
4. **Callgrind `send-full` / `sendall-full`.** Fresh processes at `N=0` and `N=100` run a fixed
   Pinned loop of `PinnedClient.send("x")` or `PinnedClient.sendAll(["x"])` on one connected client
   whose peer drains, then close. `send-full` requires
   `np_ctx_owner_try_write` slope exactly `100` and `np_ctx_owner_try_writev` slope `0`;
   `sendall-full` requires `np_ctx_owner_try_writev` slope exactly `100` and
   `np_ctx_owner_try_write` slope `0`. In both modes the observed present loop symbol
   `lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed` reads slope `100`, the
   absent symbol reads `0`, and the queued/registration helpers read slope `0`:
   `lp_leanin_LeanIn_Task_Join_new___redArg`,
   `lp_leanin_LeanIn_Task_Join_new___boxed`, `np_uv_ctx_write_t`, `np_uv_ctx_writev_t`,
   `lp_leanin_LeanIn_Runtime_Io_send`, `lp_leanin_LeanIn_Runtime_Io_sendAll`,
   `lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal`, their `__lam__0/__lam__1` helpers,
   `lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_freshTicket` (and boxed),
   `withdrawRawTicket`, `tryRegisterRawCtx` and `register`. `Task_Cancel_new` (slope `100`),
   `Std_Mutex_new___redArg` (slope `400`) and `lean_io_basemutex_new` (slope `400`) are recorded as
   observations only; no cancellation or allocation claim is made.

**Head observation (green).** The `send-eager`, `send-partial` and `send-controls` arms print their
ok lines; `control-retbind` prints `Pinned_bind... n0=0 n100=100 slope=100`; both full modes print
`np_ctx_owner_try_write`/`try_writev` slopes `100`/`0` and `0`/`100`; every queued/registration
row prints `n0=0 n100=0 slope=0` except `Io_freshTicket` and `Io_register` which stay constant at
`1 -> 1`; every mode's positive symbol row prints `slope=100`; the summary is
`PFP1|ok|arms=3|positiveSymbolControl=Pinned_bind|done=1` with exit `0`.

**Base observation (`red`).** At base commit
`13f76e660bbb507f457554f43a2f143ff64610a5`, in an isolated archive copy (`git archive
13f76e660bbb507f457554f43a2f143ff64610a5 | tar -x -C <scratch>` outside the repository,
with the three contract files copied in and `tcpClient`, the loader and native deps built there),
the same command:

```bash
cd <scratch>
flock -x <lockfile> bash -c \
  'timeout 900 nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP1'
```

exits `1` on the scenario's own `Then`. All three behavior arms print `ok` before the
callgrind assertion. Base `control-retbind` positive symbol control is
`Pinned_bind... n0=0 n100=100 slope=100`, the absent shape reads `0`, and the parser
self-tests pass. The base normalized slopes are:

```text
send-full:  np_ctx_owner_try_write 0->0 (0)   np_ctx_owner_try_writev 0->0 (0)
            np_uv_ctx_write_t 0->100 (100)    Io_send 0->100 (100)
            Io_send___lam__0 0->100 (100)     Io_send___lam__1 0->100 (100)
            Io_register 1->101 (100)          Join_new___redArg 4->104 (100)
            Cancel_new 3->103 (100)           Std_Mutex_new 67->567 (500)
            lean_io_basemutex_new 69->569 (500)  Pinned_bind...boxed 3->103 (100)
            other queried queued/registration rows 0
sendall-full: np_ctx_owner_try_writev 0->0 (0)  np_ctx_owner_try_write 0->0 (0)
            np_uv_ctx_writev_t 0->100 (100)   Io_sendAll 0->100 (100)
            Io_sendAllWithRefusal___lam__0 0->100 (100)
            Io_sendAllWithRefusal___lam__1 0->100 (100)
            Join_new___redArg 4->104 (100)    Cancel_new 3->103 (100)
            Std_Mutex_new 67->567 (500)       lean_io_basemutex_new 69->569 (500)
            Pinned_bind...boxed 3->103 (100)
            other queried queued/registration rows 0
```

The exact own-`Then` line is:

```text
PFP1|Then failed|PFP1 callgrind assertion: send-full owner_try_write slope 0 != 100; sendall-full owner_try_writev slope 0 != 100; pfp1-send-full lp_leanin_LeanIn_Task_Join_new___redArg slope 100 != 0; pfp1-send-full np_uv_ctx_write_t slope 100 != 0; pfp1-send-full lp_leanin_LeanIn_Runtime_Io_send slope 100 != 0; pfp1-send-full lp_leanin_LeanIn_Runtime_Io_send___lam__0 slope 100 != 0; pfp1-send-full lp_leanin_LeanIn_Runtime_Io_send___lam__1 slope 100 != 0; pfp1-send-full lp_leanin___private_LeanIn_Runtime_Io_0__LeanIn_Runtime_Io_register slope 100 != 0; pfp1-sendall-full lp_leanin_LeanIn_Task_Join_new___redArg slope 100 != 0; pfp1-sendall-full np_uv_ctx_writev_t slope 100 != 0; pfp1-sendall-full lp_leanin_LeanIn_Runtime_Io_sendAll slope 100 != 0; pfp1-sendall-full lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal___lam__0 slope 100 != 0; pfp1-sendall-full lp_leanin_LeanIn_Runtime_Io_sendAllWithRefusal___lam__1 slope 100 != 0
```

**Why.** The public send path is synchronous on the owning lane, and the removed queued path is
observable only through its native eager export versus its queued native/registration/Join calls
and public typed outcomes/peer bytes. The positive symbol and byte-detector controls keep the
callgrind graph and peer recorder from passing on an empty or broken measurement.

**Limits.** No wall-time, throughput, ratio or threshold claim; public API only; loopback only;
no live clock/model/external service; no public API/opacity change; the 16 MiB arm's native
partial-versus-decline split depends on the kernel socket buffer, so the claim is exact bytes,
no duplicate/loss and typed outcomes plus the separate eager-export slope; private
`State.writeFallback` is not read; the reset arm's exact carrier messages are recorded (both typed
`.io`); deferred plan limits (zero-allocation arbitrary `Pinned`, representation/compiler lowering,
`PinnedCell`/`mark_mt`, Join/Cancel/native redesign, ticketless client I/O API/native,
`Transport.lean` edits, downstream adoption, arbitrary `Pinned.awaitTask` contract, `IO.getTID`
arming deferral, no throughput/wall-time claim) stand.

## PFP2 — no-controls `PinnedClient.recv` fast path

**Actor.** A downstream public-API-only Lean caller on one fresh metered executor's owner lane,
holding a public `PinnedClient` connected to a local loopback peer that scripts exact sends,
half-close/EOF, reset and withholding gates.

**Boundary.** Public `PinnedClient.recv`, `PinnedClient.recv?`, `PinnedClient.recvUntil?`,
`PinnedClient.transport` (`recv?`, `recvSized?`), `PinnedClient.close`, public
`Task.Join`/`Task.Cancel`/`Task.Sync` gates and the loopback peer records.

**Given / When.** One loopback peer per arm scripts the gated sends, EOF, mid-stream reset and
withholding; the caller runs on the public owner lane through `Runtime.withCarrierLoop` /
`Runtime.runOn`, with a public virtual `HarnessClock` for the 1 ms deadline control and FIFO/file
gates for deterministic ordering.

**Then.** The five behavior arms and the callgrind assertion hold:

1. **`recv-suffix-eof`.** A pre-resolved controlled `recv?` returns outer `none` while the peer is
   silent and starts one read; after the peer sends `abcde`, three `recv (size := 2)` calls return
   `ab` (`6162`), `cd` (`6364`), `e` (`65`); after a gated half-close the 4th/5th/6th calls return
   `.ok none` (`ok:none`). A second connection's owner control returns `z` (`ok:some:7a`) then
   `ok:none`. Peer records: `conn1Sent=6162636465`, `conn2Sent=7a`.
2. **`recv-busy-release`.** A parked first `recv` makes the second return `.error .busy`; a
   `send("duplex")` returns `.ok ()`; the peer then releases `reply`, the first recv returns
   `ok:some:7265706c79`, and the following recv returns `ok:some:6e657874`; the peer records exactly
   `duplex` (hex `6475706c6578`, len 6).
3. **`recv-close`.** A parked first recv is settled `.error .closed` by a public `close` returning
   `.ok ()`; the next recv returns `.error .closed`; a repeated close returns `.ok ()`; the peer
   records zero bytes and EOF.
4. **`recv-error`.** After the peer's synchronized `SO_LINGER=0` reset, the record carries
   `resetAck=reset`, first and second recv both typed errors (observed first
   `error:io:a socket read failed: ECONNRESET (-104)`, second
   `error:io:a socket read failed: ECANCELED (-125)`, both `error:io:` with `same=1`), and a second
   connection's affirmative control returns `ok` (`6f6b`) then `ok:none`.
5. **`recv-controlled`.** Pre-resolved `recv?` returns `none` and does not consume the later byte
   `5a`; unresolved-stop `transport.recv?` with virtual 1 ms deadline returns `error:deadline`
   (`deadlineAdvanced=1`) and leaves `59` for the next recv; `transport.recvSized?` returns
   `some:some:6162` and the next read returns `ok:some:6364`; `recvUntil?` returns
   `found:68656c6c6f0d0a` with next `rest` (`72657374`), `capped` with next
   `616263646566`, `eof:7461696c`, `found:-` for empty delimiter, and `capped` for `maxLen=0`.
6. **Callgrind `recv-eof`, `recv-suffix`, `recv-wait`.** Fresh processes at `N=0/100` (and `N=0/1`
   for `recv-wait`) run public `recv` loops on one connection; `recv-eof` requires
   `np_ctx_owner_read_buffered` slope `100` and zero slopes for the Join/Cancel families, both
   `Task_Async_spawn` top/redArg and the invoked `Task_Async_spawn___redArg___lam__2` family,
   `Io_recv`/`Io_recvCore`, and all four Leaf `race`/`redArg`/`lam__3`/`lam__3___boxed` rows;
   `recv-suffix` requires `Task_Join_new` family slope in `[-1,1]`, zero Cancel and the same
   spawn/`Io_recv`/`Io_recvCore`/Leaf rows, and records `owner_read_buffered=0`; `recv-wait`
   requires `owner_read_buffered=1`, Join family `3`, Cancel family `0`, the invoked spawn
   family `Task_Async_spawn___redArg___lam__2` plus `___boxed` slope `1` with `Task_Async_spawn`
   top/redArg zero ceilings, Leaf top/redArg/`lam__3`/`lam__3___boxed` zero, `Io_recv=1`, and
   `Io_recvCore=0`. Every mode queries `Pinned_bind...__boxed` as an observation row, the absent
   symbol `0`, and same-invocation `control-retbind` positive symbol slope `100`.

**Measured head observation (green).** The behavior arms all print their `ok` lines on the
present head. The measured callgrind rows are:

```text
PFP2 head: owner_read_buffered / Join_new___redArg / Join_boxed / Cancel_new / Cancel_boxed /
           Async_spawn / Async_spawn_redArg / Async_spawn_lam2 / Spawn_lam2_boxed /
           Io_recvCore / Io_recv / Leaf_race / Leaf_redArg / Leaf_lam3 / Leaf_lam3_boxed /
           Pinned_bind_boxed (slope)
recv-eof:    100 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0
recv-suffix:   0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0 / 0
recv-wait:     1 / 3 / 0 / 0 / 0 / 0 / 0 / 1 / 0 / 0 / 1 / 0 / 0 / 0 / 0 / 0
```

`control-retbind` prints `Pinned_bind... n0=0 n100=100 slope=100`; absent shape `0`. The
invoked `Task_Async_spawn` closure is `lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2`
(slope `1` in `recv-wait`, `0` in the other modes) while top/`___redArg` remain `0`; the invoked
Leaf constructor is `lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3___boxed` (head `0` in
all modes; base `100` in `recv-eof`, `1` in `recv-wait`, `0` in `recv-suffix`), with
top/`___redArg`/`lam__3` all `0`; `recv-wait` `Join_new` family is `3` because one native wait
allocates the `Io.recv` completion Join, the spawned read's Join and the slot readiness Join
(`Io_recv=1`, `Io_recvCore=0`). The fixture asserts those exact measured rows and exits `0` on
the present head; the base run below exits `1` on its own `Then`.

**Base observation (`red`).** At base
`13f76e660bbb507f457554f43a2f143ff64610a5`, in the isolated archive copy (`git archive
13f76e660bbb507f457554f43a2f143ff64610a5 | tar -x -C <scratch>`, contract files copied in,
`tcpClient`/loader/native deps built there), the same command:

```bash
cd <scratch>
flock -x <lockfile> bash -c \
  'timeout 900 nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP2'
```

exits `1` on the own `Then` after all five behavior arms print `ok`. `control-retbind`
positive symbol control is `n0=0 n100=100 slope=100` and the absent shape reads `0`. The base
normalized slopes are:

```text
recv-eof:    owner_read_buffered=0
             Join_new___redArg 8->608 (600), Join_boxed=0
             Cancel_new 3->203 (200), Cancel_boxed=0
             Async_spawn/redArg=0, Async_spawn_lam2 2->202 (200), lam2_boxed 200
             Io_recv 1->101 (100), Io_recvCore=0
             Leaf_race=0, Leaf_redArg=0, Leaf_lam3=0, Leaf_lam3_boxed 1->101 (100)
             Pinned_bind...boxed=0
recv-suffix: owner_read_buffered=0
             Join_new___redArg 12->112 (100), Join_boxed=0
             Cancel_new 4->104 (100), Cancel_boxed=0
             Async_spawn/redArg=0, spawn_lam2/lam2_boxed=0
             Io_recv 1->1 (0), Leaf_race/redArg/lam3/lam3_boxed slope 0 (lam3_boxed 2->2)
             Pinned_bind...boxed=0
recv-wait:   owner_read_buffered 0->1 (1)
             Join_new___redArg 2->8 (6), Join_boxed=0
             Cancel_new 1->3 (2), Cancel_boxed=0
             Async_spawn/redArg=0, Async_spawn_lam2 0->2 (2), lam2_boxed 2
             Io_recv 0->1 (1), Io_recvCore=0
             Leaf_race/redArg/lam3=0, Leaf_lam3_boxed 0->1 (1)
             Pinned_bind...boxed=0
```

The exact own-`Then` line is:

```text
PFP2|Then failed|PFP2 callgrind assertion: recv-eof owner_read_buffered slope 0 != 100; recv-eof lp_leanin_LeanIn_Task_Join_new___redArg slope 600 != 0; recv-eof lp_leanin_LeanIn_Task_Cancel_new slope 200 != 0; recv-eof lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2 slope 200 != 0; recv-eof lp_leanin_LeanIn_Task_Async_spawn___redArg___lam__2___boxed slope 200 != 0; recv-eof lp_leanin_LeanIn_Runtime_Io_recv slope 100 != 0; recv-eof lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3___boxed slope 100 != 0; recv-suffix join family slope 100 outside [-1, 1]; recv-suffix lp_leanin_LeanIn_Task_Cancel_new slope 100 != 0; recv-wait owner_read_buffered slope 0 != 1; recv-wait join family slope 6 != 3; recv-wait cancel family slope 2 != 0; recv-wait spawn invoked family slope 4 != 1; recv-wait lp_leanin_LeanIn_Runtime_Leaf_race___redArg___lam__3___boxed slope 1 != 0
```

**Why / Limits.** No wall-time, throughput, ratio or threshold claim; public API only; loopback
only; no live clock/model/external service; controlled `recv?`/`recvSized?`/`recvUntil?` share
the private `PinnedSlot` copy of `Transport.ReadSlot` (public shapes only); no native
ticket/route/Join/Cancel-free wait is claimed (the wait still allocates the plain readiness Join
and one spawned read, plus the native read completion Join); `PinnedClient` state/suffix/slot
remain `Std.Mutex`; the error-mapping arm records the observed carrier messages and requires both
reads to be typed `.io` (or `.closed` if the loop is gone) errors of the same kind, rejecting success/EOF; deferred plan limits stand.

## PFP4 — folded owner/direction/session gates and owner-only `OwnerLaneCell` state

**Actor.** An owner carrier worker (fresh public executor carrying a `PinnedClient`, session,
stream and body sources over one loopback peer) with a foreign public Pinned body on worker 1
whose TID is the worker-1 carrier TID and differs from the owner TID, plus the public unbound
`LeanIn.Async.awaitOp` connect control.

**Boundary.** Public `PinnedClient` (`connect`, `send`, `sendAll`, `recv`, `recv?`,
`recvUntil?`, `transport.recvSized?`, `close`, `connectedStream.finish`, `openSession`,
`pinnedClientOwnerRefusalMessage`, `pinnedClientConnectNoOwnerMessage`), `ClientSession`
(`openStream`, `close`), `StreamHandle` (`requestBody`, `responseBody`, `pumpRequest`,
`finishRequest`, `cancel`, `close`), `PinnedBodySource`, public
`Runtime.Pinned.liftIO`/`awaitTask`/`spawn`/`handle`, `Pinned.startOn`, `PinnedEntry.await`,
public `Task.Sync` gates and the peer byte/EOF record.

**Given / When.** One same-host loopback peer per arm: an exchange peer that reads until the
request write-side EOF, then sends the scripted response and half-closes; a withholding peer for
the dirty teardown; and a synchronized owner/foreign ordering for the owner-refusal arm. One
process per arm; no private state is read.

**Then.** The three behavior arms and the callgrind assertion hold:

1. **`exchange`.** On a public route handler, `connect`, `openSession`, `openStream`, `requestBody`,
   three `pumpRequest` calls (`ab`=`6162`, `cd`=`6364`, `none`), `sourceCloseCount=1`,
   `responseBody`, three `responseBody.next` calls (`resp2`=`7265737032`, `ok:none`, `ok:none`),
   and idempotent stream/session closes all return their typed success; owner TID equals the
   carrier TID (`ownerTid == metric0Tid`); the peer's complete request record is `abcd` (len 4)
   and EOF.
2. **`teardown`.** Clean stream close after request/response EOF clears the active slot so a
   second `ClientSession.openStream` succeeds; repeated stream/session closes are `.ok ()`; a
   closed client refuses `.error .closed`. On the dirty connection, the first pump is parked on a
   gated source, the second pump returns `.error .busy`, release lets it return `chunk`
   (`6368756e6b`); a parked response read makes a second response read and response close return
   `.error .busy`; `cancel` returns `.ok ()`, the parked response settles `.error .closed`,
   repeated cancel is `.ok ()`, close is `.ok ()`, cancel after close refuses `.error .closed`,
   `openStream` on the closed session refuses `.error .closed`, repeated session close is
   `.ok ()`, the closed client's send refuses `.error .closed`, source close count is `1` and
   source next count `1`; the withholding peer sees the exact request chunk and EOF.
3. **`owner-refusal`.** The foreign body on worker 1 (TID equals worker-1 carrier TID and differs
   from owner TID) receives exact `pinnedClientOwnerRefusalMessage` `.error (.io ...)` for
   `PinnedClient.send`, `sendAll`, `recv`, `recv?`, `recvUntil?`, `transport.recvSized?`,
   `close`, `openSession`; `ClientSession.openStream`/`close`; and all `StreamHandle` operations
   `requestBody`, `responseBody`, `requestBody.next`/`close`, `responseBody.next`/`close`,
   `pumpRequest`, `finishRequest`, `cancel`, `close`; `connectedStream.finish` returns
   `error:stream:io:<ownerRefusal "PinnedClient.finish">`. A same-run exact-message detector
   accepts the owner/refusal literal and rejects wrong-op, missing-carrier-phrase and mixed
   unbound-connect near-misses. No foreign byte, source next/close increment or phase change
   occurs (`foreignSourceNextCount=0`, `foreignSourceCloseCount=0`). The owner then performs a
   successful exchange on the same handles (`owner-req`=`6f776e65722d726571`, response
   `owner-resp`=`6f776e65722d72657370`, source close count `1`); the peer sees only `owner-req`.
   Public unbound `awaitOp` `PinnedClient.connect` returns exact
   `.error (.io pinnedClientConnectNoOwnerMessage)` (`unboundMatch=1`), with the owner connect
   control succeeding.
4. **Callgrind `pure-gates`.** `N=0/100` fresh processes loop over `openSession`, `openStream`,
   `requestBody`, `responseBody`, response-source close and request-source close on one live
   client. Head requires `Pinned.awaitTask` top slope `0` and `___redArg` slope `100` (the
   documented `responseBody` source-construction cost of building `next := responseNext impl`),
   both mutex family slopes `0`, owner-lane cell `new=200`, `mark_on_publish=200`, `get=900`,
   `set=200`, `swap=0`, `destroy=0`, all queried `withCtx`/`requireOwner`/`requireOwnerP`/
   `ownerHere?` wrapper ceilings `0`, registered-lane owner-check sum top+`___redArg` `600`
   (observed top `0`, redArg `600`), and same-run positive symbol control `100`; the per-mode
   `Pinned_bind...__boxed` pure-gates row is an observation only. Base is positive in awaitTask,
   Mutex and wrapper rows and `0` in all six owner-lane cell rows.

**Measured head observation (green).** All three behavior arms print `ok` on the present head.
`PFP4-symctl` (`control-retbind`) is `n0=0 n100=100 slope=100`; the head rows are:

```text
awaitTask top=0  awaitTask___redArg=100  Std_Mutex_new=0  lean_io_basemutex_new=0
np_owner_lane_cell_new=200  mark_on_publish=200  get=900  set=200  swap=0  destroy=0
withCtx=0  withCtx_redArg=0  withCtx_lam0=0  withCtx_lam0_boxed=0
requireOwner=0  requireOwner_lam0=0  requireOwner_lam0_boxed=0  requireOwner_lam1=0
requireOwner_lam1_boxed=0  requireOwner_lam2=0  requireOwner_lam2_boxed=0  requireOwnerP=0
ownerHere=0  ownerHere_boxed=0
OwnerStop_firesOnRegisteredLane=0  OwnerStop_firesOnRegisteredLane_redArg=600
OwnerStop_firesOnRegisteredLane_boxed=0  LaneProvenance_classify=600
Pinned_bind...boxed=900 (pure-gates loop; control-retbind is 100)
```

`Pinned.awaitTask___redArg` measures `100` because public `responseBody` constructs the
`next := responseNext impl` field value, and that constructor invokes `Pinned.awaitTask` once per
returned source even though `next` is not called; the top `awaitTask` symbol remains `0`. All
six owner-cell values, the owner-check sum (`OwnerStop_firesOnRegisteredLane` top `0`, redArg
`600`, sum `600`), both mutex zeros and all queried wrapper zero ceilings match the assertion;
the `Pinned_bind...boxed` pure-gates row is `900` (multiple Pinned binds per iteration) while
the same-run `control-retbind` positive symbol control is `100`. Wrapper spelling observations
are recorded: `requireOwnerP` reads `0` on both base and head (inlined/absent as a callable
symbol), as do `withCtx`, `withCtx_redArg`, `requireOwner` and `requireOwner_lam0`/`lam2`; the
observed per-iteration base wrapper rows are `withCtx_redArg_lam0`/`lam0_boxed` `600`,
`requireOwner_lam0_boxed` `600`, `requireOwner_lam1`/`lam1_boxed` `600`,
`requireOwner_lam2_boxed` `600` and `ownerHere` `600`. The fixture asserts these exact rows and
exits `0` on the present head; the base run below exits `1` on its own `Then`.

**Base observation (`red`).** At base
`13f76e660bbb507f457554f43a2f143ff64610a5`, in the isolated archive copy (`git archive
13f76e660bbb507f457554f43a2f143ff64610a5 | tar -x -C <scratch>`, contract files copied in,
`tcpClient`/loader/native deps built there), the same command:

```bash
cd <scratch>
flock -x <lockfile> bash -c \
  'timeout 900 nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP4'
```

exits `1` on the own `Then` after `exchange`, `teardown` and `owner-refusal` print `ok`.
`control-retbind` positive symbol control is `n0=0 n100=100 slope=100`; absent shape `0`.
Base normalized slopes:

```text
awaitTask top 0->0 (0)     awaitTask___redArg 2->802 (800)
Std_Mutex_new 67->2667 (2600)       lean_io_basemutex_new 69->2669 (2600)
np_owner_lane_cell_new/mark_on_publish/get/set/swap/destroy all 0
withCtx 0->0 (0)   withCtx_redArg 0->0 (0)
withCtx_lam0 / lam0_boxed 2->602 (600)
requireOwner 0->0 (0)  lam0 0  lam0_boxed 1->601 (600)
requireOwner_lam1 / lam1_boxed 1->601 (600)  lam2 0  lam2_boxed 1->601 (600)
requireOwnerP 0->0 (0)   ownerHere 1->601 (600)   ownerHere_boxed 0
OwnerStop_firesOnRegisteredLane 0  redArg 4->604 (600)  boxed 0
LaneProvenance_classify 10->1210 (1200)
Pinned_bind...boxed 3->2503 (2500)
```

The exact own-`Then` line is:

```text
PFP4|Then failed|PFP4 callgrind assertion: pure-gates awaitTask redArg slope 800 != 100; pure-gates l_Std_Mutex_new___redArg slope 2600 != 0; pure-gates lean_io_basemutex_new slope 2600 != 0; pure-gates lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg___lam__0 slope 600 != 0; pure-gates lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_withCtx___redArg___lam__0___boxed slope 600 != 0; pure-gates lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__0___boxed slope 600 != 0; pure-gates lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__1 slope 600 != 0; pure-gates lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__1___boxed slope 600 != 0; pure-gates lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_requireOwner___lam__2___boxed slope 600 != 0; pure-gates lp_leanin___private_LeanIn_Net_Tcp_0__LeanIn_Net_Tcp_PinnedClient_ownerHere_x3f slope 600 != 0; pure-gates owner_lane_cell_new slope 0 != 200; pure-gates owner_lane_cell_mark_on_publish slope 0 != 200; pure-gates owner_lane_cell_get slope 0 != 900; pure-gates owner_lane_cell_set slope 0 != 200
```

**Why / Limits.** No wall-time, throughput, ratio or threshold claim; public boundary only;
loopback only; no live clock/model; no public API/opacity/refusal text change; `OwnerLaneCell`
has no runtime foreign guard (the owner gate precedes every cell access and the foreign arm
proves refusal before state; source inspection is the limit); cells are published at creation
and never destroyed because closed handles still answer state-based outcomes; `PinnedClient`
state/suffix/`PinnedSlot` remain `Std.Mutex`; pure gates as synchronous `Pinned.liftIO` are not
cancellation points while actual I/O/settlement awaits keep `Pinned.awaitTask` semantics;
deferred plan limits stand.

# PFP5 — reader-facing fast-path/limits and owned pin marker detector

**Actor.** A reader/contributor checking the repository's owned documentation and pin text at a
fresh checkout. No Lean or native build, runtime, loopback peer, clock, network or callgrind is
involved; the detector reads tracked text files from the repository root.

**Boundary.** Thirteen tracked text paths: `docs/interface.md`, `docs/async-guide.md`,
`docs/pinned-conn.md`, `docs/transport.md`, `docs/design/06-io-and-timers.md`,
`docs/design/13-runtime-contract.md`, `docs/decisions.md`, `docs/PERFORMANCE.md`, `README.md`,
`AGENTS.md`, `tests/pinned-owner-lane-contract.sh`, `tests/dogfood-census-contract.md`, and
`tests/lock-executor-hotpath-contract.sh`. Only exact literal substring presence/absence is
observed; no line numbers, source/build state or non-owned pages are read.

**Outcome and exit shape.** Every required literal is checked in order. Each check emits
`PFP5-marker|file=<repo-relative path>|id=<stable id>|present=0|1`; the same-run positive
detector-validity control emits
`PFP5-control|file=docs/PERFORMANCE.md|id=existing-p300-heading|present=1|done=1` and is
required on both base and head. A missing control exits `2` as a setup error
(`detector-validity control existing-p300-heading absent`); a missing named input file exits `2`;
any missing required marker exits `1` on `Then` with
`PFP5|Then failed|<missing count> required markers absent: <file:id,...>`. All markers present
emits `PFP5|ok|files=13|markers=210|limitsClauses=11|positiveControl=existing-p300-heading|done=1`
and exits `0`. The pure-text dispatch occurs before any `.lake` directory creation or build/
compile/Lean/peer/callgrind step.

**Required markers (file, stable id, exact literal):**

```text
docs/interface.md|interface-302-bounded-heading|**Bounded client-Pinned internal fast paths (issue #302).**
docs/interface.md|interface-eager-send-recv-gates-heading|**PinnedClient eager send, no-controls recv and folded gates.**
docs/async-guide.md|async-302-bounded-heading|### Bounded client-Pinned internal fast paths (issue #302)
docs/pinned-conn.md|pinned-conn-302-bounded-heading|## Bounded client-Pinned internal fast paths (issue #302)
docs/transport.md|transport-302-bounded-heading|**The owner-pinned client's bounded fast paths (issue #302).**
docs/design/06-io-and-timers.md|design06-302-bounded-heading|**Bounded client-Pinned fast paths (issue #302).**
docs/design/13-runtime-contract.md|design13-302-bounded-heading|**Bounded client-Pinned internal fast paths (issue #302).**
docs/decisions.md|decisions-302-additive-heading|**Later additive note — bounded client-Pinned internal fast paths (issue #302).**
README.md|readme-302-slice-heading|The bounded client-Pinned internal fast-path slice (issue #302) is implemented
AGENTS.md|agents-302-record-pointer|The P302 bounded client-Pinned fast-path record is in `docs/PERFORMANCE.md`
docs/PERFORMANCE.md|performance-302-heading|## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)
docs/PERFORMANCE.md|performance-302-1-heading|### P302.1 Provenance, sources, commands and host snapshots
docs/PERFORMANCE.md|performance-302-2-heading|### P302.2 Callgrind symbol slopes and counts
docs/PERFORMANCE.md|performance-302-3-heading|### P302.3 Behavior controls, base red, decision and deferred limits
docs/interface.md|interface-no-public-change|no public signature, typed outcome, awaitability-row, opacity or refusal-text change
docs/interface.md|interface-liftio-direct-step|run as one direct `Task.EAsync` step that reads the firing context's owner identity inline
docs/interface.md|interface-connectionless-closedflag|a connectionless `Pinned.start`/`Pinned.startOn` environment carries `closedFlag := none` and checks only route liveness
docs/interface.md|interface-private-identity-lowering|Private `Pinned.ofRun`/`run` and `OwnerToken.ofImpl`/`toImpl` use `@[implemented_by ..., inline]` identity lowering
docs/interface.md|interface-pa1-probes|PA1's no-public-eliminator probes stay green
docs/interface.md|interface-eager-write-plan|attempt one owner-lane eager write through the existing `Io.ownerWritePlan`
docs/interface.md|interface-remainder-fallback|falls back with exactly the unwritten remainder
docs/interface.md|interface-writefallback-bit|sets the private `writeFallback` bit so later writes take the queued path
docs/interface.md|interface-buffered-read-inline|attempts the owner-lane buffered/EOF take through `Io.ownerBufferedRead` inline
docs/interface.md|interface-recv-decline-start|a decline or an already-cancelled operation starts one in-flight read
docs/interface.md|interface-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/interface.md|interface-recv-when-start|when a read must start
docs/interface.md|interface-no-fresh-cancel|no fresh `Task.Cancel`, watcher task or `Leaf.race` per call
docs/interface.md|interface-folded-owner-gates|Owner and direction checks are folded into direct private helpers with the same refusal text/order and `ctx.ownerStop` fallback
docs/interface.md|interface-owner-lane-cell|Session and stream owner-only state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/interface.md|interface-awaittask-remains|`Pinned.awaitTask` remains for `responseNext` construction and actual client I/O/settlement
docs/interface.md|interface-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/async-guide.md|async-liftio-direct-order|run as one direct `Task.EAsync` step with the same lane → route-live → connection-close → action order
docs/async-guide.md|async-eager-write-plan|attempt one owner-lane eager write through the existing `Io.ownerWritePlan`
docs/async-guide.md|async-declined-whole-input|a `.declined` attempt falls back to the existing queued `Io.send`/`Io.sendAll` with the whole input
docs/async-guide.md|async-remainder-fallback|falls back with exactly the unwritten remainder
docs/async-guide.md|async-buffered-read-inline|attempts the owner-lane buffered/EOF take through `Io.ownerBufferedRead` inline
docs/async-guide.md|async-recv-decline-start|a decline or an already-cancelled operation starts one in-flight read
docs/async-guide.md|async-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/async-guide.md|async-recv-when-start|when a read must start
docs/async-guide.md|async-no-fresh-cancel|no fresh `Task.Cancel`, watcher task or `Leaf.race` per call
docs/async-guide.md|async-awaittask-remains|`Pinned.awaitTask` remains for `responseNext` construction and actual client I/O/settlement
docs/async-guide.md|async-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/pinned-conn.md|pinned-conn-liftio-direct|`PinnedConn.liftIO` and `Pinned.liftIO` run as one direct `Task.EAsync` step
docs/pinned-conn.md|pinned-conn-eager-write-plan|attempt one owner-lane eager write through the existing `Io.ownerWritePlan`
docs/pinned-conn.md|pinned-conn-remainder-fallback|falls back with exactly the unwritten remainder
docs/pinned-conn.md|pinned-conn-buffered-read-inline|attempts the owner-lane buffered/EOF take through `Io.ownerBufferedRead` inline
docs/pinned-conn.md|pinned-conn-recv-decline-start|a decline or an already-cancelled operation starts one in-flight read
docs/pinned-conn.md|pinned-conn-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/pinned-conn.md|pinned-conn-recv-when-start|when a read must start
docs/pinned-conn.md|pinned-conn-awaittask-remains|`Pinned.awaitTask` remains for `responseNext` construction and actual client I/O/settlement
docs/pinned-conn.md|pinned-conn-owner-lane-cell|Session and stream owner-only state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/pinned-conn.md|pinned-conn-std-mutex|the `PinnedClient` lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/transport.md|transport-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
docs/transport.md|transport-remainder-fallback|falls back with exactly the unwritten remainder
docs/transport.md|transport-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
docs/transport.md|transport-recv-decline-start|a decline or an already-cancelled operation starts one read
docs/transport.md|transport-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/transport.md|transport-recv-when-start|when a read must start
docs/transport.md|transport-awaittask-remains|with `Pinned.awaitTask` retained for `responseNext` construction and actual client I/O/settlement
docs/transport.md|transport-owner-lane-cell|owner-only session/stream state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/transport.md|transport-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and `PinnedSlot` remain `Std.Mutex`-guarded
docs/design/06-io-and-timers.md|design06-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
docs/design/06-io-and-timers.md|design06-remainder-fallback|falls back with exactly the unwritten remainder
docs/design/06-io-and-timers.md|design06-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
docs/design/06-io-and-timers.md|design06-recv-decline-start|a decline or an already-cancelled operation starts one read
docs/design/06-io-and-timers.md|design06-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/design/06-io-and-timers.md|design06-recv-when-start|when a read must start
docs/design/06-io-and-timers.md|design06-awaittask-remains|`Pinned.awaitTask` retained for `responseNext` construction and actual client I/O/settlement
docs/design/06-io-and-timers.md|design06-std-mutex|`PinnedClient`'s lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/design/13-runtime-contract.md|design13-policy-only|stay Lean policy over existing primitives and change no public signature, typed outcome, awaitability row, opacity rule, refusal text or native primitive
docs/design/13-runtime-contract.md|design13-buffered-read-inline|attempts `Io.ownerBufferedRead` inline and waits through a private `PinnedSlot` plain readiness waiter
docs/design/13-runtime-contract.md|design13-recv-when-start|when a read must start
docs/design/13-runtime-contract.md|design13-no-fresh-cancel|no per-call fresh `Task.Cancel`, watcher task or `Leaf.race`
docs/design/13-runtime-contract.md|design13-raw-exception|raw `IO` exceptions from the eager read/write plan release the admitted direction and are rethrown
docs/design/13-runtime-contract.md|design13-no-new-primitives|These paths add no seam assumption, obligation discharge, primitive, extern, native call or refinement claim; the eight obligations remain undischarged
docs/decisions.md|decisions-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
docs/decisions.md|decisions-remainder-fallback|falls back with exactly the unwritten remainder
docs/decisions.md|decisions-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
docs/decisions.md|decisions-recv-decline-start|a decline or an already-cancelled operation starts one read
docs/decisions.md|decisions-recv-occupied-wait|an occupied slot waits for the outstanding read or consumes a buffered outcome without starting a second read
docs/decisions.md|decisions-recv-when-start|when a read must start
docs/decisions.md|decisions-session-gates-direct|Session and stream synchronous owner gates use direct `Pinned.liftIO` steps with the exact owner refusal
docs/decisions.md|decisions-owner-lane-cell|session and stream owner-only state lives in `OwnerLaneCell` cells published at creation with `markOnPublish` and never destroyed
docs/decisions.md|decisions-std-mutex|the `PinnedClient` lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded
docs/decisions.md|decisions-d42-last-entry|and D42 is this register's last entry
README.md|readme-no-public-change|no public signature, typed outcome, awaitability-row, opacity or refusal-text change
README.md|readme-eager-write-plan|attempt one owner-lane eager write through `Io.ownerWritePlan`
README.md|readme-partial-prefix|exact partial-prefix remainder fallback
README.md|readme-buffered-read-inline|attempts `Io.ownerBufferedRead` inline
README.md|readme-recv-when-start|when a read must start
README.md|readme-no-fresh-cancel|no per-call fresh `Task.Cancel`, watcher task or `Leaf.race`
README.md|readme-awaittask-remains|`Pinned.awaitTask` retained for `responseNext` construction and actual client I/O/settlement
README.md|readme-owner-lane-cell|`OwnerLaneCell` cells published at creation and never destroyed
README.md|readme-std-mutex|`PinnedClient` `State`/`suffix`/`PinnedSlot` remain `Std.Mutex`-guarded
AGENTS.md|agents-pfp1-pfp4-commands|exact PFP1–PFP4 commands and callgrind symbol slopes/counts
AGENTS.md|agents-deferred-limits-no-walltime|explicit deferred limits and no wall-time/throughput/ratio/threshold claim
AGENTS.md|agents-no-bench-results|no new `bench/results` record is committed
docs/PERFORMANCE.md|performance-head-sha|04014d249e25f75430a60b20ac71ec0012ad2f0a
docs/PERFORMANCE.md|performance-base-sha|13f76e660bbb507f457554f43a2f143ff64610a5
docs/PERFORMANCE.md|performance-command-pfp1|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP1
docs/PERFORMANCE.md|performance-command-pfp2|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP2
docs/PERFORMANCE.md|performance-command-pfp3|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP3
docs/PERFORMANCE.md|performance-command-pfp4|nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP4
docs/PERFORMANCE.md|performance-no-walltime|no wall time was measured, and no throughput, ratio or threshold claim is made
docs/PERFORMANCE.md|performance-fresh-wait-join|a fresh wait that starts a read still allocates one `Task.Join` and one spawned read
docs/PERFORMANCE.md|performance-pfp3-symbol-classification|The connectionless-environment modes add `noConnectionClosed___boxed` `100`; the `PinnedConn.liftIO` modes add `PinnedConn_liftIO___redArg___lam__7___boxed` `100`; and the connection-backed-environment modes add `PinnedConn_isClosed` and `PinnedConn_isClosed___boxed` `100` each and `PinnedConn_specImpl___lam__0___boxed` `100`.
tests/pinned-owner-lane-contract.sh|pinned-owner-lane-own11-p302-heading|OWN11_P302_HEADING='## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)'
tests/dogfood-census-contract.md|dogfood-census-p302-entry|P302 bounded client-Pinned fast-path contract fixtures census
tests/lock-executor-hotpath-contract.sh|lock-scope-fastpath-md|scope_allow[tests/pinned-client-fastpath-contract.md]=1
tests/lock-executor-hotpath-contract.sh|lock-scope-fastpath-sh|scope_allow[tests/pinned-client-fastpath-contract.sh]=1
tests/lock-executor-hotpath-contract.sh|lock-scope-fastpath-lean|scope_allow[tests/pinned-client-fastpath-contract.lean]=1
```

**Deferred-limits clauses (each of the following 11 literal clauses is checked in each of the
nine pages `docs/interface.md`, `docs/async-guide.md`, `docs/pinned-conn.md`,
`docs/transport.md`, `docs/design/06-io-and-timers.md`, `docs/design/13-runtime-contract.md`,
`docs/decisions.md`, `docs/PERFORMANCE.md`, `README.md`; ids `limit-01` through `limit-11`):**

```text
No zero-allocation arbitrary `Pinned` do-sequence or representation/compiler lowering is implemented or claimed
no public `Pinned` eliminator or representation change is added
`PinnedCell`/`mark_mt` is not removed
no `Join`/`Cancel`/native/`c/netuv.c` change is made
no fully ticket/route/stop/`Join`/`Cancel`-free pinned client read/write is implemented
requires a new direct API or a native ticketless path
`recv?`'s arbitrary stop/deadline arbitration is retained
`Pinned.awaitTask`'s contract is unchanged for arbitrary awaited tasks
`IO.getTID` arming-path work is deferred
downstream C3 adoption and remeasurement is deferred
no throughput or wall-time claim is made
```

**Head observation (green).** The command:

```bash
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP5
```

runs without creating a `.lake` scratch directory, building, compiling or running Lean, peers,
callgrind, clocks or network; it exits `0`. The positive control row is:

```text
PFP5-control|file=docs/PERFORMANCE.md|id=existing-p300-heading|present=1|done=1
```

All 210 ordered `PFP5-marker` rows report `present=1` (14 heading markers, 92 fast-path/claim
markers, 5 owned pin/census/lock markers, and 11 limit clauses across 9 pages = 99); the final
line is:

```text
PFP5|ok|files=13|markers=210|limitsClauses=11|positiveControl=existing-p300-heading|done=1
```

**Base new-surface observation (`new surface`, not a pre-fix assertion red).** At base `13f76e660bbb507f457554f43a2f143ff64610a5`, in an isolated archive copy (`git -C
<worktree> archive 13f76e660bbb507f457554f43a2f143ff64610a5 | tar -x -C <scratch>`), with only the
final contract
`.sh`/`.lean`/`.md` copied into `<scratch>/tests/`, the same command:

```bash
cd <scratch>
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP5
```

exits `1` on the own `Then`. The same run's detector-validity control is present:

```text
PFP5-control|file=docs/PERFORMANCE.md|id=existing-p300-heading|present=1|done=1
```

Of 210 marker rows, 208 report `present=0`; the two `present=1` rows are pre-existing base
anchors reused by the new record, not P302-specific new markers:

```text
PFP5-marker|file=docs/decisions.md|id=decisions-d42-last-entry|present=1
PFP5-marker|file=docs/PERFORMANCE.md|id=performance-no-walltime|present=1
```

The own-`Then` line is:

```text
PFP5|Then failed|208 required markers absent: docs/interface.md:interface-302-bounded-heading,docs/interface.md:interface-eager-send-recv-gates-heading,docs/async-guide.md:async-302-bounded-heading,docs/pinned-conn.md:pinned-conn-302-bounded-heading,docs/transport.md:transport-302-bounded-heading,docs/design/06-io-and-timers.md:design06-302-bounded-heading,docs/design/13-runtime-contract.md:design13-302-bounded-heading,docs/decisions.md:decisions-302-additive-heading,README.md:readme-302-slice-heading,AGENTS.md:agents-302-record-pointer,docs/PERFORMANCE.md:performance-302-heading,...
```

Base absence evidence uses the same literal detector: zero matches for `P302`, `issue #302`,
`Bounded client-Pinned`, `owner-pinned client's bounded fast paths`, `closedFlag := none`,
`ownerGateP`, `writeFallback`, `PinnedSlot`, zero-allocation arbitrary Pinned,
`no fully ticket/route/stop`, `IO.getTID arming-path`, the PFP5 marker headings/ids and the
deferred-limit clauses; the only matches are the existing P300 heading control and the two
pre-existing anchors above. Existing base P295/P297/P300 send/recv prose contains none of the
P302 bounded fast-path headings, marker ids or deferred-limit list, so it is not equivalent
exposure under another name. No source cut or reconstructed baseline is used.

**PFP1–PFP4 on the same head bytes.** Each scenario runs `nix develop -c bash tests/pinned-client-fastpath-contract.sh <CASE>` and exits `0`: `PFP1` (`PFP1|ok|arms=3|positiveSymbolControl=Pinned_bind|done=1`), `PFP2` (`PFP2|ok|arms=5|positiveSymbolControl=Pinned_bind|done=1`), `PFP3` (`PFP3|ok|arms=6|probes=11|wrapperModes=4|positiveControl=control-retbind|positiveSymbolControl=Pinned_bind|done=1`), and `PFP4` (`PFP4|ok|arms=3|positiveSymbolControl=Pinned_bind|done=1`). The PFP1–PFP4 scenario bodies, assertions, symbol lists, probes, parsers and emitted rows are unchanged.

**Limits.** PFP5 is a documentation/pin text detector only: it proves literal reader-facing
markers and deferred-limit wording are present in the named files, not that any runtime fast
path executes or that performance improves; runtime behavior and callgrind evidence remain
PFP1–PFP4. It does not pin line numbers, does not run builds or Lean, does not check non-owned
docs, and cannot detect a misleading claim that contains the required literals. No wall-time/throughput/ratio/threshold claim is asserted. The pre-existing
formal-impact `FI1`/`FI2`/`dispose` failure at base `13f76e66` (unchanged
`StreamJob`/`Io`/`netuv` unregistered primitives) is a report-only inherited limit and is not
asserted by PFP5.
