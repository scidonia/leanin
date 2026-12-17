module

public import Std
public import LeanIn.Task.Basic
public import LeanIn.Sched.Executor

public section
/-!
# The lane-handoff common core

The shared vocabulary and native slot support for lane handoffs, independent of whether a caller builds a
single-producer/single-consumer ring or a multi-producer/single-consumer queue. Nothing here is a queue policy:
there is no head/tail index, no sequence or wrap rule, no mutex-versus-lock-free choice, no per-producer lane, no
control/data priority, no armed wake word, and no arm/publish lost-wakeup protocol. A handoff module owns its
indices, its wake bits, and its arm/publish ordering; this module owns only what both shapes share.

## Wake target and route

`WakeTarget` holds a captured foreign-safe owner-lane push (`Option`) beside a shared fallback. `WakeTarget.ofCtx`
takes the recorded-owner route from `Task.Ctx.ownerWake?` and the context's shared fallback from
`Ctx.resumeShared`; a context with no recorded owner has no owner push. `WakeTarget.deliver` calls the owner push
when there is one: acceptance reports `.ownerAccepted`, while refusal calls the fallback exactly once and reports
`.fallbackPushed` — a refusal is never a silent drop. A wake transfers no slot or value, and delivery performs no
lost-wakeup ordering; the caller owns its arm/publish protocol.

## Close, result, and backpressure conventions

`OfferOutcome`, `TakeOutcome`, and `ClosePhase` are the queue-neutral result and phase conventions.
`ClosePhase` is monotone: `open` admits offers, `closing` refuses new offers while accepted items may still drain,
and `closed` is terminal after accepted items have drained. Reset and cancellation policy remain with the handoff
implementation.

## Slot publication: borrowed versus owned

`PublishOutcome` is the borrowed-slot result and `OwnedPublish` is the owned-argument result; every refusal
(`occupied`, `closed`, `outOfRange`) keeps the caller's reference, so a refusal never silently drops a value.

`SlotTable.tryPublish` takes a borrowed payload (`@& α`) and does not consume the caller's reference. On
success C retains the payload exactly once (`lean_inc`) and marks a non-scalar payload multi-threaded before the
slot becomes visible; on any refusal C neither retains, marks, nor drops the borrow, so the caller keeps its own
reference across retries. `SlotTable.tryPublishOwned` consumes the owned argument on every branch: on success it
marks a non-scalar payload multi-threaded and stores that same reference without an extra increment, and on any
refusal it marks nothing and returns that same reference in the refusal constructor without dropping it. The
caller must not use the owned value after the call.

## Mark-before-release ordering

A slot's claim writes the payload pointer under the claimed state and only then publishes the ready state with a
release store; that release store orders the payload's initialization and its multi-threaded mark before the slot
becomes visible. A take, clear, or destroy claims the ready slot with an acquire operation before reading the
pointer, so it observes the initialized payload and its marking. Because the shell's class registers a non-null,
empty `foreach`, marking the shell never traverses the payloads; a payload stored in a slot must therefore already
be marked multi-threaded before it can be reached from another thread.

## Close, destroy, finalizer, and counts

`SlotTable.close` closes admission: later publications report `.closed`, while slots that are already ready stay
takeable and clearable. `SlotTable.destroy` is the idempotent tombstone: it sets destroyed and closed, moves every
ready payload out of its slot, and drops each exactly once. Repeated destroy drops nothing further. A slot table
dropped without an explicit destroy releases its residual ready payloads exactly once through the shell finalizer
at quiescence. After close, a ready slot still yields `.item` on take; once drained a closed table yields `.closed`,
and a bad index yields `.outOfRange`. The counts `readyCount` and `emptyCount` are observational snapshots of the
slots' atomic states when called: exact at quiescence, while a claimed-in-flight slot counts as neither ready nor
empty.

## Contract coverage

The C3–C5 contract scenarios exercise the slot API single-threaded. Cross-thread release/acquire ordering is
established by construction in `c/lane_handoff_common.c` rather than by a concurrent scenario.

## FFI representation

`SlotTable` is opaque behind an external Lean object whose class is registered once and whose shell is marked
multi-threaded at creation. `new` uses Lean's IO-result envelope (`IO SlotTable`); the other operations publish
`BaseIO` results. `UInt64` results are native scalars, and the result inductives are constructed by C in
declaration order. No operation returns a NULL Lean object.
-/

namespace LeanIn.Runtime.LaneHandoff

/-- **Where a wake item goes.** A captured foreign-safe owner-lane push beside the shared fallback; the structure
holds two functions and immutable fields, with no identity or mutable private state, so a caller may construct,
pattern-match, or substitute a route. Delivery transfers no payload or slot ownership. -/
structure WakeTarget where
  /-- The recorded owner's foreign-safe pinned-lane push, when the route has one. -/
  ownerPush : Option (LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission)
  /-- The shared fallback, called when there is no owner push or the owner push refuses. -/
  fallback : LeanIn.Task.Item → BaseIO Unit

/-- The route that carried a wake item. -/
inductive WakeOutcome where
  | ownerAccepted
  | fallbackPushed
deriving Inhabited, BEq, Repr

namespace WakeTarget

/-- A wake target with no owner route: every delivery takes the shared fallback. -/
def shared (fallback : LeanIn.Task.Item → BaseIO Unit) : WakeTarget :=
  { ownerPush := none, fallback := fallback }

/-- A wake target with one captured owner push and a shared fallback. -/
def owner (ownerPush : LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission)
    (fallback : LeanIn.Task.Item → BaseIO Unit) : WakeTarget :=
  { ownerPush := some ownerPush, fallback := fallback }

/-- The route for a context: the recorded-owner route (`Ctx.ownerWake?`) and the context's shared fallback
(`Ctx.resumeShared`). A context that records no owner yields no owner push. -/
def ofCtx (ctx : LeanIn.Task.Ctx) : WakeTarget :=
  { ownerPush := ctx.ownerWake?, fallback := ctx.resumeShared }

/-- **Deliver one wake item.** With an owner push, an accepted push reports `.ownerAccepted`; a refused push
invokes the shared fallback exactly once with the same item and reports `.fallbackPushed`. Without an owner push
the fallback is invoked once and reports `.fallbackPushed`. A refusal never silently drops the wake.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def deliver (t : WakeTarget) (item : LeanIn.Task.Item) : BaseIO WakeOutcome := do
  match t.ownerPush with
  | some push =>
      match (← push item) with
      | .accepted => pure .ownerAccepted
      | .refused =>
          t.fallback item
          pure .fallbackPushed
  | none =>
      t.fallback item
      pure .fallbackPushed

end WakeTarget

/-- Queue-neutral result of offering an item: accepted, full, or closed. -/
inductive OfferOutcome where
  | accepted
  | full
  | closed
deriving Inhabited, BEq, Repr

namespace OfferOutcome

/-- Whether the offer was accepted. -/
def isAccepted : OfferOutcome → Bool
  | .accepted => true
  | _ => false

/-- Whether the offer was refused (full or closed). -/
def isRefused : OfferOutcome → Bool
  | .full => true
  | .closed => true
  | .accepted => false

end OfferOutcome

/-- Queue-neutral result of taking an item: a moved value, open-and-empty, or closed-and-drained. -/
inductive TakeOutcome (α : Type) where
  | item (value : α)
  | empty
  | closed

namespace TakeOutcome

/-- Whether the take moved an item out. -/
def isItem {α : Type} : TakeOutcome α → Bool
  | .item _ => true
  | _ => false

/-- Whether the take reported a closed-and-drained result. -/
def isClosed {α : Type} : TakeOutcome α → Bool
  | .closed => true
  | _ => false

end TakeOutcome

/-- The monotone close phase: `open` admits offers, `closing` refuses new offers while accepted items may still
drain, and `closed` is terminal after accepted items have drained. Reset and cancellation policy belong to the
handoff implementation. -/
inductive ClosePhase where
  | open
  | closing
  | closed
deriving Inhabited, BEq, Repr

namespace ClosePhase

/-- Whether this phase admits new offers. -/
def acceptsOffer : ClosePhase → Bool
  | .open => true
  | _ => false

/-- Whether accepted items may still drain in this phase. -/
def allowsDrain : ClosePhase → Bool
  | .open => true
  | .closing => true
  | .closed => false

/-- Whether this phase is terminal. -/
def isTerminal : ClosePhase → Bool
  | .closed => true
  | _ => false

end ClosePhase

/-- Borrowed-slot publication result. Every refusal keeps the caller's reference. -/
inductive PublishOutcome where
  | published
  | occupied
  | closed
  | outOfRange
deriving Inhabited, BEq, Repr

namespace PublishOutcome

/-- Whether publication stored the payload in the slot. -/
def isPublished : PublishOutcome → Bool
  | .published => true
  | _ => false

/-- Whether publication refused and kept the caller's reference. -/
def keepsCallerReference : PublishOutcome → Bool
  | .occupied => true
  | .closed => true
  | .outOfRange => true
  | .published => false

end PublishOutcome

/-- Owned-argument publication result. Success consumes the reference into the slot; every refusal hands the same
reference back in its constructor. -/
inductive OwnedPublish (α : Type) where
  | published
  | occupied (value : α)
  | closed (value : α)
  | outOfRange (value : α)

/-- `.published` is the default value for any payload type. -/
instance : Inhabited (OwnedPublish α) := ⟨.published⟩

namespace OwnedPublish

/-- Map the owned result to the common borrowed publication outcome. -/
def outcome {α : Type} : OwnedPublish α → PublishOutcome
  | .published => .published
  | .occupied _ => .occupied
  | .closed _ => .closed
  | .outOfRange _ => .outOfRange

/-- The handed-back value on a refusal, or `none` when published. -/
def refusedValue? {α : Type} : OwnedPublish α → Option α
  | .published => none
  | .occupied v => some v
  | .closed v => some v
  | .outOfRange v => some v

end OwnedPublish

/-- Slot disposal result. -/
inductive ClearOutcome where
  | cleared
  | empty
  | outOfRange
deriving Inhabited, BEq, Repr

/-- Slot move-out result. After close a ready slot still yields `.item`; once drained a closed table yields
`.closed`; a bad index yields `.outOfRange`. -/
inductive SlotTake (α : Type) where
  | item (value : α)
  | empty
  | closed
  | outOfRange

/-- `.empty` is the default value for any payload type. -/
instance : Inhabited (SlotTake α) := ⟨.empty⟩

/-- **A fixed-capacity native slot array.** An opaque external Lean object with no constructor or projection: the
slots live in `c/lane_handoff_common.c`, the class registers a non-null, empty `foreach`, and the shell is marked
multi-threaded at creation. No queue order or policy is stored here. -/
opaque SlotTable : Type

namespace SlotTable

/-- Allocate `capacity` empty slots. A zero capacity is refused with a typed `IO.Error.userError` naming the
capacity; allocation failure is reported as an ordinary IO error. The shell is marked multi-threaded at creation.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_lane_slot_new"] opaque new (capacity : UInt64) : IO SlotTable

/-- The fixed slot count. A scalar observation, never a payload access.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_capacity"] opaque capacity (t : @& SlotTable) : BaseIO UInt64

/-- **Borrowed publication.** Publishes a borrowed payload (`@& α`) into `index` without consuming the caller's
reference. On success C retains the payload once (`lean_inc`) and marks a non-scalar payload multi-threaded
before the slot becomes visible; on any refusal C neither retains, marks, nor drops the borrow, so the caller
keeps its own reference across retries. The result is constructed by C.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_publish"] opaque tryPublish {α : Type} (t : @& SlotTable) (index : UInt64)
  (item : @& α) : BaseIO PublishOutcome

/-- **Owned publication.** Consumes the owned argument on every branch: on success C marks a non-scalar payload
multi-threaded and stores that same reference without an extra increment; on refusal C marks nothing and returns
the same reference in `.occupied`/`.closed`/`.outOfRange` without dropping it. The caller must not use the value
after the call.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_publish_owned"] opaque tryPublishOwned {α : Type} (t : @& SlotTable)
  (index : UInt64) (item : α) : BaseIO (OwnedPublish α)

/-- **Move an item out of a slot.** Transfers the slot's owned reference into `.item`, claiming the ready state
before reading the pointer and clearing the slot before releasing its state, with no extra retain or release.
A slot transiently claimed by an in-flight publication or move-out is awaited rather than reported empty: once
it becomes ready it yields `.item` (or `.closed` if admission closed while publishing), and if it drains to empty
the result is `.closed` when admission is closed or destroyed and `.empty` otherwise. `.empty` means open with no
ready item and no in-flight transition; `.closed` means closed or destroyed with no ready item; `.outOfRange` is
a bad index.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_take"] opaque tryTake {α : Type} (t : @& SlotTable) (index : UInt64) :
  BaseIO (SlotTake α)

/-- **Dispose of a ready slot's payload.** Allowed while closed; a ready payload is dropped exactly once after
the slot transition. An empty or transiently claimed slot returns `.empty`; a bad index returns `.outOfRange`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_clear"] opaque clear (t : @& SlotTable) (index : UInt64) : BaseIO ClearOutcome

/-- Close admission: release-publishes the closed state. Idempotent. New publications report `.closed`; already
ready slots remain takeable and clearable. There is no wake bit here.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_close"] opaque close (t : @& SlotTable) : BaseIO Unit

/-- **The idempotent destroy tombstone.** Sets the destroyed and closed states, moves every ready payload out of
its slot, and drops each exactly once; repeated destroy drops nothing further. The shell memory is freed only by
the external finalizer at quiescence. Late take/clear observe empty or closed, and late publish refuses without
touching slots.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_destroy"] opaque destroy (t : @& SlotTable) : BaseIO Unit

/-- The number of ready slots: an observational snapshot that scans slot states (exact at quiescence; a
claimed-in-flight slot is neither ready nor empty).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_ready"] opaque readyCount (t : @& SlotTable) : BaseIO UInt64

/-- The number of empty slots: an observational snapshot that scans slot states (exact at quiescence; a
claimed-in-flight slot is neither ready nor empty).
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_empty"] opaque emptyCount (t : @& SlotTable) : BaseIO UInt64

/-- `1` after `close` or `destroy`, `0` before either.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_closed"] opaque isClosed (t : @& SlotTable) : BaseIO UInt64

/-- `1` only after the `destroy` tombstone, `0` before it.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_lane_slot_destroyed"] opaque isDestroyed (t : @& SlotTable) : BaseIO UInt64

end SlotTable

end LeanIn.Runtime.LaneHandoff
