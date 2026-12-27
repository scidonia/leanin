module

public import Std

public section
/-!
# The private pinned lane's native cell

A worker's owner-only pinned lane keeps its queue in native memory, not in a Lean `Array`, `List` or other
container. This module is the wrapper: an `opaque` value backed by `c/pinned_cell.c`, with the operations the
executor's pinned route needs. The queue's payloads are Lean objects whose references C owns, so every payload is
marked multi-threaded before it is queued — the owner's push marks on the owner's own thread immediately before
its private append, and a foreign push marks under the submission mutex after admission and before the append.

**Three lists, one mutex.** `pushOwner`, the owner-queue pop and the owner-only foreign backlog pop are the
owner's own path and acquire no mutex: the owner queue and the backlog are touched only by the worker that owns
the cell (and by teardown after quiescence). A foreign submission takes the cell's submission mutex across its
admission check, append and readiness release-store. `take` pops the owner queue first, then the owner-only
backlog, then reads the readiness word: only when it reports a pending foreign submission does the owner acquire
the submission mutex, detach the whole inbound foreign list into its backlog in O(1), clear readiness in the
same section, release the mutex and pop one backlog node. One item is returned per call and the detach changes
neither `depth` nor `taken`; each returned item decrements `depth` and increments `taken`. The backlog is owner
state and is included in `depth`, while `ready` reports only published inbound work.

**Memory ordering and ownership.** Every admitted payload is marked multi-threaded before it is appended under
the cell's ownership: the owner's push marks on the owner's own thread, and a foreign push marks under the
submission mutex after admission. A producer's unlock synchronizes with the owner's later lock acquisition, so
the marking, append and depth increment are visible to the owner after the detach; the release store of `ready`
and the owner's acquire load order the refill with the clear under the submission mutex, so a push either lands
before the detach and moves into the backlog or lands after it and sets `ready` for the next take. `depth` and
`taken` are relaxed diagnostic atomics and no `lean_dec` or finalizer runs under the mutex. `Snapshot` reads the
scalar depth and take counters without a payload reader or a lock.

**Lifetime.** The cell is an external object: its shell finalizer is the fallback for a carrier that never reaches
owner teardown. The owner's exit after its final drain calls `destroy`, which releases every queued reference
once and leaves a tombstone; the later shell finalizer then releases no further queued references, though it still destroys the cell mutex and frees the shell. A push onto a destroyed cell consumes the item's reference exactly once and appends nothing, marking nothing and changing no counter or readiness word, because the tombstone means the lane can never serve again. A cell for a never-started or
aborted carrier is reclaimed by that finalizer alone. There is no caller-invoked public destroy route: the
executor drives the normal teardown through `carrierShift`/`stop` (`drainAfterStop`), the benchmark harness
exercises that explicit path, and the shell finalizer covers teardown a carrier never reaches.

**FFI representation.** A borrowed `@& PinnedCell` argument is a Lean object pointer. `pushOwner`,
`tryPushForeign` and `pushAfterClose` take an owned payload reference moved into C; the owner-wait registration
and commit take a borrowed `@&` payload (C retains its own reference with `lean_inc` on success and leaves the
borrow untouched on refusal). The boolean-shaped results are `UInt64` (`0`/`1`) rather than Lean `Bool`, and
`BaseIO` results are the raw value while `new` uses Lean's IO-result envelope, matching
`LeanIn.Runtime.AtomicUInt64`'s conventions. This module is internal: it is not re-exported by `LeanIn`, and the
only callers are the executor and the benchmark executable.
-/

namespace LeanIn.Runtime

/-- **One worker's private pinned lane.** A native cell (an owner FIFO, an inbound foreign FIFO under the
submission mutex, and an owner-only foreign backlog) behind a Lean external
object whose class registers a non-NULL, empty `foreach`, so a marking traversal that reaches the cell does not
walk the payloads it queues. -/
opaque PinnedCell : Type

namespace PinnedCell

/-- Allocate an empty cell. The shell is marked multi-threaded at creation because it is handed to other
carriers; its class's empty traversal is what keeps marking the shell from enumerating the queue. -/
@[extern "np_pinned_cell_new"] opaque new : IO PinnedCell

/-- **The owner's private append.** No mutex is taken: only the owning worker appends here, and it marks the
payload multi-threaded immediately before the append. A push onto a destroyed cell consumes the item's
reference exactly once and appends nothing. Published as a raw `Unit`. -/
@[extern "np_pinned_cell_push_owner"] opaque pushOwner {α : Type} (cell : @& PinnedCell) (item : α) :
  BaseIO Unit

/-- **A foreign submission.** Takes the submission mutex, reads admission, and either refuses with exactly one
decrement and no marking, or marks the payload, appends it and publishes readiness before releasing the mutex.
Returns `1` when the item was accepted and `0` when it was refused. -/
@[extern "np_pinned_cell_try_push_foreign"] opaque tryPushForeign {α : Type} (cell : @& PinnedCell)
  (item : α) : BaseIO UInt64

/-- **A close-path settlement.** The caller's arbitration already accepted this item, so the append takes the
submission mutex and publishes readiness without consulting admission. A push onto a destroyed cell consumes
the item's reference exactly once and appends nothing. Used by `Executor.stop` and by an accepted foreign stop
registration. -/
@[extern "np_pinned_cell_push_after_close"] opaque pushAfterClose {α : Type} (cell : @& PinnedCell)
  (item : α) : BaseIO Unit

/-- **The owner take.** The owner FIFO first without a mutex, then the owner-only foreign backlog without a
mutex; the submission mutex is taken only when the readiness word reports a pending foreign submission, whose
whole inbound list is detached into the backlog in O(1) and whose readiness word is cleared under that mutex.
One item is returned per call; a stale readiness word with an empty inbound list returns none. -/
@[extern "np_pinned_cell_take"] opaque take {α : Type} (cell : @& PinnedCell) : BaseIO (Option α)

/-- The cell's queued depth: an atomic scalar, never a payload reader. Includes the owner FIFO, the inbound
foreign queue and the owner-only backlog. -/
@[extern "np_pinned_cell_depth"] opaque depth (cell : @& PinnedCell) : BaseIO UInt64

/-- How many items this cell has served, an atomic scalar for the snapshot's take count. -/
@[extern "np_pinned_cell_taken"] opaque taken (cell : @& PinnedCell) : BaseIO UInt64

/-- The readiness word, read with acquire: reports published inbound foreign work only, not the owner-only
backlog, and a park re-checks it inside the shared cell's section. -/
@[extern "np_pinned_cell_ready"] opaque ready (cell : @& PinnedCell) : BaseIO UInt64

/-- The owner-only alternation between the pinned lane and ordinary work. -/
@[extern "np_pinned_cell_prefer"] opaque preferPinned (cell : @& PinnedCell) : BaseIO UInt64

/-- Set the owner-only alternation flag. -/
@[extern "np_pinned_cell_set_prefer"] opaque setPreferPinned (cell : @& PinnedCell) (value : UInt64) :
  BaseIO Unit

/-- Close foreign admission. `stop` closes every cell before it publishes `stopping` and before it queues the
registered settlements, so a later foreign submission is refused under the same mutex. -/
@[extern "np_pinned_cell_close"] opaque closeAdmission (cell : @& PinnedCell) : BaseIO Unit

/-- **The idempotent, lock-protected destroy.** Under the submission mutex detaches the owner queue, the inbound
foreign queue and the owner-only backlog, clears readiness and depth, and leaves a tombstone; then releases every
detached reference exactly once outside the mutex and frees the native queue resources. Called by the owner after
its final drain, and by the shell finalizer when a carrier never reached owner teardown. The bounded owner-close
wait-slot table is closed and tombstoned before the queue section, releasing its remaining registered payloads
exactly once outside every lock. -/
@[extern "np_pinned_cell_destroy"] opaque destroy (cell : @& PinnedCell) : BaseIO Unit

/-- **Register a bounded owner-close wait slot.** The item is borrowed: the caller keeps its reference in every
case, so a fallback can reuse it. On success C retains its own reference (`lean_inc` for a non-scalar), marks the
retained reference multi-threaded, and stores it before publication. Returns `0` when the cell is closing or
destroyed, the table is full, or its generation bound is reached; on refusal nothing is retained, marked or
dropped. A nonzero return is a slot id with bit 63 set and the generation and slot index packed in the lower
bits, distinguishable from an inject stop-hook id. -/
@[extern "np_owner_wait_register"] opaque registerWait {α : Type} (cell : @& PinnedCell) (item : @& α) :
  BaseIO UInt64

/-- **Claim a registered wait slot once.** The item is borrowed: the caller keeps its reference in every case.
`ownerOrigin` is nonzero for the lock-free owner-FIFO append and zero for the close-path foreign append
(submission mutex, readiness release store). Returns `1` when the owner-origin append accepted, `2` when the
foreign-origin append accepted (the caller runs the notify/wake outside C), and `0` when refused for a stale,
wrong-phase, sealed, closing or destroyed id. On acceptance the registered payload is released exactly once
outside locks and C retains its own reference to the new item (`lean_inc` for a non-scalar), marks that retained
reference multi-threaded and appends it (or drops that retained reference on a destroy tombstone). On refusal the
borrowed new item is untouched. -/
@[extern "np_owner_wait_commit"] opaque commitWait {α : Type} (cell : @& PinnedCell) (id : UInt64)
  (item : @& α) (ownerOrigin : UInt64) : BaseIO UInt64

/-- **Retire an unclaimed wait registration.** Returns `1` when the live registration was claimed and its payload
released exactly once outside locks, and `0` for a stale, wrong-phase, sealed, closing or destroyed id without
touching the slot or its payload. -/
@[extern "np_owner_wait_cancel"] opaque cancelWait (cell : @& PinnedCell) (id : UInt64) : BaseIO UInt64

/-- **Seal the wait-slot table.** Sets the table closing with a sequentially consistent handshake so later
registrations refuse and fall back, waits for in-flight registration, commit and cancel operations to leave,
claims every registered slot and pushes its closed payload through the close-path foreign append, and waits for
every claimed push to retire before returning the count of slots this call pushed. Repeated seals after sealing
push nothing new, and a destroyed cell returns `0`. No Lean callback runs under a native lock. -/
@[extern "np_owner_wait_seal"] opaque sealWait (cell : @& PinnedCell) : BaseIO UInt64

end PinnedCell

end LeanIn.Runtime
