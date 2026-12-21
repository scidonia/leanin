# Bounded stream job mailbox

`LeanIn.Runtime.StreamMailbox` is an opaque bounded producer/owner mailbox for stream jobs over the native
`LaneHandoff.Mpsc` data ring and a per-job `Task.Slot` completion cell. Each accepted submission returns a
`Ticket` whose result the owner completes with `Job.complete` first-wins; `Ticket.await` runs inline when the
result is already settled and registers one deferred waiter otherwise, while `Ticket.value?` reads the current
`Option (Except IO.Error β)` synchronously. `StreamMailbox.attachOwner` delegates to `LaneHandoff.Mpsc` and
requires a strict `LaneHandoff.WakeTarget` carrying `ownerPush`, refusing a missing or duplicate route;
`awaitOwner` delegates to the same strict wake protocol, `takeBatch` drains FIFO jobs up to a maximum, and
`settle` reports the remaining in-flight count. `sealData`/`close` are the graceful seal: they refuse later
submissions with `.closed`, wake parked producers `.closed`, leave accepted jobs drainable with pending tickets,
and never settle tickets automatically. `cancel`/`destroy` are the abrupt idempotent claim-once cancellation:
they destroy the ring and settle every outstanding ticket first-wins with the public pure `closedError`, whose
message is `"StreamMailbox: the mailbox closed before the job completed"`.

The fixture below pins the public surface from outside with a standalone compiled driver on fresh metered
single-worker executors. No private fields, ring representation, outstanding list or executor representation
is read, and no socket, external service, model, live clock or `IO.sleep` is used. The watchdog bounds a hang
only; no elapsed time or latency is asserted.

## Interface boundary

```lean
namespace LeanIn.Runtime
def StreamMailbox (α β : Type) : Type  -- opaque
def Ticket (β : Type) : Type           -- opaque
def Job (α β : Type) : Type             -- opaque

namespace StreamMailbox
  def closedError : IO.Error
  inductive SubmitResult (β : Type) where
    | submitted (ticket : Ticket β)
    | full
    | closed
  def new {α β : Type} (capacity : Nat) : IO (StreamMailbox α β)
  def attachOwner {α β : Type} (mb : StreamMailbox α β) (target : LaneHandoff.WakeTarget) : IO Unit
  def trySubmit {α β : Type} (mb : StreamMailbox α β) (payload : α) : IO (SubmitResult β)
  def submit {α β : Type} (mb : StreamMailbox α β) (payload : α) : Task.Async (SubmitResult β)
  def awaitOwner {α β : Type} (mb : StreamMailbox α β) : Task.Async LaneHandoff.OwnerReady
  def takeBatch {α β : Type} (mb : StreamMailbox α β) (max : Nat) :
      IO (LaneHandoff.BatchOutcome (Job α β))
  def settle {α β : Type} (mb : StreamMailbox α β) (count : Nat) : IO UInt64
  def sealData {α β : Type} (mb : StreamMailbox α β) : IO Unit
  def close {α β : Type} (mb : StreamMailbox α β) : IO Unit
  def cancel {α β : Type} (mb : StreamMailbox α β) : IO Unit
  def destroy {α β : Type} (mb : StreamMailbox α β) : IO Unit
end StreamMailbox

namespace StreamMailbox.Ticket
  def await {β : Type} (t : Ticket β) : Task.Async (Except IO.Error β)
  def value? {β : Type} (t : Ticket β) : IO (Option (Except IO.Error β))
end StreamMailbox.Ticket

namespace StreamMailbox.Job
  def payload {α β : Type} (j : Job α β) : α
  def complete {α β : Type} (j : Job α β) (result : Except IO.Error β) : IO Bool
end StreamMailbox.Job
end LeanIn.Runtime
```

Every scenario uses public operations only: `StreamMailbox` operations and types, `Job.payload`/`complete`,
`Ticket.await`/`value?`, `LaneHandoff.WakeTarget` (`shared` and the target from `WakeRegistration.target`),
`Runtime.SharedWake.new`/`attach`/`close`, `Task.Join` gates and `resolveFirst?`/`onReady`/`value?`,
`Task.Async.ofIO`/`push`/`step`, `Task.Item.fireWith`, `Task.Ctx.unbound`, `Task.Cancel.new`/
`cancel`, `Std.Mutex`/`Std.Condvar` latches, `Runtime.Executor.newMetered`, `Runtime.startCarriers`,
`Runtime.Spawn.spawnCallerLane`, `Runtime.Carriers.stop`/`join`, and one off-lane `IO.asTask` thread used only
as the producer for owner wake acceptance. The driver prints one record line on stdout; diagnostics go to
stderr.

## Running

From the repository root:

```sh
nix develop -c bash tests/stream-mailbox-contract.sh AP7
nix develop -c bash tests/stream-mailbox-contract.sh AP8
nix develop -c bash tests/stream-mailbox-contract.sh BASE
```

The AP7 and AP8 invocations build `LeanIn:static`, the native archives (`netuv`, `pinned_cell`,
`lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`), the core static export, and the chain's
archives, compile `tests/stream-mailbox-contract.lean` from stdin to a temporary C file, link it against the
explicit archive list with `lake env leanc` in a temporary directory, and run the selected selector under a
watchdog. No tracked executable and no Lake target is added. `BASE` runs on the tree selected by `LEANIN_ROOT`
(defaulting to the repository root containing the fixture), does not compile the driver, and observes the
intended surface's absence with a compile probe, an exact word-bounded declaration search, and same-run
controls on both detectors.

## Output grammar

One line on stdout:

```
record:streammailbox|case=<AP7|AP8>|<key>=<value>|...
```

Fields are unique, nonempty, in the exact order below, with no trailing `|` and no whitespace or `|` in a
value. `SubmitResult` renders `submitted`, `full` or `closed` (the ticket itself is opaque); `Except IO.Error Nat`
renders `ok:<n>` or `error:<encoded-message>` where spaces become `_`; `Option (Except IO.Error Nat)` renders
`none` or `some:<outcome>`; booleans render `yes` or `no`; counts and remaining in-flight values render decimal.
A missing, repeated, extra, reordered, empty or malformed record or field value is a setup error (`2`). A value
mismatch against the scenario's `Then` is an assertion failure (`1`). The fixture self-tests its parser on a
canonical record and rejected near misses (missing, reordered, repeated, extra, empty and trailing-pipe shapes)
and validates the same near misses on the record it received.

### Exit codes

| status | meaning |
| --- | --- |
| 0 | every field of the selected scenario's `Then` holds, or BASE's absence and controls hold |
| 1 | the selected scenario's own `Then` failed from the record's named fields, or BASE observed the intended surface present |
| 2 | setup condition before the assertion: unknown selector, build/compile/link/run failure, missing/repeated/malformed record or field, failed parser or detector control, setup error, or watchdog expiry |

## AP7 — Capacity/FIFO trySubmit, takeBatch max, Job.complete, Ticket await/value and owner wake

**Actor.** A public owner-lane caller (`Task.Async` launched on worker 0 of a fresh metered single-worker
executor through `Runtime.Spawn.spawnCallerLane` after `Runtime.startCarriers e 1`), with a strict owner route
built through public `Runtime.SharedWake.new e 0`, `Runtime.SharedWake.attach` returning `.attached reg`,
`reg.target` and `StreamMailbox.attachOwner`, plus one dedicated off-lane `IO.asTask` producer thread with no
runtime lane binding used only to submit one job for owner wake acceptance.

**Boundary.** `LeanIn.Runtime.StreamMailbox.new`, `attachOwner`, `trySubmit`, `awaitOwner`, `takeBatch`,
`settle`, `sealData`, `cancel`, `closedError`, opaque `StreamMailbox`/`Ticket`/`Job`, `SubmitResult`,
`Ticket.await`/`value?`, `Job.payload`/`complete`, and the `LaneHandoff.WakeTarget` taken from
`WakeRegistration.target`; the observation is the single `record:streammailbox|case=AP7|...` line.

**Given.** Two fresh metered single-worker executors, each with one carrier and its owner-lane actor: the first
for owner wake acceptance with a capacity-1 mailbox; the second for a fresh capacity-2 mailbox `mb7` attached to
a strict owner route. Public `Task.Join` gates, a harness `Std.Mutex`/`Std.Condvar` latch and counters, synthetic
`Task.Ctx.unbound` contexts for inline/deferred `Ticket.await` observations; no network, external service,
model, live clock or `IO.sleep`.

**When.**

1. **Strict owner attach and owner wake acceptance.** Create `mbWake` capacity 1, create a strict `SharedWake`
   registration on worker 0 and call `StreamMailbox.attachOwner mbWake reg.target`. Invoke
   `(StreamMailbox.awaitOwner mbWake).step` with a continuation that sets the ready flag and resolves a public
   `Task.Join` gate; after the step returns, record whether the continuation has not run yet, signal the latch
   held by the off-lane producer thread, and wait for that thread to call `StreamMailbox.trySubmit mbWake 1` and
   record its `SubmitResult`. Await the owner-wake gate, read the ready flag and producer result, then clean up
   the mailbox with `cancel` and close the `SharedWake`.
2. **Capacity, FIFO batches, completion and ticket awaits.** On `mb7` capacity 2: `trySubmit "a"` and
   `trySubmit "b"` capture tickets A and B, and `trySubmit "c"` observes `.full`. Call `takeBatch mb7 1` twice,
   recording the two FIFO payloads concatenated, the total taken count and whether both batches respected the
   maximum of 1. Complete job A with `.ok 101`, complete job A a second time with `.ok 102`, and complete job B
   with `.ok 102`; read `Ticket.value?` for A and B. Call `settle mb7 2`. Invoke `Ticket.await ticketA` with a
   synthetic `Task.Ctx` and recording push/continuation, observing whether the continuation ran before `step`
   returned and with which outcome. Submit `"d"`, take its job, invoke `Ticket.await ticketD` with a second
   synthetic context and recording continuation, observe it is still pending, complete job D with `.ok 104`,
   fire the captured delivery items with public `Task.Item.fireWith`, read the delivered continuation outcome
   and `Ticket.value? ticketD`, and call `settle mb7 1`. Finally `sealData mb7`, call `trySubmit mb7 "z"`, and
   clean up with `cancel`.
3. **Same-run controls.** `trySubmitC=full` shows the capacity bound; `completeSecond=no` shows first-wins;
   `settleRemaining=0` shows in-flight accounting after both settle calls; `ownerWakeReady` follows the gated
   off-lane producer submission; the inline and deferred ticket outcomes show the public `Task.Slot` behavior.

**Then.** Exactly one `record:streammailbox|case=AP7|` line with fields in this order:

```
ownerAttach
ownerWakeParked
ownerWakeProducerSubmitted
ownerWakeReady
trySubmitA
trySubmitB
trySubmitC
takeBatchOrder
takeBatchCount
takeBatchMaxRespected
completeFirst
completeSecond
ticketAValue
ticketBValue
awaitInlineBeforeReturn
awaitInlineValue
trySubmitD
awaitDeferredPending
awaitDeferredDelivered
ticketDValue
settleRemaining
trySubmitClosed
```

The expected record is:

```
record:streammailbox|case=AP7|ownerAttach=yes|ownerWakeParked=yes|ownerWakeProducerSubmitted=submitted|ownerWakeReady=yes|trySubmitA=submitted|trySubmitB=submitted|trySubmitC=full|takeBatchOrder=ab|takeBatchCount=2|takeBatchMaxRespected=yes|completeFirst=yes|completeSecond=no|ticketAValue=some:ok:101|ticketBValue=some:ok:102|awaitInlineBeforeReturn=yes|awaitInlineValue=ok:101|trySubmitD=submitted|awaitDeferredPending=yes|awaitDeferredDelivered=ok:104|ticketDValue=some:ok:104|settleRemaining=0|trySubmitClosed=closed
```

**Why.** The record binds a strict owner route that parks on an empty mailbox and wakes only after an off-lane
producer submits; capacity and FIFO batch order with the `takeBatch` maximum respected; first-wins
`Job.complete` with readable ticket values; settled and deferred `Ticket.await` paths including inline fast
path and `Task.Item.fireWith` delivery; in-flight accounting returning to zero; and the graceful seal refusing a
later `trySubmit`.

**Limits.** No private ring, outstanding list or route state is read; only the strict `SharedWake` target is
attached. The mailbox does not allocate a `Task.Sync.Channel`, a per-submit `Task.Join` or task handle; per-job
completion uses one `Task.Slot`. Owner wake acceptance relies on the public strict route, and no route refusal
count is observed. No throughput, fairness, progress, timing or latency claim is made.

### Base observation (new surface)

**Reachability.** `new surface` at base `260dfda1988fcfa342b0ff178bab494389675663`.

The intended public boundary (`LeanIn.Runtime.StreamMailbox`, `StreamMailbox.new`/`trySubmit`/`attachOwner`,
`SubmitResult`, `Ticket`, `Job` and `closedError`) is genuinely absent under any name at that base.
`tests/stream-mailbox-contract.sh BASE` observes it on the tree selected by `LEANIN_ROOT` with two separately
named roles on each of two detectors:

- **Absence evidence (compile probe).** A temporary probe imports `LeanIn` and `#check`s each of
  `LeanIn.Runtime.StreamMailbox`, `LeanIn.Runtime.StreamMailbox.new`,
  `LeanIn.Runtime.StreamMailbox.trySubmit`, `LeanIn.Runtime.StreamMailbox.SubmitResult`,
  `LeanIn.Runtime.StreamMailbox.Ticket`, `LeanIn.Runtime.StreamMailbox.Job` and
  `LeanIn.Runtime.StreamMailbox.closedError`. The compile fails with an unknown-identifier/unknown-constant
  diagnostic for every one of those names.
- **Absence evidence (declaration search).** An exact word-bounded literal search over the base `LeanIn/` source
  for `LeanIn.Runtime.StreamMailbox`, `StreamMailbox.SubmitResult`, `StreamMailbox.closedError`,
  `StreamMailbox.trySubmit`, `StreamMailbox.attachOwner`, `StreamMailbox.Ticket` and `StreamMailbox.Job` finds
  zero hits.
- **Detector-validity control (compile probe).** The same probe path, compiler invocation and import resolves
  existing public declarations with exit `0`: `LeanIn.Runtime.LaneHandoff.Mpsc.new`,
  `LeanIn.Runtime.LaneHandoff.Mpsc.attachOwner`, `LeanIn.Runtime.LaneHandoff.Mpsc.takeDataBatch`,
  `LeanIn.Runtime.ParkedLane.Home.new` and `LeanIn.Task.Sync.Channel.new`.
- **Detector-validity control (declaration search).** The same word-bounded literal search over base `LeanIn/`
  source finds positive hits for `def tryOffer`, `def attachOwner`, `def awaitOwner`, `def takeDataBatch` and
  `namespace ParkedLane`.
- **Equivalent exposure check.** `ParkedLane.Home`/`ParkedLane.Ticket` offers bounded mailbox/ticket/close/
  attach semantics but uses `Task.Sync.Channel` plus a per-offer ticket cell, has no native `Mpsc` ring, no
  `takeBatch max` owner batch API and no `Job.complete`/`SubmitResult`/`closedError`/ticketless `trySubmit`.
  `Task.Sync.Channel` has no owner wake/attach, batch take or job completion ticket. `LaneHandoff.Mpsc` has the
  native bounded ring and strict owner wake/`takeDataBatch`, but no per-job completion `Ticket`/`Job`/
  `closedError` API. `Task.Slot` is new in this change and absent at the base, so it is not a base control. No
  base public API exposes the intended `StreamMailbox` boundary under another name. No assertion red,
  reconstructed cut or waiver is used: this is `new surface`, and the approved contract bytes are pinned green
  on the final tree.

`BASE` prints:

```
record:streammailboxbase|case=BASE|compileAbsent=yes|sourceAbsent=yes|controlCompile=resolved|controlSource=present
```

and exits `0` only when both absence fields are `yes` and both controls hold. A missing compiler, build,
detector or control is a setup error (`2`). BASE is a base-observation mode, not a scenario `Then`; it never
fabricates an assertion red.

## AP8 — Seal/close drain, cancel/destroy settlement, parked submit and wake refusal controls

**Actor.** A public owner-lane caller on fresh metered single-worker executors (`Executor.newMetered 256 1`,
`Runtime.startCarriers e 1`, `Runtime.Spawn.spawnCallerLane e actor`), with strict `SharedWake`/
`WakeRegistration.target` owner routes, public `Task.Join`/`Task.Ctx`/`Task.Cancel`/`Task.Item` harness cells
and one off-lane `IO.asTask` producer for the owner wake acceptance control. No private spec, ring or state is
read, and no socket, external service, model, live clock or `IO.sleep` is used.

**Boundary.** `LeanIn.Runtime.StreamMailbox.new`, `attachOwner`, `trySubmit`, `submit`, `awaitOwner`,
`takeBatch`, `settle`, `sealData`, `close`, `cancel`, `destroy`, `closedError`, `Ticket.await`/`value?`,
`Job.complete`, `LaneHandoff.WakeTarget.shared`, public `Task.Join`/`Task.Async`/`Task.Ctx`/`Task.Cancel`/
`Task.Item` and `Runtime.SharedWake`. The observation is the single `record:streammailbox|case=AP8|...` line.

**Given.** Five fresh phases on fresh metered single-worker executors: a capacity-2 mailbox `mbSeal`, a
capacity-1 mailbox `mbPark`, a capacity-2 mailbox `mbCancel`, fresh capacity-1 mailboxes `mbF1`/`mbF2`, and
fresh `mbMissing`/`mbDup`/`mbWake` mailboxes, all attached through public strict owner routes except the
missing-owner refusal case. Public gates, latches, counters and synthetic unbound contexts; no external system
or live clock.

**When.**

1. **Seal/close queued drain.** On `mbSeal` capacity 2 attached to a strict owner route, submit `"a"` and `"b"`
   capturing tickets A and B; call `sealData`; call `trySubmit "z"` and observe `.closed`; call `close` again
   and verify A and B are still pending (`none`). Call `takeBatch mbSeal 5`, recording the queued payload order,
   complete the taken jobs with `.ok 201` and `.ok 202`, read tickets A and B, call `settle mbSeal 2`, then call
   `takeBatch mbSeal 5` again and observe `.closed`.
2. **Parked submit settles `.closed` and enqueues nothing.** On `mbPark` capacity 1, submit `"f"` capturing its
   ticket; run `(StreamMailbox.submit mbPark "parked").step` on the worker-0 actor context with a continuation
   that increments its count, records the `SubmitResult` and resolves a public gate. While parked, call
   `sealData mbPark`; await the gate and record the continuation count and result. Call `takeBatch mbPark 5`,
   recording that only `"f"` is present, complete its job and settle one, then clean up.
3. **Cancel/destroy settlement, ticket observations, canceled-token waiter and idempotence.** On `mbCancel`
   capacity 2, submit `"q1"` and `"q2"` capturing tickets t1 and t2; call `takeBatch mbCancel 1` to charge q1
   in flight; record that both tickets are pending (`none`). Register a deferred `Ticket.await t2` with a live
   public `Task.Cancel` token context and recording push/continuation; register a deferred `Ticket.await t1` with
   a second fresh public `Task.Cancel` context and recording push, then `Task.Cancel.cancel` that token so its
   watch removes the waiter. Call `StreamMailbox.cancel mbCancel`; fire the live waiter delivery item with
   `Task.Item.fireWith` and record its continuation count and outcome; record the canceled-token waiter's pushed
   item count and continuation count. Read `Ticket.value? t2` and `Ticket.value? t1`, compare both errors with
   public `StreamMailbox.closedError` (`cancelClosedErrorMatches`), and invoke `Ticket.await t1` with a synthetic
   public context to observe the settled inline continuation. Call `cancel` and `destroy` repeatedly and verify
   recorded ticket values are unchanged. Call `trySubmit mbCancel "x"` and run `StreamMailbox.submit mbCancel "x"`
   with a synthetic public context, recording both `.closed` outcomes.
4. **Cancel-vs-complete first-wins in both orders.** On `mbF1` capacity 1: submit `"x"`, take its job, complete
   with `.ok 301` recording `true`, complete a second time with `.ok 302` recording `false`, then call `cancel`
   and read the ticket remains `some:ok:301`. On fresh `mbF2` capacity 1: submit `"x"`, take its job, call
   `cancel` first, then `Job.complete .ok 302` recording `false`, and read the ticket remains
   `some:error:StreamMailbox:_the_mailbox_closed_before_the_job_completed`.
5. **Owner wake refusal and acceptance controls.** On `mbMissing`, call `StreamMailbox.attachOwner` with
   `LaneHandoff.WakeTarget.shared (fun _ => pure ())` and catch the refused typed `IO.Error`; on `mbDup` with a
   valid strict target, attach once and catch the refused second attach. On fresh `mbWake` attached to a valid
   strict route, repeat the owner wake acceptance protocol (parked `awaitOwner` step, gated off-lane producer
   `trySubmit`, ready continuation) and record acceptance only when parked, producer-submitted and ready all
   hold. Clean up each mailbox with public `cancel`/`destroy`.

**Then.** Exactly one `record:streammailbox|case=AP8|` line with fields in this order:

```
sealTrySubmitClosed
sealQueuedOrder
sealTicketA
sealTicketB
sealTakeClosed
sealCloseIdempotent
sealSettleRemaining
parkedSubmitResult
parkedTakeOrder
parkedSubmitContinuationCount
cancelPendingBefore
cancelQueuedClosed
cancelInFlightClosed
cancelClosedErrorMatches
cancelTicketAwait
cancelTicketAwaitInline
cancelDeliveredContinuationCount
cancelDeliveredValue
canceledTokenWaiterDeliveries
canceledTokenContinuationCount
cancelIdempotent
postCancelTrySubmit
postCancelSubmit
completeBeforeCancelFirst
completeBeforeCancelSecond
completeBeforeCancelValue
cancelBeforeCompleteReturned
cancelBeforeCompleteValue
attachMissingOwnerRefused
attachDuplicateRefused
ownerWakeAcceptance
```

The expected record is:

```
record:streammailbox|case=AP8|sealTrySubmitClosed=closed|sealQueuedOrder=ab|sealTicketA=some:ok:201|sealTicketB=some:ok:202|sealTakeClosed=closed|sealCloseIdempotent=yes|sealSettleRemaining=0|parkedSubmitResult=closed|parkedTakeOrder=f|parkedSubmitContinuationCount=1|cancelPendingBefore=yes|cancelQueuedClosed=some:error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|cancelInFlightClosed=some:error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|cancelClosedErrorMatches=yes|cancelTicketAwait=error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|cancelTicketAwaitInline=yes|cancelDeliveredContinuationCount=1|cancelDeliveredValue=error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|canceledTokenWaiterDeliveries=0|canceledTokenContinuationCount=0|cancelIdempotent=yes|postCancelTrySubmit=closed|postCancelSubmit=closed|completeBeforeCancelFirst=yes|completeBeforeCancelSecond=no|completeBeforeCancelValue=some:ok:301|cancelBeforeCompleteReturned=no|cancelBeforeCompleteValue=some:error:StreamMailbox:_the_mailbox_closed_before_the_job_completed|attachMissingOwnerRefused=yes|attachDuplicateRefused=yes|ownerWakeAcceptance=yes
```

**Why.** The record binds the graceful seal's refusal and retained queue drain with no automatic ticket
settlement; a parked `submit` waking `.closed` on seal without enqueuing its payload; cancel/destroy settling
every queued and in-flight ticket with the stable `closedError`; deferred waiter delivery to a live token with
skipped delivery for a canceled token; inline settled ticket await; idempotent repeated cancel/destroy; refusal
of later submissions; first-wins completion in both cancel-vs-complete orders; strict missing/duplicate owner
route refusal; and the public owner wake acceptance path.

**Limits.** Seal performs no automatic ticket settlement; cancel/destroy destroy the ring and settle
outstanding slots first-wins, idempotently, with stable `closedError`. Parked `submit` cancellation watch and
`.closed` settlement follow the `Mpsc.offer` semantics. Per-submit Slot allocation and O(n) outstanding-list
removal/claim remain; no integrated serve-route, throughput, progress, timing or latency claim is made.

### Base observation (new surface)

AP8 shares the AP7 base observation contract: `new surface` at base
`260dfda1988fcfa342b0ff178bab494389675663`, established by the same `BASE` compile probe, exact declaration
search, same-run detector-validity controls and equivalent-exposure check. No assertion red, reconstructed cut
or waiver is staged; the approved contract bytes are pinned green on the final tree.

## Paths

- `tests/stream-mailbox-contract.md`
- `tests/stream-mailbox-contract.sh`
- `tests/stream-mailbox-contract.lean`
