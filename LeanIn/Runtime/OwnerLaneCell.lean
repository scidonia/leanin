module

public import Std

public section
/-!
# The owner-lane mutable cell

A mutable slot for state whose operations run on one owner thread. The cell is an `opaque` external Lean
object backed by the appended block in `c/pinned_cell.c`; its class's `foreach` is empty, so a marking traversal
that reaches the shell never walks or marks the stored value. The shell is marked multi-threaded at creation so a
published cell and its finalizer may cross threads, while the value it stores is marked only at explicit
publication.

**Owner-thread-only contract.** Every operation is the owner thread's; there is no runtime foreign-thread guard
and no refusal voice for a foreign caller. A cell whose stored value has not been published must be dropped or
destroyed on its owner thread. Once `markOnPublish` has published the stored value, that value (and the values
later stored through `set`/`swap` in published mode) may be released on another thread, including by the shell
finalizer.

**Marking and publication rules.** In unpublished mode a `set` or `swap` stores the new owned value without
calling `lean_mark_mt`. `markOnPublish` marks the currently stored value with `lean_mark_mt` and switches the
cell to published mode; from then on every `set` and `swap` calls `lean_mark_mt` on its new owned value before
storing it. `markOnPublish` is idempotent: a later call does nothing.

**Ownership and teardown.** `new` takes an owned initial value and stores it unmarked. `get` returns an owned
reference to the stored value without marking or locking. `set` consumes the new owned value and releases the
replaced owned value on the calling thread; `swap` consumes the new owned value and returns the replaced owned
reference instead of releasing it. `destroy` is an idempotent tombstone: it detaches the stored value and
releases it exactly once, and the shell finalizer calls the same release helper and frees the shell, so a prior
destroy followed by a finalizer (or a repeated destroy) releases nothing twice. After `destroy`, every
operation other than `destroy` itself and the shell finalizer is outside the contract: `get` and `swap` return
`lean_box(0)`, and `set`/`swap` consume their new value and store nothing.

**Explicit limits.** The cell makes no general weak-memory proof: publication is marking plus an ordinary field
write, with no release/acquire or other ordering guarantee. It makes no linearizability, progress or general
concurrent-safety claim, and does not support releasing an unpublished value on another thread (nor dropping or
destroying an unpublished cell off its owner thread). It has no lock and no atomic field.

**FFI representation.** A borrowed `@& OwnerLaneCell α` argument is a Lean object pointer, a stored value is an
owned Lean reference, `BaseIO` results are raw values (`lean_box(0)` for `Unit`), and `new` alone uses Lean's
IO-result envelope. This matches `LeanIn.Runtime.AtomicUInt64` and `LeanIn.Runtime.PinnedCell`'s conventions.
-/

namespace LeanIn.Runtime

/-- **One owner-lane mutable cell.** An opaque external Lean object whose empty class traversal never walks the
stored value; the stored value is marked multi-threaded only by `markOnPublish` or by `set`/`swap` after
publication. -/
opaque OwnerLaneCell (α : Type) : Type

namespace OwnerLaneCell

/-- Allocate a cell holding `initial`, an owned value stored unmarked in unpublished mode. Fails loudly in `IO`
if the native cell cannot be allocated. The shell is marked multi-threaded at creation; its empty traversal
keeps that mark from walking `initial`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_owner_lane_cell_new"] opaque new {α : Type} (initial : α) : IO (OwnerLaneCell α)

/-- **Read the stored value** as an owned reference (`lean_inc`), without calling `lean_mark_mt`, locking or
waiting. After `destroy` it returns `lean_box(0)`, which is outside the contract. The `Nonempty α` argument is a
proof-erased elaboration detail of the opaque `BaseIO α` result, not a runtime argument or guard.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_owner_lane_cell_get"] opaque get {α : Type} [Nonempty α] (cell : @& OwnerLaneCell α) : BaseIO α

/-- **Store a new owned value**, releasing the replaced owned value on the calling thread after the store. In
unpublished mode the new value is stored without calling `lean_mark_mt`; once published, `lean_mark_mt` runs on
the new value before it is stored. Passing the currently stored value is supported: the cell owns one reference
and the caller transfers another. On a destroyed cell the new value is consumed and nothing is stored.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_owner_lane_cell_set"] opaque set {α : Type} (cell : @& OwnerLaneCell α) (value : α) :
  BaseIO Unit

/-- **Exchange the stored value for a new owned value**, returning the replaced owned reference (not released).
In unpublished mode the new value is stored without calling `lean_mark_mt`; once published, `lean_mark_mt` runs
on the new value before it is stored. On a destroyed cell the new value is consumed and `lean_box(0)` is
returned; that result is outside the contract. The `Nonempty α` argument is a proof-erased elaboration detail
of the opaque `BaseIO α` result, not a runtime argument or guard.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_owner_lane_cell_swap"] opaque swap {α : Type} [Nonempty α] (cell : @& OwnerLaneCell α)
  (value : α) : BaseIO α

/-- **Publish the cell's stored value** by calling `lean_mark_mt` on it when non-null and switching to published
mode, where every later `set`/`swap` marks its new value with `lean_mark_mt` before storing it. Idempotent: a
call after publication marks nothing further. After publication, the stored value may be released on another
thread (including by the shell finalizer).
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_owner_lane_cell_mark_on_publish"] opaque markOnPublish {α : Type}
  (cell : @& OwnerLaneCell α) : BaseIO Unit

/-- **The idempotent destroy tombstone.** Detaches the stored value, sets the destroyed flag and releases the
value once; a repeated call and the shell finalizer release nothing further. The shell struct is freed only by
the external finalizer. After `destroy`, operations other than `destroy` and the finalizer are outside the
contract. An unpublished cell must be destroyed on its owner thread; a published cell's value may be released
cross-thread.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_owner_lane_cell_destroy"] opaque destroy {α : Type} (cell : @& OwnerLaneCell α) : BaseIO Unit

end OwnerLaneCell

end LeanIn.Runtime
