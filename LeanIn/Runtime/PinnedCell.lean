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

**Two queues, one mutex.** `pushOwner` and the empty-foreign-queue part of `take` are the owner's own path and
acquire no mutex: the owner queue is touched only by the worker that owns the cell. A foreign submission takes
the cell's submission mutex across its admission check, append and readiness release-store; `take` reads the
readiness word and acquires that mutex only when a foreign submission is pending. `Snapshot` reads the scalar
depth and take counters without a payload reader or a lock.

**Lifetime.** The cell is an external object: its shell finalizer is the fallback for a carrier that never reaches
owner teardown. The owner's exit after its final drain calls `destroy`, which releases every queued reference
once and leaves a tombstone; the later shell finalizer then releases no further queued references, though it still destroys the cell mutex and frees the shell. A push onto a destroyed cell consumes the item's reference exactly once and appends nothing, marking nothing and changing no counter or readiness word, because the tombstone means the lane can never serve again. A cell for a never-started or
aborted carrier is reclaimed by that finalizer alone. There is no caller-invoked public destroy route: the
executor drives the normal teardown through `carrierShift`/`stop` (`drainAfterStop`), the benchmark harness
exercises that explicit path, and the shell finalizer covers teardown a carrier never reaches.

**FFI representation.** A borrowed `@& PinnedCell` argument is a Lean object pointer and the queued payload is an
owned reference moved into C. The boolean-shaped results are `UInt64` (`0`/`1`) rather than Lean `Bool`, and
`BaseIO` results are the raw value while `new` uses Lean's IO-result envelope, matching
`LeanIn.Runtime.AtomicUInt64`'s conventions. This module is internal: it is not re-exported by `LeanIn`, and the
only callers are the executor and the benchmark executable.
-/

namespace LeanIn.Runtime

/-- **One worker's private pinned lane.** A native cell (two FIFOs and a submission mutex) behind a Lean external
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

/-- **The owner take.** The private queue first, without a mutex; the submission mutex is taken only when the
readiness word reports a pending foreign submission, whose last item clears the word under that mutex. -/
@[extern "np_pinned_cell_take"] opaque take {α : Type} (cell : @& PinnedCell) : BaseIO (Option α)

/-- The cell's queued depth: an atomic scalar, never a payload reader. -/
@[extern "np_pinned_cell_depth"] opaque depth (cell : @& PinnedCell) : BaseIO UInt64

/-- How many items this cell has served, an atomic scalar for the snapshot's take count. -/
@[extern "np_pinned_cell_taken"] opaque taken (cell : @& PinnedCell) : BaseIO UInt64

/-- The readiness word, read with acquire: a park re-checks it inside the shared cell's section. -/
@[extern "np_pinned_cell_ready"] opaque ready (cell : @& PinnedCell) : BaseIO UInt64

/-- The owner-only alternation between the pinned lane and ordinary work. -/
@[extern "np_pinned_cell_prefer"] opaque preferPinned (cell : @& PinnedCell) : BaseIO UInt64

/-- Set the owner-only alternation flag. -/
@[extern "np_pinned_cell_set_prefer"] opaque setPreferPinned (cell : @& PinnedCell) (value : UInt64) :
  BaseIO Unit

/-- Close foreign admission. `stop` closes every cell before it publishes `stopping` and before it queues the
registered settlements, so a later foreign submission is refused under the same mutex. -/
@[extern "np_pinned_cell_close"] opaque closeAdmission (cell : @& PinnedCell) : BaseIO Unit

/-- **The idempotent, lock-protected destroy.** Releases every queued reference exactly once outside the mutex,
frees the native queue resources and leaves a tombstone. Called by the owner after its final drain, and by the
shell finalizer when a carrier never reached owner teardown. -/
@[extern "np_pinned_cell_destroy"] opaque destroy (cell : @& PinnedCell) : BaseIO Unit

end PinnedCell

end LeanIn.Runtime
