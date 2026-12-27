# Pinned receive fast-path contract (P319)

Behavior and measurement contract for the cross-thread `FastRecvState` allocation trim in
`LeanIn/Runtime/Net.lean` (`FastRecvClaim`/`FastRecvState`/`fastControlledRecv`): a cross-thread
(`watchContextCancel = true`) controlled receive now allocates one packed `AtomicUInt64` claim/done word plus one
`cleanup IO.Ref` instead of separate `laneClaim`, `action`, `doneCell` and `cleanup` cells. The owner-lane
branch and the `Leaf.watchCancel`/`Leaf.unwatchCancel` context-cancellation observer are unchanged.

## Files and commands

The contract consists of `tests/pinned-recv-fastpath-contract.md`, `tests/pinned-recv-fastpath-contract.sh`
and `tests/pinned-recv-fastpath-contract.lean`. Build the head tree's controls target first (as for the sibling
contracts):

```bash
nix develop -c lake build controls
```

Then run one scenario:

```bash
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP1
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP2
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP3
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP4
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP5
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP5-base
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP6
```

FP1 measures the closed-connection no-controls fallback arm at `N=0` and `N=1` on both an isolated base
archive of `ef137cc` and the current head tree; the shell extracts the base archive with `git archive` into
external `mktemp` scratch when the current checkout is a git tree containing `ef137cc`, or uses the checkout
named by `LEANIN_PINNED_RECV_FASTPATH_BASE_REPO` when set. When the script is run in an isolated base archive
(no `.git` at its root), that archive serves as both sides, so its own `Then` fails on the allocation fields.
FP2/FP3 measure the same closed-connection arm on the current tree and pass the measured deltas to the
public-API-only behavior caller, whose single recorded line the shell validates and asserts. FP4 is the
pure-text read-only documentation and pins detector: it builds nothing, runs no Lean caller, clock or
network, and checks the tracked P319 documentation claims, existing affirmative anchors, OWN11 line-count
pin and self-control, dogfood and lock-scope pin consistency, and the lock-free absence detector with a
same-run positive control. FP5 compiles a temporary `-DPINNED_CELL_TEST` object of `c/pinned_cell.c` and the
standalone C fixture `tests/pinned-owner-lane/OWN15-slot-probe.c` in scratch, links one executable with
`leanc` against libuv (no `lake build` and no Lean library build), and validates the single `case=FP5`
record; FP5-base extracts base `1640384f` with `git archive` into external `mktemp` scratch and prints the
absence-evidence, detector-validity-control and equivalent-exposure observation lines. FP6 extends the callgrind
symbol query with `np_owner_wait_register`/`np_owner_wait_commit`/`np_owner_wait_seal`, measures the live
open-route and closed-connection no-controls fallback arms at `N=0`/`N=1` on base `e9e06d3` and the current
tree, validates the `mode=live` measurement records, and drives the public-API behavior caller with the 24
measurement values.

The shell accepts `FP1`, `FP2`, `FP3`, `FP4`, `FP5`, `FP5-base` and `FP6`; `FP4` is pure text and
`FP5`/`FP5-base` compile only temporary native objects in scratch, while `FP6` uses the existing `prepare_tree`
build/compile/link path for both the head and base trees.

`LEANIN_PINNED_RECV_FASTPATH_SCRATCH=<dir>` retains the raw `.cg` files, measurement logs and parsed totals
outside the repository. `LEANIN_PINNED_RECV_FASTPATH_BUILD_WATCHDOG`,
`LEANIN_PINNED_RECV_FASTPATH_MEASURE_WATCHDOG` and `LEANIN_PINNED_RECV_FASTPATH_WATCHDOG` bound slow builds,
callgrind runs and the behavior caller; a watchdog expiry is a setup error (exit 2), not a scenario assertion.

Exit status: `0` when the scenario's record holds; `1` when the scenario's own `Then` fails; `2` on a setup
error (usage, missing repository file or built tree, build/compile/link failure, peer/route/caller failure,
watchdog timeout, missing/repeated/extra/reordered/malformed record or field, malformed or missing callgrind
output, unresolved callgrind function id, or record-loader self-test failure). For `FP5-base`, only setup
failures (archive extraction, missing tool, compiling the base test object or probe scaffolding, watchdog
timeout) exit `2`; a failed base observation relation exits `1` after printing all three role lines.

## Common mock and fake shape

- One in-process loopback TCP peer from the existing `tests/pinned-owner-lane/OWN1-peer.c`, compiled read-only
  into the scratch build (no new tracked C fixture source file, no external network, no non-loopback address).
- One carrier loop/executor on the calling thread in the measurement arm (`Sched.Executor.new` with worker 0
  driven by `Runtime.runFresh`, as `OWN9-measure`); behavior episodes create a fresh `Sched.Executor.new` per
  episode on one background dedicated OS thread so every episode's owner-thread id is the same.
- Public `Runtime.HarnessClock` is supplied only as a `Clock` value and is never read or advanced for ordering.
- One-shot `Std.Mutex`/`Std.Condvar` gates and public `Task.Join`/owner-lane fence items (`tryPushPinnedRaw`)
  stage parked and ready states; no elapsed sleep and no live wall clock orders any assertion.
- Callgrind runs are fresh `valgrind --tool=callgrind --quiet --callgrind-out-file=<scratch>/<side>-<n>.cg`
  processes. The shell parses normalized call-count totals (trailing `'<digits>` clone suffixes stripped),
  subtracts the `N=0` floor from `N=1`, treats an absent symbol as `0`, and treats a malformed or missing `.cg`
  or an unresolved function id as a setup error (exit 2).
- The record grammar is a single `record:pinnedRecvFastpath|...|done=1` line. The shell strictly validates
  prefix, case, exact field order, member count, decimal numeric fields, 0/1 bits, enumerated class and error
  kind fields, even lowercase hex fields and `done=1`; missing, repeated, extra, reordered or malformed
  records/fields are setup errors. Comparisons are bound to named fields, and affirmative controls are checked
  before absence fields.

## Measurement symbols

The `IO.mkRef` allocation symbol is pinned as the exact runtime symbol `lean_st_mk_ref`, observed through a
known `IO.mkRef` control call present in both `N=0` and `N=1` processes. `mutexNewDelta` is the sum of
`l_Std_Mutex_new___redArg` and `lean_io_basemutex_new`. The other queried symbols are:

- `np_atomic_u64_new`
- `lean_st_mk_ref`
- `lean_io_basemutex_lock`
- `lp_leanin_LeanIn_Runtime_Leaf_watchCancel`
- `lp_leanin_LeanIn_Runtime_Leaf_unwatchCancel`
- `lp_leanin_LeanIn_Task_Cancel_watch`

## FP1 — cross-thread fallback allocation reduction and closed-arm lock/observer residual

**Actor.** A public-API-only Lean caller compiled in `mktemp` scratch from
`tests/pinned-recv-fastpath-contract.lean`, linked against the tree's exported runtime/native archives by the
same filtered-link idiom as `tests/pinned-recv-contract.sh` and `tests/pinned-owner-lane-contract.sh`, running
on one carrier with one local loopback peer.

**Boundary.** Public `LeanIn.Runtime.PinnedConn.recvWithPinned` with `{ size := 8, deadline := none, stop := none }`
called in a loop (`N` iterations) on an owner-lane connection after public `PinnedConn.close pc`, on a fresh
`Sched.Executor.new` and a public `HarnessClock` that is never advanced. `N=0` and `N=1` are separate fresh
callgrind processes on each side; the `N=0`→`N=1` delta isolates one closed-connection no-controls fallback
receive through `fastControlledRecv` with `watchContextCancel = true`.

**Observable outcome.** Per one fallback receive:

- `np_atomic_u64_new` head `2` (packed `FastRecvClaim.shared` word plus `Io.recvWithdrawable` `settled` word),
  base `3` (the same `settled` word plus separate `action` and `doneCell` words).
- `lean_st_mk_ref` head `1` (`cleanup`), base `2` (`laneClaim` plus `cleanup`).
- `cellDelta = atomicNewDelta + refNewDelta`: head `3`, base `5`; head strictly two fewer.
- `lean_io_basemutex_lock` on the closed-connection arm: head `10`, base `12` per fallback (head two fewer;
  the two Executor inject-cell locks are removed on the normal fallback path). Retained closed-arm residual
  categories include `Leaf.watchCancel` table `3`, `publishSubmitted` `3`, and `ProcessWaits.register` folded
  mutex family `4`; the base `12` also counted `tryPushPinnedRaw` `2`, the two Executor inject-cell locks
  removed on head, so head is `10`; the closed socket still takes
  `Io.recvWithdrawable -> recvRawTicket`, adding the general submission locks beyond the fallback-only live
  derivation (`5 -> 3` from the live scaffold `8 -> 6` with `3` continuation-wrapper locks), which this
  closed-connection boundary does not claim.
- `Leaf.watchCancel` and `Leaf.unwatchCancel`: head and base each `1` (context-cancellation observer retained).
- `Task.Cancel.watch`: head and base `0` (no `Task.Cancel.watch` introduced on this path).
- `Std.Mutex.new`/`lean_io_basemutex_new` family: head and base `0` (no fresh mutex/condvar).

**Then.** Affirmative controls first: known `IO.mkRef` control observed (`baseRefNew0 >= 1`, `headRefNew0 >= 1`);
`headAtomicNewDelta > 0`, `headRefNewDelta > 0`, `headCellDelta > 0`; `headBasemutexLockDelta == 10`,
`baseBasemutexLockDelta == 12`; `headLeafWatchDelta == 1`, `baseLeafWatchDelta == 1`,
`headLeafUnwatchDelta == 1`, `baseLeafUnwatchDelta == 1`; `fallbackCount == 1`. Then exact values and base
relations: `headAtomicNewDelta == 2`, `headRefNewDelta == 1`, `headCellDelta == 3`;
`headAtomicNewDelta == baseAtomicNewDelta - 1`, `headRefNewDelta == baseRefNewDelta - 1`,
`headCellDelta == baseCellDelta - 2`; `headCellDelta == headAtomicNewDelta + headRefNewDelta` and the same sum
on base; `headBasemutexLockDelta == baseBasemutexLockDelta - 2`. Then absence fields:
`headCancelWatchDelta == 0`, `baseCancelWatchDelta == 0`, `headMutexNewDelta == 0`, `baseMutexNewDelta == 0`.
Then bits: `headAllocReduced == 1`, `lockResidualHeadTen == 1`, `lockResidualReduced == 1`,
`leafObserverRetained == 1`, `cancelWatchAbsent == 1`, `noFreshMutex == 1`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP1|baseAtomicNew0=<n>|baseAtomicNew1=<n>|headAtomicNew0=<n>|headAtomicNew1=<n>|baseAtomicNewDelta=<n>|headAtomicNewDelta=<n>|baseRefNew0=<n>|baseRefNew1=<n>|headRefNew0=<n>|headRefNew1=<n>|baseRefNewDelta=<n>|headRefNewDelta=<n>|baseCellDelta=<n>|headCellDelta=<n>|baseBasemutexLockDelta=<n>|headBasemutexLockDelta=<n>|baseLeafWatchDelta=<n>|headLeafWatchDelta=<n>|baseLeafUnwatchDelta=<n>|headLeafUnwatchDelta=<n>|baseCancelWatchDelta=<n>|headCancelWatchDelta=<n>|baseMutexNewDelta=<n>|headMutexNewDelta=<n>|fallbackCount=<n>|headAllocReduced=<0|1>|lockResidualHeadTen=<0|1>|lockResidualReduced=<0|1>|leafObserverRetained=<0|1>|cancelWatchAbsent=<0|1>|noFreshMutex=<0|1>|done=1
```

**Reachability / base observation — `red` at `ef137cc`.** The public fast-receive boundary and its fallback
already exist at base under the same names. At base both sides measure the base slopes
(`atomicNewDelta = 3`, `refNewDelta = 2`, `cellDelta = 5`) and `lean_io_basemutex_lock = 12` on both sides.
After the affirmative controls pass, the scenario's own lock assertion fails deterministically at
`headBasemutexLockDelta == 10` (observed `12`), and the allocation assertions would also observe
`headAtomicNewDelta = 3` (want `2`) and `headCellDelta = 5` (want `3`). No staged cut is used. On head the
same bytes exit `0` and print the one validated record line.

## FP2 — behavior/lifecycle preservation plus changed allocation

**Actor.** Public-API-only Lean caller compiled in temp scratch, plus the same loopback peer and one carrier;
caller-owned public `Task.Cancel`/`Task.Task`, public `Sched.Executor.stop`, public
`PinnedConn.recvWithPinned`/`recvWith?`/`recvOnDeliverRoute`/`close`.

**Boundary.** Public `PinnedConn.recvWithPinned` with default controls (`deadline = none`, `stop = none`) on
owner-lane connections, public `PinnedConn.recvWith?` through `(PinnedConn.route pc).run` on its owner lane,
public `Task.Task.cancel` on a `Task.Task Unit` whose cell/token is the calling step's cancellation token,
public `Sched.Executor.stop` for owner close, and the closed-connection callgrind arm for allocation. Episodes
are staged with one-shot gates and owner-lane fence items; no elapsed sleeps in assertions.

**Episodes and observable outcomes.**

1. **Short/data + late data:** peer writes `FP2-9byte` (9 bytes `< size 64`); receive settles once as data on
   the owner thread; late peer data `late!` followed by a second receive returns it once (`dataHex`,
   `dataLen=9`, `dataSize=64`, `dataCount=1`, `dataTid=ownerTid`; `lateHex`, `lateLen=5`, `lateCount=1`,
   `lateTid=ownerTid`).
2. **No-loss remainder:** peer writes 20 bytes `0123456789abcdefghij`; first call with `size=8` returns the
   first 8 bytes, the next returns the remaining 12 exact bytes once each (`splitFirstHex/Len`,
   `splitRestHex/Len`, counts `1`).
3. **Cancel first-wins:** a parked receive with the caller's `ctx.cancel` token is cancelled by public
   `Task.Task.cancel`; it settles once as `.error .cancelled` on the owner thread, late peer data is inert
   (`cancelClass=error`, `cancelErrKind=cancelled`, `cancelCount=1`, `cancelAfterLate=1`, `cancelTid=ownerTid`).
   A ready-cancelled arm sets the token before the call; it settles `.cancelled` once without consuming peer
   bytes, and the following valid context-independent receive (`recvOnDeliverRoute`) returns the preserved
   `FP2-keep` bytes (`readyCancelClass=error`, `readyCancelErrKind=cancelled`, `readyCancelCount=1`,
   `readyCancelPreservedHex`, `readyCancelPreservedLen=8`).
4. **Owner close:** a parked receive while `Sched.Executor.stop` closes the owner executor settles once as
   `.error .closed` on the owner thread; late peer data is inert (`closeClass=error`, `closeErrKind=closed`,
   `closeCount=1`, `closeAfterLate=1`, `closeTid=ownerTid`).
5. **First-wins read vs close:** a staged read completes before the owner stop; the data result wins once and
   no second `.closed` result appears (`firstWinClass=data`, `firstWinHex`, `firstWinLen=9`,
   `firstWinCount=1`, `firstWinAfterClose=1`).
6. **`recvWith?` owner-lane control:** default no-controls `recvWith?` via public
   `(PinnedConn.route pc).run` returns `withq-ok` once on the owner lane (`withqClass=data`, `withqHex`,
   `withqLen=8`, `withqCount=1`, `withqTid=ownerTid`).
7. **Changed allocation (same scenario):** the closed-connection `N=0`→`N=1` callgrind arm records
   `allocAtomicNewDelta=2`, `allocRefNewDelta=1`, `allocCellDelta=3`, `allocReduced=1`.

**Then.** All affirmative behavior fields and late/after assertions (`cancelAfterLate == 1`,
`closeAfterLate == 1`, `firstWinAfterClose == 1`) are checked before the allocation assertion. Exact payload
hex, lengths, sizes, counts and owner-thread identities are bound to their named fields; the allocation fields
are `allocCellDelta == 3`, `allocAtomicNewDelta == 2`, `allocRefNewDelta == 1`, `allocReduced == 1`.
Behavior fields pass on both base and head; at base the scenario's own `Then` fails on `allocCellDelta == 3`
(observed `5`) and `allocReduced == 1` (observed `0`).

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP2|ownerTid=<n>|dataClass=<data|eof|error>|dataHex=<hex>|dataLen=<n>|dataSize=<n>|dataCount=<n>|dataTid=<n>|lateHex=<hex>|lateLen=<n>|lateCount=<n>|lateTid=<n>|splitFirstHex=<hex>|splitFirstLen=<n>|splitRestHex=<hex>|splitRestLen=<n>|splitFirstCount=<n>|splitRestCount=<n>|cancelClass=<data|eof|none|error>|cancelErrKind=<none|io|closed|cancelled|deadline|busy|connect|dns>|cancelCount=<n>|cancelAfterLate=<n>|cancelTid=<n>|readyCancelClass=<data|eof|none|error>|readyCancelErrKind=<none|io|closed|cancelled|deadline|busy|connect|dns>|readyCancelCount=<n>|readyCancelPreservedHex=<hex>|readyCancelPreservedLen=<n>|closeClass=<data|eof|none|error>|closeErrKind=<none|io|closed|cancelled|deadline|busy|connect|dns>|closeCount=<n>|closeAfterLate=<n>|closeTid=<n>|firstWinClass=<data|eof|none|error>|firstWinHex=<hex>|firstWinLen=<n>|firstWinCount=<n>|firstWinAfterClose=<n>|withqClass=<data|eof|none|error>|withqHex=<hex>|withqLen=<n>|withqCount=<n>|withqTid=<n>|allocAtomicNewDelta=<n>|allocRefNewDelta=<n>|allocCellDelta=<n>|allocReduced=<0|1>|done=1
```

**Reachability / base observation — `red` at `ef137cc`.** The boundary exists at base under the same public
APIs. In an isolated `git archive ef137cc` copy with the contract bytes copied in, behavior and affirmative
fields pass and the scenario's own `Then` fails at the changed-allocation assertion. On head the same bytes
exit `0` and print the one validated record line.

## FP3 — context-cancellation observer retention control plus closed-arm residual and changed allocation

**Actor.** Public-API-only Lean caller compiled in temp scratch on one carrier and one loopback peer, using a
public caller-created `Task.Cancel` token and public `Task.Task`/`Task.Ctx` construction.

**Boundary.** A parked `PinnedConn.recvWithPinned` (default no-controls) on an owner-lane connection whose
stepping public `Task.Ctx` carries the caller's `Task.Cancel` token (`Task.Ctx.at`/`Task.Cancel.new`). The
peer stays silent after a start fence so the read is parked; bare cancellation is public
`LeanIn.Task.Cancel.cancel tok`; task cancellation is public `Task.Task.cancel` on a `Task.Task Unit` carrying
that cell/token; owner-lane fence items stage readiness deterministically. The closed-connection `N=0`→`N=1`
callgrind arm from FP1 also runs in this scenario.

**Episodes and observable outcomes.**

1. **Bare `Task.Cancel.cancel` leaves the parked receive parked:** after the receive is registered (owner-lane
   fence), bare cancellation sets the token (`bareCancelTokenSet=1`) but the parked receive has not settled
   and has not resumed (`bareCancelResumeBeforeData=0`); peer data `FP3-bare!` then settles it once as data on
   the owner lane (`bareCancelClass=data`, `bareCancelDataHex`, `bareCancelDataLen=9`, `bareCancelCount=1`,
   `bareCancelTid=ownerTid`).
2. **`Task.Task.cancel` settles `.cancelled`:** a separately parked receive with a fresh token/cell is
   cancelled via public `Task.Task.cancel`; it settles once as `.error .cancelled` on the owner lane and late
   peer data is inert (`taskCancelClass=error`, `taskCancelErrKind=cancelled`, `taskCancelCount=1`,
   `taskCancelAfterLate=1`, `taskCancelTid=ownerTid`).
3. **Observer/lock/allocation residual in the same run:** the closed-connection callgrind arm records
   `leafWatchDelta=1`, `leafUnwatchDelta=1`, `cancelWatchDelta=0`, `closedBasemutexLockDelta=10`,
   `allocAtomicNewDelta=2`, `allocRefNewDelta=1`, `allocCellDelta=3`, `allocReduced=1`.

**Then.** Affirmative fields first: token set, task-cancel settled once, data outcome once,
`leafWatchDelta == 1`, `leafUnwatchDelta == 1`, `closedBasemutexLockDelta == 10`. Then absence/ordering fields:
`bareCancelResumeBeforeData == 0`, `bareCancelCount == 1`, `taskCancelAfterLate == 1`,
`cancelWatchDelta == 0`. Then exact allocation fields: `allocCellDelta == 3`, `allocAtomicNewDelta == 2`,
`allocRefNewDelta == 1`, `allocReduced == 1`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP3|ownerTid=<n>|bareCancelTokenSet=<0|1>|bareCancelResumeBeforeData=<n>|bareCancelClass=<data|eof|none|error>|bareCancelDataHex=<hex>|bareCancelDataLen=<n>|bareCancelCount=<n>|bareCancelTid=<n>|taskCancelClass=<data|eof|none|error>|taskCancelErrKind=<none|io|closed|cancelled|deadline|busy|connect|dns>|taskCancelCount=<n>|taskCancelAfterLate=<n>|taskCancelTid=<n>|leafWatchDelta=<n>|leafUnwatchDelta=<n>|cancelWatchDelta=<n>|closedBasemutexLockDelta=<n>|allocAtomicNewDelta=<n>|allocRefNewDelta=<n>|allocCellDelta=<n>|allocReduced=<0|1>|done=1
```

**Reachability / base observation — `red` at `ef137cc`.** The boundary exists at base. In an isolated base
archive, the context-cancellation observer retention fields and Leaf/lock/observer fields agree with the
base baseline (`closedBasemutexLockDelta = 12`), and the scenario's own `Then` fails at
`closedBasemutexLockDelta == 10` (observed `12`), with `allocCellDelta == 3` (observed `5`) and
`allocReduced == 1` (observed `0`) behind it. No staged cut is used. On
head the same bytes exit `0` and print the one validated record line. If a future change reintroduced
`Task.Cancel.watch` on this path, `bareCancelResumeBeforeData` and/or `cancelWatchDelta` would flip and fail
this same scenario.

## FP4 — documentation and pins detector

**Actor.** A read-only literal detector invoked by `tests/pinned-recv-fastpath-contract.sh FP4` over the
tracked Markdown and pin files; no Lean caller, loop, clock, network, build or test hook.

**Boundary.** Tracked files `docs/PERFORMANCE.md` (old P319 section, P319 continuation section and section
order), `docs/pinned-conn.md` (updated P319 section plus existing eager-path anchors), `docs/interface.md`
(existing public receive rows and default literal), `tests/pinned-owner-lane-contract.sh` (`OWN11`
net line-count pin and self-control plus existing documentation literal anchors),
`tests/dogfood-census-contract.sh` and `tests/dogfood-census-contract.md` (DC1 pinned totals, re-pin history
and consistency) and `tests/lock-executor-hotpath-contract.sh` (SCOPE allowlist for the three P319 contract
paths and `LeanIn/Runtime/Net.lean`).

**Observable outcome.** Every claim bit is `1` only when its exact literal(s) are present in the named
file/section; controls establish that the same detector sees the existing anchors. The old P319 PERFORMANCE
section sits after `## P302:` and the P319 continuation section follows it immediately before `## A255:`,
with existing P295/P297/P300/P302 headings unchanged; the continuation claims pin the full commit
`9e7146f7218e4ba3fc99ec173ceb377660642fee` against base `e9e06d327d5d6075f378596bf64b87c8796d4ae2`, the
closed-arm `12 -> 10` reduction, the live scaffold `8 -> 6` (fallback-only `5 -> 3` with `3`
continuation-wrapper locks), `np_owner_wait_register`/`commit` `0 -> 1`, seal `0 -> 1`, retained `Leaf`
observer `1/1`, `Task.Cancel.watch` `0`, `Std.Mutex.new` `0`, explicit residuals and the no-strict-lock-free,
no-lossless and no-wall-time/ratio/threshold limits. `own11NetLineCount` is `wc -l LeanIn/Runtime/Net.lean`,
`own11PinnedLineCount` is the OWN11 pin value (`10072`), and the match/self-control/document-literal bits bind
the observed count, the pin, the `lines10072`/`linecount 10072` self-control and the existing docs anchors.
Dogfood totals `M1 295`, `M2 321`, `M3a 875`, `M3b 641` agree between the shell and Markdown table, sum to
`2132`, retain prior re-pin entries, record `240 -> 242` and `2037 -> 2044` in the historical P319 re-pin
block, and record `295/321/875/641` and `2131 -> 2132` (with `0/0/0/1` from the FP6 fixture) in the
2026-12-27 P319 FP6 re-pin block. The lock scope allowlist contains all three P319 contract paths and
`LeanIn/Runtime/Net.lean`. The absence detector requires `no strict lock-free` in both PERFORMANCE P319
sections and in the pinned-conn P319 section, rejects any positive `is strictly lock-free` or non-negated
`lock-free sequential receive` wording there, and carries the same-run positive control
`The eager gate is strictly lock-free` outside the P319 section of `docs/pinned-conn.md`.

**Then.** Affirmative controls first: `ctlPerfP300Heading`, `ctlPerfP302Heading`, `ctlPconnEagerPath`,
`ctlIfaceRows`, `ctlOwn11Pin`, `ctlLockFreeDetector` all `1`. Then required old P319 claims: `perfP319Heading`,
`perfP319Provenance`, `perfP319CellFourToTwo`, `perfP319AtomicSlope`, `perfP319RefSlope`,
`perfP319CellSlope`, `perfP319ClosedLockTwelve`, `perfP319LiveLockFive`, `perfP319LeafRetained`,
`perfP319CancelWatchAbsent`, `perfP319MutexNewAbsent`, `perfP319RejectedWatch`, `perfP319NoLockFreeClaim`,
`perfP319NoLosslessClaim`, `perfP319NoWallRatio`, `perfP319CancelNewDeferred`, `perfP319NoApiChange`,
`perfP319SectionOrder`. Continuation claims: `perfP319ContinuationHeading`, `perfP319ContinuationProvenance`,
`perfP319ContinuationClosedTen`, `perfP319ContinuationLiveDerivation`, `perfP319ContinuationOwnerWait`,
`perfP319ContinuationResidual`, `perfP319ContinuationLimits`, `pconnP319Heading`, `pconnFallbackCells`,
`pconnClosedLockTen`, `pconnContinuationLink`, `pconnLeafRetained`, `pconnCancelNewDeferred`,
`ifacePublicRowsUnchanged`, `ifaceNoNewAwaitability` all `1`. Then pins and absence:
`own11NetLineCount == own11PinnedLineCount`, `own11PinnedLineCount == 10072`, `own11LineCountMatch == 1`,
`own11SelfControlMatch == 1`, `own11DocLiteralMatch == 1`, `dogfoodPinConsistent == 1`,
`lockScopePinConsistent == 1`, `noStrictLockFreeInP319 == 1`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP4|ctlPerfP300Heading=<0|1>|ctlPerfP302Heading=<0|1>|ctlPconnEagerPath=<0|1>|ctlIfaceRows=<0|1>|ctlOwn11Pin=<0|1>|ctlLockFreeDetector=<0|1>|perfP319Heading=<0|1>|perfP319Provenance=<0|1>|perfP319CellFourToTwo=<0|1>|perfP319AtomicSlope=<0|1>|perfP319RefSlope=<0|1>|perfP319CellSlope=<0|1>|perfP319ClosedLockTwelve=<0|1>|perfP319LiveLockFive=<0|1>|perfP319LeafRetained=<0|1>|perfP319CancelWatchAbsent=<0|1>|perfP319MutexNewAbsent=<0|1>|perfP319RejectedWatch=<0|1>|perfP319NoLockFreeClaim=<0|1>|perfP319NoLosslessClaim=<0|1>|perfP319NoWallRatio=<0|1>|perfP319CancelNewDeferred=<0|1>|perfP319NoApiChange=<0|1>|perfP319SectionOrder=<0|1>|perfP319ContinuationHeading=<0|1>|perfP319ContinuationProvenance=<0|1>|perfP319ContinuationClosedTen=<0|1>|perfP319ContinuationLiveDerivation=<0|1>|perfP319ContinuationOwnerWait=<0|1>|perfP319ContinuationResidual=<0|1>|perfP319ContinuationLimits=<0|1>|pconnP319Heading=<0|1>|pconnFallbackCells=<0|1>|pconnClosedLockTen=<0|1>|pconnContinuationLink=<0|1>|pconnLeafRetained=<0|1>|pconnCancelNewDeferred=<0|1>|ifacePublicRowsUnchanged=<0|1>|ifaceNoNewAwaitability=<0|1>|own11NetLineCount=<n>|own11PinnedLineCount=<n>|own11LineCountMatch=<0|1>|own11SelfControlMatch=<0|1>|own11DocLiteralMatch=<0|1>|dogfoodPinConsistent=<0|1>|lockScopePinConsistent=<0|1>|noStrictLockFreeInP319=<0|1>|done=1
```

**Reachability / base observation — `red` at `ef137cc`.** The documentation and pin boundary exists at base
under the same tracked files and pin contracts. At base all affirmative controls match existing P300/P302
headings, pinned-conn eager-path anchors, interface rows, the `OWN11` pin line and the lock-free positive
phrase; the old P319 PERFORMANCE section is present at the historical P319 baseline, while the P319
continuation heading, provenance and continuation claims are absent and the pinned-conn P319 paragraph still
carries the historical `12`/`5` claim rather than the current `10`/`8 -> 6` continuation text; the scenario's
own `Then` fails first on `perfP319ContinuationHeading == 1` (observed `0`). No staged cut is used. On the head
tree the same bytes exit `0` and print the one validated record line.

## FP5 — native owner-wait slot state machine and probe

**Actor.** A standalone native C main (`tests/pinned-owner-lane/OWN15-slot-probe.c`) compiled in `mktemp`
scratch together with a temporary `-DPINNED_CELL_TEST` object of `c/pinned_cell.c` and linked with `leanc`
against libuv (`-luv`). It calls `lean_initialize_runtime_module()` before allocating anything Lean, drives the
real production exports `np_owner_wait_register`/`np_owner_wait_commit`/`np_owner_wait_cancel`/
`np_owner_wait_seal` plus the `np_pinned_cell_*` cell operations and the read-only `np_owner_wait_test_*` probes,
and defines one counted external payload class. No Lean `LeanIn` library build, Lean caller, receive path,
network, clock or external service is involved. The shell boundary is the fixture invocation, its exit status
and its single `record:pinnedRecvFastpath|case=FP5|...|done=1` line.

**Boundary.** The native owner-close wait-slot table exposed by the `np_owner_wait_*` production exports and the
`np_owner_wait_test_*` read-only probes, on fresh `np_pinned_cell_new` cells, with one probe-owned counted
external payload class whose finalizer increments an atomic counter and, for one sentinel tag, calls
`np_pinned_cell_close` on the live cell.

**Observable outcome.** Deterministic sequences cover register/cancel/ABA slot reuse, id-decode refusals,
owner-origin and foreign-origin commits, seal, table-full fallback, explicit destroy teardown/tombstone,
shell-finalizer teardown, and a reentrant finalizer proving release runs without the submission mutex held;
bounded concurrent sequences cover two-way commit-vs-commit, commit-vs-cancel, per-round commit-vs-seal across
all 16 slots (64 rounds), dual seal, and a 4-thread register/commit/cancel stress (1024 attempts) ending in seal
and drain. Every accepted slot registration ends in exactly one winner (commit, cancel or seal), every queued
item is taken exactly once with a unique tag, every payload finalizes exactly once, and every refusal leaves
the caller borrow and slot untouched.

**Then.** Affirmative controls first: `ctlPinnedCellNew == 1`, `ctlPinnedCellQueue == 1`,
`ctlFinalizerCounter == 1`, `probeCapacity == 16`, `probeOobMax == 1`. Then exact deterministic state-machine
fields: `regIdOk == 1`, `regSlot < 16`, `regGen >= 1`, `regPhase == 2`, `regResidual == 1`, `regMt == 1`,
`regRc == 2`, `regFinalizedBeforeDrop == 0`, `cancelResult == 1`, `cancelResidual == 0`, `cancelPhase == 0`,
`cancelGenKept == 1`, `cancelRcAfterCell == 1`, `cancelFinalizedBeforeCallerDrop == 0`,
`cancelFinalizedAfterCallerDrop == 1`, `repeatCancel == 0`, `repeatCancelResidual == 0`, `reuseSameSlot == 1`,
`reuseGenDelta == 1`, `staleCommitRefused == 0`, `staleCancelRefused == 0`, `reusePhase == 2`, `reuseRc == 2`,
`reuseMt == 1`, `reuseCancelResult == 1`, `decodeRefusedCount == 8`, `decodeSlotUnchanged == 1`,
`decodeAfterCancelCommit == 0`, `decodeCancelResult == 1`, `commitOwnerResult == 1`, `commitOwnerDepth == 1`,
`commitOwnerReady == 0`, `commitOwnerPhase == 0`, `commitOwnerResidual == 0`, `commitOldFinalizedBefore == 0`,
`commitOldFinalizedAfter == 1`, `commitNewMt == 1`, `commitNewRc == 2`,
`commitNewFinalizedBeforeTake == 0`, `commitRepeatResult == 0`, `commitRepeatRc == 2`, `commitRepeatMt == 1`,
`commitTakenCount == 1`, `commitTakenTagMatches == 1`, `commitSecondTakeNone == 1`,
`commitNewFinalizedDelta == 1`, `commitForeignResult == 2`, `commitForeignReady == 1`,
`commitForeignDepth == 1`, `commitForeignPhase == 0`, `commitForeignOldFinalizedDelta == 1`,
`commitForeignNewMt == 1`, `commitForeignNewRc == 2`, `commitForeignTakenTagMatches == 1`,
`commitForeignFinalizedDelta == 1`, `sealResultCount == 2`, `sealClosing == 1`, `sealResidual == 0`,
`sealAllEmpty == 1`, `sealReady == 1`, `sealDepth == 2`, `sealRepeatCount == 0`, `sealRepeatDepth == 2`,
`sealRefuseRegister == 0`, `sealRefusePayloadMt == 0`, `sealRefusePayloadRc == 1`, `sealCommitOld == 0`,
`sealCancelOld == 0`, `sealTakenCount == 2`, `sealTakenBothTags == 1`, `sealThirdTakeNone == 1`,
`sealFinalizedDelta == 2`, `fullRegistered == 16`, `fullDistinctSlots == 16`, `fullResidual == 16`,
`fullExtraResult == 0`, `fullExtraMt == 0`, `fullExtraRc == 1`, `fullExtraFinalizedBeforeDrop == 0`,
`fullCancelAccepted == 16`, `fullResidualAfterCancel == 0`, `fullFinalizedAfterCancel == 16`,
`fullExtraFinalizedAfterDrop == 1`, `fullReuseResultNonzero == 1`, `fullReuseCancel == 1`,
`fullReuseFinalized == 1`, `teardownLiveRegistered == 2`, `teardownDestroyed == 1`, `teardownClosing == 1`,
`teardownResidual == 0`, `teardownTombstones == 16`, `teardownFinalizedBeforeDestroy == 0`,
`teardownFinalizedAfterDestroy == 2`, `teardownLateRegister == 0`, `teardownLateRegisterMt == 0`,
`teardownLateRegisterRc == 1`, `teardownLateCommit == 0`, `teardownLateCancel == 0`,
`teardownLateSeal == 0`, `teardownRepeatDestroyDelta == 0`, `teardownShellDropDelta == 0`,
`shellLiveRegisterOk == 1`, `shellDropFinalizedDelta == 1`, `reentrantCommitClose == 1`,
`reentrantTakenNewTag == 1`, `raceCommitWinnerCount == 1`, `raceCommitLoserResult == 0`,
`raceCommitDepth == 1`, `raceCommitLoserMt == 0`, `raceCommitLoserRc == 1`,
`raceCommitTakenMatchesWinner == 1`, `raceCommitSecondTakeNone == 1`, `raceCommitFinalizedDelta == 3`,
`raceCancelTakenMatches == 1`, `raceCancelRegisteredFinalizedDelta == 1`, `raceCancelFinalizedDelta == 2`,
`raceSealRounds == 64`, `raceSealRegisteredTotal == 1024`, `raceSealQueueTotal == 1024`,
`raceSealTakenTotal == 1024`, `raceSealUniqueTaken == 1024`, `raceSealAllocatedTotal == 2048`,
`raceSealFinalizedTotal == 2048`, `raceSealLosersUntouched == 1`, `raceSealBadRounds == 0`,
`raceSealHangFree == 1`, `dualSealSum == 16`, `dualSealDepth == 16`, `dualSealTakenCount == 16`,
`dualSealUniqueTags == 16`, `dualSealFinalized == 16`, `dualSealResidual == 0`, `dualSealClosing == 1`,
`dualSealThirdTakeNone == 1`, `stressRounds == 1024`, `stressRefusalsUntouched == 1`, `stressHangFree == 1`.
Then concurrent relations: `raceCancelCommitResult + raceCancelCancelResult == 1`,
`raceCancelDepth == raceCancelCommitResult`, `raceCancelNewRc == 1 + raceCancelCommitResult`,
`raceCancelNewMt == raceCancelCommitResult`, `raceSealCommitWinsTotal + raceSealSealWinsTotal == 1024`,
`stressRegistered + stressRegisterFailures == 1024`,
`stressRegistered == stressCommits + stressCancels + stressLeftRegistered`,
`stressSealed == stressLeftRegistered`, `stressQueued == stressCommits + stressSealed`,
`stressTaken == stressQueued`, `stressUniqueTaken == stressQueued`,
`stressAllocated == stressRounds + stressCommits`, `stressFinalized == stressAllocated`,
`stressRegistered > 0`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP5|ctlPinnedCellNew=<0|1>|ctlPinnedCellQueue=<0|1>|ctlFinalizerCounter=<0|1>|probeCapacity=<n>|probeOobMax=<0|1>|regIdOk=<0|1>|regSlot=<n>|regGen=<n>|regPhase=<n>|regResidual=<n>|regMt=<n>|regRc=<n>|regFinalizedBeforeDrop=<n>|cancelResult=<n>|cancelResidual=<n>|cancelPhase=<n>|cancelGenKept=<0|1>|cancelRcAfterCell=<n>|cancelFinalizedBeforeCallerDrop=<n>|cancelFinalizedAfterCallerDrop=<n>|repeatCancel=<n>|repeatCancelResidual=<n>|reuseSameSlot=<0|1>|reuseGenDelta=<n>|staleCommitRefused=<n>|staleCancelRefused=<n>|reusePhase=<n>|reuseRc=<n>|reuseMt=<n>|reuseCancelResult=<n>|decodeRefusedCount=<n>|decodeSlotUnchanged=<0|1>|decodeAfterCancelCommit=<n>|decodeCancelResult=<n>|commitOwnerResult=<n>|commitOwnerDepth=<n>|commitOwnerReady=<n>|commitOwnerPhase=<n>|commitOwnerResidual=<n>|commitOldFinalizedBefore=<n>|commitOldFinalizedAfter=<n>|commitNewMt=<n>|commitNewRc=<n>|commitNewFinalizedBeforeTake=<n>|commitRepeatResult=<n>|commitRepeatRc=<n>|commitRepeatMt=<n>|commitTakenCount=<n>|commitTakenTagMatches=<0|1>|commitSecondTakeNone=<0|1>|commitNewFinalizedDelta=<n>|commitForeignResult=<n>|commitForeignReady=<n>|commitForeignDepth=<n>|commitForeignPhase=<n>|commitForeignOldFinalizedDelta=<n>|commitForeignNewMt=<n>|commitForeignNewRc=<n>|commitForeignTakenTagMatches=<0|1>|commitForeignFinalizedDelta=<n>|sealResultCount=<n>|sealClosing=<n>|sealResidual=<n>|sealAllEmpty=<0|1>|sealReady=<n>|sealDepth=<n>|sealRepeatCount=<n>|sealRepeatDepth=<n>|sealRefuseRegister=<n>|sealRefusePayloadMt=<n>|sealRefusePayloadRc=<n>|sealCommitOld=<n>|sealCancelOld=<n>|sealTakenCount=<n>|sealTakenBothTags=<0|1>|sealThirdTakeNone=<0|1>|sealFinalizedDelta=<n>|fullRegistered=<n>|fullDistinctSlots=<n>|fullResidual=<n>|fullExtraResult=<n>|fullExtraMt=<n>|fullExtraRc=<n>|fullExtraFinalizedBeforeDrop=<n>|fullCancelAccepted=<n>|fullResidualAfterCancel=<n>|fullFinalizedAfterCancel=<n>|fullExtraFinalizedAfterDrop=<n>|fullReuseResultNonzero=<0|1>|fullReuseCancel=<n>|fullReuseFinalized=<n>|teardownLiveRegistered=<n>|teardownDestroyed=<n>|teardownClosing=<n>|teardownResidual=<n>|teardownTombstones=<n>|teardownFinalizedBeforeDestroy=<n>|teardownFinalizedAfterDestroy=<n>|teardownLateRegister=<n>|teardownLateRegisterMt=<n>|teardownLateRegisterRc=<n>|teardownLateCommit=<n>|teardownLateCancel=<n>|teardownLateSeal=<n>|teardownRepeatDestroyDelta=<n>|teardownShellDropDelta=<n>|shellLiveRegisterOk=<0|1>|shellDropFinalizedDelta=<n>|reentrantCommitClose=<0|1>|reentrantTakenNewTag=<0|1>|raceCommitWinnerCount=<n>|raceCommitLoserResult=<n>|raceCommitDepth=<n>|raceCommitLoserMt=<n>|raceCommitLoserRc=<n>|raceCommitTakenMatchesWinner=<0|1>|raceCommitSecondTakeNone=<0|1>|raceCommitFinalizedDelta=<n>|raceCancelCommitResult=<n>|raceCancelCancelResult=<n>|raceCancelDepth=<n>|raceCancelTakenMatches=<0|1>|raceCancelNewRc=<n>|raceCancelNewMt=<n>|raceCancelRegisteredFinalizedDelta=<n>|raceCancelFinalizedDelta=<n>|raceSealRounds=<n>|raceSealRegisteredTotal=<n>|raceSealCommitWinsTotal=<n>|raceSealSealWinsTotal=<n>|raceSealQueueTotal=<n>|raceSealTakenTotal=<n>|raceSealUniqueTaken=<n>|raceSealAllocatedTotal=<n>|raceSealFinalizedTotal=<n>|raceSealLosersUntouched=<0|1>|raceSealBadRounds=<n>|raceSealHangFree=<0|1>|dualSealSum=<n>|dualSealDepth=<n>|dualSealTakenCount=<n>|dualSealUniqueTags=<n>|dualSealFinalized=<n>|dualSealResidual=<n>|dualSealClosing=<n>|dualSealThirdTakeNone=<0|1>|stressRounds=<n>|stressRegistered=<n>|stressRegisterFailures=<n>|stressCommits=<n>|stressCancels=<n>|stressLeftRegistered=<n>|stressSealed=<n>|stressQueued=<n>|stressTaken=<n>|stressUniqueTaken=<n>|stressAllocated=<n>|stressFinalized=<n>|stressRefusalsUntouched=<0|1>|stressHangFree=<0|1>|done=1
```

**Reachability / base observation — `new surface` at `1640384f`.** The intended external boundary
(`np_owner_wait_*` production exports and `np_owner_wait_test_*` probes in `c/pinned_cell.c`, plus
`registerWait`/`commitWait`/`cancelWait`/`sealWait` externs in `LeanIn/Runtime/PinnedCell.lean`) is absent at
base under every name. `FP5-base` extracts base `1640384f` with `git archive` into external `mktemp` scratch
and prints three role lines:

- `base|rev=1640384f|role=absence-evidence|...`: `grep -rn` over base `c/pinned_cell.c`,
  `LeanIn/Runtime/PinnedCell.lean`, `LeanIn/Sched/Executor.lean` and `LeanIn/Runtime/Net.lean` for
  `np_owner_wait_|owner_wait_|np_owner_wait_test_` returns exit `1` and `0` lines; a compile+link probe
  referencing `np_owner_wait_register` and `np_owner_wait_test_capacity` against the base
  `-DPINNED_CELL_TEST` object is refused by the linker with a nonzero status and `undefined` references to both
  names.
- `base|rev=1640384f|role=detector-validity-control|...`: the same search locates the existing cell
  constructor in base `c/pinned_cell.c` via its `NP_CELL(new)` macro spelling (the literal
  `np_pinned_cell_new` is absent from that C source because the production symbol is formed by `NP_CELL(...)`,
  so `cPinnedCellNewMatches` counts `NP_CELL(new)`), `PinnedCell`/`np_pinned_cell_new` in base
  `LeanIn/Runtime/PinnedCell.lean`, `PinnedCell` in base `LeanIn/Sched/Executor.lean`, and
  `PinnedEnv`/`onStopItem` in base `LeanIn/Runtime/Net.lean`; the same compile+link invocation shape
  referencing the exported `np_pinned_cell_new` symbol links and its executable exits `0`.
- `base|rev=1640384f|role=equivalent-exposure|...`: base already exposes the existing PinnedCell queue/close/
  owner-read and stop-registration boundaries under other names (`NP_CELL(new)`/`push_owner`/`push_after_close`/
  `take`/`close`/`destroy` in base `c/pinned_cell.c`; `np_pinned_cell_*` operations in base
  `LeanIn/Runtime/PinnedCell.lean`; `onStopItem`/`commitStopItemCore` and `PinnedEnv`/`onStopItem` stop
  registration in base Executor/Net) while the owner-wait slot-table exposure count is `0` under any of the
  searched alternative names.

No staged cut or waiver is used; this is a recorded `new surface`, and the approved contract is accepted only
when pinned green on the final Item 1 bytes.

## FP6 — sequential empty-buffer fallback behavior, lock reduction and residual

**Actor.** A public-API-only Lean caller compiled from `tests/pinned-recv-fastpath-contract.lean` in `mktemp`
scratch and linked against the tree's runtime/native archives by the existing filtered-link idiom, plus the
existing loopback peer `tests/pinned-owner-lane/OWN1-peer.c` compiled read-only into scratch. It drives public
`PinnedConn.recvWithPinned` (default no-controls fast path), `PinnedConn.recvWith?` via
`PinnedConn.route.run`, `PinnedConn.send`/`PinnedConn.liftIO`, `PinnedConn.close`, `PinnedConn.readEvent` where
needed, `Sched.Executor.stop`/`isStopping`, public `Task.Task.cancel`/`Task.Cancel`, public
`Pinned.spawn`/`Pinned.await`, and `Runtime.HarnessClock` only as a never-advanced value. Measurement runs are
fresh `valgrind --tool=callgrind --quiet` processes (`N=0`/`N=1`) on both the isolated pre-item base archive at
`e9e06d327d5d6075f378596bf64b87c8796d4ae2` and the current worktree; no private hook, sleep, entropy, external
network, model or live clock is used.

**Boundary.** (a) Live open-route fallback measurement: each fresh process starts one executor/loop and one
pinned connection; a root pinned body spawns child A then child B on the owner lane (`Pinned.spawn` FIFO on the
owner FIFO). For `N=1` child A calls `recvWithPinned pc clock { size := 8, deadline := none, stop := none }` on
an empty socket and suspends; child B then runs `PinnedConn.liftIO (peerWrite 0 "live-ok!")`, which writes the
8-byte payload only after child A has armed its read; the receive completes via `fastControlledRecv`. For `N=0`
the identical scaffold runs with child A returning without calling receive (child B still writes the same
payload, unread). The root awaits both children; the `N=1` process requires the exact 8-byte data outcome.
(b) Closed-connection arm: the existing `measure <N>` mode (`PinnedConn.close pc` then `N` default no-controls
`recvWithPinned` calls) runs fresh `N=0`/`N=1` processes on base and head. (c) Behavior episodes through the
public boundary: live single receive with late data, no-loss split remainder, cancel-first-wins, owner-close
first-wins (seal path), read-vs-close first-win, `recvWith?` owner-lane control, and admitted-lane post-stop
through the sealed-table fallback into the inject registration (`Task.Cancel.cancel` on the body's context
token then `Sched.Executor.stop e` inside one lifted action, then default `recvWithPinned`: the native register
refuses after seal, `onStopItem` retains the admitted-lane registration, and the commit settles
`.error .cancelled` once on the owner thread).

**Observable outcome and Then.** All affirmative behavior fields pass first: `ownerTid > 0`, live
`data`/`6c6976652d6f6b21`/8/1 on `ownerTid`, late `6c61746521`/5/1 on `ownerTid`, split
`01234567`/8 and `89abcdefghij`/12 once each, cancel `error`/`cancelled`/1 with `cancelAfterLate == 1` on
`ownerTid`, close `error`/`closed`/1 with `closeAfterLate == 1` on `ownerTid`, first-win
`data`/`first-win`/9/1 with `firstWinAfterClose == 1`, `recvWith?` `data`/`withq-ok`/8/1 on `ownerTid`, and
post-stop `error`/`cancelled`/1 with `postStopStopping == 1` on `ownerTid`. Measurement assertions last (so the
base red lands here): `liveFallbackCount == 1`, `closedFallbackCount == 1`; `baseLiveLockDelta == 8`,
`headLiveLockDelta == 6`, `headLiveLockDelta == baseLiveLockDelta - 2`; `headLiveLeafWatchDelta == 1`,
`headLiveLeafUnwatchDelta == 1`, `headLiveCancelWatchDelta == 0`, `headLiveMutexNewDelta == 0`;
`baseLiveOwnerWaitRegisterDelta == 0`, `headLiveOwnerWaitRegisterDelta == 1`;
`baseLiveOwnerWaitCommitDelta == 0`, `headLiveOwnerWaitCommitDelta == 1`;
`baseLiveOwnerWaitSealTotal == 0`, `headLiveOwnerWaitSealTotal == 1`; `baseClosedLockDelta == 12`,
`headClosedLockDelta == 10`, `headClosedLockDelta == baseClosedLockDelta - 2`;
`headClosedLeafWatchDelta == 1`, `headClosedLeafUnwatchDelta == 1`, `headClosedCancelWatchDelta == 0`,
`headClosedMutexNewDelta == 0`; `baseClosedOwnerWaitRegisterDelta == 0`,
`headClosedOwnerWaitRegisterDelta == 1`; `baseClosedOwnerWaitCommitDelta == 0`,
`headClosedOwnerWaitCommitDelta == 1`. The measured live scaffold (`headLiveLockDelta == 8 -> 6`) includes
`3` continuation-wrapper `Std.Mutex.atomically` locks from `runDriving lam2` in both sides; subtracting that
constant scaffold gives the fallback-only derivation `(8 - 3) -> (6 - 3) = 5 -> 3`, i.e. the two Executor
inject-cell locks removed, leaving the `3` Leaf observer-table locks and the closed-arm/foreign-commit
residual in place. No strict lock-free sequential receive claim is made.

**Measurement records.** The live arm prints the strict single-line
`pinnedRecvFastpathMeasure|mode=live|n=<N>|receives=<N>|errors=0|done=1` record (`N=0` receives `0`, `N=1`
receives `1`), validated by `live_measure_load_record`; the closed arm keeps the existing
`pinnedRecvFastpathMeasure|n=<N>|fallbacks=<N>|errors=<N>|done=1` record validated by `measure_load_record`.
The shell runs eight fresh callgrind processes in order base-live-0, base-live-1, head-live-0, head-live-1,
base-closed-0, base-closed-1, head-closed-0, head-closed-1, extends `CG_SYMBOLS` with
`np_owner_wait_register`, `np_owner_wait_commit` and `np_owner_wait_seal`, and passes the 24 measurement
values to the behavior caller in the fixed order `liveFallbackCount closedFallbackCount baseLiveLockDelta
headLiveLockDelta headLiveLeafWatchDelta headLiveLeafUnwatchDelta headLiveCancelWatchDelta
headLiveMutexNewDelta baseLiveOwnerWaitRegisterDelta headLiveOwnerWaitRegisterDelta
baseLiveOwnerWaitCommitDelta headLiveOwnerWaitCommitDelta baseLiveOwnerWaitSealTotal headLiveOwnerWaitSealTotal
baseClosedLockDelta headClosedLockDelta headClosedLeafWatchDelta headClosedLeafUnwatchDelta
headClosedCancelWatchDelta headClosedMutexNewDelta baseClosedOwnerWaitRegisterDelta
headClosedOwnerWaitRegisterDelta baseClosedOwnerWaitCommitDelta headClosedOwnerWaitCommitDelta`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP6|ownerTid=<n>|liveFallbackCount=<n>|closedFallbackCount=<n>|baseLiveLockDelta=<n>|headLiveLockDelta=<n>|headLiveLeafWatchDelta=<n>|headLiveLeafUnwatchDelta=<n>|headLiveCancelWatchDelta=<n>|headLiveMutexNewDelta=<n>|baseLiveOwnerWaitRegisterDelta=<n>|headLiveOwnerWaitRegisterDelta=<n>|baseLiveOwnerWaitCommitDelta=<n>|headLiveOwnerWaitCommitDelta=<n>|baseLiveOwnerWaitSealTotal=<n>|headLiveOwnerWaitSealTotal=<n>|baseClosedLockDelta=<n>|headClosedLockDelta=<n>|headClosedLeafWatchDelta=<n>|headClosedLeafUnwatchDelta=<n>|headClosedCancelWatchDelta=<n>|headClosedMutexNewDelta=<n>|baseClosedOwnerWaitRegisterDelta=<n>|headClosedOwnerWaitRegisterDelta=<n>|baseClosedOwnerWaitCommitDelta=<n>|headClosedOwnerWaitCommitDelta=<n>|liveClass=<shapeClass>|liveHex=<hex>|liveLen=<n>|liveCount=<n>|liveTid=<n>|lateHex=<hex>|lateLen=<n>|lateCount=<n>|lateTid=<n>|splitFirstHex=<hex>|splitFirstLen=<n>|splitRestHex=<hex>|splitRestLen=<n>|splitFirstCount=<n>|splitRestCount=<n>|cancelClass=<shapeClass>|cancelErrKind=<errKind>|cancelCount=<n>|cancelAfterLate=<n>|cancelTid=<n>|closeClass=<shapeClass>|closeErrKind=<errKind>|closeCount=<n>|closeAfterLate=<n>|closeTid=<n>|firstWinClass=<shapeClass>|firstWinHex=<hex>|firstWinLen=<n>|firstWinCount=<n>|firstWinAfterClose=<n>|withqClass=<shapeClass>|withqHex=<hex>|withqLen=<n>|withqCount=<n>|withqTid=<n>|postStopClass=<shapeClass>|postStopErrKind=<errKind>|postStopCount=<n>|postStopStopping=<0|1>|postStopTid=<n>|done=1
```

**Reachability / base observation — `red` at `e9e06d3`.** The public receive boundary and `fastControlledRecv`
fallback exist at base under the same public names. Item 1's native `np_owner_wait_*` symbols exist in the base
`c/pinned_cell.c`/archive, but `fastControlledRecv`/`Executor.stop` do not call them, so the base live and closed
call slopes are `0` and `Executor.stop`'s seal total is `0`. In an isolated `git archive e9e06d3` copy with the
FP6 contract bytes copied in (so the fixture runs with base as both sides), all behavior and affirmative control
fields pass; the scenario's own `Then` fails deterministically at the live measurement assertions:
`headLiveLockDelta == 6` (observed `8`), `headLiveLockDelta == baseLiveLockDelta - 2` (observed `8` vs `8`),
`headLiveOwnerWaitRegisterDelta == 1` (observed `0`), `headLiveOwnerWaitCommitDelta == 1` (observed `0`), and
`headLiveOwnerWaitSealTotal == 1` (observed `0`). No staged cut is used. On the Item 2 worktree the same bytes
exit `0` and print the one validated record line.

## Limits

- The callgrind evidence is deterministic symbol **call-count** evidence from single fresh `N=0`/`N=1` runs per
  side on one host; it is not a wall-time, throughput, ratio or threshold claim, and callgrind serializes
  execution and models no cache hierarchy.
- The closed-connection arm intentionally measures the fallback after `PinnedConn.close`, including the
  `Io.recvWithdrawable -> recvRawTicket` submission locks (`12 -> 10` `lean_io_basemutex_lock` per fallback,
  base -> head). The live open-route scaffold measures `8 -> 6` `lean_io_basemutex_lock`; its `3`
  continuation-wrapper `Std.Mutex.atomically` locks from `runDriving lam2` are scaffold overhead present on
  both sides, so the fallback-only derivation is `5 -> 3` (`2` Executor inject-cell locks removed) and the `3`
  Leaf observer-table locks plus the foreign close-slot commit wake inject residual remain. This makes no
  strict lock-free sequential receive claim.
- No strict lock-free sequential receive claim is made: the cross-thread fast path retains its
  `Leaf.watchCancel` context-cancellation observer and the basemutex locks that observer takes.
- Downstream inline `Task.Cancel.new` and its two `Std.Mutex` allocations are outside this path and deferred.
- No lossless-cancelable receive promise is made: withdrawing the Lean registration cannot recall a native read
  request already accepted by a loop.
- No public API, signature, awaitability row, typed-outcome set or consumer semantic change is made.
- The owner-lane `watchContextCancel = false` path is unchanged.
- FP4 is pure text and does not build controls, run a caller or read a clock; it checks the pinned literals
  and the existing `OWN11`/dogfood/lock-scope consistency only, not the separately run DC1 and SCOPE scenarios.
- FP5 is a native-only probe of the owner-wait slot state machine and its bounded concurrent arbitration; it
  exercises no Lean `LeanIn` library caller, receive path, clock, network or external service, and makes no
  callgrind, wall-time or throughput claim. The watchdog only bounds a hang (timeout is a setup error `2`).
- FP6 does not claim to fill the native slot table through the public boundary (the public single-connection
  serialized receive cannot deterministically stage 16 simultaneous parked registrations; FP5 pins capacity
  refusal and FP6 exercises the refusal-to-inject branch through the sealed-table post-stop episode). The live
  measurement delta isolates one deterministic live empty-buffer fallback against a zero-receive scaffold; the
  closed-arm `12 -> 10` removal leaves the Leaf observer-table locks, the closed-socket read/submission locks
  and the foreign close-slot commit wake inject residual in place. The table-full fallback is covered by the
  native probe, not a public-boundary scenario. No strict lock-free sequential receive claim is made;
  `Leaf.watchCancel`/`unwatchCancel` remain `1/1` and `Task.Cancel.watch` remains `0`.
