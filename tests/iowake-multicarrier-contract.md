# Cross-carrier IoSource wake contract

This page specifies the behavior contract for cross-carrier `IoSource` submissions on a runtime with two or more
carriers: an `IoSource` registered on worker 0's carrier loop whose `waitReady`, `read`, `write` or `close`
operation, or whose CPS withdrawable wait/read/write submission or returned withdrawal/cancel action, is made from
worker 1 while worker 0 is parked on the executor condition variable. The fixture is
`tests/iowake-multicarrier-contract.sh` with the standalone Lean caller
`tests/iowake-multicarrier-contract.lean`.

The actor is a standalone public-API Lean caller that enters `Runtime.runCarriers e 2` with one fresh
`Sched.Executor LeanIn.Task.Item 256 2`, schedules selected workers with `Runtime.Spawn.spawnOn`, launches an
off-carrier controller with `IO.asTask ... Task.Priority.dedicated`, and observes worker 0 through public
`LeanIn.Sched.Executor.carrierSnapshots` and the returned `Runtime.Carriers.carrierSnapshots`. The external
boundary is the public `LeanIn.Runtime.Io.IoSource` surface and the runtime carrier entries; a same-process
Python peer owns passed local `AF_UNIX` `socketpair` descriptors and synchronizes fixed bytes and marker files in
a fresh `mktemp` directory. No scenario reaches an external network, model, or live clock; the subject Lean
caller uses no `IO.sleep`. The fixture's watchdog only bounds a hang or invocation; no assertion compares elapsed
time.

## Running one scenario

From the repository root, through the dev shell:

```
nix develop -c bash tests/iowake-multicarrier-contract.sh IW1
nix develop -c bash tests/iowake-multicarrier-contract.sh IW2
nix develop -c bash tests/iowake-multicarrier-contract.sh IW3
nix develop -c bash tests/iowake-multicarrier-contract.sh IW4
nix develop -c bash tests/iowake-multicarrier-contract.sh PARSER
```

`IW1`–`IW3` build `controls` plus the `LeanIn.Runtime.Io` object, filter
`LeanIn/Exe/Controls.c.o.export` from `.lake/build/bin/controls.rsp`, append any missing
`LeanIn/Runtime/*.c.o.export` objects and `libnetuv.a`, build the interpreter loader from
`LeanIn/Runtime/AtomicUInt64.c.o.export` plus `libnetuv.a`, compile
`tests/iowake-multicarrier-contract.lean` from stdin with `lake env lean --load-dynlib=<loader> --stdin -c`,
link with `lake env leanc` against the filtered response, and run the scenario under a bounded watchdog in
`mktemp` scratch. No tracked executable or Lake target is added.

`IW4` is a pure-text shell check over the checked-in documentation, awaitability rows, and the structural
`LeanIn/Runtime/Io.lean` call-site coverage pin, dispatched before
`require_python`, `write_peer_script` and `build_driver`; it needs no Lean build, Lake target, Python peer or
watchdog. `PARSER` runs the record parser self-control only.

## Exit statuses

| Status | Meaning |
| --- | --- |
| `0` | Every named field and relation holds, the IW4 documentation and row pins hold, the IW4 structural source-coverage pin holds, or the PARSER self-control holds. |
| `1` | The scenario's own Then failed on a shape-valid record or peer relation, a subject operation the scenario requires to succeed failed, an IW4 required literal or row is missing or malformed, the IW4 structural source-coverage pin failed, or an IW4 mutant was accepted. |
| `2` | Setup only: build, compile, link, missing `python3`, peer staging, malformed peer/record, a failed parser or IW4 detector self-control, or a fixture setup error. |
| `124` | The subject outlived its bounded invocation (watchdog expiry); invocation-only evidence, never a Then pass or red. |
| `137` | The subject was terminated by SIGKILL. |

## Record grammar and parser

Each scenario prints exactly one line beginning `record:iowakemulti|case=IW<n>|` followed by the exact ordered
fields listed for that scenario and ending `|done=1`. Field values are nonempty and contain no `|` or newline.
Byte fields ending in `Hex` are lower-case even-length hexadecimal paired with a decimal `*Len` byte count, or
the literal `none` exactly when the length is zero. Counts, thread ids and descriptor numbers are decimal.
Outcome fields use `ok`, `error:userError`, `error:other`, or `none`; boolean fields use `yes` or `no`.

A peer result line is one line `IWPEER|case=IW<n>|...|done=1` with the scenario's exact ordered peer fields,
parsed with the same single-occurrence, order and hex/length rules. A missing, repeated or structurally
malformed peer record is setup (status 2); a shape-valid peer record whose value disagrees with the caller is a
Then failure (status 1).

The shell fixture runs its parser self-control in every invocation and as the `PARSER` selector: it accepts the
canonical declared shape and rejects a missing, duplicated, empty, extra or reordered field, wrong-length,
odd-length, uppercase or non-hex hexadecimal, `none` with a nonzero length, an unknown outcome word, and an
unknown boolean word. A false self-control is a setup error; synthetic control records are never subject records.

## Mock shape and staging for IW1–IW3

The same-process Python peer creates one or two `AF_UNIX` `SOCK_STREAM` socketpairs, passes the child ends to the
compiled caller with `pass_fds` and closes its own copies after spawning, then records actual sent or received
bytes and EOF observations. For IW3 the peer additionally creates a pipe, fills its write end nonblocking until
`EAGAIN`, keeps the read end open without draining it, and passes the full write end as a second descriptor so
the non-empty withdrawable write stays pending until withdrawal. The IW3 record grammar is unchanged: its
`targetFd` peer field names the socketpair descriptor, and the pipe descriptor is an extra fixture argument, not
a record field. Fixed payloads are:

| Scenario | Role | Payload |
| --- | --- | --- |
| IW1 | control | `iw1-ctl` |
| IW1 | target | `iw1-tgt` |
| IW2 | control | `iw2-ctl` |
| IW2 | target | `iw2-tgt` |
| IW3 | socket read | `iw3-payload` |
| IW3 | full-pipe write source | `iw3-pipe` |

IW1 pre-writes both payloads before spawning the caller. IW2 reads both streams after the caller exits. IW3
waits for the caller's marker file `iw3_withdrawn` before writing its socket payload; the pipe remains full so
the writeWithdrawable submission cannot complete before its returned withdrawal action runs.

Each scenario enters `Runtime.runCarriers e 2 program`. The program allocates fixture cells and a one-shot
`Task.Join` done gate, launches an off-carrier controller on a dedicated OS thread, and awaits the done gate; the
root's pending wait does not push to any carrier while the target is staged, and the controller resolves the done
gate only after the target operation settles. The controller schedules the roots with public
`Runtime.Spawn.spawnOn`:

1. IW1/IW2 only: a control root on worker 0 that adopts the control descriptor, records
   `controlSubmitTid := IO.getTID`, runs the owner-pinned wait/read/write/close control, stores outcomes and
   returns.
2. A registration root on worker 0 that adopts the target descriptor (IW3 adopts both the socketpair source and
   the full-pipe source), stores the `IoSource` values in fixture cells and returns.
3. A target root on worker 1 that records `targetSubmitTid := IO.getTID`, sets `bReady`, and spins on fixture
   atomic flags only. IW1/IW2 spin on one release flag before performing their operations; IW3 spins on the
   per-round gate flags described in IW3 and sets `targetDone` after all rounds.

The controller waits for `controlDone` (IW1/IW2), `registered` and `bReady`, then reads public
`LeanIn.Sched.Executor.carrierSnapshots e` until worker 0's row reports `parkCount > unparkCount`,
`queueDepth == 0` and `pinnedDepth == 0`. It records `ownerParkBefore`, `ownerUnparkBefore` and
`ownerPinnedBefore`. IW1/IW2 release worker 1 by storing the fixture flag only, wait for `targetDone`, and
resolve the done gate; IW3 runs the three submit-isolation round gates, waits for `targetDone`, and resolves the
done gate. No fixture gate does an executor push or Join settlement. After `Runtime.runCarriers` stops and joins
the carriers, the caller reads worker 0's `ownerTid` from `Runtime.Carriers.carrierSnapshots` and prints the
record. These public readings are synchronized without a live clock, `IO.sleep`, executor push or Join-notify.

## Shared base observation for IW1–IW3

Nominated base revision: `edc8f2c8742eb2cd8407fa52fc71635368fc021c`.

`Reachability: boundary-hang`. At that revision the public `IoSource` boundary exists, and each scenario's
cross-carrier submission queues native work on worker 0's loop whose `uv_async_send` wake ends only the native
poll, not worker 0's executor condition-variable park. Worker 0 therefore stays parked, the target operation
never settles, and the scenario produces no `record:iowakemulti|case=IWn` line. The base observation is the
documented unbounded hang at the exact boundary the scenario drives, observed by running the same fixture bytes
against an isolated source tree extracted from `edc8f2c8742eb2cd8407fa52fc71635368fc021c`:

```
BASE=/tmp/p332-base-edc8f2c
rm -rf "$BASE" && mkdir -p "$BASE"
git archive edc8f2c8742eb2cd8407fa52fc71635368fc021c | tar -x -C "$BASE"
# copied the installed .lake and leanin-core/.lake build artifacts into $BASE,
# copied the three fixture files into $BASE/tests/, touched LeanIn/Runtime/Io.lean,
# and rebuilt the base Io object and controls target under the heavy-build lock:
cd "$BASE" && flock -x /tmp/maren-heavy-build.lock timeout 1200 \
  nix develop -c lake build controls LeanIn.Runtime.Io:o
# exit 0; base LeanIn/Runtime/Io.lean contains no wakeSourceOwnerIfForeign helper

for s in IW1 IW2 IW3; do
  LEANIN_IOWAKE_WATCHDOG=20 nix develop -c bash tests/iowake-multicarrier-contract.sh "$s"
done
# each exits 124 with "WATCHDOG EXPIRED: IWn: the subject did not finish within 20s"
# and produces no record:iowakemulti|case=IWn line
```

The bounded invocation expires with the watchdog status `124` and no record, which is invocation-only
bounded-hang evidence, never a Then red. No cut is staged and no watchdog timeout is presented as an assertion
failure. The same contract bytes run green against the fixed tree once the owning carrier wake is installed.

The isolated copy predates the IW4 all-occurrence mutant replacement fix; that fix is IW4-only and is never
reached by IW1–IW3, whose fixture bytes are identical. The base archive was not rebuilt for that IW4-only delta.
The revised IW3 fixture bytes were run against the same isolated base tree and observed to exit `124` with no
record line:

```
cd /tmp/p332-base-edc8f2c
LEANIN_IOWAKE_WATCHDOG=20 nix develop -c bash tests/iowake-multicarrier-contract.sh IW3
# exit 124: WATCHDOG EXPIRED: IW3: the subject did not finish within 20s; no record line
```

At that base, each revised IW3 submit round queues native work without waking worker 0, so the controller's
`waitUnparkAbove` for `waitReadySubmitUnparkDelta` never observes an unpark and the invocation remains
unbounded; the watchdog only bounds that hang.

## Scenario records

### IW1 — cross-carrier waitReady/read/close with owner parked; owner-pinned control

- **Actor:** a standalone public-API Lean caller under `Runtime.runCarriers e 2`, with an off-carrier controller
  and a Python peer holding two socketpair child ends (`controlFd`, `targetFd`) that pre-write fixed payloads.
- **Boundary:** public `IoSource.adopt`, `IoSource.waitReady`, `IoSource.read`, `IoSource.close`,
  `Runtime.runCarriers`, `Runtime.Spawn.spawnOn` and `Sched.Executor.carrierSnapshots`.
- **Given:** one fresh two-worker executor; peer pre-writes `iw1-ctl` and `iw1-tgt`; worker 0 owns both source
  loops.
- **When:** the control root on worker 0 records its thread id and runs owner-pinned `waitReady true false`,
  `read 16` and `close`; the registration root on worker 0 adopts `targetFd`; the target root on worker 1
  records its thread id, spins on the release flag, then runs `waitReady true false`, `read 16` and `close`; the
  controller waits for worker 0 parked with empty queue and pinned lane, records the park/unpark/pinned readings,
  releases worker 1, waits for target completion, and resolves the done gate; the peer reports its payloads and
  EOFs.
- **Then fields:** `ownerTid, controlSubmitTid, controlReadyOutcome, controlReadyReadable, controlReadOutcome,
  controlReadHex, controlReadLen, controlCloseOutcome, ownerParkBefore, ownerUnparkBefore, ownerPinnedBefore,
  targetSubmitTid, targetReadyOutcome, targetReadyReadable, targetReadyWritable, targetReadOutcome,
  targetReadHex, targetReadLen, targetCloseOutcome, done`.
- **Peer fields:** `controlFd, targetFd, controlSentHex, controlSentLen, targetSentHex, targetSentLen,
  controlEof, targetEof, done`.
- **Relations:** `controlSubmitTid == ownerTid`; control ready/read/close outcomes are `ok`, ready readable is
  `yes`, and control read hex/len equal the peer's control sent hex/len; `ownerParkBefore > ownerUnparkBefore`
  and `ownerPinnedBefore == 0`; `targetSubmitTid != ownerTid`; target ready is `ok`, readable `yes`, writable
  `no`, target read hex/len equal the peer's target sent hex/len, and both closes are `ok`; both peer EOFs are
  `yes`.
- **Reachability:** `boundary-hang`; the base observation is the shared unbounded hang written above, with no
  `record:iowakemulti|case=IW1` record and bounded invocation only.
- **Limits:** the owner-pinned control proves the same detector accepts a same-owner submission in the same
  invocation; the park/unpark sample is taken after the target root is already spinning on the release flag. The
  watchdog bounds a hang and never acts as a Then assertion.

### IW2 — cross-carrier write/close with owner parked; owner-pinned write/close control

- **Actor:** a standalone public-API Lean caller under `Runtime.runCarriers e 2`, with an off-carrier controller
  and a Python peer holding two socketpair child ends (`controlFd`, `targetFd`).
- **Boundary:** public `IoSource.adopt`, `IoSource.write`, `IoSource.close`, `Runtime.runCarriers`,
  `Runtime.Spawn.spawnOn` and `Sched.Executor.carrierSnapshots`.
- **Given:** one fresh two-worker executor; worker 0 owns both source loops; worker 0's control and target
  descriptors are passed from the peer.
- **When:** the control root on worker 0 records its thread id and writes `iw2-ctl`, then closes; the
  registration root on worker 0 adopts `targetFd`; the target root on worker 1 records its thread id, spins on
  the release flag, writes `iw2-tgt`, then closes; the controller waits for worker 0 parked with empty queue and
  pinned lane, records the readings, releases worker 1, waits for target completion, and resolves the done gate;
  the peer drains both streams and EOFs.
- **Then fields:** `ownerTid, controlSubmitTid, controlWriteOutcome, controlWriteAccepted, controlWriteHex,
  controlWriteLen, controlCloseOutcome, ownerParkBefore, ownerUnparkBefore, ownerPinnedBefore, targetSubmitTid,
  targetWriteOutcome, targetWriteAccepted, targetWriteHex, targetWriteLen, targetCloseOutcome, done`.
- **Peer fields:** `controlFd, targetFd, controlRecvHex, controlRecvLen, targetRecvHex, targetRecvLen,
  controlEof, targetEof, done`.
- **Relations:** `controlSubmitTid == ownerTid`; control write outcome is `ok`, accepted count equals
  `controlWriteLen`, and peer received hex/len equal the caller's control write hex/len;
  `ownerParkBefore > ownerUnparkBefore` and `ownerPinnedBefore == 0`; `targetSubmitTid != ownerTid`; target write
  outcome is `ok`, accepted count equals `targetWriteLen`, and peer received hex/len equal the caller's target
  write hex/len; both closes are `ok` and both peer EOFs are `yes`.
- **Reachability:** `boundary-hang`; the base observation is the shared unbounded hang written above, with no
  `record:iowakemulti|case=IW2` record and bounded invocation only.
- **Limits:** the owner-pinned control proves the same detector accepts a same-owner write/close in the same
  invocation; no elapsed-time or throughput claim is made.

### IW3 — cross-carrier CPS withdrawal/cancel submissions and returned actions

- **Actor:** a standalone public-API Lean caller under `Runtime.runCarriers e 2`, with an off-carrier controller
  and a Python peer holding one socketpair child end (`targetFd`) and one full-pipe write descriptor, waiting for
  the caller's marker before writing `iw3-payload`.
- **Boundary:** public `IoSource.adopt`, `IoSource.waitReadyWithdrawable`, `IoSource.readWithdrawable`,
  `IoSource.writeWithdrawable`, the returned withdrawal actions, `IoSource.read`, `IoSource.close`,
  `Runtime.runCarriers`, `Runtime.Spawn.spawnOn` and `Sched.Executor.carrierSnapshots`.
- **Given:** one fresh two-worker executor; worker 0 owns the socketpair source and the full-pipe source loops;
  the peer is waiting for marker `iw3_withdrawn` and leaves the pipe read end open, full and undrained until
  cleanup.
- **When:** the registration root on worker 0 adopts `targetFd` (the socketpair) and the passed pipe write end;
  the target root on worker 1 records its thread id, sets `bReady`, and spins on fixture atomic gate flags only
  (no executor push or wake). The controller waits for `registered`, `bReady`, and worker 0 parked with
  `parkCount > unparkCount`, `queueDepth == 0` and `pinnedDepth == 0`, records `ownerParkBefore`,
  `ownerUnparkBefore` and `ownerPinnedBefore`, and takes the worker 0 unpark baseline. It then runs three
  submit-isolation rounds:
  1. **wait round:** controller reads round baseline `u0` from worker 0's `carrierSnapshots` row while parked;
     controller releases worker 1 to call `waitReadyWithdrawable true false` only (no cancel yet); worker 1
     stores the returned action, sets an `armed` acknowledgement, and spins on a cancel gate; controller waits
     until worker 0's `unparkCount > u0` (the submit-wake proof; it hangs if the submit wake is absent), records
     `waitReadySubmitUnparkDelta = unparkCount - u0`, and releases the cancel gate; worker 1 invokes the returned
     withdrawal action, acknowledges cancellation, and waits for the next-round gate; controller waits until
     worker 0 is parked again before the next round.
  2. **read round:** the same sequence over a fresh baseline for `readWithdrawable 16` on the empty socketpair,
     recording `readSubmitUnparkDelta` and then invoking its withdrawal action.
  3. **write round:** the same sequence over a fresh baseline for `writeWithdrawable` with `iw3-pipe` on the
     full pipe, recording `writeSubmitUnparkDelta` and then invoking its withdrawal action.

  After all three rounds worker 1 writes marker `iw3_withdrawn`, submits a fresh `IoSource.read s 16`, the peer
  writes `iw3-payload` on the marker, worker 1 awaits the read, closes both sources, reads all three callback
  resume counters after close, and sets `targetDone`; the controller resolves the done gate after `targetDone`.
- **Then fields:** `ownerTid, ownerParkBefore, ownerUnparkBefore, ownerPinnedBefore, targetSubmitTid,
  waitReadySubmitUnparkDelta, readSubmitUnparkDelta, writeSubmitUnparkDelta, waitReadyResumeCount,
  readResumeCount, writeResumeCount, readOutcome, readHex, readLen, closeOutcome, done`.
- **Peer fields:** `targetFd, sentHex, sentLen, done`.
- **Relations:** `ownerParkBefore > ownerUnparkBefore` and `ownerPinnedBefore == 0`; `targetSubmitTid !=
  ownerTid`; each of `waitReadySubmitUnparkDelta`, `readSubmitUnparkDelta` and `writeSubmitUnparkDelta` is
  greater than `0`; all three withdrawn resume counts are `0`; the fresh read outcome is `ok`, read hex/len
  equal the peer's sent hex/len, and close outcome is `ok`.
- **Reachability:** `boundary-hang`; at the base revision a missing submit wake makes the controller's
  unpark-delta wait unbounded, so bounded invocation exits `124` with no `record:iowakemulti|case=IW3` record and
  no staged cut.
- **Limits:** the three withdrawable submit forms are armed one at a time on worker 1 while owner worker 0 is
  parked, each with its own baseline and observed `unparkCount` delta; each returned action is then invoked
  before worker 1 proceeds. The cancel wake sites have no deterministic parked-owner behavioral boundary: a
  pending withdrawable registers a table `Parked` entry, `TableRef.isBusy` keeps `CarrierLoop.driveOnce`
  returning active so worker 0 stays in its bounded-poll drive loop rather than parking on the executor condition
  variable, and withdrawal removes the entry and queues the native cancel synchronously with no schedulable park
  point. The empty socketpair keeps waitReady and read pending until withdrawal, and the full pipe keeps the
  non-empty write pending until its withdrawal action, so zero resume counts are deterministic. The fresh read
  and close are the public operations that drive the owner loop once released; the pipe read end is closed by
  the peer at process cleanup.

### IW4 — documentation, awaitability-row and structural source-coverage preservation pin (focused alternative)

- **Reachability:** `focused alternative`.
- **Base observation:** the named documentation files and the 11 existing `LeanIn.Runtime.Io.IoSource.*`
  awaitability rows exist at `edc8f2c8742eb2cd8407fa52fc71635368fc021c`; there is no pre-fix behavioral boundary
  for a documentation or row-preservation claim, nor for the structural source-coverage pin, so the focused
  check is the pure-text pin with same-run mutant controls. The cancel wake sites have no deterministic
  parked-owner behavioral boundary (the table-busy/non-behavioral cancel limit in IW3 Limits), so IW4 focuses on
  structural call-site coverage to catch reversion while IW3 behaviorally covers the three submit sites; this is
  not a behavioral proof of the cancel race.
- **Actor:** the fixture as reader over the checked-in documentation files and `LeanIn/Runtime/Io.lean`.
- **Boundary:** the documentation text in `docs/design/06-io-and-timers.md`, `docs/decisions.md`,
  `docs/interface.md`, `AGENTS.md` and `README.md`, the 11 `LeanIn.Runtime.Io.IoSource.*` awaitability rows in
  `docs/interface.md`, and the structural `wakeSourceOwnerIfForeign` call sites in `LeanIn/Runtime/Io.lean`; not
  runtime behavior.
- **When:** the exact-literal detector checks the statements below; the row detector requires exactly 11 rows
  beginning ``| `LeanIn.Runtime.Io.IoSource.`` with the exact name/class/route rows below; temporary mutant
  copies change each required literal and change, remove and append a row; the structural source detector checks
  that `LeanIn/Runtime/Io.lean` defines `wakeSourceOwnerIfForeign`, that `IoSource.waitReady`, `read`, `write`
  and `close` each contain at least one `wakeSourceOwnerIfForeign` call line, and that
  `waitReadyWithdrawable`, `readWithdrawable` and `writeWithdrawable` each contain at least two call lines
  (submit and returned cancel action); temporary mutant source copies remove one call line from each covered
  function, including each of the three cancel call lines, and remove the helper definition; every mutant must
  be rejected and every affirmative synthetic source accepted.
- **Then:** every required literal is present in its named file; exactly the 11 listed rows are present with
  unchanged classes and routes and no extra IoSource row; the structural source coverage holds; all mutant
  copies are rejected; all detector self-controls hold (a false self-control is setup status `2`).
- **Documentation statements pinned by IW4 (each must appear as an exact single-line literal):**

`docs/design/06-io-and-timers.md`:

```
A source operation submitted from a carrier other than the owning loop's carrier wakes the owning carrier loop through the targeted owner wake — the native wheel wake plus the installed executor owner wake — so an owner parked on the executor condition variable applies the submission; this covers waitReady, read, write, close and CPS withdrawal/cancel submissions, while a same-owner submission adds no extra owner wake.
```

`docs/decisions.md` (a standalone paragraph placed after the generic pollable descriptor source #308 additive
note and before the source-slot capacity #308 note, after the D42 heading and before the closing “D42 is this
register's last entry” sentence; no new decision heading and no change to D42 last-entry text):

```
Cross-carrier source submissions and CPS withdrawal/cancel submissions wake the owning carrier loop through the targeted owner wake (native wheel wake plus installed executor owner wake), while same-owner submissions add no extra wake; no public API or awaitability row changes.
```

`docs/interface.md` (IoSource prose, not the awaitability or refusal tables):

```
A source operation submitted from a foreign carrier wakes the owning carrier loop through the targeted owner wake, so an owner parked on the executor condition variable applies the submission; same-owner submissions add no extra wake.
```

`AGENTS.md` (test-decision bullet):

```
tests/iowake-multicarrier-contract.md
tests/iowake-multicarrier-contract.sh
tests/iowake-multicarrier-contract.lean
nix develop -c bash tests/iowake-multicarrier-contract.sh IW1` (also `IW2`, `IW3`, `IW4`, `PARSER`)
local socketpair peer/marker synchronization
no live clock/network/model is reached
the watchdog only bounds a hang
```

`README.md` (contract row/command line and cross-carrier semantics):

```
tests/iowake-multicarrier-contract.md
nix develop -c bash tests/iowake-multicarrier-contract.sh IW1
cross-carrier IoSource submissions and CPS withdrawal/cancel submissions wake the owning carrier loop through the targeted owner wake; same-owner submissions add no extra wake
```

- **Awaitability rows retained exactly (11):**

```
| `LeanIn.Runtime.Io.IoSource.adopt` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.close` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.read` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.register` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.waitReady` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.write` | machine-op | await via Machine.awaitOp push; monadic via Task.Async.await. |
| `LeanIn.Runtime.Io.IoSource.readWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |
| `LeanIn.Runtime.Io.IoSource.waitReadyWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |
| `LeanIn.Runtime.Io.IoSource.writeWithdrawable` | cps-only | completion-callback form; not classifier-recognized — bridge it yourself. |
| `LeanIn.Runtime.Io.IoSource.isClosed` | io | synchronous IO action; not machine-awaitable. |
| `LeanIn.Runtime.Io.IoSource.rawFd?` | io | synchronous IO action; not machine-awaitable. |
```

- **Mutant controls:** a synthetic affirmative file carrying every required literal and all 11 rows is accepted;
  replacing any required literal is rejected; changing a row class, removing a row, and appending an extra row
  are rejected. A synthetic affirmative source carrying the helper and every required call line is accepted;
  deleting the helper definition or any one call line from each covered function, including each of the three
  cancel call lines, is rejected. When the checked-in files carry the literals and the source call sites, copies
  of those actual files with one literal, one row or one call line changed or removed are also rejected by the
  same detectors. A false self-control is setup status `2`.
- **Focused command:** `nix develop -c bash tests/iowake-multicarrier-contract.sh IW4`
- **Limits:** pure text only; no Lean build, Python peer, socket, network, model or clock is reached. The
  documentation detector matches exact literals on single lines rather than paraphrases, the mutant controls are
  synthetic copies rather than subject records, and the structural source-coverage pin catches call-site
  reversion only: under the table-busy/non-behavioral cancel limit the cancel wake sites have no deterministic
  parked-owner behavioral boundary, so this pin does not claim behavioral proof of the cancel race; IW3
  behaviorally covers the three submit sites.
