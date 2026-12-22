# Stream-job ownership contract

Behaviour contract for exact per-worker ownership bindings, owner-lane sessions and chosen-worker stream-job
placement (`P305`, base `edc92e5d20eb927b45a1247c6b07ac4ce715be4e`). The scenario and fixture files are:

- `tests/stream-job-ownership-contract.sh` — selector, record parser, build/link harness for SJ1–SJ5, the
  pure-text SJ6 detector, and exit-status classification.
- `tests/stream-job-ownership-contract.lean` — standalone public-API-only Lean caller compiled from stdin by
  the fixture; one invocation prints exactly one `sjo<N>|key=value|...` record line.
- this file — the acceptance requirements, reachability/base observations and limits.

Setup once in a clean checkout, then select one scenario:

```bash
nix develop -c lake build controls
nix develop -c bash tests/stream-job-ownership-contract.sh SJ1
nix develop -c bash tests/stream-job-ownership-contract.sh SJ2
nix develop -c bash tests/stream-job-ownership-contract.sh SJ3
nix develop -c bash tests/stream-job-ownership-contract.sh SJ4
nix develop -c bash tests/stream-job-ownership-contract.sh SJ5
nix develop -c bash tests/stream-job-ownership-contract.sh SJ6
```

Exit status is `0` when the selected scenario's record, Then assertions and same-run controls hold; `1` when the
scenario's own Then fails (including a record-shape or field-value mismatch); `2` for a setup error (unknown
selector, missing `.lake`/build, compile/link/run failure, bounded watchdog expiry, missing or malformed
record, or a failed affirmative/detector self-control). A watchdog expiry is always a setup error, never an
outcome.

## Public boundary and record grammar

No private field, token, state cell, queue or lock internals are read. Observations are typed public results,
public `worker`/`ownsCurrent`, `Runtime.Carriers.loopObservations`, `Task.Async.currentOwnerLane?`, `IO.getTID`,
public `StreamMailbox.Ticket.value?`/`await` outcomes, and fixture-owned mutex/condvar/`Task.Join` gates and
counters. Worker tids are bound to `Carriers.loopObservations` rows by `workerIndex`, never by list position or
a retyped literal.

A record is one line `sjo<N>|key=value|...` with the exact field order below; `|` never appears inside a
value, every value is non-empty, bools are `yes`/`no`, decimal counts are decimal digits, `none` is a sentinel
only for a step that did not run, outcomes are `ok` (Unit), `ok:<value>`, `err:<constructor>:<one-line text>`,
placement refusals are `err:invalidWorker`/`err:foreignWorker`/`err:stoppedLane`, and submission results are
`submitted`/`full`/`closed`. Each scenario is one invocation and one record line; malformed, missing or repeated
records are exit `2`.

## Scenarios

### SJ1 — exact worker binding, current-carrier binding, placement and refusals

Actor: an off-lane caller and runtime steps on workers 0, 1 and 2 of a fresh three-worker executor, plus a
separate executor for the wrong-executor control and a fresh executor for the stopped phase.

Boundary: `Runtime.WorkerBinding.forWorker`, `.current`, `.worker`, `.ownsCurrent`, `.requireCurrent`, `.run`;
`Runtime.Spawn.spawnOn`, `Runtime.Carriers.loopObservations`, `Task.Async.currentOwnerLane?`, `Task.Ctx.unbound`,
`IO.getTID`, `WorkerPlacementRefusal`.

When: bind worker 1 explicitly and run a body through `b1.run`; the body records its lane/tid, awaits a fixture
`Task.Join` gate resolved from a worker-2 step via the body's captured route, records its continuation
lane/tid, and returns `sjo1-body`. From worker-1/worker-2 `Spawn.spawnOn` steps call `WorkerBinding.current e`,
`b1.requireCurrent`, `b1.ownsCurrent`; call `current e` from another executor's lane and from a `Ctx.unbound`
synthetic context; bind out-of-range workers 3 and 99; on `eStop`, start carriers, stop the executor, call
`forWorker`/`run` and an in-flight `current` step released after stop.

Then (exact fields in order):

`sjo1|forW1=ok|worker1=1|forW3=err:invalidWorker|forW99=err:invalidWorker|run=ok:sjo1-body|runWorker=1|runTokenSame=yes|runTid=<tid-w1>|runContWorker=1|runTokenSameCont=yes|runContTid=<tid-w1>|runBodyRuns=1|runWorker0Runs=0|spawnOnControl=ok|spawnOnControlWorker=1|spawnOnControlTokenSame=yes|spawnOnControlTid=<tid-w1>|currentAt1=ok:1|currentAt2=ok:2|currentAt2TokenSame=yes|currentAt2Tid=<tid-w2>|currentWrongExec=err:foreignWorker|currentUnbound=err:foreignWorker|requireCurrentAt1=ok|requireCurrentAt2=err:foreignWorker|ownsCurrentAt1=yes|ownsCurrentAt2=no|postStopForW=err:stoppedLane|postStopRun=err:stoppedLane|postStopRunBodyRuns=0|postStopCurrent=err:stoppedLane|error=<none|text>`

Affirmative/detector controls: the same-run `Spawn.spawnOn e 1` body runs on worker 1's observed tid/token;
worker-2 `current` and the wrong-executor/unbound controls prove identity checking is not satisfied by a
same-index foreign or synthetic lane; the fixture asserts the observed tids by worker index and rejects
record near-misses (missing, duplicate, extra, empty or changed field values).

Focused command: `nix develop -c bash tests/stream-job-ownership-contract.sh SJ1`.

### SJ2 — owner session affinity, wrong-lane refusal, close admission and stop no-loss

Actor: worker-2 steps on a separate executor (foreign to the session's executor), steps on the session's
worker-1 lane, and a separate fresh executor for the stop phase.

Boundary: `Runtime.OwnerSession.new`, `.step`, `.stepOnOwner`, `.worker`, `.close`, `.isClosed?`;
`Runtime.WorkerBinding.forWorker`, `Runtime.Spawn.spawnOn`, `Runtime.Carriers.loopObservations`,
`Sched.Executor.stop`, `Task.Async.currentOwnerLane?`, `IO.getTID`.

When: open a session on binding worker 1 with initial state 0; from a worker-2 step call `stepOnOwner` with a
counting closure (must refuse `.foreignWorker` and leave state untouched, observed by a read-only step), then
`step` to increment state 0→1 and record the closure lane/token/tid and returned value. Submit a gated
accepted step from worker 2 that increments 1→2, close admission, read `isClosed?`, call `step` after close
with a counting closure, release the gate, and observe the accepted step complete with `ok:2`. On the fresh
stop executor submit a gated step that yields on a fixture gate; call `Sched.Executor.stop`, observe the
settlement `.stoppedLane` while the gate is held, release the gate (the already-started closure returns once,
its state update is not committed and does not settle again), call `step` after stop, read `isClosed?`, and
join the carriers.

Then (exact fields in order):

`sjo2|new=ok|worker=1|wrongLane=err:foreignWorker|wrongRuns=0|stateAfterWrong=0|stepFrom2=ok:1|step1Worker=1|step1TokenSame=yes|step1Tid=<tid-w1>|step1Runs=1|stateAfterStep1=1|acceptedStart=yes|closeClosed=yes|postClose=err:stoppedLane|postCloseRuns=0|acceptedAfterRelease=ok:2|acceptedRuns=1|acceptedWorker=1|acceptedTokenSame=yes|acceptedTid=<tid-w1>|stateAfterClose=2|stopAcceptedStart=yes|stopOutcome=err:stoppedLane|stopDeliveries=1|stopPostRelease=err:stoppedLane|stopDeliveriesAfterRelease=1|stopRunsAfterRelease=1|stopStateAfter=0|stopNew=err:stoppedLane|stopNewRuns=0|stopIsClosed=yes|controlSpawnOn=ok|controlSpawnOnWorker=1|controlSpawnOnTokenSame=yes|error=<none|text>`

Affirmative/detector controls: the same-run `Spawn.spawnOn e 1` control proves the owner/worker/token
detector; closure-run counts and returned state prove wrong-lane and post-close closures ran zero times; the
stop delivery count proves no duplicate settlement; the fixture binds tid fields to the loop observation rows
and rejects record near-misses.

Focused command: `nix develop -c bash tests/stream-job-ownership-contract.sh SJ2`.

### SJ3 — chosen-worker stream-job placement and StreamMailbox semantics

Actor: a worker-2 step submitting jobs to a `StreamJobOwner` whose owner loop is bound to worker 1 on a fresh
three-worker executor, plus a worker-0 `Spawn.spawnOn` control.

Boundary: `Runtime.StreamJobOwner.start`, `.submit`, `.trySubmit`, `.awaitDone`, `.close`, `.worker`;
`Runtime.StreamMailbox.Ticket.await`/`value?`, `StreamMailbox.SubmitResult`, `WorkerBinding.forWorker`,
`Spawn.spawnOn`, `Carriers.loopObservations`, fixture gates.

When: enqueue a `Spawn.spawnOn e 1` blocker that signals `blockerStarted` and waits on the fixture blocking
gate `laneGate`; once it starts, start a capacity-1 `StreamJobOwner` on binding worker 1 with a handler
deriving `sjo3-<payload>` and recording each job's worker/token/tid (the owner loop is admitted behind the
blocker). From a worker-2 step call `trySubmit "gate"` (`.submitted`) and, while the blocker gate is still
held, `trySubmit "full"` (`.full`, because the ring's single slot still holds the untaken gate job); record
`blockerHeld=yes`, release `laneGate` and record `blockerReleased=yes`. Wait for the handler start, await the
first ticket; call `submit "next"` from a worker-2 step, await its ticket; call `close` and `awaitDone`; run
the worker-0 control.

Then (exact fields in order):

`sjo3|forW1=ok|start=ok|ownerWorker=1|blockerStarted=yes|blockerHeld=yes|submitStepWorker=2|acceptedSubmit=submitted|fullTry=full|blockerReleased=yes|gateStarted=yes|gateTicket=ok:sjo3-gate|gateWorker=1|gateTokenSame=yes|gateTid=<tid-w1>|secondSubmit=submitted|secondTicket=ok:sjo3-next|secondWorker=1|secondTokenSame=yes|secondTid=<tid-w1>|jobRuns=2|worker0JobRuns=0|worker1JobRuns=2|worker2JobRuns=0|awaitDoneAfterClose=ok|controlSpawnOn=ok|controlWorker=0|controlTokenSame=yes|error=<none|text>`

Affirmative/detector controls: the `Spawn.spawnOn e 1` blocker signals from worker 1's firing body and holds
that home lane while `trySubmit "gate"` and `trySubmit "full"` return, so `fullTry=full` is observed
deterministically before the owner loop takes the queued job (not a claim that an in-flight job occupies a ring
slot); `Spawn.spawnOn e 0` proves worker-0 execution is observable while jobs from a worker-2 submitter
execute on worker 1; ticket results are derived from distinct payloads; `jobRuns=2` proves both accepted jobs
ran once; the fixture binds tid fields and rejects record near-misses.

Focused command: `nix develop -c bash tests/stream-job-ownership-contract.sh SJ3`.

### SJ4 — stream-job graceful close, cancel and executor-stop no-loss/first-wins

Actor: an off-lane caller and handler gates on fresh executors for independent close, cancel and stop phases,
each with a capacity-4 `StreamJobOwner` bound to worker 1.

Boundary: `Runtime.StreamJobOwner.start`, `.submit`, `.trySubmit`, `.close`, `.cancel`, `.awaitDone`,
`StreamMailbox.Ticket.await`/`value?`, `StreamMailbox.closedError`, `Sched.Executor.stop`, `Carriers.stop`/
`join`, and the public `Runtime.workerBindingStoppedMessage`.

When: in the close phase submit two jobs, close, call `trySubmit`/`submit` after close, release the gate,
await both tickets and `awaitDone`, close again; in the cancel phase submit two jobs, wait for the first
handler start, cancel twice, read both tickets while the gate is held, release the gate, read both tickets
again, await `awaitDone`, then call `trySubmit`/`submit`; in the stop phase complete a separate pre-stop
control job before stop, submit two gated jobs, stop the executor, read both ticket settlements while the gate
is held, release the gate, read both tickets again and `awaitDone`, then call `trySubmit`/`submit`. The stop
tickets must carry exactly `.userError` with the exact public `workerBindingStoppedMessage` text
`WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop` (both tickets); the cancel tickets exactly `StreamMailbox.closedError`.

Then (exact fields in order):

`sjo4|closeSubmit=submitted,submitted|closeTryAfter=closed|closeSubmitAfter=closed|closeTickets=ok:sjo4-close-1,ok:sjo4-close-2|closeDone=ok|closeJobRuns=2|closeDeliveries=1,1|closeOnce=yes|cancelSubmit=submitted,submitted|cancelStarted=yes|cancelTickets=<closedError pair>|cancelAgain=ok|cancelPostReleaseTickets=<closedError pair>|cancelDeliveriesAfterRelease=1,1|cancelDone=ok|cancelTryAfter=closed|cancelSubmitAfter=closed|stopSubmit=submitted,submitted|stopStarted=yes|stopTickets=err:userError:WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop,err:userError:WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop|stopPostReleaseTickets=err:userError:WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop,err:userError:WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop|stopDeliveriesAfterRelease=1,1|stopDone=ok|stopTryAfter=closed|stopSubmitAfter=closed|controlPreStop=ok:sjo4-pre|controlPreStopDone=ok|error=<none|text>`

where `<closedError pair>` is
`err:userError:StreamMailbox: the mailbox closed before the job completed,err:userError:StreamMailbox: the mailbox closed before the job completed`,
and the stopped message pair is
`err:userError:WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop,err:userError:WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop` (exact `userError` kind and text on both tickets).

Affirmative/detector controls: the pre-stop control job proves ticket delivery and handler result on the same
owner; accepted close-phase jobs complete while post-close admission is refused; cancel/stop settle each
ticket first-wins with the exact public error text and do not change after gate release; each delivery count is the observed count of the
per-ticket counted waiter completion callback registered before the phase action/settlement (the fixture
asserts `1,1`); the fixture rejects record near-misses.

Focused command: `nix develop -c bash tests/stream-job-ownership-contract.sh SJ4`.

### SJ5 — carrier-group/Pinned handler composition with current binding, session and chosen job owner

Actor: a LeanIn application serving one connection through public `Runtime.serveGroupCarriers` (`p = 2`,
`count? = some 1`, `forceHandoff = true`) with a `PinnedConn → Pinned Unit` handler on a fresh two-worker
executor, and the fixture's deterministic loopback client on `127.0.0.1`.

Boundary: `Runtime.serveGroupCarriers`, `Runtime.WorkerBinding.current`/`.ownsCurrent`/`.worker`,
`Runtime.OwnerSession.new`/`.step`, `Runtime.StreamJobOwner.start`/`.submit`/`.awaitDone`/`.close`/`.worker`,
`Runtime.Spawn.spawnOn`, `Carriers.loopObservations`, `Task.Async.currentOwnerLane?`, `IO.getTID`, loopback
request/response bytes.

When: the handler reads one request line, runs on its accepting owner lane, binds `WorkerBinding.current e`,
opens an `OwnerSession` with initial state 0 and runs one stateful step returning `sjo5-session`, starts a
`StreamJobOwner` on explicit worker 1, submits one job and awaits its ticket, closes and drains it, and replies
`sjo5-reply:<w>` where `<w>` is the observed handler lane; the client reads the reply and EOF; the fixture
awaits group completion.

Then (exact fields in order):

`sjo5|handlerLane=<w>|binding=ok|bindingWorker=<w>|bindingTokenSame=yes|bindingOwns=yes|session=ok|sessionWorker=<w>|sessionStep=ok:sjo5-session|sessionStepWorker=<w>|sessionStepTokenSame=yes|jobWorker=1|job=ok:sjo5-job|jobExecWorker=1|jobExecTokenSame=yes|jobExecTid=<tid-w1>|jobExecWorker0Runs=0|jobExecWorker1Runs=1|handlerTotalRuns=1|handlerWorker0Runs=<0|1>|handlerWorker1Runs=<0|1>|groupOutcome=ok|reply=ok:sjo5-reply:<w>|controlSpawnOn=ok|controlWorker=0|controlTokenSame=yes|error=<none|text>`

Exact assertions/controls: `bindingWorker == handlerLane`, `sessionWorker == handlerLane`,
`sessionStepWorker == handlerLane`, `jobExecWorker == 1 != 0`, job tid equals the worker-1
`loopObservations` row, handler runs exactly once with lane run counts summing to 1, group returns `.ok ()`,
and the client's exact bytes equal `sjo5-reply:<w>\n` followed by EOF; the same-run `Spawn.spawnOn e 0` control
on a fresh executor proves worker-0 observation; the fixture rejects record near-misses.

Focused command: `nix develop -c bash tests/stream-job-ownership-contract.sh SJ5`.

### SJ6 — final documentation, awaitability/refusal and pin consistency static check

Actor: the CLI running the fixture's pure-text static mode `SJ6` from the repository root, without a Lean
build or run.

Boundary: text detectors over owned docs `docs/interface.md`, `docs/async-guide.md`,
`docs/design/04-pinning.md`, `docs/design/06-io-and-timers.md`, `docs/design/13-runtime-contract.md`,
`docs/decisions.md`, `AGENTS.md`, `README.md`; the owned contract files; and owned pin fixtures
`tests/compiled-item-guard-contract.{md,sh}`, `tests/direct-machine-fast-path-contract.{md,sh}`,
`tests/machine-direct-connection-contract.{md,sh}`, `tests/dogfood-census-contract.{md,sh}`,
`tests/lock-executor-hotpath-contract.{md,sh}` as text consistency sources. No Lean build, clock, network or
model is used.

When/Then: extract the `### Awaitability table` region exactly as CIG4/DM6/MD7 do; require one row each with
the exact class for the 16 new public effect verbs (`WorkerBinding.forWorker` task-op;
`WorkerBinding.current`/`ownsCurrent`/`requireCurrent` machine-op; `WorkerBinding.run` task-op;
`OwnerSession.new` io; `OwnerSession.step`/`stepOnOwner` task-op; `OwnerSession.close`/`isClosed?` io;
`StreamJobOwner.start` io; `StreamJobOwner.submit` machine-op; `StreamJobOwner.trySubmit` io;
`StreamJobOwner.awaitDone` task-op; `StreamJobOwner.close`/`cancel` io), and require the pure `worker` accessors to
have no row; require 10 class headings, 21 machine-direct rows, the 82-row refusal table with sha256
`1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719`, and that the measured awaitability region
count/hash agree with the owned CIG4/DM6/MD7 pin scripts. Require the documented narrative anchors (exact
worker/no modulo, registered-lane `current`, typed refusals, `OwnerSession` affinity/wrong-lane/close-only/stop
no-loss, `StreamJobOwner` chosen-worker home-lane placement, close/cancel/stop first-wins/no-loss, no proxy
route, no throughput/timing guarantee, plus design/decisions/README/AGENTS entries). Same-run affirmative
controls require existing `LeanIn.Runtime.Spawn.spawnOn` task-op and an existing `MT01` refusal row to be found
by the same detectors; detector self-controls require a temporary canonical table to pass and missing-row and
class-change mutants to fail; selector control requires `UNKNOWN` refused with exit `2` while exposing
SJ1–SJ6.

Record:

`sjo6|status=ok|newRows=16|awaitabilityRows=<measured>|awaitabilitySha=<measured hex>|refusalRows=82|refusalSha=1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719|classHeadings=10|machineDirectRows=21|pinsAgree=yes|selectorRefusal=yes|error=<none|text>`

Focused command: `nix develop -c bash tests/stream-job-ownership-contract.sh SJ6`.

## Reachability and base observation

Base revision: `edc92e5d20eb927b45a1247c6b07ac4ce715be4e` (the pre-P305 base).

SJ1–SJ5 are recorded as `new surface`: the intended external boundary is the new public API itself
(`WorkerBinding`, `OwnerSession`, `StreamJobOwner`) with no equivalent combined boundary under any name at the
base. The base observation was made on an isolated `git archive edc92e5d20eb927b45a1247c6b07ac4ce715be4e`
tree outside the repository; no cut was staged and no watchdog timeout was substituted for a red.

Base observation commands and observed results:

- Isolated archive: `git archive edc92e5d20eb927b45a1247c6b07ac4ce715be4e | tar -x -C <isolated-base-archive>`
  outside the repository, then `nix develop -c lake build controls` in that archive (exit 0).
- **Absence evidence (role 1), compile detector:** a `#check` probe over the 23 new public type/operation/
  message names exits `1` with `error(lean.unknownIdentifier): Unknown identifier` for every name
  (`LeanIn.Runtime.WorkerBinding`, `.forWorker`, `.current`, `.ownsCurrent`, `.requireCurrent`, `.run`,
  `LeanIn.Runtime.OwnerSession`, `.new`, `.step`, `.stepOnOwner`, `.close`, `.isClosed?`,
  `LeanIn.Runtime.StreamJobOwner`, `.start`, `.submit`, `.trySubmit`, `.awaitDone`, `.close`, `.cancel`, and
  the four public diagnostic message constants).
- **Absence evidence (role 1), source search detector:** the same isolated base `LeanIn/` fixed-string
  search returns zero hits for each of `WorkerBinding`, `OwnerSession`, `StreamJobOwner`,
  `workerBindingStoppedMessage`, `workerBindingForeignLaneMessage`, `ownerSessionClosedMessage`,
  `streamJobOwnerClosedMessage`.
- **Detector-validity control (role 2, separate on the same detectors):** the same compile detector accepts
  `LeanIn.Runtime.Spawn.spawnOn`, `LeanIn.Runtime.StreamMailbox.submit`, `Carriers.loopObservations`,
  `WorkerPlacementRefusal`, `StreamMailbox.trySubmit`, `SharedWake.new`, `Pinned.attachLane`,
  `ParkedLane.attach` and `serveGroupCarriers` (exit 0); the same source-search detector finds `Spawn.spawnOn`,
  `Carriers.loopObservations`, `WorkerPlacementRefusal`, `def attachOwner`, `def awaitOwner`, `def submit` and
  `def attachLane` non-empty; a compiled base probe linked from the base tree runs existing
  `StreamMailbox.trySubmit` and `Spawn.spawnOn` green (exit 0,
  `base-control-probe|streamMailboxTrySubmit=ok|spawnOn=ok`).
- **Equivalent-exposure check:** source search and inspection show existing public names
  `SharedWake.new`/`attach`, `Spawn.spawnOn`, `Pinned.startOn`/`Pinned.attachLane`, `ParkedLane.attach`,
  `StreamMailbox.attachOwner`/`awaitOwner` (defined inside the `StreamMailbox` namespace) and
  `serveGroupCarriers`; none exposes an opaque exact-worker binding with `.current`/`.requireCurrent`/`.run`, an
  owner-lane session with wrong-lane/closed typed step refusal, or a chosen-worker `StreamJobOwner` with
  bound-loop placement and `awaitDone`. The pieces can be composed manually by an application, but no combined
  boundary exists under another name. No cut was staged and no watchdog timeout was used as a red.
- The capacity-1 `trySubmit "full"` probe in SJ3 is expected only while the queued "gate" job still occupies
  the ring slot. `StreamMailbox.takeBatch` moves a taken job to the in-flight handler and frees the ring slot;
  in-flight accounting is separate and does not occupy a ring slot. SJ3 holds worker 1's home lane busy with a
  `Spawn.spawnOn e 1` blocker so the probe is observed deterministically before the owner loop can take the
  queued job. The same contract bytes run green against the implemented bytes for SJ1–SJ5.

SJ6 is `red` at the pre-documentation tree: the awaitability table, refusal table, CIG4/DM6/MD7 pins and
selector controls exist at the base, so the documentation boundary is present; the static check fails its own
new-row/narrative assertions while its existing-row/refusal affirmative controls and selector refusal control
hold. It is rerun green on the final documentation bytes.

## Limits

- All scenarios are same-process and public-API-only; no external network service, model, live clock, timing
  threshold, throughput or fairness claim. SJ5 uses one deterministic same-host loopback peer on
  `127.0.0.1` port 0.
- A bounded watchdog only turns a setup hang into exit `2`; no scenario asserts elapsed time or a sleeping or
  polling decision. Fixture waits for gate/ready state are setup waits.
- `StreamJobOwner` drains accepted jobs sequentially on the chosen worker; no parallelism, fairness or
  progress-theorem claim is made. Placement correctness is not a scheduling or throughput guarantee.
- SJ6 is a pure text/pin consistency check over tracked files; it runs no Lean build or scenario and makes no
  runtime guarantee.
