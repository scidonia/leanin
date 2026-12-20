# Reusable owner-lane await slots

`LeanIn.Task.Slot` is an opaque reusable completion cell with `new`, `complete`, `value?`, `reset` and `await`.
`complete` is first-wins and delivers registered waiters through the waiter context's shared route as deferred
items carrying the waiter's token; `await` runs inline when a value is already published, otherwise registers a
cancellation watch and one deferred waiter; `reset` refuses while any waiter remains and otherwise clears the
published value so the slot can be used again. `LeanIn.Runtime.AwaitSlot` is an opaque single-flight owner-lane
await slot with `new`, `start`, the stable error `closedError`, and the typed refusal
`AwaitSlotRefusal` (`busy`, `noOwnerCapability`, `closed`). It registers one preallocated reusable closed
settlement item through the caller context's `OwnerStop` capability, gives each await a fresh `Task.Cancel` and
rebuilt immutable `Task.Ctx`, delivers an accepted continuation as an owner-lane item carrying the caller token,
returns the slot to idle for sequential reuse, and settles an active await exactly once with `closedError` when
the owner stops before settlement.

The fixture below pins the public surface from outside with a standalone compiled driver on a fresh metered
two-worker executor. No private fields, internal queues, registries or representation are read, and no socket,
external service, model, live clock or `IO.sleep` is used. The watchdog bounds a hang only; no elapsed time or
latency is asserted.

## Interface boundary

```lean
namespace LeanIn.Task
def Slot (α : Type) : Type  -- opaque
namespace Slot
  def new {α : Type} : IO (Slot α)
  def complete {α : Type} (s : Slot α) (v : α) : IO Bool
  def value? {α : Type} (s : Slot α) : IO (Option α)
  def reset {α : Type} (s : Slot α) : IO Bool
  def await {α : Type} (s : Slot α) : Async α
end Slot
end LeanIn.Task

namespace LeanIn.Runtime
inductive AwaitSlotRefusal where
  | busy
  | noOwnerCapability
  | closed
deriving Inhabited, BEq, Repr

def AwaitSlot (α : Type) : Type  -- opaque
namespace AwaitSlot
  def closedError : IO.Error
  def new {α : Type} : IO (AwaitSlot α)
  def start {α : Type} (slot : AwaitSlot α) (ctx : Task.Ctx) (op : Task.Async α)
      (k : α → IO Unit) (abort : IO.Error → IO Unit) :
      IO (Except AwaitSlotRefusal Unit)
end AwaitSlot
end LeanIn.Runtime
```

Every scenario uses public operations only: `Task.Slot` operations, `Runtime.AwaitSlot` operations,
`AwaitSlotRefusal` constructors, `Task.Ctx` record updates and `Task.Ctx.unbound`, `Task.Cancel.new`/`set`/
`cancel`/`isSet`, `Task.Join` gates and `onReady`/`value?`/`resolveFirst?`, `Task.Async.ofIO`/`push`/`step`,
`Task.Item.ofAction`, `Runtime.Executor.newMetered`, `Runtime.startCarriers`, `Runtime.Spawn.spawnCallerLane`,
`Sched.Executor.stop`/`isStopping`/`metrics`, and one dedicated no-lane `IO.asTask` thread for the foreign
completion path in AP2. The driver prints one record line on stdout; diagnostics go to stderr.

## Running

From the repository root:

```sh
nix develop -c bash tests/await-slot-contract.sh AP2
nix develop -c bash tests/await-slot-contract.sh AP3
nix develop -c bash tests/await-slot-contract.sh BASE
```

The AP2 and AP3 invocations build `LeanIn:static`, the native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`), the core static export, and the chain's
archives, compile `tests/await-slot-contract.lean` from stdin to a temporary C file, link it against the
explicit archive list with `lake env leanc` in a temporary directory, and run the selected selector under a
watchdog. No tracked executable and no Lake target is added. `BASE` runs on the tree containing the fixture
(an isolated extraction of base `260dfda1988fcfa342b0ff178bab494389675663`) and does not compile the driver.

## Output grammar

One line on stdout:

```
record:awaitslot|case=<AP2|AP3>|<key>=<value>|...
```

Fields are unique, nonempty, in the exact order below, with no trailing `|` and no whitespace or `|` in a
value. `Option Nat` renders `none` or `some:<n>`; `Except AwaitSlotRefusal Unit` renders `ok` or
`error:busy|error:noOwnerCapability|error:closed`; booleans render `yes` or `no`; counts render decimal; error
text encodes spaces as `_`. A missing, repeated, extra, reordered, empty or malformed record or field value is a
setup error (`2`). A value mismatch against the scenario's `Then` is an assertion failure (`1`). The fixture
self-tests its parser on a canonical record and rejected near misses (missing, reordered, repeated, extra, empty
and trailing-pipe shapes) and validates the same near misses on the record it received.

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field of the selected scenario's `Then` holds, or BASE's absence and controls hold |
| 1 | the selected scenario's own `Then` failed from the record's named fields, or BASE observed the intended surface present |
| 2 | setup condition before the assertion: unknown selector, build/compile/link/run failure, missing/repeated/malformed record or field, failed parser or detector control, setup error, or watchdog expiry |

## AP2 — Slot lifecycle and cancellation, AwaitSlot reuse, owner-lane delivery and typed refusals

**Actor.** A public owner-lane caller (`Task.Async` launched on worker 0's lane of a fresh metered two-worker
executor through `Runtime.Spawn.spawnCallerLane` after `Runtime.startCarriers`), plus one dedicated in-process
`IO.asTask` thread with no runtime lane binding used only to invoke a captured operation continuation from
outside the owner lane for the foreign-completion case. The Slot phases use public calls with custom unbound
contexts whose shared push records delivered items so they can be fired explicitly.

**Boundary.** `LeanIn.Task.Slot.new`/`complete`/`value?`/`reset`/`await`, `LeanIn.Runtime.AwaitSlot.new`/
`start`, `AwaitSlotRefusal`, public `Task.Ctx`/`Task.Cancel`/`Task.Join`/`Task.Async`/`Task.Item`,
`Executor.metrics` carrier tid rows, and `Runtime.Spawn.spawnCallerLane`. The observation is the single
`record:awaitslot|case=AP2|...` line.

**Given.** A fresh `Slot Nat` and a fresh `AwaitSlot Nat`; fresh owner-lane caller on a fresh metered two-worker
executor; public gates, counters and captured continuation contexts; no live clock.

**When.**

1. On the fresh slot: `value?` before any completion; `await` on the empty slot with a continuation; `reset`
   while that waiter is registered; `complete 7`; fire the delivered waiter item; `complete 8`; `await` on the
   still-completed slot with a continuation that records whether it ran before the step returned; `reset` after
   consumption; `reset` again on the empty slot.
2. On a fresh slot: register an `await` under a fresh public `Task.Cancel` token context, cancel that token
   with `Task.Cancel.cancel` (which sets the flag and drains registered watch actions), call `reset`, call
   `complete 8`, and fire any delivered item.
3. On a fresh await slot: start op1, capturing its continuation and suspending; start a second operation while
   active; invoke op1's captured continuation with `41` on the dedicated no-lane thread; await the owner-lane
   continuation gate. Then start op2 on the same slot, invoke its captured continuation with `42` on the owner
   lane, and await its delivery gate. Then pass a public context with `ownerStop := none` to `start` with an
   operation that would record if run; then start a valid operation again, invoke its continuation with `43`,
   and await its delivery gate. Continuation worker indexes are derived from `Executor.metrics` carrier tid rows;
   a tid with no metered worker row is a setup error.

**Then.** Exactly one `record:awaitslot|case=AP2|` line with fields in this order:

```
slotInitial
slotDeferredPending
slotResetWhilePending
slotCompleteFirst
slotValueFirst
slotDeliveredCount
slotDeliveredValue
slotCompleteSecond
slotValueSecond
slotInlineBeforeReturn
slotInlineValue
slotResetAfterValue
slotResetValueAfter
slotResetEmpty
slotCancelPending
slotCancelRemoved
slotCancelAwaitCount
slotCanceledCompleteFirst
slotCanceledDelivered
awaitFirstStart
awaitBusyResult
awaitBusySecondOpRuns
awaitFirstValue
awaitFirstContinuationCount
awaitFirstContinuationWorker
awaitSecondStart
awaitSecondValue
awaitSecondContinuationCount
awaitSecondContinuationWorker
awaitNoOwnerResult
awaitNoOwnerOpRuns
awaitPostRefusalStart
awaitPostRefusalContinuationCount
awaitPostRefusalValue
```

The expected record is:

```
record:awaitslot|case=AP2|slotInitial=none|slotDeferredPending=yes|slotResetWhilePending=no|slotCompleteFirst=yes|slotValueFirst=some:7|slotDeliveredCount=1|slotDeliveredValue=7|slotCompleteSecond=no|slotValueSecond=some:7|slotInlineBeforeReturn=yes|slotInlineValue=7|slotResetAfterValue=yes|slotResetValueAfter=none|slotResetEmpty=yes|slotCancelPending=yes|slotCancelRemoved=yes|slotCancelAwaitCount=0|slotCanceledCompleteFirst=yes|slotCanceledDelivered=no|awaitFirstStart=ok|awaitBusyResult=error:busy|awaitBusySecondOpRuns=no|awaitFirstValue=41|awaitFirstContinuationCount=1|awaitFirstContinuationWorker=0|awaitSecondStart=ok|awaitSecondValue=42|awaitSecondContinuationCount=1|awaitSecondContinuationWorker=0|awaitNoOwnerResult=error:noOwnerCapability|awaitNoOwnerOpRuns=no|awaitPostRefusalStart=ok|awaitPostRefusalContinuationCount=1|awaitPostRefusalValue=43
```

**Why.** The record binds the slot's first-wins completion, waiter delivery, inline fast path, reset refusal
and reuse, cancellation removal and skipped delivery; and the await slot's single-flight busy refusal without
running the second operation, owner-lane continuation placement after foreign completion, sequential reuse, and
no-owner refusal that leaves the slot reusable.

**Limits.** `Slot.await` delivers through the waiter context's `resumeShared` route; waiter delivery order is
newest-first but no field asserts order. `Slot.reset` refuses while any waiter remains. `AwaitSlot.start` uses a
fresh `Task.Cancel` and rebuilt immutable `Task.Ctx` per await; raw asynchronous throws after suspension are not
part of AP2. No timing or latency claim is made.

### Base observation (new surface)

**Reachability.** `new surface` at base `260dfda1988fcfa342b0ff178bab494389675663`.

The intended public boundary (`LeanIn.Task.Slot` with `new`/`complete`/`value?`/`reset`/`await`,
`LeanIn.Runtime.AwaitSlot` with `new`/`start`/`closedError`, and `AwaitSlotRefusal` with its constructors) is
genuinely absent under any name at that base. `tests/await-slot-contract.sh BASE` observes it on the tree that
contains the fixture with two separately named roles on each of two detectors:

- **Absence evidence (compile probe).** A temporary probe imports `LeanIn` and `#check`s each of
  `LeanIn.Task.Slot`, `LeanIn.Task.Slot.new`, `LeanIn.Task.Slot.complete`, `LeanIn.Task.Slot.value?`,
  `LeanIn.Task.Slot.reset`, `LeanIn.Task.Slot.await`, `LeanIn.Runtime.AwaitSlot`, `LeanIn.Runtime.AwaitSlot.new`,
  `LeanIn.Runtime.AwaitSlot.start`, `LeanIn.Runtime.AwaitSlot.closedError`, `LeanIn.Runtime.AwaitSlotRefusal`,
  and its `busy`, `noOwnerCapability` and `closed` constructors. The compile fails with an unknown-identifier
  diagnostic for every one of those names.
- **Absence evidence (declaration search).** An exact word-bounded literal search over the base `LeanIn/` source
  for `LeanIn.Runtime.AwaitSlot`, `AwaitSlotRefusal`, `AwaitSlot.start`, `LeanIn.Task.Slot`, `namespace Slot`,
  `Slot.complete`, `Slot.reset` and `Slot.await` finds zero hits.
- **Detector-validity control (compile probe).** The same probe path, compiler invocation and import resolves
  existing declarations with exit `0`: `LeanIn.Task.Join.new`, `LeanIn.Task.Async.await`,
  `LeanIn.Task.Cancel.new`, `LeanIn.Task.Cancel.set`,
  `LeanIn.Sched.Executor.OwnerStop.register`, `LeanIn.Sched.Executor.OwnerStop.commitOwner` and
  `LeanIn.Runtime.PinnedConn.route`.
- **Detector-validity control (declaration search).** The same literal search over base `LeanIn/` source finds
  positive hits for `Task.Join`, `Task.Async`, `Task.Cancel`, `OwnerStop` and `PinnedConn.route`.
- **Equivalent exposure check.** Base `Task.Join` is a native one-shot completion cell with
  `resolveFirst?`/`onReady`/`value?`, but has no first-wins public `complete : IO Bool` without a push route, no
  reusable `reset` API and no shared-route deferred-waiter delivery surface in this shape. `Task.Async.spawn`
  and `Task.Task` expose handles rather than a reusable completion slot; `Task.Cancel` is a token, not a
  completion cell; `Sched.Executor.OwnerStop.register`/`commitOwner` are low-level stop-capability operations
  without an await-slot state machine, typed `.busy`/`.noOwnerCapability`/`.closed` refusals or a stable
  `closedError`; `PinnedConn.route` requires a pinned connection, allocates fresh registration/context/token per
  call and has no reusable single-flight slot or refusal surface. No base public API exposes the intended
  boundary under another name. No reconstructed cut or waiver is used: this is `new surface`, and the approved
  contract bytes are pinned green on the final tree.

`BASE` prints:

```
record:awaitslotbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|controlCompile=resolved|controlSource=present
```

and exits `0` only when both absence fields are `yes` and both controls hold. A missing compiler, build,
detector or control is a setup error (`2`). BASE is a base-observation mode, not a scenario `Then`; it never
fabricates an assertion red.

## AP3 — AwaitSlot stop settlement, refused completion, caller-token cancellation and sync-throw cleanup

**Actor.** A public owner-lane caller on a fresh metered two-worker executor per phase (public
`Executor.newMetered 256 2`, `Runtime.startCarriers`, `Runtime.Spawn.spawnCallerLane`) with public `Task.Join`
gates and public `Task.Cancel` tokens. No network, external service, model or live clock is used; the watchdog
bounds a hang only.

**Boundary.** `LeanIn.Runtime.AwaitSlot.new`/`start`/`closedError`, `AwaitSlotRefusal` constructors, public
`Task.Ctx`/`Task.Cancel`/`Task.Join`/`Task.Async`/`Task.Item`, and `Sched.Executor.stop`/`isStopping`/
`metrics`. The observation is the single `record:awaitslot|case=AP3|...` line.

**Given.** Four fresh phases, each with its own fresh executor, carriers, owner-lane actor, `AwaitSlot Nat`,
public gates and counters. A stopped executor is never reused for a later phase.

**When.**

1. **Stop settlement while active.** Start an operation that suspends and captures its continuation; publish
   owner stop with `Sched.Executor.stop`; await the gate the abort callback resolves. Record the abort count,
   error identity/message and worker, continuation count, a `start` on the retired slot with an operation that
   would record if run, then repeat stop and drive one marker item through the owner lane before reading the
   abort count again.
2. **Refused completion commit / retired with abort.** Start an op that captures its continuation; publish stop;
   confirm `Executor.isStopping`; invoke the captured continuation before the queued closed item runs; call
   `start` on the transitioned slot; await the closed-item abort gate; read continuation/abort counts and worker;
   call `start` again after the closed item.
3. **Caller-token cancellation.** Create a separate public caller `Task.Cancel`, build a public `Task.Ctx`
   record update preserving the owner-lane capability and routes with that token, and start an op with it. Set
   the caller token with `Task.Cancel.set` (observed with `Task.Cancel.isSet`); invoke the op's captured
   continuation with `41`; push a marker item behind the queued completion item on the owner lane and await its
   gate so the skipped completion item has been processed. Then start a fresh op with the actor's own live
   context, invoke it with `44` and await its delivery gate.
4. **Synchronous throw cleanup.** Start an op whose `step` throws `IO.Error.userError "await-slot-sync-throw"`
   synchronously after registration; catch the rethrown error and record its message and abort count; then start
   a fresh op on the same slot, invoke it with `45` and await its delivery gate.

Continuation and abort worker indexes are derived from `Executor.metrics` carrier tid rows; a tid with no
metered worker row is a setup error.

**Then.** Exactly one `record:awaitslot|case=AP3|` line with fields in this order:

```
stopStart
stopContinuationCount
stopAbortCount
stopAbortIsClosedError
stopAbortMessage
stopAbortWorker
stopPostStart
stopPostStartOpRuns
stopRepeatAbortCount
refusedStart
refusedStopPublished
refusedCompletionCalled
refusedPostCompletionStart
refusedContinuationCount
refusedAbortCount
refusedAbortIsClosedError
refusedAbortWorker
refusedPostAbortStart
cancelStart
cancelCallerTokenSet
cancelCompletionCalled
cancelContinuationCount
cancelAbortCount
cancelPostCompletionStart
cancelPostContinuationCount
cancelPostContinuationWorker
cancelPostValue
throwStartThrew
throwMessage
throwAbortCount
throwPostStart
throwPostContinuationCount
throwPostContinuationWorker
throwPostValue
```

The expected record is:

```
record:awaitslot|case=AP3|stopStart=ok|stopContinuationCount=0|stopAbortCount=1|stopAbortIsClosedError=yes|stopAbortMessage=AwaitSlot:_the_owner_stopped_before_the_await_settled|stopAbortWorker=0|stopPostStart=error:closed|stopPostStartOpRuns=no|stopRepeatAbortCount=1|refusedStart=ok|refusedStopPublished=yes|refusedCompletionCalled=yes|refusedPostCompletionStart=error:closed|refusedContinuationCount=0|refusedAbortCount=1|refusedAbortIsClosedError=yes|refusedAbortWorker=0|refusedPostAbortStart=error:closed|cancelStart=ok|cancelCallerTokenSet=yes|cancelCompletionCalled=yes|cancelContinuationCount=0|cancelAbortCount=0|cancelPostCompletionStart=ok|cancelPostContinuationCount=1|cancelPostContinuationWorker=0|cancelPostValue=44|throwStartThrew=yes|throwMessage=await-slot-sync-throw|throwAbortCount=0|throwPostStart=ok|throwPostContinuationCount=1|throwPostContinuationWorker=0|throwPostValue=45
```

**Why.** The record binds exactly-once stop settlement with the stable closed error on the owner lane, no
operation run on a closed start, refused commit retirement and single abort, caller-token cancellation skipping
the continuation while the accepted commit returns the slot to idle, and synchronous-throw cleanup leaving the
slot reusable. No duplicate abort or continuation is accepted.

**Limits.** Stop and refused phases rely on public stop registration and owner-lane drain semantics; a raw
asynchronous throw after suspension has no settlement channel here and is not given a test phase; caller-token
cancellation skips the continuation item through the item's token gate while the accepted commit still returns
the slot to idle; no token or context reuse is claimed; `PinnedConn`/`Net` are not wired; no timing or latency
is asserted.

### Base observation (new surface)

AP3 shares the AP2 base observation contract: `new surface` at base
`260dfda1988fcfa342b0ff178bab494389675663`, established by the same `BASE` compile probe, declaration search,
same-run detector-validity controls and equivalent-exposure check. No assertion red, reconstructed cut or waiver
is staged; the approved contract is pinned green on the final tree.

## Paths

- `tests/await-slot-contract.md`
- `tests/await-slot-contract.sh`
- `tests/await-slot-contract.lean`
