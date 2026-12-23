# 21 — Async executor primitives: waits, completion slots, inline start, direct blocking and stream mailboxes

This chapter records the design, semantics, limits and rejected alternatives for the async and
executor bookkeeping work: condition-variable waits replacing 1 ms polling, constant-time drain
ticket settlement, executor/pool/loop allocation and thread-id trims, a reusable completion and
owner-lane await slot, inline first-step start, a direct blocking continuation, and a bounded
stream-job mailbox. The implemented surface lives in
[`LeanIn/Runtime/Scope.lean`](../../LeanIn/Runtime/Scope.lean),
[`LeanIn/Sched/Executor.lean`](../../LeanIn/Sched/Executor.lean),
[`LeanIn/Sched/PoolStep.lean`](../../LeanIn/Sched/PoolStep.lean),
[`LeanIn/Sched/LaneProvenance.lean`](../../LeanIn/Sched/LaneProvenance.lean),
[`LeanIn/Runtime/Io.lean`](../../LeanIn/Runtime/Io.lean),
[`LeanIn/Runtime/Driver.lean`](../../LeanIn/Runtime/Driver.lean),
[`LeanIn/Runtime/Basic.lean`](../../LeanIn/Runtime/Basic.lean),
[`LeanIn/Runtime/Net.lean`](../../LeanIn/Runtime/Net.lean),
[`LeanIn/Task/Slot.lean`](../../LeanIn/Task/Slot.lean),
[`LeanIn/Runtime/AwaitSlot.lean`](../../LeanIn/Runtime/AwaitSlot.lean),
[`LeanIn/Runtime/InlineStart.lean`](../../LeanIn/Runtime/InlineStart.lean),
[`LeanIn/Runtime/Blocking.lean`](../../LeanIn/Runtime/Blocking.lean) and
[`LeanIn/Runtime/StreamMailbox.lean`](../../LeanIn/Runtime/StreamMailbox.lean).

The design decisions for this work live in this page. **No new `docs/decisions.md` Dxx entry is
added** by this work: D40 was the last decision entry when it landed, and existing decision history in
[`docs/decisions.md`](../decisions.md) is unchanged; D42 later records the per-worker ownership binding
and chosen-worker stream-job primitives. The page is design and contract documentation,
not a scheduler or progress proof; it makes **no general scheduler/progress proof claim** and **no
integrated serve-route claim**. The awaitability rows for every new public effect verb are in
[`docs/interface.md`](../interface.md), whose existing rows and refusal-voice table are preserved.
The measured campaign and its limits are in [`docs/PERFORMANCE.md`](../PERFORMANCE.md).

## 1. Implemented changes

### Condition-variable and cell waits (condvar wait)

The targeted wait loops no longer read a flag after `IO.sleep 1`: there is no `IO.sleep` polling on
the targeted paths, and no new per-push signal hook is added. They wait on the executor's existing
condition variables and parked accounting, or use bounded native idle-wait polling where the driver
must keep servicing the native loop:

- `LeanIn/Sched/Executor.lean`: `Executor.waitFinished` awaits its own `finishedCv` under the shared
  cell's lock, and `noteFinished` sets `finished` and notifies `finishedCv` in the same section, so
  a parallel caller never competes for a carrier's `notifyOne` wake. `Executor.waitForOwnerPollDrain`
  is the owner-poll condvar wait used by `Executor.drainAfterStop`; it records itself in `parked`,
  consumes one wake token like `waitForWork`, and releases on an owner-poll prompt, a closed
  owner-poll sink, ready work, a wake token or worker `0`'s readiness — never on `stopping` alone.
  These are runtime plumbing, not public boundary operations.
- Carrier exit is an executor cell: `carrierExitState`/`carrierExitCv` with `Executor.noteCarrierExit`,
  `notifyCarrierWaiters`, `resetCarrierExit`, `carrierExited` and `waitCarrierExitOrReady`. The
  narrow [`LeanIn/Runtime/Basic.lean`](../../LeanIn/Runtime/Basic.lean) edit calls
  `e.noteCarrierExit` in `launchCarrier`'s finalizer (so a failure before the shift starts still
  publishes an exit) and `e.resetCarrierExit` at `startCarriersOn`'s entry. `Net.waitCarriers`
  waits on that condition with `done` as its ready predicate and observes `Carriers.anyFinished`,
  `Executor.carrierExited` and the completion cell, so a carrier that leaves without a completion
  still ends the wait and returns the existing no-result error.
- Stopping-drain driver waits in `Driver.blockOnWith`, `blockOnIo`, `blockOnCarrierLoop` and
  `Net.blockOnPinnedCarrierLoop` use bounded native idle-wait polling via the existing
  `Io.driveOnce`/`CarrierLoop.driveOnce` optional `idleWaitMs := some 5` (a 5 ms cap): raw
  submissions wake immediately on their async wake, while executor-only completions are rechecked
  within the cap. `Executor.drainAfterStop` remains the owner-poll condvar (`waitForOwnerPollDrain`)
  exception. `blockOnWith` runs `Io.driveOnce false (idleWaitMs := some 5)` after its completion
  recheck; `blockOnIo`, `blockOnCarrierLoop` and `blockOnPinnedCarrierLoop` drive with
  `idleWaitMs := some 5` when the executor is stopping and otherwise wait on `waitForWork`. No new
  per-push notification hook or WaitCell field is added.

**Residual limit.** `LeanIn/Runtime/Io.lean`'s `CarrierLoop.beginStopAndDrainRehomeDeliveries`
keeps its bounded 1 ms `IO.sleep 1` cadence. Only the loop's owning thread may service the
committed rehome deliveries it must drain, so a pure condition wait could deadlock the delivery it
has to drive; the residual cadence is documented here and in the performance record and is excluded
from the no-sleep contract AP1.

### Constant-time drain ticket settlement (drain/ticketing)

`DrainState.tickets` in [`LeanIn/Runtime/Scope.lean`](../../LeanIn/Runtime/Scope.lean) is a
`Std.HashMap Nat (Option (IO Unit))` keyed by ticket identity, with no separate ticket-order list.
`Drain.admit` inserts in expected O(1); `Drain.Ticket.settle` checks and erases its id in expected
O(1), preserving first-wins settlement and every count. A timeout or abort trigger takes the live
cancel actions once, sorts their ids descending solely on that path (expected O(n log n)) to keep
newest-first cancel-action order, and runs the actions outside the episode lock. Public `Drain`
behavior is unchanged: first-wins settlement and close, accepted/settled/cancel counts, idempotent
close, refusal after stop, and `cancelFailures` accounting. The existing drain behavior contracts
remain the behavioral evidence.

### Executor, pool and loop allocation and thread-id trims (allocation/tid trims)

Public results, metrics, snapshots, placement and wake semantics are unchanged; these changes only
trim bookkeeping allocations and duplicate reads on existing paths:

- [`LeanIn/Sched/PoolStep.lean`](../../LeanIn/Sched/PoolStep.lean) is an internal helper defining
  `Pool.TakeStep` and `Pool.takeStep`, which mirrors `Pool.takeReport`'s LIFO allowance decision and
  refresh with an `Option` flush instead of a list. `Pool.lean`, `Pool.takeReport` and the model
  projection are unchanged.
- In `LeanIn/Sched/Executor.lean`, `attemptPinned` returns a private small `PinnedAttempt` instead
  of nested `Option`, the non-reporting take path (`takeFor`) uses `Pool.takeStep` with a small
  `takeOrdinaryStep`, and `popInject` takes the front of the inject deque without wrapping a pair or
  writing the state when empty. The full `TakeReport` is still built only on the reporting path.
  `recordCarrierTidAt` accepts the thread id already read at carrier start, and
  [`LeanIn/Sched/LaneProvenance.lean`](../../LeanIn/Sched/LaneProvenance.lean)'s `withLaneTid`
  performs the single `IO.getTID` read used by the carrier shift; public `currentLane?` behavior is
  unchanged.
- `LeanIn/Runtime/Io.lean`'s `CarrierLoop.driveOnce` and `driveOnceDefaultOutcome` use private small
  results (`WheelPop`, `Due`, `DirectDue`) for no-work, no-deadline and no-direct paths, avoiding
  empty-array and option/pair wrappers; event dispatch, poll timeouts, direct/stall/wheel ordering,
  the return value and the existing direct-route blocks are unchanged.

**Evaluated and deferred.** Owner-lane event batching is evaluated and deferred: per-item coalescing
already exists through the pinned readiness and local-ready words, and batching would change wake
and stop observability without a shown per-request saving; owner-lane batching is unchanged.
Cross-call TLS `gettid` caching is deferred because there is no native TLS storage without a C
change; only the within-call reuse is implemented, and `currentLane?` still reads the thread id per
call.

### Reusable completion slot and owner-lane await slot (await slot)

[`LeanIn/Task/Slot.lean`](../../LeanIn/Task/Slot.lean) defines opaque `LeanIn.Task.Slot α`: one
`Std.Mutex` over the published `Option α` and a private waiter list, with no native join cell and
no per-await `Task`, `Task.Cancel` or `Task.Join` allocation. Its operations are `new`,
`complete : Slot α → α → IO Bool` (first-wins; taken waiters are delivered outside the lock through
each waiter's captured shared route as deferred items carrying its token, newest first),
`value? : Slot α → IO (Option α)` (synchronous read), `reset : Slot α → IO Bool` (refuses while any
waiter remains and leaves the slot unchanged; otherwise clears the published value to `none`,
idempotently) and `await : Slot α → Task.Async α` (inline through `k v ctx` when already published;
otherwise registers a cancellation watch and one deferred waiter).

[`LeanIn/Runtime/AwaitSlot.lean`](../../LeanIn/Runtime/AwaitSlot.lean) defines opaque
`LeanIn.Runtime.AwaitSlot α`, the typed refusal `AwaitSlotRefusal` (`.busy`, `.noOwnerCapability`,
`.closed`) and the stable error `AwaitSlot.closedError` with message
`"AwaitSlot: the owner stopped before the await settled"`. `AwaitSlot.new` preallocates one reusable
closed-settlement item and starts in the idle state; `AwaitSlot.start` requires the caller context's
`OwnerStop` capability (else `.noOwnerCapability` before any state or registration change), refuses
an active slot with `.busy` and a retired or stopped slot with `.closed`, registers the preallocated
closed item through that capability, and runs the operation under a fresh `Task.Cancel`, a claimed
fresh generation and a rebuilt immutable `Task.Ctx` preserving the caller's routes, owner
capability, firing identity, executor token, worker metadata, owner wake, shared-admission route and
ambient local.

An accepted completion commit delivers the caller's continuation as an owner-lane item carrying the
caller's token (so cancelling the caller skips the continuation) and returns the slot to idle for
sequential reuse; a refused commit transitions the slot to retired with the abort pending for the
stop's queued closed item, which invokes the abort exactly once with `closedError`. Cleanup is
**generation-scoped**: the completion, refused-registration and synchronous-throw paths update the
slot state only while the start's claimed generation is still active, so a synchronous throw's
cleanup cannot reset a newer active await after an earlier await completed and yielded the slot; a
synchronous throw from the operation's step cancels its registration, returns its generation to
idle when still current and rethrows.
A raw asynchronous throw after suspension has no settlement channel here and leaves the slot active
with its abort pending until the owner stops; that limit is stated rather than given a new channel.
Sequential reuse is the supported pattern; concurrent awaits on one slot are refused with `.busy`.

**Evaluated and rejected.** Reusing a `Task.Cancel` token across awaits is rejected because token
settlement, cleanup accounting and cancellation watches are monotone per computation; mutating or
sharing the caller's `Task.Ctx` is rejected because the context carries the routes and firing
identity every step reads, so each active await gets a fresh token and rebuilt context.
`PinnedConn` integration of `AwaitSlot` is rejected for this work: per-connection integration would
still pay the `OwnerStop` stop-hook list append and a fresh context and token per await, and a
concurrency fallback would complicate exactly-once settlement. `PinnedConn` and `Net` are not wired
to `AwaitSlot`. The lifecycle, owner-lane delivery, typed refusals, stop settlement and
cancellation behavior are pinned by `tests/await-slot-contract.md` AP2 and AP3.

### Inline first-step start (inline start)

[`LeanIn/Runtime/InlineStart.lean`](../../LeanIn/Runtime/InlineStart.lean) defines
`InlineStart α` with `.completed (value : α)` and `.deferred (handle : Task.Task α)`, plus
`Runtime.startInline` and `Runtime.startInlineWithCancel`. Both build the child context as
`{ ctx with cancel := cancel }` preserving every other field and call the computation's first step
synchronously on the calling thread. A synchronous completion — the continuation called before
`step` returns — returns `.completed v` with no `Task.Join`, `Task.Item`, inject/queue push or
`Task.Task` handle. `startInlineWithCancel` uses the caller-supplied reusable scope token and
allocates no token; `startInline` mints one fresh child token and drops it on the synchronous path.
A suspending step allocates a `Task.Join` cell, pairs it with the token as a standard `Task.Task α`,
settles it through `Task.settleCompleted` on the completion's shared route, and returns
`.deferred handle` with the ordinary task layer's await, cancel and finalizer behavior. A
synchronous throw from `step` propagates to the caller with no handle and no cleanup object.

**Contract and limits.** Both verbs allocate one internal state cell even on the synchronous path,
and `startInline` always allocates one fresh `Task.Cancel`. The deferred path still pays the `Join`
cell, standard handle and token; no allocation claim is made for the suspended path. A suspending
step's continuation must not be called concurrently before `startInline` or
`startInlineWithCancel` returns: executor-driven operations satisfy this, and a custom `Task.Async`
implementation that resumes its continuation from another thread before `step` returns is
unsupported. On a synchronous completion the supplied token is left untouched and may be reused for
sequential synchronous handlers; on a deferred completion the returned handle pairs and settles the
supplied token, after which it must not be shared with another live handle. Cancellation before the
returned handle exists is not exposed. No placement guarantee changes: `Task.Async.spawn`,
`Runtime.Spawn.spawn` and `Runtime.spawnShared` remain deferred. Contracts:
`tests/inline-start-contract.md` AP4 and AP5.

### Blocking-pool direct continuation (blocking direct)

[`LeanIn/Runtime/Blocking.lean`](../../LeanIn/Runtime/Blocking.lean) adds
`BlockingPool.submitContinuation {α} (p : BlockingPool) (act : IO α)
(deliver : Except IO.Error α → BaseIO Unit) : IO Unit` and
`Runtime.spawnBlockingDirect {α} (p : BlockingPool) (ctx : Task.Ctx) (act : IO α)
(k : Except IO.Error α → Task.Ctx → IO Unit) : IO Unit`. `submitContinuation` appends one job
closure under the pool lock; a stopping pool refuses by throwing `IO.Error` with message
`"BlockingPool.submitContinuation: the pool is shutting down"` before enqueueing or notifying, so
neither the action nor the delivery runs. On a pool thread the closure runs `act` inside a catch,
turns a throw into `.error` and invokes `deliver` exactly once with the `.ok`/`.error` outcome, so a
failing action cannot kill a pool worker. `deliver` is `BaseIO` because it runs on the pool thread
and must not throw or panic. `spawnBlockingDirect` submits with a delivery that enqueues
`ctx.resumeShared (Task.Item.ofDeferred ctx (k r))`, so the continuation runs on a carrier rather
than the pool thread and is skipped by the item token gate when `ctx.cancel` is set; submission
refusal propagates before the action or delivery runs. Neither verb allocates or registers an
`IO.Promise`, derived stock `Task`, `Task.Join`, `Task.Task`, stop handle or `Hooks` witness; the
caller owns the job's liveness and routing.

The internal `PoolState.queue` is a `LeanIn.Data.Deque (IO Unit)`: `submit` appends with
`Deque.push` in O(1) amortised time, and `take` pops FIFO with `Deque.pop`, amortised O(1) with the
write-side reversal paid in one pop under the lock. All public `BlockingPool` operation signatures
and results, worker FIFO order, drain-on-stop and the existing stopping refusal
`"BlockingPool.submit: the pool is shutting down"` are unchanged. The queue change makes no claim
about the direct API or `Hooks`. `spawnBlockingE`, `spawnBlocking`, `Hooks`, `Leaf` and the D13/D7
primitive register are unchanged; the direct API adds no `Runtime.pending` witness. Contract:
`tests/direct-blocking-contract.md` AP6.

### Bounded stream job mailbox (stream mailbox)

[`LeanIn/Runtime/StreamMailbox.lean`](../../LeanIn/Runtime/StreamMailbox.lean) defines opaque
`Runtime.StreamMailbox α β`, `Ticket β` and `Job α β` behind private specs, plus
`SubmitResult β` (`.submitted (ticket : Ticket β)`, `.full`, `.closed`) and the stable error
`StreamMailbox.closedError` with message
`"StreamMailbox: the mailbox closed before the job completed"`. A mailbox is a bounded native
`LaneHandoff.Mpsc` data ring (capacity `≥ 1`, control ring capacity 1) with one short state mutex
holding the next job id, a phase (`open`, `sealed`, `cancelled`) and an outstanding `(id, slot)`
list for close and cancellation settlement; each job completion is a `Task.Slot` cell. It allocates
no `Task.Sync.Channel`, `Task.Task` handle per request or per-request owner-lane item.

- **Construction and owner wake.** `StreamMailbox.new capacity` refuses capacity `0` with a typed
  `IO.Error.userError` naming the capacity (out-of-range capacities are refused by `Mpsc.new`).
  `attachOwner mb target` delegates to `Mpsc.attachOwner`, requiring a `WakeTarget` with
  `ownerPush` and refusing a missing or duplicate route with no shared fallback. `awaitOwner`
  delegates to `Mpsc.awaitOwner`; `takeBatch max` returns a FIFO batch (or `.empty`/`.closed`) from
  `Mpsc.takeDataBatch`; `settle count` calls `Mpsc.settleInFlight` and returns the remaining
  in-flight count.
- **Submission.** `trySubmit mb payload` registers the outstanding `(id, slot)` entry before offering
  the job, returns `.submitted ticket` when `Mpsc.tryOffer` accepts it, and removes the entry on
  `.full` or `.closed`. `submit mb payload : Task.Async (SubmitResult β)` is the parking form over
  `Mpsc.offer`: it checks the phase, registers the outstanding entry and marks its id pending before
  offering, watches `ctx.cancel` so cancellation before admission removes the pending entry and
  enqueues nothing without calling the continuation, and unwatches on the offer continuation. The
  pending/outstanding entry synchronization keeps an accepted ticket outstanding across a
  cancellation-watch race and avoids stale entries: when the offer continuation wins it clears the
  pending id and re-inserts `(id, slot)` only if the watch race removed it and the slot is not
  already owner-settled, so cancellation before admission enqueues nothing, an accepted job is not
  retracted, and its ticket is settled exactly once by `Job.complete` or by `cancel`/`destroy`. The
  concurrent `accepted-vs-cancel` interleaving remains a public-API race and is not deterministically forced
  by AP8: AP8 covers deterministic queued/in-flight settlement, parked pre-admission cancellation and
  completion/cancel orders.
- **Completion and tickets.** `Job.payload` is the producer payload. `Job.complete result` calls
  `Task.Slot.complete` first-wins and then removes the job's id from the outstanding list
  (idempotent when absent), so it may run on the owner lane or another thread and delivers waiting
  tickets through each waiter's captured route. `Ticket.await` delegates to `Task.Slot.await`
  (inline when settled, deferred otherwise) and `Ticket.value?` reads the slot synchronously.
- **Seal, close and cancellation.** `sealData` and `close` are the same idempotent graceful seal:
  later submissions return `.closed`, parked producers settle `.closed`, accepted jobs remain
  drainable and their tickets remain pending until `Job.complete` or explicit cancellation; no
  ticket is settled automatically on seal. `cancel` and `destroy` are the same idempotent abrupt
  cancellation: the first call claims cancellation under the state lock and takes the outstanding
  list, then outside the lock destroys the ring (dropping queued jobs, waking parked producers
  `.closed` and the owner) and completes every taken slot first-wins with
  `StreamMailbox.closedError`; repeated calls redo nothing, and no state lock is held across `Mpsc`
  or `Task.Slot` calls.

**Limits.** Capacity is an exact bound `≥ 1`; per-submit allocation of one `Task.Slot` and its
ticket remains; the outstanding list uses O(n) filtering on `Job.complete` and O(n) claiming on
`cancel`/`destroy`; there is no `ParkedLane.Home`, `Task.Sync.Channel` or serve-route integration
and no throughput, fairness, progress or ordering claim beyond the existing `Mpsc` ring semantics.
Contracts: `tests/stream-mailbox-contract.md` AP7 and AP8.

The replacement of the outstanding/pending lists with `Std.HashMap`, `Std.TreeMap`, or a private
persistent bitwise trie is not adopted in this change: Lean 4.35 multi-threaded marking of a
published `Mpsc` job recursively marks shared mailbox state (MT-ref swaps re-mark the new state,
and a multi-threaded bucket `Array` is copied `O(capacity)` on each update), and the measured
candidate scaling did not meet the deterministic depth-1-vs-1024 bound. The lists therefore
remain with `O(n)` filtering and claiming, and a true expected-`O(1)` mutable map needs a native
map/shared-cell primitive deferred to a later change.

## 2. Preservation statements

- Existing `Task.Async.spawn`, `Runtime.Spawn.spawn` and `Runtime.spawnShared` keep their deferred
  placement and wake semantics; they were not rewritten in place.
- Existing `spawnBlockingE` and `spawnBlocking`, the `Hooks` structure and its pending witness, and
  the D13/D7 primitive register are unchanged; the direct blocking API is additive and allocates no
  `Hooks` witness, `IO.Promise`, derived stock `Task`, `Task.Join`, stop handle or fresh token.
- `ParkedLane.Home`, `Task.Sync.Channel`, `Mpsc` behavior and the `PinnedConn`/`Net` serve routes
  are unchanged. `PinnedConn` is not wired to `AwaitSlot`, and the stream mailbox is not wired into
  `ParkedLane.Home`, `Task.Sync.Channel` or any serve route: these primitives are not wired into routes
  (no route integration).
- Public `Executor` results, metrics, snapshots, placement and wake semantics, `Drain` behavior,
  `BlockingPool` public operation signatures and FIFO/drain-on-stop behavior, and the existing
  direct-route and native-drive loop blocks are unchanged.
- No new `docs/decisions.md` Dxx entry is added by this work; D42 later records the per-worker ownership
  binding and chosen-worker stream-job additions. New public effect verbs carry
  `**Awaitability:**` annotations and the rows in [`docs/interface.md`](../interface.md); the
  existing refusal-voice table (MT01–MT48, 82 rows) is unchanged, and `AwaitSlotRefusal` is a typed
  refusal vocabulary outside that table.

## 3. Contracts

| Contract | Fixture and selector | Surface pinned |
| --- | --- | --- |
| AP1 | `tests/async-wait-contract.sh` `AP1` | The seven changed wait functions contain no `IO.sleep` code call; `Io.CarrierLoop.beginStopAndDrainRehomeDeliveries` is excluded as the documented residual. |
| AP2 | `tests/await-slot-contract.sh` `AP2` | `Task.Slot` lifecycle, reset, inline/deferred/cancel behavior; `AwaitSlot` sequential reuse, owner-lane delivery and typed refusals. |
| AP3 | `tests/await-slot-contract.sh` `AP3` | `AwaitSlot` stop settlement exactly once with `AwaitSlot.closedError`, refused commit/retired behavior, caller-token cancellation and synchronous throw cleanup. |
| AP4 | `tests/inline-start-contract.sh` `AP4` | `startInline`/`startInlineWithCancel` synchronous completion on the caller lane, no queued item/inject residue, continuation before return. |
| AP5 | `tests/inline-start-contract.sh` `AP5` | Suspension returns a standard handle, completes via the context route, and cancels exactly once with no continuation after cancel. |
| AP6 | `tests/direct-blocking-contract.sh` `AP6` | `submitContinuation`/`spawnBlockingDirect`: exactly-once delivery, error capture, stopping-pool refusal, carrier continuation, cancellation skip, FIFO/drain-on-stop and unchanged Hooks witness. |
| AP7 | `tests/stream-mailbox-contract.sh` `AP7` | Mailbox capacity, `trySubmit` full/closed outcomes, FIFO `takeBatch`, first-wins `Job.complete`, `Ticket.await`/`value?` and owner wake. |
| AP8 | `tests/stream-mailbox-contract.sh` `AP8` | Seal drain, `cancel`/`destroy` first-wins settlement with `StreamMailbox.closedError`, parked `submit` settlement `.closed`, idempotence. |

Each fixture uses public APIs only, deterministic gates and no live clock or external network; the
fixtures assert behavior, not elapsed time. The existing lifecycle, owner-lane, cancellation,
executor, drain, blocking-pool and handoff contracts remain the preservation evidence for the
changed internal paths (`Drain`, `BlockingPool` queue, executor/pool/loop trims, and the wait
replacement).

## 4. Measurement connection and non-claims

The bounded paired campaign is `bench/async-primitives.sh` under the global heavy-build lock, with
raw records in `bench/results/async-primitives-<sha>.txt` and the metadata sidecar
`bench/results/campaign-<sha>.md`. Its arms are the `ExistingBench` scenarios `drain-settle`,
`blocking-submit`, `wait-finished`/`run-carriers` and `take-empty` (compiled from the same source
against the base archive and the candidate tree, alternating order across repeats) and the
candidate-only `NewPrimitivesBench` scenarios `slot-lifecycle` (`slot`/`join`), `inline-spawn`
(`inline`/`spawn-await`), `blocking-direct` (`direct`/`spawn`) and `stream-mailbox`
(`mailbox`/`mpsc`), whose records carry the optional `arm=<token>` field after `loadAfter`. Each
record is one invocation sample; no cross-invocation ratio is implied. AwaitSlot throughput is omitted
(AP2/AP3 own the lifecycle, owner-lane and cancellation behavior; there is no throughput claim), and
`blocking-direct`/`stream-mailbox` have no hard speed claim over their respective
baselines.

Limits recorded with the measurements: synthetic scenarios with no live clock; no CPU pinning by
the harness; shared-host load noise and the `take-empty` host-noise limit; the residual 1 ms
native-drive cadence in `Io.CarrierLoop.beginStopAndDrainRehomeDeliveries`; the per-submit
`Task.Slot` and ticket allocation in `StreamMailbox`; no `PinnedConn`/serve-route integration; the
custom-`Task.Async` callback contract for inline start; and the general limits of empirical timing
records. These are empirical measurements, not proofs: **no general scheduler/progress proof claim**
and **no integrated serve-route claim** are made, and the existing refinement position is unchanged.
