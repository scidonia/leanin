# 13 — The lower-layer runtime contract

This chapter is the backend-neutral contract for the lower layer LeanIn's primitives and scheduler
depend on. It states what a cleanroom native implementation must provide and what Lean keeps for
itself. It is a design and prerequisite document: it introduces no public API route, no runtime
implementation, and no benchmark claim.

The contract is paired with the pure Lean model and assumption register in
[`leanin-core/LeanInCore/Model/RuntimeContract.lean`](../../leanin-core/LeanInCore/Model/RuntimeContract.lean) (`LeanInCore.Model.RuntimeContract`).
The model is an abstract protocol model with checkable invariants, reachability witnesses and
breaking controls. It is **not** a proof of the current C implementation
(`leanin-core/c/sync_core.c`, `c/lane_handoff_common.c`, `c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`,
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
[#215](https://github.com/scidonia/leanin/issues/215),
[#216](https://github.com/scidonia/leanin/issues/216),
[#241](https://github.com/scidonia/leanin/issues/241),
[#250](https://github.com/scidonia/leanin/issues/250),
[#253](https://github.com/scidonia/leanin/issues/253),
[#258](https://github.com/scidonia/leanin/issues/258),
[#260](https://github.com/scidonia/leanin/issues/260),
[#264](https://github.com/scidonia/leanin/issues/264),
[#265](https://github.com/scidonia/leanin/issues/265) and
[#266](https://github.com/scidonia/leanin/issues/266).

**Status pointer (issue #273 spike).** The time-boxed C-source proof-route spike documented in
[`15-native-verification-spike.md`](15-native-verification-spike.md) evaluates Sealean as a possible C-source proof
route for the native cores and recommends no-go on adopting Sealean-style C semantics as the #273 route now, with no
toolchain commitment. It is scratch-only and changes none of the 12 trusted-base assumptions, the 8 refinement
obligations, the TCB rows or their discharge status (all obligations remain open and undischarged); it adds no
assumption, obligation, discharge or supported runtime/API route.

**Status pointer (issue #188 spike).** The time-boxed executor-substrate and native-driver
feasibility report documented in [`16-machine-entry-spike.md`](16-machine-entry-spike.md)
evaluates the Lean-side substrate re-expressed as machine entries and a native machine-entry/
driver boundary against the C275 64-connection attribution and recommends no-go now for a
production cutover. It is scratch-only and changes none of the 12 trusted-base assumptions, the
8 refinement obligations, the TCB rows or their discharge status (all obligations remain open
and undischarged); it adds no assumption, obligation, discharge, supported route, runtime/API
or libuv change.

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

**Task-layer wait-any-of arms stay in Lean.** The owner-lane select surface (`Submitted.start`/`take?`/`waiterCount`, `SelectArm.submitted`/`deadline`, and `selectOwner` returning typed `OwnerArmRefusal` values) is Lean task-layer code over the existing executor/loop seams: a retained submission uses a one-shot `Task.Join` cell and captured owner-route admission, `selectOwner` checks owner capability/identity/route and submitted-arm affinity before any registration with no shared fallback, and losing-arm withdrawal removes only Lean waiter/timer registrations. `Submitted.take?` and select winners share one atomic consumption claim over the slot, so exactly one consumer receives a retained value and a second gets `none` or refuses, never a duplicate; a submitted ready-barrier arm claims atomically under the select state mutex before committing a claimed pending winner, so a committed submitted winner cannot lose later and cancellation after that claim cannot flip it back to cancelled; a parked ready callback claims only while the outcome is `pending`; cancelled or losing selectors never consume; a lost claim in plain `select` leaves the outcome pending — skipping that arm and continuing list order at the barrier or keeping already-registered arms eligible if parked — so no ready registered arm is dropped and no duplicate is delivered (if no other arm becomes ready it never does), while a `selectOwner` whose claim loses withdraws all its other arms/timers and settles `.error (.spentSubmitted "selectOwner")`. A spent `Submitted` slot is skipped by plain `select` and refused by `selectOwner` (`.spentSubmitted`); a losing arm or cancelling selecting task never cancels an accepted native read or submitted operation or consumes a losing result; `stop` and a receive `deadline` remain the underlying operation's teardown controls with `recvFromWith?`'s existing non-consumption behavior; and no public lossless-cancelable receive promise, C-source/weak-memory/FFI claim, native ABI change, compiler form, classifier-recognized name, `Awaitable` instance or `select!` behavior is added; the seven public owner-lane verbs carry awaitability-table rows, and the shared atomic claim is a private helper adding no public declaration, awaitability row or effect verb. Arbitrary `Task.Async`/`Task.EAsync` operations are retained through `Submitted` only, with no arity-indexed arbitrary-awaitable form. The contract is [`tests/owner-lane-arms-contract.md`](../../tests/owner-lane-arms-contract.md) OA1–OA9; the 12 assumptions and 8 obligations in section 9 remain unchanged and undischarged. Opt-in cancellation and withdrawal stay in Lean on the same owner-lane surface: `Submitted.cancel`, `Submitted.drain` and `Submitted.cancelAndDrain` are `Task.EAsync OwnerArmRefusal Unit` operations that validate the firing owner-stop capability, current owner identity, lane match, recorded owner route and the slot's captured executor token/worker with the existing typed refusals, run task-layer cancellation through the retained token first-wins and settle the slot with the caller-supplied value only if no value already completed (an existing value wins and is retained unchanged, no loss), and drain on the owner lane after prior queued deliveries until the slot is terminal without consuming the result; repeated calls are inert, losing select arms are still not auto-cancelled, and callers opt in by cancelling and draining pending submitted arms before route return or connection shutdown. Owner-wake and pinned delivery routes use an owner-origin-aware push: the registered lane driver takes the owner-only append (admitted even after `Executor.stop` publishes `stopping`, so the owner lane's own stop-drain chain runs), any other caller takes the admission-reporting foreign push, and during carrier-loop teardown (`CarrierLoop.shutdownAndFree` via `launchCarrier`, `runFresh` or `withCarrierLoop`) no owner-only push or inline firing is attempted — the admission-reporting foreign push is tried and a refused late completion is an inert first-wins drop because the stop section owns settlement, so no late completion raises a foreign-maker refusal or lands behind a passed drain. No new native seam, compiler form, classifier-recognized name, `Awaitable` instance or awaitability class is added; the lifecycle is pinned by [`tests/submitted-cancel-contract.md`](../../tests/submitted-cancel-contract.md) SCC1–SCC6.

**Owner-lane readiness over socket events and application stream queues stays in Lean.** `PinnedConn.readEvent` maps one `recvAsync` read to typed socket events with monotonic `PinnedConnState` flags (`closed`, `writeShutdown`, `peerClosed`, `peerReset`) and composes with the existing `selectOwner`/`Submitted`/`Mpsc.awaitOwner`/`Task.Join` task-layer arms, including losing-arm retention and no loss; reset classification matches libuv message text because `LeanIn.Net.Error` has no typed errno constructor, and an explicit close on a live owner is `.error (.io)` while owner stop is `.error .closed`. No new native readiness seam, compiler form, classifier name, `Awaitable` instance or awaitability class is added; the surface is Lean task-layer over the existing executor/loop seams and is evidenced by [`tests/proxy-owner-readiness-contract.md`](../../tests/proxy-owner-readiness-contract.md) POR1–POR9.

**Owner-lane non-consuming readiness stays in Lean.** `PinnedConn.observeReadiness` (pinned) and `PinnedConn.readinessAsync` (machine-op) add two awaitability rows over the existing owner-lane receive and buffered-take path with no new Awaitable instance, no new native readiness seam, no compiler form and no classifier name: the connection-private lookahead is drained by every pinned receive in arrival order, the readiness half-close and reset flags stay separate from the readEvent-only `PinnedConnState` peer flags, an explicit close returns an `.ok` closed snapshot while owner stop remains `.error .closed`, reset classification matches libuv message text, and the timed receives drain already-observed lookahead before arming any deadline timer. `LeanIn.Runtime.PinnedConnReadiness` is the immutable snapshot, and pending bytes are never consumed from the consumer stream.

**Cooperative blocking cancellation stays in Lean.** `LeanIn.Runtime.BlockingToken` is Lean task-layer code over the existing `AtomicUInt64` release-store/acquire-load flag, one `Std.Mutex` over the interrupted/settled/watch state, pending wake actions and the existing `Hooks`/`Task.Cancel`-style waits: an accepted interrupt is persisted first-wins against settlement, `watchInterrupt`/`unwatchInterrupt` manage exactly-once out-of-lock actions, and `spawnBlockingEWithToken`/`spawnBlockingWithToken` reuse the existing `BlockingPool` submission, liveness witness and `ctx.resumeShared` delivery without preempting an action. It adds no new native assumption, no native seam, no new extern and no refinement obligation; the "no preemption of arbitrary blocking calls" and unbounded `shutdownAndWait` limits remain stated Lean-side limits ([`docs/async-guide.md`](../async-guide.md#cooperative-blocking-cancellation)).

**The filesystem native seam stays thin and adds no formal obligation.** The filesystem bridge's native seam is `leanin-core/c/file_core.c` behind `LeanInCore.Native.FileCore`: libc-only wrappers for `open`/`pread`/`pwrite`/`write`/`fsync`/`fdatasync`/`ftruncate`/`fstat`/`close` plus the namespace wrappers (`stat`/`lstat` over the reused 64-byte stat record, opaque job-local `DIR*` open/next/close for directory snapshots, `mkdir`/`unlink`/`rmdir`/`rename`/`link`/`symlink`/`readlink`/`realpath`/`chmod`/`sync_dir`), errno accessors (extended with `ENOENT`/`EEXIST`/`ENOTDIR`/`ENOTEMPTY`/`ELOOP`/`ENAMETOOLONG` beside the existing `EINVAL`/`EISDIR`/`EBADF`/`EIO`) and a bounded error-message helper, with no handle state, scheduler, waiter, mutex or buffering. All handle policy — admission, close-once, concurrency, pending settlement, `writeAllAt` progress and error mapping — stays in Lean (`LeanIn/FS/Bridge.lean` behind `LeanIn.FS.File`) over the caller-owned `BlockingPool` and `Hooks`, one syscall job per admitted operation; the opt-in `LeanIn.FS.Namespace` layer (`LeanIn/FS/Namespace.lean`) stays equally thin, submitting one pool job per syscall and composing `createDirAll`/`removeDirAll`/`copy` in Lean over those steps, adding no runtime, waiter or mutex policy and no `Awaitable` instance, classifier name or awaitability table row. This adds no new formal assumption, no native seam obligation and no refinement claim: the wrappers are trusted POSIX/libc calls, the existing `BlockingPool` and `Hooks` substrate is counted as before, and no C-source, linearizability, progress or durability proof is claimed. Its focused contracts are [`tests/filesystem-file-contract.md`](../../tests/filesystem-file-contract.md) (FS1–FS8, `BASE`) and [`tests/filesystem-namespace-contract.md`](../../tests/filesystem-namespace-contract.md) (NS1–NS10, `BASE`).

**Task-lifecycle counters are additive aggregate evidence on metered executors.** The opt-in `TaskLifecycleCounters` totals (`spawn`, `firstFire`, `settle`) are acquire atomic readings of Lean task-layer events recorded by relaxed additions on a metered executor (`Executor.lifecycleCounters`, `Metrics.lifecycle`), not span IDs, exact task durations or a proof claim: the three fields are independent acquire loads rather than one global snapshot, no clock is read, native 64-bit values wrap modulo `2^64`, and only quiescent readings carry the `firstFire ≤ spawn` and `settle ≤ spawn` relations (`settle` may exceed `firstFire` after cancellation before first fire). Counts come only from the named Phase 1 spawn routes on a metered executor; root driver computations, `Ctx.unbound`/synthetic contexts, `Pinned.placeOn` bodies, and the other documented uncounted custom or internal routes are outside the aggregate, while plain executors report `none`; `Task.Cancel.withLifecycle` returns the token unchanged for `none`, and the plain paths add no lifecycle clock read, lock, atomic write or token copy, carrying only the optional lifecycle field on `Ctx`/`CancelImpl` and option checks. This additive observation adds no native seam assumption, no new refinement obligation or discharge, no awaitability table row, no observer/callback type, span ID, OTel/OTLP/exporter hook or per-task tagging surface, and no Phase 2 seam (a general optional executor observer/hook seam is deferred to Phase 2). Existing per-carrier `CarrierCounters` (`fired`, `busyNanos`) remain unchanged and distinct; see `docs/interface.md` and `tests/task-lifecycle-counters-contract.md` TLC1–TLC6.

**Existing evidence, cited not prescribed.** LeanIn's current implementations are recorded for
orientation: the sync core in `leanin-core/c/sync_core.c` behind the generic bindings `LeanInCore.Native.SyncCore`/`LeanInCore.Sync.Ops` and the public `LeanIn.Task.Sync` policy surface, the lane-handoff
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

**Package layout and build separation (D40).** Root package `leanin` requires only the sibling path package `«leanin-core»` (`leanin-core/`); `«leanin-core-proofs»` (`leanin-core-proofs/`) requires `«leanin-core»`. A normal `lake build` or `lake build LeanIn` resolves and builds `«leanin-core»` only and never resolves or builds `«leanin-core-proofs»`, a Sealean dependency or proof-package modules; the proof package builds separately with `nix develop -c bash -c 'cd leanin-core-proofs && lake build'` and the core package builds standalone with `nix develop -c bash -c 'cd leanin-core && lake build'`. The `sync_core` family places `leanin-core/c/sync_core.c` and its `extern_lib sync_core` block in `leanin-core/lakefile.lean`, generic bindings in `LeanInCore.Native.SyncCore` (`leanin-core/LeanInCore/Native/SyncCore.lean`), the callback contract in `LeanInCore.Sync.Ops` (`leanin-core/LeanInCore/Sync/Ops.lean`) and the abstract model `LeanInCore.Model.RuntimeContract` in `leanin-core/LeanInCore/Model/RuntimeContract.lean`; the concrete model `LeanInCoreProofs.Model.SyncCoreConcrete` (`leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`) and trace drivers in `leanin-core-proofs/C/` live in the proof package. `LeanIn.Task.Sync` stays the public module and namespace and keeps its policy, while the old `LeanIn/Model/RuntimeContract.lean`, root `c/sync_core.c` and old trace paths are removed with no alias modules or re-export shims; `LeanIn.Model.EventLoopSeam` stays in `LeanIn` and imports the abstract contract from `leanin-core`. The package boundary does not isolate Lean ABI, GC, reference counting or `lean_mark_mt`: those remain explicit contracts and trusted assumptions. No C-source proof, weak-memory proof, concurrency/linearizability/progress/fairness proof or Lean/native ABI and compiler/FFI correspondence proof is claimed; all eight obligations remain undischarged, and the #263 and #278 formal routes target `leanin-core-proofs` while the runtime seam stays in `leanin-core`.


## 2. Lean object ownership and reference counting

Lean objects crossing a native seam follow an explicit ownership discipline. A **borrowed**
reference (`RefKind.borrowed`) is valid only for the duration of the synchronous call; the caller
keeps its own reference and the native side may not store the pointer or consume the reference. An
**owned** reference (`RefKind.owned`) transfers exactly one counted reference to the callee; the
callee retains, stores or drops it exactly once on every return path. A refusal follows the
borrowed/owned refusal rule below.

- **Credit movement, not a blanket retain.** The per-argument credit ledger below is normative over
  any general retain/take/return shorthand: a blanket retain-on-accept, decrement-on-take or
  return-on-every-refusal instruction does not override the row for the argument's role and
  admission result. `lean_inc` retains exactly once when a borrowed accepted payload becomes
  stored, and `lean_dec` releases a consumed or discarded credit exactly once; a take transfers the
  stored owned reference out to the caller, which then owns releasing it, and an owned acceptance
  moves the caller's existing counted reference without an extra retain. Operations must not drop a
  borrow they do not own, must not retain a payload twice, and must not drop a payload on refusal.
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
- **Zero-reference lifetime.** A zero-reference object cannot be retained back into existence
  without an explicit external pin/authority: retain requires an owned reference or a recorded pin,
  and releasing to zero is not a path to resurrection. A pin is a named lifetime authority, not a
  shell reference count.
- **Per-argument credit ledger and handoff identity.** This per-argument ledger is normative over
  any general retain/take/return shorthand: a blanket retain-on-accept, decrement-on-take or
  return-on-every-refusal rule does not override the row for the argument's role and admission
  result. Every ownership argument has an explicit disposition: borrowed acceptance creates one
  stored credit; owned acceptance moves one existing counted credit without an extra retain; take
  moves the stored credit out to the caller; discard consumes it; a refused owned payload is
  returned for slot publication or disposition; a refused owned waiter descriptor is
  consumed/dropped after unlock. A pre-mark on refusal is classified per operation: publication
  acceptance requires marking before publication, a refusal may leave a pre-mark only on a live
  object, and a refused owned waiter descriptor forbids it. Borrowed acceptance may rely on a
  strong reference or an active named pin authority; owned acceptance moves the caller's existing
  counted credit and therefore requires a strong reference (`refs > 0`) — a pin guarantees access
  but is not a counted credit to move, and a marked, initialized zero-reference unpinned object
  cannot be accepted as an owned handoff. Marking, initialization and publication require access
  authority (`refs > 0` or `pins > 0`); a zero-reference, unpinned object refuses mark, initPayload
  and publish. Named pin authority acquisition requires a live strong reference, pins are returned
  by `unpin` and remain returnable after `destroy` while the object is not finalized, so destroy
  does not strand a live pin; finalization requires both zero shell references and zero active
  pins. `release -> pin -> retain` at zero references and `pin -> release -> finalize` with a live
  pin are refused. Each credit carries a `CreditId`, target, owner and disposition; credit ids are
  unique and a credit has at most one owner; a consumed credit cannot be transferred, consumed
  again or re-created, so it cannot be resurrected without a fresh identity and authority.
- **Composition and residual release orderings.** Shell lifetime, payload credits, one slot and
  detached batches compose under `ComposedOwnership`; completed teardown consumes every residual
  credit exactly once (including the same object offered twice through distinct credits), destroys
  the shell and payload with one residual drop each, destroys the slot and retires every detached
  batch. Both residual orderings are reachable: destroy while live then last release/finalization,
  and last release followed by finalization alone. `ObjInv` makes drop accounting exact:
  destroyed or finalized implies the residual was dropped exactly once (`drops = 1`), a live object
  implies zero drops, and `drops ≤ 1` alone is not the no-leak claim. `HandoffStep` remains separate
  from `ObjReachable`, and `HandoffInv` carries credit identity, owner and no-residual-leak facts
  over the local handoff deltas. A live credit has one target/owner location keyed by `CreditId`;
  no storage generation is recorded or bound in a credit. `SlotCreditBound` requires a slot
  payload's backing credit to be unconsumed
  with target `.slotPublication`, `.publishedPayload` or `.readerExtraction`, so a `callerOwned`
  credit cannot back a slot even for the same object. `ComposedInv` requires that bound live credit
  for any slot payload and a live shell while a claimed, ready or extracting slot holds the
  payload, preventing shell destroy while the slot holds a payload or ready entry. Slot claim,
  initialization, marking, publication and take require that bound live credit; `giveToCaller`
  transfers a live credit to a named caller. A detached batch records its notice id, optional
  payload and retirement status; detaching requires only a fresh notice id and a live
  non-caller-owned backing credit for the optional payload (`ComposedStep.detach`). Backing uses
  interchangeable-reference semantics: a slot payload or unretired detached batch is continuously
  backed while at least one live non-caller-owned credit for the same payload exists, so consuming
  the only live backing credit of an unretired batch or slot payload is refused while that batch
  or slot remains outstanding (`credit_cannot_be_consumed_while_batch_outstanding`,
  `batch_shared_credit_consumption_refused`, `batch_shared_credit_refused`), and retiring releases
  the obligation; two batches may share one backing credit, and when that is the only backing
  credit it cannot be consumed until every batch retires. A replacement credit may take over only
  while existing backing covers the same payload in every step (`composed_backing_continuous`,
  `composed_interchangeable_backing_witness`); live residual credits agree on their payload object
  and keep that payload object non-destroyed and non-finalized
  (`ComposedInv.residual_credit_objects_agree`,
  `ComposedInv.payload_object_live_for_residual_credit`,
  `composed_live_credit_keeps_payload_obj_live`). Specific backing-credit identity and
  storage-generation binding is not claimed (`composed_specific_credit_identity_not_bound`). A
  consumed credit cannot back a batch payload and cannot be reused. Creating a credit with target
  `.consumed` and `consumed = false` is refused (`consumed_target_creation_refused`).
  `teardownBegin` applies slot destroy so a claimed slot marks `destroyPending` while keeping
  payload, claimant and `safeFree = false`, and does not destroy the shell, payload, credits or
  batches. `teardownFinish` is a total helper equal to `ComposedOwnership.teardown`; the legal
  replay transition `ComposedStep.teardownFinish` requires explicit `TeardownQuiescent` together
  with writer relinquishment (`claimant = none`) and extraction release
  (`slot.state ≠ .extracting`), and raw teardown of a claimed slot is not a legal step. Legal
  `teardownFinish` consumes only residual credits (`CreditLedger.teardownResidual`), destroys
  shell/payload and slot and retires batches while leaving a caller-owned credit unchanged
  (`composed_teardown_finish_inv`, `composed_teardown_finish_step_inv`,
  `composed_teardown_finish_requires_quiescent`, `composed_raw_teardown_claim_not_legal_step`,
  `composed_teardown_writer_handoff_witness`,
  `composed_teardown_extraction_finish_witness`). Named pin authority is tracked in
  `pinAuthorities`; `zero_ref_pin_loophole_refused`, `live_pin_blocks_finalize` and
  `pin_authority_return_path_witness` exercise the acquisition precondition, return path and
  quiescence rule, while `composed_caller_credit_survives_teardown` checks residual-only teardown.

Lean model: `RefKind`, `ObjState`, `ObjOp`, `ObjStep`, `ObjInv`, `ObjReachable`,
`HandoffOutcome`, `HandoffResult`, `HandoffStep`, `HandoffInv`; `destroy_idempotent`,
`finalize_idempotent`, `publish_unmarked_refused`, `obj_reachable_inv`,
`obj_residual_release_once_witness`, `obj_finalize_only_release_once_witness`, `handoff_step_inv`,
`handoff_credit_identity`, `handoff_owned_accept_requires_authority`,
`borrowed_publish_retains_once_witness`, `borrowed_refusal_keeps_reference_witness`,
`owned_publish_stores_once_witness`, `owned_refusal_returns_reference_witness`,
`handoff_unmarked_publish_refused`, `borrowed_refusal_drop_breaks_invariant` and
`owned_accept_double_store_breaks_invariant`; the credit ledger adds `CreditId`, `CreditAction`,
`CreditTarget`, `Credit`, `CreditLedger`, `CreditLedgerInv`, `CreditOp`, `CreditStep`,
`CreditLedgerReachable`, `ArgumentRole`, `AdmissionResult`, `PreMarkPolicy`,
`argumentCreditAction`, `preMarkPolicy`, `DetachedBatch`, `ComposedOwnership`, `ComposedInv`,
`ComposedOp`, `ComposedStep`, `ComposedReachable`, with `credit_step_inv`,
`creditLedger_reachable_inv`, `credit_no_duplicate_owner`, `credit_teardown_idempotent`,
`credit_teardown_disposes_all`, `credit_consumed_no_reuse`,
`credit_duplicate_object_teardown_witness`, `composed_teardown_disposes_credits_once`,
`composed_duplicate_object_teardown_witness`,
`borrowed_accept_creates_one_stored_credit`, `owned_accept_moves_one_credit`,
`take_moves_credit_to_caller`, `discard_consumes_credit`,
`refused_owned_payload_returned_for_slot_publication`,
`refused_owned_waiter_descriptor_consumed_after_unlock` and `pre_mark_refusal_classified`.
`HandoffStep` models the borrowed/owned acceptance and refusal handoff accounting: borrowed
refusal keeps the caller reference unchanged and may leave a pre-mark, borrowed acceptance marks
before publication and retains exactly once, owned refusal returns the same reference without
dropping, and owned acceptance stores the reference once without an extra retain; the breaking
controls are the refused unmarked publish, a refused handoff that drops, a zero-reference
unpinned owned acceptance, and an owned acceptance that double-stores. The breaking control for
the lifecycle is the refused unmarked publish. Issue #236 adds
`SlotCreditBound`, `TeardownQuiescent`, `teardownBegin`, `teardownFinish`,
`unpin_allowed_after_destroy`, `pin_return_after_destroy_witness`,
`zero_ref_unpinned_access_refused`, `zero_ref_access_refused`, `caller_credit_cannot_back_slot`,
`slot_claim_requires_bound_credit`, `batch_shared_credit_refused`,
`credit_cannot_be_consumed_while_batch_outstanding`, `two_batches_distinct_credits_witness`,
`consumed_target_creation_refused`, `nonconsumed_target_creation_witness`,
`composed_teardown_finish_inv`, `composed_teardown_writer_handoff_witness`,
`composed_teardown_extraction_finish_witness` and `argument_credit_disposition_consistent`.
Issue #241 adds the interchangeable backing and object-lifetime join
(`composed_backing_continuous`, `composed_live_credit_keeps_payload_obj_live`,
`composed_interchangeable_backing_witness`, `composed_specific_credit_identity_not_bound`,
`ComposedInv.residual_credit_objects_agree`, `ComposedInv.payload_object_live_for_residual_credit`)
and legal teardown replay (`ComposedStep.teardownFinish`, `TeardownQuiescent`,
`composed_teardown_finish_step_inv`, `composed_teardown_finish_requires_quiescent`,
`composed_raw_teardown_claim_not_legal_step`), leaving specific backing-credit identity and
storage-generation binding as a recorded residual. Residual credits are not independent roots:
`ComposedInv.residual_credit_payload_refs_positive` requires `0 < payloadObj.refs` whenever a
live residual credit exists, and `composed_reachable_residual_credit_refs_positive` exports that
fact for every reachable composed state. `composed_last_payload_release_with_residual_credit_refused`
refuses releasing the payload's last reference while a live residual credit exists (a legal
release step requires the pre-release count to exceed one), `composed_credit_creation_requires_live_payload_root`
keeps the payload rooted on credit creation that leaves a live residual credit, and the witnesses
`composed_last_release_residual_credit_refused_witness` (a reachable state with `refs = 1` and a
live residual credit admits no payload release) and `composed_residual_credit_refs_witness` (a
credit survives a permitted release from two references to one) exercise the guard. Residual
credits therefore support access only alongside a positive payload reference; no numerical
reference-count correspondence is claimed.

## 3. Atomic publication and slot reuse

A fixed-capacity slot table uses one atomic state word per slot with the lifecycle states
`empty` → `claimed` → `ready` → `extracting` → (`empty` or `closed`), plus table-level
admission/tombstone state.

- **Claim before access.** A publisher claims an **empty**, safe-free slot on an **open** table
  before touching the payload; the claim is an acquire operation (or is serialized under the
  table's lock), advances the slot generation, and records the claimant. A slot that is `ready`,
  `claimed` or `extracting` cannot be claimed again. A claim on a closed or destroyed table is
  refused.
- **Initialize and mark before release.** While claimed, the publisher initializes the payload and,
  if non-scalar, marks it multi-threaded (`lean_mark_mt`). Only then does it publish `ready` with a
  release store (or an equivalent release RMW/exchange). A publication without initialization and
  mark is refused. The release store orders every payload write and the mark before the
  `ready` state becomes observable.
- **Acquire before read.** A take (or clear/destroy drain) claims a `ready` slot with an acquire
  RMW/exchange before reading the slot's pointer, so it observes the initialized payload and its
  multi-threaded mark. Moving the owned reference out transitions the slot out of `ready` into
  exclusive `extracting`: the payload belongs to the reader and the storage is not reusable until
  the last access releases it. A second take cannot see the same item.
- **Slot reuse preconditions.** Reuse requires an open table and an **empty** slot whose storage is
  **safe-free** (all extraction/release completed): release returns reusable storage to the
  acquiring claimant only in that open empty state. A closed table is terminal and its slots are
  not reused; a stale claimant generation cannot touch a later claim. Old payload data must not be
  reachable through a reused slot; each claim advances the generation and resets the payload's
  marked/initialized status for the new item. Take/release discharge one claim once.
- **Close and tombstone.** `close` is idempotent and closes admission: later claims and
  publications are refused as closed, while slots already `ready` remain takeable and clearable,
  an `extracting` reader still releases storage into terminal `closed`, and a take from a closed
  table reports the closed/drained outcome once the item is gone. `destroy` is an idempotent
  tombstone: it closes admission, discharges a `ready` payload or in-progress extraction exactly
  once, preserves
  an in-progress extraction until its reader releases storage, and leaves no ready slot. Logical
  tombstone, drain-complete and safe-free are distinct statuses; a second destroy drops nothing.
  Aborting a claim names the owner that receives the aborted payload, and publication makes
  admission irrevocable. Destroying a `claimed` slot marks `destroyPending`, keeps the payload and
  claimant, leaves `safeFree = false` and drops nothing until the matching writer relinquishes the
  claim (`relinquishClaim` with that claimant and generation and a named receiving owner); only then
  does the slot become terminal closed/safe-free and drop the private value once. A wrong-generation
  or premature relinquishment and every take/publish after destroy are refused
  (`slot_destroy_claimed_handoff_witness`). A shell that still holds a slot payload, including a
  `ready` slot or a claimed slot awaiting its writer, cannot be destroyed: `ComposedInv` keeps the
  shell live while the slot is claimed, ready or extracting, and shell destroy becomes available
  only after writer relinquishment or extraction release returns terminal closed/safe-free.
- **Weak-memory assumptions and limits.** Ordering relies on the C11 atomics assumption in
  section 9: release publication and acquire observation for the slot state, and no access racing
  destruction of the atomic word itself. No weaker ordering is allowed for publication/take. The
  contract does not claim a weak-memory proof, a formal linearizability proof, or behavior for
  operations that violate ownership, mark-before-publish, or lifetime rules; those are refinement
  obligations.

Lean model: `SlotState`, `SlotTable`, `SlotOp`, `SlotStep`, `SlotInv`, `SlotReachable`;
`slot_destroy_idempotent`, `slot_claim_ready_refused`, `slot_closed_claim_refused`,
`slot_publish_unmarked_refused`, `slot_claim_generation_fresh`, `slot_stale_claimant_refused`,
`slot_take_once_exclusive`, `slot_reachable_inv`, `slot_reuse_witness`,
`slot_aborted_payload_owner_witness` and `slot_tombstone_drain_safe_free_witness`. The model
states one slot's protocol; a table of `n` slots is `n` independent instances under one
admission/tombstone phase.

## 4. Waiter registration, park/unpark and targeted wake

A waiter is a per-operation registration with an explicit phase and an optional recorded owner
route. The phase vocabulary is `preparing`, `parked`, `taken`, `cancelled`, `done`, and `closed`
for the close-batch disposition that neither takes nor cancels.

- **State-and-lock protocol.** An operation that cannot be served immediately registers a waiter
  (`preparing`) with its route/cancellation data; it then checks the guarded state condition and
  **parks** (`parked`) only if the condition is still false, under the same lock or atomic
  transaction that observes the condition. A condition commit and a parked waiter's detach happen in
  the same critical section (or equivalent atomic step): the state transition records the item or
  permit, detaches the waiter to `taken` (or sets the arm bit when no waiter is parked), and only
  after the unlock is the Lean wake batch resolved and routed. The native commit detaches a
  uniquely identified notice or batch and performs no Lean resolution under the lock; after unlock
  Lean resolves each notice with distinct `accepted`, `fallback` or `strictRefused` outcomes.
  Checking and parking as two independent steps is a lost-wakeup bug.
- **Wake is a hint, not a transfer.** A wake/unpark (`taken`) never transfers an item, permit, or
  ownership to the waiter and never commits or clears the primitive's state by itself. The woken
  computation rechecks the primitive state under the lock; if the item/permit is available it
  consumes it (`take` transitions the waiter to `done`), otherwise it registers a fresh waiter and
  parks again (or is cancelled). Spurious wakeups and wakes with no waiter are legal; a wake never
  makes a refusal unconditional success.
- **Targeted owner wake, per-route fallback and strict owner routes.** When a waiter recorded an
  owner route, a wake may be delivered through the owner-targeted push. Only the generic WakeTarget.deliver route falls back to its shared fallback on a refused owner push; strict owner routes (WakeRegistration.target, Mpsc.attachOwner and SpscConsumer.deliverWake) carry no shared fallback, never invoke a shared fallback for pinned work, and record a refusal instead. A Task.Sync waiter with a recorded owner route whose owner push refuses enqueues no retry and does not fall back to a shared route; an ownerless waiter uses the delivering step's or captured shared route. Acceptance reports a targeted wake; a refused owner wake is recorded as a refusal and never silently dropped. Which waiter a wake serves, and wake order,
  are unspecified for the public channel primitive unless a higher-level contract says otherwise.
  A shared wake on a waiter with a recorded owner route is refused and recorded as a refusal; it
  never silently bypasses the owner route.
- **Commitment, notices and generations.** A refused owner wake caused by a commit leaves the
  committed condition and payload intact: refusal never rolls back a committed send. A strict
  ownerless parked waiter has a legal commit path, and a commit detaches uniquely identified
  notice batches. Re-parking allocates a fresh registration generation so a stale notice cannot
  settle the next attempt; owner admission and stop record a named cleanup owner. Detached notices
  are conserved by identity until delivered or explicitly retired, with no duplicate delivery. The
  multi-waiter model exercises two waiters, competing takers, cancellation after detach and close
  waking all; the single-waiter model in section 4's Lean declarations is a local-safety projection
  of that protocol.
- **Take authority, registration, close disposition and aligned wake/ring state.** Take authority
  is checked at the take (`ChannelState.RunnableAttempt`), not inferred from detach: the waiter
  must be `taken`, its captured entry for the current `(waiterId, generation)` must be `accepted`,
  and any recorded owner must not be stopped; a detached entry alone, a refused notice including
  `strictRefused` cleanup, and a stopped-owner cleanup entry confer no retry authority
  (`channel_take_requires_runnable_attempt`, `channel_refused_entry_never_authorizes_take`). A live
  owner may legitimately win the take (`channel_slice_live_owner_terminal_witness`), so no fixed
  preferred receiver is assumed. Registration requires open phase, empty buffer, fresh waiter id
  and a live owner route (`channel_register_requires_empty_and_live`,
  `channel_commit_then_register_refused`). Close preserves committed payloads, buffered
  values and pending credits and never discards an accepted delivery
  (`channel_close_does_not_discard_pending`); close-notice delivery changes only `taken` or `parked`
  waiters and preserves `cancelled`, so cancellation wins over a later close notice
  (`channel_close_notice_preserves_cancelled`). Whole-notice resolution and per-entry resolution
  share `entryAllowsBool` and cleanup guards: `resolveNotice` resolves only outstanding allowed
  entries and appends only newly resolved route entries to `resolutionRoute`
  (`channel_resolve_notice_records_newly_resolved_once`); `resolveEntry` requires an unresolved,
  non-retired captured `(waiterId, generation)` pair with an allowed outcome and names a cleanup
  owner on strict refusal (`channel_resolve_entry_strict_refusal_cleanup`); `retireNotice` requires
  every captured entry resolved or retired (`channel_retire_requires_disposition`).
  `resolutionRoute` is a list of `(owner, outcome)` attributions, not a per-`(waiterId, generation)`
  uniqueness claim. `WakeProtoStep` aligns with this lifecycle: register,
  park and repark require `closePhase = open`; `settleClose` requires `ready = false`, so a committed
  ready payload keeps the close phase `closing` until taken
  (`wake_proto_register_after_close_refused`, `wake_proto_park_after_close_refused`,
  `wake_proto_ready_blocks_close_settlement`, `wake_proto_close_with_ready_stays_closing`);
  `WakeProtoStep.retire` takes and records a named `RetireCause` (`closed`, `cancelled`,
  `superseded`) on outstanding entries, while whole-notice resolution requires an allowed notice
  and per-entry resolution requires an unresolved non-retired captured entry with an allowed outcome
  (`wake_proto_resolve_requires_allowed`, `wake_proto_resolve_entry_requires_unresolved`,
  `wake_proto_retire_requires_cause`, `wake_proto_bulk_matches_entry_guards`).
- **Coalescing/arm bit and the separate SPSC subscription.** When no waiter is parked, a wake
  records a coalesced arm bit rather than a queue of wake tokens; repeated wakes collapse into the
  bit. The wake arm bit is not a transferable payload and is not forced equal to the SPSC
  subscription bit: the consumer arms its subscription while the ring is empty, the producer
  clears the subscription on publication, and a queued item with no subscriber and no kick is
  normal. Arm-then-park with `armed = true` and `ready = false` is legal, but the sleep boundary
  requires a live matching subscription or an explicit runnable recheck: park without a notification
  path is refused, and `ArmInv` proves that every parked waiter has a matching subscription, a
  named notification obligation, a runnable recheck, or a non-open close phase. A publication under
  a subscriber leaves a named obligation; kick success or failure moves the waiter to the runnable
  recheck queue, and kick failure records an explicit fault and closes admission (closing if work is
  queued, closed otherwise) so no further publication is admitted (`arm_kick_failure_closes_admission`).
  The explicit abstraction map projects subscription to wake-arm only while
  empty. A consumer racing publication either observes work on recheck or leaves a subscription
  whose named claimant owes notification or records an explicit fault. The ring separately tracks
  one identified `kickDebt` for a retained payload owed by an armed subscription: a failed wake
  batch consumes that debt and faults/closes admission without dropping the payload, a repeated
  failure without debt is refused, only a fresh armed publication creates new debt, and
  `closeNotifyFailed` requires `armed = true` (`ring_wake_batch_failure_requires_debt`,
  `ring_close_notify_failure_requires_arm`). `RingStep.setOwner` installs an owner only on an open,
  empty, unarmed ring, giving a reachable owner-configured state (`ring_owner_set_reachable`), and
  owner mismatch is classified as `.wrongOwner` before fault, closed or full handling
  (`ring_wrong_owner_precedes_fault`).
- **No-lost-wake invariants.** For every reachable protocol state, no waiter is `parked` while the
  committed condition is true, and if the committed condition is true a wake is either armed or a
  waiter has already been detached to `taken`. A park transition that ignores the committed
  condition violates the invariant and is the model's breaking control.
- **Per-entry notice responsibility and generations.** Captured notice entries are
  `DetachedWaiter` records with their own resolution, retirement flag and cleanup owner; one
  notice-level status is not used to describe a batch with distinct owners. Whole-notice resolution
  is allowed only when every captured entry permits the outcome, and `resolveEntry` records a
  per-entry outcome (strict refusal requires the captured owner to be in `stoppedOwners` and names
  the cleanup owner; fallback requires the fallback policy). Settlement joins the delivered notice
  to the exact captured `(waiterId, generation)` pair, so a stale notice from generation 0 cannot
  settle a re-parked generation 1 (`wake_stale_notice_generation_substitution_refused`); the
  mixed-owner batch witness resolves one stopped strict owner and one live owner separately
  (`wake_mixed_notice_per_entry_resolution_witness`).
  The per-entry disposition invariant `ChannelState.noticeEntriesDisposed` requires every
  non-detached notice's captured entry to be resolved or retired; terminal acceptance
  (`ChannelSliceAccepted`) and `ChannelStep.settleClose` require it
  (`channel_notice_non_detached_disposition`, `channel_slice_accepted_entries_disposed`,
  `channel_settle_close_clean`). Whole-notice `resolveNotice` is cleanup-aware: a `.strictRefused`
  resolution names a cleanup owner and must satisfy `resolveNoticeCleanupOk`, and a notice with
  still-outstanding captured entries stays `.detached` (`channel_resolve_notice_requires_cleanup`,
  `channel_resolve_notice_partial_stays_detached`). Cancellation retirement is explicit:
  `cancelRetireEntry` retires the exact `(noticeId, waiterId, generation)` captured entry with
  `RetireCause.cancelled` (`channel_cancel_retire_exact_entry`), whereas `cancelWaiter` alone
  changes only waiter phase and preserves notice captures
  (`channel_cancel_waiter_preserves_notice_captures`). Retirement authority is same-generation:
  `channel_cancel_retire_requires_same_generation_cancelled` requires the waiter of that id to
  be `cancelled` at the retired entry's generation, so a newer generation's cancellation cannot
  retire an older captured entry and the cross-generation trace `channelSliceStaleCancelRetireOps`
  is rejected (`channel_slice_stale_cancel_retire_rejected`). Reparking requires the old
  generation's captured entries to be resolved or retired
  (`channel_repark_requires_old_generation_disposed`), checked by
  `ChannelState.recheckDisposedBool`.
- **Capacity-one channel proof slice.** The aligned end-to-end `ChannelState` proof slice exercises
  capacity one with receivers R and S, strict owner O for R and a surviving route for S, a payload A
  with credit c, a racing stop of O, per-entry resolution, a competing take that delivers A once,
  a guarded recheck before re-park, a second detach via close, and terminal settlement with no
  buffered payload, pending credit, detached notice or pending waiter. Commit detaches all parked
  receivers atomically; resolution and wake/take/close-delivery require the native lock released and
  are attributed to Lean on permitted routes; strict refusal never routes to shared and never rolls
  back the commit; close preserves committed/buffered values. Both commit-before-stop
  (`capacity_one_channel_two_receivers_witness`) and stop-before-commit
  (`capacity_one_channel_stop_before_commit_witness`) terminal schedules are reachable, with the
  positive terminal defined by the trace fold (`channelSliceGoodTerminal`;
  `capacity_one_channel_two_receivers_witness` proves `ChannelTrace channelInitial
  channelSliceGoodOps channelSliceGoodTerminal`). The same acceptance predicate
  `ChannelSliceAccepted` accepts `channelSliceGoodOps` and rejects the exact two-line waiter-swap
  mutant `channelSliceSwappedOps` (`channel_slice_swapped_mutant_rejected`), while the live-owner
  alternative reaches a legitimate take (`channel_slice_live_owner_terminal_witness`). The S236
  first-regression trace `channelSliceMixedBulkOps` is rejected
  (`channel_slice_mixed_bulk_rejected`), its explicit cancellation-retirement counterpart
  `channelSliceMixedCancelRetireOps` is accepted
  (`channel_slice_mixed_cancel_retire_accepted`), and the good, live-owner and stop-before-commit
  schedules remain accepted (`channel_good_ops_accepted`,
  `channel_slice_live_owner_terminal_witness`,
  `capacity_one_channel_stop_before_commit_complete`). After `commitSendNoParked` buffers a payload
  without a wake notice, a live preparing receiver obtains fresh authority through
  `registerFreshConsumer` and `takeFreshPayload` (`ChannelState.FreshAccess`;
  `channel_fresh_access_requires_live_preparing`, `channel_fresh_receive_requires_access`,
  `channel_stopped_cleanup_fresh_receive_refused`), and `channelSliceFreshReceiveOps` reaches a
  clean closed terminal (`channel_fresh_receive_slice_accepted`,
  `channel_fresh_receive_after_unparked_send_witness`). These are the proved
  named schedules and mutants; no general mutation-completeness claim is made by this predicate.
  This is an abstract capacity-one proof-slice acceptance only; it is not a native channel
  refinement. No fairness, preferred-waiter order or single-waiter assumption is introduced; the
  single-waiter model remains a local-safety projection. A closing channel with a buffered payload
  admits a fresh receiving consumer (`channel_fresh_register_closing_requires_buffer`), takes the
  payload under fresh authority, and settles only with an empty buffer
  (`channel_settle_close_requires_empty_buffer`); the closing-drain schedule
  `channelSliceClosingDrainOps` is accepted (`channel_closing_drain_slice_accepted`,
  `channel_closing_drain_witness`), while the same schedule without taking the payload
  (`channelSliceClosingDrainNoTakeOps`) is rejected (`channel_closing_drain_without_take_rejected`).
- **What is not claimed.** No fairness, waiter order, bounded wake latency, or wake-before-park
  memory of a bare condvar is claimed. A bare condvar has no memory (A5); the protocol's own state
  and arm bit carry the condition. Cancellation is a phase transition to `cancelled` and a release
  of the waiter node; a cancelled waiter consumes no item or permit.

Lean model: `WaiterPhase`, `Waiter`, `RoutePolicy`, `WakeState`, `WakeOp`, `WakeStep`,
`WakeState.NoLostWake`, `WakeState.StrictNoFallback`, `WakeState.refuseOwnerWithFallback`,
`WakeInv`, `WakeReachable`; `wake_no_lost_wake`, `wake_hint_preserves_ready`,
`wake_shared_preserves_ready`, `wake_targeted_witness`, `wake_refusal_fallback_witness`,
`wake_strict_refusal_witness`, `wake_ownerless_fallback_witness`, `park_requires_not_ready`,
`park_ignoring_ready_breaks_no_lost_wake`, `strict_refusal_fallback_breaks_strict_inv`,
`wake_shared_refuses_owner_route` and `wake_strict_ownerless_commit_witness`. The multi-waiter
protocol adds `WakeProtoState`, `WakeProtoOp`, `WakeProtoStep`, `WakeProtoInv`, `WakeProtoReachable`,
`ResolutionOutcome`, `WakeNotice`, `WakeProtoWaiter` and `DetachedWaiter`, with
`wake_detached_notice_conservation`, `wake_notice_resolve_once`, `wake_resolve_preserves_commit`,
`wake_commit_enabled_for_legal_parked_route`, `wake_shared_owner_route_no_silent_bypass`,
`wake_stopped_owner_park_refused`, the multi-waiter/close/cancel/re-park witnesses and
`wake_strict_ownerless_commit_regression_witness`. The separate SPSC arm protocol is
`SpscArmState`, `ArmOp`, `ArmStep`, `ArmReachable`, with `arm_projection_requires_empty`,
`arm_then_park_legal_witness`, `publish_before_arm_recheck_witness`,
`arm_then_publish_race_witness`, `close_while_armed_empty_witness` and
`arm_race_obligation_or_observation`. The capacity-one channel slice is `ChannelWaiter`,
`ChannelNotice`, `ChannelState`, `ChannelOp`, `ChannelStep`, `ChannelReachable`, with
`channel_commit_under_lock_no_resolution`, `channel_resolve_requires_unlock`,
`channel_resolutions_require_unlock`, `channel_refusal_preserves_commit`,
`channel_take_requires_open_or_closing`, `channel_register_after_close_refused`,
`channel_resolve_entry_strict_refusal_cleanup`,
`channel_settle_waiter_requires_captured_pair`,
`channel_stale_notice_generation_substitution_refused`, `channel_stopped_owner_wake_refused`,
`channel_repark_requires_empty_recheck`, `channel_notice_requires_outstanding_allowed`,
`channel_settle_close_clean`, `ChannelSliceAccepted`, `ChannelTrace`, `channelSliceGoodOps`,
`capacity_one_channel_two_receivers_witness` and
`capacity_one_channel_stop_before_commit_witness`.

  The arm and witness updates add `ArmInv` (`armInitial_inv`), `arm_kick_failure_closes_admission`,
  `wake_stale_notice_generation_substitution_refused` and
  `wake_mixed_notice_per_entry_resolution_witness`; `DetachedWaiter` now carries per-entry
  `resolution`, `retired` and `cleanupOwner`, and `settleWaiter` joins captured attempts exactly.
  `RingStep.offerCommittedNotifyFailed` requires a claimed arm, so
  `ring_unarmed_kick_failure_refused` rejects an unarmed kick failure; in the ring model
  `PayloadId` in `accepted`/`retained` denotes an occurrence identity, while the credit ledger's
  `objectId` is object identity (distinct credits can keep the same object alive). The issue #236
  alignment adds `RunnableAttempt`, `ChannelInv`, `RetireCause`,
  `kickDebt`, `RingStep.setOwner`, `channel_take_requires_runnable_attempt`,
  `channel_refused_entry_never_authorizes_take`,
  `channel_slice_swapped_mutant_rejected`, `channel_slice_live_owner_terminal_witness`,
  `channel_reachable_inv`, `channel_generation_settles_once`,
  `channel_close_does_not_discard_pending`, `channel_close_notice_preserves_cancelled`,
  `channel_register_requires_empty_and_live`,
  `channel_commit_then_register_refused`,
  `channel_resolve_notice_records_newly_resolved_once`,
  `channel_retire_requires_disposition`,
  `wake_proto_register_after_close_refused`, `wake_proto_park_after_close_refused`,
  `wake_proto_ready_blocks_close_settlement`, `wake_proto_close_with_ready_stays_closing`,
  `wake_proto_resolve_entry_requires_unresolved`, `wake_proto_resolve_requires_allowed`,
  `wake_proto_retire_requires_cause`,
  `wake_proto_bulk_matches_entry_guards`, `ring_wake_batch_failure_requires_debt`,
  `ring_close_notify_failure_requires_arm`, `ring_wrong_owner_precedes_fault` and
  `ring_owner_set_reachable`. The capacity-one slice also adds
  `channelSliceGoodTerminal`, `channelSliceSwappedTerminal`,
  `capacity_one_channel_stop_before_commit_complete`
  and `channel_slice_swapped_mutant_rejected`. Issue #241 adds
  `ChannelState.noticeEntriesDisposed`, `ChannelState.noticeAllDisposed`,
  `ChannelState.resolveNoticeEntries`, `ChannelState.resolveNoticeCleanupOk`,
  `ChannelState.freshAccessBool`, `ChannelState.FreshAccess`,
  `channelSliceMixedBulkOps`, `channelSliceMixedCancelRetireOps`,
  `channelSliceFreshReceiveOps`, `cancelRetireEntry`, `registerFreshConsumer`,
  `takeFreshPayload`, with `channel_notice_non_detached_disposition`,
  `channel_resolve_notice_partial_stays_detached`, `channel_resolve_notice_requires_cleanup`,
  `channel_cancel_retire_exact_entry`, `channel_cancel_waiter_preserves_notice_captures`,
  `channel_fresh_access_requires_live_preparing`, `channel_fresh_receive_requires_access`,
  `channel_stopped_cleanup_fresh_receive_refused`, `channel_slice_accepted_entries_disposed`,
  `channel_slice_mixed_bulk_rejected`, `channel_slice_mixed_cancel_retire_accepted`,
  `channel_fresh_receive_slice_accepted` and
  `channel_fresh_receive_after_unparked_send_witness`. Issue #250 adds
  `channel_cancel_retire_requires_same_generation_cancelled`,
  `channel_repark_requires_old_generation_disposed`,
  `channel_fresh_register_closing_requires_buffer`, `channel_settle_close_requires_empty_buffer`,
  `channelSliceClosingDrainOps`, `channelSliceClosingDrainNoTakeOps`,
  `channelSliceStaleCancelRetireOps`, `channel_closing_drain_slice_accepted`,
  `channel_closing_drain_witness`, `channel_closing_drain_without_take_rejected` and
  `channel_slice_stale_cancel_retire_rejected`.

## 5. Bounded primitives: queue/ring, lock/mutex, channel, semaphore

The bounded primitives share outcome and accounting conventions. Capacity, permits and holders are
explicit; blocking and non-blocking forms are distinct.

- **Bounded queue and channel.** A channel/queue has a positive capacity and a length
  `0 ≤ length ≤ capacity`; creation with `capacity = 0` is refused loudly with typed `.invalid` and
  yields no queue (`queueCreate`), while every positive capacity is reachable (`QueueReachable.init
  n` for `0 < n`, proved invariant for all capacities, with a capacity-one witness). A non-blocking
  offer accepts while open and below capacity, reports backpressure (`.full`) at capacity while
  open, and reports `.closed` after close without changing the length. A non-blocking take returns
  one item while non-empty, reports `.empty` while open and empty, and reports `.closed` only when
  closed and drained. Buffered items remain drainable after close, and a fresh consumer may register while closing
  only when a buffered payload remains (`channel_fresh_register_closing_requires_buffer`); it
  then takes the payload under fresh authority and close settles only with an empty buffer
  (`channel_settle_close_requires_empty_buffer`, `channel_closing_drain_witness`), so a closing
  drain that never takes the payload cannot settle (`channel_closing_drain_without_take_rejected`).
  Accounting is conservative:
  every accepted item is either buffered or drained, and accepted = drained + buffered; close
  preserves buffered values.
- **Ghost item identity and ordering.** The queue tracks payload identities (`items`,
  `drainedItems`, `offeredItems`): an accepted offer appends its payload identity to the tail and a
  take returns the head identity and appends it to the drained history, so the invariant
  `drainedItems ++ items = offeredItems` pins FIFO order and identity (`queue_take_returns_head`,
  `queue_sequential_fifo_witness`). Offering A then B and draining A then A, or draining B before
  A, violates identity or FIFO order even when length/count totals are preserved; the order and
  identity mutations preserving totals are rejected by the same history detector
  (`queue_order_mutation_rejected_preserving_totals`,
  `queue_identity_mutation_rejected_preserving_totals`). Sequential offers append to the tail and
  drain FIFO; concurrent producer arrival order is explicitly unspecified, and interleaving two
  producers' sequential offers may produce either order (`queue_concurrent_order_unspecified_witness`).
- **Commitment and notification on the SPSC ring.** Commitment and notification failure are
  separate observations over identified payloads. A pre-publication refusal (full, closed, faulted
  or wrong owner) retains nothing and attempts no notification. Owner mismatch is classified before
  fault, closed or full as `.wrongOwner` and does not require the ring to be unfaulted
  (`ring_wrong_owner_precedes_fault`); an owner-configured ring is reachable through
  `RingStep.setOwner` on an open, empty, unarmed ring (`ring_owner_set_reachable`). A committed
  offer retains the payload once and makes it drainable once; a post-commit notification failure
  (kick, wake batch or close wake batch) marks the ring closing/faulted without removing or rolling
  back the committed payload and is not retryable as a refused offer. One armed subscription owes
  at most one identified `kickDebt` per retained payload: a failed wake batch consumes that debt
  and records the failure, a repeated failure without debt is refused, only a fresh armed
  publication creates new debt, and close notification failure requires `armed = true`
  (`ring_wake_batch_failure_requires_debt`, `ring_close_notify_failure_requires_arm`). A legacy
  single `wakeFailed` observation maps conservatively to "commit may have occurred and the payload
  may be retained; recheck/drain", never to rollback or assumed non-retention. The acceptance
  witness distinguishes payload A retained/drained once from distinct payload B refused on the
  faulted ring by identity.
- **Blocking and non-blocking operations.** A blocking operation that cannot proceed immediately
  parks the computation through section 4's waiter protocol (never blocks the carrier thread); a
  non-blocking operation never parks and reports the corresponding refusal/empty/full result. A
  parked sender's retry observes the current capacity/closed state; a parked receiver's retry
  observes the current buffered value/closed state. Cancellation of a parked operation removes its
  waiter and consumes no item or permit.
- **Lock/mutex.** A mutex is a semaphore with one initial permit; the public mutex is deliberately
  bare: no reentrancy, no guard type, and no owner check. A mutex/semaphore stores an available permit count only: no held count and no owner check are kept. A release increments the available permit count unconditionally while the primitive is live; a release without a matching acquire is undetected and is not refused. Mutual exclusion (at most one holder) is caller discipline, not enforced by the primitive. Acquisition succeeds while an available permit is positive, a second concurrent acquisition is refused or parked, and no FIFO/fairness or bounded acquisition latency is promised.
  The available-permit model's arithmetic result `sem_net_count_bound` is explicitly only a
  net-count bound under the hypothesis `released ≤ acquired`: an unmatched release followed by two
  accepted acquires still has `outstanding = 1` while two callers may both believe they hold the
  mutex (`sem_unmatched_release_two_acquires_witness`). Mutual exclusion is therefore proved
  separately in the matched-acquisition model `MutexState`: an acquisition issues a fresh identified
  right (`AcquisitionId`, actor `OwnerId`) only when no right is held, and a release requires a
  matching held identity and actor (linear release rights) or is refused. Every reachable matched
  history holds at most one right (`mutex_at_most_one_holder`, `mutex_exclusion`), and the old
  counterexample is not a matched holding history (`mutex_old_counterexample_not_matched_holding`).
  This models the caller's matched-acquire/release discipline; the bare primitive still enforces
  none of it.
- **Semaphore.** A semaphore stores an available permit count with an initial count (zero permits is
  allowed) and no configured maximum. Acquire decrements the available permit count when it is
  positive, else blocks (non-blocking form reports blocked); release increments the available
  permit count unconditionally while the primitive is live. The accounting ledger records
  `permits`, `initialPermits`, `acquired`, `released` and `blocked` with conservation
  `permits + acquired = initialPermits + released`; in the model `SemState.acquire` returns the
  updated state and a success `Bool`, while `SemState.release` returns the updated state
  unconditionally with no refusal flag. The available-permit model states only the net-count bound
  `sem_net_count_bound` under the arithmetic hypothesis `released ≤ acquired`; the matched-rights
  `MutexState` model carries the mutual-exclusion theorem (`mutex_at_most_one_holder`,
  `mutex_exclusion`) under matched acquisitions and linear release rights. Permit width is not
  narrowed by the contract; a cleanroom implementation must preserve the full permit count and
  report allocation failures rather than silently dropping permits. `Mutex` is the one-permit case.
- **Park, cancel, drain.** A blocking acquire/send/receive that cannot proceed registers a waiter,
  parks and can be cancelled; a close wakes all parked waiters so none stays parked, and their
  retries observe the closed state. Drain rules are per primitive: queue/channel drain buffered
  items then report closed; semaphore cancel consumes no permit; mutex cancel consumes no lock.
- **Unspecified.** Waiter order, delivery order between concurrent producers, fairness, bounded latency, and throughput are not specified. Sequential offers append to the tail and drain FIFO, but concurrent producer arrival order is explicitly unspecified and may produce either ordering of two producers' offers; no total order between concurrent producers is claimed. Mutex/condvar thread-order and wake order are unspecified by the substrate.
- **Stream-job coordinator seam.** The bounded native stream-job queue (`LeanIn/Runtime/StreamJob.lean`, `c/stream_job.c`) is a lower-layer coordinator over one fixed-capacity HCORE `LaneHandoff.SlotTable` and the same strict owner-route convention as `Mpsc`. The native shell owns one `pthread_mutex_t`, the FIFO head/tail indices, the admitted (accepted-but-unsettled) and in-flight counts, the sealed/closed/destroyed phase, the owner arm bit, the producer arm bit plus one pending producer-wake flag, and the reserved-take flag; the child `SlotTable` reference is owned by the shell and reported by its external-class `foreach`. `tryPush`/`push` mark a non-scalar payload multi-threaded outside the mutex, then under one short critical section check admission and `admitted < capacity` and publish through HCORE; `.full`/`.closed` leave the caller's reference untouched. `takeBatch` sets a sole-owner reservation (`take_active`) under the mutex without advancing `head`, moves the reserved slots out and builds the FIFO list outside it, then reacquires once to advance `head`, charge `in_flight` and claim any deferred destroy drain; `settle` clamps against `in_flight` under the mutex and claims a pending producer wake only when it released a permit. No critical section allocates a Lean object, drops a reference, invokes `lean_apply_*`, or calls HCORE `np_lane_slot_take`/`destroy`. Owner wakes use the native owner arm bit (armed only while empty and open), consumed by publication, `seal` or `destroy` to report one owed strict-route push; Lean stores only `target.ownerPush`, discards the shared fallback, counts refusals and keeps at most one `Option` waiter under its own `Std.Mutex`. Producer parking mirrors that with a native producer arm/pending bit and a Lean recheck under the producer mutex, disarming on cancellation or owner stop so no stale wake remains. The Lean side owns the opaque public type, strict route, single waiter registrations, cancellation/owner-stop integration and outcome tags; the native side owns storage, slot publication/take/destroy, counter/arm state and the two-phase take reservation; the HCORE slot table retains ownership of published payloads until take or deferred destroy. Trusted base is the Lean runtime, its GC/FFI/multi-thread marking, the HCORE `SlotTable` substrate and the C compiler toolchain; the coordinator is not model-checked or proved, no refinement, weak-memory, linearizability, progress/fairness or throughput theorem is claimed, and there is no compiler form, `Awaitable` instance or awaitability class added. Scenarios and the paired observation limits are in [`tests/stream-job-queue-contract.md`](../../tests/stream-job-queue-contract.md).

Lean model: `OfferOutcome`, `TakeOutcome`, `QueueState`, `QueueTakeResult`, `QueueInv`,
`QueueReachable`, `queueCreate`, `queueOfCapacity`, `QueueState.takeItem`,
`QueueState.mutateDrainOrder`, `QueueState.mutateDrainIdentity`, `SemState`, `SemInv`,
`SemReachable`, `SemState.outstanding`, `AcquisitionId`, `MutexRight`, `MutexState`, `MutexInv`,
`MutexReachable`; `queueOfCapacity_inv`, `queue_reachable_inv`, `queue_closed_refuses_offer`,
`queue_buffered_values_drain_after_close`, `queue_full_refuses`, `queue_witness`,
`queue_create_zero_refused`, `queue_any_positive_capacity_witness`,
`queue_reachable_capacity_pos`, `queue_take_returns_head`, `queue_sequential_fifo_witness`,
`queue_concurrent_order_unspecified_witness`, `queue_capacity_one_witness`,
`queue_order_mutation_rejected_preserving_totals`,
`queue_identity_mutation_rejected_preserving_totals`, `sem_reachable_inv`,
`sem_net_count_bound`, `sem_mutex_witness`, `sem_unmatched_release_witness`,
`sem_unmatched_release_two_acquires_witness`, `mutexInitial_inv`, `mutex_reachable_inv`,
`mutex_at_most_one_holder` (matched acquisition/release rights), `mutex_exclusion`,
`mutex_release_requires_matching_right`, `mutex_matched_witness`,
`mutex_unmatched_release_refused_witness`, `mutex_second_acquire_refused_witness`,
`badMutexTwoHeld_breaks_invariant` and `mutex_old_counterexample_not_matched_holding`.

## 6. Close, drain, backpressure, refusal and result vocabulary

Primitives use one uniform vocabulary so a caller can distinguish retryable backpressure from
sticky closure.

- **Outcome.** `Outcome α` is either `ok value` or `refused refusalClass`. Primitive-specific
  result types (`.accepted`/`.full`/`.closed`, `.item`/`.empty`/`.closed`) map into this vocabulary:
  a full bounded offer is backpressure; an offer on a closed primitive is closed; an empty open take
  is an empty/would-block state; a closed drained take is closed.
- **Refusal classes.** `backpressure`, `wouldBlock`, `busy`, `invalid` and `attemptFailed` are
  **recoverable**: `invalid` recovers with a corrected request, `backpressure`/`wouldBlock`/`busy`
  recovers after a state change, and a terminal failure of one attempt (`attemptFailed`) recovers
  by starting a new attempt. `closed` and `unrecoverable` are **sticky** for the same resource
  generation: close remains closed on retry for offers and takes, and an unrecoverable
  resource/allocation failure is not retried into success at the same generation. A refusal reports
  the attempted operation, the missing capability/state, and the supported alternative where a
  public message is involved (the three-clause refusal voice in [`docs/interface.md`](../interface.md) §9).
- **Sticky refusal across resource generations.** Refusal classes are classified for offers
  (`OfferOutcome.refusal?`: `.full` is backpressure, `.closed` is closed) and for takes
  (`TakeOutcome.refusal?`: `.empty` is would-block, `.closed` is closed), and
  `RefusalClass.disposition` separates corrected-request, state-change, new-attempt and
  same-generation-sticky recovery (`refusal_disposition_taxonomy`). The abstract `ResourceState`
  carries a `Generation`: for a closed generation, repeated offer and take retries stay refused
  with `.closed`, keep the generation unchanged, and prove closure across retries
  (`resource_closed_offer_take_sticky`, `resource_closed_sticky_across_retries`); a permanent
  resource failure keeps `.unrecoverable` on offers and takes for that generation
  (`resource_permanent_failure_sticky_same_generation`), and the universal same-generation lemma
  `resource_permanent_failure_no_success_same_generation` proves every repeated offer or take for
  that generation remains `.unrecoverable` with no success while a fresh generation can be open and
  succeed. Corrected invalid input recovers on the
  same generation, pressure recovers after relieving state, and an attempt failure recovers with a
  new attempt (`resource_invalid_corrected_request_witness`,
  `resource_pressure_state_change_witness`, `resource_attempt_failure_new_attempt_witness`); a
  fresh generation is open and can succeed (`resource_closed_sticky_with_new_generation_witness`).
- **Close ordering.** The open → closing → closed close phase is the contract lifecycle convention; a primitive whose public surface exposes only closed admission is represented as closing while accepted buffered items remain drainable and closed only once drained, without adding a public phase accessor. Close phases never reopen. In `open`,
  offers are admitted. In `closing`, new offers are refused immediately, while accepted buffered
  items may still be taken/drained. `closed` is terminal and has no pending/buffered work. Close
  of an open primitive moves it to closing; repeated close while closing/closed is idempotent and
  never discards buffered items, and a repeated close does nothing; settlement, not another close,
  moves an empty `closing` mailbox to terminal `closed`. Settlement requires an empty buffer
  (`channel_settle_close_requires_empty_buffer`, `channel_settle_close_clean`); a closing channel
  with buffered data is not settled, and a fresh consumer may register while closing with a
  buffered payload (`channel_fresh_register_closing_requires_buffer`) to drain it.
- **Mailbox empty-take observation and public mapping.** After closing an empty mailbox
  (`mailboxInitial.close.take`) and after draining the last buffered item under `closing` before
  explicit settlement (`mailbox_drain_before_settle_observation`), the internal take observes
  `.empty`; this is an intentional internal pending-settlement observation, not a public open-empty
  result. `MailboxState.publicTakeOutcome` maps it explicitly: `.item` and `.closed` are unchanged,
  an internal `.empty` take maps to `.closed` when the mailbox is not open (and to `.empty` while
  open), pinned by `mailbox_public_take_mapping` and
  `mailbox_close_empty_take_observation`, matching the queue's public closed-drained result.
- **Close-phase monotonicity and no-reopen invariant.** `MailboxStep` gives every offer, take,
  close and settle edge, `MailboxTrace` lifts edges to traces, and `close_phase_monotone` proves
  `ClosePhase.rank` is nondecreasing on every edge, lifted by `mailbox_trace_phase_monotone` and
  `mailbox_reachable_phase_monotone` for reachable histories. `mailbox_never_reopens_closed_step`
  and `mailbox_never_reopens_closed_trace` prove a closed mailbox never returns to `open`, and
  `MailboxInv.never_reopens` records the `closedOnce`/phase invariant while
  `MailboxInv.closed_iff_settled` and `settled_le_one` pin settlement semantics (`closed` iff
  `settled = 1`). The mutant `MailboxState.reopenMutant` reopens `closing` before first settlement
  and provably breaks both monotonicity and the invariant
  (`mailbox_reopen_mutant_breaks_monotonicity`, `mailbox_reopen_mutant_breaks_invariant`).
- **Drain settlement.** Drain/settlement results are settled, notSealed and blocked; accepted work still pending under closing maps to blocked, not a separate public pending result. `settled` means all accepted work drained and the
  primitive closed; `notSealed` means the primitive is open and was never closed; `blocked` means
  a participant or dependency blocks settlement (including accepted work still pending under
  closing). Settlement to `closed` happens only when the buffer/pending set is empty; a closing
  primitive with buffered items is `blocked`, not `settled`. The channel slice enforces this as
  `channel_settle_close_requires_empty_buffer`: draining a buffered payload through a fresh
  closing consumer (`channelSliceClosingDrainOps`, `channel_closing_drain_witness`) settles, while
  closing without the take (`channelSliceClosingDrainNoTakeOps`) is rejected
  (`channel_closing_drain_without_take_rejected`).
- **Guaranteed vs unspecified.** Guaranteed: bounded capacity accounting, buffered-item drain after
  close, refusal outcomes above, and no silent drop of an accepted item or owned reference.
  Unspecified: which waiter is served first, cross-producer arrival order, fairness, and latency.
- **Post-commit failure and close.** A close or wake-batch notification failure after a commit
  preserves the committed payload and marks the ring/primitive closing or faulted; close wakes all
  parked waiters in one detached notice batch, with cancellation after detach retiring the notice
  and settlement deferred until detached notices are resolved or explicitly retired.
- **Identity-keyed cancellation and close.** Cancellation distinguishes cancel-requested (still
  pending, the backend may still complete) from cancel-won (terminal cancelled); late, duplicate
  and stale-generation terminal events are refused and terminal events are unique per accepted
  request identity. The closing witness continues through completion and settlement to terminal
  `closed`, and the two-token cancel/close slice exercises `closing`, cancel-requested, cancel-won,
  a bounded completion and settlement over distinct request and token identities. Eventual
  settlement is a premise, not a liveness proof; logical cancellation is distinct from physical
  backend retirement, and no backend use occurs after release.

Lean model: `ClosePhase`, `RefusalClass`, `RefusalDisposition`, `Outcome`, `DrainResult`,
`MailboxState`, `MailboxInv`, `MailboxReachable`, `MailboxOp`, `MailboxStep`, `MailboxTrace`,
`MailboxState.publicTakeOutcome`, `MailboxState.takePublic`, `MailboxState.reopenMutant`,
`ResourceState`, `ResourceReachable`; `refusal` classification facts (`closed_sticky`,
`unrecoverable_sticky`, `backpressure_recoverable`, `wouldBlock_recoverable`,
`busy_recoverable`, `invalid_recoverable`, `attemptFailed_recoverable`,
`refusal_disposition_taxonomy`, `offer_refusal_classification`, `take_refusal_classification`),
`resource_closed_offer_take_sticky`, `resource_closed_sticky_across_retries`,
`resource_invalid_corrected_request_witness`, `resource_pressure_state_change_witness`,
`resource_attempt_failure_new_attempt_witness`,
`resource_permanent_failure_sticky_same_generation`,
`resource_closed_sticky_with_new_generation_witness`, `close_phase_monotone`,
`mailbox_trace_phase_monotone`, `mailbox_never_reopens_closed_step`,
`mailbox_never_reopens_closed_trace`, `mailbox_reachable_inv`, `mailbox_reachable_trace`,
`mailbox_reachable_phase_monotone`, `mailbox_reopen_mutant_breaks_monotonicity`,
`mailbox_reopen_mutant_breaks_invariant`, `mailbox_public_take_mapping`,
`mailbox_close_empty_take_observation`, `mailbox_drain_before_settle_observation`,
`mailbox_close_refuses_offer`, `mailbox_close_idempotent`, `mailbox_drain_witness` and
`mailbox_closing_blocked_witness`. The ring offer model adds
`CommitOutcome`, `NotifyOutcome`, `CommitRefusal`, `LegacyOfferTag`, `RingState`, `RingOp`,
`RingStep`, `RingObservation`, `RingReachable`, `LegacyOfferTag.inference`,
`ring_precommit_refusal_retains_nothing`, `ring_commit_notify_failure_retains_once`,
`ring_offer_on_faulted_refused`, `ring_drain_exactly_once`,
  `ring_close_notify_failure_preserves_commit`, `ring_wake_batch_failure_preserves_commit`,
  `ring_ab_acceptance_witness`, `ring_ab_swap_rejected`, `legacy_wake_failed_conservative_inference`
  and `two_wake_failed_histories_distinct`; issue #236 adds
  `ring_wake_batch_failure_requires_debt`, `ring_close_notify_failure_requires_arm`,
  `ring_wrong_owner_precedes_fault` and `ring_owner_set_reachable`. The identity-keyed seam and cancellation slice add
`HandleId`, `TimerId`, `RequestKey`, `IoTerminalKind`, `IoRequestStatus`, `IoHandleEntry`,
`IoRequestEntry`, `IoReadinessEntry`, `IoTimerEntry`, `IoSeamState`, `SeamEvent`, `SeamOutcome`,
`IoSeamStep`, `IoSeamInv`, `IoSeamReachable`, `IoCountProjection`, with
`ioSeam_reachable_inv`, `io_count_projection_partition`, `io_pending_terminal_disjoint`,
`io_duplicate_terminal_refused`, `io_stale_identity_completion_refused`,
`io_two_token_cancel_close_witness`, `io_closing_refuses_and_settles_witness`,
`io_readiness_interest_witness`, `io_bounded_read_eof_and_would_block_witness`,
`io_timer_stale_generation_witness`, `io_loop_wake_coalesced_witness`,
`io_logical_cancel_retire_witness` and `io_handle_reuse_generation_witness`.

The post-R228 I/O refinements bind terminal result shape to submission (`IoRequestKind`,
`acceptsTerminal`), require `cancel-requested` or a closing handle before `cancel-won`, keep
buffer storage pinned until `physicalAck` after cancellation (`io_release_requires_physical_ack`,
`io_cancel_won_requires_backend_ack`) and refuse late events after release. Readiness withdrawal is
required before close and handle reuse invalidates old readiness
(`io_close_requires_readiness_withdrawn`, `io_reuse_invalidates_readiness`,
`io_stale_readiness_unobservable_after_reuse`); completion kinds reject wrong-shape read/write and
failed `.wouldBlock` terminals (`io_wrong_terminal_kind_refused`,
`io_failed_wouldblock_terminal_refused`, `io_accept_connect_terminal_shapes`). Canonical request
identity (`RequestKey.canonical`, `io_duplicate_canonical_request_refused`) prevents two live keys
with the same handle/generation/request id, timers re-arm only at a higher generation
(`io_timer_rearm_new_generation_witness`), and the strong closed-handle invariant
(`IoSeamClosedInv`, `ioSeam_closed_inv_reachable`) makes a closed generation-0 handle with a pending
request an unreachable negative fixture (`io_closed_generation_pending_negative`); the positive
fixture uses `closing`.

**Per-worker ownership binding, owner sessions and chosen-worker stream jobs reuse the close/refusal vocabulary.** `LeanIn.Runtime.WorkerBinding` is an opaque exact-worker capability with pure `worker` and no public constructor or eliminator; `WorkerBinding.forWorker` refuses an out-of-range worker with `.invalidWorker` (no modulo normalization, no worker-0 fallback) and a stopping lane with `.stoppedLane`, `WorkerBinding.current` requires the calling step's registered owner lane for the supplied executor token and worker and refuses any other or absent lane with `.foreignWorker`, and `WorkerBinding.run` places work on that exact worker's home lane before draining on stop. `LeanIn.Runtime.OwnerSession` keeps its state and all steps on the bound owner lane with wrong-lane `.foreignWorker` and closed/stopped `.stoppedLane` refusals: graceful `OwnerSession.close` closes admission only and drains accepted steps to completion, while executor stop settles accepted/in-flight steps first-wins as `.stoppedLane` without loss, duplicate settlement or committing a late state update. `LeanIn.Runtime.StreamJobOwner` composes `StreamMailbox` with a chosen-worker drain loop on the bound worker's home lane: `submit`/`trySubmit` preserve `.submitted`/`.full`/`.closed`, graceful `close` drains accepted jobs, `cancel` settles unfinished tickets first-wins with `StreamMailbox.closedError`, and executor stop settles unfinished jobs first-wins with `.userError workerBindingStoppedMessage` while pre-stop completed work keeps its result. No constructor is added to `WorkerPlacementRefusal`, no row is added to the §9 refusal table, the four public diagnostic message constants never print a token or private state, and no proxy route, new timer/loop primitive or timing/throughput guarantee is added.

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
  the native lock, then perform all potentially finalizing Lean operations (drops, Lean allocation,
  wake resolution); the only ownership work allowed under the lock is the non-reentrant or
  pre-acquired mark/retain stated in the short-lock section below.
- **No-allocation fast paths.** The SPSC fast path must not take a mutex, allocate a Lean object, create a per-item ticket, Join, waiter or result cell, drop a reference, or invoke Lean-level code/callbacks (lean_apply_*); the required one-time lean_mark_mt/lean_inc on an accepted borrowed payload is ownership work, not an allocation. Their steady state is a bounded sequence of atomic publication/arm operations (and at most a bounded nonblocking doorbell attempt). The MPSC coordinator's short lock section takes the coordinator lock and may call native slot helpers, but performs no allocation, no reference drop and no Lean invocation under the lock. Other operations (creation, growth, error paths, wake batch construction, drain/destroy residual drops) may allocate or block and are outside the fast-path promise.
- **Short-lock ownership operations and effect guards.** A short native lock section may perform
  non-reentrant or pre-acquired ownership operations (for example marking/retaining a payload
  before publication under an explicit runtime precondition that the payload is initialized and
  not concurrently owned), and native allocation if explicitly accounted for; it MUST NOT perform
  potentially finalizing Lean drops, Lean allocation, `lean_apply_*` invocation or wake
  resolution. Legal threading transitions record their effect in an explicit trace (`Effect`);
  forbidden effects under the lock have no transition (Lean allocation, finalizing drop, wake
  resolution, Lean invocation), and a recorded forbidden effect is an explicit invariant violation.
  Work under the lock is non-reentrant and owns or reuses its pre-acquired reference; it never
  acquires ownership by reentrancy under the lock.
- **Effect-derived fast-path predicate and callback context.** `OperationSpec.FastPath` requires
  the declared flags, the actual effect list and callback execution context
  (`callbackContextSafe`), so a fast-path spec with `invokesLean = true`,
  `runsWhileNativeLockHeld = true`, `dropsReference = true`, `takesNativeLock = true`,
  `allocates = true`, `createsControlCell = true`, a foreign-thread callback or a forbidden drop
  effect each violates the predicate; `spscOfferFast`, `spscTakeFast` and `mpscCoordinatorLocked`
  remain positive facts. Checking only a declared boundary field is insufficient: callback
  context and the effect trace are checked. A constant `OperationSpec` proof is a statement about
  the abstract record and cannot certify the native ABI.
- **Zero-allocation scope, implementation gap and parking vs mutex contention.** The
  no-allocation fast-path clause is read as a claim about the whole FFI call, not only payload
  storage; under that reading the current C SPSC successful take's construction of a Lean result
  constructor after the ring mutation is recorded as an implementation gap (the native ring
  mutation itself allocates no payload storage). Parking a computation through the waiter
  protocol is distinct from contention on the short native mutex: the short lock is not held
  while a computation is parked, and a parked waiter is not represented by spinning on or holding
  the native mutex.
- **What is not promised.** No latency, throughput, sub-microsecond end-to-end dispatch, fairness,
  or wait-free progress guarantee is part of this contract. Measurements live in benchmark records,
  not here. No callback runs on an arbitrary native thread; if a backend cannot deliver on a
  permitted boundary it must queue/bridge rather than call into Lean directly.

Lean model: `Boundary`, `Effect`, `OperationSpec`, `OperationSpec.NativeLockSafe`,
`OperationSpec.FastPath`, `OperationSpec.effectsAllowedWhileLocked`,
`OperationSpec.effectsAllowedOnFastPath`, `OperationSpec.callbackContextSafe`,
`spscOfferFast`, `spscTakeFast`, `mpscCoordinatorLocked`, `badLockedLean`, `ThreadingState`,
`ThreadOp`, `ThreadStep`, `ThreadingInv`, `ThreadReachable`; `fast_paths_take_no_lock_no_alloc`,
`spsc_fast_path_ownership_work_not_allocation`, `mpsc_coordinator_safe`,
`bad_locked_lean_violates`, `no_lean_under_native_lock`, `invoke_lean_under_lock_refused`,
`invokeUnderLock_breaks_invariant`, `thread_step_records_effect`, `thread_step_inv`,
`thread_reachable_inv`, `finalizing_drop_under_lock_refused`, `allocate_under_lock_refused`,
`resolve_wake_under_lock_refused`, `forbidden_effect_under_lock_breaks_invariant`,
`native_allocation_under_lock_witness`, `effect_policy_classification`,
`fast_path_invokes_lean_rejected`, `fast_path_held_lock_rejected`, `fast_path_drops_rejected`,
`fast_path_takes_lock_rejected`, `fast_path_allocates_rejected`,
`fast_path_control_cell_rejected`, `fast_path_foreign_callback_rejected`,
`fast_path_drop_effect_rejected` and `callback_context_checked`.

## 8. Backend-neutral event-loop/I/O capability seam

The seam is defined over abstract capabilities and abstract type parameters (`Loop`, `Handle`,
`Token`, `Listener`, `Stream`, `Bytes`). **No adapter type appears in the seam.** A capability is
described by its contract, not by a library handle or event constant.

The seam provides these capabilities:

| Capability | Contract |
| --- | --- |
| `readinessRegister` | Register readiness interest keyed by handle identity, generation and token; return a token-keyed accepted submission or immediate refusal, never final-looking data; observation is non-consuming and leaves the interest active; no Lean callback under a backend lock. |
| `readinessCancel` | Withdraw a keyed readiness interest before close or on a stop/deadline winner; return a transition or immediate refusal without consuming user data. |
| `cancel` | Request cancellation for a live request key; distinguish cancel-requested (still pending) from cancel-won (terminal); logical cancellation is distinct from physical backend retirement; report a transition or immediate refusal. |
| `closeHandle` | Close a handle: refuse new submissions immediately; move to `closing` while pending work remains and `closed` only after settlement; pending requests are cancelled, settled, or refused according to the handle's outcome contract; close is idempotent; no completion is silently dropped. |
| `timerArm` / `timerCancel` | Arm/cancel a one-shot timer keyed by timer id, generation and token in abstract clock units with due time `clock + duration`; a fired timer is delivered on a permitted boundary and stale-generation or duplicate fire events are refused; a clock is a clock, not a scheduler (A7). |
| `clockNow` | Read the explicit clock state; identical state and loop input return the same reading, the clock is monotone, and it advances only by stated clock-advance events; no resolution or wall-clock guarantee. |
| `wakeCrossThread` | Queue a cross-thread wake/poke for a loop into one coalesced pending bit and count; delivery is bounded by the backend's own progress; it is not a payload transfer. |
| `listenerBind` / `listenerAccept` | Bind a listener under handle identity/generation and submit a token-keyed accept (accepted request identity or immediate refusal); accepted streams are backend handles abstracted by `Stream`, never final-looking data. |
| `streamConnect` | Begin a token-keyed asynchronous connect submission or immediate refusal; completion is a separate terminal event keyed by request identity. |
| `streamRead` / `streamWrite` | Submit a bounded read or write keyed by request identity/token, never final-looking data; reads have a bound and distinguish EOF terminal from would-block refusal; write completion reports a prefix with `prefix ≤ total` and `prefix ≤ bound`, the suffix remains caller-owned; data bytes are abstract `Bytes`; readiness is non-consuming and backpressure is reported. |
| `streamClose` | Close a stream: subsequent stream operations are refused, buffered resources are released once after terminal status, and close/cancel ordering follows `closeHandle`. |

**Identity-keyed submission and terminal histories.** Each accepted request is keyed by
`RequestKey` (handle identity, handle generation, request identity and token); uniqueness is scoped
to handle identity and generation, and handle reuse advances the generation so stale keys and
stale-generation terminal events are refused. Accepted identities partition into pending
(including cancel-requested) and terminal statuses; terminal events and terminal request
identities are unique, and late or duplicate terminal events are refused. An immediate refusal
leaves the state unchanged with a refusal event; an admitted call is an `IoSeamStep` carrying a
keyed accepted submission, readiness interest, cancellation request/win, terminal event, handle,
timer or wake event. Buffer access ends at the terminal event, buffer release requires terminal
status, backend retirement requires buffer release, and no backend use is allowed after release.
For a cancellation winner before physical completion, the Lean-visible status is terminal but
storage stays pinned until an independent backend acknowledgment/copy (`physicalAck`); buffer
release requires both terminal status and `physicalAck`, and a late completion/retirement event
after release is refused (`io_cancel_won_requires_backend_ack`,
`io_release_requires_physical_ack`). Terminal result shapes are bound to the submitted request kind,
bound and write total (`IoRequestKind.acceptsTerminal`): read completion reports bounded bytes with
EOF, write completion reports the same total and a bounded prefix leaving the suffix caller-owned,
accept/connect have their own successful terminal shapes, and failed would-block/backpressure/busy
are not terminal kinds (`io_wrong_terminal_kind_refused`,
`io_failed_wouldblock_terminal_refused`, `io_accept_connect_terminal_shapes`).
Canonical request identity is `(handleId, generation, requestId)` excluding the token
(`RequestKey.canonical`), so two keys with different tokens but the same canonical request identity
cannot both be live (`io_duplicate_canonical_request_refused`). Readiness must be withdrawn before
close; handle reuse invalidates all readiness for that handle, and observing old readiness after
reuse is impossible (`io_close_requires_readiness_withdrawn`,
`io_reuse_invalidates_readiness`, `io_stale_readiness_unobservable_after_reuse`). Timers re-arm
only at a strictly higher generation with the new generation in the arm event, replacing the old
entry so old-generation fire is refused (`io_timer_rearm_new_generation_witness`).
Eventual settlement is a premise kept separate from safety and is not a liveness proof; the count
model is proved as a projection of the identity-keyed request table. Readiness observation is
non-consuming and distinct from completed I/O; echo/EOF is a terminal result while would-block is
an immediate refusal. Timer units are explicit clock units, stale timer generations are refused,
`timerCancel` carries a `TimerKey` with timer id, generation and token matching
`SeamEvent.timerCancelled`, and a stale-generation or stale-token cancel has no transition
(`io_timer_stale_cancel_refused`, `io_timer_current_cancel_witness`), and loop wakes coalesce into
one pending bit. Logical cancellation (cancel-requested and cancel-won) is a request and terminal
status, not proof that physical backend access has ended; physical lifetime ends only through
acknowledgment, buffer release and backend retirement, with release requiring `physicalAck` and no
backend use is allowed after release. The seam law `CapabilityLaw` ties `clockNow` to the explicit
clock state through `clock_determined` and constrains the other 13 capability methods with
method-indexed input/output agreement (`OutcomeAgrees`, parameterized by `RefusalTarget`, input
support and the expected accepted event) and state/target/input/external-failure-justified
refusal-cause validity (`RefusalCauseValid st method target inputSupported externalFailure r`),
replacing the tag-only `legalRefusalFor` filter (with `refusal_cause_legal` closing the law).
`SeamOutcome` carries `externalFailure`, and `RefusalTarget` names `.none`, a `handle` or a
`handleGen (handleId, generation)`. There are 13 `OutcomeAgrees` fields; `clockNow` is constrained
by `clock_determined` rather than `OutcomeAgrees`. Admitted write, accept and connect submissions
must be `submittedTyped` events whose event kind and handle match the input: `streamWrite` carries
a `.streamWrite (bytesLength bytes)` event keyed by `streamOf str`, `listenerAccept` carries
`.listenerAccept` keyed by `listenerOf listener`, and `streamConnect` carries `.streamConnect`
keyed by `streamOf str`; the stored request kind and bound match the event. An admitted
`streamRead` may use either the legacy keyed `.submitted` event or a typed `submittedTyped` event
of kind `.streamRead` keyed by `streamOf str`. The 13 `OutcomeAgrees` fields and the law's
`*_agrees` fields bind authoritative handle/token arguments through `handleOf`, `listenerOf`,
`streamOf` and `tokenOf`: an admitted event must agree with the explicit handle/token arguments
and key (for example `key.handleId = hid`, `tokenOf tok = key.tokenId`, `streamOf str = hid`), and
a mismatch is refused rather than silently ignored
(`capability_ignored_read_handle_argument_rejected`,
`capability_ignored_cancel_token_argument_rejected`). A timer arm agreement places the requested
duration in the due equation: an admitted `timerArm` event is
`.timerArmed tid gen tok (st.clock + dur)` (`capability_timer_arm_due`), so an adapter that ignores
the duration is rejected (`capability_zero_duration_timer_seam_rejected`). `CapabilityLaw` carries
a `reachable : IoSeamState → Prop` parameter and 13 reachable success existentials, one for every
non-clock capability; each `*_accepts` requires an accepted input in a reachable state.
`capability_success_existentials_reachable` proves all 13 reachable witnesses for the pure
`referenceSeam` instance, and `capability_unreachable_success_seam_rejected` rejects a read that
succeeds only in an unreachable duplicate-handle-id state (`ioSeam_handles_id_unique`,
`ioSeam_no_duplicate_handle_id`). An accepted accept terminal must name a fresh or explicitly
reserved child handle: `IoSeamState.reservedChildren`, `IoSeamState.ChildFreshOrReserved`,
`IoSeamStep.reserveChild`/`.childReserved`, and accept completion consume a reservation
(`io_accept_completed_requires_fresh_or_reserved`,
`io_accept_completed_listener_self_refused`, `io_accept_reserved_child_witness`). Accept
  completion atomically claims its child: `io_accept_completed_claims_child` requires
  `ChildFreshOrReserved`, adds the child to `IoSeamState.claimedChildren` and removes it from
  `reservedChildren`; `io_accept_completed_claimed_child_refused` refuses another accept reusing a
  claimed child; `io_register_claimed_child_consumes_claim` installs a handle only for the exact
  claimed child through `IoSeamStep.registerClaimedChild`, while an unrelated registration preserves
  the claim (`io_unrelated_registration_preserves_claimed_child`). Direct registration of a merely
  reserved child is refused (`io_register_reserved_child_refused`,
  `io_reserved_child_direct_register_refused_witness`), and a claim persists until exact
  registration or explicit disposal through `IoSeamStep.disposeChildClaim` (event
  `SeamEvent.childClaimDisposed`; `IoSeamStep.reserveChild` emits `SeamEvent.childReserved`)
  (`io_dispose_claim_releases_child`, `io_claim_disposal_witness`). A reservation is recorded by
`IoSeamStep.reserveChild`; accept completion consumes it and records the child claim, and
`IoSeamStep.disposeChildClaim` requires the child to be claimed (there is no direct reservation
disposal or abandonment transition; a reservation left by a failed or cancelled accept is an
explicit profile limit and is not a handle or ordinary owner). The witnesses
`io_two_distinct_accept_children_witness` accept two distinct children and register both, and
`io_duplicate_accept_child_rejected_witness` rejects aliasing one child across two accepts.
`CapabilityLaw.listenerBind_agrees` requires an admitted ordinary bind to install an ordinary
fresh handle and exclude claimed and reserved child IDs
(`capability_bind_admitted_excludes_claimed`); child installation stays the distinct
`IoSeamStep.registerClaimedChild` transition (`io_authorized_child_install_witness`). The mutated
seam `claimConsumingBindSeam` that consumes a claimed child through `listenerBind` is rejected
(`capability_claimed_child_bind_mutant_rejected`), and `capability_child_claim_bind_controls`
witnesses the four controls: ordinary bind on the claimed child is refused with unchanged state,
unrelated bind on another child is accepted preserving the claim, authorized installation on the
claimed child is accepted consuming the claim, and a duplicate accept on the claimed child is
refused.
Refusals are
not a tag filter: `.invalid` only applies to an input outside the supported domain; `.closed`
requires a closed or closing target handle (at the named generation for `.handleGen`, or any
generation for `.handle`); `.wouldBlock` and `.backpressure` apply only to bounded I/O methods
(`streamRead`, `streamWrite`, `listenerAccept`) on an open target at the key's generation and
`.backpressure` never applies to timers; `.busy` rejects a closed or closing `.handleGen` target
and accepts any other `.handleGen` phase (including open or absent), accepts a `.handle` target
when no closed or closing handle with that id exists, and accepts the timer-cancel/wake `.none`
target; and
`.attemptFailed`/`.unrecoverable` require claimed `externalFailure`. `.clockNow` never refuses, so
constant-clock and always-refusing records are not lawful seams, and adapters returning unrelated
readiness, wrong typed events or impossible refusal causes are rejected
(`capability_refusal_state_justified`, `capability_always_closed_cancel_seam_rejected`,
`capability_unrelated_readiness_adapter_rejected`, `capability_wrong_event_adapter_rejected`,
`capability_wrong_refusal_adapter_rejected`, `capability_write_submission_event`,
`capability_accept_connect_submission_event`, `capability_write_terminal_shape_locked`,
`capability_every_outcome_method_agrees`, `capability_success_existentials_reachable`). The
closing-generation positive fixture uses a `closing` handle; a closed generation-0 handle with a
pending request violates the proved `IoSeamClosedInv.closed_no_live` and is an unreachable negative
fixture (`io_closed_generation_pending_negative`, `io_closed_pending_unreachable`).

**Pure reference capability instance and linked paths.** `referenceSeam : CapabilitySeam Nat Nat
Nat Nat Nat Nat` is a pure decision procedure over `IoSeamState` implementing all 14 methods with
explicit handle/generation/token checks, `submittedTyped` events and `bytesLength b := b`;
`referenceSeam_lawful` proves the full `CapabilityLaw` for it, and
`capability_success_existentials_reachable` proves reachable witnesses for all 13 non-clock
success existentials; `reference_io_linked_witness` exhibits linked reachable paths through the same instance: bind →
accept → fresh child and connect → connected stream; a 4-byte write completing 2 bytes leaving
exactly suffix 2 and rejecting a read terminal for that write key; cancel-requested → cancel-won,
early release refused, backend acknowledgment, release and retirement once, plus a branch where
completion wins after cancellation was requested; and readiness withdrawn before close, handle
reuse rejecting stale readiness, timer re-arm with a new token rejecting old fire and stale cancel,
coalesced wake and monotone clock. This is a pure abstract reference instance and linked witness,
not a platform adapter, scheduling guarantee or native implementation.

**One cancellable read through an ordered replay.** The cancellable-read profile is
`ReadHistoryAccepted` over `ReadHistory` (`ReadCall`, `ReadExternalEvent`, `ReadOp` with
`submitRead`/`cancelRequest`/`closeHandle`/`completeRead`/`refuse`, `ReadCallResult`,
`ReadSnapshot`), distinct from the common non-cancellable `HistoryAccepted` relation. Acceptance
requires one ordered replay of `.callInvoked`, `.callCommitted`, `.callReturned` and `.external`
actions using a storage-independent order (`ReadOrderOK`, `readSortedActions`, `readActionKey`
with `(time, rank, tieNats)` where invoked precedes committed, returned and external at equal
time) that matches calls, commits, returns and external events exactly once
(`ReadCallsMatched`, `ReadEventsMatched`, `ReadTerminalFormsMatched`,
`readHistoryAccepted_iff_ordered_replay`; `read_order_storage_perm`). Each action drives
  `ReadReplayState` through `ReadReplayStep`/`ReadReplayTrace`, and seam-changing actions emit legal
  `IoSeamStep` transitions (`read_replay_emits_legal_io_steps`, `readApply?_emits_io_step`,
  `readApply?_sound`), with visibility-aware transfer evidence per call — a `submitRead` call with
  `visibleTime? = none` (pending invocation-only) carries no effective transfers, while a visible
  `submitRead` carries exactly one `creditCreated` owned by the call's actor, and non-submit calls
  carry none — and
  released-endpoint credit clearing (`read_replay_credit_transition_exact`). The prefix projection
  compares the concrete snapshot at
  every prefix (`liveKey`, `status`, `bufferAuthority`, `bufferCredit`, `bufferHolder`,
  `physicalAck`, `residualDebt`, `handlePhase`) with the replay state (`ReadPrefixAgreement`,
`ReadHistory.concreteSnapshotAt`, `ReadReplayState.projection`, `readPrefixAgreement_iff`), and a
fully retired endpoint has no residual debt and no live buffer credit
(`read_replay_endpoint_no_residual_debt`, `read_replay_prefix_agreement`). Both race branches are
accepted: cancel-win awaits an independent backend acknowledgment before release and retirement
(`readCancelWinHistory`, `read_cancel_win_history_accepted`,
`read_cancel_win_requires_ack_before_release`), and completion-win supplies acknowledgment after
cancel-requested and permits one release/retirement (`readCompletionWinHistory`,
`read_completion_win_history_accepted`, `read_completion_after_cancel_supplies_ack`); a dual
call/event terminal form agrees and is accepted once (`readDualTerminalHistory`,
`read_dual_terminal_history_accepted`). Storage permutation preserves acceptance
  (`read_storage_permutation_accepted`, `read_cancel_win_storage_perm_accepted`). Nine named
  mutations — the nine original read-replay rejection controls (their precise fault shapes are
  stated in sections 8 and 9) — are rejected: duplicate terminal (`readDuplicateTerminalHistory`, carrying conflicting
  terminal results where both views are reads with different byte counts), swapped token (`readSwappedTokenHistory`,
  conflicting views on token identity), stale generation, completion before submit, wrong
  terminal kind, release before acknowledgment, duplicate credit
  (`readDuplicateCreditHistory`, duplicated credit-creation transfers in both returned and
  committed lists), future credit (`readFutureCreditHistory`, a call-free history whose missing
  buffer-credit creation is detected against the seam) and post-close submit
  (`read_duplicate_terminal_rejected`, `read_swapped_token_rejected`,
  `read_stale_generation_rejected`, `read_completion_before_submit_rejected`,
  `read_wrong_terminal_kind_rejected`, `read_release_before_ack_rejected`,
  `read_duplicate_credit_rejected`, `read_future_credit_rejected`,
  `read_post_close_submit_rejected`). Issue #250 adds raw-terminal coverage and visibility guards:
  `ReadTerminalObservation`, `ReadCall.visibleTime?`, `ReadCall.visibleTerminal?`,
  `ReadExternalEvent.terminalObservation?` (normalizing `.cancelWon` to the `.cancelled` terminal
  kind), `ReadHistory.rawTerminalObservations`, `ReadReplayAction.terminalObservation?`,
  `ReadTerminalActionCoverage`, `ReadTerminalPrefixUnique`, `readTerminalActionCoverageB`,
  `readTerminalPrefixUniqueB`, `read_raw_terminal_coverage`, `read_terminal_prefix_unique`,
  `read_terminal_distinct_outcomes` and `read_terminal_action_has_source`. Visible-only matching
  means an unreturned, uncommitted call has no visible time and its unused
  `returnedAt` cannot mask a raw terminal event (unused returnedAt irrelevance);
  `ReadCall.actionNormal` canonicalizes that unused field and
  `read_unused_returnedAt_preserves_observable_replay` together with
  `read_unfinished_prefix_history_accepted`, `read_unfinished_prefix_returnedAt_irrelevant` and
  `read_unfinished_prefix_need_not_fully_retired` (with `readUnfinishedPrefixHistoryA`,
  `readUnfinishedPrefixHistoryB` and `readOpenPrefixHistory`) shows pending
  prefixes are accepted without changing the observable replay. Every raw terminal observation has
  one replay action per raw observation, every terminal action has a raw observation source, and
  every prefix has at most one terminal per request key (`read_replay_released_no_authority`
  records that a released buffer takes no authority). `readCallCreditOK` validates submit credit
  at visibility only: an invocation-only pending submit with empty transfers and effects is
  accepted with no authority before visibility (`readPendingSubmitInvocationHistory`,
  `read_pending_submit_invocation_accepted`, `read_pending_submit_no_authority`). The
  `raw external terminal mandatory` rule requires a raw external terminal observation, so
  call-only terminal evidence is outside this profile (`readCallOnlyTerminalHistory`,
  `read_call_only_terminal_rejected`); separately, a same-length credit-ID substitution
  (`readSubstitutedCreditIdHistory`, changing only the returned credit-creation transfer from
  `CreditId.mk 1` to `CreditId.mk 2` while the committed list keeps `CreditId.mk 1`) is rejected
  by `ReadCall.commitReturnConsistent`/`readCallFieldsOK` (`read_substituted_credit_id_rejected`),
  distinct from the duplicate-credit control (`readDuplicateCreditHistory`). Commit/returned field reconciliation is
  enforced by `ReadCall.commitReturnConsistent`, `ReadCall.visibilityFieldsOK`, `readCallFieldsOK`
  and `read_call_commit_return_consistent`; snapshot prefixes carry credit/holder identity in
  snapshot (`bufferCredit` and `bufferHolder`); refusal validation carries the attempted operation
  through `ReadAttempt` and checks `RefusalCauseValid` via `readRefusalValid`; and the general
  order facts are
  `read_replay_order_general` (acknowledgment before release, terminal before release, cancel-win
  before release, release before retirement, cancel-requested before terminal). A canonical
  fully-retired endpoint is `ReadHistoryFullyRetired`, tied to the actual ordered replay, and
  `read_fully_retired_history_no_residual_debt` derives canonical endpoint no debt (zero residual
  debt and no live credit or holder) for `read_cancel_win_history_fully_retired`,
  `read_completion_win_history_fully_retired` and `read_dual_terminal_history_fully_retired`
  (`read_cancel_win_history_no_debt`, `read_completion_win_history_no_debt`,
  `read_dual_terminal_history_no_debt`); `read_replay_prefix_agreement` and
  `read_replay_endpoint_no_residual_debt` retain the conditional replay statements. Additional
  rejections are `read_masked_terminal_rejected`, `read_mismatched_returned_credit_rejected`,
  `read_mismatched_returned_owner_rejected`, `read_return_only_duplicate_rejected`,
  `read_unsupported_effect_rejected`, `read_unjustified_refusal_rejected`,
  `read_call_only_terminal_rejected` and
  `read_substituted_credit_id_rejected`; fixtures `readMaskedTerminalHistory`,
  `readMismatchedReturnedCreditHistory`, `readMismatchedReturnedOwnerHistory`,
  `readReturnOnlyDuplicateHistory`, `readUnsupportedEffectHistory`,
  `readUnjustifiedRefusalHistory`, `readOverBoundTerminalHistory`,
  `readCallOnlyTerminalHistory` and `readSubstitutedCreditIdHistory`). `ReadHistoryAccepted` is
  the cancellable-read profile; full common-history keyed cancellation remains a recorded residual.

**Cancellation/close ordering.** Close refuses new submissions first, orders cancellation of
pending work before/with settlement, and reaches the terminal closed state only when no pending
work remains; a handle with pending work is `closing`. Cancellation, completion and close may race
through tokens, but the handle state and results must be consistent: exactly one settlement per
submitted request, no post-close submission accepted, and no double release of a stream/handle.
The two-token cancel/close witness exercises distinct request/token identities, close ordering,
  cancel-requested versus cancel-won, a bounded completion and settlement with no lingering pending
  identity; identity mutations (swapped tokens or duplicate terminal events) are rejected. The
  common `HistoryAccepted` relation is explicitly scoped to non-cancellable channel/ledger/effect
  histories: its `ObligationOp` has no cancel operation and `HistoryStep` has no keyed cancellation
  transition, while the cancellable-read profile is the one-request ordered replay
  `ReadHistoryAccepted` in section 8; full common-history keyed cancellation remains a recorded
  residual. For the common relation, a successful close reports `.closed` and cuts off later
  accepted submissions, while a refused close leaves admission open
  (`history_close_requires_closed_result` is the disjunction
  `a.result = .closed ∨ ∃ r, a.result = .refused r`;
  `history_close_completed_result_rejected`, `history_refused_close_no_cutoff_witness`,
  `history_submit_after_close_refused_witness`, `history_submit_after_close_rejected`); refusals
  are effect-free and state/input-justified (`historyRefusalJustified`,
  `history_refusal_state_justified`, `history_refused_send_open_rejected`,
  `history_refused_take_without_send_witness`).

**What is not in the seam.** No backend library type, handle, event constant, flag, or callback
signature appears in the capability definitions. **libuv is one adapter**, not the contract: the current
repository's shim (`c/netuv.c`, `LeanIn/Runtime/Io.lean`) is that adapter for the existing runtime.
An `epoll`, `io_uring`, or `kqueue` backend remains a future possibility and must satisfy the same
abstract capabilities. The seam does not require a thread-per-loop, a poll interface, or a specific
wake mechanism.

Lean model: `CapabilitySeam` (abstract type parameters and state-transition capability
signatures), `CapabilityKind`, `CapabilityLaw`, `capabilityRegister`, `capabilityRegister_nodup`,
`capabilityRegister_complete`, `capability_clock_determined`; the identity-keyed seam state adds
`HandleId`, `TimerId`, `RequestKey`, `IoTerminalKind`, `IoRequestStatus`, `IoHandleEntry`,
`IoRequestEntry`, `IoReadinessEntry`, `IoTimerEntry`, `IoSeamState`, `SeamEvent`, `SeamOutcome`,
`SeamOutcome.WellFormed`, `IoSeamStep`, `IoSeamInv`, `IoSeamReachable`, `IoCountProjection` with
`ioSeam_reachable_inv`, `io_count_projection_partition`, `io_pending_terminal_disjoint`,
`io_duplicate_terminal_refused`, `io_stale_identity_completion_refused`,
`io_closing_refuses_submission`, `io_readiness_observation_non_consuming`,
`io_write_prefix_bounds`, `io_write_suffix_ownership`, `io_clock_monotone_step`,
`io_clock_advances_only_by_event`, `io_would_block_refusal_wellformed`,
`io_two_token_cancel_close_witness`, `io_readiness_interest_witness`,
`io_bounded_read_eof_and_would_block_witness`, `io_timer_stale_generation_witness`,
`io_loop_wake_coalesced_witness`, `io_logical_cancel_retire_witness` and
`io_handle_reuse_generation_witness`; new evidence includes `IoRequestKind`, `RequestKey.canonical`,
`OutcomeAgrees`, `legalRefusalFor`, `capability_unrelated_readiness_adapter_rejected`,
`io_terminal_shape_required`, `io_wrong_terminal_kind_refused`,
`io_failed_wouldblock_terminal_refused`, `io_accept_connect_terminal_shapes`,
`io_release_requires_physical_ack`, `io_cancel_won_requires_backend_ack`,
`io_reuse_invalidates_readiness`, `io_stale_readiness_unobservable_after_reuse`,
`io_close_requires_readiness_withdrawn`, `io_submit_requires_canonical_fresh`,
`io_duplicate_canonical_request_refused`, `io_timer_rearm_new_generation_witness`,
`io_closed_handle_no_pending`, `io_closed_pending_unreachable`,
`io_closed_generation_pending_negative`, `IoSeamClosedInv` and `ioSeam_closed_inv_reachable`;
cancellation/close ordering is also `IoPhase`,
`IoHandleState`, `IoOp`, `IoStep`, `IoInv`, `IoReachable`, `io_reachable_inv`,
`io_close_idempotent`, `io_close_refuses_submit`, `io_cancel_close_witness` and
`io_closing_refuses_and_settles_witness`. Issue #236 adds `RefusalCauseValid`,
`TimerKey`, `referenceSeam`, `referenceSeam_lawful`, `reference_io_linked_witness`,
`capability_write_submission_event`, `capability_accept_connect_submission_event`,
`capability_write_terminal_shape_locked`, `capability_every_outcome_method_agrees`,
`capability_wrong_event_adapter_rejected`, `capability_wrong_refusal_adapter_rejected`,
`io_timer_stale_cancel_refused`, `io_timer_current_cancel_witness`, `ioReachableSample` and
`io_reachable_positive_sample`. Issue #241 adds `SeamOutcome.externalFailure`, `RefusalTarget`,
`RefusalCauseValid`, `IoSeamState.handlePhaseAtGen`, `IoSeamState.handleClosedOrClosingAnyGen`,
`IoSeamState.hasDuplicateHandleId`, `IoSeamState.reservedChildren`,
`IoSeamState.ChildFreshOrReserved`, `IoSeamStep.reserveChild`/`.childReserved`,
`zeroDurationTimerSeam`, `alwaysClosedCancelSeam`, `unreachableSuccessSeam`,
`ignoredReadHandleSeam`, `ignoredCancelTokenSeam`, `capability_timer_arm_due`,
`capability_zero_duration_timer_seam_rejected`, `capability_refusal_state_justified`,
`capability_always_closed_cancel_seam_rejected`, `capability_unreachable_success_seam_rejected`,
`capability_ignored_read_handle_argument_rejected`,
`capability_ignored_cancel_token_argument_rejected`, `ioSeam_handles_id_unique`,
`ioSeam_no_duplicate_handle_id`, `io_accept_completed_requires_fresh_or_reserved`,
`io_accept_completed_listener_self_refused` and `io_accept_reserved_child_witness`; and the
cancellable-read ordered replay `ReadOp`, `ReadTarget`, `ReadCallResult`, `ReadCall`,
`ReadExternalEvent`, `ReadHistory`, `ReadSnapshot`, `ReadReplayAction`, `ReadReplayState`,
`ReadReplayStep`, `ReadReplayTrace`, `ReadOrderOK`, `readSortedActions`, `readActions`,
`readActionKey`, `ReadCallsMatched`, `ReadEventsMatched`, `ReadTerminalFormsMatched`,
`ReadPrefixAgreement`, `ReadHistoryAccepted`, `readHistoryAccepted_iff_ordered_replay`,
`ReadCall.resultEvent?`, `ReadReplayState.projection`, `ReadHistory.concreteSnapshotAt`,
`readCancelWinHistory`, `readCompletionWinHistory`, `readDualTerminalHistory`,
`readStoragePermuted`, `read_order_storage_perm`, `read_cancel_win_history_accepted`,
`read_completion_win_history_accepted`, `read_dual_terminal_history_accepted`,
`read_cancel_win_storage_perm_accepted`, `read_cancel_win_requires_ack_before_release`,
`read_completion_after_cancel_supplies_ack`, `read_replay_prefix_agreement`,
`read_replay_endpoint_no_residual_debt`, `read_storage_permutation_accepted`,
`read_replay_emits_legal_io_steps`, visibility-aware `read_replay_credit_transition_exact` and the nine
`read_*_rejected` controls.

## 9. Trusted-base assumptions and refinement obligations

The lower layer trusts a small named substrate and owes explicit implementation duties. The register
is both the tables below and the Lean data `AssumptionClass`, `AssumptionId`, `assumptionRegister`
and `assumptionClass` in `leanin-core/LeanInCore/Model/RuntimeContract.lean` (12 entries: 5 platform guarantees,
4 implementation duties and 3 optional adapter choices; `assumptionRegister_nodup`,
`assumptionRegister_complete`, `assumptionClass_counts`). A `platformGuarantee` is a substrate
property trusted for every implementation; an `implementationDuty` is something the implementation
and its proof owe; an `optionalAdapter` is a condition on a selected adapter or profile, not
mandatory for a backend-neutral operation. Existing scheduler axioms A1–A7 in
[`docs/primitive-theory.md`](../primitive-theory.md) remain; `SchedulerAxiomId` and
`schedulerAxiomRegister` name them and `assumptionPremises : AssumptionId → List SchedulerAxiomId`
in the model cross-references where A1–A7 supply premises (`leanRuntimeAbi` uses A6 thread-entry;
`pthreadBackend` uses A1–A6; `eventLoopTransportProfile` uses A6/A7; `progressFairnessPremise` uses
A5/A6; the other entries use none), with `schedulerAxiomRegister_nodup`,
`schedulerAxiomRegister_complete` and `assumptionPremises_subset`.

| Lean id | Class | Trusted assumption / duty |
| --- | --- | --- |
| `c11AtomicOrdering` | `platformGuarantee` | C11 `_Atomic` release publication and acquire observation order payload initialization/mark before publication and observe it before read; release/acquire for packed counters/arm bits. |
| `c11AtomicLifetime` | `platformGuarantee` | C11 atomic object lifetime: an atomic word is only accessed while its lifetime lasts; no load/store races destruction of the word itself, while the implementation owes the proof that its reclamation respects lifetime. |
| `leanRuntimeAbi` | `platformGuarantee` | Lean runtime, ABI, scalar representation, borrowed/owned reference conventions and thread-entry conditions supplied by the Lean runtime; the implementation owes call-site authority and ordering. |
| `leanRuntimeGc` | `platformGuarantee` | Lean runtime allocator failure behavior (typed error/panic as stated), GC progress limits and finalizer quiescence limits; no real-time or finalizer-timing guarantee. |
| `compilerFfiLayout` | `platformGuarantee` | Compiler, FFI layout and Lean-source-to-native-semantics correspondence, including scalar representation. Missing dependency recorded explicitly: this model supplies no compiler/FFI or source-semantics argument. |
| `markMtPublicationDuty` | `implementationDuty` | Call-site authority, ordering and wrap bounds for `lean_mark_mt` and reference publication, and safe reclamation of the wrapping claim; idempotence of `lean_mark_mt` alone does not justify simultaneous marking of one object by two threads. |
| `externalClassRegistrationDuty` | `implementationDuty` | External-class registration exactly once (thread-safe), sound `foreach` traversal (empty `foreach` or explicit roots) and accounting for explicit roots. |
| `finalizerResidualDuty` | `implementationDuty` | Finalizer-safe operations, exactly-once residual release, and typed failure versus panic behavior per path. |
| `atomicReclamationDuty` | `implementationDuty` | Data-race freedom, valid atomic lifetime, reclamation ordering and the synchronizes-with edges in both slot-reuse directions. |
| `pthreadBackend` | `optionalAdapter` | Conditional pthread mutex/condvar/thread requirements (locking, predicate loops, start-failure handling, join and retirement) when a pthread backend is selected; not mandatory for backend-neutral operations. |
| `eventLoopTransportProfile` | `optionalAdapter` | Per-backend clock, wake transport, cancellation and buffer-retirement conditions; missing dependency recorded explicitly: this profile is conditional on the selected event-loop backend and is not a universal guarantee. |
| `progressFairnessPremise` | `optionalAdapter` | Progress/fairness premise for liveness claims only, never a safety premise; missing dependency recorded explicitly: no progress or fairness claim is made for safety and this premise appears in no safety obligation assumption list. |

**Refinement obligations and specifications.** These are obligations for the later cleanroom
native layer, recorded as Lean data `ObligationId`, `obligationRegister` (8 entries,
`obligationRegister_nodup`, `obligationRegister_complete`; completeness enumerates declared
constructors only and is not semantic evidence). Each obligation has an `ObligationSpec` record
(`obligationSpec : ObligationId → ObligationSpec`) with abstract model-level safety lemmas in
`proposition` (`obligationProposition`, referencing the actual abstract invariants and relations of
sections 2–8, with `PolicyBoundaryState`/`PolicyBoundaryOp`/`PolicyBoundaryStep`/`PolicyBoundaryInv`/
`PolicyBoundaryReachable` and `policyBoundaryTakeoverMutant` giving `leanPolicyBoundary` its own
reachable-state proposition and breaking control), an open falsifiable `historyRelation :
Implementation → Prop` (equal to `ImplementationRefines` for every obligation,
`obligationSpecs_share_history_relation`), `assumptions` (`obligationAssumptions`),
`observableEvents : List ObservableEvent` (`obligationObservableEvents`, descriptive event tags
only, not the relation input), `responsibleLayer : ResponsibleLayer`
(`obligationResponsibleLayer`) and the shared `TraceRefinementCriterion`. The criterion
(`traceRefinementCriterion`) allows internal stuttering, requires real-time order for nonoverlapping concrete calls, and accounts for intermediate ownership; `traceRefinementCriterion_holds`
proves its configuration clauses and `badTraceRefinementCriterion_rejected` is the near-miss
configuration control. `TraceRefinementCriterion.Valid` and `ObservableEvent` are configuration
metadata, not semantic evidence; the falsifiable target is the implementation/history relation
below. `obligationSpecs_complete`, `obligationSpecs_nonempty` and
`obligationSpecs_share_criterion` state that all eight records are present, have nonempty
assumptions and observable events and share the criterion; `policyBoundaryInitial_inv`,
`policyBoundary_reachable_inv` and `policyBoundary_takeover_mutant_breaks` check the policy-boundary
proposition. `no_obligation_discharged` proves `obligationDischarged` returns `false`; no
obligation is marked discharged (every obligation remains not discharged).
`obligationDischarged` is a transparent status marker and `obligationRegister_complete` is
enumeration-only, so neither is semantic evidence; all obligations remain open and no native
refinement is discharged.

**Falsifiable common implementation/history relation (issue #236 alignment).** The eight
registered propositions no longer stand alone as unparameterized abstract invariants. The open
obligation is over an `Implementation`, its admissible shared observations and an abstraction
relation: `Implementation.admits : SharedObservation → Prop`, where `SharedObservation` carries a
common `ConcreteHistory`, an optional `ReadHistory`, an optional list of `ChannelOp`s with an
optional recorded visibility-time cut `channelCut : Option Nat`, and a shared `DomainIdentity`;
`ImplementationRefines impl` requires every admissible observation to admit an
abstract execution for the common history (`∃ abs, HistoryAccepted obs.common abs`) and to satisfy
`SharedDomainsAgree obs` (`implementation_refines_applicable_domains`). Required views are derived
from accepted common activity: `commonRequiresRead` demands a read view when the common history has
accepted submit/complete calls or completion events, and `commonRequiresChannel` demands a channel
view when it has accepted send/take calls or a successful close. A present read view must satisfy
`ReadHistoryAccepted r` and `ReadCommonAgreement obs.common r`: submit matching is over credited
visible submits (`readSubmitOccurrences` keeps successful read submit calls with a visible time and
exactly one created credit) matching call ID, `RequestId`, credit, holder, actor and
visible/commit/return times, with full `RequestKey` event binding checked separately by the
read-side `readFullKeyBindingOK`, expected common completions at read buffer release, and pending
credit/holder agreement at every cut. Total read coverage is two-sided (`readSubmitCoverageB`,
`readCompletionCoverageB`, `read_common_coverage_exact_once`): every successful common submit is
represented exactly once by `readSubmitOccurrences`, every successful read submit call (including
uncredited or invisible read-side submits) is represented exactly once by `readSubmitOccurrences`,
and every common completion settlement is represented exactly once by read release evidence, with
call-form and event-form paired evidence counted as one `(key, completedAt, result)` completion
settlement identity (`CompletionSettlementKey`), with completion-event call-ID authority on
`concreteCompletionAuthority` because `expectedCommonCompletions` uses the matched submit call ID
while call-form/paired completion evidence carries the completion call ID; an uncredited common
submit or uncredited/invisible read-side submit is rejected until
represented. A present channel view requires `channelCut := some cut` and must satisfy
`ChannelObservationAccepted ops` and `ChannelCommonAgreement obs.common ops cut` (projected
send/close/take occurrences matched to common accepted occurrences by payload, credit and exact
attribution args, with takes matched by consumer owner route). The cut is a common visibility-time
boundary: `channelCutBoundaryOK h cut` requires every common channel call to be visible at or
before the recorded cut or invoked strictly after it, so no call straddles the cut; an ongoing
non-closed trace must project exactly the common channel occurrences visible through that recorded
cut (`commonChannelOccurrencesVisibleThrough`), the visible-through initial segment, and a closing
trace must match buffered payload and pending credits derived from that visible prefix
(`channelOccurrencePendingPayloads`, `channelOccurrencePendingCredits`,
`ChannelState.bufferedOccurrencesAgree`); a closed/drained terminal trace requires exact equality
of the unified ordered occurrence sequences (`commonChannelOccurrences h =
channelProjectionOccurrences p`), a valid cut boundary covering all occurrences, and
`ChannelSliceAccepted` for empty residuals. A present empty view (`some []`) is rejected for every
cut against the endpoint or wrong-credit histories (`channel_empty_endpoint_core_false_all_cuts`,
`channel_empty_wrong_credit_core_false_all_cuts`), while a pre-send fixture whose first invocation
is at 2 accepts an empty view at cut 0 (`channelPreSendCommonHistory`,
`sharedChannelPreSendEmpty`). The channel acceptance split is explicit: `ChannelTracePrefix ops` is
pure reachability from `channelInitial` with no phase guard (a closing trace with buffered work is
ongoing, and an attempted illegal settlement has no legal trace prefix), while
`ChannelObservationAccepted ops` supplies the non-closed guard on its first branch (`∃ s,
ChannelTrace channelInitial ops s ∧ s.phase ≠ .closed`) or delegates closed/drained terminal
traces to `ChannelSliceAccepted ops`; a closed-but-not-drained terminal trace (including the
no-take closing-drain trace) is rejected by both branches. `SharedIdentityMatches`
remains the metadata-summary check only — it concatenates the common and read `requestIds` and
`creditOwners` and requires `DomainIdentity.notices`/`waiterGenerations` to match
`channelSliceIdentities` of the channel operations (`DomainIdentity`) — and is not event
agreement: removing a required view and recomputing the summary cannot pass
`commonRequiresRead`/`commonRequiresChannel`, and supplying a bad view with a recomputed summary
cannot pass `ReadCommonAgreement`/`ChannelCommonAgreement`; missing-view, present-empty and
present-unrelated pairings are rejected for every recomputed `DomainIdentity` summary
(`channel_joined_present_empty_cuts_not_refines`,
`channel_joined_present_empty_wrong_credit_not_refines`,
`channel_joined_present_empty_no_cut_not_refines`, `channel_joined_present_unrelated_not_refines`,
`read_joined_present_empty_not_refines`, `read_joined_present_unrelated_not_refines`). The eight
obligations remain parameterized by the same `ImplementationRefines` relation
(`obligationSpecs_share_history_relation`), and H9b full ordered `DomainReplay` for shared waiter
generations, notice IDs and prefix `HistoryState` snapshots remains deferred and unclaimed. The
four-conjunct `implementation_relation_falsifiable` witnesses distinct read and channel witnesses:
the first conjunct has a present read view and no channel view (`readJoinedImpl` /
`sharedReadJoinedGood`), the second has a present channel view and no read view
(`channelJoinedImpl` / `sharedChannelJoinedGood`), the third is a singleton observation
(`sharedSpliceBad`) that admits no `ImplementationRefines` for any recomputed `DomainIdentity`,
and the fourth is the rejected `historyWrongRecipient` common history. A
`ConcreteHistory` records keyed `ConcreteCall` entries (invocation id, obligation op, actor,
recipient, arguments, invocation time, optional `committedAt` with committed effects and transfers,
return time, result, effects and identity transfers) plus separate `ConcreteCompletion` events.
Storage order of the call list is not the event order: `TimedEntry` records `(time, rank, callId,
effects, transfers)`, `sortTimed` sorts by the explicit `(time, rank, callId)` rule, and
`ConcreteCall.visibleEntries` emits rank `0` for both committed and returned calls: the committed
entry when `committedAt` is present and otherwise the returned entry;
`ConcreteCompletion.visibleEntry`/`AbstractCompletion.visibleEntry` emit rank `1`. Equal-time
calls order by call ID, and calls precede completions at equal time.
`ConcreteCall.visibilityTime` is the commit time when committed and the return time otherwise;
`concreteCallTimingOK` requires `invokedAt ≤ commit` and, on return, `commit ≤ returnedAt`,
while an uncommitted call requires `returned` and `invokedAt ≤ returnedAt`;
`concretePendingRecordOK` requires a call to be returned or committed, so uncommitted/unreturned
pending outcome records are rejected in the common profile while a pending committed prefix remains
legal. `concreteCallIdsOK` pins unique call ids. `concreteEntriesUpTo`/`abstractEntriesUpTo` are the
time-filtered sorted-entry helpers used by `history_prefix_sorted_event_time`;
`concreteOrderedEntries` sorts the concrete visible entries, and `concreteEntriesForPrefix` selects
entries up to the canonical event prefix. `canonicalAbstractEvents` (built by `sortEvents`) is the
single canonical `(time, rank, callId)` order shared by replay and timed projections: calls carry
rank 0 (both committed and returned), completions carry rank 1, equal-time calls order by call ID,
and calls precede completions at equal time (`canonicalAbstractEvents_perm`,
`canonicalAbstractEvents_ordered`, `canonicalAbstractEvents_call_id_tie`,
`canonicalAbstractEvents_calls_before_completions`). `HistoryOrderedPrefixes h abs` requires equal
entry counts and, at every canonical prefix, a witnessed `AbstractReplay` state whose
pending-credit and committed-payload projections and effects agree with the concrete
`concreteEntriesForPrefix` folds; `abstractReplay_take`, `history_ordered_prefix_transfer_folds` and
`history_accepted_prefix_credit_binding` establish transfer-fold equality with the replay pending
and committed projections at every prefix, including tie prefixes.
`history_storage_order_irrelevant` shows a reordered storage copy accepted against the same timed
execution, and `history_prefix_sorted_event_time`, `history_committed_effect_swap_rejected`,
`history_returned_commit_visible_at_commit`, `history_accepted_storage_permutation` and
`history_transfer_storage_order_irrelevant` retain their roles. `AbstractExecution` records
`AbstractCall` entries with a linearization time `linAt` constrained by commit visibility and
one-shot `AbstractCompletion` events. `HistoryAccepted h abs` requires `AbstractLegal abs` and
`HistoryMatches h abs`: `AbstractLegal` supplies a legal `AbstractReplay` over the canonical
`(time, rank, callId)` event order through the keyed `HistoryState`/`HistoryStep` machine (`send`
requires open admission and fresh payload and credit and appends the committed payload, owner pair,
pending credit, recipient FIFO queue entry and committed credit binding; `take` requires the
committed payload, its owner pair, a pending credit, the committed credit binding and the
recipient's FIFO head (`s.queueOf recipient = p :: rest`), removing them and consuming the credit;
`wake` requires the owner pair; `submit` requires open admission (`s.closed = false`) and a fresh
key not already submitted or completed; `complete` requires a submitted key not yet completed and
no outstanding request credit bound to the key (`HistoryState.noOutstandingRequestCredit`);
transfer-free `HistoryCompletionStep.completeEmpty`, `completePaired` and call-form
`HistoryStep.complete` require `HistoryState.noOutstandingRequestCredit` for the key, and
`HistoryCompletionStep.completeReadCredit` is the releasing transition that consumes the
submit-bound request credit; `close` requires open admission, result `.closed` and empty
effects/transfers; `effect` requires a free effect in `HistoryEffect.freeAllowed` and
`HistoryEffect.actorMatches`; `refuse` leaves the state unchanged and requires
`a.result = .refused r` with empty effects and transfers and `historyRefusalJustified`, and
`history_refusal_transition_witness` exhibits the accepted effect-free empty-take `.wouldBlock`
refusal (`historyRefusedTakeEmpty`) while an open-state refused send (`historyRefusedSendOpen`) is
rejected (`history_refused_send_open_rejected`, `history_refused_take_without_send_witness`) and
`history_refusal_effectful_rejected` still rejects an effectful refusal); `history_submit_requires_open` proves any accepted `HistoryStep`
with `a.op = .submit key` and `a.result = .submitted key` requires `s.closed = false`, so no
accepted abstract submit transition exists from a closed state (a refused submit is the `refuse`
transition); cancellation and completion-after-cancel remain outside the current abstract relation)
and also
checks unique call ids, ordered linearization, one-shot completion keys whose result is
`.completed key`, completion authority across call and event forms (`completions_legal`,
`completions_nodup`, `completion_results_valid`; `history_terminal_forms_agree`,
`history_duplicate_terminal_across_forms_rejected`), and completion-transfer timing and
multiplicity (`TransferBackedAt`, `transferOccurrences`, `TransferConsumptionUnique`,
`completion_transfers_backed`, `completion_transfers_unique`;
`historyCompletionTransferAccepted` and `history_completion_transfer_accepted_witness` accept a
history in which the submit K creates and binds `cRead`, the send creates `cQueue` for the queued
payload A, the completion releases `cRead` once, and the later take drains A with `cQueue`, while
  `history_completion_transfers_prior_and_unique`, `history_completion_transfer_future_rejected`
and `history_completion_double_consume_rejected` record the prior-timing and at-most-once
conditions). Those prior-timing and uniqueness theorems, together with
`history_completion_read_credit_released_once`, state that a reported release is authorized and
unique; separately, `history_credited_settlement_has_release` proves that every credited
settlement has a release (`comp.transfers = [.creditConsumed c]`, consumption and completed key),
and `history_transfer_free_completion_no_outstanding_credit` records the immediate-release guard.
The credited completion with empty transfers is the omission mutant `historyMissingReadRelease`,
rejected for every abstract execution (`history_missing_read_release_rejected`), and the credited
call-form escape `historyCreditedCompleteCall` is rejected (`history_credited_complete_call_rejected`);
the concrete guards are `concreteRequestCreditCreated`,
`concreteTransferFreeCompletionNoOutstandingCredit` and `concreteCompleteNoOutstandingCredit`. The single-fault wording applies only to the controls that actually isolate one
fault: `historyCompletionFutureTransfer` has no other call consuming the credit and fails because
the submit is observed after completion on the `cRead`/`cQueue` base;
`historyCompletionDoubleConsume` is `historyCompletionTransferAccepted` with only the second
`cRead` consumption added; `historyCompletionWrongCredit` consumes `cQueue` instead of the
submit-bound `cRead`; `historyCompletionCreation` replaces the read-credit consumption with a
credit creation; `historySubmitEffect` and `historySubmitConsumedTransfer` violate only the
successful-submit field guards; `historyCloseCommitOverlapSubmit` violates only the commit-point
cutoff; `historyClosedTakeBuffered` violates only the empty-queue requirement for a closed take
refusal (accepted counterpart `historyClosedTakeEmptyRefusal`, `history_closed_take_empty_refusal_witness`);
and `historyPairedTransfer` puts a consumed-credit transfer on the completion event paired with a
transfer-free completed call, and it is rejected by paired-terminal transfer freedom and by the
completion credit backing/binding requirements (`history_paired_transfer_rejected`).
`historyRefusedSendBacking` sets `validInput = false` so
its send refusal is justified and only take backing/credit binding fails. The older
send/take-shaped completion mutants are not single-fault isolates: their precise shapes are
`historyDuplicateCompletion` (a duplicate completion key on a valid submit),
`historyMismatchedCompletion` (a completion result/key mismatch on a valid submit),
`historyWrongCredit` (reversed credit-payload pairing on full sends and takes) and
`historyReversedFifo` (reversed drain order on sequential sends and takes). The call-free
`readFutureCreditHistory` has no submit call but carries external handle registration, typed
submission and terminal completion events, so its request is terminal with physical acknowledgment
and the seam accepts the release; its missing buffer-credit creation is detected both at the
submittedTyped prefix projection (the concrete snapshot has `bufferAuthority` true while the
replay projection has `bufferAuthority` false because `bufferCredit = none`) and at
`bufferReleased`, where the seam accepts the release but the replay stops with `bufferCredit =
none`. `readPostCloseSubmitHistory` has one submit call and fails at the commit replay step on the
closed handle; `readDuplicateCreditHistory` duplicates the submit's credit-creation transfers in
both the returned and committed lists, `readSwappedTokenHistory` carries conflicting views on
token identity, and the further isolated read fixtures are `readMaskedTerminalHistory`
(unreturned phantom call cannot mask a visible terminal), `readMismatchedReturnedCreditHistory`,
`readMismatchedReturnedOwnerHistory`, `readReturnOnlyDuplicateHistory`,
`readUnsupportedEffectHistory`, `readUnjustifiedRefusalHistory` and
`readOverBoundTerminalHistory`.
`HistoryMatches` checks matching invocation ids, arguments, outcomes, effects and identity
transfers through `CallSignature` bijections, linearization constrained by commit visibility
(`linWithin`: a committed call's abstract `linAt` equals its commit time, and an uncommitted
returned call's `linAt` lies within `[invokedAt, returnedAt]`),
real-time order for nonoverlapping concrete calls using the actual return time (`nonoverlap`),
commit timing `invokedAt ≤ commit ≤ returnedAt` on return, and `returned` with
`invokedAt ≤ returnedAt` on an uncommitted call (`concreteCallTimingOK`;
`history_commit_before_invocation_rejected`,
`history_commit_after_return_rejected`, `history_early_commit_late_return_accepted` and
`history_early_commit_pending_prefix_accepted`), pending-record rejection
(`concretePendingRecordOK`; `history_pending_uncommitted_close_rejected`,
`history_pending_uncommitted_submit_rejected`, while `historyPendingCommit` and
`history_pending_commit_witness` remain accepted), submit/completion form agreement
(`submitCompletion`), and ordered-prefix agreement (`orderedPrefixes : HistoryOrderedPrefixes h
abs`, with tie controls `historyTieReversedCallId`/`history_tie_reversed_call_id_rejected` and
`historyTieLegal`/`history_tie_legal_accepted`/`history_tie_legal_endpoint_empty`). Concrete
history checks (`concreteHistoryOK`) require unique call ids (`concreteCallIdsOK`), call timing and
pending-record guards (`concreteCallTimingOK`, `concretePendingRecordOK`), one-shot keyed
completions with validated result, call authority using `ConcreteCall.visibilityTime`,
prior-observation transfer backing using `visibilityTime`, cross-form consumption uniqueness and
the no-outstanding-credit completion guard (`concreteCompletionChecks`,
`concreteTransferFreeCompletionNoOutstandingCredit`, `concreteCompleteNoOutstandingCredit`),
accepted-only credit-payload backing for takes
(`concreteTakesBacked`) and excluded refused sends, per-recipient FIFO head order (`concreteFifoOK`;
`history_take_requires_fifo_head`, `history_fifo_take_skipping_head_rejected`,
`history_refused_send_not_backing_rejected`), close `.closed` result with empty effects/transfers
and post-close cutoff only on successful close (`concreteCloseOK`, `concreteSubmitAfterCloseOK`;
`history_close_requires_closed_result` is the disjunction
`a.result = .closed ∨ ∃ r, a.result = .refused r`, `history_close_completed_result_rejected`,
`history_refused_close_no_cutoff_witness`, `history_submit_after_close_refused_witness`,
`history_submit_after_close_rejected`), effect-free state/input-justified refusals
(`concreteRefusalEffectFree`, `history_refusal_state_justified`; ordinary FIFO receive is not
selective, so `historyRefusalJustified` `.wouldBlock` take requires `s.queueOf rcv = []` and
`history_refused_take_behind_head_rejected` is rejected while `historyRefusedTakeEmpty` and
`historyClosedTakeEmptyRefusal` remain accepted), and committed effect/transfer consistency on
return (`concreteCommittedConsistentOK`). The common-history state
records `bufferFull` and `failureEvidence`, but no `HistoryStep` transition sets either field from
`historyInitial`; `.backpressure`, `.attemptFailed` and `.unrecoverable` refusal justifications are
therefore unreachable in this model and are a recorded limitation rather than a proved refusal
path. Free effect evidence is
restricted to `HistoryEffect.freeAllowed` and must satisfy `HistoryEffect.actorMatches`
(`history_free_effect_restricted`, `history_free_delivery_refused`,
`history_wrong_allocator_rejected`), while ownership/state effects come from their transitions.
Internal stuttering is not an observable call and cannot erase
a call, effect, identity transfer or credit debt. `HistoryProjections h abs` holds all eight domain
projections via `callProjection o (s.signature)` from the same matched call list, and
`history_accepted_projects_domains` derives it from `HistoryAccepted` (`DomainProjection` carries
the ownership, close, callback, I/O, policy and call-effect projections derived from call fields, and
`waiters` projects the matched call's `(CallId × ObligationOp × OwnerId × CallResult)` without
synthesizing waiter, generation or notice identifiers or hard-coding `.accepted`). Allocation,
lock-scope, callback-invocation and policy-decision evidence is modeled as call effects
(`HistoryEffect.lockScope`, `.allocated`, `.callbackInvoked`, `.policyDecided`) with actor
attribution; `ObligationOp.effect` and `HistoryStep.effect` admit an accepted effect-bearing call
whose effect list is `[e]` and whose transfers are empty, leaving the history state unchanged.
`DomainProjection.effects` projects `(CallId × OwnerId × HistoryEffect)` from every matched call, and
the `callbackBoundary` callback and `leanPolicyBoundary` policy tuples retain effect evidence with
actor attribution from the same accepted execution; `history_effect_evidence_witness` accepts all
four effect kinds through matched calls and shows the projections retain them. These projections are
call-signature keyed abstract definitions over the same accepted execution, abstract-only, not a
native refinement or a per-obligation proof about native code. The H9a projection strengthening
includes accepted-only ownership tuples (`history_projection_replay_excludes_refused_sends`),
completion events and typed I/O lifecycle (`completionProjection`, `acceptedCallTuples`,
`DomainProjection.ioLifecycle`), and `history_projection_retains_completions_and_io_lifecycle`;
the common ordered call/completion replay at commit/return boundaries is now present
(`HistoryCompletionStep`, `AbstractEvent`, `AbstractReplay`, `canonicalAbstractEvents`); H9b full
ordered `DomainReplay` remains not implemented for shared waiter generations, notice IDs and
prefix `HistoryState` snapshots and remains an explicit residual, while the shared-observation
`Implementation` gate (extended by issue #258 and repaired by issue #260) enforces required
read/channel views derived from common activity, the applicable
`ReadHistoryAccepted`/`ReadCommonAgreement` and
`ChannelObservationAccepted`/`ChannelCommonAgreement` relations on the same observation (with the
recorded time cut `channelCut`, `channelCutBoundaryOK`, visible-through initial segment, terminal
exact ordered occurrence sequence and two-sided total read coverage), and
`SharedIdentityMatches` as the metadata-summary check only
(`implementation_refines_applicable_domains`). The smallest proof slice over the existing three
calls and one completion proves both count directions of the amended credit-binding invariant
(`HistoryState.creditBindingInvariant`, with `HistoryState.creditedLiveRequestKeys`,
`HistoryState.pendingCreditBindingCount`, `HistoryState.pendingProjection` and
`HistoryState.committedProjection`: every pending credit has exactly one live request or queued
occurrence and every non-pending credit has pending-binding count zero, each credited live
occurrence has exactly one pending credit, and historical request bindings are separated from
live ownership), together with the amended anti-reuse clauses — binding-payload uniqueness, every
`requestCredits` entry has a submitted key, a completed request credit is in `consumedCredits`,
and each credit/owner/key is unique per request entry — and its preservation across transitions,
replay and accepted prefixes (`history_credit_binding_invariant`,
`history_completion_credit_binding_invariant`, `history_replay_credit_binding_invariant`,
`history_accepted_prefix_credit_binding`), gives the five-state prefix witness
`history_completion_fixture_prefix_states` (initial none/empty/absent; submit `cRead`/empty/live
owning `cRead`; send `cRead,cQueue`/A backed by `cQueue`/live owning `cRead`; completion
`cQueue`/A backed by `cQueue`/settled no live credit; take none/empty/settled), and derives
`history_completion_no_stranded_request_credit` and
`history_accepted_transfer_folds_match_replay`. The common `HistoryAccepted`
relation remains explicitly non-cancellable: its
`ObligationOp` has no cancel operation and `HistoryStep` has no keyed cancellation transition;
the cancellable-read profile is the one-request ordered replay `ReadHistoryAccepted` in section 8,
and full common-history keyed cancellation remains a recorded residual. Named controls accept
`historyGood`/`historyGoodAbstract`, the empty-take refusal
`historyRefusedTakeEmpty`/`historyRefusedTakeEmptyAbstract` (`history_refusal_transition_witness`),
`historyRefusedCloseThenSubmit` (`history_refused_close_no_cutoff_witness`) and
`historySubmitAfterCloseRefused` (`history_submit_after_close_refused_witness`), and
reject `historyDuplicateCompletion`,
`historyMismatchedCompletion`, `historyWrongCredit`, `historyReversedFifo`,
`historyInventoryClose`, `historySubmitAfterClose`, `historyRefusalEffectful` and
`historyProjectionMismatch` through the same relation (`history_relation_accepts_good`,
`history_duplicate_completion_rejected`, `history_mismatched_completion_rejected`,
`history_wrong_credit_pairing_rejected`, `history_reversed_fifo_rejected`,
`history_invented_close_rejected`, `history_submit_after_close_rejected`,
`history_refusal_effectful_rejected`, `history_projection_disagreement_rejected`,
`history_refusal_transition_witness`, `history_relation_not_self_fulfilling`,
`implementation_relation_falsifiable`), with
`history_mutants_equal_totals` recording equal totals where applicable and
`historyPendingCommit`/`history_pending_commit_witness` plus `history_storage_order_irrelevant`
exhibiting committed effects before return and ordered-prefix preservation. Cancellation and
completion-after-cancel history transitions remain outside the current abstract relation as a
recorded limit. The keyed relation rejects wrong-recipient and reordered-nonoverlap histories where
the timed projection is required; it remains an open native proof target and discharges no native
refinement, ABI mapping or compiler/weak-memory obligation. The capacity-one channel proof slice is
accepted only as an abstract named schedule (`ChannelSliceAccepted channelSliceGoodOps` in
`capacity_one_channel_two_receivers_witness`, with the computed terminal
`channelSliceGoodTerminal`) with the exact two-line waiter-swap mutant rejected by the same
predicate (`channel_slice_swapped_mutant_rejected`) and the live-owner alternative and complete
stop-before-commit trace separately witnessed (`channel_slice_live_owner_terminal_witness`,
`capacity_one_channel_stop_before_commit_complete`); no general mutation-completeness or native
channel refinement claim is made. The fixture's LL1–LL3 and LL5 checks enforce wording, fragment,
link and register consistency only; they do not establish semantic coverage. This repair addresses
issue #236 and issue #241 while preserving the resolved R228 queue, mailbox, effect-guard and
keyed request refinements.

**Post-review repair (issue #241) for the common history and channel slice.** The common history
relation now enforces per-recipient FIFO head removal (`HistoryState.queues`,
`HistoryState.queueOf`/`setQueue`/`appendQueue`; `history_take_requires_fifo_head`,
`history_fifo_take_skipping_head_rejected`), excludes refused sends from concrete
sending/backing and binds takes to committed `(payload, credit, recipient)` occurrences
(`concreteSends`/`concreteTakes`, `HistoryState.creditBindings`,
`history_take_requires_committed_bound_credit`, `history_refused_send_not_backing_rejected`),
binds completion authority across call and event forms, restricts completion transfers to
prior backed creations and at-most-once consumption, and makes close carry the `.closed` result
or a state-justified refusal with cutoff only on successful close. Free effects are limited to
`lockScope`/`allocated`/`callbackInvoked`/`policyDecided`/`none` with matching actor attribution
(`HistoryEffect.freeAllowed`, `HistoryEffect.actorMatches`), sorted event-time prefixes include
committed effects/transfers in the canonical `(time, rank, callId)` order (`TimedEntry`,
`sortTimed`, `canonicalAbstractEvents`, `sortEvents`, `concreteOrderedEntries`;
`ConcreteCall.visibleEntries` emits call entries at rank 0 with completions at rank 1;
`concreteCallIdsOK`), `HistoryOrderedPrefixes` checks `concreteEntriesForPrefix` folds against
the actual `AbstractReplay` state at every canonical prefix, with
`HistoryState.creditBindingInvariant` on the prefix states, and refusals are effect-free and
state/input-justified. The H9a projection strengthening adds accepted-only ownership tuples,
completion-event and accepted call/transfer projections, and `ioLifecycle`
(`history_accepted_projects_domains`,
`history_projection_replay_excludes_refused_sends`,
`history_projection_retains_completions_and_io_lifecycle`); H9b full ordered `DomainReplay`
remains open and is not claimed. Common `HistoryAccepted` remains non-cancellable; full
common-history keyed cancellation is an explicit residual, with `ReadHistoryAccepted` as the
cancellable-read profile. Issue #241 also adds the channel per-entry disposition invariant
`noticeEntriesDisposed`, cleanup-aware `resolveNotice` keeping partially resolved notices
detached, `cancelRetireEntry` (while `cancelWaiter` alone preserves captures), and fresh receive
through `registerFreshConsumer`/`takeFreshPayload`/`FreshAccess` after `commitSendNoParked`
(`channel_slice_mixed_bulk_rejected` rejects the S236 regression and
`channel_slice_mixed_cancel_retire_accepted` accepts the repaired counterpart, preserving the
good, live-owner and stop-before-commit schedules). Capability-law repairs place timer duration
in the due equation, replace tag-only refusal legality with state/target/input/external-failure
justification (`RefusalCauseValid`, `RefusalTarget`, `OutcomeAgrees`), require reachable success
for all 13 non-clock capabilities, bind authoritative handle/token arguments (`tokenOf`), and
  require fresh or reserved accept children (`reservedChildren`, `ChildFreshOrReserved`,
  `reserveChild`). Accept completion atomically claims its child:
  `io_accept_completed_claims_child` requires `ChildFreshOrReserved`, records the child in
  `IoSeamState.claimedChildren` and removes it from `reservedChildren`;
  `io_accept_completed_claimed_child_refused` refuses a second accept reusing a claimed child, and
  `io_register_claimed_child_consumes_claim` installs a handle only for the exact claimed child
  through `IoSeamStep.registerClaimedChild`, while an unrelated registration preserves the claim
  (`io_unrelated_registration_preserves_claimed_child`). Direct registration of a merely reserved
  but unclaimed child is refused (`io_register_reserved_child_refused`,
  `io_reserved_child_direct_register_refused_witness`), and a claim persists until exact
  registration or explicit disposal through `IoSeamStep.childClaimDisposed`
  (`io_dispose_claim_releases_child`, `io_claim_disposal_witness`). The witnesses
  `io_two_distinct_accept_children_witness` accept two distinct children and register both, and
  `io_duplicate_accept_child_rejected_witness` rejects aliasing one child across two accepts.
  The cancellable-read ordered replay `ReadHistoryAccepted` uses `IoSeamStep`
with one ordered replay matching calls, commits, returns and external events exactly once,
storage-independent ordering, both cancel-win and completion-win branches, prefix projection
  agreement and endpoint no residual debt, nine named rejections and storage permutation.
Ownership uses weaker interchangeable-reference backing with residual-credit object agreement and
payload object-lifetime join (`composed_backing_continuous`,
`composed_live_credit_keeps_payload_obj_live`, `composed_interchangeable_backing_witness`), and
the legal teardown replay premise `TeardownQuiescent` plus writer relinquishment and extraction
release on `ComposedStep.teardownFinish` (distinct from the total `teardownFinish` helper);
specific backing-credit identity and storage-generation binding is explicitly not bound
(`composed_specific_credit_identity_not_bound`). No native refinement, Lean/native ABI mapping,
compiler/FFI correspondence, weak-memory proof, linearizability proof or progress/fairness bound
is claimed, and all eight obligations remain undischarged. Related history and follow-ups are
  issues #125, #188, #214, #215, #216 and #241.

**Post-review repair (issue #250).** This post-review repair addresses the review blockers in the
abstract model and contract while the historical issue #235, #236 and #241 paragraphs above remain as
history. Same-generation cancellation retirement requires the recorded cancellation of the same
generation (`channel_cancel_retire_requires_same_generation_cancelled`), so
`channelSliceStaleCancelRetireOps` is rejected (`channel_slice_stale_cancel_retire_rejected`);
old-generation-disposed repark requires the old generation's captured entries resolved or retired
(`channel_repark_requires_old_generation_disposed`); closing fresh-consumer drain admits a fresh
consumer while closing only with a buffered payload (`channel_fresh_register_closing_requires_buffer`); and close
settlement requires an empty buffer (`channel_settle_close_requires_empty_buffer`), with
`channelSliceClosingDrainOps` accepted (`channel_closing_drain_slice_accepted`,
`channel_closing_drain_witness`) and `channelSliceClosingDrainNoTakeOps` rejected
(`channel_closing_drain_without_take_rejected`). Accepted listener child claim and explicit claim
disposal: capability accept completion atomically claims the child in
`IoSeamState.claimedChildren` until exact registration by
`IoSeamStep.registerClaimedChild` or disposal by `IoSeamStep.childClaimDisposed`
(`io_accept_completed_claims_child`, `io_register_claimed_child_consumes_claim`,
`io_dispose_claim_releases_child`); a claimed child cannot be claimed by another accept
(`io_accept_completed_claimed_child_refused`), unrelated registration preserves the claim
(`io_unrelated_registration_preserves_claimed_child`), direct registration of a merely reserved
child is refused (`io_register_reserved_child_refused`), two distinct accept children are
witnessed (`io_two_distinct_accept_children_witness`) and an aliasing duplicate is rejected
(`io_duplicate_accept_child_rejected_witness`). The cancellable read adds raw terminal coverage
from visible terminals only: an unreturned, uncommitted call has no visible time
(`ReadCall.visibleTime?`, `ReadCall.visibleTerminal?`), `.cancelWon` normalizes to `.cancelled`
(`ReadExternalEvent.terminalObservation?`), every raw observation maps to exactly one replay
action and every terminal action has a raw source (`ReadTerminalObservation`,
`ReadTerminalActionCoverage`, `ReadTerminalPrefixUnique`, `read_raw_terminal_coverage`,
`read_terminal_prefix_unique`, `read_terminal_distinct_outcomes`,
`read_terminal_action_has_source`), every prefix has at most one terminal per request, and a
released buffer takes no authority (`read_replay_released_no_authority`). Commit and return fields
reconcile (`ReadCall.commitReturnConsistent`, `ReadCall.visibilityFieldsOK`,
`readCallFieldsOK`, `read_call_commit_return_consistent`), credit/holder snapshot projection
includes `bufferCredit` and `bufferHolder`, refusal validation carries `ReadAttempt` and
`readRefusalValid`/`RefusalCauseValid`, and unused `returnedAt` on an unfinished call is
ignored (`ReadCall.actionNormal`, `read_unused_returnedAt_preserves_observable_replay`,
`read_unfinished_prefix_returnedAt_irrelevant`). `ReadHistoryFullyRetired` binds the canonical
endpoint to the actual ordered replay and `read_fully_retired_history_no_residual_debt` derives no
residual debt, credit or holder for it; `read_replay_order_general` collects the general order
facts. Common history now pairs submit-bound cRead on submit with send-bound cQueue on send
(`HistoryState.requestCredits`, `HistoryStep.submitWithCredit`; positive
`historyCompletionTransferAccepted` with `historyCompletionTransferAcceptedAbstract` carries
`cRead` on the submit, `cQueue` on the send and a drain with `cQueue`) and replays calls and
completions in the canonical `(time, rank, callId)` order through `HistoryCompletionStep`,
`AbstractEvent`, `AbstractReplay`, `canonicalAbstractEvents`/`sortEvents`,
`HistoryOrderedPrefixes` and `concreteEntriesForPrefix` (with
`ConcreteCall.visibleEntries` emitting call entries at rank 0 and
`ConcreteCompletion.visibleEntry`/`AbstractCompletion.visibleEntry` ordering completion entries at
rank 1 over `concreteOrderedEntries`; `AbstractTrace.toReplay`/`AbstractReplay.toTrace` link call
traces and ordered replay); call/completion ordered replay and completion read-credit release once
(`history_completion_read_credit_released_once`, `history_completion_step_releases_bound_read_credit`,
`history_completion_credit_bound_to_submit`), completion transfers are read-only
  consumption of a bound credit (`concreteCompletionTransferOK`,
`history_completion_creation_rejected`, `history_completion_wrong_credit_rejected`; completion
creation and transfer guards), successful
operation fields are constrained (`concreteSuccessfulFieldsOK`,
`history_submit_effect_rejected`, `history_submit_consumed_transfer_rejected`); paired terminal
transfer-free forms (`history_completion_paired_transfer_free`,
`history_paired_transfer_rejected`) carry no transfer; commit-point binding and post-close cutoff
bind linearization and close cutoff exactly
(`ConcreteCall.commitPoint`, `history_commit_point_binds_linearization`,
`history_close_commit_overlap_submit_rejected`), closed-take empty-queue refusal requires an empty
  receiver queue (`history_closed_take_refusal_requires_empty_queue`, `history_closed_take_buffered_rejected`;
  the accepted counterpart is `historyClosedTakeEmptyRefusal` with witness
  `history_closed_take_empty_refusal_witness` and replay `historyClosedTakeEmptyRefusalAbstract`),
  and the
invocation-order FIFO/backing profile restriction is explicit while `HistoryMatches.nonoverlap`
preserves the real-time ordering of nonoverlapping calls. That concrete invocation-order profile
restriction is distinct from both `HistoryMatches.nonoverlap` real-time ordering and the deferred
general overlapping/blocking `DomainReplay` (H9b), which remains unimplemented for shared waiter
generations, notice IDs and prefix `HistoryState` snapshots. `HistoryAccepted` remains
H9a/non-cancellable; H9b full ordered
`DomainReplay` remains open. Ownership requires positive payload references while a residual live
credit exists (`ComposedInv.residual_credit_payload_refs_positive`,
`composed_last_payload_release_with_residual_credit_refused`,
`composed_last_release_residual_credit_refused_witness`,
`composed_residual_credit_refs_witness`), so residual credits are not independent roots and no
numerical refcount correspondence is claimed. No native refinement, Lean/native ABI
mapping, compiler/FFI correspondence, weak-memory proof, linearizability proof or
progress/fairness bound is claimed, and all eight obligations remain undischarged. Related history
and follow-ups are issues #125, #188, #214, #215, #216, #241 and #250.

**Post-review repair (issue #253).** This post-review repair addresses the issue #253 review
blockers in the abstract model and contract while the issue #235, #236, #241 and #250 paragraphs
above remain as history. The common history adopts the immediate-release profile: a credited
submit creates a request credit (`HistoryState.requestCredits`, `HistoryStep.submitWithCredit`),
transfer-free completion `HistoryCompletionStep.completeEmpty`, paired observation `completePaired`
and call-form `HistoryStep.complete` require `HistoryState.noOutstandingRequestCredit` for the key
(with `HistoryState.unreleasedRequestCredits` and concrete checks `concreteRequestCreditCreated`,
`concreteTransferFreeCompletionNoOutstandingCredit`, `concreteCompleteNoOutstandingCredit`), and
`HistoryCompletionStep.completeReadCredit` is the releasing transition consuming the submit-bound
credit; legitimate intermediate pending debt remains legal while a completed key cannot strand a
request credit (`history_transfer_free_completion_no_outstanding_credit`,
`history_completion_no_stranded_request_credit`). The accepted completion fixture releases its
bound credit once (`history_completion_read_credit_released_once`,
`history_completion_transfers_prior_and_unique`), which states that a reported release is
authorized and unique, distinct from `history_credited_settlement_has_release`, which states that
every credited settlement has a release; the omission mutant `historyMissingReadRelease` is
rejected for every abstract execution (`history_missing_read_release_rejected`), repeated for the
credited call form by `historyCreditedCompleteCall`
(`history_credited_complete_call_rejected`). Replay and timed projections share the canonical
`(time, rank, callId)` order: `canonicalAbstractEvents`/`sortEvents`; calls carry rank 0 (both
committed and returned), completions rank 1, equal-time calls order by call ID, and calls precede
completions (`canonicalAbstractEvents_perm`, `canonicalAbstractEvents_ordered`,
`canonicalAbstractEvents_call_id_tie`, `canonicalAbstractEvents_calls_before_completions`);
`HistoryOrderedPrefixes` checks concrete `concreteOrderedEntries`/`concreteEntriesForPrefix` folds
against the actual `AbstractReplay` state at every canonical prefix
(`history_ordered_prefix_transfer_folds`, `history_accepted_transfer_folds_match_replay`); the
reversed call-ID tie is rejected and a legal tie accepted with empty endpoint
(`history_tie_reversed_call_id_rejected`, `history_tie_legal_accepted`,
`history_tie_legal_endpoint_empty`). Authority, backing and linearization use
`ConcreteCall.visibilityTime` (commit when committed, else return); real-time nonoverlap uses
actual return time; `concreteCallTimingOK` enforces `invokedAt ≤ commit` and `commit ≤ returnedAt`
on return, and requires `returned` with `invokedAt ≤ returnedAt` when uncommitted, rejecting
pre-invocation and post-return commits
(`history_commit_before_invocation_rejected`, `history_commit_after_return_rejected`), while
early-commit/late-return and its pending committed prefix are accepted
(`history_early_commit_late_return_accepted`, `history_early_commit_pending_prefix_accepted`);
`concretePendingRecordOK` rejects pending uncommitted/unreturned common outcome records
(`history_pending_uncommitted_close_rejected`, `history_pending_uncommitted_submit_rejected`)
while the read profile keeps its pending invocation-only prefix; `historyEarlyCommitPendingPrefix`
withholds the submit return at 5 while retaining a later take in a longer history, and a literal
time cut before return 5 also omits that later take. Ordinary FIFO receive is not
selective: a `.wouldBlock` take refusal requires `s.queueOf rcv = []`
(`history_refused_take_behind_head_rejected`), preserving empty-take and buffered closed-refusal
controls. `CapabilityLaw.listenerBind_agrees` requires an admitted ordinary bind to exclude
claimed and reserved child IDs (`capability_bind_admitted_excludes_claimed`); child installation
stays the distinct `IoSeamStep.registerClaimedChild` transition
(`io_authorized_child_install_witness`), the claim-consuming mutation `claimConsumingBindSeam` is
rejected (`capability_claimed_child_bind_mutant_rejected`), and
`capability_child_claim_bind_controls` covers refused bind on the claimed child, accepted
unrelated bind preserving the claim, accepted authorized installation consuming the claim and
refused duplicate accept. `IoSeamStep.reserveChild` records a reservation, accept completion
consumes it and claims the child, and `IoSeamStep.disposeChildClaim` requires a claimed child;
there is no direct reservation disposal or abandonment transition, and a reservation left by a
failed or cancelled accept is an explicit profile limit and not a handle or ordinary owner. The
read profile validates submit credit at visibility only (`readCallCreditOK`): an invocation-only
pending submit is accepted with no authority before visibility
(`read_pending_submit_invocation_accepted`, `read_pending_submit_no_authority`). The
`raw external terminal mandatory` rule requires a raw external terminal observation, so call-only
evidence is outside the profile (`read_call_only_terminal_rejected`); separately, same-length
credit-ID substitution is rejected (`read_substituted_credit_id_rejected`,
`readSubstitutedCreditIdHistory`). The smallest proof
slice proves the amended `HistoryState.creditBindingInvariant` — both pending-credit and
non-pending-credit count directions, binding-payload uniqueness, every `requestCredits` entry
carrying a submitted key, completed request credit membership in `consumedCredits`, and unique
credit/owner/key per request entry — and its preservation across transitions, replay and prefixes
(`history_credit_binding_invariant`,
`history_completion_credit_binding_invariant`, `history_replay_credit_binding_invariant`,
`history_accepted_prefix_credit_binding`), the five-state prefix witness
`history_completion_fixture_prefix_states`, and transfer-fold equality with replay
pending/committed projections (`history_accepted_transfer_folds_match_replay`). `Implementation`
now admits `SharedObservation`; the issue #253 gate originally required common `HistoryAccepted`,
applicable `ReadHistoryAccepted` and `ChannelSliceAccepted` supplied-view checks and
`SharedIdentityMatches` carrying `requestIds`, `creditOwners`, `notices` and
`waiterGenerations` (`DomainIdentity`, `implementation_refines_applicable_domains`). Issue #258
extends that gate so it enforces required read/channel views derived from accepted common activity
(`commonRequiresRead`/`commonRequiresChannel`), event agreement (`ReadCommonAgreement` and
`ChannelObservationAccepted`/`ChannelCommonAgreement`, with `ChannelTracePrefix` pure reachability
and `ChannelObservationAccepted` supplying the non-closed guard on its first branch or
`ChannelSliceAccepted` for closed/drained terminal traces), and `SharedIdentityMatches` only as the
metadata-summary check; `obligationSpecs_share_history_relation` keeps the same parameterization,
and the issue #260 repair below adds the recorded time cut `channelCut` with
`channelCutBoundaryOK`, the visible-through initial segment, buffered payload and pending credit
agreement for closing traces, the terminal exact ordered occurrence sequence and settled twin
rejection, and two-sided total read coverage over credited visible submits and completion
settlement identities. H9b full ordered `DomainReplay`, common-history keyed cancellation,
invocation-order concrete FIFO/backing, specific backing-credit identity/storage generation,
numerical refcount correspondence and native refinement/ABI/compiler/weak-memory/linearizability/
progress remain deferred, and all eight obligations remain undischarged. Related issues are #125,
#188, #214, #215, #216, #241, #250, #253, #258 and #260.

1. `objectOwnership` (`nativeCore`) — a native implementation refines the ownership/mark/refcount/
   destroy and finalizer residual-release protocol, including borrowed/owned handoff and
   empty-foreach shells; its proposition is the reachability invariants of object ownership and
   composed ownership.
2. `atomicPublication` (`nativeCore`) — release/acquire publication, mark-before-release,
   acquire-before-read and slot-reuse/tombstone/close ordering refine the slot state machine under
   the stated C11 assumptions; its proposition is the slot reachability invariant and the arm
   projection precondition.
3. `waiterProtocol` (`nativeCore`) — waiter phases, state-and-lock park/unpark, targeted/fallback
   wake routing, arm-bit coalescing and the no-lost-wake invariant hold across threads; its
   proposition is the wake-protocol and wake reachability invariants.
4. `boundedPrimitives` (`nativeCore`) — bounded queue/channel, mutex and semaphore capacity/permit/
   holder accounting and blocking/non-blocking outcomes refine the bounded primitive contracts; its
   proposition is the queue, semaphore and matched-mutex reachability invariants.
5. `closeDrainVocabulary` (`leanWrapper`) — close ordering, drain settlement, sticky/recoverable
   refusal classes and uniform outcomes agree across primitives and the Lean-facing results; its
   proposition is the mailbox invariant, close-phase monotonicity on every edge and closed
   resource-generation offer/take refusal.
6. `callbackBoundary` (`nativeCore`) — callbacks run only on permitted boundaries; no Lean
   allocation, drop, apply or wake resolution occurs under a native lock; fast paths take no lock
   and allocate not; its proposition is the threading reachability invariant and the absence of
   allocate, finalizing-drop and wake-resolution transitions while the native lock is held.
   Allocation, lock-scope and callback-invocation evidence is modeled as actor-attributed call
   effects projected from the same accepted execution, abstract-only.
7. `ioCapabilitySeam` (`backendAdapter`) — a concrete backend (including the libuv adapter or a
   future epoll/io_uring/kqueue backend) refines the abstract capability seam, cancellation/close
   ordering, timers/clock, cross-thread wake and stream/listener operations; its proposition is the
   identity-keyed seam and handle reachability invariants.
8. `leanPolicyBoundary` (`leanModel`) — scheduler policy, cancellation claims, typed outcomes,
   route selection and lifecycle remain in Lean; no native layer takes over policy decisions; its
   proposition is `PolicyBoundaryReachable → PolicyBoundaryInv` (every policy decision is taken in
   Lean and accounted for, with `policyBoundaryTakeoverMutant` as the breaking control); policy
   decision evidence is modeled as actor-attributed call effects projected from the same accepted
   execution, abstract-only.

No weak-memory proof, refinement proof, linearizability proof, or formal C semantics proof is
claimed here. Those obligations remain open; this contract supplies the interface and the
checkable abstract protocol model they target. In particular, native refinement of the C state
machines, the Lean/native ABI and compiler/FFI correspondence, weak-memory ordering and the
capacity-one channel slice's translation to native code are explicitly undischarged; the accepted
capacity-one slice is an abstract model acceptance only. Progress premises apply only to liveness
claims and never to safety. Related design history and follow-ups are in `docs/primitive-theory.md` (native
sync core, lane-handoff cores), `docs/proof-strategy.md` §2 and §4 (TCB and P8 refinement), and
issues #125, #188, #214, #215, #216, #241, #250, #253, #258, #260, #264, #265 and #266. The linked-doc updates
are additive: [`docs/interface.md`](../interface.md), [`docs/primitive-theory.md`](../primitive-theory.md),
[`docs/proof-strategy.md`](../proof-strategy.md), and [`docs/decisions.md`](../decisions.md) D38.

**Concrete channel model (issue #264).** The pure Lean model now includes a concrete state machine
for the `sync_core` channel family in `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` (`CNodeState`, `NodeId`,
`CListKind`, `CWaitDesc`, `CNode`, `CWaiterList`, `CChanWakeKind`, `CChanState`, `CChanInv`),
covering creation (`cChanNew`, `cChanInitial1`), ring send and take (`cChanTrySend`,
`cChanTryRecv`), park/attach/cancel (`cChanParkSend`, `cChanParkRecv`, `cChanAttach`,
`cChanCancel`), wake finishing (`cChanFinishWake`), close, destroy and node destruction
(`cChanClose`, `cChanDestroy`, `cChanNodeDestroy`) with detached wake-chain construction; the
ghost observation state `CChanGhost` is projected to the accepted `ChannelState` through
`cChanProject` (`cChanProject_inv`, `cChan_initial_project`), and `CChanObservationAgrees` records
the abstract-operation correspondence. The model assumes single-mutex serialization: each
operation is an atomic critical-section transition with no interleaved ready-check/park slow path,
a documented modeling premise rather than an axiom, and no linearizability or weak-memory claim.
The capacity-one slice (`cChanCapacityOne`) proves step refinement `cChan_step_refines`, quiescent
destroy projection stutter `cChanDestroy_quiescent_refines` and no-destroy reachability refinement
`cChan_reachNoDestroy_refines`; reachable states satisfy `CChanInv` (`cChanReachable_inv`),
send/take ownership and credit conservation (`cChanTrySend_ownership`, `cChanTryRecv_ownership`),
descriptor storage/drop and cancel return (`cChanAttach_stores_only_preparing`,
`cChanCancel_returns_or_marks`), park shell reference and detach release
(`cChanPark_shell_reference`, `cChanDetachFinish_releases_once`), buffered close preservation
(`cChanClose_preserves_buffered`), idempotent teardown (`cChanDestroy_idempotent_drains_once`)
and node-destroy preservation (`cChanNodeDestroy_preserves`, matching `np_sync_node_destroy`
without sweeping unlinked nodes). Positive reachable witnesses (`cChanGoodTerminal_reachable`,
`cChanMutantBaseStates_reachable`) and six mutants rejected by the same `CChanInv`/
`CChanModelWellFormed` predicate (`cChanMutants_rejected`: wrong waiter wake, lost close,
overwrite, premature credit release, double shell release and store after preparing) are
kernel-checked and compiled in the LL4 checker, which also asserts the computed concrete-channel
behavior record. Limits: the ghost state is the observation state projected by `cChanProject`, not
native `ChanCore` storage; `CChanStep .destroy` requires an empty wake chain and destroy is outside
the accepted abstract transition vocabulary; `cChanDestroy` drains only sender/receiver list nodes
while unlinked preparing/cancelled/terminal nodes remain owned by cancel/node-destroy/finalizer
lifecycle; owner-route stopping, per-entry strict cleanup and ownerless/live wake-hint resolution
stay outside native `ChanCore`; non-quiescent destroy does not reset the ghost state and is not a
refinement step. The issue #265 test-only C trace driver and temporary Lean differential harness
([`tests/sync-core-channel-trace-contract.md`](../../tests/sync-core-channel-trace-contract.md))
now supply empirical C-to-concrete-model conformance evidence on bounded scripted and
deterministic generated traces under the documented single-threaded, serialized `pthread_mutex_t`
and pinned Lean C ABI assumptions on Linux x86_64 (no other-platform/ABI claim), with scalar Lean
Nat payloads and waiter descriptors and a `-DNATIVE_SYNC_TEST` probe-only build; wake batches are
normalized as a sorted multiset, park
result `1` collapses the observable refusal and model ghost/shell fields are excluded. That
evidence is empirical trace conformance only: the issue #265 channel trace evidence is
channel-scoped and is not semaphore or mutex model coverage, while the issue #266 concrete
semaphore/mutex/waiter model and SWT trace evidence are separate; that evidence is not a C-source
proof, not a refinement, not a weak-memory proof, not a linearizability or progress/fairness proof
and not a concurrent-schedule proof; there remains no C-source proof, no native refinement,
Lean/native ABI or compiler/FFI correspondence, no weak-memory or linearizability proof and no
discharge of the eight obligations, whose `obligationDischarged` markers remain false; all eight
obligations remain undischarged.

**Issue #266 concrete semaphore, mutex and waiter model.** The pure Lean concrete model now also
covers the `sync_core` semaphore, one-permit mutex and waiter-node family (`CSemState`, `CSemInv`,
`CSemStep`, `CSemReachable`, `cSemProject`): a full-width permit count with base-2^32 cold-limb
representation (`cSemPermitRepr`, `cSemPermitRepr_roundtrip`, `cSemFullWidth_carry_borrow_witness`),
a `.waiters` list and node lifecycle with invariant, live-state projection to `SemState`
(`cSem_initial_project`, `cSemProject_inv`, `cSem_step_refines`, `cSem_reachable_refines`), a
one-permit mutex slice (`cSemMutexSlice`) with net-count bound and matched/unmatched-release
witnesses (`cSemMutex_net_count_bound`, `cSemMutex_matched_witness`,
`cSemMutex_unmatched_release_witness`, `cSemMutex_unmatched_release_two_acquires_witness`), and
reachable witnesses with nine mutation controls rejected by the same
`CSemInv`/`CSemModelWellFormed` predicate (`cSemGoodStates_reachable_and_inv`,
`cSemGoodState_shapes`, `cSemMutants_rejected`) under the explicit single-mutex serialization
premise. The native one-permit mutex has no owner check or matched-right exclusion and no
projection to abstract `MutexState` is claimed. The LL4 checker compiles the declarations and
examples, audits the added public and private theorem axiom dependencies against the allowed
built-in set with no `sorry` or custom axiom, and asserts a computed concrete-semaphore behavior
record. The issue #266 test-only C trace driver and temporary Lean differential harness
([`tests/sync-core-semaphore-waiter-trace-contract.md`](../../tests/sync-core-semaphore-waiter-trace-contract.md),
SWT1–SWT6) add empirical C-to-concrete-model conformance evidence only on bounded scripted and
deterministic generated traces under single-threaded, serialized `pthread_mutex_t` and pinned Lean
C ABI assumptions on Linux x86_64 (scalar Lean Nat waiter descriptors, `-DNATIVE_SYNC_TEST`
probe-only build). It is not a C-source proof, not a refinement, not a weak-memory proof, not a
global ABI or compiler/FFI correspondence claim, and not a linearizability, progress or fairness
proof; both the model and trace evidence discharge no obligation, and all eight obligations remain
undischarged.

**Concrete pinned-cell model (issue #270).** The pure Lean concrete model in
[`LeanIn/Model/PinnedCellCore.lean`](../../LeanIn/Model/PinnedCellCore.lean) covers the private
pinned cell's owner-only FIFO, foreign inbound FIFO guarded by the submission mutex, owner-only
foreign backlog, readiness word, counters, admission/tombstone flags and ghost ownership ledgers
(`State`, `View`, `spec`, `Step`, `apply`, `Trace`, `Inv`), with kernel-checked invariant
preservation, view refinement, ownership and lifecycle theorems, three reachable witnesses and
seven mutation controls under an explicit single-threaded serialized operation premise. The
standalone design page is [18 — Pinned-cell concrete refinement](18-pinned-cell-refinement.md), and
the issue #270 test-only C trace driver and temporary Lean differential harness in
[`tests/pinned-cell-core-refinement-contract.md`](../../tests/pinned-cell-core-refinement-contract.md)
(PCC1–PCC7 plus the `new surface` base observation) supply empirical C-to-concrete-model trace
conformance evidence only on bounded scripted, exhaustive and seeded schedules under
single-threaded serialized `uv_mutex_t` and pinned Lean C ABI assumptions on Linux x86_64 (no
other-platform/ABI claim), with a `-DPINNED_CELL_TEST` probe-only build and counted external
payloads. That evidence is not a C-source proof, not a refinement, not a weak-memory proof, not a
linearizability or progress/fairness proof, not a concurrent-schedule proof and not a Lean/native
ABI or compiler/FFI proof; it discharges none of the eight obligations, whose
`obligationDischarged` markers remain false, and all eight obligations remain undischarged.

**Concrete SPSC model (issue #268).** The standalone pure-Lean concrete model in
[`LeanIn/Model/LaneHandoffSpsc.lean`](../../LeanIn/Model/LaneHandoffSpsc.lean) covers the
lane-handoff SPSC ring's fields and 13 exported operations (`SpscState`, `SpscInv`, `SpscReach`,
`spscNew`, `spscAttachProducer`, `spscAttachConsumer`, `spscOffer`, `spscCut`/`spscClose`/`spscCancel`,
`spscTake`, `spscArm`, `spscDrainWake`, `spscReleaseShell`), with kernel-checked invariant
preservation, ownership precedence, arm/doorbell, cut/drain, attach and quiescent-release
obligations, eight reachable witnesses and five mutation controls under explicit single-threaded
operation-order and ordered-atomic assumptions. It has no import edge to
[`leanin-core/LeanInCore/Model/RuntimeContract.lean`](../../leanin-core/LeanInCore/Model/RuntimeContract.lean) and claims no projection
or refinement relation to the abstract `SpscArmState`/`RingState` protocol models. The standalone
design page is [17 — Lane-handoff SPSC concrete refinement](17-spsc-refinement.md), and the issue
#268 test-only C trace driver and temporary Lean differential harness in
[`tests/spsc-core-refinement-contract.md`](../../tests/spsc-core-refinement-contract.md)
(SPR1–SPR6 plus the `new surface` base observation) supply empirical C-to-concrete-model trace
conformance evidence only on bounded scripted and deterministic exhaustive/seeded schedules under
single-threaded ordered-atomic and pinned Lean C ABI assumptions on Linux x86_64, with scalar Lean
Nat payload ids and `-DNATIVE_SYNC_TEST` probes. That evidence is not a C-source proof, not a
refinement, not a weak-memory proof, not a linearizability or progress/fairness proof, not a
concurrent-schedule proof and not a Lean/native ABI or compiler/FFI proof; it discharges none of the
eight obligations, whose `obligationDischarged` markers remain false, and all eight obligations
remain undischarged.

**Formal-impact coverage map (issue #274).** The checked formal-impact coverage map in
[`tests/formal-impact-contract.md`](../../tests/formal-impact-contract.md) links the
native-seam/runtime subsystems and operations in scope — raw registry/withdraw, wake/waiter,
owner-stop/close/drain, object ownership/refcounting, handoff, and loop/FFI — to the eight
refinement obligations (`ObligationId`), the model declarations in this contract's model, and the
behavior contracts under tests/. A change touching a mapped source surface records one
disposition: `semantics preserved + matching controls`, `model updated`, or `new seam operation`.
`tests/formal-impact-contract.sh` checks the map, model and contract links, rejects an
unregistered native operation or primitive found in the seam sources, and rejects a touched
surface without a valid disposition, with affirmative and negative controls in the same check
invocation. The caller-driven command `tests/formal-impact-contract.sh dispose --changed <repository-relative path>` checks the dispositions of changed paths. The map and disposition are inventory/check only: they do not prove the implementation, do not discharge any obligation, do not change runtime behavior, add no public API route, and do not replace the model build, axiom audit or behavior contracts.

## 10. Non-goals and boundary

- **No Sealean/zigolean implementation** (or other cleanroom native runtime code) is part of this
  item; this contract is its prerequisite.
- **No scheduler or cancellation policy moved out of Lean.** Scheduler policy, cancellation
  claims and cleanup, typed outcomes, route selection and lifecycle stay in Lean; the contract
  records only the lower-layer seams.
- **No libuv replacement and no libuv types in the backend seam.** Libuv is one adapter of the
  backend-neutral capability seam, not part of the contract. Epoll/io_uring/kqueue backends remain
  future options.
- **No runtime implementation edits in the D38 model work** beyond the pure models `leanin-core/LeanInCore/Model/RuntimeContract.lean`
  and `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`; at D38 no changes were made to `c/`,
  `LeanIn/Runtime`, `LeanIn/Sched`, `LeanIn/Task`, `LeanIn/Net` or benchmarks; the later issue #264, #265 and #266
  formal/conformance work changes only its named test and documentation paths (including `tests/lower-layer-contract.*`
  and the trace conformance contracts), not runtime implementation code. The later package split and
  native-seam migration recorded in D40 (`leanin-core/c/sync_core.c`, `leanin-core/LeanInCore/Native/SyncCore.lean`, `leanin-core/LeanInCore/Sync/Ops.lean`) is separate from this model-only design contract and preserves the public `LeanIn.Task.Sync` API and runtime behavior.
- **No new Lean axioms** beyond Lean built-ins (`propext`, `Classical.choice`, `Quot.sound`); no
  `sorry`, no `@[extern]`, no FFI/IO side effects, and no weak-memory or refinement proof of the C
  implementation is claimed. The pure models prove abstract protocol invariants,
  concrete-to-abstract projection refinement steps (capacity-one channel and live
  semaphore/mutex) under the stated single-mutex serialization premise, positive reachable
  witnesses and breaking controls only.
- **No obligation discharge or semantic evidence from enumeration.** No obligation is marked
  discharged; `no_obligation_discharged` remains false, `obligationRegister_complete` enumerates
  declared constructors only, and progress/fairness premises apply only to liveness claims, never
  safety.
- **No public API route, README/CLI help, or performance claim** is added or changed by this
  design contract.
- **No native refinement, ABI, compiler or weak-memory discharge.** The implementation/history
  relation and its domain projections are falsifiable abstract definitions over the same accepted
  execution, not a native refinement; no `c/` implementation, Lean wrapper or ABI mapping is
  claimed refined, and no compiler/FFI, memory-order or linearizability proof is claimed. The
  capacity-one channel proof-slice acceptance is abstract only and limited to the named schedules
  and mutants; the pure `referenceSeam` instance and linked paths are abstract Lean witnesses, not
  a platform adapter or scheduling guarantee; a closed-handle pending-request fixture is rejected
  by the proved invariant and the positive fixture uses `closing`. Fixture wording checks LL1–LL3
  and LL5 enforce literal, fragment, link and register consistency only and cannot establish
  semantic coverage. Focused model checks and axiom audits do not replace native tests, weak-memory
  analysis or whole-FFI boundary proofs.
- **Explicit residuals after issue #241.** Specific backing-credit identity and storage-generation
  binding are not claimed (backing is interchangeable-reference backed with object-lifetime join);
  residual live credits are not independent roots (`ComposedInv.residual_credit_payload_refs_positive`,
  last payload release refused while residual live credits exist) but no numerical reference-count
  correspondence is claimed; the common `HistoryAccepted` relation remains non-cancellable and full
  common-history keyed cancellation is open, with `ReadHistoryAccepted` as the one-request
  cancellable-read profile; the common concrete FIFO/backing checks use invocation order as an
  explicit profile restriction while `HistoryMatches.nonoverlap` preserves real-time order for
  nonoverlapping calls, distinct from the deferred general overlapping/blocking `DomainReplay`
  (H9b); the common ordered call/completion replay at commit/return boundaries is
  present; H9b full ordered `DomainReplay` remains not implemented for shared waiter generations,
  notice IDs and prefix `HistoryState` snapshots, and H9a projection strengthening is not full
  ordered domain replay; no linearizability,
  progress/fairness bound, exhaustive mutation/schedule coverage, native refinement, Lean/native
  ABI mapping, compiler/FFI correspondence or weak-memory proof is claimed, and all eight
  obligations remain undischarged. Issue #250 adds same-generation cancellation retirement
  (`channel_cancel_retire_requires_same_generation_cancelled`), old-generation-disposed repark
  (`channel_repark_requires_old_generation_disposed`), closing fresh-consumer drain
  (`channel_fresh_register_closing_requires_buffer`, `channelSliceClosingDrainOps`) with settle
  requiring an empty buffer (`channel_settle_close_requires_empty_buffer`), accepted listener
  child claim and explicit claim disposal (`IoSeamState.claimedChildren`,
  `io_accept_completed_claims_child`), raw read-terminal coverage/source, credit/holder snapshot
  projection and canonical endpoint (`ReadTerminalObservation`, `read_raw_terminal_coverage`,
  `ReadAttempt`, `readRefusalValid`), completion read-credit release and call/completion ordered
  replay (`HistoryCompletionStep`, `AbstractReplay`, `ConcreteCall.commitPoint`,
  `history_commit_point_binds_linearization`, `history_completion_read_credit_released_once`),
  commit-point binding and post-close cutoff, closed-take empty-queue refusal, and the
  invocation-order FIFO profile restriction, and leaves every listed residual open with no
  numerical refcount correspondence claimed.

- **The formal-impact map neither proves nor discharges.** The coverage map and disposition
  checker in [`tests/formal-impact-contract.md`](../../tests/formal-impact-contract.md) are
  structural checks over existing obligations and contracts: they add no native refinement, ABI,
  compiler/FFI or weak-memory proof, mark no obligation discharged, add no runtime behavior or
  public route, and do not replace the model build or axiom audit. The disposition check is
  caller-driven over changed paths and adds no hook or CI configuration; the command
  `tests/formal-impact-contract.sh dispose --changed <repository-relative path>` checks changed
  paths. Issue #274 records the map and disposition, and all eight obligations remain
  undischarged.
- **Explicit profile restrictions after issue #253.** The immediate-release profile requires
  `HistoryState.noOutstandingRequestCredit` for transfer-free completion `completeEmpty`,
  `completePaired` and call-form `HistoryStep.complete`, with `HistoryCompletionStep.completeReadCredit`
  as the releasing transition and `history_credited_settlement_has_release` proving every credited
  settlement has a release, distinct from an authorized unique reported release; the common order is the canonical `(time, rank, callId)`
  order (`canonicalAbstractEvents`, `sortEvents`; calls rank 0 for committed and returned calls,
  completions rank 1, equal-time calls by call ID and calls before completions) with
  `HistoryOrderedPrefixes` state witnesses and `concreteEntriesForPrefix` transfer-fold equality
  (`history_accepted_transfer_folds_match_replay`, `history_completion_fixture_prefix_states`);
  authority and backing use `ConcreteCall.visibilityTime` while real-time nonoverlap uses actual
  return time and `concreteCallTimingOK` requires `invokedAt ≤ commit ≤ returnedAt` on return;
  pending uncommitted/unreturned common outcome records are rejected by `concretePendingRecordOK`
  while a pending committed prefix remains legal; ordinary FIFO receive is not selective, so a
  `.wouldBlock` take refusal requires an empty queue (`history_refused_take_behind_head_rejected`);
  `CapabilityLaw.listenerBind_agrees` excludes claimed and reserved child IDs and child
  installation stays `IoSeamStep.registerClaimedChild`, while no reservation abandonment
  transition exists and a reservation left by a failed or cancelled accept is an explicit limit,
  not a handle or ordinary owner; the read profile validates submit credit at visibility only
  (`readCallCreditOK`, pending invocation-only submit accepted with no authority before visibility)
  under a `raw external terminal mandatory` rule that requires a raw external terminal observation
  and places call-only evidence outside the profile (`read_call_only_terminal_rejected`);
  separately, same-length credit-ID substitution is rejected (`read_substituted_credit_id_rejected`);
  the
  `SharedObservation` gate (extended by issue #258 and repaired by issue #260) enforces required
  read/channel views derived from accepted common activity
  (`commonRequiresRead`/`commonRequiresChannel`), event agreement (`ReadCommonAgreement` and
  `ChannelObservationAccepted`/`ChannelCommonAgreement` on the same observation, with recorded
  `channelCut` boundary, visible-through initial segment, terminal exact ordered occurrence
  sequence and two-sided total read coverage), and `SharedIdentityMatches` only as the
  metadata-summary check
  (`implementation_refines_applicable_domains`) without claiming full H9b ordered `DomainReplay`.
  H9b full ordered `DomainReplay` for shared waiter generations, notice IDs and prefix `HistoryState`
  snapshots, common-history keyed cancellation, invocation-order concrete FIFO/backing, specific
  backing-credit identity/storage generation, numerical refcount correspondence and native
  refinement/ABI/compiler/weak-memory/linearizability/progress remain deferred, and all eight
  obligations remain undischarged. Issue #253 keeps every listed residual open.

The model's `#print axioms` audit and the contract fixture check these claims at the model/test
boundary; the design text makes no promise that the existing C state machines are refined or
proved. Issue #253 is recorded alongside issues #125, #188, #214, #215, #216, #241 and #250.

**Post-review repair (issue #258).** The issue #258 repair addresses the remaining
acceptance-boundary findings while the issue #235, #236, #241, #250 and #253 paragraphs above
remain as history (with the shared-gate statement in the issue #253 paragraph superseded as
described there). Blocker A makes every successful send use a fresh payload occurrence:
`TransferConsumptionUnique` requires at most one credit consumption, take and payload commit per
ID across call and completion transfers (`concreteConsumptionUnique`, `concreteCommittedPayloads`),
so `historyRepeatedPayloadAfterDrain` is rejected for every abstract execution
(`history_repeated_payload_after_drain_rejected`) and a fresh `B` occurrence followed by its drain
is accepted (`historyFreshPayloadAfterDrain`, `history_fresh_payload_after_drain_accepted`,
`history_accepted_payload_occurrence_unique`); same-object reuse remains possible through a fresh
occurrence. Blocker B pins keyed settlement authority to visibility: `ConcreteCall.keyAuthority`
fixes submit/complete/close calls to `ConcreteCall.visibilityTime` (or the explicit commit time
when committed), `concreteSettlementAuthorityOK` requires a prior visible successful submit in
canonical `(time, rank, callId)` order for call-only, event-only and paired completions, and
`HistoryOrderedPrefixes` adds `foldKeyActions` correspondence for submitted keys, completed keys
and closed admission at every canonical prefix (`historyStep_key_fold`,
`historyCompletionStep_key_fold`, `abstractReplay_key_projection`, `concreteKeyEntriesForPrefix`).
Call-only, event-only and paired settlement at 3 under a submit returning at 5 with no early
commit are rejected (`history_settlement_call_no_commit_rejected`,
`history_settlement_event_no_commit_rejected`, `history_settlement_paired_no_commit_rejected`),
the explicit commit at 1 remains positive (`historySettlementCallEarlyCommit`,
`history_settlement_call_early_commit_accepted` and event/paired counterparts), the call-form
reversed tied settlement is rejected (`historyTiedReversedSettlement`,
`history_tied_reversed_settlement_rejected`), the paired reversed-ID tie is rejected
(`historyTiedReversedSettlementPaired`, `history_tied_reversed_settlement_paired_rejected`), the
completion-event fixture `historyTiedReversedSettlementEvent` rejects a mismatched completion-event
call ID (event call ID 0 against submit call ID 1) rather than a reversed tie
(`history_tied_reversed_settlement_event_rejected`), and the legal tie is accepted
(`history_tied_legal_settlement_accepted`). Blocker C replaces supplied-view validation
with joined agreement from one observation: `SharedObservation` carries the recorded visibility-time
cut `channelCut : Option Nat` and `SharedIdentityMatches` keeps its shape, documented only as the
metadata summary, while `SharedDomainsAgree` requires views demanded by
`commonRequiresRead`/`commonRequiresChannel`; a present channel view requires
`channelCut := some cut` with `channelCutBoundaryOK` (no call straddles the cut), and
`ChannelCommonAgreement` compares the projection with the exact visible-through initial segment at
that recorded cut (including buffered payload and pending credit agreement when closing) and, for
closed terminal traces, the exact ordered occurrence sequence plus `ChannelSliceAccepted`;
`ReadCommonAgreement` matches credited visible submits (`readSubmitOccurrences`: visible time plus
exactly one created credit) on call ID, `RequestId`, credit, holder, actor and times under
two-sided total read coverage (`readSubmitCoverageB`, `readCompletionCoverageB`) with completion
settlement identity `(key, completedAt, result)` and full `RequestKey` binding checked separately
by `readFullKeyBindingOK`; `ChannelTracePrefix` is pure reachability from `channelInitial` with no
phase guard while `ChannelObservationAccepted` supplies the non-closed guard on its first branch
or closed/drained terminal traces via `ChannelSliceAccepted`. The joined read uses common
completion at release 9 with logical read terminal at 8 and storage debt until release 9, with cut
agreement at 1, 2, 8 and 9 (`read_joined_cut_1`, `read_joined_cut_2`, `read_joined_cut_8`,
`read_joined_cut_9`), and `sharedReadJoinedGood`/`readJoinedImpl` (`read_joined_impl_refines`) and
`sharedChannelJoinedGood`/`channelJoinedImpl` (`channel_joined_impl_refines`) plus the ongoing
channel prefix implementation (`sharedChannelJoinedOpenGood`, `channelJoinedOpenImpl`,
`channel_joined_open_impl_refines`) refine. Missing required views, present-empty or
present-unrelated pairings, early common release, uncredited common/read submit activity, one-sided
owner or credit renaming, splice combinations, wrong channel credit and substituted consumer or
generation are rejected for every recomputed `shared` summary
(`read_joined_missing_read_not_refines`, `channel_joined_missing_channel_not_refines`,
`read_joined_early_completion_not_refines`, `read_joined_owner_renamed_not_refines`,
`read_joined_credit_renamed_not_refines`, `shared_splice_bad_not_refines`,
`channel_joined_wrong_credit_not_refines`, `channel_joined_consumer_substituted_not_refines`,
`channel_joined_generation_substituted_not_refines`,
`channel_joined_present_empty_cuts_not_refines`,
`channel_joined_present_empty_no_cut_not_refines`,
`channel_joined_present_unrelated_not_refines`, `read_joined_present_empty_not_refines`,
`read_joined_present_unrelated_not_refines`, `read_uncredited_call_invocation_not_refines`,
`read_uncredited_event_invocation_not_refines`,
`read_uncredited_paired_invocation_not_refines`), while storage permutation and globally
consistent renaming remain accepted (`read_joined_permuted_impl_refines`,
`read_renamed_impl_refines`). `implementation_relation_falsifiable` has four conjuncts with
distinct read and channel witnesses: the first has a present read view and no channel view
(`readJoinedImpl`/`sharedReadJoinedGood`), the second has a present channel view and no read view
(`channelJoinedImpl`/`sharedChannelJoinedGood`), the third is a failed singleton for every
`DomainIdentity` summary (`sharedSpliceBad`) and the fourth is the rejected common history
(`historyWrongRecipient`). The contract
fixture's LL4 checker record and axiom audit cover the new definitions and witnesses, with only
`propext`, `Classical.choice` and `Quot.sound` allowed and no `sorryAx`;
`historyEarlyCommitPendingPrefix` withholds the submit return at 5 while retaining a later take,
and a literal time cut before return 5 also omits that later take. The invocation-order concrete
FIFO/backing restriction remains a separate profile restriction from `HistoryMatches.nonoverlap`
real-time ordering and from the deferred general overlapping/blocking H9b `DomainReplay`; H9b full
ordered `DomainReplay`, common-history keyed cancellation, specific backing-credit
identity/storage generation, numerical refcount correspondence and native
refinement/ABI/compiler/weak-memory/linearizability/progress remain deferred, and all eight
obligations remain undischarged.

**Post-review repair (issue #260).** The issue #260 repair addresses the remaining
acceptance-boundary findings in the channel correspondence, read coverage, reversed-event label and
falsifiability witnesses while the issue #235, #236, #241, #250, #253 and #258 paragraphs above
remain as history (with the channel and read coverage statements in the issue #258 paragraph
repaired as described here). A present channel view records `channelCut : Option Nat` as a common
visibility-time boundary: `channelCutBoundaryOK` requires every common channel call to be visible
at or before the recorded cut or invoked strictly after it, so no call straddles the cut, and a
present view without `channelCut := some cut` is rejected (`sharedChannelPresentEmptyNoCut`,
`channel_present_empty_no_cut_activity_false`, `channel_joined_present_empty_no_cut_not_refines`).
An ongoing non-closed `ChannelCommonAgreement` requires the projection occurrence sequence to
equal exactly the common channel occurrences visible through the recorded cut
(`commonChannelOccurrencesVisibleThrough`) — the visible-through initial segment — and a closing
trace to match buffered payload and pending credits derived from that prefix
(`channelOccurrencePendingPayloads`, `channelOccurrencePendingCredits`,
`ChannelState.bufferedOccurrencesAgree`; `channel_closing_drain_prefix_buffer_matches`,
`channelSliceClosingDrainPrefixOps` at cut 3 followed by `channelSliceClosingDrainOps` at cut 5).
A present empty view (`some []`) is rejected for every cut against the endpoint and wrong-credit
histories (`channel_empty_endpoint_core_false_all_cuts`,
`channel_empty_wrong_credit_core_false_all_cuts`, `channel_joined_present_empty_cuts_not_refines`,
`channel_joined_present_empty_wrong_credit_not_refines`), close-alone is rejected for every cut
(`channel_close_only_against_endpoint_core_false`), and an unrelated view is rejected
(`channel_joined_present_unrelated_not_refines`), while a genuine pre-send fixture whose first
channel call is invoked at 2 accepts an empty view at cut 0 (`channelPreSendCommonHistory`,
`sharedChannelPreSendEmpty`, `channel_pre_send_common_accepted`,
`channel_pre_send_empty_cut_zero_accepted`, `channel_pre_send_empty_shared_domains`). A
closed/drained terminal trace requires exact equality of the unified ordered occurrence sequence
(`commonChannelOccurrences h = channelProjectionOccurrences p`), a valid cut covering all
occurrences (`commonChannelOccurrencesVisibleThrough h cut = commonChannelOccurrences h`), and
`ChannelSliceAccepted` with empty residuals; `.settleClose` leaves projection occurrences unchanged
(`channelProjection_settleClose_occurrences`), so any successful terminal join implies the same
ordered comparison immediately before settlement (`channel_terminal_join_implies_pre_settlement_order`),
the settled twin `channelSliceCrossKindReorderedSettledOps`
(`channelSliceCrossKindReorderedOps ++ [.settleClose]`) is observation-accepted but rejected for
every cut and every recomputed `DomainIdentity`
(`channel_cross_kind_reordered_settled_observation_accepted`,
`channel_cross_kind_reordered_settled_core_false`,
`channel_cross_kind_reordered_settled_not_refines`), and storage permutation preserves the
canonical order and the accepted cuts (`channelJoinedCommonEndpointPermuted`,
`channel_endpoint_permuted_occurrences_eq`, `channel_endpoint_permuted_accepts_cuts`).
`ChannelTracePrefix` is pure reachability from `channelInitial` with no phase guard;
`ChannelObservationAccepted` supplies the non-closed guard on its first branch (`∃ s, ChannelTrace
channelInitial ops s ∧ s.phase ≠ .closed`) and delegates closed/drained terminal traces to
`ChannelSliceAccepted`; a closing trace with buffered work is ongoing, and an attempted illegal
settlement has no legal trace prefix (distinct from a legal closing trace that has not settled;
`channel_closing_drain_no_take_not_observation_accepted`). Read submit matching is over credited
visible submits (`readSubmitOccurrences`: visible time plus exactly one created credit) matching
call ID, `RequestId`, credit, holder, actor and visible/commit/return times, with full `RequestKey`
event binding checked separately by `readFullKeyBindingOK`; total read coverage is two-sided
(`readSubmitCoverageB`, `readCompletionCoverageB`, `read_common_coverage_exact_once`): every
successful common submit is represented exactly once by `readSubmitOccurrences`, every successful
read submit call including uncredited or invisible read-side submits is represented exactly once
by `readSubmitOccurrences` (`commonSuccessfulSubmitCoverages`, `readSuccessfulSubmitKeys`,
`readSubmitCoverages`), and every common completion settlement is represented exactly once by read
release evidence, with call-form and event-form paired evidence counted as one `(key, completedAt,
result)` completion settlement identity (`CompletionSettlementKey`, `commonCompletionSettlements`,
`readCompletionSettlements`, `common_completion_paired_one_settlement`); completion-event call-ID
authority remains on `concreteCompletionAuthority` because `expectedCommonCompletions` uses the
matched submit call ID while call-form/paired completion evidence carries the completion call ID.
Uncredited common call/event/paired early-commit fixtures and unrelated accepted read
views are rejected for every recomputed `DomainIdentity`
(`read_joined_uncredited_call_agreement_false`,
`read_joined_uncredited_event_agreement_false`,
`read_joined_uncredited_paired_agreement_false`,
`read_joined_uncredited_unrelated_agreement_false`,
`read_uncredited_call_invocation_not_refines`,
`read_uncredited_event_invocation_not_refines`,
`read_uncredited_paired_invocation_not_refines`), pending and hidden read-side submits are rejected
(`read_joined_pending_read_side_agreement_false`, `read_hidden_read_submit_agreement_false`,
`read_joined_pending_read_side_not_refines`, `read_hidden_read_submit_not_refines`),
present-empty and present-unrelated read pairings reject
(`read_joined_present_empty_agreement_false`, `read_joined_present_unrelated_agreement_false`,
`read_joined_present_empty_not_refines`, `read_joined_present_unrelated_not_refines`), and
credited read cuts 1/2/8/9, storage permutation and consistent renaming remain accepted
(`read_joined_cut_1`, `read_joined_cut_2`, `read_joined_cut_8`, `read_joined_cut_9`,
`read_joined_impl_refines`, `read_joined_permuted_impl_refines`, `read_renamed_impl_refines`). The
call-form reversed-ID tie is rejected (`historyTiedReversedSettlement`,
`history_tied_reversed_settlement_rejected`) and the paired reversed-ID tie is rejected
(`historyTiedReversedSettlementPaired`, `history_tied_reversed_settlement_paired_rejected`), while
`historyTiedReversedSettlementEvent` rejects a mismatched completion-event call ID (event call ID
0 against submit call ID 1) rather than a reversed tie
(`history_tied_reversed_settlement_event_rejected`); the legal tie remains accepted
(`history_tied_legal_settlement_accepted`). `implementation_relation_falsifiable` retains four
conjuncts with distinct read and channel witnesses: the first has a present read view and no
channel view (`readJoinedImpl`/`sharedReadJoinedGood`), the second has a present channel view and
no read view (`channelJoinedImpl`/`sharedChannelJoinedGood`), followed by the failed singleton for
every `DomainIdentity` summary (`sharedSpliceBad`) and the rejected `historyWrongRecipient` common
history. The contract fixture's LL4 checker record and axiom audit cover the new definitions and
witnesses, with only `propext`, `Classical.choice` and `Quot.sound` allowed and no `sorryAx`. H9b
full ordered `DomainReplay`, common-history keyed cancellation, specific backing-credit
identity/storage generation, numerical refcount correspondence, capability reservation limit, read
call-only restriction and all native refinement, Lean/native ABI mapping, compiler/FFI
correspondence, weak-memory proof, linearizability proof and progress/fairness claims remain open,
all eight obligations remain undischarged, and fixture wording checks LL1–LL3 and LL5 enforce
literal, fragment, link and register consistency only and cannot establish semantic coverage.
Related issues: #125, #188, #214, #215, #216, #241, #250, #253, #258 and #260.
**Pinned owner-lane client bridge (0.30.0 P304).** `Pinned.liftIO` and `Pinned.awaitTask` are Lean policy over existing runtime primitives: owner identity is the existing opaque `Ctx.currentOwnerLane?`, the task context preserves `ownerState`/`ownerStop` and routes through the environment's foreign-safe owner push, the closed settlement uses the existing `OwnerStop.register`/`commitOwner` transition, and cancellation uses `Task.Cancel.watch` to cancel a fresh operation token. The Tcp streaming exchange adds no runtime registration, native call, primitive, axiom or refinement obligation: its session/stream state lives in owner-lane `OwnerLaneCell` cells created and published at creation and never destroyed (closed handles still answer state-based outcomes), while the `PinnedClient` lifecycle state, suffix and private read slot remain `Std.Mutex`-guarded because controlled stop/deadline/close continuations and token-less owner-stop contexts can touch them off-owner; its request/response body sources are owner-checked `Pinned` wrappers over caller-supplied sources, and its socket work is the unchanged `PinnedClient` send/recv/finish/close path. The related contracts are `tests/pinned-client-streaming-contract.md` (PCS1–PCS8) and the updated EN1/CIG4 awaitability rows.

**Bounded client-Pinned internal fast paths (issue #302).** The bounded fast paths stay Lean policy over existing primitives and change no public signature, typed outcome, awaitability row, opacity rule, refusal text or native primitive: `Pinned.liftIO`/`PinnedConn.liftIO` run as one direct `Task.EAsync` step with the same lane → route-live → connection-close → action order and a connectionless `closedFlag := none`; private `Pinned.ofRun`/`run` and `OwnerToken.ofImpl`/`toImpl` use `@[implemented_by ..., inline]` identity lowering while the public `Pinned`/`OwnerToken`/`OwnerStop` types stay opaque and public `Pinned.ret`/`bind` keep no `@[inline]` attribute; `PinnedClient.send`/`sendAll` attempt one owner-lane eager write through existing `Io.ownerWritePlan` (`runBytes`/`runChunks`) with full/decline/partial-remainder/`writeFallback` fallback and no duplicate bytes; `PinnedClient.recv` attempts `Io.ownerBufferedRead` inline and waits through a private `PinnedSlot` plain readiness waiter with the slot-owned never-set token (one `Task.Join` and one spawned read when a read must start, no per-call fresh `Task.Cancel`, watcher task or `Leaf.race`), while `recv?`/`recvSized?`/`recvUntil?` keep controlled stop/deadline arbitration; session/stream owner gates are direct `Pinned.liftIO` steps with `Pinned.awaitTask` retained for `responseNext` construction and actual client I/O/settlement; raw `IO` exceptions from the eager read/write plan release the admitted direction and are rethrown. These paths add no seam assumption, obligation discharge, primitive, extern, native call or refinement claim; the eight obligations remain undischarged. **Limits (deferred).** No zero-allocation arbitrary `Pinned` do-sequence or representation/compiler lowering is implemented or claimed; no public `Pinned` eliminator or representation change is added; `PinnedCell`/`mark_mt` is not removed; no `Join`/`Cancel`/native/`c/netuv.c` change is made; no fully ticket/route/stop/`Join`/`Cancel`-free pinned client read/write is implemented (it requires a new direct API or a native ticketless path); `recv?`'s arbitrary stop/deadline arbitration is retained; `Pinned.awaitTask`'s contract is unchanged for arbitrary awaited tasks; `IO.getTID` arming-path work is deferred; downstream C3 adoption and remeasurement is deferred; and no throughput or wall-time claim is made. The bounded callgrind/behavior record is [docs/PERFORMANCE.md](../PERFORMANCE.md) (P302).
**Generic pollable descriptor source (issue #308).** `LeanIn.Runtime.Io.IoSource` is an adapter surface over the existing libuv loop, not a new seam capability: it adds no seam assumption, no refinement obligation, no register entry and no obligation discharge, and the backend-neutral seam, its trust assumptions and all eight obligations remain unchanged. It accepts only pollable Linux descriptors watched through `uv_poll` (regular files are refused with `EPERM`), sets `O_NONBLOCK` on the shared open-file-description, binds one owning loop per source, permits one outstanding wait, read or write per source with an idempotent close and explicit owned/borrowed descriptor ownership, and carries no FUSE protocol, passthrough, `SCM_RIGHTS` or device-protocol knowledge. The limits and evidence are [`tests/pollable-fd-contract.md`](../../tests/pollable-fd-contract.md).
