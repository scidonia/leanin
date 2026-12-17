# 13 — The lower-layer runtime contract

This chapter is the backend-neutral contract for the lower layer LeanIn's primitives and scheduler
depend on. It states what a cleanroom native implementation must provide and what Lean keeps for
itself. It is a design and prerequisite document: it introduces no public API route, no runtime
implementation, and no benchmark claim.

The contract is paired with the pure Lean model and assumption register in
[`LeanIn/Model/RuntimeContract.lean`](../../LeanIn/Model/RuntimeContract.lean) (`LeanIn.Model.RuntimeContract`).
The model is an abstract protocol model with checkable invariants, reachability witnesses and
breaking controls. It is **not** a proof of the current C implementation
(`c/sync_core.c`, `c/lane_handoff_common.c`, `c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`,
`c/pinned_cell.c`), not a refinement claim for the Lean wrappers, and not a weak-memory proof. The
concrete assumptions and the refinement obligations are the register in section 9 and in the Lean
module.

Cross-references: the public surface and awaitability tables are in [`docs/interface.md`](../interface.md);
the trusted primitive theory is in [`docs/primitive-theory.md`](../primitive-theory.md); the proof
strategy and TCB are in [`docs/proof-strategy.md`](../proof-strategy.md); the decision history is
in [`docs/decisions.md`](../decisions.md) (this contract is D38). Related native work is recorded in
issues [#125](https://github.com/scidonia/leanin/issues/125),
[#188](https://github.com/scidonia/leanin/issues/188),
[#214](https://github.com/scidonia/leanin/issues/214),
[#215](https://github.com/scidonia/leanin/issues/215) and
[#216](https://github.com/scidonia/leanin/issues/216).

## 1. Scope, orientation, and the Lean/native boundary

The contract covers the seams a native layer implements beneath LeanIn's Lean code:

- Lean object ownership, reference counting, multi-threaded marking and destroy/finalizer rules;
- atomic publication/ordering and slot reuse;
- waiter registration, park/unpark, targeted wake and the no-lost-wake invariants;
- bounded queue/ring, lock/mutex, channel and semaphore operational contracts;
- close/drain/backpressure/refusal/result vocabulary across primitives;
- callback/threading boundaries and no-allocation fast-path expectations;
- a backend-neutral event-loop/I/O capability seam (readiness, cancellation/close ordering,
  timers/clock, cross-thread wake, socket/stream connect/read/write/close);
- the trusted-base assumptions and the refinement obligations a later cleanroom native layer
  must discharge.

**What stays in Lean.** Scheduler policy (queue order, work-stealing choice, the LIFO allowance,
park timing), cancellation claims and cleanup choreography, typed outcomes (`.sent`/`.full`/`.closed`,
`.value`/`.empty`/`.closed`, `SendResult`/`RecvResult`, `Pinned`/`Shared` results), route selection
(`WakeTarget`, recorded owner versus shared fallback), task/scope lifecycle, response/result
handling and the public API all stay in Lean. This contract does not move any of them into native
code. The native layer owns storage, atomic publication, mutual exclusion, waiter node storage,
bounded rings and the event-loop backend, and it exposes those through the seams stated here.

**Existing evidence, cited not prescribed.** LeanIn's current implementations are recorded for
orientation: the sync core in `c/sync_core.c` behind `LeanIn/Task/Sync.lean`, the lane-handoff
native cores in `c/lane_handoff_{common,spsc,mpsc}.c` behind
`LeanIn/Runtime/LaneHandoff/{Core,Spsc,Mpsc,MpscControl}.lean`, the pinned lane cell in
`c/pinned_cell.c`, the executor in `LeanIn/Sched/Executor.lean`, and the shim/loop in
`c/netuv.c` with `LeanIn/Runtime/Io.lean`. Their controls are
[`tests/native-sync-contract.md`](../../tests/native-sync-contract.md),
[`tests/lane-handoff-core-contract.md`](../../tests/lane-handoff-core-contract.md),
[`tests/spsc-handoff-contract.md`](../../tests/spsc-handoff-contract.md),
[`tests/mpsc-handoff-contract.md`](../../tests/mpsc-handoff-contract.md),
[`tests/mpsc-control-contract.md`](../../tests/mpsc-control-contract.md) and
[`tests/lane-integration-contract.md`](../../tests/lane-integration-contract.md). The contract
describes requirements for a future layer; it does not copy those implementations' internals into
normative wording.

## 2. Lean object ownership and reference counting

Lean objects crossing a native seam follow an explicit ownership discipline. A **borrowed**
reference (`RefKind.borrowed`) is valid only for the duration of the synchronous call; the caller
keeps its own reference and the native side may not store the pointer or consume the reference. An
**owned** reference (`RefKind.owned`) transfers exactly one counted reference to the callee; the
callee retains, stores or drops it exactly once on every return path. A refusal follows the
borrowed/owned refusal rule below.

- **Retain and release.** A native payload stored for later collection by another thread is
  retained exactly once (`lean_inc`) when accepted and released exactly once (`lean_dec`) when
  taken or drained at close/destroy. A take transfers an owned reference out and the caller
  becomes responsible for releasing it. Operations must not drop a borrow they do not own, and
  must not retain a payload twice.
- **Refusal and pre-mark.** A refused borrowed publication neither retains nor drops the borrowed reference; an owned-argument refusal hands the same reference back without dropping it, and a pre-mark before admission may leave the MT bit set with the reference count unchanged.
- **Mark before publication.** A non-scalar Lean payload that becomes reachable from a thread
  other than its creator MUST be marked multi-threaded (`lean_mark_mt`) before the store that
  publishes it. Marking is not an ownership change and is idempotent; retaining/publishing must
  never depend on the receiving thread marking after publication. Scalar values need no mark.
- **Shells and external classes.** A native shell exposed as a Lean external object registers an
  external class once (thread-safe registration, idempotent under concurrent first use) with a
  non-null `foreach`. For a shell whose class does not reach Lean children through its `foreach`,
  `foreach` is the **empty foreach**; payloads stored behind the shell are marked and retained by
  the explicit publication protocol, never discovered later by a GC traversal of the shell. A
  shell is marked multi-threaded when it can be observed across threads.
- **Destroy and finalizer.** `destroy` is idempotent and tombstoning: the first call marks the
  shell destroyed, closes admission and drains held residual payloads (each released exactly once);
  later calls do not drain or drop again. The shell finalizer runs the same residual release path
  at quiescence, when no Lean reference remains, and is also exactly-once. An explicit destroy
  followed by a finalizer therefore releases residual payloads once, not twice. Quiescence is a
  precondition for finalizer execution, not a timing or latency promise: finalizers are GC-driven.
- **After destroy.** Publication, marking and new retention are refused on a destroyed shell; only
  the idempotent destroy/finalizer release path remains. An operation holding a borrowed or owned
  reference past a boundary that may destroy the shell is a lifetime violation.

Lean model: `RefKind`, `ObjState`, `ObjOp`, `ObjStep`, `ObjInv`, `ObjReachable`,
`HandoffOutcome`, `HandoffResult`, `HandoffStep`, `HandoffInv`; `destroy_idempotent`,
`finalize_idempotent`, `publish_unmarked_refused`, `obj_reachable_inv`,
`obj_residual_release_once_witness`, `handoff_step_inv`,
`borrowed_publish_retains_once_witness`, `borrowed_refusal_keeps_reference_witness`,
`owned_publish_stores_once_witness`, `owned_refusal_returns_reference_witness`,
`handoff_unmarked_publish_refused`, `borrowed_refusal_drop_breaks_invariant` and
`owned_accept_double_store_breaks_invariant`. `HandoffStep` models the borrowed/owned acceptance
and refusal handoff accounting: borrowed refusal keeps the caller reference unchanged and may
leave a pre-mark, borrowed acceptance marks before publication and retains exactly once, owned
refusal returns the same reference without dropping, and owned acceptance stores the reference
once without an extra retain; the breaking controls are the refused unmarked publish, a refused
handoff that drops, and an owned acceptance that double-stores. The breaking control for the
lifecycle is the refused unmarked publish.

## 3. Atomic publication and slot reuse

A fixed-capacity slot table uses one atomic state word per slot with the lifecycle states
`empty` → `claimed` → `ready` → (`empty` or `closed`), plus table-level admission/tombstone state.

- **Claim before access.** A publisher claims an **empty** slot before touching the payload; the
  claim is an acquire operation (or is serialized under the table's lock). A slot that is `ready`
  or `claimed` cannot be claimed again. A claim on a closed or destroyed table is refused.
- **Initialize and mark before release.** While claimed, the publisher initializes the payload and,
  if non-scalar, marks it multi-threaded (`lean_mark_mt`). Only then does it publish `ready` with a
  release store (or an equivalent release RMW/exchange). A publication without initialization and
  mark is refused. The release store orders every payload write and the mark before the
  `ready` state becomes observable.
- **Acquire before read.** A take (or clear/destroy drain) claims a `ready` slot with an acquire
  RMW/exchange before reading the slot's pointer, so it observes the initialized payload and its
  multi-threaded mark. Moving the owned reference out transitions the slot out of `ready`; a
  second take cannot see the same item.
- **Slot reuse preconditions.** Reuse requires the slot to be empty (or closed after the previous
  item was taken/moved out): a take transitions `ready` to `empty` (or `closed` if admission is
  closed), and only then can a new claim acquire it. Old payload data must not be reachable through
  a reused slot; the new publisher resets the payload's marked/initialized status for the new item.
- **Close and tombstone.** `close` is idempotent and closes admission: later claims and
  publications are refused as closed, while slots already `ready` remain takeable and clearable,
  and a take from a closed table reports the closed/drained outcome once the item is gone. `destroy`
  is an idempotent tombstone: it closes admission, moves every `ready` slot out and drops each owned
  payload exactly once, and leaves no ready slot. A second destroy drops nothing.
- **Weak-memory assumptions and limits.** Ordering relies on the C11 atomics assumption in
  section 9: release publication and acquire observation for the slot state, and no access racing
  destruction of the atomic word itself. No weaker ordering is allowed for publication/take. The
  contract does not claim a weak-memory proof, a formal linearizability proof, or behavior for
  operations that violate ownership, mark-before-publish, or lifetime rules; those are refinement
  obligations.

Lean model: `SlotState`, `SlotTable`, `SlotOp`, `SlotStep`, `SlotInv`, `SlotReachable`;
`slot_destroy_idempotent`, `slot_claim_ready_refused`, `slot_publish_unmarked_refused`,
`slot_reachable_inv` and `slot_reuse_witness`. The model states one slot's protocol; a table of
`n` slots is `n` independent instances under one admission/tombstone phase.

## 4. Waiter registration, park/unpark and targeted wake

A waiter is a per-operation registration with an explicit phase and an optional recorded owner
route. The phase vocabulary is `preparing`, `parked`, `taken`, `cancelled`, `done`.

- **State-and-lock protocol.** An operation that cannot be served immediately registers a waiter
  (`preparing`) with its route/cancellation data; it then checks the guarded state condition and
  **parks** (`parked`) only if the condition is still false, under the same lock or atomic
  transaction that observes the condition. A condition commit and a parked waiter's detach happen in
  the same critical section (or equivalent atomic step): the state transition records the item or
  permit, detaches the waiter to `taken` (or sets the arm bit when no waiter is parked), and only
  after the unlock is the Lean wake batch resolved and routed. Checking and parking as two
  independent steps is a lost-wakeup bug.
- **Wake is a hint, not a transfer.** A wake/unpark (`taken`) never transfers an item, permit, or
  ownership to the waiter and never commits or clears the primitive's state by itself. The woken
  computation rechecks the primitive state under the lock; if the item/permit is available it
  consumes it (`take` transitions the waiter to `done`), otherwise it registers a fresh waiter and
  parks again (or is cancelled). Spurious wakeups and wakes with no waiter are legal; a wake never
  makes a refusal unconditional success.
- **Targeted owner wake, per-route fallback and strict owner routes.** When a waiter recorded an
  owner route, a wake may be delivered through the owner-targeted push. Only the generic WakeTarget.deliver route falls back to its shared fallback on a refused owner push; strict owner routes (WakeRegistration.target, Mpsc.attachOwner and SpscConsumer.deliverWake) carry no shared fallback, never invoke a shared fallback for pinned work, and record a refusal instead. A Task.Sync waiter with a recorded owner route whose owner push refuses enqueues no retry and does not fall back to a shared route; an ownerless waiter uses the delivering step's or captured shared route. Acceptance reports a targeted wake; a refused owner wake is recorded as a refusal and never silently dropped. Which waiter a wake serves, and wake order,
  are unspecified for the public channel primitive unless a higher-level contract says otherwise.
- **Coalescing/arm bit.** When no waiter is parked, a wake records a coalesced arm bit rather than
  a queue of wake tokens; repeated wakes collapse into the bit. The park path clears/consults the
  arm bit and rechecks the state, so a wake arriving before parking is not lost, and a repeating
  producer cannot grow an unbounded wake queue. The arm bit is not a transferable payload.
- **No-lost-wake invariants.** For every reachable protocol state, no waiter is `parked` while the
  committed condition is true, and if the committed condition is true a wake is either armed or a
  waiter has already been detached to `taken`. A park transition that ignores the committed
  condition violates the invariant and is the model's breaking control.
- **What is not claimed.** No fairness, waiter order, bounded wake latency, or wake-before-park
  memory of a bare condvar is claimed. A bare condvar has no memory (A5); the protocol's own state
  and arm bit carry the condition. Cancellation is a phase transition to `cancelled` and a release
  of the waiter node; a cancelled waiter consumes no item or permit.

Lean model: `WaiterPhase`, `Waiter`, `RoutePolicy`, `WakeState`, `WakeOp`, `WakeStep`,
`WakeState.NoLostWake`, `WakeState.StrictNoFallback`, `WakeState.refuseOwnerWithFallback`,
`WakeInv`, `WakeReachable`; `wake_no_lost_wake`, `wake_hint_preserves_ready`,
`wake_shared_preserves_ready`, `wake_targeted_witness`, `wake_refusal_fallback_witness`,
`wake_strict_refusal_witness`, `wake_ownerless_fallback_witness`, `park_requires_not_ready`,
`park_ignoring_ready_breaks_no_lost_wake` and `strict_refusal_fallback_breaks_strict_inv`.

## 5. Bounded primitives: queue/ring, lock/mutex, channel, semaphore

The bounded primitives share outcome and accounting conventions. Capacity, permits and holders are
explicit; blocking and non-blocking forms are distinct.

- **Bounded queue and channel.** A channel/queue has a positive capacity (`capacity = 0` is refused
  loudly at creation) and a length `0 ≤ length ≤ capacity`. A non-blocking offer accepts while open
  and below capacity, reports backpressure (`.full`) at capacity while open, and reports `.closed`
  after close without changing the length. A non-blocking take returns one item while non-empty,
  reports `.empty` while open and empty, and reports `.closed` only when closed and drained.
  Buffered items remain drainable after close. Accounting is conservative: every accepted item is
  either buffered or drained, and accepted = drained + buffered; close preserves buffered values.
- **Blocking and non-blocking operations.** A blocking operation that cannot proceed immediately
  parks the computation through section 4's waiter protocol (never blocks the carrier thread); a
  non-blocking operation never parks and reports the corresponding refusal/empty/full result. A
  parked sender's retry observes the current capacity/closed state; a parked receiver's retry
  observes the current buffered value/closed state. Cancellation of a parked operation removes its
  waiter and consumes no item or permit.
- **Lock/mutex.** A mutex is a semaphore with one initial permit; the public mutex is deliberately
  bare: no reentrancy, no guard type, and no owner check. A mutex/semaphore stores an available permit count only: no held count and no owner check are kept. A release increments the available permit count unconditionally while the primitive is live; a release without a matching acquire is undetected and is not refused. Mutual exclusion (at most one holder) is caller discipline, not enforced by the primitive. Acquisition succeeds while an available permit is positive, a second concurrent acquisition is refused or parked, and no FIFO/fairness or bounded acquisition latency is promised.
- **Semaphore.** A semaphore stores an available permit count with an initial count (zero permits is
  allowed) and no configured maximum. Acquire decrements the available permit count when it is
  positive, else blocks (non-blocking form reports blocked); release increments the available
  permit count unconditionally while the primitive is live. The accounting ledger records
  `permits`, `initialPermits`, `acquired`, `released` and `blocked` with conservation
  `permits + acquired = initialPermits + released`; in the model `SemState.acquire` returns the
  updated state and a success `Bool`, while `SemState.release` returns the updated state
  unconditionally with no refusal flag. The model states the mutex at-most-one-holder
  bound only under matched caller acquire/release discipline, as a documented hypothesis. Permit
  width is not narrowed by the contract; a cleanroom implementation must preserve the full permit
  count and report allocation failures rather than silently dropping permits. `Mutex` is the
  one-permit case.
- **Park, cancel, drain.** A blocking acquire/send/receive that cannot proceed registers a waiter,
  parks and can be cancelled; a close wakes all parked waiters so none stays parked, and their
  retries observe the closed state. Drain rules are per primitive: queue/channel drain buffered
  items then report closed; semaphore cancel consumes no permit; mutex cancel consumes no lock.
- **Unspecified.** Waiter order, delivery order between concurrent producers, fairness, bounded
  latency, and throughput are not specified. Mutex/condvar thread-order and wake order are
  unspecified by the substrate.

Lean model: `OfferOutcome`, `TakeOutcome`, `QueueState`, `QueueInv`, `QueueReachable`,
`SemState`, `SemInv`, `SemReachable`, `SemState.outstanding`; `queue_reachable_inv`,
`queue_closed_refuses_offer`, `queue_buffered_values_drain_after_close`, `queue_full_refuses`,
`queue_witness`, `sem_reachable_inv`, `mutex_at_most_one_holder` (under matched caller
acquire/release discipline), `sem_mutex_witness` and `sem_unmatched_release_witness`.

## 6. Close, drain, backpressure, refusal and result vocabulary

Primitives use one uniform vocabulary so a caller can distinguish retryable backpressure from
sticky closure.

- **Outcome.** `Outcome α` is either `ok value` or `refused refusalClass`. Primitive-specific
  result types (`.accepted`/`.full`/`.closed`, `.item`/`.empty`/`.closed`) map into this vocabulary:
  a full bounded offer is backpressure; an offer on a closed primitive is closed; an empty open take
  is an empty/would-block state; a closed drained take is closed.
- **Refusal classes.** `backpressure`, `wouldBlock`, `busy` and `invalid` are **recoverable** (a
  later retry or a corrected request may succeed; backpressure is relieved by a take).
  `closed` and `unrecoverable` are **sticky**: close remains closed, and an unrecoverable
  resource/allocation failure is not retried into success by the same operation. A refusal reports
  the attempted operation, the missing capability/state, and the supported alternative where a
  public message is involved (the three-clause refusal voice in [`docs/interface.md`](../interface.md) §9).
- **Close ordering.** The open → closing → closed close phase is the contract lifecycle convention; a primitive whose public surface exposes only closed admission is represented as closing while accepted buffered items remain drainable and closed only once drained, without adding a public phase accessor. Close phases never reopen. In `open`,
  offers are admitted. In `closing`, new offers are refused immediately, while accepted buffered
  items may still be taken/drained. `closed` is terminal and has no pending/buffered work. Close
  of an open primitive moves it to closing (or directly to closed when no work pending);
  repeated close while closing/closed is idempotent and never
  discards buffered items.
- **Drain settlement.** Drain/settlement results are settled, notSealed and blocked; accepted work still pending under closing maps to blocked, not a separate public pending result. `settled` means all accepted work drained and the
  primitive closed; `notSealed` means the primitive is open and was never closed; `blocked` means
  a participant or dependency blocks settlement (including accepted work still pending under
  closing). Settlement to `closed` happens only when the buffer/pending set is empty; a closing
  primitive with buffered items is `blocked`, not `settled`.
- **Guaranteed vs unspecified.** Guaranteed: bounded capacity accounting, buffered-item drain after
  close, refusal outcomes above, and no silent drop of an accepted item or owned reference.
  Unspecified: which waiter is served first, cross-producer arrival order, fairness, and latency.

Lean model: `ClosePhase`, `RefusalClass`, `Outcome`, `DrainResult`, `MailboxState`, `MailboxInv`,
`MailboxReachable`; `refusal` classification facts (`closed_sticky`, `unrecoverable_sticky`,
`backpressure_recoverable`, `offer_refusal_classification`), `close_phase_monotone`,
`mailbox_reachable_inv`, `mailbox_close_refuses_offer`, `mailbox_close_idempotent`,
`mailbox_drain_witness` and `mailbox_closing_blocked_witness`.

## 7. Callback and threading boundaries; no-allocation fast-path expectations

Callbacks and Lean code are bounded by where they may run.

- **Where callbacks run.** A native event-loop backend records readiness/completion events; it
  does not invoke arbitrary Lean code on an arbitrary native thread. Lean continuations resume on
  a carrier step, the owner lane, a shared route, or the thread that owns the relevant loop; the
  delivery route is selected by the operation's recorded route (`WakeTarget`/`WakeRegistration`)
  under that route's policy — only the generic `WakeTarget.deliver` route falls back to shared on
  refusal, while strict owner routes record a refusal without shared fallback — not by the native
  backend. A shell finalizer runs at GC quiescence on a thread the Lean runtime chose, never while
  the native lock is held.
- **No Lean work under a native lock.** A short native lock section may inspect/update native
  state and atomically claim/transfer references, but MUST NOT allocate Lean objects, invoke
  `lean_apply_*` callbacks, resolve Lean cells, route wake batches, or call Lean code that may
  allocate or drop references while holding the native lock. Payloads needed after the lock are
  detached into a caller-local batch under the lock and resolved/dropped once outside it. The
  lock order is: acquire the native lock, commit state and detach/move owned references, release
  the native lock, then perform all Lean operations (retains, drops, wake resolution).
- **No-allocation fast paths.** The SPSC fast path must not take a mutex, allocate a Lean object, create a per-item ticket, Join, waiter or result cell, drop a reference, or invoke Lean-level code/callbacks (lean_apply_*); the required one-time lean_mark_mt/lean_inc on an accepted borrowed payload is ownership work, not an allocation. Their steady state is a bounded sequence of atomic publication/arm operations (and at most a bounded nonblocking doorbell attempt). The MPSC coordinator's short lock section takes the coordinator lock and may call native slot helpers, but performs no allocation, no reference drop and no Lean invocation under the lock. Other operations (creation, growth, error paths, wake batch construction, drain/destroy residual drops) may allocate or block and are outside the fast-path promise.
- **What is not promised.** No latency, throughput, sub-microsecond end-to-end dispatch, fairness,
  or wait-free progress guarantee is part of this contract. Measurements live in benchmark records,
  not here. No callback runs on an arbitrary native thread; if a backend cannot deliver on a
  permitted boundary it must queue/bridge rather than call into Lean directly.

Lean model: `Boundary`, `OperationSpec`, `OperationSpec.NativeLockSafe`, `OperationSpec.FastPath`,
`spscOfferFast`, `spscTakeFast`, `mpscCoordinatorLocked`, `badLockedLean`, `ThreadingState`,
`ThreadOp`, `ThreadStep`, `ThreadingInv`, `ThreadReachable`; `fast_paths_take_no_lock_no_alloc`,
`spsc_fast_path_ownership_work_not_allocation`, `mpsc_coordinator_safe`,
`bad_locked_lean_violates`, `no_lean_under_native_lock`, `invoke_lean_under_lock_refused`,
`invokeUnderLock_breaks_invariant`.

## 8. Backend-neutral event-loop/I/O capability seam

The seam is defined over abstract capabilities and abstract type parameters (`Loop`, `Handle`,
`Token`, `Listener`, `Stream`, `Bytes`). **No adapter type appears in the seam.** A capability is
described by its contract, not by a library handle or event constant.

The seam provides these capabilities:

| Capability | Contract |
| --- | --- |
| `readinessRegister` | Register readiness interest for a handle with a completion token; resolve on a permitted delivery boundary; no Lean callback under a backend lock. |
| `readinessCancel` | Withdraw a pending readiness registration/token before close or on a stop/deadline winner; report refusal (for example already completed/cancelled) without consuming user data. |
| `cancel` | Request cancellation of a submitted request by token; cancellation is best-effort for work already completed or in flight and reports a typed outcome/refusal. |
| `closeHandle` | Close a handle: refuse new submissions immediately; pending requests are cancelled, settled, or refused according to the handle's outcome contract; close is idempotent; no completion is silently dropped. |
| `timerArm` / `timerCancel` | Arm/cancel a one-shot timer for a token in abstract clock units; a fired timer is delivered on a permitted boundary; a clock is a clock, not a scheduler (A7). |
| `clockNow` | Read a monotone clock; no resolution or wall-clock guarantee beyond monotonicity. |
| `wakeCrossThread` | Queue a cross-thread wake/poke for a loop; delivery is bounded by the backend's own progress and is coalescible; it is not a payload transfer. |
| `listenerBind` / `listenerAccept` | Bind a listener in a backend-neutral way and submit an accept for a token; accepted streams are backend handles abstracted by `Stream`. |
| `streamConnect` | Begin an asynchronous connect; completion is reported by token, with refusal on failure. |
| `streamRead` / `streamWrite` | Submit a bounded read or write for a token; write reports the accepted prefix length (may be short); data bytes are abstract `Bytes`; readiness is non-consuming and backpressure is reported. |
| `streamClose` | Close a stream: subsequent stream operations are refused, buffered resources are released once, and close/cancel ordering follows `closeHandle`. |

**Cancellation/close ordering.** Close refuses new submissions first, orders cancellation of
pending work before/with settlement, and reaches the terminal closed state only when no pending
work remains; a handle with pending work is `closing`. Cancellation, completion and close may race
through tokens, but the handle state and results must be consistent: exactly one settlement per
submitted request, no post-close submission accepted, and no double release of a stream/handle.

**What is not in the seam.** No backend library type, handle, event constant, flag, or callback
signature appears in the capability definitions. **libuv is one adapter**, not the contract: the current
repository's shim (`c/netuv.c`, `LeanIn/Runtime/Io.lean`) is that adapter for the existing runtime.
An `epoll`, `io_uring`, or `kqueue` backend remains a future possibility and must satisfy the same
abstract capabilities. The seam does not require a thread-per-loop, a poll interface, or a specific
wake mechanism.

Lean model: `CapabilitySeam` (abstract type parameters and capability signatures),
`CapabilityKind`, `capabilityRegister`, `capabilityRegister_nodup`,
`capabilityRegister_complete`; cancellation/close ordering is `IoPhase`, `IoHandleState`, `IoOp`,
`IoStep`, `IoInv`, `IoReachable`, `io_reachable_inv`, `io_close_idempotent`,
`io_close_refuses_submit`, `io_cancel_close_witness`,
`io_closing_refuses_and_settles_witness`.

## 9. Trusted-base assumptions and refinement obligations

The lower layer trusts a small named substrate. The register is both the table below and the Lean
data `AssumptionId`, `assumptionRegister` in `LeanIn/Model/RuntimeContract.lean` (10 entries,
`assumptionRegister_nodup`, `assumptionRegister_complete`). Existing scheduler axioms A1–A7 in
[`docs/primitive-theory.md`](../primitive-theory.md) remain; this register names the additional
substrate the native lower layer relies on.

| Lean id | Trusted assumption |
| --- | --- |
| `c11AtomicOrdering` | C11 `_Atomic` release publication and acquire observation order payload initialization/mark before publication and observe it before read; release/acquire for packed counters/arm bits. |
| `c11AtomicLifetime` | C11 atomic object lifetime: no load/store races destruction of the atomic word itself; tombstones/lifetime are established before free. |
| `pthreadMutex` | `pthread_mutex_t` mutual exclusion and release/acquire handoff between holders; no fairness/order claimed. |
| `pthreadCondvar` | `pthread_cond_t` has no memory; wait releases the mutex atomically and reacquires; notify unblocks current waiters only; park/wake always carries state. |
| `pthreadThreads` | `pthread_create`/join: a new OS thread runs the closure, creation happens-before first instruction, joinable; no scheduling guarantee. |
| `leanRuntimeRefcount` | Lean runtime reference counting atomicity and `lean_inc`/`lean_dec` ownership; borrowed versus owned argument discipline. |
| `leanMarkMt` | `lean_mark_mt` makes a non-scalar object safe for another thread; it must precede publication and is idempotent. |
| `leanExternalClass` | External-class registration once (thread-safe), non-null `foreach`; the empty `foreach` for shell classes that reach payloads only through explicit protocol operations. |
| `leanRuntimeAllocatorGc` | Lean runtime allocator failure behavior (typed error/panic as stated) and GC progress limits; no real-time/finalizer-timing guarantee. |
| `leanRuntimeFinalizer` | Shell finalizer runs when the last Lean reference is gone at quiescence; residual release is exactly-once and not a latency guarantee. |

**Refinement obligations.** These are obligations for the later cleanroom native layer, recorded
as Lean data `ObligationId`, `obligationRegister` (8 entries,
`obligationRegister_nodup`, `obligationRegister_complete`) and explicitly **not discharged** by
this model (`obligationDischarged` returns `false`, theorem `no_obligation_discharged`):

1. `objectOwnership` — a native implementation refines the ownership/mark/refcount/destroy and
   finalizer residual-release protocol, including borrowed/owned handoff and empty-foreach shells.
2. `atomicPublication` — release/acquire publication, mark-before-release, acquire-before-read and
   slot-reuse/tombstone/close ordering refine the slot state machine under the stated C11
   assumptions.
3. `waiterProtocol` — waiter phases, state-and-lock park/unpark, targeted/fallback wake routing,
   arm-bit coalescing and the no-lost-wake invariant hold across threads.
4. `boundedPrimitives` — bounded queue/channel, mutex and semaphore capacity/permit/holder
   accounting and blocking/non-blocking outcomes refine the bounded primitive contracts.
5. `closeDrainVocabulary` — close ordering, drain settlement, sticky/recoverable refusal classes
   and uniform outcomes agree across primitives and the Lean-facing results.
6. `callbackBoundary` — callbacks run only on permitted boundaries; no Lean allocation, drop,
   apply or wake resolution occurs under a native lock; fast paths take no lock and allocate not.
7. `ioCapabilitySeam` — a concrete backend (including the libuv adapter or a future epoll/io_uring/
   kqueue backend) refines the abstract capability seam, cancellation/close ordering, timers/clock,
   cross-thread wake and stream/listener operations.
8. `leanPolicyBoundary` — scheduler policy, cancellation claims, typed outcomes, route selection
   and lifecycle remain in Lean; no native layer takes over policy decisions.

No weak-memory proof, refinement proof, linearizability proof, or formal C semantics proof is
claimed here. Those obligations remain open; this contract supplies the interface and the
checkable abstract protocol model they target. Related design history and follow-ups are in
`docs/primitive-theory.md` (native sync core, lane-handoff cores), `docs/proof-strategy.md` §2 and
§4 (TCB and P8 refinement), and issues #125, #188, #214, #215, #216. The linked-doc updates are
additive: [`docs/interface.md`](../interface.md), [`docs/primitive-theory.md`](../primitive-theory.md),
[`docs/proof-strategy.md`](../proof-strategy.md), and [`docs/decisions.md`](../decisions.md) D38.

## 10. Non-goals and boundary

- **No Sealean/zigolean implementation** (or other cleanroom native runtime code) is part of this
  item; this contract is its prerequisite.
- **No scheduler or cancellation policy moved out of Lean.** Scheduler policy, cancellation
  claims and cleanup, typed outcomes, route selection and lifecycle stay in Lean; the contract
  records only the lower-layer seams.
- **No libuv replacement and no libuv types in the backend seam.** Libuv is one adapter of the
  backend-neutral capability seam, not part of the contract. Epoll/io_uring/kqueue backends remain
  future options.
- **No runtime implementation edits** beyond the pure model `LeanIn/Model/RuntimeContract.lean`;
  no changes to `c/`, `LeanIn/Runtime`, `LeanIn/Sched`, `LeanIn/Task`, `LeanIn/Net`, existing
  tests, or benchmarks.
- **No new Lean axioms** beyond Lean built-ins (`propext`, `Classical.choice`, `Quot.sound`); no
  `sorry`, no `@[extern]`, no FFI/IO side effects, and no weak-memory or refinement proof claimed.
  The model proves abstract protocol invariants, positive reachable witnesses and breaking
  controls only.
- **No public API route, README/CLI help, or performance claim** is added or changed by this
  design contract.

The model's `#print axioms` audit and the contract fixture check these claims at the model/test
boundary; the design text makes no promise that the existing C state machines are refined or
proved.
