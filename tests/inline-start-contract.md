# Inline first-step start

`LeanIn.Runtime.InlineStart` is the outcome of starting a computation's first step inline:
`completed (value : α)` when the step completed synchronously on the calling thread, or `deferred (handle : Task.Task α)`
when the step suspended and returned the standard task handle settled by its continuation. `LeanIn.Runtime.startInline`
runs the first step synchronously with a fresh child `Task.Cancel`; `LeanIn.Runtime.startInlineWithCancel` runs it with a
caller-supplied reusable scope token. The child context is `{ ctx with cancel := cancel }`, preserving every other
field. A synchronous completion calls its continuation before `step` returns, allocates no `Task.Join`, `Task.Item`,
queue or inject entry or `Task.Task` handle, and leaves a supplied token untouched; a suspending step returns
`.deferred handle` and settles it through the ordinary task layer.

The fixture below pins the public surface from outside with a standalone compiled driver on a fresh metered one-worker
executor. No private fields, internal queues, registries or representation are read, and no socket, external service,
model, live clock or `IO.sleep` is used. The watchdog bounds a hang only; no elapsed time or latency is asserted.

## Interface boundary

```lean
namespace LeanIn.Runtime
inductive InlineStart (α : Type) where
  | completed (value : α)
  | deferred (handle : Task.Task α)

def startInlineWithCancel {α : Type} (ctx : Task.Ctx) (cancel : Task.Cancel)
    (a : Task.Async α) : IO (InlineStart α)

def startInline {α : Type} (ctx : Task.Ctx) (a : Task.Async α) : IO (InlineStart α)
end LeanIn.Runtime
```

Every scenario uses public operations only: `Runtime.InlineStart` constructors, `Runtime.startInline`,
`Runtime.startInlineWithCancel`, `Task.Async` steps and `Task.Async.await`/`push`, `Task.Ctx`, `Task.Cancel.new`/`id`/
`isSet`/`cancel`, `Task.Join.new`/`value?`/`resolveFirst?`/`onReady`, `Task.Task.cancel`/`onCancel`, `Task.Item.ofAction`,
`Task.Async.ofIO`, `Runtime.Executor.newMetered`, `Runtime.startCarriers`, `Runtime.Spawn.spawnCallerLane`,
`Runtime.Carriers.stop`/`join`, and `Sched.Executor.snapshot`/`metrics`. Worker indexes are derived from the public
metered `Executor.metrics` carrier tid rows. The driver prints one record line on stdout; diagnostics go to stderr.

## Running

From the repository root:

```sh
nix develop -c bash tests/inline-start-contract.sh AP4
nix develop -c bash tests/inline-start-contract.sh AP5
nix develop -c bash tests/inline-start-contract.sh BASE
```

The AP4 and AP5 invocations build `LeanIn:static`, the native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`), the core static export, and the chain's
archives, compile `tests/inline-start-contract.lean` from stdin to a temporary C file, link it against the
explicit archive list with `lake env leanc` in a temporary directory, and run the selected selector under a
watchdog. No tracked executable and no Lake target is added. `BASE` runs on the tree selected by `LEANIN_ROOT`
(defaulting to the repository root) and does not compile the driver.

## Output grammar

One line on stdout:

```
record:inlinestart|case=<AP4|AP5>|<key>=<value>|...
```

Fields are unique, nonempty, in the exact order below, with no trailing `|` and no whitespace or `|` in a
value. An outcome renders `completed` or `deferred`; booleans render `yes` or `no`; counts render decimal;
`Option Nat` renders `none` or `some:<n>`. A missing, repeated, extra, reordered, empty or malformed record or
field value is a setup error (`2`). A value mismatch against the scenario's `Then` is an assertion failure (`1`).
The fixture self-tests its parser on a canonical record and rejected near misses (missing, reordered, repeated,
extra, empty and trailing-pipe shapes) and validates the same near misses on the record it received.

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field of the selected scenario's `Then` holds, or BASE's absence and controls hold |
| 1 | the selected scenario's own `Then` failed from the record's named fields, or BASE observed the intended surface present |
| 2 | setup condition before the assertion: unknown selector, build/compile/link/run failure, missing/repeated/malformed record or field, failed parser or detector control, setup error, or watchdog expiry |

## AP4 — Inline synchronous completion through both startInline and startInlineWithCancel

**Actor.** A public caller executing an owner-lane `Task.Async` actor on worker 0 of a fresh metered single-worker
executor (`Sched.Executor.newMetered 256 1`) started with `Runtime.startCarriers e 1` and launched with
`Runtime.Spawn.spawnCallerLane e actor`. No network, external service, model, live clock or `IO.sleep` is used.

**Boundary.** `LeanIn.Runtime.InlineStart` (`completed`, `deferred`), `Runtime.startInlineWithCancel`,
`Runtime.startInline`, public `Task.Async`/`Task.Ctx`/`Task.Cancel` (`new`/`id`/`isSet`/`cancel`),
`Executor.snapshot` (`held`, `inject.length`), `Executor.metrics` carrier tid rows; the observation is the single
`record:inlinestart|case=AP4|...` line.

**Given.** A fresh metered single-worker executor and owner-lane actor; a fresh caller-supplied `Task.Cancel`;
synchronous computations whose `step` records the body thread and token, calls its continuation inline, then sets a
post-continuation marker; public snapshots before and immediately after each start call.

**When.**

1. Capture the actor context and caller thread id, take `Executor.snapshot`, and check the supplied token is unset.
   Call `Runtime.startInlineWithCancel ctx suppliedCancel a11` with a body that checks `ctx.cancel.id` equals the
   supplied token id, records its thread, calls `k 11`, then sets a post-continuation marker. Immediately inspect the
   returned outcome, the marker, the body thread, the public metered worker mapping, and a fresh snapshot.
2. Reuse the same supplied token in a second synchronous `Runtime.startInlineWithCancel` call with a body yielding
   `12` on the caller thread. Then call public `Task.Cancel.cancel suppliedCancel` and check `Task.Cancel.isSet`.
3. Take a fresh snapshot and call `Runtime.startInline ctx a13` with a fresh-token body that records its thread and
   observes that the body context's `Task.Cancel.id bodyCtx.cancel` differs from the caller context's
   `Task.Cancel.id ctx.cancel`, calls `k 13`, then sets a post-continuation marker. Immediately inspect outcome,
   value, marker, thread, metered worker mapping, token freshness, and snapshot.

**Then.** Exactly one `record:inlinestart|case=AP4|` line with fields in this order:

```
withCancelOutcome
withCancelValue
withCancelPreReturn
withCancelOnCaller
withCancelWorker
withCancelTokenPassed
withCancelHeldBefore
withCancelHeldAfter
withCancelInjectAfter
tokenSetBefore
tokenSetAfter
tokenReuseOutcome
tokenReuseValue
tokenReuseOnCaller
tokenCancelableAfter
startInlineOutcome
startInlineValue
startInlinePreReturn
startInlineOnCaller
startInlineWorker
startInlineTokenFresh
startInlineHeldBefore
startInlineHeldAfter
startInlineInjectAfter
```

The expected record is:

```
record:inlinestart|case=AP4|withCancelOutcome=completed|withCancelValue=11|withCancelPreReturn=yes|withCancelOnCaller=yes|withCancelWorker=0|withCancelTokenPassed=yes|withCancelHeldBefore=0|withCancelHeldAfter=0|withCancelInjectAfter=0|tokenSetBefore=no|tokenSetAfter=no|tokenReuseOutcome=completed|tokenReuseValue=12|tokenReuseOnCaller=yes|tokenCancelableAfter=yes|startInlineOutcome=completed|startInlineValue=13|startInlinePreReturn=yes|startInlineOnCaller=yes|startInlineWorker=0|startInlineTokenFresh=yes|startInlineHeldBefore=0|startInlineHeldAfter=0|startInlineInjectAfter=0
```

**Why.** The record binds synchronous inline completion to the caller thread and worker 0, the pre-return
continuation observation, the exact result values, the supplied token's identity/untouched state/reuse/remaining
cancelability, the fresh token of `startInline`, and the absence of queued executor work before and after each call.

**Limits.** The synchronous path still allocates one internal state cell and `startInline` mints one fresh
`Task.Cancel`; the snapshot zeros assert zero queued executor work, not zero heap allocation. A synchronous throw
propagates to the caller with no handle; custom `Task.Async` implementations that resume from another thread before
`step` returns are unsupported. No timing or allocation-count assertion is made.

## AP5 — Inline first-step suspension returns a standard handle; route completion and cancellation cleanup

**Actor.** A public worker-0 owner-lane actor on a fresh metered single-worker executor and carrier (same setup as
AP4), with public `Task.Join` gates, `Task.Async.await`, `Task.Join`/`Task.Item` route operations, `Task.Cancel`/
`Task.onCancel`/`Task.cancel`, and `Executor.snapshot`/`metrics`. No network, external service, model, live clock or
`IO.sleep` is used.

**Boundary.** `Runtime.startInlineWithCancel`, `Runtime.startInline`, `InlineStart.deferred`, deferred
`Task.Task` handle (`cell : Task.Join α`, `token : Task.Cancel`), public `Task.Async.await`, `Task.Join`
gates/`value?`, `Task.cancel`/`Task.onCancel`/`Task.Cancel` flags, and `Executor.snapshot`. The observation is the
single `record:inlinestart|case=AP5|...` line.

**Given.** A fresh metered single-worker executor and owner-lane actor; public `Task.Join` gates and handles;
counters for body completion, post-cancel body continuation, cleanup runs and deferred completion; snapshots
immediately before and after each start call.

**When.**

1. **Normal-route completion.** Create gate `g1` and a handle `⟨g1, token⟩`; build a computation whose step awaits
   `g1` through `Task.Async.await` and then returns `21`. Take a snapshot, call `Runtime.startInline ctx a21`,
   take another snapshot, and inspect the returned outcome, handle pending state, handle token freshness and
   snapshot counts. Resolve `g1` through `Task.Join.resolveFirst? g1 push ()` using the actor's captured push route,
   await the returned handle with `Task.Async.await`, then read its cell value and the actor thread id for worker
   mapping.
2. **Supplied-token cancellation with cleanup.** Create gate `g2`, a fresh supplied token and a computation whose
   step awaits `g2` then increments a body-after counter and returns `100`. Call
   `Runtime.startInlineWithCancel ctx suppliedCancel a2`; immediately inspect outcome, pending handle state, token
   pairing, token unset state and snapshot counts. Register a counted cleanup through
   `(Task.onCancel handle cleanupAsync).step` on the actor context and capture the returned Bool. Call
   `Task.cancel handle push 99` and check the supplied token is set. Resolve `g2` as a control, await the handle,
   and read the awaited value, cell value, cleanup count, body-after count and thread id for worker mapping. Call
   `Task.cancel handle push 100` a second time, push and await a public marker gate so queued items are processed,
   then verify the cell value and cleanup count are unchanged.

**Then.** Exactly one `record:inlinestart|case=AP5|` line with fields in this order:

```
deferredOutcome
deferredHandlePending
deferredHeldBefore
deferredHeldAfter
deferredInjectAfter
deferredFreshToken
deferredCompleteValue
deferredCellValue
deferredCompletionWorker
cancelStartOutcome
cancelHandlePending
cancelHeldAfter
cancelInjectAfter
cancelSuppliedTokenPaired
cancelSuppliedTokenSetBefore
cancelCleanupRegistered
cancelSuppliedTokenSetAfter
cancelGateReleased
cancelValue
cancelCellValue
cancelCleanupCount
cancelCleanupBeforeSettle
cancelBodyAfterCount
cancelSecondCellValue
cancelSecondCleanupCount
cancelSettledOnce
cancelWorker
```

The expected record is:

```
record:inlinestart|case=AP5|deferredOutcome=deferred|deferredHandlePending=yes|deferredHeldBefore=0|deferredHeldAfter=0|deferredInjectAfter=0|deferredFreshToken=yes|deferredCompleteValue=21|deferredCellValue=some:21|deferredCompletionWorker=0|cancelStartOutcome=deferred|cancelHandlePending=yes|cancelHeldAfter=0|cancelInjectAfter=0|cancelSuppliedTokenPaired=yes|cancelSuppliedTokenSetBefore=no|cancelCleanupRegistered=yes|cancelSuppliedTokenSetAfter=yes|cancelGateReleased=yes|cancelValue=99|cancelCellValue=some:99|cancelCleanupCount=1|cancelCleanupBeforeSettle=yes|cancelBodyAfterCount=0|cancelSecondCellValue=some:99|cancelSecondCleanupCount=1|cancelSettledOnce=yes|cancelWorker=0
```

**Why.** The record binds suspension to `.deferred` with a pending standard handle, a fresh token for
`startInline`, the supplied token paired for `startInlineWithCancel`, zero queued work at suspension, normal-route
completion value `21` on worker 0, cancellation settling the handle to `99` with exactly one cleanup run before
settlement, no post-cancel body continuation even after releasing the gate, and idempotent repeated cancellation.

**Limits.** The deferred path allocates a `Join` cell and standard handle and, for `startInline`, a fresh token;
the supplied token's ownership passes to a deferred handle. Snapshot zeros assert no queued spawn item at
suspension, not zero allocation. Bare `Task.Cancel.cancel` only sets the flag and drains watches; the handle's
`Task.cancel` is the settlement trigger. No timing or latency claim is made.

### Base observation (new surface)

**Reachability.** `new surface` at base `260dfda1988fcfa342b0ff178bab494389675663`.

The intended public boundary (`LeanIn.Runtime.InlineStart` with `completed`/`deferred`, `Runtime.startInline` and
`Runtime.startInlineWithCancel`) is genuinely absent under any name at that base. `tests/inline-start-contract.sh BASE`
observes it on the tree selected by `LEANIN_ROOT` with two separately named roles on each of two detectors:

- **Absence evidence (compile probe).** A temporary probe imports `LeanIn` and `#check`s
  `LeanIn.Runtime.InlineStart`, `LeanIn.Runtime.InlineStart.completed`, `LeanIn.Runtime.InlineStart.deferred`,
  `LeanIn.Runtime.startInline` and `LeanIn.Runtime.startInlineWithCancel`. The compile fails with an
  unknown-identifier diagnostic for every one of those names.
- **Absence evidence (declaration search).** An exact word-bounded literal search over the base `LeanIn/` source
  for `LeanIn.Runtime.InlineStart`, `InlineStart.completed`, `InlineStart.deferred`, `def startInline` and
  `def startInlineWithCancel` finds zero hits.
- **Detector-validity control (compile probe).** The same probe path, compiler invocation and import resolves
  existing public declarations with exit `0`: `LeanIn.Task.Async.spawn`, `LeanIn.Task.Async.await`,
  `LeanIn.Task.Join.new`, `LeanIn.Runtime.Spawn.spawnCallerLane` and `LeanIn.Runtime.spawnShared`.
- **Detector-validity control (declaration search).** The same literal search over base `LeanIn/` source finds
  positive hits for `def Async.spawn`, `def Async.await`, `def Join.new`, `def spawnCallerLane` and
  `def spawnShared`.
- **Equivalent exposure check.** `Task.Async.step` runs a computation inline on the caller but has no outcome sum
  and no handle, cancellation or deferred settlement; `Task.Async.spawn`, `Runtime.Spawn.spawn` and
  `Runtime.spawnShared` return handles but always enqueue the first step through a route/inject and allocate
  `Join`, `Cancel` and an item. No existing public API returns `.completed value | .deferred handle` with the
  synchronous path leaving the supplied token untouched. No base public API exposes the intended boundary under
  another name. No reconstructed cut or waiver is used: this is `new surface`, and the approved contract bytes are
  pinned green on the final tree.

`BASE` prints:

```
record:inlinestartbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|controlCompile=resolved|controlSource=present
```

and exits `0` only when both absence fields are `yes` and both controls hold. A missing compiler, build, detector
or control is a setup error (`2`). BASE is a base-observation mode, not a scenario `Then`; it never fabricates an
assertion red.
