# Cooperative blocking cancellation

`LeanIn.Runtime.BlockingToken` is a cooperative interruption token for one blocking job. It carries a monotone
`isInterrupted` query, `requestInterrupt` answering `InterruptResult.accepted`/`alreadyRequested`/`settled`,
and one-shot `watchInterrupt`/`unwatchInterrupt` registrations. `spawnBlockingEWithToken` and
`spawnBlockingWithToken` run an action with the token on a `BlockingPool` and return `BlockingError.interrupted`
when an accepted interrupt decides the job's first-wins settlement. Interruption is advisory: no action,
foreign call or pool worker is preempted; the action observes the request at its own checkpoints. The existing
`BlockingPool` and `spawnBlocking`/`spawnBlockingE`/`spawnBlockingDirect` surface is unchanged.

The fixture pins the public surface from outside with a standalone compiled driver on a fresh metered
one-worker executor and width-one public blocking pools, plus pure-text selectors for documentation and the
base observation. No private fields, pool state, queue internals or executor representation are read, and no
socket, external service, model, live clock, `IO.sleep` or FFI is used. Gates are released in a fixed order
after the asserted state is established; a watchdog bounds a hang only and no elapsed time or latency is
asserted.

## Interface boundary

```lean
namespace LeanIn.Runtime
def BlockingToken : Type
def BlockingToken.new : IO BlockingToken
def BlockingToken.isInterrupted (t : BlockingToken) : BaseIO Bool
def BlockingToken.requestInterrupt (t : BlockingToken) : IO InterruptResult
def BlockingToken.watchInterrupt (t : BlockingToken) (act : IO Unit) : IO (Option Nat)
def BlockingToken.unwatchInterrupt (t : BlockingToken) (id : Nat) : IO Unit

inductive InterruptResult where
  | accepted
  | alreadyRequested
  | settled

inductive BlockingError where
  | interrupted
  | io (error : IO.Error)

def spawnBlockingEWithToken {α : Type} (p : BlockingPool) (hooks : Hooks) (token : BlockingToken)
    (act : BlockingToken → IO α) : Task.EAsync BlockingError α

def spawnBlockingWithToken {α : Type} (p : BlockingPool) (hooks : Hooks) (token : BlockingToken)
    (act : BlockingToken → IO α) : Task.Async α
end LeanIn.Runtime
```

Every scenario uses public operations only: `BlockingToken` operations, `InterruptResult`, `BlockingError`,
`spawnBlockingEWithToken`/`spawnBlockingWithToken`, `BlockingPool` operations, `Hooks`/`Runtime.pending`,
`Task.Join.new`/`resolveFirst?`/`value?`/`onReady`, `Task.Async` steps, `Task.Async.spawn`, `Task.Ctx`,
`Task.Cancel`, `Runtime.Leaf.cancel`, public `Std.Mutex`/`Std.Condvar` latches, `IO.getTID`,
`Runtime.Executor.newMetered`, `Runtime.startCarriers`, `Runtime.Spawn.spawnCallerLane`,
`Runtime.Carriers.stop`/`join` and `Sched.Executor.metrics`.

## Running

From the repository root:

```sh
nix develop -c bash tests/blocking-cancel-contract.sh PARSER
nix develop -c bash tests/blocking-cancel-contract.sh BC1
nix develop -c bash tests/blocking-cancel-contract.sh BC2
nix develop -c bash tests/blocking-cancel-contract.sh BC3
nix develop -c bash tests/blocking-cancel-contract.sh BC4
nix develop -c bash tests/blocking-cancel-contract.sh BC5
nix develop -c bash tests/blocking-cancel-contract.sh BC6
nix develop -c bash tests/blocking-cancel-contract.sh BC7
nix develop -c bash tests/blocking-cancel-contract.sh BC8
nix develop -c bash tests/blocking-cancel-contract.sh BC9
nix develop -c bash tests/blocking-cancel-contract.sh BASE
```

`PARSER` self-tests the record grammar. `BC1`–`BC8` build `LeanIn:static`, the native archives (`netuv`,
`pinned_cell`, `lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`), `sync_core` and the core
static export, compile `tests/blocking-cancel-contract.lean` from stdin to a temporary C file, link it against
the explicit archive list with `lake env leanc` in a temporary directory, and run the selected selector under a
watchdog. `BC9` is a pure-text documentation and pin detector over the tree selected by `LEANIN_ROOT`
(defaulting to the repository root) and builds nothing. `BASE` observes the intended surface on the tree
selected by `LEANIN_ROOT` with a compile probe, an exact word-bounded declaration search, a documentation probe
and same-run controls on all three detectors; it does not use the driver.

## Output grammar

One line on stdout per scenario:

```
record:blockingcancel|case=<BC1..BC9>|<key>=<value>|...
```

Fields are unique, nonempty, in the exact order below, with no trailing `|` and no whitespace or `|` in a
value. An `Except BlockingError α` outcome renders `ok:<value>`, `error:interrupted`, or
`error:io:<encoded-message>`; an `Except IO.Error α` outcome renders `ok:<value>` or
`error:<encoded-message>`, where the message encoding replaces spaces, newlines and tabs with `_` and `|` with
`/`. Booleans render `yes`/`no`; `InterruptResult` renders `accepted`/`alreadyRequested`/`settled`; an
`Option Nat` watch registration renders `some`/`none`; counts render decimal. A missing, repeated, extra,
reordered, empty, whitespace-containing or malformed record or field is a setup error (`2`); a value mismatch
against a scenario's Then is an assertion failure (`1`).

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field of the selected scenario's Then holds, BASE's absence and controls hold, or PARSER's controls hold |
| 1 | the selected scenario's own Then failed from the named fields, or BASE observed the intended surface present |
| 2 | setup condition, build/compile/link/run failure, missing/repeated/malformed record or field, failed parser or detector control, setup error, or watchdog expiry |

## BC1 — Accepted interruption is persisted and decides the job outcome

**Actor.** A public caller on a carrier plus one width-one public `BlockingPool`; a token-spawned job.
**Boundary.** `BlockingToken.new`, `spawnBlockingEWithToken`, `BlockingToken.isInterrupted`,
`requestInterrupt`, `watchInterrupt`; the single record line and the returned job outcome.
**Given.** A token, a public `Hooks`, a width-one pool and a release latch; the action records start, waits on
the latch, then reads `isInterrupted` and returns `7`.
**When.** Register a watch whose action counts the wake and releases the latch; submit through
`spawnBlockingEWithToken`; wait for action start; request interrupt; await the job outcome; read
`isInterrupted`; request interrupt again.
**Then.** `requestInterrupt` is `accepted`, the wake runs once on the caller thread, the action starts and
completes, the checkpoint observes `true`, the outcome is `.error .interrupted`, delivery is once, persisted
`isInterrupted` is `yes`, and the second request is `settled`.

```
record:blockingcancel|case=BC1|interruptResult=accepted|requestThread=caller|watchThread=caller|wakeCount=1|actStarted=1|actCompleted=1|checkpointObserved=yes|jobOutcome=error:interrupted|deliveryCount=1|isInterruptedAfterSettle=yes|secondRequest=settled
```

**Why.** An accepted interrupt must be visible at the action's checkpoint, must decide settlement even when
the action returns a value, and must remain persisted after settlement while later requests report `settled`.

## BC2 — First-wins settlement: interrupt-before-completion versus completion-before-interrupt

**Actor.** Public caller plus fresh width-one pools.
**Boundary.** Token settlement claiming against `requestInterrupt`; observable outcomes and `InterruptResult`.
**Given/When.** (a) Two gated token jobs, one returning `7` and one throwing
`IO.Error.userError "blocking-cancel-action-error"`: request interrupt while gated, issue a second request
before release, release and await both outcomes. (b) A gated token job returning `9`: let it complete and
await its outcome, then request interrupt. (c) A gated token job throwing
`IO.Error.userError "blocking-cancel-action-error"` that completes without interrupt: await its outcome, then
request interrupt.
**Then.** (a) both outcomes are `.error .interrupted` and the second request is `.alreadyRequested`; (b) the
outcome is `ok:9`, the later request is `.settled` and `isInterrupted` is `no`; (c) the outcome is
`error:io:blocking-cancel-action-error` and the later request is `.settled`.

```
record:blockingcancel|case=BC2|interruptOkOutcome=error:interrupted|interruptErrOutcome=error:interrupted|secondRequestBeforeSettle=alreadyRequested|completionWinsOutcome=ok:9|completionWinsRequest=settled|completionWinsInterrupted=no|errorWinsOutcome=error:io:blocking-cancel-action-error|errorWinsRequest=settled
```

**Why.** Settlement is first-wins: an accepted interrupt discards a returned value or action error, while a
completion or error that claimed settlement before any interrupt fixes its own outcome and later requests
change nothing.

## BC3 — Queued job interrupted before start skips its action

**Actor.** Public caller plus a width-one pool.
**Boundary.** `BlockingPool` FIFO queue and the queued-before-start checkpoint in `spawnBlockingEWithToken`.
**Given/When.** Submit a gated job returning `1`; wait until it occupies the worker; mint a token and submit a
second job behind it; request interrupt on the second token; release the first job; await both; submit a
control job returning `2` on the same pool.
**Then.** The first outcome is `ok:1`, the second request is `accepted`, the queued action ran zero times, its
outcome is `.error .interrupted` with delivery once, and the control outcome is `ok:2`.

```
record:blockingcancel|case=BC3|firstOutcome=ok:1|queuedRequest=accepted|queuedActRuns=0|queuedOutcome=error:interrupted|queuedDeliveryCount=1|controlOutcome=ok:2
```

**Why.** A queued job whose token was already interrupted when a worker takes it must skip its action and
settle interrupted while the worker survives and drains the next job.

## BC4 — Watch and unwatch exactly-once semantics

**Actor.** Public caller with fresh tokens, plus jobs that settle tokens normally and interrupted.
**Boundary.** `watchInterrupt`, `unwatchInterrupt`, `requestInterrupt` and settlement interactions.
**Given/When.** On pending token T: register watchers A and B; unwatch A; request interrupt; check runs,
thread and `isInterrupted` seen by B; request again; watch again after interruption. On token T2 settled
without interrupt (job returns `1`): watch and check result/runs. On token T3 settled with interrupt: watch
and check result/runs. Call `unwatchInterrupt` with an already-removed id.
**Then.** Registration before interrupt returns `some`; only B runs once on the requesting thread and sees
`true`; the repeat is `.alreadyRequested` and does not rerun; a post-interrupt watch returns `none` and runs
once inline; the unwatched action never runs; the second unwatch is a no-op; a watch on settled tokens returns
`none` and runs zero times.

```
record:blockingcancel|case=BC4|watchBeforeId=some|watchRunsOnce=1|watchThreadIsCaller=yes|watchSeesInterrupted=yes|repeatRequest=alreadyRequested|watchRunsAfterRepeat=1|watchAfterInterruptResult=none|watchAfterInterruptRuns=1|unwatchedRuns=0|unwatchIdempotentDelta=0|watchSettledResult=none|watchSettledRuns=0|watchSettledInterruptedResult=none|watchSettledInterruptedRuns=0
```

**Why.** A wake action runs at most once, on the accepting or registering thread, and only for a still-open
token; settlement clears pending watches and refuses new ones.

## BC5 — Token-taking spawn helpers: typed outcomes, Hooks witness, carrier delivery, refusal

**Actor.** Caller actor on worker 0 of a fresh metered single-worker executor with `Hooks` and width-one
pools.
**Boundary.** `spawnBlockingEWithToken`, `spawnBlockingWithToken`, `Runtime.pending`, `BlockingPool.submit`
refusal.
**Given/When.** Run success (`11`), action throw (`"blocking-cancel-action-error"`) and accepted-interrupt
(gated then interrupted) through `spawnBlockingEWithToken`, each with a continuation gate recording outcome,
tid and delivery; read `Runtime.pending` peak and after. Run `spawnBlockingWithToken` success returning `12`.
On a shut-down pool call `spawnBlockingEWithToken`, catching `IO.Error`.
**Then.** Success `ok:11`, throw `error:io:blocking-cancel-action-error`, interrupt `error:interrupted`; Hooks
peak `1` and after `0`; each delivery once; action tid off carrier, continuation tid on carrier worker 0;
refusal message `BlockingPool.submit:_the_pool_is_shutting_down`, action runs `0`, pending after `0`; the
panicking helper's success returns `12`.

```
record:blockingcancel|case=BC5|eSuccessOutcome=ok:11|eThrowOutcome=error:io:blocking-cancel-action-error|eInterruptedOutcome=error:interrupted|hooksPeak=1|hooksAfter=0|successDeliveryCount=1|actionOffCarrier=yes|continuationOnCarrier=yes|continuationWorker=0|refusalMessage=BlockingPool.submit:_the_pool_is_shutting_down|refusalActionRuns=0|refusalPendingAfter=0|panickingSuccess=12
```

**Why.** Both token-taking helpers register a Hooks witness, deliver once on the carrier, surface typed
outcomes, and refuse a stopping pool before running the action. The panicking helper's interrupted and IO
panic paths abort the process and are stated as limits here and in the interface documentation rather than
driven in-process.

## BC6 — Task cancellation forwards an advisory interrupt only

**Actor.** Public caller plus a width-one pool; a token-spawned computation cancelled through the public
task/Leaf cancellation path.
**Boundary.** `spawnBlockingEWithToken`'s `Leaf.watchCancel` observer and the task-settlement versus
worker-settlement boundary.
**Given/When.** Register a `watchInterrupt` on the token before cancelling (counts the wake); spawn a gated
token job via the public task spawn path and wait for action start; cancel the spawned task through the public
task/Leaf route; observe the pre-cancel watch count, `isInterrupted`, and that the task handle settled before
the action gate was released; call `requestInterrupt` before release; release the gate; await the
action-completion latch and `shutdownAndWait`; call `requestInterrupt` after release. Control: a token job
that returns promptly and completes normally; after completion read `isInterrupted` and request interrupt.
**Then.** The pre-cancel watch ran once, `isInterrupted=yes`, the handle settled before release,
`requestInterrupt` before release is `.alreadyRequested`, the action released and completed, `shutdownAndWait`
returned, the later request is `.settled`, the cancelled awaiting continuation was skipped, and normal
completion leaves `isInterrupted=no` with a later request `.settled`.

```
record:blockingcancel|case=BC6|preCancelWatch=1|requestBeforeRelease=alreadyRequested|isInterruptedAfterCancel=yes|handleSettledBeforeRelease=yes|actionReleased=yes|actionCompleted=1|requestAfterRelease=settled|shutdownReturned=yes|continuationSkipped=yes|normalCompletionInterrupted=no|normalCompletionRequest=settled
```

**Why.** Cancelling a token-spawned task only requests the token's interrupt and settles the task handle; it
does not preempt or stop the worker job, whose completion item is stamped with the cancelled context token and
skipped while worker settlement is observed through the token.

## BC7 — Existing BlockingPool and spawn APIs unchanged (regression control)

**Actor.** Public caller plus width-one pools and public `Hooks`.
**Boundary.** Existing `spawnBlockingE`, `spawnBlocking`, `submit`, `submitContinuation`,
`spawnBlockingDirect`, `shutdown`/`shutdownAndWait` beside token helpers.
**Given/When.** Run `spawnBlockingE` success `41` with pending peak; `spawnBlocking` success `42`;
`submitContinuation` success/throw/refusal; FIFO order `abc` and drain-on-stop through `submit`; and
`spawnBlockingDirect` success `31`, carrier continuation and cancellation skip control, with a token job
returning `5` on the same pool.
**Then.** All existing expectations hold, Hooks pending returns to `0`, and the token job coexists with the
existing APIs.

```
record:blockingcancel|case=BC7|hooksPendingBefore=0|spawnBlockingEOutcome=ok:41|spawnBlockingOutcome=ok:42|hooksExistingPeak=1|submitOutcome=ok:7|submitThrowOutcome=error:blocking-direct-action-error|submitRefusalMessage=BlockingPool.submitContinuation:_the_pool_is_shutting_down|fifoOrder=abc|drainOnStopRan=yes|directOutcome=ok:31|directContinuationCount=1|directCancelSkipContinuationCount=0|directHooksPending=0|tokenCoexistOutcome=ok:5|hooksPendingAfter=0
```

**Why.** Adding the token surface must not change the existing pool, spawn, continuation, refusal or
cancellation behavior.

## BC8 — Shutdown and token ownership and lifetime

**Actor.** Public caller plus a width-one pool.
**Boundary.** `BlockingPool.shutdown`/`shutdownAndWait` with tokens and token state after settlement.
**Given/When.** Submit gated token job 1 and wait for start; submit queued token job 2 behind it; request
interrupt on token 2; call `shutdown`; read token 1 `isInterrupted`; request interrupt on token 1; release job
1; await both outcomes; `shutdownAndWait`; read token 1 state, request interrupt again and watch the settled
token.
**Then.** `shutdown` did not set `isInterrupted`; the post-shutdown request is `accepted`; queued job 2's
action ran `0` and its outcome is `.error .interrupted`; job 1's outcome after release is
`.error .interrupted`; the wait returned; settled tokens still answer `isInterrupted=yes`, `.settled` and a
watch returning `none` with zero runs.

```
record:blockingcancel|case=BC8|shutdownDoesNotInterrupt=no|shutdownThenRequest=accepted|queuedDuringShutdownActRuns=0|queuedDuringShutdownOutcome=error:interrupted|runningOutcomeAfterRelease=error:interrupted|shutdownReturned=yes|tokenAfterSettleRequest=settled|tokenAfterSettleIsInterrupted=yes|watchAfterSettle=none|watchAfterSettleRuns=0
```

**Why.** Shutdown ends the pool without interrupting tokens; tokens remain ordinary values that outlive the
job and keep answering according to their persisted state.

## BC9 — Documentation and pin source of truth (pure text, no Lean build)

**Actor.** Pure text/file detector shell over `LEANIN_ROOT` (defaulting to the repository root).
**Boundary.** Documentation and pin files: `docs/interface.md`, `docs/async-guide.md`,
`docs/design/06-io-and-timers.md`, `docs/design/13-runtime-contract.md`, `docs/decisions.md`, `README.md`,
`AGENTS.md` and the pin sources `tests/dogfood-census-contract.sh`,
`tests/compiled-item-guard-contract.sh`, `tests/direct-machine-fast-path-contract.sh`,
`tests/machine-direct-connection-contract.sh`, `tests/event-loop-seam-contract.sh`.
**Given/When.** Check the 7 new awaitability rows with their classes and the interface note anchors
(lifecycle/ownership, first-wins settlement/persistence, watch/unwatch, advisory task cancellation, FUSE
`INTERRUPT`/`EAGAIN` single-reply linearization, no preemption, finite-job checkpoints, unbounded
`shutdownAndWait`), scoped to the subject block carrying both `BlockingToken` and cooperative blocking rather
than anywhere in the file; the async-guide section anchors, scoped to its `BlockingToken`/cooperative-blocking
subject section; the design-06 paragraph linking the token contract and the shutdown limit; the design-13
task-layer/no-new-native-seam paragraph; the D13 later additive note for issue #311 with the retained `D42 is
this register's last entry` sentence and no D43+ entry; the README and AGENTS contract command/path and
ownership/limits phrase on a subject-bearing line or bounded subject block; and pin agreement (DC1 census
totals over the current scope, the CIG4/DM6/MD7 awaitability-table row count and region hash, and the EL8
design-13 hash and owned path list). Check that the contract files and subject-touching documentation lines
carry no local absolute paths or process vocabulary. Run affirmative and near-miss controls on the row
detector and the subject-block note detector, including rejection of a generic-token-only block.
**Then.** Every anchor holds, pins agree with the actual files, the detector controls hold, and the single
record line matches:

```
record:blockingcancel|case=BC9|interfaceRows=7|interfacePresent=ok|guideLifecycle=ok|guideOwnership=ok|guideSettlement=ok|guideLimits=ok|guideFuse=ok|design06=ok|design13=ok|decisionsD13Note=ok|d42Last=ok|readme=ok|agents=ok|censusMatch=ok|cig4Match=ok|dm6Match=ok|md7Match=ok|el8Match=ok|processFree=ok|localPathFree=ok|affirmative=ok|nearMiss=rejected
```

**Why.** The advertised token surface, its limits and the pin sources that keep the interface table and
design page honest must agree with each other; the scenario is pure text and needs no Lean build.

## PARSER — record grammar self-test

**Actor.** The fixture shell parser.
**Boundary.** The `record:blockingcancel|...` grammar and field validation.
**When.** Run `nix develop -c bash tests/blocking-cancel-contract.sh PARSER`.
**Then.** The canonical BC1–BC9 records and the BASE record are accepted; near misses (missing field,
repeated field, reordered field, empty value, extra field, whitespace or pipe in a value, missing `record:`
prefix, trailing pipe, malformed `error:` value) are rejected, and the run prints exactly one line:

```
record:blockingcancelparser|case=PARSER|canonicalAccepted=yes|nearMissesRejected=9|controls=ok
```

Exit `2` if any control fails.

**Why.** The record grammar is the observation channel; its parser must reject malformed lines as setup
errors rather than misreading them as assertions.

## BASE — base-observation mode

**Reachability.** `new surface` at base commit `c54435a0998102676d2199663e7410595b711f80`.

The intended public boundary (`LeanIn.Runtime.BlockingToken` and its operations, `InterruptResult`,
`BlockingError`, `spawnBlockingEWithToken`, `spawnBlockingWithToken` and their documentation rows) is genuinely
absent under any name at that base. No reconstructed cut or waiver is staged; the approved contract is pinned
green on the final tree.

`tests/blocking-cancel-contract.sh BASE`, run against an isolated extract of the base commit selected by
`LEANIN_ROOT`, establishes absence and detector validity with separately named roles on three detectors:

- **Absence evidence (compile probe).** A temporary probe imports `LeanIn` and `#check`s the ten intended
  names (`BlockingToken`, its `new`/`isInterrupted`/`requestInterrupt`/`watchInterrupt`/`unwatchInterrupt`,
  `InterruptResult`, `BlockingError`, `spawnBlockingEWithToken`, `spawnBlockingWithToken`). Against the base
  archive compilation fails with an unknown-identifier/unknown-constant diagnostic for each name.
- **Absence evidence (declaration search).** Exact word-bounded searches over base `LeanIn/` for
  `def BlockingToken`, `opaque BlockingToken`, `inductive InterruptResult`, `inductive BlockingError`,
  `def spawnBlockingEWithToken`, `def spawnBlockingWithToken`, `def requestInterrupt`, `def watchInterrupt`,
  `def unwatchInterrupt` and `def isInterrupted` find zero hits.
- **Absence evidence (documentation probe).** The seven intended interface rows and the async-guide section
  anchor are absent from base `docs/interface.md` and `docs/async-guide.md`.
- **Detector-validity control (compile probe).** The same probe path, compiler invocation, import and build
  setup resolves existing public declarations with exit `0`: `BlockingPool.new`, `submit`,
  `submitContinuation`, `shutdown`, `shutdownAndWait`, `spawnBlockingE`, `spawnBlocking`,
  `spawnBlockingDirect`, and `Task.Cancel.new`, `watch`, `unwatch`, `set`, `isSet`.
- **Detector-validity control (declaration search).** The same literal search over base `LeanIn/` finds
  positive hits for `def submitContinuation`, `def spawnBlockingE`, `def spawnBlocking`,
  `def spawnBlockingDirect`, `def shutdownAndWait`, `def watch` and `def isSet`.
- **Detector-validity control (documentation probe).** The same row/heading detector finds the existing
  `BlockingPool.submitContinuation` and `spawnBlockingDirect` rows in `docs/interface.md` and an existing
  heading in `docs/async-guide.md`.
- **Equivalent-exposure check.** Base offers `Task.Cancel` (`set`/`isSet`/`watch`/`unwatch`/`cancel`), but it
  is bound to task settlement and exposes no settled-vs-interrupted distinction, no typed interrupted
  blocking-job outcome and no token-taking blocking spawn helper. `BlockingPool.submit`/`submitContinuation`
  take `IO` actions with no token; `spawnBlockingE` returns `Task.EAsync IO.Error α` and gives its action no
  token; `spawnBlocking` derives from it; `spawnBlockingDirect` takes a continuation action and no token;
  `IO.Promise` is only a one-shot completion cell. No base public API accepts a pool job with a cooperative
  interrupt token, reports `accepted`/`alreadyRequested`/`settled`, or yields a typed interrupted outcome under
  any other name.

`BASE` prints exactly one line:

```
record:blockingcancelbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|docAbsent=yes|controlCompile=resolved|controlSource=present|controlDoc=present
```

and exits `0` only when all three absence fields are `yes` and all three controls hold; exit `1` if the
intended surface is observed present, and exit `2` on a setup condition such as a missing compiler, build,
detector or required control file or a failed control. BASE is a base-observation mode, never a fabricated
assertion red.
