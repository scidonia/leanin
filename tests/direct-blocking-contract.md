# Direct blocking continuation

`LeanIn.Runtime.BlockingPool.submitContinuation` accepts a job action and a `BaseIO` delivery route and runs
the action on a pool thread, delivering its `Except IO.Error α` outcome exactly once to that route on the same
pool thread. A stopping pool refuses before enqueueing or notifying with a thrown `IO.Error` whose message is
`"BlockingPool.submitContinuation: the pool is shutting down"`; neither action nor delivery runs.
`LeanIn.Runtime.spawnBlockingDirect` submits through that entry with a delivery that enqueues a deferred item on
the context's shared route, so the continuation runs on a carrier (not the pool thread) and is skipped when the
context token is set. The existing public `BlockingPool.new`/`submit`/`take`/`shutdown`/`shutdownAndWait`,
`Runtime.Hooks.new` and `Runtime.pending`, and `Runtime.spawnBlockingE` controls are preserved.

The fixture below pins the public surface from outside with a standalone compiled driver on a fresh metered
one-worker executor and width-one blocking pools. No private fields, pool state, queue internals or executor
representation are read, and no socket, external service, model, live clock or `IO.sleep` is used. The watchdog
bounds a hang only; no elapsed time or latency is asserted.

## Interface boundary

```lean
namespace LeanIn.Runtime
def BlockingPool.new (workers : Nat) : IO BlockingPool
def BlockingPool.submit (p : BlockingPool) (j : IO Unit) : IO Unit
def BlockingPool.take (p : BlockingPool) : IO (Option (IO Unit))
def BlockingPool.shutdown (p : BlockingPool) : IO Unit
def BlockingPool.shutdownAndWait (p : BlockingPool) : IO Unit

def BlockingPool.submitContinuation {α : Type} (p : BlockingPool) (act : IO α)
    (deliver : Except IO.Error α → BaseIO Unit) : IO Unit

def spawnBlockingDirect {α : Type} (p : BlockingPool) (ctx : Task.Ctx) (act : IO α)
    (k : Except IO.Error α → Task.Ctx → IO Unit) : IO Unit

def spawnBlockingE (p : BlockingPool) (hooks : Hooks) (act : IO α) : Task.EAsync IO.Error α
end LeanIn.Runtime
```

Every scenario uses public operations only: `Runtime.BlockingPool` operations, `Runtime.spawnBlockingDirect`,
`Runtime.spawnBlockingE`, `Runtime.Hooks.new` and `Runtime.pending`, `Task.Join.new`/`resolveFirst?`/`value?`/`onReady`,
`Task.Async` steps and `Task.Async.await`/`push`, public `Task.Ctx` record update, `Task.Cancel.new`/`cancel`/
`isSet`, `Task.Item.ofAction`/`ofDeferred`, public `Std.Mutex`/`Std.Condvar` latches and `IO.getTID`,
`Runtime.Executor.newMetered`, `Runtime.startCarriers`, `Runtime.Spawn.spawnCallerLane`,
`Runtime.Carriers.stop`/`join`, and `Sched.Executor.snapshot`/`metrics`. Worker indexes are derived from the
public metered `Executor.metrics` carrier tid rows. The driver prints one record line on stdout; diagnostics go
to stderr.

## Running

From the repository root:

```sh
nix develop -c bash tests/direct-blocking-contract.sh AP6
nix develop -c bash tests/direct-blocking-contract.sh BASE
```

The AP6 invocation builds `LeanIn:static`, the native archives (`netuv`, `pinned_cell`, `lane_handoff_common`,
`lane_handoff_mpsc`, `lane_handoff_spsc`), the core static export, and the chain's archives, compiles
`tests/direct-blocking-contract.lean` from stdin to a temporary C file, links it against the explicit archive
list with `lake env leanc` in a temporary directory, and runs the selected selector under a watchdog. No tracked
executable and no Lake target is added. `BASE` runs on the tree selected by `LEANIN_ROOT` (defaulting to the
repository root) and does not compile the driver.

## Output grammar

One line on stdout:

```
record:blockingdirect|case=<AP6>|<key>=<value>|...
```

Fields are unique, nonempty, in the exact order below, with no trailing `|` and no whitespace or `|` in a
value. An `Except IO.Error α` outcome renders `ok:<value>` or `error:<encoded-message>`, where the message
encoding replaces spaces with `_` and leaves no whitespace, newline or `|`; booleans render `yes` or `no`;
counts render decimal. A missing, repeated, extra, reordered, empty or malformed record or field value is a setup
error (`2`). A value mismatch against the scenario's `Then` is an assertion failure (`1`).

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field of AP6's `Then` holds, or BASE's absence and controls hold |
| 1 | AP6's own `Then` failed from the record's named fields, or BASE observed the intended surface present |
| 2 | setup condition before the assertion: unknown selector, build/compile/link/run failure, missing/repeated/malformed record or field, failed parser or detector control, setup error, or watchdog expiry |

## AP6 — Blocking direct continuation with no Promise, Task, Join, stop handle or Hooks witness

**Actor.** A public caller executing on worker 0 of a fresh metered single-worker executor
(`Sched.Executor.newMetered 256 1`) started with `Runtime.startCarriers e 1` and launched with
`Runtime.Spawn.spawnCallerLane e actor`, together with width-one public `BlockingPool` instances.

**Boundary.** `LeanIn.Runtime.BlockingPool.submitContinuation`, `Runtime.spawnBlockingDirect`, and the existing
public `BlockingPool`/`Hooks`/`spawnBlockingE` controls; the observation is the single
`record:blockingdirect|case=AP6|...` line.

**Given.** A fresh metered single-worker executor and owner-lane actor; a fresh public `Hooks`; width-one
public blocking pools; public `Task.Join` gates, `Std.Mutex`/`Std.Condvar` latches and atomic counters; public
`Executor.snapshot`/`metrics`; no network, external service, model, live clock or `IO.sleep`.

**When.**

1. **Hooks baseline.** Create `hooks ← Runtime.Hooks.new` and read `Runtime.pending hooks` = `0`
   (`hooksPendingBefore`).
2. **Direct accepted success, action throw, after-throw and refusal.** On a width-one pool `p1`, submit an
   action returning `7` with a delivery recording the outcome, action tid, delivery tid and delivery count; wait
   for the delivery latch. Submit an action throwing `IO.Error.userError "blocking-direct-action-error"` with a
   delivery recording the error and count; wait. Submit a subsequent action returning `8` with its own delivery
   and count; wait. Shut the pool down and wait for the worker, then read the three outcomes and counts, compare
   action and delivery tids (`submitSuccessSameThread`), and compare both with the actor's caller tid
   (`submitSuccessOffCaller`). On a fresh width-one pool `pRefuse`, call `Runtime.BlockingPool.shutdown`, call
   `submitContinuation` with counter action and delivery, catch the `IO.Error`, record the encoded message, read
   both counters after `shutdownAndWait pRefuse`.
3. **Public pool FIFO, worker survival and drain-on-stop.** On a fresh width-one pool `pFifo`, submit jobs that
   append `a`, `b`, `c` to a public order record and count completions; wait for all three, noting the `abc`
   order. Submit a job `d` that waits a public release latch before appending `d`; call
   `Runtime.BlockingPool.shutdown pFifo`; attempt a public `BlockingPool.submit` job incrementing a refused-action
   counter and catch its `IO.Error` message; release `d`; wait for `d`; call `shutdownAndWait pFifo`; read the
   order, completion count, refused-action count and whether `d` ran after the shutdown call.
4. **`spawnBlockingDirect` success, error, after-error and refusal.** On the worker-0 actor with fresh width-one
   pool `pDirect`, submit a gated action returning `31` (waits a public release latch, records action tid);
   immediately read `Executor.snapshot` (`held`, `inject.length`) while the action is gated; release the latch;
   await the completion gate whose continuation records the outcome, continuation tid and delivers through the
   public shared push. Submit an action throwing `"blocking-direct-action-error"` and await its gate; submit an
   action returning `32` and await its gate. Shut `pDirect` down, flush the shared route with a marker, and read
   the three outcomes/counts, the total continuation count, action and continuation tids, and the metered worker
   mapping of the continuation tid. On a fresh width-one pool `pDirectRefuse`, call `shutdown`, call
   `spawnBlockingDirect` with counter action and continuation, catch the `IO.Error` message, then read both
   counters after `shutdownAndWait pDirectRefuse`.
5. **Cancellation skip.** Create a fresh width-one pool `pCancel`, a public `Task.Cancel` token and a public
   `Task.Ctx` record update preserving the actor's routes and owner capability with that token. Submit through
   `spawnBlockingDirect` a gated action returning `33` whose action counts its run and whose continuation counts
   its run; set the public token with `Task.Cancel.cancel` and verify `Task.Cancel.isSet`; release the latch;
   call `shutdownAndWait pCancel`. Push a public marker item on the shared route and await its gate, so the
   queued delivery item is processed or skipped by `Item.fireWith`; read the action count, continuation count and
   marker-processed flag.
6. **Hooks existing-path control.** After all direct phases, read `Runtime.pending hooks` = `0`
   (`hooksPendingAfterDirect`). On a fresh width-one pool `pHooks` with the same `hooks`, call the existing
   `Runtime.spawnBlockingE pHooks hooks act41` step with a gated action returning `41`, capturing its outcome to
   a public result gate; immediately after the step returns read `Runtime.pending hooks` (`hooksExistingPeak`);
   release the latch; await the result gate; read the outcome and `Runtime.pending hooks`
   (`hooksPendingAfterExisting`); shut down `pHooks`.

**Then.** Exactly one `record:blockingdirect|case=AP6|` line with fields in this order:

```
hooksPendingBefore
submitSuccessOutcome
submitSuccessDeliverCount
submitSuccessSameThread
submitSuccessOffCaller
submitThrowOutcome
submitThrowDeliverCount
submitAfterThrowOutcome
submitAfterThrowDeliverCount
submitRefusalMessage
submitRefusalActionRuns
submitRefusalDeliverCount
fifoOrder
fifoCount
stdRefusalMessage
stdRefusalActionRuns
drainOnStopRan
hooksPendingAfterDirect
spawnDirectSuccessOutcome
spawnDirectSuccessCount
spawnDirectOnCarrier
spawnDirectActionOffCarrier
spawnDirectWorker
spawnDirectHeldAfter
spawnDirectInjectAfter
spawnDirectErrorOutcome
spawnDirectErrorCount
spawnDirectAfterErrorOutcome
spawnDirectAfterErrorCount
spawnDirectTotalCount
spawnDirectRefusalMessage
spawnDirectRefusalActionRuns
spawnDirectRefusalContinuationCount
cancelSkipTokenSet
cancelSkipActionRuns
cancelSkipContinuationCount
cancelSkipMarkerProcessed
hooksExistingPeak
hooksExistingOutcome
hooksPendingAfterExisting
```

The expected record is:

```
record:blockingdirect|case=AP6|hooksPendingBefore=0|submitSuccessOutcome=ok:7|submitSuccessDeliverCount=1|submitSuccessSameThread=yes|submitSuccessOffCaller=yes|submitThrowOutcome=error:blocking-direct-action-error|submitThrowDeliverCount=1|submitAfterThrowOutcome=ok:8|submitAfterThrowDeliverCount=1|submitRefusalMessage=BlockingPool.submitContinuation:_the_pool_is_shutting_down|submitRefusalActionRuns=0|submitRefusalDeliverCount=0|fifoOrder=abcd|fifoCount=4|stdRefusalMessage=BlockingPool.submit:_the_pool_is_shutting_down|stdRefusalActionRuns=0|drainOnStopRan=yes|hooksPendingAfterDirect=0|spawnDirectSuccessOutcome=ok:31|spawnDirectSuccessCount=1|spawnDirectOnCarrier=yes|spawnDirectActionOffCarrier=yes|spawnDirectWorker=0|spawnDirectHeldAfter=0|spawnDirectInjectAfter=0|spawnDirectErrorOutcome=error:blocking-direct-action-error|spawnDirectErrorCount=1|spawnDirectAfterErrorOutcome=ok:32|spawnDirectAfterErrorCount=1|spawnDirectTotalCount=3|spawnDirectRefusalMessage=BlockingPool.submitContinuation:_the_pool_is_shutting_down|spawnDirectRefusalActionRuns=0|spawnDirectRefusalContinuationCount=0|cancelSkipTokenSet=yes|cancelSkipActionRuns=1|cancelSkipContinuationCount=0|cancelSkipMarkerProcessed=yes|hooksExistingPeak=1|hooksExistingOutcome=ok:41|hooksPendingAfterExisting=0
```

**Why.** The record binds an accepted direct job to exactly one same-thread delivery off the caller thread, an
action throw delivered as `.error` exactly once without killing the worker, a following job still delivered, and
a stopping-pool refusal that runs neither action nor delivery. It also binds the public pool's FIFO order,
worker survival and drain-on-stop behavior, the direct path's zero executor residue at submit and zero Hooks
witness, the carrier delivery and worker-0 mapping of the continuation, the cancellation skip of a waiting
token, and the existing `spawnBlockingE` Hooks witness peak and retirement.

**Limits.** Both new verbs return `IO Unit`; stopping refusal is a thrown `IO.Error` with the stable messages
above (no typed `Except` result). `deliver` is `BaseIO` and runs on the pool thread; it must not throw or panic.
`spawnBlockingDirect` adds no Hooks or `Runtime.pending` witness and no Promise, stock `Task`, `Join`, stop
handle or fresh token; one deferred item is enqueued per accepted direct job, stamped with the waiting
context's token, and cancellation of that token skips the continuation item only, not the already-started
blocking action. Direct callers own liveness and routing. Queue controls observe public FIFO, worker survival
and drain-on-stop only; no queue internals, timing or latency are asserted.

### Base observation (new surface)

**Reachability.** `new surface` at base `260dfda1988fcfa342b0ff178bab494389675663`.

The intended public boundary (`LeanIn.Runtime.BlockingPool.submitContinuation` and
`LeanIn.Runtime.spawnBlockingDirect`) is genuinely absent under any name at that base.
`tests/direct-blocking-contract.sh BASE` observes it on the tree selected by `LEANIN_ROOT` with two separately
named roles on each of two detectors:

- **Absence evidence (compile probe).** A temporary probe imports `LeanIn` and `#check`s
  `LeanIn.Runtime.BlockingPool.submitContinuation` and `LeanIn.Runtime.spawnBlockingDirect`. The compile fails
  with an unknown-identifier/unknown-constant diagnostic for both names.
- **Absence evidence (declaration search).** An exact word-bounded literal search over the base `LeanIn/` source
  for `def submitContinuation`, `def spawnBlockingDirect`,
  `LeanIn.Runtime.BlockingPool.submitContinuation` and `LeanIn.Runtime.spawnBlockingDirect` finds zero hits.
- **Detector-validity control (compile probe).** The same probe path, compiler invocation and import resolves
  existing public declarations with exit `0`: `LeanIn.Runtime.BlockingPool.new`,
  `LeanIn.Runtime.BlockingPool.submit`, `LeanIn.Runtime.BlockingPool.take`, `LeanIn.Runtime.spawnBlockingE`,
  `LeanIn.Runtime.Hooks.new` and `LeanIn.Runtime.pending`.
- **Detector-validity control (declaration search).** The same literal search over base `LeanIn/` source finds
  positive hits for `def take`, `def shutdownAndWait`, `def spawnBlockingE`, `def spawnBlocking` and
  `def workerLoop`.
- **Equivalent exposure check.** `spawnBlockingE` returns `Task.EAsync`, allocates an `IO.Promise` plus a
  derived stock `Task` and a `Hooks` witness, and takes `hooks`; `spawnBlocking` derives from it and returns
  `Task.Async`; `BlockingPool.submit` takes `IO Unit` with no completion or delivery route; `Hooks` is a
  registry only. No existing public API accepts a `BlockingPool` action plus a `BaseIO` delivery that runs once
  without Promise, Task, Join or Hooks. No base public API exposes the intended boundary under another name. No
  reconstructed cut or waiver is used: this is `new surface`, and the approved contract bytes are pinned green
  on the final tree.

`BASE` prints:

```
record:blockingdirectbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|controlCompile=resolved|controlSource=present
```

and exits `0` only when both absence fields are `yes` and both controls hold. A missing compiler, build,
detector or control is a setup error (`2`). BASE is a base-observation mode, not a scenario `Then`; it never
fabricates an assertion red.
