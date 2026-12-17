module

public import LeanIn.Runtime.LaneHandoff.Core

public section
/-!
# The single-producer/single-consumer lane handoff

`SpscRing`, `SpscProducer`, and `SpscConsumer` are opaque native-backed values for one bounded
single-producer/single-consumer handoff. A ring is created with a power-of-two capacity `C`, `1 <= C < 2^62`, and
each side attaches once with a fixed owner id. The producer and consumer are exclusive for the ring's lifetime:
duplicate attachment is refused as `.alreadyAttached`, attachment after a close or cancel cut is refused as
`.closed`, and every producer or consumer operation validates its owner id before touching any slot or counter and
returns a typed `.wrongOwner` refusal on mismatch.

## Hot path: publication and readiness

The steady-state path is `SpscProducer.tryOffer` and `SpscConsumer.tryTake`. A borrowed offer marks a non-scalar
payload multi-threaded, retains it once, writes the next slot, and release-exchanges the packed producer word
(`tail` plus the armed bit) to advance the tail and clear the armed bit together; the old armed bit is the unique
wake obligation. A take acquire-loads the packed word, moves the slot's owned reference out without an extra
increment or decrement, clears the slot, and release-stores the separate consumer head counter. Occupancy is the
modular difference of two 63-bit counters; full and empty are equality and modular checks, never signed
comparisons. The steady-state ring hot path is wait-free and mutex-free under exclusive producer and consumer
ownership: an offer performs one publication exchange and, when the old word was armed, at most three nonblocking
doorbell write attempts, and a take completes in at most two loop passes. Neither operation takes a mutex, a
condition variable, or any lock in steady state, and neither allocates or returns a per-item ticket, `Join`,
waiter, or result cell.

Every pre-publication refusal of `tryOffer` (`.full`, `.closed`, `.wrongOwner`) leaves the caller's borrowed payload
untouched: no retain, no multi-threaded mark, and no drop. `.wakeFailed` is post-publication only for the
publication that itself fails its claimed doorbell kick: that payload was marked, retained once, stored, and
published, so the ring owns one reference on it and the ring phase is `closing`; the caller must not retry that
offer as refused. A later offer on an already-faulted ring reports `.wakeFailed` as a pre-publication refusal with
the caller's borrow untouched (no retain, no multi-threaded mark, no drop) and publishes nothing. `tryTake` transfers
the ring's single owned reference into `.item`.

## Readiness, doorbell, and wake-target delivery

The consumer registers readiness with `SpscConsumer.arm`, which CASes the packed word from `(head, unarmed)` to
`(head, armed)`. If work is visible, or the tail moves, arm reports `.drain` instead of sleeping; an already-armed
empty word reuses the live registration and reports `.armed`. Only the exchange that claims the armed bit issues a
wake: the producer publication or an admission cut writes one nonblocking, close-on-exec eventfd kick to the
ring's durable doorbell. `EAGAIN` means a kick is already pending and `EINTR` is retried within a fixed bound of at
most three doorbell write attempts, so `.accepted` means either no wake was owed or the kick is installed in the
doorbell; there is no ignorable public `needsWake` flag. A persistent `EINTR` past that bound or any other genuine
doorbell write failure is a sticky ring fault: the ring transitions to closing, the publication or first
cut itself is still applied (a published payload is owned by the ring and the caller must not retry it as refused),
and the call reports `.wakeFailed` instead of success; later offers report `.wakeFailed` before publication with the
caller's borrow untouched, and later cuts and arm calls report `.wakeFailed`.
The sole consumer still drains accepted items to `.closed`, and `SpscRing.wakeFailed` observes the fault.

`SpscConsumer.deliverWake` drains the doorbell with the native nonblocking read and, on `.woke`, delivers the pump
`LeanIn.Task.Item` through the common `WakeTarget.ownerPush` route once. A doorbell drain retries `EINTR` within
the same fixed three-attempt bound and treats persistent `EINTR` as a sticky fault. A refusal is reported as
`.ownerRefused` and a route without an owner push as `.noOwnerRoute`; the shared `WakeTarget.fallback` is never
invoked for pinned work, so no shared worker executes a pinned continuation. This handoff module does not claim
nonblocking dual-mode executor integration (scheduler condition variable plus native poll), `PinnedConn` or
executor stop integration, or a wait-free lifecycle; that integration is deferred to separate roadmap work (I217),
and the module makes no sub-microsecond end-to-end dispatch claim.

## Explicit slow-path boundaries

- **Full:** `tryOffer` reports `.full` with the caller's borrowed item untouched, changes no slot or counter, and
  issues no wake. There is no producer-parking primitive and no `wasFull` flag in the ring; full-queue task parking
  and space registration remain a caller/executor slow path with the blocked item at the front of the caller's FIFO.
- **Close:** `SpscProducer.close` is a producer-serialized admission cut. The first call transitions the phase from
  open to closing, claims the armed bit preserving the tail, kicks the doorbell when it was armed even if the ring
  is empty, and reports `.cut`; the armed-bit claim is a producer-serialized compare-exchange slow path that
  converges in at most two passes under exclusive ownership, and the kick uses the same fixed three-attempt bound; a
  second call reports `.alreadyCut` without changing state. Later offers report
  `.closed` and accepted items remain observable in FIFO order through `tryTake` and `drain`; the sole consumer
  releases the phase from closing to closed after observing an empty ring under closing.
- **Cancel:** `SpscProducer.cancel` applies the same first-cut transition and also sets the cancelled flag, observed
  by `SpscRing.isCancelled`; it reports `.cut` on the first cut, `.alreadyCut` with no state change on a later call,
  `.wrongOwner` on owner mismatch, and `.wakeFailed` on a stuck fault. Accepted items stay queued and are retired in
  order by the sole consumer; no foreign thread removes a slot.
- **Drain:** `SpscConsumer.drain` is a nonblocking slow path that loops `tryTake`, returns accepted items in FIFO
  order as `.drained`, and ends when the ring reports `.closed`; while the ring is still open and empty it returns
  the items moved so far without spinning, and a wrong owner reports `.wrongOwner`.
- **Ticket settlement:** the hot path has no per-item ticket, `Join`, child `Cancel`, waiter, or result cell, and a
  recycled slot index is never a ticket. A caller that needs a durable per-item outcome uses a separate one-shot
  multi-threaded cell outside the ring.

## Native representation and lifetime

Each endpoint and the ring is an opaque external Lean object with no constructor, projection, or public field; the
class registers a non-null, empty `foreach`, and every shell is marked multi-threaded at creation. The native shim
is `c/lane_handoff_spsc.c`. Shells share a native reference count on the ring; the last shell finalizer runs at
quiescence, drops every residual queued payload exactly once, closes the doorbell descriptor, and frees the slots
and ring. The class is registered once with `pthread_once` and does not depend on libuv.

`new` and the attach operations return Lean `IO` results; operations on existing objects use `BaseIO`. The
nullary-only result inductives (`SpscOffer`, `SpscCut`, `SpscArm`, `SpscWakeDrain`, `SpscWakeDispatch`,
`ClosePhase`) cross the native boundary as unboxed `uint8_t` tags in declaration order, and the payload-bearing
inductives (`SpscAttach`, `SpscTake`) are boxed. No operation returns a NULL Lean object.
-/

namespace LeanIn.Runtime.LaneHandoff

/-- An opaque bounded single-producer/single-consumer ring. It is created by `SpscRing.new` and has no public
constructor, projection, or field. -/
opaque SpscRing : Type

/-- An opaque exclusive producer endpoint attached to one ring with a fixed owner id. -/
opaque SpscProducer : Type

/-- An opaque exclusive consumer endpoint attached to one ring with a fixed owner id. -/
opaque SpscConsumer : Type

/-- Attach result: one producer and one consumer per ring, with the owner id fixed at attach. -/
inductive SpscAttach (ep : Type) where
  /-- The endpoint was attached with the supplied owner id. -/
  | attached (endpoint : ep)
  /-- This side of the ring already has an endpoint. -/
  | alreadyAttached
  /-- The ring has already cut admission by close or cancel. -/
  | closed

/-- Offer result. `.accepted` means the payload was published and either no wake was owed or a durable kick is
installed in the ring doorbell. Every pre-publication refusal (`.full`, `.closed`, `.wrongOwner`) leaves the
caller's borrowed payload untouched: no retain, no multi-threaded mark, and no drop. -/
inductive SpscOffer where
  | accepted
  | full
  | closed
  | wrongOwner
  /-- For the publication that itself fails its claimed doorbell kick: the payload was marked, retained once, and
  published, and the ring owns that one reference; the ring is faulted with its phase set to closing, and the caller
  must not retry that offer as refused. A later offer on an already-faulted ring reports `.wakeFailed` before
  publication with the caller's borrow untouched (no retain, no multi-threaded mark, no drop). -/
  | wakeFailed
deriving Inhabited, BEq, Repr

/-- Admission-cut result of `SpscProducer.close` and `SpscProducer.cancel`. -/
inductive SpscCut where
  /-- The first open-to-closing cut was applied, with no wake owed or a durable kick installed. -/
  | cut
  /-- Admission was already cut by an earlier close or cancel; nothing changed. -/
  | alreadyCut
  | wrongOwner
  /-- The first open-to-closing cut was applied, but a claimed doorbell kick failed; the sticky fault is set, the
  ring is faulted and closing, and the call cannot report a successful cut. -/
  | wakeFailed
deriving Inhabited, BEq, Repr

/-- Take result. `.item` moves the ring's single owned reference out without an extra increment or decrement. -/
inductive SpscTake (α : Type) where
  | item (value : α)
  | empty
  | closed
  | wrongOwner

instance : Inhabited (SpscTake α) := ⟨.empty⟩

/-- Arm result. `.armed` means the consumer is registered as the sole wakee; `.drain` means work is visible or
became visible and the consumer must drain before arming again. -/
inductive SpscArm where
  | armed
  | drain
  | closed
  | wrongOwner
  /-- The ring has a sticky doorbell fault; the consumer must not rely on the doorbell. -/
  | wakeFailed
deriving Inhabited, BEq, Repr

/-- Nonblocking doorbell drain result. -/
inductive SpscWakeDrain where
  | noWake
  | woke
  | wrongOwner
  /-- The doorbell is faulted and no kick was pending. -/
  | wakeFailed
deriving Inhabited, BEq, Repr

/-- Owner-route wake delivery result. The shared `WakeTarget.fallback` is never invoked for pinned work. -/
inductive SpscWakeDispatch where
  | noWake
  | ownerAccepted
  | ownerRefused
  | noOwnerRoute
  | wrongOwner
  /-- The doorbell is faulted; no prompt was delivered and neither owner push nor fallback was called. -/
  | wakeFailed
deriving Inhabited, BEq, Repr

/-- Drain result: queued accepted items in FIFO order, or a misuse refusal. -/
inductive SpscDrain (α : Type) where
  | drained (items : List α)
  | wrongOwner

instance : Inhabited (SpscDrain α) := ⟨.wrongOwner⟩

namespace SpscRing

/-- Allocate a ring of `capacity` slots. `capacity` must be positive, a power of two, and less than `2^62`;
violations are refused with a typed `IO.Error.userError` naming the constraint. The doorbell is created during
allocation and a creation failure is a typed `IO.Error.userError`. The shell is marked multi-threaded at creation.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_spsc_new"] opaque new (capacity : UInt64) : IO SpscRing

/-- Attach the ring's single producer endpoint with the fixed `owner` id. A duplicate attachment reports
`.alreadyAttached`, an attachment after a close or cancel cut reports `.closed`, and an allocation failure is a
typed `IO.Error.userError`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_spsc_attach_producer"] opaque attachProducer (r : @& SpscRing) (owner : UInt64) :
  IO (SpscAttach SpscProducer)

/-- Attach the ring's single consumer endpoint with the fixed `owner` id. A duplicate attachment reports
`.alreadyAttached`, an attachment after a close or cancel cut reports `.closed`, and an allocation failure is a
typed `IO.Error.userError`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
@[extern "np_spsc_attach_consumer"] opaque attachConsumer (r : @& SpscRing) (owner : UInt64) :
  IO (SpscAttach SpscConsumer)

/-- The current monotone admission phase: `open`, `closing`, or `closed`. A scalar observation.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_phase"] opaque closePhase (r : @& SpscRing) : BaseIO ClosePhase

/-- An observational snapshot of the queued item count, computed from the published counters.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_queued"] opaque queuedCount (r : @& SpscRing) : BaseIO UInt64

/-- Whether a cancel cut has been applied. Set only by the first `SpscProducer.cancel`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_cancelled"] opaque isCancelled (r : @& SpscRing) : BaseIO Bool

/-- Whether the sticky doorbell fault is set after a genuine kick or drain failure.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_wake_failed"] opaque wakeFailed (r : @& SpscRing) : BaseIO Bool

end SpscRing

namespace SpscProducer

/-- **Borrowed offer.** On `.accepted`, C marks a non-scalar payload multi-threaded and retains it once before the
release publication. On `.full`, `.closed`, and `.wrongOwner`, C neither retains, marks, nor drops the borrow. On
`.wakeFailed` from the publication that itself fails its claimed doorbell kick, the payload was already marked,
retained once, stored, and published, so the ring owns one reference on it and the ring phase is closing; the caller
must not retry that offer as refused. A later offer on an already-faulted ring reports `.wakeFailed` before
publication, with the caller's borrow untouched: C neither retains, marks, nor drops it. The single producer endpoint
is serialized: a caller does not overlap calls on the same producer endpoint. The offer is fixed-step under
exclusive producer ownership: one publication exchange and, when an armed bit is claimed, at most three
nonblocking doorbell write attempts.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_try_offer"] opaque tryOffer {α : Type} (p : @& SpscProducer) (owner : UInt64)
  (item : @& α) : BaseIO SpscOffer

/-- Producer-serialized graceful close: the first call cuts admission, claims the armed bit telling a waiting
consumer even when the ring is empty, and reports `.cut`; later calls report `.alreadyCut` without changing state.
Accepted items remain takeable in FIFO order.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_close"] opaque close (p : @& SpscProducer) (owner : UInt64) : BaseIO SpscCut

/-- Producer-serialized cancel: the first call cuts admission, sets the cancelled flag, and tells a waiting
consumer even when the ring is empty; the sole consumer retires accepted items in order. A later call reports
`.alreadyCut` without changing state.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_cancel"] opaque cancel (p : @& SpscProducer) (owner : UInt64) : BaseIO SpscCut

end SpscProducer

namespace SpscConsumer

/-- **Move one item out.** `.item` transfers the ring's owned reference without an extra increment or decrement;
`.empty` means the ring is open and empty; `.closed` means the ring is closed and drained, releasing the phase to
closed when the consumer observes closing and empty; `.wrongOwner` is an owner mismatch checked before any slot or
counter access. The take makes at most two loop passes under exclusive consumer ownership.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_try_take"] opaque tryTake {α : Type} (c : @& SpscConsumer) (owner : UInt64) :
  BaseIO (SpscTake α)

/-- Register the consumer's one wake edge. The CAS reserves `(head, unarmed) -> (head, armed)`: a visible item or
moved tail reports `.drain`, an already-armed empty word reuses the live registration as `.armed`, a closing or
closed empty ring releases to closed and reports `.closed`, and a sticky fault reports `.wakeFailed`. Only the
exchange that claims the armed bit issues a durable nonblocking doorbell kick. The arm CAS loop converges in at
most two passes under exclusive consumer ownership, and an arm issues no doorbell write.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_arm"] opaque arm (c : @& SpscConsumer) (owner : UInt64) : BaseIO SpscArm

/-- Nonblocking read of the durable doorbell. One binary coalesced kick consumes as `.woke`; with no pending kick,
a sticky fault reports `.wakeFailed` and otherwise `.noWake`; an owner mismatch reports `.wrongOwner`. The doorbell
read retries `EINTR` within the same fixed three-attempt bound and treats persistent `EINTR` as a sticky fault.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[extern "np_spsc_try_drain_wake"] opaque tryDrainWake (c : @& SpscConsumer) (owner : UInt64) :
  BaseIO SpscWakeDrain

private partial def drainLoop {α : Type} (c : @& SpscConsumer) (owner : UInt64) (acc : List α) :
    BaseIO (SpscDrain α) := do
  match (← tryTake (α := α) c owner) with
  | .item value => drainLoop c owner (value :: acc)
  | .empty => pure (.drained acc.reverse)
  | .closed => pure (.drained acc.reverse)
  | .wrongOwner => pure .wrongOwner

/-- **Slow-path drain.** Nonblocking: loops `tryTake` and returns accepted items in FIFO order as `.drained` once
the ring reports `.closed`; while the ring is still open and empty it returns the items moved so far without
spinning. An owner mismatch reports `.wrongOwner`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def drain {α : Type} (c : @& SpscConsumer) (owner : UInt64) : BaseIO (SpscDrain α) :=
  drainLoop c owner []

/-- **Slow-path wake delivery.** Drains the doorbell once; on `.woke` delivers the pump prompt through the common
`WakeTarget.ownerPush` route only. An accepted push reports `.ownerAccepted`, a refused push reports
`.ownerRefused`, and a target with no owner push reports `.noOwnerRoute`; the shared `WakeTarget.fallback` is never
invoked for pinned work. A faulted doorbell reports `.wakeFailed` without calling any route, and an owner mismatch
reports `.wrongOwner`.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def deliverWake (c : @& SpscConsumer) (owner : UInt64) (target : @& WakeTarget)
    (item : LeanIn.Task.Item) : BaseIO SpscWakeDispatch := do
  match (← tryDrainWake c owner) with
  | .wrongOwner => pure .wrongOwner
  | .noWake => pure .noWake
  | .wakeFailed => pure .wakeFailed
  | .woke =>
      match target.ownerPush with
      | some push =>
          match (← push item) with
          | .accepted => pure .ownerAccepted
          | .refused => pure .ownerRefused
      | none => pure .noOwnerRoute

end SpscConsumer

end LeanIn.Runtime.LaneHandoff
