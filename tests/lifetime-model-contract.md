# Lifetime model: transition refinements and limits

This page records what the delivery-cell, owner-record and wake models in `LeanIn/Model/` claim, which
implementation anchors each transition has, what primitive semantics that mapping assumes, which fixture
output supports a projection, and what a mechanical refinement would still need. It also records the four
focused model/fixture checks in `tests/lifetime-model-contract.sh` and their limits.

The models are protocol models. They prove statements about their own finite transitions and ghost credit
tokens. They do not prove that `c/netuv.c`, the Lean FFI wrappers or a concrete schedule implements them, and
they do not observe route publication, reference credits, reads-from edges or an owner-record store. A green
model check is not an end-to-end model-to-I/O proof.

The "support" column is deliberately narrower than the fixture contracts themselves: a fixture may assert
more than it prints, and this page only counts what the named record exposes. Where no fixture prints a
field, the row says so rather than promoting the fixture's internal assertion to a model record.

## Assumptions register

The table uses these identifiers. Each entry is a premise for the abstract mapping, not a fact established
by this tree.

- **A1 — GCC `__atomic` memory-order model.** `c/netuv.c` uses `__ATOMIC_RELEASE` on a successful route
  publication and `__ATOMIC_RELAXED` on its failure (`c/netuv.c:350`), `__ATOMIC_ACQUIRE` on route and owner
  loads (`c/netuv.c:362,561`), and `__ATOMIC_RELEASE` on the owner store (`c/netuv.c:3508`). GCC's manual,
  *Built-in Functions for Memory Model Aware Atomic Operations* (`__atomic_compare_exchange_n`),
  `https://gcc.gnu.org/onlinedocs/gcc/_005f_005fatomic-Builtins.html`, documents strong/weak CAS, success and
  failure orderings, and the failure-order restrictions, and says the builtins approximately follow the C++11
  memory model. That documented model is a premise for the abstract mapping. It is not a proof of the
  project's generated instructions, compiler version, or any particular execution.
- **A2 — C++ atomics order.** The C++ working draft, `https://eel.is/c++draft/atomics.order`, supplies the
  happens-before, synchronizes-with, reads-from and coherence vocabulary used by `LeanIn/Model/Ordering`'s
  event graph. Sequenced-before, reads-from, synchronizes-with, coherence and data-race freedom remain
  premises; `Order.HB` is an abstract event graph, not a compilation of any C program.
- **A3 — Lean runtime reference counting.** The Lean Language Reference, *Reference Counting*,
  `https://lean-lang.org/doc/reference/latest/Run-Time-Code/Reference-Counting`, states that an object is
  deallocated when its reference count reaches zero and that multi-threaded reference-count updates need
  synchronization. It is general documentation, not a proof about this tree's external objects, their
  counts, or the `lean_mark_mt`/`lean_inc`/`lean_dec` call sites.
- **A4 — Lean FFI borrowing.** The Lean Language Reference, *Foreign Function Interface*, §Borrowing,
  `https://lean-lang.org/doc/reference/4.24.0/Run-Time-Code/Foreign-Function-Interface#borrowing`, says an
  owned argument is consumed by default and a borrowed (`@&`) argument is not consumed, decremented or
  deallocated by the borrowed function. That is not a proof that an asynchronous callback or a retained
  descriptor keeps a cell alive for the whole interval the model assumes.
- **A5 — `uv_mutex` and `uv_cond`.** The mappings assume exclusion, lock handoff, atomic unlock-and-relock in
  `uv_cond_wait`, predicate re-evaluation after every wake, and spurious wakeups. libuv's threading page
  (`https://docs.libuv.org/en/v1.x/threading.html`) describes the mutex/condition primitives as
  pthread-like and warns that condition-variable waits can wake spuriously. No fairness or progress is
  assumed or proved. These are not the assumptions `LeanIn/Theory/Bridge.lean` or
  `docs/primitive-theory.md` make about `Std` primitives.
- **A6 — live `uv_thread_t` identity.** `c/netuv.c:3470-3482,3531-3539,563-564` compares a live
  `uv_thread_t` with `uv_thread_equal`. The mapping assumes the identity is stable and comparable while the
  thread is alive. It is not an OS diagnostic TID, and `Io.lean:544-548,687-691,1212` keeps Lean worker
  identity distinct from the recorded diagnostic thread id.
- **A7 — libuv callbacks and loop affinity.** libuv's design page
  (`https://docs.libuv.org/en/v1.x/design.html`) states the loop-thread affinity and that most APIs are not
  thread-safe except where stated. The mappings assume callbacks run on the loop thread, that a successful
  loop close runs its close callbacks, and that a late callback cannot arrive after that close. The last
  point is a refinement obligation, not something the model proves.
- **A8 — libuv async send.** libuv's async page (`https://docs.libuv.org/en/v1.x/async.html`) documents a
  thread-safe `uv_async_send`, a callback on the loop thread, coalescing of pending sends, and sequential
  consistency only from libuv 1.53.0. The model's condition-variable notification does not prove that a
  native loop poll wakes; `c/netuv.c:2946-2962` is the separate wake path.
- **A9 — `uv_once`.** `uv_once` is assumed to initialize the external class once before any cell is allocated.
  That is an initialization premise, not a memory-order or lifetime proof.

## Cell model

Anchors are read-only implementation evidence. `Io.lean` call sites are the FFI wrappers and wiring; the C
functions hold the object protocol. The model names are `LeanIn.Model.Cell.Step` constructors and
`LeanIn.Model.Cell.init`.

| Model step | Implementation anchors | Assumptions | Fixture support | Mechanical-refinement gap |
|---|---|---|---|---|
| `Cell.init` (allocation, empty slot) | `c/netuv.c:303-339` (`np_route_cell_new`, `route_cell_finalize`, `route_cell_foreach`); `LeanIn/Runtime/Io.lean:575-585` (`routeCellNew`/`routeCellPublish`/`routeCellAcquire`); `Io.lean:679-682` (`connOf` allocates the cell) | A3, A9 | No fixture prints cell allocation; PL1/PL2/C4 use connections whose route exists but do not record it | Relate `uv_once` initialization, the `malloc` failure path, external-class registration and `lean_mark_mt` to `cellLive`/`cellCredit`; the model has no allocation failure. |
| `Cell.Step.borrow` | `c/netuv.c:344-345,357-369`; `LeanIn/Runtime/Io.lean:555-561,575-585,719-722,3982-3988` | A3, A4 | No fixture exposes a borrow; PL1/PL2 install the route before the first step | Prove the external cell stays alive through load, traversal and retain, and balance every exit; the model borrow is a ghost token with no FFI call. |
| `Cell.Step.prepare` | `LeanIn/Runtime/Io.lean:555-561` (the `Delivery` descriptor), `Io.lean:719-722` (`Conn.setDelivery`) | A3, A4 | None directly; a group connection has a route installed before its first step | Show the descriptor is initialized and immutable before publication and that `prepare` is a stutter in C, not a separate native operation. |
| `Cell.Step.endBorrow` | `LeanIn/Runtime/Io.lean:555-561,719-722,3982-3988` | A3, A4 | No fixture exposes the borrow end | Balance every return path and show the borrowed cell is not used after the FFI wrapper returns. |
| `Cell.Step.publishWon` | `c/netuv.c:342-355`; `LeanIn/Runtime/Io.lean:719-722,3982-3988`; `LeanIn/Runtime/Net.lean:1238-1242` | A1 (release success, strong CAS), A4 (owned transfer, `lean_mark_mt`) | PL1/PL2 use an installed route, but no record prints the CAS; the installation is a fixture precondition, not a publication observation | Identify the linearization point, the owned-reference transfer/drop, and that no other writer or fallback bypass exists; relate group setup before body use. |
| `Cell.Step.publishLost` | `c/netuv.c:349-352` (failed expected value, `lean_dec(d)`, error return); `LeanIn/Runtime/Io.lean:719-722` | A1 (relaxed failure), A4 | No fixture observes a losing publication | Prove the failed expected value at `c/netuv.c:352` is not dereferenced, and map the C error return to the model's unchanged winner; the model's losing step has no error value. |
| `Cell.Step.readNone` | `c/netuv.c:357-369` (`d == NULL` returns `none`); `LeanIn/Runtime/Io.lean:697-703,731-740,3214-3221` | A1 (acquire load), A4 | No fixture prints a route read; NR1/PL1/PL2 exercise their own read paths | Prove no null path fabricates a descriptor and distinguish the inline, shared-fallback and required-route `none` branches; the model has one `none` state. |
| `Cell.Step.readSome` | `c/netuv.c:357-369` (`lean_inc(d)` then constructor); `LeanIn/Runtime/Io.lean:697-703,731-740,3214-3221` | A1 (acquire reads-from), A3, A4 | No fixture exposes a retained descriptor; PL1/PL2 summaries show delivered continuations, not the descriptor | Bind the retained Lean reference ownership, show the caller holds a borrow, and relate the model's reader token to the concrete `lean_inc`. |
| `Cell.Step.close` | `LeanIn/Runtime/Io.lean:3698-3700` (`closeRaw`), `Io.lean:3876-3879` (`close`); `c/netuv.c:309-314` (cell finalizer independent of socket) | A3, A7 | PL1/PL2/C4 close or finish public runs; no fixture observes the route cell after close | Show the close path debits no route credit and that a retained descriptor survives independently; the model `closed` bit has no C counterpart field. |
| `Cell.Step.finalize` | `c/netuv.c:307-314` (`route_cell_finalize`: acquire load, `lean_dec`, `free`); `LeanIn/Runtime/Io.lean:568-571,575-585` | A3 (external-object RC, MT updates), A1 (acquire load) | No fixture finalizes a retained route after close | Prove the exact finalizer/cell credit, no race with a live FFI borrow, and no claim that all reader credits are retired; the model's `cellCredit`/`cellDrops` are ghost quantities. |
| `Cell.Step.release` | `LeanIn/Runtime/Io.lean:731-740,3214-3221`; the drop is the Lean runtime's `lean_dec` on the retained descriptor | A3, A4 | No fixture prints a reference count | Prove the exact one-unit decrement, no double release and no use after release; `Nat` credit does not prove `size_t` or runtime RC width. |
| cell-graph traversal (`route_cell_foreach`, not a `Step`) | `c/netuv.c:316-326` (`lean_inc(d)`, `lean_inc(fn)`, `lean_apply_1`) | A3, A4 | No fixture traverses the cell graph | Include the traversal's temporary increment and owned callback handoff in the concrete credit relation; the cell's own reference is not moved in C. |

## OwnerLifetime model

The model names are `LeanIn.Model.OwnerLifetime.Step` constructors. Direction matters: some model guards are
narrower than the C path and some are model-side restrictions C does not have. The table states the
direction per row.

| Model step | Implementation anchors | Assumptions | Fixture support | Mechanical-refinement gap |
|---|---|---|---|---|
| `OwnerLifetime.Step.register` | `c/netuv.c:637-669` (identity assignment), `c/netuv.c:3435-3456` (context entry creation); `LeanIn/Runtime/Io.lean:1204-1205` (`CarrierLoop.newUnbound` calls `npUvCtxNew`) | A5, A9 | NR1 uses a nonzero carrier context; PL1/PL2 use public group contexts; no record prints the native identity | Relate allocation, initialized locks, the monotone nonzero identity and generation mapping to the model's `fresh` phase; handle 0 is the static default context and is modeled separately or not at all. |
| `OwnerLifetime.Step.bind` | `c/netuv.c:3474-3517` (`np_uv_ctx_bind_owner`); `LeanIn/Runtime/Io.lean:234-241` (extern contract), `Io.lean:1211-1225` (`CarrierLoop.bindOwner`) | A5, A6, A1 (release store/acquire load) | PL1/PL2 group routes record `acceptedLoop`, worker indices and thread ids, not the owner record; no fixture prints the owner store | The model requires an unbound, open, unsealed record and `wins = publishes = true`. C also succeeds on a same-thread rebind (`cur != NULL` and `uv_thread_equal` returns 1) and that success is unmodeled; a failed bind publishes nothing. Still to relate: tentative allocation, re-lookup, OOM, and composing native success before Lean owner publication. |
| `OwnerLifetime.Step.acquire` | `c/netuv.c:541-564` (`ctx_acquire`: unbound admission with no owner check), `c/netuv.c:592-612` (`ctx_admit_affine`: registry lock, `uses++`, owner check); `LeanIn/Runtime/Io.lean:234-240` | A5, A6 | NR1's raw read runs on its carrier context; no owner-record field is printed | The model's guard (open, unsealed, bound) is narrower than `ctx_acquire`, which admits on an unbound context, and matches `ctx_admit_affine`'s owner check. The unbound `ctx_acquire` scope is unmodeled. Still to show: the token covers every dereference and a failed check touches no loop state. |
| `OwnerLifetime.Step.release` | `c/netuv.c:567-582` (`ctx_release`: lock, guarded `uses--`, broadcast when sealed and retired), `c/netuv.c:3543-3549`; `LeanIn/Runtime/Io.lean:2326-2335` | A5 | No fixture prints the admitted-use count | Prove the exact one-unit decrement and that the zero guard avoids wrap but does not identify the credit; `size_t` width and duplicate release are not ruled out by the guard. |
| `OwnerLifetime.Step.seal` | `c/netuv.c:3543-3550` (owner check, `e->sealed = 1`, then the drain loop); `c/netuv.c:541-553` (admission refuses a sealed entry) | A5, A6 | No fixture prints the seal; NR18-style owner refusals are outside this check | Relate the free path's seal to the model's explicit `.seal` transition, including the unbound-owner allowance and the bind/free race. The model's `sealed` flag is a protocol bit, not a C field name. |
| `OwnerLifetime.Step.drain` | `c/netuv.c:567-572` (`ctx_uses_retired`: `uses == (owner != NULL ? owner->uses : 0)`), `c/netuv.c:3548-3549` (`while (!ctx_uses_retired) uv_cond_wait`); `LeanIn/Runtime/Io.lean:2326-2335` | A5 | No fixture prints the drain predicate | The model's `drainReady` is the predicate; `.drain` is an instantaneous protocol transition, while C is a wait loop with unlock/relock, predicate rechecks and spurious wakeups. No fairness or termination is proved. |
| `OwnerLifetime.Step.retry` | `c/netuv.c:3565-3571` (partial teardown withdraws `e->sealed` at 3569, returns 0, keeps loop and storage); `c/netuv.c:3578-3586` (post-loop fail-closed retention); `LeanIn/Runtime/Io.lean:2326-2335` (refusal is raised, not hidden) | A5, A7 | No fixture exercises a retryable partial teardown | Map the failed loop close/`destroy_loop` path onto `drained -> open_` with `sealed := false` and no debit: the native path withdraws the seal because the attempt released nothing, so the reopened record may admit a new use. This retryable path is distinct from post-loop fail-closed retention, where a residual callback keeps the entry sealed with no retry. |
| `OwnerLifetime.Step.cbAcquire` | `c/netuv.c:614-622` (`ctx_cb_acquire`: global lock, `callbacks++`); call-site families `c/netuv.c:1238-1262,2327-2332` | A5 | No fixture prints callback tokens | The model requires an open, unsealed record; `ctx_cb_acquire` has no phase or sealed test, so the model refuses transitions C permits. Audit paired acquire/release accounting on every callback path. |
| `OwnerLifetime.Step.cbRelease` | `c/netuv.c:623-632` (`ctx_cb_release`: lock, guarded `callbacks--`, broadcast at zero when sealed; no phase test) | A5, A7 | No fixture prints a callback token | The model refuses `.cbRelease` after `.loopGone`; that refusal is an abstract model rule, not a C guard. Successful libuv loop-close semantics must establish that no late callback can arrive before storage free. |
| `OwnerLifetime.Step.loopGone` | `c/netuv.c:3552-3568` (`close_all`, bounded `uv_run`, `destroy_loop`); `c/netuv.c:2946-2962` (native wake) | A7, A8 | No fixture prints loop retirement | Relate successful loop close and callback execution/retirement to the model's `.loopGone`; the model's phase does not prove the native poll observed every submission. |
| `OwnerLifetime.Step.remove` | `c/netuv.c:3588-3597` (`ctx_entry_remove` under `g_ctx_lock`, then owner retirement) | A5 | No fixture prints registry removal | Show exact-identity removal under the registry lock, that a residual post-loop callback is fail-closed, and that the model's removal has no owner-record store. The raw-registry take at `c/netuv.c:990-1021` is a separate exact-ticket operation, not part of this removal. |
| `OwnerLifetime.Step.releaseRecord` | `c/netuv.c:3593-3606` (`owner->uses = 0`, `owner->reg->uses--`, `free(owner)`) | A5, A3 | No fixture prints the record credit | Bind the unguarded debit to the sole record credit under its serialized preconditions and prove storage cannot escape while an admitted user remains; the guard alone does not rule out a mistaken duplicate debit or `size_t` overflow. |
| `OwnerLifetime.Step.freeStorage` | `c/netuv.c:3599-3607` (`free(ctx->ev)`, lock destruction, `free(ctx)`, `free(owner)`, `free(removed)`) | A5, A7 | No fixture prints the free | Show the free happens only after quiescence and retirement and that no callback or pointer can reach the storage afterwards; the model's `.freed` phase is a protocol state, not a memory-safety theorem. |

## Wake model

The model names are `LeanIn.Model.Ordering.Wake.Step` constructors. The fixtures' public summaries expose the
lane and readiness projections, not the atomic cell, reference counts or the native owner record.

| Model step | Implementation anchors | Assumptions | Fixture support | Mechanical-refinement gap |
|---|---|---|---|---|
| `Wake.Step.miss` | `c/netuv.c:990-1021` (exact-ticket raw take returns nothing when the stored ticket differs); `LeanIn/Runtime/Io.lean:1690-1719` (raw-registry self-test, aggregate only) | A5 | NR1's `event=then` `b-delivery=none` is a fixture field; no fixture prints a miss transition | The model's `.miss` is a stutter when readiness is clear; there is no concrete record to compare. Do not treat the raw-registry self-test as an operation stream; it reports aggregate pass/fail. |
| `Wake.Step.park` | `LeanIn/Sched/Executor.lean:709-733` (`Executor.park`; readiness recheck and waiter recording), `Executor.lean:490-520` (lane readiness mirror) | A5 (spurious wakeups), A7 | PL1 summary `probeRecorded=1`, `probeReturned=0`; PL2 records `parkedBeforeFire=1` internally | The model's park records and waits in one transition; C rechecks the pool, shared list, stopping flag and the worker's own readiness bit inside the shared section and loops across spurious wakes. No fairness or termination is modeled. |
| `Wake.Step.claim` | `LeanIn/Task/Basic.lean:504-522` (`Join.resolveFirst?`: first writer wins, later writer ignored); `LeanIn/Runtime/Io.lean:3719-3742` (timer/read `won` cells) | A5 | NR1 `then` resolves A (`a-exact=1`); NR1 `post` resolves B (`b-exact=1`) | The claimant identity is ghost; the C first-wins cell settles a value and returns a `Bool`, and no native field records "the claimant". Relate the cell-waiter/delivery guard to the wake's claim without claiming the push itself is identity-aware. |
| `Wake.Step.lose` | `LeanIn/Task/Basic.lean:512-522` (loser returns false and is ignored for delivery); `LeanIn/Runtime/Io.lean:3730-3742` (timer `won` check before `deliverForeign`; read `won` check before resuming); `c/netuv.c:990-1021` | A5 | LM1's `b-a=0` and then-phase `b-delivery=none` project loser non-delivery; no fixture prints a losing-claimant list | The guard requires an existing `claimedBy` winner and a distinct claimant; that identity is ghost and no C push accepts or rejects it. Observed producers suppress loser delivery locally: the timer checks `won` before `deliverForeign`, the raw-read loser check happens after `recvRawTicket` has already enqueued the owner delivery, `awaitLeaf` has its local `done` at `LeanIn/Runtime/Net.lean:581-591`, and `Join.resolveFirst?` is a cell-waiter delivery guard. General model-to-push refinement is unresolved; never say the native push rejects a losing claimant. |
| `Wake.Step.giveUp` | No direct C counterpart; an unclaimed wake is abandoned | A5 | No fixture record | The model's `.giveUp` has no concrete ticket and no claimant; it is an abstract terminal stutter and cannot be compared to a fixture field. |
| `Wake.Step.ownerPush` | `LeanIn/Sched/Executor.lean:462-467` (`pushPinnedOwnerRaw`: lane only), `Executor.lean:680-699` (`takeFor`); `LeanIn/Runtime/Net.lean:862-866` (`pinnedOwnerPush`); `LeanIn/Runtime/Io.lean:697-703` (`Conn.deliverOn false`) | A5 (lane lock), A7 | LM2 compares PL1's `beforeOwner/afterOwner`, `probeRecorded/Returned`, `controlDelta`, worker indices and owner TIDs | The model stores the ticket without touching readiness or notification. The C owner verb takes the lane lock only and the fixture's summary does not print lane counts; still to relate are the lane/inject lock order and the continuation the lane carries. |
| `Wake.Step.foreignPush` | `LeanIn/Sched/Executor.lean:476-488` (`pushPinnedRaw`: lane, readiness bit, broadcast when parked); `LeanIn/Runtime/Net.lean:868-871` (`pinnedForeignPush`); `LeanIn/Runtime/Io.lean:697-703,3214-3221,3382-3383` | A5 (lane -> inject order, CV broadcast), A8 | LM3 compares PL2's `broadcastDelta=1`, `pinnedTakeDelta=1`, `sourceWorker=1`, `ownerWorker=0`, `resumeWorker=0`, source/resume TID roles | The model has one readiness bit and one notified target; the executor has a modulo-indexed readiness array, a parked count and a broadcast. Relate the lane/inject lock order, the readiness mirror, and the notification to the scheduler's worker/TID relation; no fairness. |
| `Wake.Step.leavePark` | `LeanIn/Sched/Executor.lean:680-733` (waiter release and parked-count decrement) | A5, A7 | PL2 records the probe release internally; the summary shows the resumed owner on worker 0 | Relate the CV wake loop, the spurious-wake recheck and the parked-count decrement to the model's `.leavePark`; the model's `.miss`/`.park` pair does not model a loop. |
| `Wake.Step.take` | `LeanIn/Sched/Executor.lean:680-699` (`takeFor`: preferred lane, ordinary work, then pinned fallback); `LeanIn/Runtime/Io.lean:3545-3570` (`recvRawTicket`); `c/netuv.c:990-1021` | A5 | LM3's `pinnedTakeDelta=1`; NR1's exact A and B deliveries; PL1's lane continuation is taken internally | The model resolves the queued ticket and clears readiness; C take-once is an exact registration-ticket take, not claimant identity. The fixture summary prints no worker-0 take count for PL1; the internal check does, so this page does not claim that field was parsed. |

## Ordering model

The event graph is `LeanIn.Model.Ordering.Order`; its `Edge`, `HB` and `FieldOutcome` are abstract, not an
instruction schedule.

| Model step / claim | Implementation anchors | Assumptions | Fixture support | Mechanical-refinement gap |
|---|---|---|---|---|
| `Order.Edge.writer` | `c/netuv.c:350-352` (release publication), `c/netuv.c:360-369` (acquire read) | A1, A2 | No fixture observes a field write/publish edge | Relate every field write before the release store to the event-graph writer edge. |
| `Order.Edge.cross` | `c/netuv.c:350` (release success), `c/netuv.c:362` (acquire route load), `c/netuv.c:561` (acquire owner load), `c/netuv.c:3508` (release owner store) | A1, A2 | No fixture observes reads-from or synchronizes-with | Show the matching release/acquire reads from this publication, or cite a separate lock handoff; data-race freedom and coherence remain premises. |
| `Order.Edge.reader` | `c/netuv.c:357-369` (load then use of the published descriptor) | A1, A2 | No fixture observes a field read | Relate the acquire load and the subsequent field reads to the reader edge; the model is an event graph, not generated code. |
| `Order.HB.one` | Same as the named edge; `c/netuv.c:350-352,3502-3508` for the owner-record publication | A1, A2 | No fixture observes happens-before | Prove the edge-to-HB inclusion for the actual publication; this is a model definition, not a compiler guarantee. |
| `Order.HB.trans` | `c/netuv.c:541-564` (registry lock), `c/netuv.c:3588-3595` (removal lock), `c/netuv.c:350-352,3502-3508` | A1, A2, A5 | No fixture observes transitivity | Compose the release/acquire edge with a lock handoff where `otherSync` is claimed; the model's transitive closure is not a proof about any execution. |
| `Order.FieldOutcome` | `c/netuv.c:350-352,360-369,3502-3508` | A1, A2 | No fixture prints a field outcome | Show reads-from plus HB(fieldWrite, fieldRead) for each field; the model's `initialized`/sentinel outcome is abstract. |
| mixed observation (`removing_cross_thread_edge_allows_mixed_fields`) | `c/netuv.c:350-352` (relaxed failure expected value not dereferenced), `c/netuv.c:362` (acquire load) | A1, A2 | No fixture observes it; it is deliberately counterfactual | The model shows why the edge is needed in the abstract. The shipped publication is release and the reads are acquire; this page does not claim the source admits the mixed observation or any executed schedule. |

## The model/fixture checks

`tests/lifetime-model-contract.sh` runs the oracle once and compares its records with the fixtures' own
output. A fixture that does not complete is reported as a setup error, because its records are not trusted
and its own Then already reports the runtime outcome. A comparison mismatch is the check's assertion
failure. Every named field in each compared record bundle is mutated in turn, and every scalar equality —
the LM1 exact counts and the LM4 address equality — is mutated to a distinct nonempty near miss; each
mutation must be rejected by the same comparator that accepted the real pair. A comparator that accepts any
mutation is reported as a defect of the check.

### LM1

Runs `tests/native-registration-contract.sh NR1` with `TMPDIR` set to the check's temporary root and
`NR_KEEP=1`, copies `records.log` only after resolving the retained path below that root, and leaves the
retained directory to the EXIT cleanup. The oracle projects the NR1 phases through the one-ticket wake model:
a claim, a foreign push of the same identity, and a take. It compares:

- `event=then` fields `a-exact` and `b-delivery`;
- `event=post` fields `b-exact` and `b-a`;
- the exact `delivery|ticket=A|payload=A1` and `delivery|ticket=B|payload=B1` line counts;
- the exact `delivery|ticket=B|payload=A1` line count and the `b-a` field.

`ticket=A`/`ticket=B` are script labels; the native ticket is opaque. `b-a` is the count of the B-ticket
A1-payload record, not a token-presence check. The detector controls run in the same invocation: the
B-ticket prefix counter must find B's own `delivery|ticket=B|payload=B1` record, and the exact-record counter
must find positive A/A1 and B/B1 records before the B/A1 zero is asserted. The C read control is the
fixture's own gate control and is not used for those B-specific detectors. Each exact count and the
`b-a`-versus-count equality is also run through the scalar control, which rejects a mutated near miss in the
same invocation; every field in the two event bundles gets its own mutation control.

The one-ticket wake model does not model A and B coexisting. The two NR1 phases are projected as two
separate runs; the non-interference between the two registrations is a fixture observation, not a model
theorem. The model also does not observe the opaque C ticket identity, so the comparison is between the
fixture's labels and the model's own identities.

### LM2

Runs `tests/pinned-lane-contract.sh PL1` and compares the owner-push projection with the emitted public
summary: `beforeOwner`/`afterOwner`, `probeRecorded`/`probeReturned`, `controlDelta`, `callbackWorker`,
`ownerWorker`, `resumeWorker`, and whether `callbackTid`/`resumeTid` equal `acceptedLoop`. The oracle's
readiness delta for the owner push is zero; its park probe records itself and is not notified; its positive
foreign-push control has delta one. The deliverer and resumer of an owner push are projected as the owner's
thread.

The fixture checks lane counts, drain, client bytes and the positive foreign control internally; the summary
does not print all of those fields, so this page does not claim they were independently parsed here. Every
field in the compared summary bundle gets its own mutation control.

### LM3

Runs `tests/pinned-lane-contract.sh PL2` and compares the foreign-push projection with the summary:
`broadcastDelta`, `pinnedTakeDelta`, `sourceWorker`, `ownerWorker`, `resumeWorker`, and whether `fireTid`
and `resumeTid` equal `acceptedLoop`. The oracle's foreign push sets readiness and notifies a parked target
(delta one), the woken waiter leaves the park, and the owner's take serves the queued ticket (delta one).
The foreign source worker and the owner/resume worker are scenario labels; the model has no worker index.
The source thread is projected as foreign and the resume thread as the owner's.

The summary exposes the lane/CV projections, not the atomic cell, reference counts or the native owner
record; the fixture's internal parked and lane counts are not claimed as parsed here. Every field in the
compared summary bundle gets its own mutation control.

### LM4

Runs `tests/per-loop-listener-contract.sh C4` and parses:

- `listener|address=127.0.0.1:<port>|pumpTid? = some <tid>`;
- `C4 exclusive-bind observation: bind failed with EADDRINUSE at 127.0.0.1:<port>`;
- the fixture's separate `controls: both SO_REUSEADDR+SO_REUSEPORT sockets bound/listened` line.

It requires exactly one listener line and one exclusive-bind line, the exact same address and port in both,
and the positive reuseport control in the same invocation. The oracle's pair,
`defaultPump=present` and `exclusiveBind=EADDRINUSE`, is an explicit fixture-contract expectation: no model
in this tree covers the ordinary-listener socket control. C4 is text output, not a structured or
model-generated runtime record, and establishes no native owner-record field. The address equality and every
field in the `defaultPump`/`exclusiveBind` bundle get their own near-miss controls.

## Limits

- **Not observed.** Route publication, reference credits, reads-from edges and an owner-record store are not
  directly printed by any named fixture. The models' ghost credits, fields and event graph are not
  measurements of the runtime.
- **No end-to-end refinement.** There is no simulation proof relating concrete C/Lean actions to model
  transitions or ghost tokens. A future mechanical proof would need to relate context/route generations and
  concrete RC/counter events to model states, show every concrete action refines a step or stutters, show
  every dereference has a live credit and correct happens-before, show every removal/debit has no outstanding
  admitted user or callback, and show every owner-lane readiness change has a matching queue transition.
- **Claimant identity is ghost.** A losing completion claimant's recorded identity, its loss transition and
  its refusal are model-level. The observed producers suppress loser delivery locally: the timer's `won`
  check runs before `deliverForeign` (`LeanIn/Runtime/Io.lean:3730-3742`); the raw-read loser check runs
  after `recvRawTicket` has already enqueued the owner delivery (`Io.lean:3719-3742`); `awaitLeaf` has a
  local `done` guard (`LeanIn/Runtime/Net.lean:581-591`); and `Join.resolveFirst?` is a cell-waiter delivery
  guard (`LeanIn/Task/Basic.lean:512-522`), not a push guard. Unclaimed entry points include
  `Conn.deliverOnOwner` (`Io.lean:3214-3221`), `Listener.abortAcceptForeign` (`Io.lean:3382-3383,3926-3927`)
  and the caller-selected `Conn.deliverOn` (`Io.lean:697-703`). `c/netuv.c:990-1021` is exact
  registration-ticket take-once only; it has no claimant identity guard. The observed producers suppress a
  loser's delivery locally, but general model-to-push refinement remains unresolved and premised; the native
  push does not reject a losing claimant.
- **“Every object publishes exactly once” is false.** This is a scope limit, not a purported invariant. The
  Cell model can finalize with an empty slot: `Cell.Step.finalize` requires only no live borrow and a live
  cell, so `init` followed by `.finalize` publishes nothing. The Owner model can free an unbound record with
  `recordDrops = 0` (`unbound_free_without_publication` reaches `.freed` with `owner = none` and no
  record-credit drop). The supportable claim is at-most-once publication, or exactly once on a successful
  install; a refused, bypassed or absent publication is permitted.
- **“Every acquisition has released at finalization” is false.** This is a scope limit, not a purported
  invariant. The transition-built witness `reader_outlives_socket_close_and_finalization` ends after cell
  finalization with reader `40` still live: `40 ∈ finalState.readers.live` and
  `finalState.readers.count = 1`. An acquired descriptor reference can outlive socket close and cell
  finalization; the model never proves that all readers are released by then.
- **Counters.** The Lean `Nat` ledger proves its own exact token discipline and positive-before-decrement
  steps. It does not prove `size_t` cannot overflow, that the Lean runtime's reference count cannot reach
  its limit, or that a concrete `uses > 0` guard cannot consume another actor's credit after an erroneous
  double release. The C guards avoid decrementing zero; they do not establish credit identity.
- **No progress or fairness.** The wake model has no fairness, eventual-polling or native-progress theorem;
  a ticket that stays queued forever is a permitted behavior. The drain model is a predicate, not the
  concrete condition-variable loop, and proves no termination.
- **Text and projections.** C4 is text, LM2/LM3 use the fixtures' public summaries, and LM1 uses NR1's
  labels and exact payloads. None of them exposes the atomic cell, reads-from, the C ticket identity or an
  owner-record store. The mixed-order observation is a counterfactual litmus for the absent edge, not a
  schedule observed in the shipped code.
