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
same-run positive control.

The shell accepts `FP1`, `FP2`, `FP3` and `FP4`; only `FP4` runs without a build tree.

`LEANIN_PINNED_RECV_FASTPATH_SCRATCH=<dir>` retains the raw `.cg` files, measurement logs and parsed totals
outside the repository. `LEANIN_PINNED_RECV_FASTPATH_BUILD_WATCHDOG`,
`LEANIN_PINNED_RECV_FASTPATH_MEASURE_WATCHDOG` and `LEANIN_PINNED_RECV_FASTPATH_WATCHDOG` bound slow builds,
callgrind runs and the behavior caller; a watchdog expiry is a setup error (exit 2), not a scenario assertion.

Exit status: `0` when the scenario's record holds; `1` when the scenario's own `Then` fails; `2` on a setup
error (usage, missing repository file or built tree, build/compile/link failure, peer/route/caller failure,
watchdog timeout, missing/repeated/extra/reordered/malformed record or field, malformed or missing callgrind
output, unresolved callgrind function id, or record-loader self-test failure).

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
- `lean_io_basemutex_lock` on the closed-connection arm: head and base `12` per fallback, unchanged. Observed
  breakdown: `Leaf.watchCancel` table `3`, `publishSubmitted` `3`, `ProcessWaits.register` `4`,
  `tryPushPinnedRaw` `2`; the closed socket still takes `Io.recvWithdrawable -> recvRawTicket`, adding the
  general submission locks beyond the 5-lock live fast-path residual (2 executor inject + 3 Leaf table), which
  this closed-connection boundary does not claim.
- `Leaf.watchCancel` and `Leaf.unwatchCancel`: head and base each `1` (context-cancellation observer retained).
- `Task.Cancel.watch`: head and base `0` (no `Task.Cancel.watch` introduced on this path).
- `Std.Mutex.new`/`lean_io_basemutex_new` family: head and base `0` (no fresh mutex/condvar).

**Then.** Affirmative controls first: known `IO.mkRef` control observed (`baseRefNew0 >= 1`, `headRefNew0 >= 1`);
`headAtomicNewDelta > 0`, `headRefNewDelta > 0`, `headCellDelta > 0`; `headBasemutexLockDelta == 12`,
`baseBasemutexLockDelta == 12`; `headLeafWatchDelta == 1`, `baseLeafWatchDelta == 1`,
`headLeafUnwatchDelta == 1`, `baseLeafUnwatchDelta == 1`; `fallbackCount == 1`. Then exact values and base
relations: `headAtomicNewDelta == 2`, `headRefNewDelta == 1`, `headCellDelta == 3`;
`headAtomicNewDelta == baseAtomicNewDelta - 1`, `headRefNewDelta == baseRefNewDelta - 1`,
`headCellDelta == baseCellDelta - 2`; `headCellDelta == headAtomicNewDelta + headRefNewDelta` and the same sum
on base; `headBasemutexLockDelta == baseBasemutexLockDelta`. Then absence fields:
`headCancelWatchDelta == 0`, `baseCancelWatchDelta == 0`, `headMutexNewDelta == 0`, `baseMutexNewDelta == 0`.
Then bits: `headAllocReduced == 1`, `lockResidualClosedTwelve == 1`, `lockResidualUnchanged == 1`,
`leafObserverRetained == 1`, `cancelWatchAbsent == 1`, `noFreshMutex == 1`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP1|baseAtomicNew0=<n>|baseAtomicNew1=<n>|headAtomicNew0=<n>|headAtomicNew1=<n>|baseAtomicNewDelta=<n>|headAtomicNewDelta=<n>|baseRefNew0=<n>|baseRefNew1=<n>|headRefNew0=<n>|headRefNew1=<n>|baseRefNewDelta=<n>|headRefNewDelta=<n>|baseCellDelta=<n>|headCellDelta=<n>|baseBasemutexLockDelta=<n>|headBasemutexLockDelta=<n>|baseLeafWatchDelta=<n>|headLeafWatchDelta=<n>|baseLeafUnwatchDelta=<n>|headLeafUnwatchDelta=<n>|baseCancelWatchDelta=<n>|headCancelWatchDelta=<n>|baseMutexNewDelta=<n>|headMutexNewDelta=<n>|fallbackCount=<n>|headAllocReduced=<0|1>|lockResidualClosedTwelve=<0|1>|lockResidualUnchanged=<0|1>|leafObserverRetained=<0|1>|cancelWatchAbsent=<0|1>|noFreshMutex=<0|1>|done=1
```

**Reachability / base observation — `red` at `ef137cc`.** The public fast-receive boundary and its fallback
already exist at base under the same names. At base both sides measure the base slopes
(`atomicNewDelta = 3`, `refNewDelta = 2`, `cellDelta = 5`) and `lean_io_basemutex_lock = 12` on both sides.
After the affirmative controls pass, the scenario's own allocation assertion fails deterministically: the
first failing clause is `headAtomicNewDelta == 2` (observed `3`), with `headCellDelta == 3` observed `5`. No
staged cut is used. On head the same bytes exit `0` and print the one validated record line.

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
   `leafWatchDelta=1`, `leafUnwatchDelta=1`, `cancelWatchDelta=0`, `closedBasemutexLockDelta=12`,
   `allocAtomicNewDelta=2`, `allocRefNewDelta=1`, `allocCellDelta=3`, `allocReduced=1`.

**Then.** Affirmative fields first: token set, task-cancel settled once, data outcome once,
`leafWatchDelta == 1`, `leafUnwatchDelta == 1`, `closedBasemutexLockDelta == 12`. Then absence/ordering fields:
`bareCancelResumeBeforeData == 0`, `bareCancelCount == 1`, `taskCancelAfterLate == 1`,
`cancelWatchDelta == 0`. Then exact allocation fields: `allocCellDelta == 3`, `allocAtomicNewDelta == 2`,
`allocRefNewDelta == 1`, `allocReduced == 1`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP3|ownerTid=<n>|bareCancelTokenSet=<0|1>|bareCancelResumeBeforeData=<n>|bareCancelClass=<data|eof|none|error>|bareCancelDataHex=<hex>|bareCancelDataLen=<n>|bareCancelCount=<n>|bareCancelTid=<n>|taskCancelClass=<data|eof|none|error>|taskCancelErrKind=<none|io|closed|cancelled|deadline|busy|connect|dns>|taskCancelCount=<n>|taskCancelAfterLate=<n>|taskCancelTid=<n>|leafWatchDelta=<n>|leafUnwatchDelta=<n>|cancelWatchDelta=<n>|closedBasemutexLockDelta=<n>|allocAtomicNewDelta=<n>|allocRefNewDelta=<n>|allocCellDelta=<n>|allocReduced=<0|1>|done=1
```

**Reachability / base observation — `red` at `ef137cc`.** The boundary exists at base. In an isolated base
archive, the context-cancellation observer retention fields and Leaf/lock/observer fields pass and the scenario's own `Then`
fails at `allocCellDelta == 3` (observed `5`) and `allocReduced == 1` (observed `0`). No staged cut is used. On
head the same bytes exit `0` and print the one validated record line. If a future change reintroduced
`Task.Cancel.watch` on this path, `bareCancelResumeBeforeData` and/or `cancelWatchDelta` would flip and fail
this same scenario.

## FP4 — documentation and pins detector

**Actor.** A read-only literal detector invoked by `tests/pinned-recv-fastpath-contract.sh FP4` over the
tracked Markdown and pin files; no Lean caller, loop, clock, network, build or test hook.

**Boundary.** Tracked files `docs/PERFORMANCE.md` (P319 section and section order),
`docs/pinned-conn.md` (appended P319 section plus existing eager-path anchors), `docs/interface.md` (existing
public receive rows and default literal), `tests/pinned-owner-lane-contract.sh` (`OWN11` net line-count pin
and self-control plus existing documentation literal anchors), `tests/dogfood-census-contract.sh` and
`tests/dogfood-census-contract.md` (DC1 pinned totals, re-pin history and consistency) and
`tests/lock-executor-hotpath-contract.sh` (SCOPE allowlist for the three P319 contract paths and
`LeanIn/Runtime/Net.lean`).

**Observable outcome.** Every claim bit is `1` only when its exact literal(s) are present in the named
file/section; controls establish that the same detector sees the existing anchors. The P319 PERFORMANCE
section sits after `## P302:` and before `## A255:`, with existing P295/P297/P300/P302 headings unchanged.
`own11NetLineCount` is `wc -l LeanIn/Runtime/Net.lean`, `own11PinnedLineCount` is the OWN11 pin value
(`10042`), and the match/self-control/document-literal bits bind the observed count, the pin, the
`lines10042`/`linecount 10042` self-control and the existing docs anchors. Dogfood totals `M1 285`,
`M2 312`, `M3a 854`, `M3b 593` agree between the shell and Markdown table, sum to `2044`, retain prior
re-pin entries and record `240 -> 242` and `2037 -> 2044` in the P319 re-pin block. The lock scope
allowlist contains all three P319 contract paths and `LeanIn/Runtime/Net.lean`. The absence detector
requires `no strict lock-free` in both P319 sections, rejects any positive `is strictly lock-free` or
non-negated `lock-free sequential receive` wording there, and carries the same-run positive control
`The eager gate is strictly lock-free` outside the P319 section of `docs/pinned-conn.md`.

**Then.** Affirmative controls first: `ctlPerfP300Heading`, `ctlPerfP302Heading`, `ctlPconnEagerPath`,
`ctlIfaceRows`, `ctlOwn11Pin`, `ctlLockFreeDetector` all `1`. Then required P319 claims: `perfP319Heading`,
`perfP319Provenance`, `perfP319CellFourToTwo`, `perfP319AtomicSlope`, `perfP319RefSlope`,
`perfP319CellSlope`, `perfP319ClosedLockTwelve`, `perfP319LiveLockFive`, `perfP319LeafRetained`,
`perfP319CancelWatchAbsent`, `perfP319MutexNewAbsent`, `perfP319RejectedWatch`, `perfP319NoLockFreeClaim`,
`perfP319NoLosslessClaim`, `perfP319NoWallRatio`, `perfP319CancelNewDeferred`, `perfP319NoApiChange`,
`perfP319SectionOrder`, `pconnP319Heading`, `pconnFallbackCells`, `pconnClosedLockTwelve`,
`pconnLeafRetained`, `pconnCancelNewDeferred`, `ifacePublicRowsUnchanged`, `ifaceNoNewAwaitability` all `1`.
Then pins and absence: `own11NetLineCount == own11PinnedLineCount`, `own11PinnedLineCount == 10042`,
`own11LineCountMatch == 1`, `own11SelfControlMatch == 1`, `own11DocLiteralMatch == 1`,
`dogfoodPinConsistent == 1`, `lockScopePinConsistent == 1`, `noStrictLockFreeInP319 == 1`.

**Record line (exact field order).**
```
record:pinnedRecvFastpath|case=FP4|ctlPerfP300Heading=<0|1>|ctlPerfP302Heading=<0|1>|ctlPconnEagerPath=<0|1>|ctlIfaceRows=<0|1>|ctlOwn11Pin=<0|1>|ctlLockFreeDetector=<0|1>|perfP319Heading=<0|1>|perfP319Provenance=<0|1>|perfP319CellFourToTwo=<0|1>|perfP319AtomicSlope=<0|1>|perfP319RefSlope=<0|1>|perfP319CellSlope=<0|1>|perfP319ClosedLockTwelve=<0|1>|perfP319LiveLockFive=<0|1>|perfP319LeafRetained=<0|1>|perfP319CancelWatchAbsent=<0|1>|perfP319MutexNewAbsent=<0|1>|perfP319RejectedWatch=<0|1>|perfP319NoLockFreeClaim=<0|1>|perfP319NoLosslessClaim=<0|1>|perfP319NoWallRatio=<0|1>|perfP319CancelNewDeferred=<0|1>|perfP319NoApiChange=<0|1>|perfP319SectionOrder=<0|1>|pconnP319Heading=<0|1>|pconnFallbackCells=<0|1>|pconnClosedLockTwelve=<0|1>|pconnLeafRetained=<0|1>|pconnCancelNewDeferred=<0|1>|ifacePublicRowsUnchanged=<0|1>|ifaceNoNewAwaitability=<0|1>|own11NetLineCount=<n>|own11PinnedLineCount=<n>|own11LineCountMatch=<0|1>|own11SelfControlMatch=<0|1>|own11DocLiteralMatch=<0|1>|dogfoodPinConsistent=<0|1>|lockScopePinConsistent=<0|1>|noStrictLockFreeInP319=<0|1>|done=1
```

**Reachability / base observation — `red` at `ef137cc`.** The documentation and pin boundary exists at base
under the same tracked files and pin contracts. At base all affirmative controls match existing P300/P302
headings, pinned-conn eager-path anchors, interface rows, the `OWN11` pin line and the lock-free positive
phrase, while `docs/PERFORMANCE.md` lacks the P319 heading and `docs/pinned-conn.md` lacks the P319 section;
the scenario's own `Then` fails first on `perfP319Heading == 1` (observed `0`). No staged cut is used. On the
head tree the same bytes exit `0` and print the one validated record line.

## Limits

- The callgrind evidence is deterministic symbol **call-count** evidence from single fresh `N=0`/`N=1` runs per
  side on one host; it is not a wall-time, throughput, ratio or threshold claim, and callgrind serializes
  execution and models no cache hierarchy.
- The closed-connection arm intentionally measures the fallback after `PinnedConn.close`, including the
  `Io.recvWithdrawable -> recvRawTicket` submission locks (12 `lean_io_basemutex_lock` per fallback). It makes no
  claim about the live open-route fast path's 5-lock residual, which is stated separately in the docs record.
- No strict lock-free sequential receive claim is made: the cross-thread fast path retains its
  `Leaf.watchCancel` context-cancellation observer and the basemutex locks that observer takes.
- Downstream inline `Task.Cancel.new` and its two `Std.Mutex` allocations are outside this path and deferred.
- No lossless-cancelable receive promise is made: withdrawing the Lean registration cannot recall a native read
  request already accepted by a loop.
- No public API, signature, awaitability row, typed-outcome set or consumer semantic change is made.
- The owner-lane `watchContextCancel = false` path is unchanged.
- FP4 is pure text and does not build controls, run a caller or read a clock; it checks the pinned literals
  and the existing `OWN11`/dogfood/lock-scope consistency only, not the separately run DC1 and SCOPE scenarios.
