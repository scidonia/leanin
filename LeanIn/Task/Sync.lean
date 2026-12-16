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
hand-off.** A `Semaphore` is a permit count plus a waiter list, both under one `Std.Mutex`; a `Mutex` is a
semaphore of one permit; a `Channel` is a bounded queue with a sender list and a receiver list beside it.
An operation that cannot be served registers `{wake := fresh Join, token := ctx.cancel}` and, outside the
critical section, parks on that cell with `Join.onReady`; its continuation re-enters the same step through
`ctx.resume`, so the retry is a step stamped with the waiting computation's own token. A `release` — and a
`recv` that frees room, or a `send` that fills a slot — takes the **whole** waiter list it could satisfy, clears
it in the critical section, and resolves each taken cell with `Join.resolveFirst` *outside* the lock; the woken
waiter re-checks the state and, if it is still not satisfied, registers a **fresh** `Join` and parks again. So a
wake transfers nothing, and a wake that `Item.fire` skips — because the waiter's token was set meanwhile — is a
no-op: no permit moved, no message left the queue, and the cancelled waiter is never a holder. A channel waiter
is the exception in one respect: because its operation has a public result to lose to a carrier stop, its
`.closed` settlement is pre-registered with the owner-keyed close hook and every retry — from a wake or from a
second-check observation — is committed through the same registration, so the retry's own state commit and the
stop's closed item cannot both settle it.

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
`ctx.resume`, so `Item.fire` skips it, and its entry is dropped by a later walk over the list; it was never
granted anything, so a cancelled acquirer consumes no permit and is never a holder. A channel sender's value enters
the queue only inside the sender's own step, and a receiver's dequeue only inside the receiver's own step, so a
cancelled sender enqueues nothing and consumes no slot and a cancelled receiver consumes no message. A
cancelled waiter's cell is still resolved (the wake was taken and cleared), but its step is skipped, which is a
no-op precisely because nothing was transferred. A channel waiter may also carry a pre-registered owner-lane
`.closed` settlement; that item is stamped with the same token, so a cancellation makes it a skip rather than a
settlement, and the walk that drops the entry retires the registration outside the state lock
(`Channel.retireDropped`). A sync waiter is a *computation*, not a leaf registration — its wake is produced by
another computation's step on the carrier — so `Runtime.pending` does not count a parked lock waiter. A channel
waiter's owner-keyed close item is the one registration beside it: every retry after registration (from a
wake or a second-check observation) commits through it, and the stop section takes it only when no such retry
did.

**Close, drain, and outstanding work.** A channel can be closed: later sends are refused with a visible
`SendResult.closed`, queued values stay readable, a receiver drains them and then observes `RecvResult.closed`
(never an inference from a value's absence), and every parked sender or receiver whose executor still accepts
pinned work is woken so none stays parked; one whose owner's executor has closed admission is settled `.closed`
by the item it registered before parking, placed on that owner's lane by the stop section. That item removes
the stopped waiter's parked entry by its registration number, and its retry is never enqueued.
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
* **A critical section is code, not a wait.** The mechanism is a critical section over a `Std.Mutex` plus a
  registry-free waiter list. A critical section here is list and natural-number code only: an `await` inside one
  would wedge the carrier, and nothing `Async` is called under `atomically`. The one synchronisation such a
  section takes is the private `live`'s `Cancel.isSet`, which reads the token flag under that flag's own lock —
  the lock `Cancel.set` takes to write it — and calls nothing that parks.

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
`send`/`recv`, a `trySend`/`tryRecv` or `close` delivers its retry to its owner; the semaphore's and the wait
group's waiters leave it `none`.

`resumeShared` is the waiting computation's **shared** route, the fallback for a waiter that recorded no owner.
The operations that wake a waiter from a step (`release`, a served `send` or `recv`) use that step's own route;
`Channel.close` and `WaitGroup.done` are plain `IO` with no step context, so they wake through this captured
route instead — the inject, whose push unparks a parked waiter under its own lock. A wake transfers nothing
either way.

`stopCap` and `stopId` are a channel waiter's **owner-keyed close settlement**: a `send` or `recv` that parks
registers the operation's `.closed` before inserting the entry, so a stop that takes the registration places
that settlement on the waiter's own lane. A normal wake commits the retry through the same registration, which
is the one arbitration that decides whether the retry or the closed item runs; a refused commit enqueues
nothing because the stop already owns the settlement. -/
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
  registering step had one. The channel's send and receive steps register a closed item before the waiter is
  inserted, so a carrier stop that takes the registration places the operation's public `.closed` on its own
  owner lane; this field is what the normal wake uses to commit its retry item through the same registration.
  The semaphore's and the wait group's waiters leave it `none`, and so does a channel waiter registered under a
  context built outside the runtime. -/
  stopCap : Option (Sched.Executor.OwnerStop Item) := none
  /-- The registration number of this waiter's pre-registered closed item, when `stopCap` is present. A normal
  wake and a second-check observation both commit a retry through it, so the retry's own state commit and the
  stop's closed item arbitrate over one settlement; it is also the key the closed item uses to remove this
  entry from the channel when the stop wins. -/
  stopId : Option Nat := none
  /-- The `Cancel.watch` registration for this parked entry, when it was registered under a cancellable token.
  The matching normal wake or removal unwatches it. -/
  watchId : Option Nat := none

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

/-- What a channel parking operation's lock-time check decided. -/
private inductive ChanOutcome (r : Type) where
  | parked
  | cancelled
  | resolved (result : r) (wakees : List Waiter)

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

/-- **The semaphore's state**: the permits available, and the computations parked for one.

`waiters` is a **cons list** (`w : ws`), newest at the head, so registering a parked waiter is O(1) and parking
`n` of them is linear rather than quadratic. No `++ [w]` append remains, and no order is given up: a `release`
takes the *whole* list and clears it, `wakeAll` resolves every entry, and each woken waiter re-checks the permit
count and re-acquires in whatever order the carrier serves its step, so nothing reads the list's order. `live`
only filters it, preserving whatever order it holds, and `sweep` decides when to filter. `waitersLen` is the
list's length, tracked explicitly for the same reason as the channel's `size`: `sweep` compares the length
against its last walked value on every operation, and recomputing `List.length` there would walk the list
anyway and put the quadratic back. -/
structure SemState where
  /-- Permits currently available. A release adds one; a grant takes one. -/
  permits : Nat
  /-- Computations parked for a permit, newest first. Order is not a guarantee. -/
  waiters : List Waiter
  /-- The length of `waiters`, kept so a `sweep` can decide whether to walk without walking. -/
  waitersLen : Nat
  /-- The `waiters` length at the previous `sweep`; the next walk is due when the list exceeds twice it. -/
  waitersScanned : Nat

/-- **An async semaphore.** The mechanism itself: a permit count and a waiter list under one `Std.Mutex`. -/
structure Semaphore where
  state : Std.Mutex SemState

/-- **An async mutex**, as a semaphore of one permit. No guard, no owner check, not reentrant. -/
structure Mutex where
  sem : Semaphore

/-- **A bounded channel's state**: the FIFO queue and the two waiter lists.

The queue is a **two-list FIFO**. `front` is its read side and `back` its write side: a send prepends to `back`
(`v :: back`), a receive takes the head of `front`, and a receive that finds `front` empty first reverses `back`
into it (`front := back.reverse`, `back := []`). Each value is prepended once and moved by at most one reverse,
so **both ends are O(1) amortised** — no `++ [v]` append remains, and filling a channel of capacity `n` is
linear in messages rather than quadratic. `size` is the queue's occupancy (`size = front.length + back.length`),
tracked explicitly because `List.length` walks the list: recomputing it on every send would put the O(n) back
into the enqueue path and with it the quadratic fill. The bound is the separate `cap` count, never this
representation.

The two waiter lists are **conses** (`w : ws`), newest at the head, so registering a parked waiter is O(1) and
parking `n` of them is linear rather than quadratic. No `++ [w]` append remains, and no order is given up: a wake
takes the *whole* list and clears it (`wakeAll`), every parked waiter is resolved, and the woken waiter re-checks
the state and re-acquires in whatever order the carrier serves its step, so nothing reads the list's order.
`live` only filters it, preserving whatever order it holds, and `sweep` decides when to filter. Each list's
length is tracked explicitly, `sendersLen` and `receiversLen`, for the same reason as `size`: `sweep` compares
the length against its last walked value on every operation, and recomputing `List.length` there would walk the
list anyway and put the quadratic back. -/
private structure ChanState (α : Type) where
  /-- The queue's read side: buffered values, oldest at the head. -/
  front : List α
  /-- The queue's write side: buffered values, newest at the head, reversed into `front` when it empties. -/
  back : List α
  /-- The queue's occupancy, `front.length + back.length`, kept so the bound check is O(1). -/
  size : Nat
  /-- `close` has been requested. Later sends are refused; buffered values stay takeable. -/
  closed : Bool
  /-- Senders parked because the queue was full. Order is not a guarantee. -/
  senders : List Waiter
  /-- Receivers parked because the queue was empty. Order is not a guarantee. -/
  receivers : List Waiter
  /-- The length of `senders`, kept so a `sweep` can decide whether to walk without walking. -/
  sendersLen : Nat
  /-- The length of `receivers`, kept so a `sweep` can decide whether to walk without walking. -/
  receiversLen : Nat
  /-- The `senders` length at the previous `sweep`; the next walk is due when the list exceeds twice it. -/
  sendersScanned : Nat
  /-- The `receivers` length at the previous `sweep`; the next walk is due when the list exceeds twice it. -/
  receiversScanned : Nat

/-- The representation behind a `Channel`: the queue and its waiter lists under one lock, and the bound the
caller chose. Private: the public `Channel` below is the only type a caller sees. -/
private structure ChannelImpl (α : Type) where
  /-- The queue, the closed bit and the waiter lists, under one lock. -/
  state : Std.Mutex (ChanState α)
  /-- The bound the caller chose at `new`. -/
  cap : Nat

/-- The operations behind a channel, kept in a private spec so the public type has no public eliminator: no
`cases` can reach the state cell or the bound behind a channel. -/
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
inside a critical section without a lift at the call site. A dying waiter is discovered the next time the
primitive touches its list. A parked semaphore or wait-group waiter holds no registration to retire, but a
channel waiter may hold an owner-keyed close settlement, and that is *not* retired here: this runs inside the
primitive's state lock, and `OwnerStop.cancel` takes another lock. The caller retires the dropped list outside
the state section (`Channel.retireDropped`). -/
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
`Item.fire` and consumes no permit, slot or message (the module header), so the walk is garbage collection over
list length and never a correctness requirement. A list that stops growing is not walked again — no walk can
find what it cannot see, and the next operation that takes and clears the list resets it.

`len` is the list's own length, carried in the state and kept equal to `ws.length`: the comparison here runs on
every operation, and reading `List.length` would walk the list to decide whether to walk it. The result is `some`
with the walked list, the waiters that walk dropped, and the walked length only when the walk was taken, and
`none` when it was not — so the common operation allocates nothing and the caller leaves the state alone, and
only the walk it paid for builds the new list. The dropped list is the caller's to retire outside its state
section, where a channel waiter's owner-keyed registration can be removed. -/
private def sweep {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] (ws : List Waiter) (len scanned : Nat) :
    m (Option (List Waiter × List Waiter × Nat)) := do
  if len > 2 * scanned then
    let (kept, dropped) ← live ws
    return some (kept, dropped, kept.length)
  else
    return none

namespace Semaphore

/-- A semaphore with `permits` available.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new (permits : Nat) : IO Semaphore :=
  return ⟨← Std.Mutex.new { permits := permits, waiters := [], waitersLen := 0, waitersScanned := 0 }⟩

/-- Remove the semaphore waiter carrying the cancellation registration `(c, id)`, idempotently. -/
private def removeSemWaiter (s : Semaphore) (c : Cancel) (id : Nat) : IO Unit :=
  s.state.atomically do
    let st ← get
    let (kept, removed) := removeWatchOne st.waiters c id
    match removed with
    | none => pure ()
    | some _ =>
        set { st with
          waiters := kept,
          waitersLen := kept.length,
          waitersScanned := (if st.waitersScanned > kept.length then kept.length else st.waitersScanned) }

/-- **The acquisition step**, and the retry a wake schedules. One critical section tries to take a permit; if
none is available the parking branch registers a fresh `Join` and a cancellation wait, then parks on it. The
cancellation wait removes exactly this waiter entry outside the state lock and grants nothing. A wake only
re-enters this step, which re-reads the state: a wake is a hint, so nothing is transferred and a skipped wake
costs nothing. -/
private partial def acquireStep (s : Semaphore) (k : Unit → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  let ready ← s.state.atomically do
    let st0 ← get
    let swept ← sweep st0.waiters st0.waitersLen st0.waitersScanned
    let st := match swept with
      | some (ws, _, len) => { st0 with waiters := ws, waitersLen := len, waitersScanned := len }
      | none              => st0
    if st.permits > 0 then
      set { st with permits := st.permits - 1 }
      return true
    else
      set st
      return false
  if ready then
    k () ctx
  else
    -- The `Join` is made before the lock, so no lock is taken while holding another.
    let j : Join Unit ← Join.new
    let regRef ← IO.mkRef (none : Option Nat)
    let remove : IO Unit := do
      match ← regRef.get with
      | some id => removeSemWaiter s ctx.cancel id
      | none    => pure ()
    match ← Cancel.watch ctx.cancel remove with
    | none => pure ()
    | some watchId =>
        regRef.set (some watchId)
        let outcome : ParkOutcome ← s.state.atomically do
          let st ← get
          if ← liftM (ctx.cancel.isSet : BaseIO Bool) then
            return .cancelled
          else if st.permits > 0 then
            set { st with permits := st.permits - 1 }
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
            Join.onReady j ctx (fun () ctx' => acquireStep s k ctx')

/-- Request a permit, parking the computation while none is available.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def acquire (s : Semaphore) : Task.Async Unit :=
  ⟨fun k ctx => acquireStep s k ctx⟩

/-- Take a permit if one is available, without parking.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryAcquire (s : Semaphore) : IO Bool :=
  s.state.atomically do
    let st0 ← get
    let swept ← sweep st0.waiters st0.waitersLen st0.waitersScanned
    let st := match swept with
      | some (ws, _, len) => { st0 with waiters := ws, waitersLen := len, waitersScanned := len }
      | none              => st0
    if st.permits > 0 then
      set { st with permits := st.permits - 1 }
      return true
    else
      set st
      return false

/-- **Return a permit, and wake the whole waiter list as a hint.** The list is taken and cleared inside the
lock and delivered outside it; each woken waiter re-checks the count, and a woken waiter that was cancelled
consumes nothing. `push` is the *releasing step's* own route — the caller's `Async.push` — so the retries this
delivers land on the queue that step is running on, which is what makes the push owner-made.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def release (s : Semaphore) (push : Item → BaseIO Unit) : IO Unit := do
  let ws ← s.state.atomically do
    let st ← get
    set { st with permits := st.permits + 1, waiters := [], waitersLen := 0, waitersScanned := 0 }
    return st.waiters
  wakeAll none push ws

end Semaphore

namespace Mutex

/-- A mutex is a semaphore of one permit.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new : IO Mutex :=
  return ⟨← Semaphore.new 1⟩

/-- Acquire the mutex, parking the computation while it is held.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def lock (m : Mutex) : Task.Async Unit :=
  m.sem.acquire

/-- Release the mutex, delivering its waiters on `push` — the releasing step's own route. Explicit, because
there is no drop hook that could do it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def unlock (m : Mutex) (push : Item → BaseIO Unit) : IO Unit :=
  m.sem.release push

/-- Take the mutex if it is free, without parking.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryLock (m : Mutex) : IO Bool :=
  m.sem.tryAcquire

end Mutex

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
names a zero width.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new (α : Type) (cap : Nat) : IO (Channel α) := do
  if cap == 0 then
    throw (IO.userError s!"Sync.Channel.new: capacity {cap} leaves no room for a value, so a sender could \
      never be served; a rendezvous needs a different shape than a buffer")
  let state ← Std.Mutex.new ({ front := ([] : List α), back := [], size := 0, closed := false, senders := [], receivers := [], sendersLen := 0, receiversLen := 0, sendersScanned := 0, receiversScanned := 0 } : ChanState α)
  return Channel.ofImpl (α := α) { state := state, cap := cap }

/-- **Retire the close registrations a prune dropped.** A dropped waiter is one whose computation was
cancelled, so its pre-registered `.closed` item can never be a useful settlement; cancelling the registration
here keeps repeated cancellations from retaining `stopHooks` entries until a stop. This runs *outside* the
channel state section, because `OwnerStop.cancel` takes the executor's lock. A waiter with no registration, or
one the stop section already took, makes `cancel` a no-op. -/
private def retireDropped (ws : List Waiter) : IO Unit :=
  for w in ws do
    match w.watchId with
    | some id => Cancel.unwatch w.token id
    | none    => pure ()
    match w.stopCap, w.stopId with
    | some cap, some id => Sched.Executor.OwnerStop.cancel cap id
    | _, _ => pure ()

/-- Remove the channel waiter carrying the cancellation registration `(tok, watchId)` from whichever parked
list holds it, outside the state lock, and retire its owner-keyed close registration when one was carried. The
removal runs only when the entry was still parked: a wake or close that already took the entry wins and this is
a no-op, so a delivered retry's registration is not retired from under it. -/
private def removeChannelWaiter (c : Channel α) (tok : Cancel) (watchId : Nat) : IO Unit := do
  let removed ← (Channel.toImpl c).state.atomically do
    let st ← get
    let (senders, rSender) := removeWatchOne st.senders tok watchId
    let (receivers, rReceiver) := removeWatchOne st.receivers tok watchId
    match rSender, rReceiver with
    | none, none => pure ([] : List Waiter)
    | _, _ =>
        set { st with
          senders := senders, sendersLen := senders.length,
          receivers := receivers, receiversLen := receivers.length,
          sendersScanned :=
            (if st.sendersScanned > senders.length then senders.length else st.sendersScanned),
          receiversScanned :=
            (if st.receiversScanned > receivers.length then receivers.length else st.receiversScanned) }
        return (match rSender with | some w => [w] | none => []) ++
               (match rReceiver with | some w => [w] | none => [])
  retireDropped removed

/-- The channel state with a `sweep` over each waiter list, so a cancelled waiter is dropped only when its list
has grown enough to earn the walk. Polymorphic in the monad so it can run inside a critical section without a
lift at the call site. The second component is the waiters both walks dropped; the caller retires their
owner-keyed registrations after the state section (`retireDropped`), never while holding its lock. -/
private def prune {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] (st : ChanState α) :
    m (ChanState α × List Waiter) := do
  let ss ← sweep st.senders st.sendersLen st.sendersScanned
  let (st, sDropped) := match ss with
    | some (ws, dropped, len) => ({ st with senders := ws, sendersLen := len, sendersScanned := len }, dropped)
    | none                    => (st, [])
  let rs ← sweep st.receivers st.receiversLen st.receiversScanned
  let (st, rDropped) := match rs with
    | some (ws, dropped, len) => ({ st with receivers := ws, receiversLen := len, receiversScanned := len }, dropped)
    | none                    => (st, [])
  return (st, sDropped ++ rDropped)

/-- **Remove the waiter registered under `stopId` from the parked lists.** A stop-taken settlement fires on the
owner lane after the registering step has returned, so its entry has already been installed (or the second
check found the operation serveable without installing one). Removing it keeps a stopped waiter from staying
live in an open channel and being woken again; the length bookkeeping is corrected only when an entry is
actually removed. A waiter already taken by a normal channel operation is simply absent, so the call is
idempotent. -/
private def retireWaiter (c : Channel α) (stopId : Nat) : IO Unit := do
  let removed ← (Channel.toImpl c).state.atomically do
    let st ← get
    let isMine (w : Waiter) : Bool := w.stopId == some stopId
    if st.senders.any isMine || st.receivers.any isMine then
      let dropped := (st.senders.filter isMine) ++ (st.receivers.filter isMine)
      let senders := st.senders.filter fun w => !isMine w
      let receivers := st.receivers.filter fun w => !isMine w
      -- The tracked lengths must equal the lists. A list that shrank below its last sweep base lowers the
      -- base with it, so the next walk is due at twice the pruned length rather than at twice a stale one.
      set { st with senders := senders, sendersLen := senders.length,
                     receivers := receivers, receiversLen := receivers.length,
                     sendersScanned :=
                       if st.sendersScanned > senders.length then senders.length else st.sendersScanned,
                     receiversScanned :=
                       if st.receiversScanned > receivers.length then receivers.length else st.receiversScanned }
      return dropped
    else
      return ([] : List Waiter)
  retireDropped removed

/-- **The state-lock barrier a stop settlement takes before it runs the public continuation.** A registered
closed item is placed on the owner lane by the stop section, which may run on another thread; taking and
releasing the channel state lock before `k` means the continuation starts only after a state section that was
already in progress has finished. `retireWaiter` is the same barrier for a settlement whose registration number
is published; this is the window before that number is readable. -/
private def settleBarrier (c : Channel α) : IO Unit :=
  (Channel.toImpl c).state.atomically (pure ())

/-- **Enqueue**: prepend to the write side and count it, O(1). -/
private def enqueue (st : ChanState α) (v : α) : ChanState α :=
  { st with back := v :: st.back, size := st.size + 1 }

/-- **Dequeue**: take the head of the read side, reversing the write side into it when the read side has run
empty, and count it out. The reverse is the only non-constant step and each value takes it at most once, so
dequeue is O(1) amortised. -/
private def dequeue (st : ChanState α) : Option (α × ChanState α) :=
  match st.front with
  | v :: rest => some (v, { st with front := rest, size := st.size - 1 })
  | [] =>
    match st.back.reverse with
    | []         => none
    | v :: rest  => some (v, { st with front := rest, back := [], size := st.size - 1 })

/-- **The send step**, and the retry a wake schedules. The value is enqueued only inside this step — in the
served case it never parks; in the parked case a wake re-enters the step, which re-checks the room and the
closed bit. A cancelled sender's retry is skipped, so it enqueues nothing and consumes no slot; a sender woken
by a close finds the channel closed and reports `.closed` rather than waiting again, so no sender blocks
forever on a closed channel. A value entering the queue wakes the receiver list through `wakeAll`: a receiver
whose step captured an owner-keyed close hook commits its retry through that hook, and one registered without a
capability keeps the delivering step's own route.

**A parked sender's own settlement.** When the step captured an owner-keyed close hook, it registers an item
that invokes this sender's continuation with `.closed` before the second state check, and the channel entry it
inserts carries that capability and registration number. Registering answers `none` once the stop section has
taken its registrations, in which case the send settles `.closed` here without an entry. The retry is installed
on the fresh cell before the entry can appear in the waiter list, so a wake that takes the visible entry
delivers it through this registration instead of finding nothing to hand its push. The second check is
read-only: when the channel is closed or has room it leaves the queue untouched and commits a deferred retry
through the registration, so the arbitration precedes the state mutation. The retry's own first check enqueues
the value under the state lock, and only then is `.sent` published. If the stop took the registration first,
the commit is refused and the pre-registered `.closed` item is the sole settlement: the queue is exactly as
the check found it and no value is enqueued. If the channel is still full, the check parks the sender instead.
A later wake likewise commits the sender's retry through the registration. The closed item removes the entry
registered under its stop id, so a stopped sender does not stay live in an open channel. -/
private partial def sendStep (c : Channel α) (v : α) (k : SendResult → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  let ownerWake := ctx.ownerWake?
  let ready ← (Channel.toImpl c).state.atomically do
    let (st, dropped) ← prune (← get)
    if st.closed then
      set st
      return (some (.closed, ([] : List Waiter)), dropped)
    else if st.size < (Channel.toImpl c).cap then
      set { (enqueue st v) with receivers := [], receiversLen := 0, receiversScanned := 0 }
      return (some (.sent, st.receivers), dropped)
    else
      set st
      return (none, dropped)
  match ready with
  | (some (r, ws), dropped) =>
      retireDropped dropped
      wakeAll (some ctx) ctx.resume ws
      k r ctx
  | (none, dropped) =>
    retireDropped dropped
    let j : Join Unit ← Join.new
    match ctx.ownerStop with
    | none =>
        -- No close hook to settle a parked sender. A context a runtime executor fires carries the executor
        -- token (`Ctx.at` stores `some`; `Ctx.unbound` and the synthetic contexts store `none`), so the token
        -- tells a stoppable step from a thread no executor owns. A stoppable step refuses before it parks and
        -- reports `.closed` with the queue untouched, because a stop could never settle a sender parked without
        -- a close hook. A token-less context has no executor to stop it, so the second check may serve directly
        -- or park, as before. A cancellation wait removes exactly this parked entry and grants/consumes nothing.
        let regRef ← IO.mkRef (none : Option Nat)
        let remove : IO Unit := do
          match ← regRef.get with
          | some id => removeChannelWaiter c ctx.cancel id
          | none    => pure ()
        match ← Cancel.watch ctx.cancel remove with
        | none => pure ()
        | some watchId =>
            regRef.set (some watchId)
            let decision : ChanOutcome SendResult ← (Channel.toImpl c).state.atomically do
              let st ← get
              if ← liftM (ctx.cancel.isSet : BaseIO Bool) then
                return .cancelled
              else if st.closed then
                set st
                return (.resolved .closed ([] : List Waiter))
              else if st.size < (Channel.toImpl c).cap then
                set { (enqueue st v) with receivers := [], receiversLen := 0, receiversScanned := 0 }
                return (.resolved .sent st.receivers)
              else if ctx.executorToken.isSome then
                return (.resolved .closed ([] : List Waiter))
              else
                set { st with senders := Waiter.mk j ownerWake ctx.resumeShared ctx.cancel none none (some watchId) :: st.senders, sendersLen := st.sendersLen + 1 }
                return .parked
            match decision with
            | .parked => Join.onReady j ctx (fun () ctx' => sendStep c v k ctx')
            | .cancelled => Cancel.unwatch ctx.cancel watchId
            | .resolved r ws =>
                Cancel.unwatch ctx.cancel watchId
                wakeAll (some ctx) ctx.resume ws
                k r ctx
    | some cap =>
        -- The registration number is published before the second check can park or commit a retry, so the
        -- closed item can remove the entry it keys whenever it fires; before that number is readable it takes
        -- the state-lock barrier instead of `retireWaiter`'s own removal.
        let idCell : Join Nat ← Join.new
        let closedItem : Item := Item.ofDeferred ctx fun ctx' => do
          match ← idCell.value? with
          | some id => retireWaiter c id
          | none    => settleBarrier c
          k .closed ctx'
        match ← Sched.Executor.OwnerStop.register cap closedItem with
        | none => k .closed ctx
        | some stopId =>
            let _ ← Join.resolveFirst? idCell (fun _ => pure ()) stopId
            -- The retry is installed on the fresh cell *before* this step's entry can appear in the
            -- channel's waiter list. A wake that takes a visible entry resolves the cell, and a resolution
            -- delivers the registered waiter to the settlement route, which for this waiter is the commit
            -- through its registration. Installing after the entry is visible would let an accepted wake
            -- find no waiter to deliver, leave the registration to the stop section while this step ran
            -- the retry inline, and so let the closed item settle beside that retry.
            Join.onReady j ctx (fun () ctx' => sendStep c v k ctx')
            let regRef ← IO.mkRef (none : Option Nat)
            let remove : IO Unit := do
              match ← regRef.get with
              | some id => removeChannelWaiter c ctx.cancel id
              | none    => pure ()
            match ← Cancel.watch ctx.cancel remove with
            | none =>
                Sched.Executor.OwnerStop.cancel cap stopId
                pure ()
            | some watchId =>
                regRef.set (some watchId)
                -- Read-only second check: no enqueue before the commit is arbitrated. If the channel is closed
                -- or has room, commit the retry through the registration, so the retry's own first check is what
                -- enqueues the value under the lock; a refused commit leaves the channel as found, so `.closed`
                -- never follows a state mutation. A state change between this observation and the commit is
                -- harmless because the retry re-reads it. If it is still full, park the sender with the
                -- capability and id; the installed continuation is the retry the wake delivers.
                let decision : ChanOutcome SendResult ← (Channel.toImpl c).state.atomically do
                  let st ← get
                  if ← liftM (ctx.cancel.isSet : BaseIO Bool) then
                    return .cancelled
                  else if st.closed then return (.resolved .closed ([] : List Waiter))
                  else if st.size < (Channel.toImpl c).cap then return (.resolved .sent ([] : List Waiter))
                  else
                    set { st with senders := Waiter.mk j ownerWake ctx.resumeShared ctx.cancel (some cap) (some stopId) (some watchId) :: st.senders, sendersLen := st.sendersLen + 1 }
                    return .parked
                match decision with
                | .parked => pure ()
                | .cancelled =>
                    Cancel.unwatch ctx.cancel watchId
                    Sched.Executor.OwnerStop.cancel cap stopId
                    pure ()
                | .resolved _ _ =>
                    Cancel.unwatch ctx.cancel watchId
                    let retry : Item := Item.ofDeferred ctx fun ctx' => sendStep c v k ctx'
                    let _ ← commitSettlement (some ctx) cap stopId retry
                    pure ()

/-- Send a value, parking the computation while the channel is full. The result is `.sent` when the value
entered the queue and `.closed` when the value was refused — the channel was closed first, or this step is one a
runtime executor fires and carries no close hook to settle a parked sender, so it refuses before parking; a
value that was refused is reported to the sender, never dropped silently.

**The committed enqueue is the acceptance point, and it comes first.** The state section commits the value (or
refuses it because the channel is closed) and only then are the taken waiter cells resolved, outside that
section. So a send succeeds once its value is committed, whatever happens to the individual wakes it issues: a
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
  let (r, dropped) ← (Channel.toImpl c).state.atomically do
    let (st, pruned) ← prune (← get)
    if st.closed then
      set st
      return ((.closed, ([] : List Waiter)), pruned)
    else if st.size < (Channel.toImpl c).cap then
      set { (enqueue st v) with receivers := [], receiversLen := 0, receiversScanned := 0 }
      return ((.sent, st.receivers), pruned)
    else
      set st
      return ((.full, ([] : List Waiter)), pruned)
  retireDropped dropped
  wakeAll none push r.2
  return r.1

/-- **The receive step**, and the retry a wake schedules. The dequeue happens only inside this step, so a
cancelled receiver's retry is skipped and the message stays in the queue or goes to another receiver. A closed
and drained channel reports `.closed`; a closed channel with buffered values still delivers them first. A
dequeue frees room and wakes the sender list through `wakeAll`, with the same owner-keyed settlement route as
`sendStep`.

**A parked receiver's own settlement.** With an owner-keyed close hook, the step registers an item that invokes
this receiver's continuation with `.closed` before the second state check, and the inserted entry carries that
capability and registration number. A refused registration settles `.closed` here without an entry. The retry
is installed on the fresh cell before the entry can appear in the waiter list, so a wake that takes the visible
entry delivers it through this registration instead of finding nothing to hand its push. The second check is
read-only: when the queue has a value or the channel is closed it leaves the queue untouched and
commits a deferred retry through the registration, so the arbitration precedes the state mutation. The retry's
own first check dequeues under the state lock, and only then is `.value` published; when the queue is empty and
the channel open, the check parks the receiver. If the stop took the registration first, the commit is refused
and the pre-registered `.closed` item is the sole settlement: no message is consumed and no sender list is
cleared. A later wake commits the retry through the registration, and the closed item removes the entry
registered under its stop id. -/
private partial def recvStep (c : Channel α) (k : RecvResult α → Ctx → IO Unit) (ctx : Ctx) : IO Unit := do
  let ownerWake := ctx.ownerWake?
  let ready ← (Channel.toImpl c).state.atomically do
    let (st, dropped) ← prune (← get)
    match dequeue st with
    | some (v, st') =>
      set { st' with senders := [], sendersLen := 0, sendersScanned := 0 }
      return (some (.value v, st.senders), dropped)
    | none =>
      if st.closed then
        set st
        return (some (.closed, ([] : List Waiter)), dropped)
      else
        set st
        return (none, dropped)
  match ready with
  | (some (r, ws), dropped) =>
      retireDropped dropped
      wakeAll (some ctx) ctx.resume ws
      k r ctx
  | (none, dropped) =>
    retireDropped dropped
    let j : Join Unit ← Join.new
    match ctx.ownerStop with
    | none =>
        -- No close hook to settle a parked receiver. A context a runtime executor fires carries the executor
        -- token (`Ctx.at` stores `some`; `Ctx.unbound` and the synthetic contexts store `none`), so the token
        -- tells a stoppable step from a thread no executor owns. A stoppable step refuses before it parks and
        -- reports `.closed` with the queue untouched, because a stop could never settle a receiver parked
        -- without a close hook. A token-less context has no executor to stop it, so the second check may serve
        -- directly or park, as before. A cancellation wait removes exactly this parked entry and consumes
        -- nothing.
        let regRef ← IO.mkRef (none : Option Nat)
        let remove : IO Unit := do
          match ← regRef.get with
          | some id => removeChannelWaiter c ctx.cancel id
          | none    => pure ()
        match ← Cancel.watch ctx.cancel remove with
        | none => pure ()
        | some watchId =>
            regRef.set (some watchId)
            let decision : ChanOutcome (RecvResult α) ← (Channel.toImpl c).state.atomically do
              let st ← get
              if ← liftM (ctx.cancel.isSet : BaseIO Bool) then
                return .cancelled
              else
                match dequeue st with
                | some (v, st') =>
                  set { st' with senders := [], sendersLen := 0, sendersScanned := 0 }
                  return (.resolved (.value v) st.senders)
                | none =>
                  if st.closed then
                    set st
                    return (.resolved .closed ([] : List Waiter))
                  else if ctx.executorToken.isSome then
                    return (.resolved .closed ([] : List Waiter))
                  else
                    set { st with receivers := Waiter.mk j ownerWake ctx.resumeShared ctx.cancel none none (some watchId) :: st.receivers, receiversLen := st.receiversLen + 1 }
                    return .parked
            match decision with
            | .parked => Join.onReady j ctx (fun () ctx' => recvStep c k ctx')
            | .cancelled => Cancel.unwatch ctx.cancel watchId
            | .resolved r ws =>
                Cancel.unwatch ctx.cancel watchId
                wakeAll (some ctx) ctx.resume ws
                k r ctx
    | some cap =>
        -- The registration number is published before the second check can park or commit a retry, so the
        -- closed item can remove the entry it keys whenever it fires; before that number is readable it takes
        -- the state-lock barrier instead of `retireWaiter`'s own removal.
        let idCell : Join Nat ← Join.new
        let closedItem : Item := Item.ofDeferred ctx fun ctx' => do
          match ← idCell.value? with
          | some id => retireWaiter c id
          | none    => settleBarrier c
          k .closed ctx'
        match ← Sched.Executor.OwnerStop.register cap closedItem with
        | none => k .closed ctx
        | some stopId =>
            let _ ← Join.resolveFirst? idCell (fun _ => pure ()) stopId
            -- The retry is installed on the fresh cell *before* this step's entry can appear in the
            -- channel's waiter list. A wake that takes a visible entry resolves the cell, and a resolution
            -- delivers the registered waiter to the settlement route, which for this waiter is the commit
            -- through its registration. Installing after the entry is visible would let an accepted wake
            -- find no waiter to deliver, leave the registration to the stop section while this step ran
            -- the retry inline, and so let the closed item settle beside that retry.
            Join.onReady j ctx (fun () ctx' => recvStep c k ctx')
            let regRef ← IO.mkRef (none : Option Nat)
            let remove : IO Unit := do
              match ← regRef.get with
              | some id => removeChannelWaiter c ctx.cancel id
              | none    => pure ()
            match ← Cancel.watch ctx.cancel remove with
            | none =>
                Sched.Executor.OwnerStop.cancel cap stopId
                pure ()
            | some watchId =>
                regRef.set (some watchId)
                -- Read-only second check: no dequeue before the commit is arbitrated. If a value is queued or
                -- the channel is closed, commit the retry through the registration, so the retry's own first
                -- check is what dequeues or reports closed under the lock; a refused commit leaves the channel
                -- as found, so `.closed` never follows a state mutation. A state change between this observation
                -- and the commit is harmless because the retry re-reads it. If the queue is empty and open, park
                -- the receiver; the installed continuation is the retry the wake delivers.
                let decision : ChanOutcome (RecvResult α) ← (Channel.toImpl c).state.atomically do
                  let st ← get
                  if ← liftM (ctx.cancel.isSet : BaseIO Bool) then
                    return .cancelled
                  else if st.size > 0 then return (.resolved .empty ([] : List Waiter))
                  else if st.closed then return (.resolved .closed ([] : List Waiter))
                  else
                    set { st with receivers := Waiter.mk j ownerWake ctx.resumeShared ctx.cancel (some cap) (some stopId) (some watchId) :: st.receivers, receiversLen := st.receiversLen + 1 }
                    return .parked
                match decision with
                | .parked => pure ()
                | .cancelled =>
                    Cancel.unwatch ctx.cancel watchId
                    Sched.Executor.OwnerStop.cancel cap stopId
                    pure ()
                | .resolved _ _ =>
                    Cancel.unwatch ctx.cancel watchId
                    let retry : Item := Item.ofDeferred ctx fun ctx' => recvStep c k ctx'
                    let _ ← commitSettlement (some ctx) cap stopId retry
                    pure ()

/-- Receive a value, parking the computation while the channel is empty and open. Queued values are delivered
first; once the queue is drained and the channel closed the result is `.closed`, distinct from any value. A
receiver whose step is one a runtime executor fires but which carries no close hook refuses before it parks and
reports `.closed` as well, since no settlement could reach a receiver parked there. A receiver whose owner
stopped before it committed a dequeue is settled `.closed` on its owner lane by its pre-registered close item,
which also removes its parked entry; a wake whose retry is refused by that registration enqueues nothing.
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
  let (r, dropped) ← (Channel.toImpl c).state.atomically do
    let (st, pruned) ← prune (← get)
    match dequeue st with
    | some (v, st') =>
      set { st' with senders := [], sendersLen := 0, sendersScanned := 0 }
      return ((.value v, st.senders), pruned)
    | none =>
      set st
      return ((if st.closed then .closed else .empty, ([] : List Waiter)), pruned)
  retireDropped dropped
  wakeAll none push r.2
  return r.1

/-- **Close the channel.** Idempotent: the second call is a no-op. Later sends are refused with `.closed` and
enqueue nothing; buffered values stay readable; every parked sender and receiver is woken. A parked sender's
retry finds the channel closed and reports `.closed`, and a parked receiver's retry takes a buffered value or
reports `.closed`, so nothing stays parked.

The wake takes each waiter's captured route, because this operation is plain `IO` and has no step context: a
channel waiter commits its retry through the owner-keyed close hook it registered, a waiter that recorded an
owner but no hook is delivered to that owner's foreign-safe pinned lane, and one that recorded neither uses its
captured **shared** route — the inject. A close may be issued from a handler step, a completion callback, or
the thread that owns no queue. The closed bit is set and both waiter lists are cleared in one critical section,
so a sender that registers after the bit is set cannot miss it — its own second critical section re-checks the
bit, and a stop that has already taken the registrations settles the waiter `.closed` without a retry.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close (c : Channel α) : IO Unit := do
  let (senders, receivers) ← (Channel.toImpl c).state.atomically do
    let st ← get
    if st.closed then return (([] : List Waiter), ([] : List Waiter))
    else
      set { st with closed := true, senders := [], receivers := [], sendersLen := 0,
                     receiversLen := 0, sendersScanned := 0, receiversScanned := 0 }
      return (st.senders, st.receivers)
  wakeAllShared senders
  wakeAllShared receivers

end Channel

/-- **The wait group's state**: the outstanding count and the computations parked for zero. The sweep fields
are the same bounded walk the semaphore and the channel use, so cancelled waiters are collected by list length
rather than on every operation. -/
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
