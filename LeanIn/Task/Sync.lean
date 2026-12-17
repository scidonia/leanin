module

public import Std
public import LeanIn.Task.Basic


public import Std.Sync.Mutex
public section
/-!
# Async synchronisation: a mutex, a semaphore, a bounded channel and a wait group

`docs/interface.md` §4: the task layer needs synchronisation primitives that park a *computation* without
parking the carrier. Four live here — an async mutex, an async semaphore, a bounded channel and an
outstanding-work wait group — behind the surface the interface fixes: awaiting operations are `Async`, and
operations that cannot park are `IO`.

**The mechanism is the task layer's own, and the one idea it turns on is that a wake is a hint, never a
hand-off.** A `Semaphore` is an arbitrary-precision permit count plus a waiter-node list, a `Mutex` is a
semaphore of one permit, and a `Channel` is a bounded FIFO ring with sender and receiver waiter-node lists —
all in the native sync core (`c/sync_core.c`), each under its own pthread mutex and behind private extern
bindings.
An operation that cannot be served parks a native waiter node carrying a descriptor for the waiting computation:
a prebuilt deferred retry item for the semaphore and mutex, and a fresh `Join` cell for the channel and wait
group. The retry re-enters the same step through `Ctx.rebind`, so it is a step stamped with the waiting
computation's own token. A `release` — and a `recv` that frees room, or a `send` that fills a slot — takes the
**whole** waiter list it could satisfy, clears it in the critical section, and delivers each taken waiter
*outside* the lock; the woken waiter re-checks the state and, if it is still not satisfied, registers a **fresh**
waiter and parks again. So a wake transfers nothing, and a wake that `Item.fire` skips — because the waiter's
token was set meanwhile — is a no-op: no permit moved, no message left the queue, and the cancelled waiter is
never a holder. A channel waiter is the exception in one respect: because its operation has a public result to
lose to a carrier stop, its `.closed` settlement is pre-registered with the owner-keyed close hook and every
retry — from a wake or from a second-check observation — is committed through the same registration, so the
retry's own state commit and the stop's closed item cannot both settle it.

**Why not adapt the stock shapes.** Both stock shapes hand what a waiter asked for to that waiter
*irrevocably*: `Std.Semaphore.release` dequeues a waiter and resolves the promise it parked on
(`Std/Sync/Semaphore.lean:76-87`), so a permit is gone whether or not the waiter ever runs again;
`Std.Channel.recv` dequeues the message into the task it returns (`Std/Sync/Channel.lean:542-546`), before any
awaiter is resumed. Our cancellation gate is `Item.fire` (`LeanIn/Task/Basic.lean:99-100`), and it skips a
cancelled computation's step — but it cannot un-resolve a promise or re-enqueue a dequeued message, so a waiter
whose token is set between the hand-off and the resumed step consumes a permit or a message and is never
granted it. That is the law a waiter must not violate: **a cancelled waiter is granted nothing and consumes
nothing.** The adapter route is rejected for exactly that reason; the mechanism above is what satisfies the
law, because the wake is revocable.

**Cancellation, per primitive.** A mutex or semaphore waiter's retry is stamped with the waiter's token by
`ctx.resume`, so `Item.fire` skips it; a semaphore waiter's native node is unlinked by its cancellation watcher
(a wait-group waiter's entry is dropped by a later walk over its Lean list). It was never granted anything, so a
cancelled acquirer consumes no permit and is never a holder. A channel sender's value enters
the queue only inside the sender's own step, and a receiver's dequeue only inside the receiver's own step, so a
cancelled sender enqueues nothing and consumes no slot and a cancelled receiver consumes no message. A cancelled
waiter's wake is still delivered when a release has already taken its node (a taken cell is resolved, or its
retry item enqueued), but its step is skipped, which is a no-op precisely because nothing was transferred. A
channel waiter may also carry a pre-registered owner-lane `.closed` settlement; that item is stamped with the
same token, so a cancellation makes it a skip rather than a settlement, and the native cancel watcher unlinks
the waiter node and retires the registration outside the core
lock. A sync waiter is a *computation*, not a leaf registration — its wake is produced by another computation's
step on the carrier — so `Runtime.pending` does not count a parked lock waiter. A channel waiter's owner-keyed
close item is the one registration beside it: every retry after registration (from a wake or a second-check
observation) commits through it, and the stop section takes it only when no such retry did.

**Close, drain, and outstanding work.** A channel can be closed: later sends are refused with a visible `SendResult.closed`, queued values stay readable,
a receiver drains them and then observes `RecvResult.closed` (never an inference from a value's absence), and
every parked sender or receiver whose executor still accepts pinned work is woken so none stays parked; one
whose owner's executor has closed admission is settled `.closed` by the item it registered before parking,
placed on that owner's lane by the stop section. That item cancels the stopped waiter's native node under the
core lock, which unlinks it once when parked, and its retry is never enqueued.
`close` is idempotent. A `WaitGroup` counts outstanding work with `add`/`done` and parks a `wait` computation
until the count reaches zero, built from the same waiter list rather than a new scheduler mechanism. `close` and
`done` are plain `IO` with no step context, so their wakes take each waiter's captured route: a channel waiter
commits its retry through the owner-keyed close hook it registered, a waiter that recorded an owner but no hook
goes to that owner's foreign-safe pinned lane, and a waiter that recorded neither uses its captured **shared**
route — the inject, per `docs/interface.md` §3's off-owner push rule. A wake issued by a served `send` or
`recv`, or by `trySend`/`tryRecv`, likewise commits each channel waiter's retry through its registration and
otherwise uses the caller's own route; `release` has no owner-keyed waiters and keeps the delivering step's
route.

**What the interface promises, and what it deliberately does not.**

* **No fairness or priority.** The order in which waiters are admitted is unspecified, and the order in which a
  mutex's sections are taken is unspecified (`docs/interface.md` §5). The wake is broadcast (every parked
  waiter is resolved) and the waiters re-acquire in whatever order the carrier serves their steps; nothing here
  may be read as promising an order.
* **No RAII guard.** The mutex is an explicit `lock`/`unlock` pair. Lean has no drop hook that could release, so
  a guard would silently never release; guarding a value is the caller's business.
* **No owner or reentrancy check.** A mutex is a one-permit semaphore. It is not reentrant, and an `unlock` by a
  computation that did not `lock` is a defect this layer does not detect.
* **Capacity zero is refused, loudly.** A channel that can hold no value serves no sender, and a rendezvous
  between one sender and one receiver needs a different shape than a buffer; `Channel.new` throws and names the
  capacity rather than hand back a channel that can never be used.
* **A critical section is code, not a wait.** The channel, semaphore and mutex keep their ring, closed bit,
  permit count and waiter nodes in the native sync core, where every state transition is one short native lock
  transaction and no Lean effect runs under that lock; the wait group keeps its count and Lean waiter list
  under a `Std.Mutex`. A native slow park path takes the native lock only to read the private `Cancel.isSet`
  with an acquire load of the atomic cancellation flag (the release store `Cancel.set` writes) and to run the
  readiness check or the park transaction; it unlocks before any continuation, wake, `OwnerStop` call or
  allocation. Nothing parks under a critical section.

**The bound is the caller's.** `Channel.new` takes its capacity as an argument, like `BlockingPool.new`'s width,
because the runtime has no configuration surface and a default bound would be an unstated policy. `send` parks
until there is room — that is the back-pressure — and `recv` parks until there is a message.
-/

namespace LeanIn.Task.Sync

/-- **A parked computation's cell, and the token that decides whether it is still wanted.** The cell is the
waiter's own fresh `Join`; a wake resolves it, and the continuation registered on it re-enters the operation's
step. The token is the waiting computation's, so a step enqueued after a cancellation is skipped by
`Item.fire`.

`ownerWake` is the **recorded-owner route** the registering runtime step captured (`Ctx.ownerWake?`): the
foreign-safe push into the recorded owner's pinned lane, which a waker that does not own that carrier may use.
A channel waiter records it as the fallback for a context that captured no close hook, so a served
`send`/`recv`, a `trySend`/`tryRecv` or `close` delivers its retry to its owner; the wait group's waiters leave it
`none`.

`resumeShared` is the waiting computation's **shared** route, the fallback for a waiter that recorded no owner.
The operations that wake a waiter from a step (`release`, a served `send` or `recv`) use that step's own route;
`Channel.close` and `WaitGroup.done` are plain `IO` with no step context, so they wake through this captured
route instead — the inject, whose push unparks a parked waiter under its own lock. A wake transfers nothing
either way.

`stopCap` and `stopId` are a channel waiter's **owner-keyed close settlement**: a `send` or `recv` that parks
registers the operation's `.closed` before its native node can become visible, so a stop that takes the
registration places that settlement on the waiter's own lane. A normal wake commits the retry through the same
registration, which is the one arbitration that decides whether the retry or the closed item runs; a refused
commit enqueues nothing because the stop already owns the settlement. -/
structure Waiter where
  /-- The cell this waiter parks on. A wake resolves it; resolving it transfers nothing. -/
  wake : Join Unit
  /-- The recorded owner's foreign-safe wake route, when the registering step had one; `none` keeps this
  operation's caller/shared fallback. The route reports the executor's admission decision: `refused` means the
  recorded owner's executor has stopped accepting pinned work, so the retry has no carrier left to run it. -/
  ownerWake : Option (Item → BaseIO Sched.Executor.PinnedAdmission)
  /-- The waiting computation's shared route, for a wake issued by an `IO` operation with no step context. -/
  resumeShared : Item → BaseIO Unit
  /-- The waiting computation's cancellation token, read when the entry is pruned. -/
  token : Cancel
  /-- **The owner-keyed close hook a channel waiter registered its closed settlement with**, when the
  registering step had one. The channel's send and receive steps register a closed item before the native node
  can become visible, so a carrier stop that takes the registration places the operation's public `.closed` on
  its own owner lane; this field is what the normal wake uses to commit its retry item through the same
  registration. The wait group's waiters leave it `none`, and so does a channel waiter registered under a
  context built outside the runtime. -/
  stopCap : Option (Sched.Executor.OwnerStop Item) := none
  /-- The registration number of this waiter's pre-registered closed item, when `stopCap` is present. A normal
  wake and a second-check observation both commit a retry through it, so the retry's own state commit and the
  stop's closed item arbitrate over one settlement; the cancellation watcher also cancels this registration
  when it cancels the waiter's native node. -/
  stopId : Option Nat := none
  /-- The `Cancel.watch` registration for this parked entry, when it was registered under a cancellable token.
  The matching normal wake or removal unwatches it. -/
  watchId : Option Nat := none

/-- **A parked semaphore or mutex waiter**: the one-shot retry the wait registers, its cancellation token, and
its single native-node cancellation watch. The native node's PREPARING/PARKED/TAKEN/CANCELLED state is the
one-shot authority deciding whether the retry item is delivered by a release or the node is unlinked by
cancellation; the descriptor itself is an opaque owned object to the native core. -/
private structure SemWaiter where
  /-- The deferred retry item built once when the waiter parks; a release delivers it on its own `push`. -/
  retry : Item
  /-- The waiting computation's cancellation token, read when a released descriptor is retired. -/
  token : Cancel
  /-- The native-node `Cancel.watch` registration; the matching release or cancellation watcher retires it. -/
  watchId : Nat

/- The private native sync-core bindings. The shells, the channel ring, the semaphore permit count and the
waiter nodes live in `c/sync_core.c`; the names and result shapes here follow the compiler's C ABI, and no
binding is exported from `LeanIn`. -/
namespace Native

/-- The native state behind a `Channel`: a pthread mutex, the bounded FIFO ring, the closed bit and the
intrusive sender and receiver waiter lists. -/
private opaque ChanCore : Type

/-- The native state behind a `Semaphore` (and a one-permit `Mutex`): a pthread mutex, an arbitrary-width
permit count and one intrusive waiter list. -/
private opaque SemCore : Type

/-- The shell behind a parked operation's native waiter node. -/
private opaque WaitNode : Type

/-- The fast result of one native send attempt. `sentWake` carries this operation's own detached receiver
batch. -/
private inductive ChanSendFast where
  | closed
  | sentNoWake
  | full
  | sentWake (wakees : List Waiter)

/-- The fast result of one native receive attempt. A value result carries this operation's own detached sender
batch when one was taken. -/
private inductive ChanRecvFast (α : Type) where
  | valueNoWake (value : α)
  | valueWake (value : α) (wakees : List Waiter)
  | empty
  | closed

private instance : Nonempty ChanSendFast := ⟨.closed⟩
private instance {α : Type} : Nonempty (ChanRecvFast α) := ⟨.empty⟩

/-- Allocate a channel core for `capacity`, refusing zero. Allocation failure is a typed `IO.Error`. -/
@[extern "np_sync_chan_new"] private opaque chanNew (capacity : Nat) : IO ChanCore

/-- The idempotent teardown tombstone: drain the ring and waiter lists once and free nothing of the shell. -/
@[extern "np_sync_chan_destroy"] private opaque chanDestroy (c : @& ChanCore) : BaseIO Unit

/-- One native send attempt. The borrowed value is marked and retained only when the send enqueues it; a full
or closed channel leaves the borrow untouched. -/
@[extern "np_sync_chan_try_send"] private opaque chanTrySend {α : Type} (c : @& ChanCore)
  (v : @& α) : BaseIO ChanSendFast

/-- One native receive attempt, moving one owned value out and detaching all parked senders on success. -/
@[extern "np_sync_chan_try_recv"] private opaque chanTryRecv {α : Type} (c : @& ChanCore) :
  BaseIO (ChanRecvFast α)

/-- Close the channel: idempotent, detaching both waiter lists into this call's own batch on the first close. -/
@[extern "np_sync_chan_close"] private opaque chanClose (c : @& ChanCore) : BaseIO (List Waiter)

/-- Take the native core lock for the slow park path. -/
@[extern "np_sync_chan_lock"] private opaque chanLock (c : @& ChanCore) : BaseIO Unit

/-- Release the native core lock taken by `chanLock`. -/
@[extern "np_sync_chan_unlock"] private opaque chanUnlock (c : @& ChanCore) : BaseIO Unit

/-- Read-only send readiness under the core lock: `0` full/open, `1` closed, `2` room. -/
@[extern "np_sync_chan_send_ready_locked"] private opaque chanSendReadyLocked (c : @& ChanCore) :
  BaseIO UInt8

/-- Read-only receive readiness under the core lock: `0` empty/open, `1` closed, `2` value. -/
@[extern "np_sync_chan_recv_ready_locked"] private opaque chanRecvReadyLocked (c : @& ChanCore) :
  BaseIO UInt8

/-- Park a sender node under the core lock: `0` linked, `1` cancelled/destroyed, `2` closed. -/
@[extern "np_sync_chan_park_send_locked"] private opaque chanParkSendLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8

/-- Park a receiver node under the core lock: `0` linked, `1` cancelled/destroyed, `2` closed. -/
@[extern "np_sync_chan_park_recv_locked"] private opaque chanParkRecvLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8

/-- Attach the owned immutable waiter descriptor to a `PREPARING` node under the core lock. Returns `1` when
stored; on any refusal the handed descriptor is dropped once and `0` is returned. -/
@[extern "np_sync_chan_attach_node"] private opaque chanAttachNode
  (c : @& ChanCore) (node : @& WaitNode) (waiter : Waiter) : BaseIO UInt8

/-- Cancel a node under the core lock, returning the removed waiter descriptor when it was parked. -/
@[extern "np_sync_chan_cancel_node"] private opaque chanCancelNode
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO (Option Waiter)

/-- Allocate a semaphore core with `permits` available, preserving the full width of the Lean `Nat`.
Allocation failure is a typed `IO.Error`. -/
@[extern "np_sync_sem_new"] private opaque semNew (permits : Nat) : IO SemCore

/-- The idempotent teardown tombstone: detach the waiter list and drop the permit storage once. -/
@[extern "np_sync_sem_destroy"] private opaque semDestroy (s : @& SemCore) : BaseIO Unit

/-- One native try-acquire: `1` acquired (count -1), `0` none. -/
@[extern "np_sync_sem_try_acquire"] private opaque semTryAcquire (s : @& SemCore) : BaseIO UInt8

/-- Return one permit and detach the whole waiter list into this call's own batch. -/
@[extern "np_sync_sem_release"] private opaque semRelease (s : @& SemCore) : BaseIO (List SemWaiter)

/-- Take the native core lock for the slow park path. -/
@[extern "np_sync_sem_lock"] private opaque semLock (s : @& SemCore) : BaseIO Unit

/-- Release the native core lock taken by `semLock`. -/
@[extern "np_sync_sem_unlock"] private opaque semUnlock (s : @& SemCore) : BaseIO Unit

/-- Try one permit under the core lock: `1` acquired (count -1), `0` none. -/
@[extern "np_sync_sem_try_acquire_locked"] private opaque semTryAcquireLocked
  (s : @& SemCore) : BaseIO UInt8

/-- Park or serve under the core lock: `0` linked as PARKED, `1` cancelled/destroyed, `2` permit served
(count -1). -/
@[extern "np_sync_sem_park_locked"] private opaque semParkLocked
  (s : @& SemCore) (node : @& WaitNode) : BaseIO UInt8

/-- Attach the owned immutable waiter descriptor to a `PREPARING` node under the core lock. Returns `1` when
stored; on any refusal the handed descriptor is dropped once and `0` is returned. -/
@[extern "np_sync_sem_attach_node"] private opaque semAttachNode
  (s : @& SemCore) (node : @& WaitNode) (waiter : SemWaiter) : BaseIO UInt8

/-- Cancel a node under the core lock, returning the removed waiter descriptor when it was parked. -/
@[extern "np_sync_sem_cancel_node"] private opaque semCancelNode
  (s : @& SemCore) (node : @& WaitNode) : BaseIO (Option SemWaiter)

/-- Allocate an empty `PREPARING` waiter-node shell. -/
@[extern "np_sync_node_new"] private opaque nodeNew : IO WaitNode

/-- Drop a node's owned waiter descriptor once if still attached; idempotent and unlinks a linked node. -/
@[extern "np_sync_node_destroy"] private opaque nodeDestroy (node : @& WaitNode) : BaseIO Unit

end Native

/-- Whether `w` is the registration `id` on token `c`. Tokens' watch tables number independently, so both the
token identity and the watch id are compared. -/
private def matchesWatch (w : Waiter) (c : Cancel) (id : Nat) : Bool :=
  w.watchId == some id && Cancel.id w.token == Cancel.id c

/-- Remove the entry matching `(c, id)` from a waiter list, keeping the rest in order and returning the removed
entry when one was present. -/
private def removeWatchOne (ws : List Waiter) (c : Cancel) (id : Nat) :
    List Waiter × Option Waiter :=
  ws.foldr (fun w acc =>
    if matchesWatch w c id then
      match acc.2 with
      | none => (acc.1, some w)
      | some _ => acc
    else (w :: acc.1, acc.2)) ([], none)

/-- What a parking operation's final lock-time check decided. -/
private inductive ParkOutcome where
  | served
  | cancelled
  | parked

/-- **The route one wake takes, with the executor's refusal observed at the wake.** A refused owner wake means
the recorded owner's executor has stopped accepting pinned work: the waiter's retry was not enqueued, and it has
no carrier left to run it. The wake is issued after the operation committed its state transition — the channel
enqueue is the acceptance point, and a receive's dequeue is its value delivery — so the refused notice belongs
to that waiter's stopped executor and never turns the issuing operation into a failure. The fallback is the
delivering step's own route for a waiter that recorded no owner. -/
private def wakeRoute (fallback : Item → BaseIO Unit) (w : Waiter) : Item → BaseIO Unit :=
  match w.ownerWake with
  | some route =>
      fun it => do
        match ← route it with
        | .accepted => pure ()
        | .refused  => pure ()
  | none => fallback

/-- **Commit one settlement on the origin the settling step is firing on.** `Ctx.matchesCurrentOwnerStop` alone
decides: `some true` means the current firing identity *is* the waiter's lane and the runtime registered the
settling thread as that lane, so the commit takes that lane alone (`commitOwner`) and issues no broadcast;
`some false` is a known foreign lane or a settling thread the runtime did not register as the waiter's lane, and
`none` means the context carries no current identity at all. Both foreign outcomes take the ordinary commit,
which makes the lane ready and wakes a parked owner. A settlement made with no step context is foreign too. The
commit target is always the waiter's own stored capability; `ctx.ownerStop` is never used to infer an owner
origin, and
neither is the writable `Ctx.worker`. The one-shot arbitration is the same on every origin. -/
private def commitSettlement (stepCtx : Option Ctx) (cap : Sched.Executor.OwnerStop Item)
    (id : Nat) (it : Item) : BaseIO Sched.Executor.PinnedAdmission :=
  match stepCtx with
  | some ctx => do
      match ← Ctx.matchesCurrentOwnerStop ctx cap with
      | some true  => Sched.Executor.OwnerStop.commitOwner cap id it
      | some false => Sched.Executor.OwnerStop.commit cap id it
      | none       => Sched.Executor.OwnerStop.commit cap id it
  | none => Sched.Executor.OwnerStop.commit cap id it


/-- **The route a taken waiter's cell is delivered on when it carries an owner-keyed close hook.** The item the
join delivers is the waiter's own retry, so committing it through the registration is the arbitration between
that retry and the close: `accepted` retires the registration and queues the retry on the owner's lane, while
`refused` means the stop section has already retired it and placed the pre-registered closed item, so nothing is
enqueued here and the waking operation's committed result is untouched. The commit's origin is the settling
step's (`commitSettlement`), and a waiter without a capability keeps the previous owner/fallback route
(`wakeRoute`). -/
private def settleRoute (stepCtx : Option Ctx)
    (fallback : Item → BaseIO Unit) (w : Waiter) : Item → BaseIO Unit :=
  match w.stopCap, w.stopId with
  | some cap, some id =>
      fun it => do
        let _ ← commitSettlement stepCtx cap id it
        pure ()
  | _, _ => wakeRoute fallback w

/-- **Resolve every taken waiter, outside the state lock**, on its own settlement route when it carries one and
on `push` otherwise. The list has already been cleared from the primitive's state, so a resolution here only
*delivers* — running a continuation while holding the state lock would nest locks. `resolveFirst` because a
wake is a hint and a second one for the same cell is not a defect.

`push` is the **delivering step's own route**, and it is why the operations that call this take one: for a
waiter registered outside the runtime, a delivery is an item on the route of the worker that runs the step that
delivers it, so the push is owner-made and a parked waiter is not written to from another thread. A waiter that
recorded an owner takes its own captured settlement route instead (`settleRoute`), because the delivering step
may run on another carrier. `stepCtx` is that delivering step's context: `Ctx.matchesCurrentOwnerStop` alone
decides whether the commit takes the waiter's lane alone or the foreign path, and a context with no current
identity takes the foreign path. An `IO` wake with no step context passes `none` (`wakeAllShared`). -/
private def wakeAll (stepCtx : Option Ctx) (push : Item → BaseIO Unit)
    (ws : List Waiter) : IO Unit :=
  for w in ws do
    match w.watchId with
    | some id => Cancel.unwatch w.token id
    | none    => pure ()
    Join.resolveFirst w.wake (settleRoute stepCtx push w) ()

/-- **Wake every taken waiter on its own captured route.** For an operation with no step context —
`Channel.close` and `WaitGroup.done` — a channel waiter commits its retry through the owner-keyed close hook it
registered, with the foreign origin because there is no settling step (`commitSettlement none`), and a waiter
with no such hook uses the route it captured: the recorded owner's foreign-safe pinned lane when it has one,
otherwise `resumeShared`, the route that may be pushed from a thread that owns no queue
(`docs/interface.md` §3). -/
private def wakeAllShared (ws : List Waiter) : IO Unit :=
  for w in ws do
    match w.watchId with
    | some id => Cancel.unwatch w.token id
    | none    => pure ()
    Join.resolveFirst w.wake (settleRoute none w.resumeShared w) ()

/-- Retire a removed waiter descriptor's cancellation watch when it carried one. A native cancel node has
already unlinked the parked entry; this clears the matching Lean watch-table entry. -/
private def retireWaiter (w : Waiter) : IO Unit := do
  match w.watchId with
  | some id => Cancel.unwatch w.token id
  | none    => pure ()

/-- **Give up a retry cell that was installed but never linked.** Resolving it empties its waiter list and
unwatches the cancellation registrations `Join.onReady` installed, with a push that discards the retry item
rather than running it. -/
private def abandonJoin (j : Join Unit) : IO Unit := do
  let _ ← Join.resolveFirst? j (fun _ => pure ()) ()

/-- **An async semaphore.** A native permit counter and waiter-node list under one pthread mutex, behind a
private native core handle; the operation steps and wake routes stay in Lean. -/
structure Semaphore where
  private mk ::
  private core : Native.SemCore

/-- **An async mutex**, as a semaphore of one permit. No guard, no owner check, not reentrant. -/
structure Mutex where
  private mk ::
  private core : Native.SemCore

/-- Retire a removed semaphore waiter's cancellation watch. A native cancel node has already unlinked the
parked entry; this clears the matching Lean watch-table entry. -/
private def retireSemWaiter (w : SemWaiter) : IO Unit :=
  Cancel.unwatch w.token w.watchId

/-- Cancel a semaphore waiter's native node and retire any descriptor it returned. Runs outside the native
core lock. -/
private def semCancelNode (core : Native.SemCore) (node : Native.WaitNode) : IO Unit := do
  let removed ← Native.semCancelNode core node
  match removed with
  | some w => retireSemWaiter w
  | none   => pure ()

/-- Cancel a semaphore waiter's native node and drop its attached descriptor. The node has not been linked
(or was refused by a concurrent cancel/destroy); destroying it drops any still-attached waiter once. -/
private def semCancelAndDropNode (core : Native.SemCore) (node : Native.WaitNode) : IO Unit := do
  semCancelNode core node
  Native.nodeDestroy node

/-- **The acquisition step**, and the retry a wake schedules. One native call tries to take a permit on the
fast path; if none is available the parking branch creates a native node and a single cancellation watch that
cancels it, builds the one deferred retry item the descriptor carries, attaches the descriptor, then takes the
core lock to read `ctx.cancel.isSet` (state → flag order) and either serve a permit that became available or
link the node as `PARKED`. The cancellation watch cancels the native node and grants nothing; a release unwatches
the node's watch and delivers the prebuilt retry on its own `push`, so a wake is a hint and only re-enters this
step. The node's one-shot state decides whether a release or a cancellation takes the descriptor. Every
continuation, wake, node drop and retry runs outside the native lock. -/
private partial def acquireSemStep (core : Native.SemCore)
    (k : Unit → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  if (← Native.semTryAcquire core) == 1 then
    k () ctx
  else
    -- The empty node is made before the lock, so no lock is taken while holding another.
    let node ← Native.nodeNew
    let remove : IO Unit := do
      semCancelNode core node
    match ← Cancel.watch ctx.cancel remove with
    | none =>
        -- Cancellation won before the node could link: its watcher ran synchronously, marking it cancelled.
        Native.nodeDestroy node
        pure ()
    | some watchId =>
        let retry : Item := Item.ofDeferred ctx (fun ctx' => acquireSemStep core k ctx')
        let waiter : SemWaiter :=
          { retry := retry, token := ctx.cancel, watchId := watchId }
        let attached ← Native.semAttachNode core node waiter
        if attached == 0 then
          Cancel.unwatch ctx.cancel watchId
          semCancelAndDropNode core node
        else
          Native.semLock core
          let cancelled ← ctx.cancel.isSet
          let parked ← if cancelled then pure 1 else Native.semParkLocked core node
          Native.semUnlock core
          if cancelled then
            Cancel.unwatch ctx.cancel watchId
            semCancelAndDropNode core node
          else if parked == 2 then
            Cancel.unwatch ctx.cancel watchId
            semCancelAndDropNode core node
            k () ctx
          else if parked == 0 then
            pure ()
          else
            Cancel.unwatch ctx.cancel watchId
            semCancelAndDropNode core node

/-- Take a permit if one is available, in one native call. -/
private def semTryAcquireCore (core : Native.SemCore) : IO Bool := do
  return (← Native.semTryAcquire core) == 1

/-- **Return a permit and deliver the whole waiter list as a hint.** The native call takes and clears the
waiter list in one transaction and returns this call's own detached batch; each taken waiter's cancellation
watch is retired and its prebuilt retry item delivered on `push`, outside the native lock. A woken waiter
re-checks the count, and a cancelled waiter's retry is skipped, so the wake transfers no permit. `push` is the
releasing step's own route. -/
private def semReleaseCore (core : Native.SemCore) (push : Item → BaseIO Unit) : IO Unit := do
  let ws ← Native.semRelease core
  for w in ws do
    Cancel.unwatch w.token w.watchId
    push w.retry

namespace Semaphore

/-- A semaphore with `permits` available, accepting zero and arbitrary-width `Nat` permit counts.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new (permits : Nat) : IO Semaphore := do
  let core ← Native.semNew permits
  return ⟨core⟩

/-- Request a permit, parking the computation while none is available.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def acquire (s : Semaphore) : Task.Async Unit :=
  ⟨fun k ctx => acquireSemStep s.core k ctx⟩

/-- Take a permit if one is available, without parking.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryAcquire (s : Semaphore) : IO Bool :=
  semTryAcquireCore s.core

/-- **Return a permit, and wake the whole waiter list as a hint.** The list is taken and cleared inside the
native transaction and delivered outside it; each woken waiter re-checks the count, and a woken waiter that
was cancelled consumes nothing. `push` is the *releasing step's* own route — the caller's `Async.push` — so
the retries this delivers land on the queue that step is running on, which is what makes the push owner-made.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def release (s : Semaphore) (push : Item → BaseIO Unit) : IO Unit :=
  semReleaseCore s.core push

end Semaphore

namespace Mutex

/-- A mutex is a semaphore of one permit.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new : IO Mutex := do
  let core ← Native.semNew 1
  return ⟨core⟩

/-- Acquire the mutex, parking the computation while it is held.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def lock (m : Mutex) : Task.Async Unit :=
  ⟨fun k ctx => acquireSemStep m.core k ctx⟩

/-- Release the mutex, delivering its waiters on `push` — the releasing step's own route. Explicit, because
there is no drop hook that could do it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def unlock (m : Mutex) (push : Item → BaseIO Unit) : IO Unit :=
  semReleaseCore m.core push

/-- Take the mutex if it is free, without parking.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryLock (m : Mutex) : IO Bool :=
  semTryAcquireCore m.core

end Mutex

/-- The representation behind a `Channel`: one native channel core.

The core owns a pthread mutex over a grow-on-demand bounded FIFO ring, the closed bit and the intrusive sender
and receiver waiter nodes; its logical capacity is a native `Nat` bound that is never eagerly allocated, and its
parked waiters are native nodes carrying immutable Lean `Waiter` descriptors. Private: the public `Channel` below
is the only type a caller sees. -/
private structure ChannelImpl (α : Type) where
  /-- The native core: ring, closed bit, waiter nodes and their one mutex. -/
  core : Native.ChanCore

/-- The operations behind a channel, kept in a private spec so the public type has no public eliminator: no
`cases` can reach the native core behind a channel. -/
private structure ChannelSpec where
  /-- The value's own type, at the channel's value argument. -/
  ty : Type → Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : (α : Type) → ChannelImpl α → ty α
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : (α : Type) → ty α → ChannelImpl α

private def channelSpecImpl : ChannelSpec where
  ty := ChannelImpl
  ofImpl := fun _ c => c
  toImpl := fun _ c => c

private opaque channelSpec : ChannelSpec := channelSpecImpl

/-- **A bounded channel.** The bound is the caller's argument; `cap = 0` is refused at `new`. A channel is held
and handed to the operations below: its representation is the private spec above, so a caller cannot construct a
channel, read its queue or its bound, or pattern-match it. -/
def Channel (α : Type) : Type := channelSpec.ty α

private def Channel.ofImpl {α : Type} (c : ChannelImpl α) : Channel α := channelSpec.ofImpl α c
private def Channel.toImpl {α : Type} (c : Channel α) : ChannelImpl α := channelSpec.toImpl α c

/-- The waiters whose tokens are not yet set, and those it dropped. Polymorphic in the monad so it can run
inside a critical section without a lift at the call site. Only the wait group keeps a Lean waiter list and
uses this sweep; the channel's and semaphore's native nodes are cancelled by `Cancel`'s watcher and detached by
the native core, which never inspects the cancellation token. -/
private def live {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] (ws : List Waiter) :
    m (List Waiter × List Waiter) := do
  let marked ← ws.mapM fun w => do
    let gone ← liftM (w.token.isSet : BaseIO Bool)
    return (w, gone)
  return (marked.filterMap fun p => if p.2 then none else some p.1,
          marked.filterMap fun p => if p.2 then some p.1 else none)

/-- **The waiter list, with a walk taken only when it has earned one.** `live` is the only thing that discovers a
cancelled waiter, and it walks the whole list with a per-element `token.isSet` read; calling it on every
operation would make parking `n` waiters O(n²). Instead the list is walked only when its length exceeds twice
`scanned`, the length it had at the previous walk, so a walk of length L is charged against at least L/2
registrations made since that previous walk and the total walk cost over any run stays linear in the number of
registrations. Between walks a cancelled waiter is left where it is, and that costs nothing: it is skipped by
`Item.fire` and consumes nothing (the module header), so the walk is garbage collection over list length and
never a correctness requirement. A list that stops growing is not walked again — no walk can
find what it cannot see, and the next operation that takes and clears the list resets it.

`len` is the list's own length, carried in the state and kept equal to `ws.length`: the comparison here runs on
every operation, and reading `List.length` would walk the list to decide whether to walk it. The result is `some`
with the walked list, the waiters that walk dropped, and the walked length only when the walk was taken, and
`none` when it was not — so the common operation allocates nothing and the caller leaves the state alone, and
only the walk it paid for builds the new list. The dropped list is the caller's to retire outside its state
section, where a wait group waiter's cancellation registration can be removed. -/
private def sweep {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] (ws : List Waiter) (len scanned : Nat) :
    m (Option (List Waiter × List Waiter × Nat)) := do
  if len > 2 * scanned then
    let (kept, dropped) ← live ws
    return some (kept, dropped, kept.length)
  else
    return none

/-- **What a send did.** `sent` means the value entered the queue; `full` means a non-parking send found no
room; `closed` means the value was refused and nothing was enqueued — the channel is closed, or the step is one
a runtime executor fires and carries no close hook to settle a parked sender, so it refuses instead of parking.
A blocking `send` parks while the queue is full, so it reports only `.sent` or `.closed`. A refusal is visible
to the sender; it is never a silent drop. -/
inductive SendResult where
  /-- The value entered the queue. -/
  | sent
  /-- A `trySend` found the queue full. A blocking `send` never reports this. -/
  | full
  /-- The value was refused and nothing was enqueued: the channel is closed, or a step a runtime executor
  fires carries no close hook to settle a parked sender, so it refuses instead of parking. -/
  | closed
  deriving Repr, BEq, DecidableEq

/-- **What a receive saw.** `value` is a dequeued value, `empty` means a non-parking receive found the queue
empty and the channel open, and `closed` means no value was taken — the queue is drained and the channel closed,
or the step is one a runtime executor fires and carries no close hook to settle a parked receiver, so it refuses
instead of parking. A blocking `recv` parks while the queue is empty and open, so it reports only `.value` or
`.closed`; draining a closed channel therefore ends with `closed` rather than an inference from a value's
absence. -/
inductive RecvResult (α : Type) where
  /-- A queued value. -/
  | value (v : α)
  /-- A `tryRecv` found nothing queued and the channel open. A blocking `recv` never reports this. -/
  | empty
  /-- No value was taken: the queue is drained and the channel closed, or a step a runtime executor fires
  carries no close hook to settle a parked receiver, so it refuses instead of parking. -/
  | closed
  deriving Repr, BEq

namespace Channel

/-- Create a channel of capacity `cap`. Zero is refused: a channel with no room can serve no sender, and a
rendezvous needs a different shape than a buffer. The refusal names the capacity, as the blocking pool's `new`
names a zero width. The native core holds the empty ring, the closed bit and the native waiter lists; the logical
capacity is kept as a `Nat` bound and the ring grows only as values are actually buffered.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new (α : Type) (cap : Nat) : IO (Channel α) := do
  if cap == 0 then
    throw (IO.userError s!"Sync.Channel.new: capacity {cap} leaves no room for a value, so a sender could \
      never be served; a rendezvous needs a different shape than a buffer")
  let core ← Native.chanNew cap
  return Channel.ofImpl (α := α) { core := core }

/-- **Cancel a native node and retire any descriptor it returned.** Runs outside the native core lock. A
returned descriptor was parked and unlinked once, so its cancellation watch is retired before it is dropped. -/
private def cancelNode (core : Native.ChanCore) (node : Native.WaitNode) : IO Unit := do
  let removed ← Native.chanCancelNode core node
  match removed with
  | some w => retireWaiter w
  | none   => pure ()

/-- **Cancel a native node and drop its attached descriptor.** The node has not been linked (or was refused by
a concurrent stop/cancel); cancelling marks it and destroying drops any still-attached waiter descriptor once. -/
private def cancelAndDropNode (core : Native.ChanCore) (node : Native.WaitNode) : IO Unit := do
  cancelNode core node
  Native.nodeDestroy node

/-- **The send step**, and the retry a wake schedules. The one native call tries the enqueue under the core
lock and returns this operation's own detached receiver batch on success; only when the channel is full and open
does the park path run. A value is marked and retained only on acceptance, so a refused send leaves the borrowed
value untouched. A wake is a hint: a woken sender re-enters this step and re-checks the state; a cancelled
sender's retry is skipped, so it enqueues nothing and consumes no slot. A sender woken by close finds the channel
closed and reports `.closed`, so no sender blocks forever on a closed channel.

**A parked sender's own settlement.** With an owner-keyed close hook the step creates the native node and
registers the `.closed` item before installing the retry and the cancellation watch. The node's cancellation
watcher cancels the node and then the stop registration; the stop's closed item cancels the node under the core
lock and settles `.closed`. The second check is read-only: when closed or with room it commits a deferred retry
through the registration, so the retry's own first check is the only state mutator and a refused commit leaves
the channel as found. A node already cancelled by stop or cancellation is refused by attach or park and never
linked, so no linked cancelled node can remain. -/
private partial def sendStep (c : Channel α) (v : α) (k : SendResult → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  let core := (Channel.toImpl c).core
  match ← Native.chanTrySend core v with
  | .closed => k .closed ctx
  | .sentNoWake => k .sent ctx
  | .sentWake wakees =>
      wakeAll (some ctx) ctx.resume wakees
      k .sent ctx
  | .full =>
      let j : Join Unit ← Join.new
      let node ← Native.nodeNew
      let ownerWake := ctx.ownerWake?
      match ctx.ownerStop with
      | none =>
          -- No close hook to settle a parked sender. A stoppable step refuses before parking (below) because a
          -- stop could never settle it; a token-less context may park. The retry is installed on the fresh cell
          -- before the native node can become visible, and the node's cancellation watcher cancels it.
          Join.onReady j ctx (fun () ctx' => sendStep c v k ctx')
          let remove : IO Unit := do
            cancelNode core node
          match ← Cancel.watch ctx.cancel remove with
          | none =>
              -- Cancellation won before the node could link: the watcher ran synchronously, marking it.
              abandonJoin j
              cancelAndDropNode core node
              pure ()
          | some watchId =>
              let waiter : Waiter :=
                { wake := j, ownerWake := ownerWake, resumeShared := ctx.resumeShared,
                  token := ctx.cancel, stopCap := none, stopId := none, watchId := some watchId }
              let attached ← Native.chanAttachNode core node waiter
              if attached == 0 then
                Cancel.unwatch ctx.cancel watchId
                abandonJoin j
                cancelAndDropNode core node
              else
                Native.chanLock core
                let cancelled ← ctx.cancel.isSet
                let ready ← if cancelled then pure 2 else Native.chanSendReadyLocked core
                let stoppable := ctx.executorToken.isSome
                let parked ←
                  if cancelled || ready != 0 || stoppable then pure 2
                  else Native.chanParkSendLocked core node
                Native.chanUnlock core
                if cancelled then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                else if ready == 1 then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                  k .closed ctx
                else if ready == 2 then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                  sendStep c v k ctx
                else if stoppable then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                  k .closed ctx
                else if parked == 0 then
                  pure ()
                else
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
      | some cap =>
          -- The pre-registered closed item captures the channel and the native node; when the stop takes it the
          -- item cancels the node under the core lock, unlink-and-retires any parked waiter, and settles `.closed`.
          let closedItem : Item := Item.ofDeferred ctx fun ctx' => do
            let removed ← Native.chanCancelNode core node
            match removed with
            | some w => retireWaiter w
            | none   => pure ()
            k .closed ctx'
          match ← Sched.Executor.OwnerStop.register cap closedItem with
          | none =>
              Native.nodeDestroy node
              k .closed ctx
          | some stopId =>
              Join.onReady j ctx (fun () ctx' => sendStep c v k ctx')
              let remove : IO Unit := do
                cancelNode core node
                Sched.Executor.OwnerStop.cancel cap stopId
              match ← Cancel.watch ctx.cancel remove with
              | none =>
                  abandonJoin j
                  cancelAndDropNode core node
                  pure ()
              | some watchId =>
                  let waiter : Waiter :=
                    { wake := j, ownerWake := ownerWake, resumeShared := ctx.resumeShared,
                      token := ctx.cancel, stopCap := some cap, stopId := some stopId, watchId := some watchId }
                  let attached ← Native.chanAttachNode core node waiter
                  if attached == 0 then
                    Cancel.unwatch ctx.cancel watchId
                    abandonJoin j
                    cancelAndDropNode core node
                  else
                    Native.chanLock core
                    let cancelled ← ctx.cancel.isSet
                    let ready ← if cancelled then pure 2 else Native.chanSendReadyLocked core
                    let parked ←
                      if cancelled || ready != 0 then pure 2
                      else Native.chanParkSendLocked core node
                    Native.chanUnlock core
                    if cancelled then
                      Cancel.unwatch ctx.cancel watchId
                      abandonJoin j
                      Sched.Executor.OwnerStop.cancel cap stopId
                      cancelAndDropNode core node
                    else if ready == 1 || ready == 2 then
                      -- Read-only second check: the retry's own fast check is the only writer of channel state.
                      Cancel.unwatch ctx.cancel watchId
                      let retry : Item := Item.ofDeferred ctx fun ctx' => sendStep c v k ctx'
                      let _ ← commitSettlement (some ctx) cap stopId retry
                      abandonJoin j
                      cancelAndDropNode core node
                    else if parked == 0 then
                      pure ()
                    else
                      Cancel.unwatch ctx.cancel watchId
                      abandonJoin j
                      cancelAndDropNode core node

/-- Send a value, parking the computation while the channel is full. The result is `.sent` when the value
entered the queue and `.closed` when the value was refused — the channel was closed first, or this step is one a
runtime executor fires and carries no close hook to settle a parked sender, so it refuses before parking; a
value that was refused is reported to the sender, never dropped silently.

**The committed enqueue is the acceptance point, and it comes first.** The native transaction commits the value
(or refuses it because the channel is closed) and only then is its detached receiver batch resolved outside the
lock. So a send succeeds once its value is committed, whatever happens to the individual wakes it issues: a
waiter whose recorded-owner lane has closed admission has its notice refused on its own stopped executor, and
that refusal never rewrites the sender's result and never rolls the committed value back. `.closed` stays
reserved for an enqueue the channel itself refused, for the sender's own stop settlement, for a registration
refused after the executor's stop took its registrations, and for a stoppable step that carries no close hook to
settle a parked sender and so refuses before it parks.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def send (c : Channel α) (v : α) : Task.Async SendResult :=
  ⟨fun k ctx => sendStep c v k ctx⟩

/-- Send a value if there is room, without parking. A send that finds room enqueues and wakes the receivers as
a hint; one that finds none returns `.full` and wakes no one; a closed channel returns `.closed` and enqueues
nothing. `push` is the sending step's own route — the caller's `Async.push` — the fallback for a receiver that
recorded no owner; a receiver that registered an owner-keyed close hook commits its retry through that hook,
and one that recorded only an owner uses that owner's foreign-safe lane. A refused commit means the stop
section already owns that waiter's `.closed` settlement.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def trySend (c : Channel α) (v : α) (push : Item → BaseIO Unit) : IO SendResult := do
  let core := (Channel.toImpl c).core
  match ← Native.chanTrySend core v with
  | .closed => return .closed
  | .full => return .full
  | .sentNoWake => return .sent
  | .sentWake wakees =>
      wakeAll none push wakees
      return .sent

/-- **The receive step**, and the retry a wake schedules. The one native call dequeues under the core lock,
moving one owned reference out and detaching this operation's own sender batch on success; only when the queue
is empty and open does the park path run. A dequeue frees room and wakes the sender list through `wakeAll`,
with the same owner-keyed settlement route as `sendStep`. A closed and drained channel reports `.closed`; a
closed channel with buffered values still delivers them first.

**A parked receiver's own settlement.** With an owner-keyed close hook the step creates the native node and
registers the `.closed` item before installing the retry and the cancellation watch. The second check is
read-only: when a value is queued or the channel is closed it commits a deferred retry through the registration,
so the retry's own first check is the only dequeue or close observation, and a refused commit leaves the channel
as found. A node already cancelled by stop or cancellation is refused by attach or park and never linked. -/
private partial def recvStep (c : Channel α) (k : RecvResult α → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  let core := (Channel.toImpl c).core
  match ← Native.chanTryRecv (α := α) core with
  | .valueNoWake v => k (.value v) ctx
  | .valueWake v wakees =>
      wakeAll (some ctx) ctx.resume wakees
      k (.value v) ctx
  | .closed => k .closed ctx
  | .empty =>
      let j : Join Unit ← Join.new
      let node ← Native.nodeNew
      let ownerWake := ctx.ownerWake?
      match ctx.ownerStop with
      | none =>
          Join.onReady j ctx (fun () ctx' => recvStep c k ctx')
          let remove : IO Unit := do
            cancelNode core node
          match ← Cancel.watch ctx.cancel remove with
          | none =>
              abandonJoin j
              cancelAndDropNode core node
              pure ()
          | some watchId =>
              let waiter : Waiter :=
                { wake := j, ownerWake := ownerWake, resumeShared := ctx.resumeShared,
                  token := ctx.cancel, stopCap := none, stopId := none, watchId := some watchId }
              let attached ← Native.chanAttachNode core node waiter
              if attached == 0 then
                Cancel.unwatch ctx.cancel watchId
                abandonJoin j
                cancelAndDropNode core node
              else
                Native.chanLock core
                let cancelled ← ctx.cancel.isSet
                let ready ← if cancelled then pure 2 else Native.chanRecvReadyLocked core
                let stoppable := ctx.executorToken.isSome
                let parked ←
                  if cancelled || ready != 0 || stoppable then pure 2
                  else Native.chanParkRecvLocked core node
                Native.chanUnlock core
                if cancelled then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                else if ready == 1 then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                  k .closed ctx
                else if ready == 2 then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                  recvStep c k ctx
                else if stoppable then
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
                  k .closed ctx
                else if parked == 0 then
                  pure ()
                else
                  Cancel.unwatch ctx.cancel watchId
                  abandonJoin j
                  cancelAndDropNode core node
      | some cap =>
          let closedItem : Item := Item.ofDeferred ctx fun ctx' => do
            let removed ← Native.chanCancelNode core node
            match removed with
            | some w => retireWaiter w
            | none   => pure ()
            k .closed ctx'
          match ← Sched.Executor.OwnerStop.register cap closedItem with
          | none =>
              Native.nodeDestroy node
              k .closed ctx
          | some stopId =>
              Join.onReady j ctx (fun () ctx' => recvStep c k ctx')
              let remove : IO Unit := do
                cancelNode core node
                Sched.Executor.OwnerStop.cancel cap stopId
              match ← Cancel.watch ctx.cancel remove with
              | none =>
                  abandonJoin j
                  cancelAndDropNode core node
                  pure ()
              | some watchId =>
                  let waiter : Waiter :=
                    { wake := j, ownerWake := ownerWake, resumeShared := ctx.resumeShared,
                      token := ctx.cancel, stopCap := some cap, stopId := some stopId, watchId := some watchId }
                  let attached ← Native.chanAttachNode core node waiter
                  if attached == 0 then
                    Cancel.unwatch ctx.cancel watchId
                    abandonJoin j
                    cancelAndDropNode core node
                  else
                    Native.chanLock core
                    let cancelled ← ctx.cancel.isSet
                    let ready ← if cancelled then pure 2 else Native.chanRecvReadyLocked core
                    let parked ←
                      if cancelled || ready != 0 then pure 2
                      else Native.chanParkRecvLocked core node
                    Native.chanUnlock core
                    if cancelled then
                      Cancel.unwatch ctx.cancel watchId
                      abandonJoin j
                      Sched.Executor.OwnerStop.cancel cap stopId
                      cancelAndDropNode core node
                    else if ready == 1 || ready == 2 then
                      Cancel.unwatch ctx.cancel watchId
                      let retry : Item := Item.ofDeferred ctx fun ctx' => recvStep c k ctx'
                      let _ ← commitSettlement (some ctx) cap stopId retry
                      abandonJoin j
                      cancelAndDropNode core node
                    else if parked == 0 then
                      pure ()
                    else
                      Cancel.unwatch ctx.cancel watchId
                      abandonJoin j
                      cancelAndDropNode core node

/-- Receive a value, parking the computation while the channel is empty and open. Queued values are delivered
first; once the queue is drained and the channel closed the result is `.closed`, distinct from any value. A
receiver whose step is one a runtime executor fires but which carries no close hook refuses before it parks and
reports `.closed` as well, since no settlement could reach a receiver parked there. A receiver whose owner
stopped before it committed a dequeue is settled `.closed` on its owner lane by its pre-registered close item,
which also cancels its native node; a wake whose retry is refused by that registration enqueues nothing.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recv (c : Channel α) : Task.Async (RecvResult α) :=
  ⟨fun k ctx => recvStep c k ctx⟩

/-- **Receive queued values, then observe the close.** Parks while the channel is empty and open and collects
values in the order this receiver obtains them; the public Channel API makes no delivery-order guarantee. The
values queued before close are still delivered, and terminal `closed` is the return itself rather than an
inference.

One receiver: the channel is drained by a single computation, and a second concurrent `recv` would take values
from under it. -/
private partial def drainStep (c : Channel α) (acc : List α)
    (k : List α → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  recvStep c (fun r ctx' =>
    match r with
    | .value v => drainStep c (v :: acc) k ctx'
    | .closed  => k acc.reverse ctx'
    | .empty   => k acc.reverse ctx') ctx

/-- Drain a channel into the values this receiver obtains before observing close; their delivery order is
unspecified by the public API. See `drainStep`: it returns when the channel is closed and empty.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def drain (c : Channel α) : Task.Async (List α) :=
  ⟨fun k ctx => drainStep c [] k ctx⟩

/-- Take a value if one is waiting, without parking. A dequeue frees room, so the senders are woken as a hint:
a sender that registered an owner-keyed close hook commits its retry through that hook, one that recorded only
an owner is woken on that owner's foreign-safe lane, and one that recorded none on `push`, the receiving step's
own route (the caller's `Async.push`). A closed channel still reports buffered values; once drained it reports
`.closed`, and an open empty channel reports `.empty`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryRecv (c : Channel α) (push : Item → BaseIO Unit) : IO (RecvResult α) := do
  let core := (Channel.toImpl c).core
  match ← Native.chanTryRecv (α := α) core with
  | .valueNoWake v => return .value v
  | .valueWake v wakees =>
      wakeAll none push wakees
      return .value v
  | .empty => return .empty
  | .closed => return .closed

/-- **Close the channel.** Idempotent: the second call is a no-op. Later sends are refused with `.closed` and
enqueue nothing; buffered values stay readable; every parked sender and receiver is woken. A parked sender's
retry finds the channel closed and reports `.closed`, and a parked receiver's retry takes a buffered value or
reports `.closed`, so nothing stays parked.

The wake takes each waiter's captured route, because this operation is plain `IO` and has no step context: a
channel waiter commits its retry through the owner-keyed close hook it registered, a waiter that recorded an
owner but no hook is delivered to that owner's foreign-safe pinned lane, and one that recorded neither uses its
captured **shared** route — the inject. A close may be issued from a handler step, a completion callback, or
the thread that owns no queue. The closed bit is set and both native waiter lists are detached in one native
transaction, so a sender that registers after the bit is set cannot miss it — its own second check re-checks the
bit, and a stop that has already taken the registrations settles the waiter `.closed` without a retry.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close (c : Channel α) : IO Unit := do
  let wakees ← Native.chanClose (Channel.toImpl c).core
  wakeAllShared wakees

end Channel

/-- **The wait group's state**: the outstanding count and the computations parked for zero. Only the wait
group uses this Lean waiter list and its bounded sweep, so cancelled waiters are collected by list length
rather than on every operation; the semaphore and the channel use native waiter nodes instead. -/
structure WgState where
  /-- Units of work added but not yet done. -/
  pending : Nat
  /-- Computations parked for the count to reach zero, newest first. Order is not a guarantee. -/
  waiters : List Waiter
  /-- The length of `waiters`, kept so a `sweep` can decide whether to walk without walking. -/
  waitersLen : Nat
  /-- The `waiters` length at the previous `sweep`; the next walk is due when the list exceeds twice it. -/
  waitersScanned : Nat

/-- **An outstanding-work counter**: `add` before starting work, `done` when a unit finishes, and `wait` for
every unit to finish. The service shell's shape: handlers are admitted, counted, drained, and waited for.

`add` and `done` are `IO` and never park a carrier; `wait` parks the *computation* until the count reaches
zero. Built from this file's own waiter idiom — a count and a waiter list under one `Std.Mutex`, a fresh `Join`
cell per parked waiter, and a wake that transfers nothing — so nothing new is added to the scheduler. `done`
has no step context and wakes through each waiter's captured shared route — a wait group's waiter records no
owner — while `Channel.close` prefers the owner a channel waiter recorded; the woken waiter re-reads the count
and parks again if it is still non-zero.

`add` after `wait` has returned is allowed (a later batch), and `done` when nothing is outstanding is a defect
this layer refuses loudly rather than underflowing a natural number. -/
structure WaitGroup where
  private mk ::
  private state : Std.Mutex WgState

namespace WaitGroup

/-- A wait group with nothing outstanding.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new : IO WaitGroup :=
  return ⟨← Std.Mutex.new { pending := 0, waiters := [], waitersLen := 0, waitersScanned := 0 }⟩

/-- Add `n` units of outstanding work. A no-op for zero; never parks.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def add (wg : WaitGroup) (n : Nat := 1) : IO Unit :=
  wg.state.atomically do
    let st ← get
    set { st with pending := st.pending + n }

/-- **Finish one unit.** When the count reaches zero every parked waiter is woken; when nothing was outstanding
the call is refused loudly, because it means a `done` with no matching `add`. The wake uses each waiter's
captured shared route, because this operation has no step context and a wait group's waiter records no owner.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def done (wg : WaitGroup) : IO Unit := do
  let ws? ← wg.state.atomically do
    let st ← get
    if st.pending == 0 then return none
    else
      let st' := { st with pending := st.pending - 1 }
      if st'.pending == 0 then
        set { st' with waiters := [], waitersLen := 0, waitersScanned := 0 }
        return some st.waiters
      else
        set st'
        return some []
  match ws? with
  | none   => throw (IO.userError "Sync.WaitGroup.done: no unit of work is outstanding")
  | some ws => wakeAllShared ws

/-- Remove the wait-group waiter carrying the cancellation registration `(c, id)`, idempotently. -/
private def removeWgWaiter (wg : WaitGroup) (c : Cancel) (id : Nat) : IO Unit :=
  wg.state.atomically do
    let st ← get
    let (kept, removed) := removeWatchOne st.waiters c id
    match removed with
    | none => pure ()
    | some _ =>
        set { st with
          waiters := kept,
          waitersLen := kept.length,
          waitersScanned := (if st.waitersScanned > kept.length then kept.length else st.waitersScanned) }

/-- **The wait step**, and the retry a wake schedules. A wake is a hint: the waiter re-reads the count, and
finishes when it is zero or registers a fresh cell and a cancellation wait, then parks again. -/
private partial def waitStep (wg : WaitGroup) (k : Unit → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  let ready ← wg.state.atomically do
    let st0 ← get
    let swept ← sweep st0.waiters st0.waitersLen st0.waitersScanned
    let st := match swept with
      | some (ws, _, len) => { st0 with waiters := ws, waitersLen := len, waitersScanned := len }
      | none              => st0
    set st
    return st.pending == 0
  if ready then
    k () ctx
  else
    let j : Join Unit ← Join.new
    let regRef ← IO.mkRef (none : Option Nat)
    let remove : IO Unit := do
      match ← regRef.get with
      | some id => removeWgWaiter wg ctx.cancel id
      | none    => pure ()
    match ← Cancel.watch ctx.cancel remove with
    | none => pure ()
    | some watchId =>
        regRef.set (some watchId)
        let outcome : ParkOutcome ← wg.state.atomically do
          let st ← get
          if ← liftM (ctx.cancel.isSet : BaseIO Bool) then
            return .cancelled
          else if st.pending == 0 then
            return .served
          else
            set { st with waiters := Waiter.mk j none ctx.resumeShared ctx.cancel none none (some watchId) :: st.waiters,
                           waitersLen := st.waitersLen + 1 }
            return .parked
        match outcome with
        | .served =>
            Cancel.unwatch ctx.cancel watchId
            k () ctx
        | .cancelled =>
            Cancel.unwatch ctx.cancel watchId
            pure ()
        | .parked =>
            Join.onReady j ctx (fun () ctx' => waitStep wg k ctx')

/-- Wait until every added unit has been done. Returns at once when nothing is outstanding; otherwise parks
the computation, not the carrier.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def wait (wg : WaitGroup) : Task.Async Unit :=
  ⟨fun k ctx => waitStep wg k ctx⟩

/-- The outstanding count, for a diagnostic or a drain decision. Never parks.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def pending (wg : WaitGroup) : IO Nat :=
  wg.state.atomically do return (← get).pending

end WaitGroup

end LeanIn.Task.Sync

end
