module

public import Std
public import LeanIn.Data.Deque
public import LeanIn.Sched.Pool
import LeanIn.Sched.PoolStep
public import LeanIn.Sched.OwnerCell
public import LeanIn.Model.Multi
public import LeanIn.Sched.Scheduler
public import LeanIn.Runtime.AtomicUInt64
import LeanIn.Runtime.PinnedCell
import LeanIn.Sched.LaneProvenance


public import Std.Sync.Mutex
public section
-- `Pool` is built on `OwnerRing`, whose ghost view is exact and whose operations need nothing from `α`:
-- holding a `Pool` does not require `Inhabited α`. The variable below is still carried for this file's own
-- declarations, once here rather than at each mention.
set_option linter.unusedSectionVars false

/-!
# The executor at P carriers

`Sched.Pool` is one worker's queue and `Sched.Scheduler` is the wake protocol's abstract state; this file is
where a *set* of them is held together, and the shape follows from one decision: **a worker's queue is its
own, and the inject is shared**. So each worker's pool has one `OwnerCell` (a `BaseMutex` and one state reference),
while the shared cell holds its fields behind one `Std.BaseMutex` in two state references: a compact hot state
(the inject's items, the parked count, the stopping flag, the served count and the wake tokens) and a cold
control and diagnostic state (the carrier count, the completion flag, the stop registrations, the owner-poll
sink and the broadcast counter). The parked count lives with the inject's contents because a push that must
unpark and a park that must re-check the inject are then the *same* critical section: that is what makes a
cross-carrier wake impossible to lose between the check and the wait. A carrier's pinned lane is a native
cell (`LeanIn.Runtime.PinnedCell`):
its queued payloads live in C memory outside Lean's marking traversal, its owner append and its owner-only
foreign backlog take no mutex, and its foreign submission path takes one cell-local submission mutex across
admission, marking, append and the readiness release-store. The owner's take pops its owner FIFO and its
owner-only backlog without the mutex, and only when the readiness word reports published inbound work does it
acquire the submission mutex, detach the whole inbound foreign list into the backlog in O(1), clear readiness in
the same section and release the mutex to pop one backlog item. A producer's unlock therefore synchronizes with
the owner's detach lock acquisition, so the marked append is visible to the owner, and the clear under that mutex
cannot race a producer between detach and clear. The readiness word lives in the cell, not in the shared cell: a
park loads it there, and the pusher stores it under the submission mutex, so a foreign enqueue no longer enters
the shared cell merely to publish readiness. `stop` closes every cell's admission before it publishes the
stopping flag, so the close and an admitted append are decided by that same submission mutex without the push
entering the shared cell. The push reports which happened (`Executor.PinnedAdmission`), so a producer whose
delivery needs an outcome can tell an accepted item from one the close left out.

## The critical sections, per queue

| queue | lock | transactions |
|---|---|---|
| worker `i`'s pool | its `OwnerCell` lock | take slot/flush/ring; a local submit into the ring; a local spawn into the slot; the tick; one thief's steal; a metrics read |
| the shared inject and its idle counters | the inject cell's one mutex | push one and unpark one parked worker; pop one; park (re-check the inject, record the park, wait); stop (set the flag, notify all); append or pop one owner-poll prompt; a metrics read |

**Lock order: pool → inject, everywhere.** The paths that take both are a local push whose placement
overflows and a take whose allowance has run out with the slot occupied; each takes its pool first. Nothing
takes the inject and then a pool, so two locks is the most any path holds and the order is total.

## Which worker, and what a worker is

The runtime's carrier shift is one carrier's shift: take from worker `i`'s own queue, then one steal
attempt, then the shared list; park when all three are empty. `fire` is the caller's, because what an item
*is* and how it is run belong to the layer above this one — the runtime passes `Item.fireWith` and the
worker's own route. The driver's path (`run`/`blockOn`) is worker `0`'s loop run **on the calling thread**,
through the same operations, which is why no existing scenario's driver changed.

`Executor.submit`/`spawn`/`take`/`takeReport`/`tick`/`work` are the driver's spelling of worker `0`'s
operations: the calling thread stands in for worker `0`, so a single-carrier path takes the same critical
sections a carrier does.

## Overlapping runs, and the one default-context session

Overlapping public `Runtime.run` calls on one executor are supported **only when a listener is bound and both
calls take that listener-bound default-context route**. What supports them there is one *serialized*
default-context driver rather than one driver per executor. A run's driver takes the default loop over for the
whole run (`Runtime.Io.takeover`), pumps it whenever the executor has nothing to take
(`Runtime.Io.driveOnce`), and gives it back when the run ends (`Runtime.Io.releaseDriver`). The lease behind
those calls is exclusive: the first caller to reach `takeover` drives, and a second caller on the same
executor waits there until that session is released. The waiting caller's root is already on the shared list,
so it needs no second loop — the active driver takes as worker `0` does (worker `0`'s pool, one steal when
the executor has several workers, then the shared list) and fires the waiting run's items as well. Executor
work and native submissions from both runs therefore interleave inside the one session, and the shim keeps
the submission queue's own arrival order under its own lock.

On this route completion is per run; the shared cell carries only the waits. Each `Runtime.run` keeps its own
`done` cell, so a completion ends the run that recorded it and no other. A run whose completion was recorded
while another session was driving finds its own completion as soon as it acquires the lease, and releases it
at once. The cell's `wakes` counts completion tokens for a driver parked in `waitForWork`: a token recorded
before the park is seen by it, and the wait it releases consumes one, so under the lease one run's completion
cannot erase an unfinished driver's latest wake or make it spin. `finished` remains the level-triggered
condition `waitFinished` awaits on its own condition variable. Neither is a stop condition for another run's driver.

**Overlapping `Runtime.run` calls with no listener bound are not supported on one executor.** Such a call
creates a loop context of the caller's own and drives it on the caller's thread (`Runtime.Io.CarrierLoop`),
so two of them are two drivers on one executor with no lease between their parks. The shared cell's wake
tokens are a single pool for every driver on the executor, not one pool per run: with both drivers parked, one
run's return can consume the token that was the other run's wake, and the other then waits for a completion it
was never told arrived. That is a possible lost wake, which is why the listener-bound route above is the only
supported overlapping `Runtime.run` shape on one shared executor.

`runCarriersWait` is a different rule, not a variant of this one. It starts its own carriers, each drives the
loop context it owns (`Runtime.Io.CarrierLoop`), and the calling thread only awaits the completion and
carrier-exit cells without driving anything. Those loops are independent and stay owner-bound, driven only by the thread that owns them;
they are a distinct mechanism from the listener-bound route, which does not replace them. That route uses one
default context with one active driver, and its exclusive session is not a claim that any loop may be driven
from two threads.

**What is not supported:** two threads driving one loop at once — a `uv_run` iteration or its event drain — is
not made safe by any of this. The lease is the exclusion that keeps it from happening on the default context:
a second driver of the same default context waits for the session instead of running beside it. The supported
shape for overlapping listener-bound runs is this serialized driver with interleaved work, not concurrent
`uv_run` of the same context.

## The local route, and why an owner-made local push owes no wake

A push into worker `i`'s own queue owes no wake only when the calling thread is worker `i`'s own driver: the
runtime's firing-lane registration (`LeanIn/Sched/LaneProvenance`) names this executor instance and worker `i`'s
normalized index. On the ordinary route that is every local push: a step's own re-enqueue takes the route of the
worker firing it (`Ctx.resume`), from that worker's own thread. A resume that is not a step's own — the two seam
completions (`Runtime/Leaf.lean`'s leaf continuations and `Runtime/Blocking.lean`'s blocking completion), the
harness clock's fire, `Runtime.Handle.spawn`, and roots submitted to the shared list — takes the **shared** route,
whose push appends to the inject and unparks a parked waiter *inside that section* (`Executor.pushItems`);
`runFresh` and `run`'s fresh branch fire the root on the caller and reserve worker `0` for that calling thread,
with carriers starting at index `1`. Delivery to worker `0`'s lane is guaranteed only for the client created in
the caller-rooted step and that stored client's completion/submission chain; a client a continuation creates
later, after resuming on a carrier, binds to that continuation's current loop. That is the model's `pushLocal`
premise (`docs/interface.md`'s obligation table) as an implementation fact for the ordinary route, rather than
a convention.

**A foreign maker's local push wakes.** A thread that is not worker `i`'s registered driver — one on no lane, on
another worker's lane, or on another executor's — can still call an entry that places on worker `i`'s own queue
(`Runtime.Spawn.spawn` on worker `0`, `Executor.spawnInto`/`submitInto`). The pool append is the same transaction, but
the maker also publishes worker `i`'s per-carrier local-ready word with a release store, then enters the shared
inject section and broadcasts on the condition variable when waiters are parked (`Executor.signalLocalReady`).
Both park predicates — `Executor.park` for worker `i` and `Executor.waitForWork` for the driver standing in for
worker `0` — read that word inside the inject section, so the two sections cannot pass each other: when the
pusher's section runs first, the release store is visible through the inject mutex before the parker evaluates
its predicate; when the parker's section runs first, its wait is recorded and the pusher's later section
broadcasts. The park's exit clears the word before the owner returns to its take loop, so a stale word cannot
make a later park return early. The owner path keeps its shape: one pool transaction, no inject section, no
readiness store and no wake.

**The group-connection exception.** A connection accepted through `Runtime.serveGroupCarriers` is placed by its
own route: its wrapper installs the accepting worker and the connection's two pinned verbs (`Conn.setDelivery`)
before the body's first step, so the accept loop, that first step and the connection's completions are enqueued
on that worker's pinned lane. A push the owner makes — the loop draining a raw completion, or an awaited delivery
from the worker recorded on the connection — takes `Executor.pushPinnedOwnerRaw`: the private cell append, no
mutex, no readiness word, no wake. A delivery from another thread — a timer firing off-owner, or a sibling acceptor aborting this
accept (`Listener.abortAcceptForeign`) — takes `Executor.tryPushPinnedRaw`: the foreign submission path's lane,
readiness word and broadcast, or a reported refusal once `stop` has closed the lane; a call from the worker's
registered driver on an executor that is not stopping takes the lock-free owner append there instead and issues
no wake. An awaited completion picks between the two verbs by comparing the registering step's recorded worker
with the accepting worker recorded on the connection, and an unknown worker takes the foreign verb; a raw
completion states its identity at the call site. On this route, therefore, a thread other than the owner can
write the lane. The body's completion still takes the ordinary local route, so the registry's join can collect
it.

**The removed `poked` flag and the maker-keyed rule.** The third off-owner local push —
`LeanIn/Task/Basic.lean`'s `Async.await` and `select`, which registered `ctx.resume` on a `Join` cell and had
it run on whichever carrier resolved the cell — was once covered by a per-worker wake flag recorded in the shared
cell plus a broadcast, so the owner was among the woken. That flag was removed with the rebinding, which left
the owner-route push classified by its route alone even when another thread made it; a foreign maker's push
into a worker's own queue then woke nobody and was invisible to a recorded park. The local-ready word above
closes that case on the maker rather than on the route: the owner thread's append still makes one pool
transaction and takes no inject section, while a foreign maker publishes readiness and broadcasts before the
owner can sleep through it. `docs/decisions.md`'s D22 records the old flag by name. Routing that await site
through `resumeShared` instead was rejected then and stays rejected: the route on the cell is the awaiter's but
the continuation runs on the resolver, so a shared route would send every await continuation through the shared
list and let a chain cross a carrier on a tree where nothing was stolen.

The parallel entry starts `p` dedicated carriers and submits the program's root to the shared list, and the
caller **only waits** on the program's completion (`Runtime.runCarriers`, `Executor.waitFinished`); it does
not run worker `0`'s loop, because worker `0` already has a carrier thread.

## What a transient write does to a count

Every transaction that changes a pool's held work composes with the pool's own count laws
(`Pool.toRing_inFlight`, `Pool.take_inFlight`, `Pool.flushSlot_inFlight`): the flush is the only path where
an item *leaves* the pool without being taken, and the append the flush performs on the shared list is what
completes its accounting.
-/

namespace LeanIn.Sched

variable {α : Type} [Inhabited α]

/-- **What a worker's fire supplies**: how to enqueue an item on the worker that is firing. The step's body
receives it at fire time, which is what makes a chain follow the worker that ran its parent rather than the
worker that spawned it.

A structure rather than a bare function type, and that is a typing fact rather than taste: a field whose type
is a function *mentioning the item type in its domain* — `act : (Item → BaseIO Unit) → IO Unit` — is a
non-positive occurrence, and Lean refuses to declare the item at all. A structure applied to the item type is
positive, so the route is one, and `enqueue` is the function. -/
structure Route (α : Type) where
  /-- Enqueue an item on the worker that supplied this route. -/
  enqueue : α → BaseIO Unit

/-- The route a function gives: the shape a caller that already has the enqueue function uses. -/
def Route.ofFn {α : Type} (f : α → BaseIO Unit) : Route α := ⟨f⟩

/-- What one carrier has fired, the thread it ran on, and the nanoseconds of the installed clock it spent
inside them.

Measured only by a metered executor, and a duration needs a clock: under the live clock this is
`IO.monoNanosNow`, under a driver's virtual clock it is virtual nanoseconds, which do not advance while work
runs. So `busyNanos` is a reading to print rather than a quantity to assert. The `tid` is the runtime's own lane
binding as it stood when the carrier started, recorded through `Executor.recordCarrierTid`, which is what makes
"which carriers ran anything" readable without the client keeping its own log. -/
structure CarrierCounters where
  /-- The carrier's thread id, written by the runtime's carrier loop through `Executor.recordCarrierTid`; a
  caller can neither supply the id nor choose the lane. -/
  tid       : UInt64 := 0
  /-- Items this carrier ran. -/
  fired     : Nat := 0
  /-- Nanoseconds of the installed clock spent inside them. -/
  busyNanos : Nat := 0
deriving Inhabited, Repr

/-- Aggregate task lifecycle counters for one metered executor. The three fields are independent relaxed atomic
additions read with acquire loads, so a snapshot is a sequence of readings rather than one instant; each value is a
native 64-bit counter that wraps modulo `2^64`. No clock is read. -/
structure TaskLifecycleCounters where
  /-- Spawned task handles counted at admission or launch. -/
  spawn     : Nat := 0
  /-- Spawned tasks whose root step body was entered. -/
  firstFire : Nat := 0
  /-- Spawned task tokens whose first-wins settlement was recorded. -/
  settle    : Nat := 0
deriving Inhabited, Repr, BEq

/-- **One metered executor's lifecycle counter cells.** Three native 64-bit atomics behind a private constructor:
each note is one relaxed atomic add and wraps modulo `2^64`, a read is three independent acquire loads, and no
operation takes a mutex or reads a clock. Allocation happens only at construction. -/
structure TaskLifecycle where
  private mk ::
  private spawnCell     : LeanIn.Runtime.AtomicUInt64
  private firstFireCell : LeanIn.Runtime.AtomicUInt64
  private settleCell    : LeanIn.Runtime.AtomicUInt64

/-- Allocate one lifecycle counter set: three zero-initialized native atomic words. -/
def TaskLifecycle.new : IO TaskLifecycle := do
  let spawnCell ← LeanIn.Runtime.AtomicUInt64.new 0
  let firstFireCell ← LeanIn.Runtime.AtomicUInt64.new 0
  let settleCell ← LeanIn.Runtime.AtomicUInt64.new 0
  return ⟨spawnCell, firstFireCell, settleCell⟩

/-- Record one counted spawn. -/
def TaskLifecycle.noteSpawn (lc : TaskLifecycle) : IO Unit := do
  let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed lc.spawnCell (1 : UInt64)
  pure ()

/-- Record one counted first firing. -/
def TaskLifecycle.noteFirstFire (lc : TaskLifecycle) : IO Unit := do
  let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed lc.firstFireCell (1 : UInt64)
  pure ()

/-- Record one counted settlement. -/
def TaskLifecycle.noteSettle (lc : TaskLifecycle) : IO Unit := do
  let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed lc.settleCell (1 : UInt64)
  pure ()

/-- Read the three lifecycle counters as independent acquire loads. -/
def TaskLifecycle.read (lc : TaskLifecycle) : IO TaskLifecycleCounters := do
  let spawn := (← LeanIn.Runtime.AtomicUInt64.loadAcquire lc.spawnCell).toNat
  let firstFire := (← LeanIn.Runtime.AtomicUInt64.loadAcquire lc.firstFireCell).toNat
  let settle := (← LeanIn.Runtime.AtomicUInt64.loadAcquire lc.settleCell).toNat
  return { spawn, firstFire, settle }

namespace Executor

/-- **What an executor enqueue did.** A result rather than a discarded value because the two outcomes differ to
the producer: an `accepted` item was enqueued and owes a delivery, while a `refused` item was not enqueued at
all — `stop` has closed admission, and the owners' final drain covers only what was accepted before that close.
A producer whose delivery has to be paired with an observable outcome reads this and stops producing for the
stopped executor instead of assuming the queue took the item. The same two outcomes are reported by the foreign
pinned push (`Executor.tryPushPinnedRaw`) and by the raw shared push (`Executor.tryPushInjectRaw`). -/
inductive PinnedAdmission where
  /-- The item was enqueued and owes one delivery: on the owner's lane (whose readiness word is set) or on the
  shared list. -/
  | accepted
  /-- The executor has closed admission: nothing was appended, no readiness word was set, and no waiter was
  notified. -/
  | refused
deriving Inhabited, BEq, Repr

/-- The representation of an executor's identity token: the serial number `Executor.new` minted for it. Private,
so the public token type has no numeric projection and no consumer can name the number behind one. -/
private structure OwnerTokenImpl where
  /-- The executor's own serial number, unique among the executors one process builds. -/
  serial : Nat

namespace OwnerToken

/-- The operations behind an owner token, kept in a private spec so the public type has no public constructor
and no numeric eliminator. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a mint produced. -/
  ofImpl : OwnerTokenImpl → ty
  /-- Unwrap a value for the comparison inside this file. -/
  toImpl : ty → OwnerTokenImpl

private def specImpl : Spec where
  ty := OwnerTokenImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end OwnerToken

/-- **A stable identity for one executor instance.** Minted exactly once by `Executor.new` and carried by every
`Task.Ctx` that executor fires, so an owner-only operation can tell two executors' worker `0` apart. A token
rather than a number: its representation is the private spec above, so a caller can pass one and compare it with
`OwnerToken.same`, but cannot construct one, read a serial out of it, or derive it from a worker index. -/
def OwnerToken : Type := (OwnerToken.spec).ty

namespace OwnerToken

/-- Runtime implementation of `OwnerToken.ofImpl`: `OwnerToken` is the private spec's opaque alias of
`OwnerTokenImpl`, and the spec's `ofImpl` is the identity, so the runtime value is the implementation record
itself. -/
private unsafe def ofImplFast (i : OwnerTokenImpl) : OwnerToken := unsafeCast i

@[implemented_by ofImplFast, inline]
private def ofImpl (i : OwnerTokenImpl) : OwnerToken := (OwnerToken.spec).ofImpl i

/-- Runtime implementation of `OwnerToken.toImpl`: the token's runtime representation is the private
`OwnerTokenImpl` record, and the spec's `toImpl` is the identity. -/
private unsafe def toImplFast (t : OwnerToken) : OwnerTokenImpl := unsafeCast t

@[implemented_by toImplFast, inline]
private def toImpl (t : OwnerToken) : OwnerTokenImpl := (OwnerToken.spec).toImpl t

/-- The next unused serial number. Global because the identity of an executor is minted before any executor
holds it, and every mint must be unique even when two executors are built concurrently. -/
private initialize serialCounter : Std.Mutex Nat ← Std.Mutex.new 0

/-- Mint one executor's identity. Private: `Executor.new` is the only caller, so no other declaration can mint a
token that would name no executor. -/
private def mint : IO OwnerToken := do
  let serial ← serialCounter.atomically do
    let n ← get
    set (n + 1)
    return n
  return ofImpl ⟨serial⟩

/-- **Whether two tokens name the same executor instance.** The identity comparison an owner check makes; not a
`BEq` instance, so a token cannot be compared accidentally where a value comparison was meant. -/
@[inline] def same (a b : OwnerToken) : Bool :=
  let ia := toImpl a
  let ib := toImpl b
  ia.serial == ib.serial

end OwnerToken

/-- **The stable identity of one worker of one executor**: the executor's minted token paired with the worker
index, and nothing else. The constructor is private and the only mint is `Executor.workerId`, so a value is
always a real executor's real worker; it is data that can be carried across a boundary (a lane selector, an
owner check) without the holder being able to re-point it at another worker or another executor.

The pair is not a convenience for one number. The token alone cannot tell two workers of one executor apart,
and the index alone cannot tell two executors apart: a delivery from another executor's worker `0` names the
same index as this one's, so an owner decision has to compare both halves. -/
structure WorkerId where
  private mk ::
  /-- The minted identity of the executor this worker belongs to. -/
  token : Executor.OwnerToken
  /-- The worker's index on that executor, normalized to the carrier count when it was minted. -/
  index : Nat

end Executor

/-- **The fields one shared executor cell carries**: the inject's items and the idle bookkeeping, under one
lock.

The live cell in `Executor` keeps the hot fields (`items`, `parked`, `stopping`, `served`, `wakes`) in one
compact state reference and the cold control and diagnostic fields in a second, guarded by the same
`Std.BaseMutex`, so a per-item push or pop transaction loads and stores only the compact hot state. This
structure remains the named declaration of the cell's fields.

`served` is what this cell has handed out, so the composition's own take count is the sum of the places an
item can be taken from — every worker's pool, and here. -/
structure InjectState (α : Type) where
  /-- The shared queue: external wakes and every worker's overflow. Unbounded. -/
  items    : Deque α := {}
  /-- Waiters parked now: every wait records itself — the carriers and the calling-thread driver alike — and
  this is the count a push tests before it notifies waiters. -/
  parked   : Nat := 0
  /-- Carriers in total. Constant: carriers neither arrive nor leave. -/
  total    : Nat := 0
  /-- Set by `stop`. -/
  stopping : Bool := false
  /-- Items this cell has served. -/
  served   : Nat := 0
  /-- **The completion condition `waitFinished` awaits.**

Set by `noteFinished`, cleared by `clearFinished` at a run's start. It is level-triggered, which is what a
polling caller needs: a completion that arrived before the poll is still read. It is deliberately *not* the
driver's park predicate any more — one flag cleared by another run's start erases an in-flight driver's last
wake, and one flag left set makes an unfinished driver return from its park and spin. The driver's park waits
on `wakes`. -/
  finished : Bool := false
  /-- **Completion wake tokens for the driver's shared-cell wait.** One per `noteFinished`, consumed by the
wait the notification releases. A token recorded before a driver parks is still seen by that park, so a
completion cannot fall between the driver's own completion check and its wait; and a driver that wakes for a
completion that is not its own consumes at most one token and parks again, so no unfinished driver spins on a
stale completion. Overlapping runs therefore neither erase each other's wake nor inherit one without bound. -/
  wakes    : Nat := 0
  /-- **How many foreign pinned enqueues broadcast.** Counted only where the foreign path issues `notifyAll`
  with a waiter parked, so a reading separates an owner-made enqueue (which cannot wake anyone) from a foreign
  delivery (which must). A diagnostic reading, not a scheduling input. -/
  pinnedBroadcasts : Nat := 0
  /-- **Stop-time settlement items, `(number, owner WorkerId, item)`, keyed by owner.** A settlement whose
  waiter no further delivery will reach once the executor closes registers here before it parks, carrying the
  full capability — the executor's minted token and the worker index — so the entry names its owner rather than
  an index that could belong to another executor. `stop` places every one on that owner's pinned lane inside the
  same section that publishes `stopping`, so no owner observes the close before its settlement is queued and the
  take or final drain serves it on that owner's carrier. A registration removed first (`Executor.cancelStop`) is
  not run; one that arrives after `stopping` is answered `none` and is never retained. -/
  stopHooks : List (Nat × Executor.WorkerId × α) := []
  /-- The next stop registration number. -/
  stopHookNext : Nat := 0
  /-- **The owner-poll sink: prompts and items only an owner driver fires.** One per executor, and not a second
  shared list: a producer appends here and wakes through the existing condition variable, while the owner's own
  take (`Executor.takeFor` at worker `0`) fires what it finds. It is the stop drain's own continuing use and a
  served body's post-close outcome, so it stays open after `stop` — unlike the shared list's admission, an
  append here is never refused. Each entry keeps the session key it was offered under, so one session's close
  takes only its own entries and an entry whose session retired is never handed to another session. Kept in the
  shared cell so an append and the park predicate that must see it are the same critical section. -/
  pollItems : Deque (Nat × α) := {}
  /-- **The live owner poll sessions, each under the key `beginOwnerPoll` minted.** A serving route registers
  once, before it can park on the sink, and retires exactly its own key when its drain has completed. The key is
  the one-shot claim: a second `endOwnerPoll` for the same key finds it absent and changes nothing, so two
  completion paths of one session cannot decrement anything twice, and one session can never retire another's. -/
  pollSessions : List Nat := []
  /-- The next unused owner poll session key. -/
  pollNext : Nat := 0
  /-- **Whether the live session set is empty.** Open while a session is live; when the last key retires the
  sink closes, and no key can append afterwards. That close is what makes an owner's exit race-safe: once it
  observes the sink closed, no offer can land behind the drain it is about to leave. A later `beginOwnerPoll`
  reopens it. Initialised closed, because an executor no serving route has touched has no drain to keep alive.
  Offers are gated per key (see `offerOwnerItem`); this flag is only the drain's exit condition. -/
  pollClosed : Bool := true
deriving Inhabited

/-- **The compact hot state of the shared cell**: the fields every per-item push, pop, wake and park
transaction reads or writes. -/
private structure InjectHot (α : Type) where
  /-- The shared queue: external wakes and every worker's overflow. -/
  items    : Deque α := {}
  /-- Waiters parked now: every wait records itself, and a push tests this count before it notifies. -/
  parked   : Nat := 0
  /-- Set by `stop`. -/
  stopping : Bool := false
  /-- Items this cell has served. -/
  served   : Nat := 0
  /-- Completion wake tokens for the driver's shared-cell wait. -/
  wakes    : Nat := 0
deriving Inhabited

/-- **The cold control and diagnostic state of the shared cell**: the carrier count, the completion level
flag, the stop registrations, the owner-poll sink and the foreign-broadcast counter. -/
private structure InjectCold (α : Type) where
  /-- Carriers in total. Constant: carriers neither arrive nor leave. -/
  total            : Nat := 0
  /-- The level-triggered completion condition `waitFinished` awaits. -/
  finished         : Bool := false
  /-- How many foreign pinned enqueues broadcast to a parked waiter. -/
  pinnedBroadcasts : Nat := 0
  /-- Stop-time settlement items, `(number, owner WorkerId, item)`, keyed by owner. -/
  stopHooks        : List (Nat × Executor.WorkerId × α) := []
  /-- The next stop registration number. -/
  stopHookNext     : Nat := 0
  /-- The owner-poll sink: prompts and items only an owner driver fires. -/
  pollItems        : Deque (Nat × α) := {}
  /-- The live owner poll sessions, each under the key `beginOwnerPoll` minted. -/
  pollSessions     : List Nat := []
  /-- The next unused owner poll session key. -/
  pollNext         : Nat := 0
  /-- Whether the live session set is empty. -/
  pollClosed       : Bool := true
deriving Inhabited

/-- **The shared executor cell**: one `BaseMutex` guarding a compact hot state reference and a cold control and
diagnostic state reference. Every transaction still takes the one lock; a hot or cold transaction loads and
stores only its own reference, and one that spans both fields loads and stores both under the same lock. -/
private structure InjectCell (α : Type) where
  /-- The one lock every shared-cell transaction takes. -/
  mutex : Std.BaseMutex
  /-- The compact hot dispatch and wake state. -/
  hot   : IO.Ref (InjectHot α)
  /-- The cold control and diagnostic state. -/
  cold  : IO.Ref (InjectCold α)

/-- Create one shared cell with the given carrier count and all other fields at their defaults. -/
private def InjectCell.new {α : Type} (workers : Nat) : IO (InjectCell α) := do
  let mutex ← Std.BaseMutex.new
  let hot ← IO.mkRef (default : InjectHot α)
  let cold ← IO.mkRef ({ total := workers } : InjectCold α)
  return ⟨mutex, hot, cold⟩

/-- Take the cell's one lock and release it in `finally`, the same `BaseMutex` pair `OwnerCell` uses. -/
private def InjectCell.withLock {α : Type} {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    [MonadFinally m] (cell : InjectCell α) (action : m β) : m β := do
  try
    (MonadLiftT.monadLift (m := BaseIO) (n := m) cell.mutex.lock : m Unit)
    action
  finally
    (MonadLiftT.monadLift (m := BaseIO) (n := m) cell.mutex.unlock : m Unit)

/-- Run a transition over the hot state under the cell's one lock. -/
private def InjectCell.atomicallyHot {α : Type} {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    [MonadFinally m] (cell : InjectCell α) (k : Std.AtomicT (InjectHot α) m β) : m β :=
  cell.withLock (m := m) (k cell.hot)

/-- Run a transition over the cold state under the cell's one lock. -/
private def InjectCell.atomicallyCold {α : Type} {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    [MonadFinally m] (cell : InjectCell α) (k : Std.AtomicT (InjectCold α) m β) : m β :=
  cell.withLock (m := m) (k cell.cold)

/-- Run a transition that spans the hot and cold states under the cell's one lock. -/
private def InjectCell.atomicallyBoth {α : Type} {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    [MonadFinally m] (cell : InjectCell α)
    (k : IO.Ref (InjectHot α) → IO.Ref (InjectCold α) → m β) : m β :=
  cell.withLock (m := m) (k cell.hot cell.cold)

/-- Wait on the condition variable until a hot-state predicate holds, then run the hot-state action, all
under the cell's one lock and released in `finally`, mirroring `Std.Mutex.atomicallyOnce`. -/
private def InjectCell.atomicallyOnceHot {α : Type} {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    [MonadFinally m] (cell : InjectCell α) (cv : Std.Condvar)
    (pred : Std.AtomicT (InjectHot α) m Bool) (k : Std.AtomicT (InjectHot α) m β) : m β :=
  let _ : MonadLift BaseIO (Std.AtomicT (InjectHot α) m) := ⟨liftM⟩
  cell.atomicallyHot (m := m) do
    cv.waitUntil cell.mutex pred
    k

/-- Wait on the condition variable until a cold-state predicate holds, then run the cold-state action, all
under the cell's one lock and released in `finally`, mirroring `Std.Mutex.atomicallyOnce`. -/
private def InjectCell.atomicallyOnceCold {α : Type} {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    [MonadFinally m] (cell : InjectCell α) (cv : Std.Condvar)
    (pred : Std.AtomicT (InjectCold α) m Bool) (k : Std.AtomicT (InjectCold α) m β) : m β :=
  let _ : MonadLift BaseIO (Std.AtomicT (InjectCold α) m) := ⟨liftM⟩
  cell.atomicallyCold (m := m) do
    cv.waitUntil cell.mutex pred
    k

/-- Wait on the condition variable until a predicate spanning the hot and cold states holds, then run the
action, all under the cell's one lock and released in `finally`, mirroring `Std.Mutex.atomicallyOnce`. -/
private def InjectCell.atomicallyOnceBoth {α : Type} {m : Type → Type} [Monad m] [MonadLiftT BaseIO m]
    [MonadFinally m] (cell : InjectCell α) (cv : Std.Condvar)
    (pred : IO.Ref (InjectHot α) → IO.Ref (InjectCold α) → m Bool)
    (k : IO.Ref (InjectHot α) → IO.Ref (InjectCold α) → m β) : m β :=
  let _ : MonadLift BaseIO (Std.AtomicT (InjectHot α) m) := ⟨liftM⟩
  cell.atomicallyBoth (m := m) fun hotRef coldRef => do
    cv.waitUntil cell.mutex (pred hotRef coldRef)
    k hotRef coldRef

/-- The composition's own accounting, read component by component: every worker's pool and pinned lane, the shared
list, the owner-poll sink's pending items, and the two counters that say what has left. `held` uses the same sum
formula as the model's `Multi.held` plus the sink's pending items; the sink is one per executor (not one per
worker) and only items owed a firing are counted, not its keyed session list. Because the components are read
under separate locks in sequence, a `Snapshot` is not one globally atomic view and not a claim of a reachable
model state. -/
structure Snapshot (α : Type) (cap : Nat) where
  /-- Every worker's pool, read under its own lock. -/
  workers      : List (Pool α cap)
  /-- **Every worker's owner-only pinned lane, as a scalar depth**, in worker order. The queue itself is the
  native cell (`LeanIn.Runtime.PinnedCell`) and never a Lean container, so a snapshot carries one `Nat` per
  worker rather than the payloads it cannot account for. -/
  pinned       : List Nat
  /-- The pinned lane's take count per worker, in worker order: an owner's take from its own lane is work
  served, so it belongs in `taken` beside the pools' own count. -/
  pinnedTaken  : List Nat
  /-- The shared list's contents, oldest first. -/
  inject       : List α
  /-- What the shared cell has served. -/
  injectServed : Nat
  /-- **The owner-poll sink's pending items, oldest first.** A prompt is work the serving owner still has to
  fire, so it counts as ready beside the pools, the pinned lanes and the shared list; reading it here is what
  keeps a public no-residue observation truthful when a prompt is still owed a firing. -/
  ownerPoll    : List α
  /-- Waiters parked now, each wait having recorded itself. -/
  parked       : Nat
  /-- How many foreign pinned enqueues broadcast to a parked waiter. An owner-made enqueue cannot increment
  this; a foreign delivery with a waiter parked does. -/
  pinnedBroadcasts : Nat
  /-- Carriers in total. -/
  total        : Nat
  /-- Set by `stop`. -/
  stopping     : Bool

/-- Work ready to be taken anywhere: every worker's own queue, its pinned lane, the shared list, and the
owner-poll sink's pending items. -/
def Snapshot.held (s : Snapshot α cap) : Nat :=
  (s.workers.map Pool.inFlight).sum + s.pinned.sum + s.inject.length + s.ownerPoll.length

/-- Work taken so far: what the workers served from their pools and pinned lanes, plus what the shared cell
did. -/
def Snapshot.taken (s : Snapshot α cap) : Nat :=
  (s.workers.map Pool.taken).sum + s.pinnedTaken.sum + s.injectServed

/-- **The projection onto the model, partial by construction.** A scalar depth cannot reconstruct the payloads a
non-empty lane holds, so the projection is exact only when every pinned depth is zero: then the model's empty
lanes state the truth and the projection is `some`. Any non-zero depth is `none` — synthesizing an empty lane
would assert that no item is queued while one is. The projection is a diagnostic reading, not a claimed
reachable state.

The reconstruction chooses which carriers were parked (the first `parked` of them), because the cell keeps a
count rather than flags; that choice is made only for a snapshot whose pinned lanes are empty, so it cannot name
a carrier whose lane holds an item. -/
def Snapshot.toModel (s : Snapshot α cap) : Option (Model.Multi α cap) :=
  if s.pinned.any (fun depth => depth ≠ 0) then none
  else
  some
  { workers  := s.workers.map Pool.toModel
    -- Every depth is zero here, so the empty lanes are exact rather than invented for a missing payload list.
    pinned   := s.pinned.map (fun _ => [])
    inject   := { items := s.inject }
    -- `parked` counts waiters, and the driver that waits on the shared cell is not a carrier, so a parked
    -- driver can carry the count past the carrier count; the model's flags are one per carrier, and `min`
    -- keeps the list that length (`total - parked` saturates to zero past the end).
    parked   := List.replicate (min s.parked s.total) true ++ List.replicate (s.total - s.parked) false
    stopping := s.stopping
    -- The projection covers the modeled composition only, so the owner-poll sink's pending prompts are
    -- left out of `pushed` here even though `held` counts them as ready work.
    pushed   := (s.held - s.ownerPoll.length) + s.taken
    taken    := s.taken }

/-! The owner-only pinned lane itself is `LeanIn.Runtime.PinnedCell`: a native cell holding the payload references
in C memory, with an owner-only FIFO, a submission-mutex-protected inbound foreign queue, an owner-only foreign
backlog filled by an O(1) detach of that inbound list, and its readiness word. Its payloads never enter the ring,
the LIFO slot, the shared inject, a flush, or a thief's reach, so the only way one leaves is the owner taking it. -/

/-- An executor: one `OwnerCell` per worker's pool, one native pinned cell per worker, one mutex over the shared
cell, and one condvar every park waits on. -/
structure Executor (α : Type) (cap : Nat) where
  private mk ::
  /-- One pool per carrier, each behind its own lock. A pool's ring is an `OwnerRing` over the two-list
  `LeanIn.Data.Deque`: the capacity is the model's bound rather than an in-place `Array`'s, and the store is
  never written in place, so a transaction stores only the value it computed and pays no placeholder cell or
  cap-sized copy. -/
  private workers           : Array (OwnerCell (Pool α cap))
  /-- **One native pinned cell per carrier.** The queue lives in C memory, outside Lean's marking traversal, and
  only its owner takes from it. A foreign submission takes the cell's submission mutex across admission, mark,
  append and readiness; the owner's private append, its backlog drain and its readiness read take no mutex, and
  it takes the submission mutex only to detach a published inbound foreign list in O(1). -/
  private pinned            : Array LeanIn.Runtime.PinnedCell
  /-- **One local-ready word per carrier**, published with a release store by a foreign maker that appends to
  that worker's pool and read with an acquire load by the worker's park predicate under the inject mutex. It is
  the local queue's readiness signal, separate from the pinned cell's word because the pool append is a Lean
  container transaction rather than a pinned-cell submission. -/
  private localReady        : Array LeanIn.Runtime.AtomicUInt64
  /-- **One pool-occupancy word per carrier**, written under that worker's `OwnerCell` lock after every
  mutation of its pool and read with acquire loads: bit 0 when the ring is nonempty, bit 1 when the LIFO slot
  is occupied, bit 2 when `lifoPolls` is nonzero. A zero word says exactly that the pool holds nothing and
  has no spent allowance to refresh, so an ordinary take can skip the pool lock; any other word takes the
  existing locked path. -/
  private poolBits          : Array LeanIn.Runtime.AtomicUInt64
  /-- **Every per-carrier array holds one cell per carrier, and none is empty.** `Executor.new` builds them
  from one count and never from zero, so an index taken modulo `workers.size` — or `pinned.size`, which is
  that same count — is always in range: there is no fallback cell for an index that cannot occur. -/
  private sizePos : 0 < workers.size ∧ 0 < pinned.size
  /-- The local-ready array is built from the same count and is therefore nonempty as well. -/
  private localReadyPos : 0 < localReady.size
  /-- The pool-occupancy array is built from the same count and is therefore nonempty as well. -/
  private poolBitsPos : 0 < poolBits.size
  /-- **Preallocated boundary counter cells, one pair per carrier.** Each pair holds worker `i`'s recorded
  waits entered (park) and exited (unpark), updated by relaxed atomic adds only at the
  `Executor.park`/`Executor.waitForWork` wait boundary. Built once by `Executor.new` from the carrier count,
  so the plain item path allocates nothing and takes no lock or clock read for them. -/
  private boundary : Array (LeanIn.Runtime.AtomicUInt64 × LeanIn.Runtime.AtomicUInt64)
  /-- The boundary-counter array is built from the same count and is therefore nonempty. -/
  private boundaryPos : 0 < boundary.size
  /-- The shared cell: one mutex guarding a compact hot state reference (list, parked count, stopping flag,
  served count, wake tokens) and a cold control and diagnostic state reference. The *cell* says a carrier is
  parked; only the condvar makes a thread sleep, and a push notifies under the same lock a park re-checks its
  predicate under. -/
  private inject            : InjectCell α
  private cv                : Std.Condvar
  /-- Dedicated condition variable for the level-triggered completion wait `waitFinished`: a caller waiting for
  the program to finish does not compete with carriers for `notifyOne` wakes on `cv`. -/
  private finishedCv        : Std.Condvar
  /-- **How many carrier threads have left `launchCarrier`**, guarded by this mutex together with
  `carrierExitCv`: the exit count and its wake share one section, so a carrier that leaves around a waiter's
  check is always observed by `waitCarrierExitOrReady`. -/
  private carrierExitState  : Std.Mutex Nat
  /-- Condition variable notifying every waiter of `carrierExitState` when a carrier leaves. -/
  private carrierExitCv     : Std.Condvar
  /-- **Lock-free read mirrors of the polling predicates**, updated under the inject mutex and published with
  release stores: `stopping`, `finished`, and the pending owner-poll item count. Readers acquire the mirror so
  a lock-free observation never misses a transition while the authoritative decisions stay under the lock. -/
  private stoppingMirror    : LeanIn.Runtime.AtomicUInt64
  private finishedMirror    : LeanIn.Runtime.AtomicUInt64
  private pollPendingMirror : LeanIn.Runtime.AtomicUInt64
  /-- **Lock-free occupancy mirror of the shared list**, updated under the inject mutex with a release store:
  `1` while `items` holds at least one element and `0` when it is empty. `Executor.popInject` reads it with
  an acquire load and skips the inject mutex only on zero; a stale nonzero takes the existing locked path. -/
  private injectPendingMirror : LeanIn.Runtime.AtomicUInt64
  /-- Whether a carrier accumulates `counters`. Off for `Executor.new`, on for a metered executor: the
  default item path pays one test of this field and neither a lock nor a clock read. -/
  private metered           : Bool
  /-- Optional aggregate task lifecycle counters, present only on a metered executor. -/
  private lifecycle         : Option TaskLifecycle
  /-- Per-carrier accumulators, one entry per carrier, index `i` for worker `i`. Written by a carrier when
  it starts and around each item it runs, and read by a metrics read; a read copies a few scalars per
  carrier, mutates nothing and notifies nobody; holding the counters lock can nevertheless contend with
  and delay a carrier's accrual. -/
  private counters          : Std.Mutex (List CarrierCounters)
  /-- **The public compatibility wake this executor runs whenever installed**, kept for a bare executor whose
  owner installs `Executor.setCarrierWake` — a counting wake in a bare-executor fixture or the runtime's
  process-wide `wakeOwnerLoops` compatibility callback. The runtime-driven entries install a per-worker raw
  native wheel wake through `Executor.setWorkerWake` alongside it, so an accepted foreign push, commit or poll
  offer runs the target lane's wake and, when installed, this wake as well; `stop` runs every installed lane
  wake and then this wake when installed. Production installs no `carrierWake`, so only this executor's lanes
  are woken there. Empty until such an installation; harmless for an executor with no native-park owner. -/
  private carrierWake       : IO.Ref (Option (BaseIO Unit))
  /-- **Per-worker synchronized home-lane state**, one cell per worker, built with the other per-carrier arrays
  in `Executor.new`. Each cell holds a worker's started carrier-loop native handle together with its targeted
  wake callback, so readers on carrier and foreign threads see a consistent pair under the cell's mutex while
  the installing thread writes it. `Executor.installHomeWake` stores both values, `Executor.clearHomeWake`
  clears them only when the stored handle matches the caller's, `Executor.startedLoopHandle?` reads the handle,
  and `Executor.tryPushHomeRaw` runs only the target lane's callback after an accepted home push. Both entries
  are `none` until the runtime installs a loop, in which case the shared-cell broadcast is the only wake. -/
  private homeStates        : Array (Std.Mutex (Option UInt64 × Option (BaseIO Unit)))
  /-- **Per-worker targeted home-wake dispatch counts**, one atomic per worker, incremented only when an
  accepted home push invokes that worker's installed wake callback. Never touched by a refused push. -/
  private homeWakeCounts    : Array LeanIn.Runtime.AtomicUInt64
  /-- The home-state and home-wake-counter arrays are built from the same carrier count as every other
  per-carrier array and are therefore nonempty. -/
  private homeStatesPos     : 0 < homeStates.size
  private homeWakeCountsPos : 0 < homeWakeCounts.size
  /-- **One targeted wake slot per worker**, installed through `Executor.setWorkerWake`: a carrier registers its
  loop's raw native wheel wake for its own worker index, and a caller-driven worker-`0` loop registers its loop's
  wake before driving. Each slot is independent, so an accepted foreign push or commit runs only the target
  lane's wake (plus `carrierWake` when installed). Built from the same carrier count as `workers`, so a
  normalized index is always in range. -/
  private workerWakes      : Array (IO.Ref (Option (BaseIO Unit)))
  /-- The per-worker wake array is built from the same count and is therefore nonempty. -/
  private workerWakesPos   : 0 < workerWakes.size
  /-- **This executor's stable identity**, minted once by `Executor.new`. The runtime puts it on every `Ctx` it
  fires, so an owner-only operation can distinguish this executor's worker `i` from the same index of another
  executor; a worker index alone cannot. -/
  private token           : Executor.OwnerToken
  /-- A fresh numeric identity for this executor instance, minted beside the token and used only to key the
  runtime's firing-lane binding. It is not the token's serial and compares no capabilities: the owner token
  remains the identity an owner check uses. -/
  private instanceId      : Nat

/-- **Replace the entry at index `i`**, leaving a list that is too short alone. Written out rather than taken
from core because the per-carrier list is indexed by worker number and a partial list must not be a defect. -/
def countersAt (i : Nat) (f : CarrierCounters → CarrierCounters) : List CarrierCounters → List CarrierCounters
  | [] => []
  | c :: rest => match i with
    | 0 => f c :: rest
    | n + 1 => c :: countersAt n f rest

/-- Build `n` cells by running `mk` once per cell, returning the array with the proof that it holds exactly
`n`. Every per-carrier array is built this way, so the executor carries the proof that a modulo index is in
range rather than reserving an unreachable fallback cell. -/
private def buildCells {β : Type} : (n : Nat) → IO β → IO { a : Array β // a.size = n }
  | 0, _ => do return ⟨#[], rfl⟩
  | n + 1, mk => do
      let ⟨a, ha⟩ ← buildCells n mk
      let x ← mk
      return ⟨a.push x, by simp [Array.size_push, ha]⟩

/-- The next executor instance number: a fresh identity for the runtime's lane binding, separate from the owner
token so the token's representation stays opaque. -/
private initialize executorInstanceCounter : Std.Mutex Nat ← Std.Mutex.new 0

def Executor.new (α : Type) (cap : Nat) (workers : Nat) : IO (Executor α cap) := do
  -- The executor's identity is minted once, here, and carried by every context it fires; nothing later can
  -- replace or re-derive it.
  let token ← Executor.OwnerToken.mint
  let instanceId ← executorInstanceCounter.atomically do
    let n ← get
    set (n + 1)
    return n
  -- A pool and a pinned lane per carrier, and never zero: every transaction resolves its worker index modulo
  -- these counts, and the proof each array carries is what makes that index land inside one of them.
  let n := max 1 workers
  let ⟨ws, hws⟩ ← buildCells n (OwnerCell.new (emptyPool α cap))
  let ⟨ps, hps⟩ ← buildCells n LeanIn.Runtime.PinnedCell.new
  let ⟨ls, hls⟩ ← buildCells n (LeanIn.Runtime.AtomicUInt64.new 0)
  let ⟨qb, hqb⟩ ← buildCells n (LeanIn.Runtime.AtomicUInt64.new 0)
  let ⟨bs, hbs⟩ ← buildCells n (do
    let p ← LeanIn.Runtime.AtomicUInt64.new 0
    let u ← LeanIn.Runtime.AtomicUInt64.new 0
    pure (p, u))
  let ⟨hms, hhms⟩ ← buildCells n
    (Std.Mutex.new ((none : Option UInt64), (none : Option (BaseIO Unit))))
  let ⟨hmc, hhmc⟩ ← buildCells n (LeanIn.Runtime.AtomicUInt64.new 0)
  let ⟨wakes, hwakes⟩ ← buildCells n (IO.mkRef (none : Option (BaseIO Unit)))
  have hn : 0 < n := Nat.lt_of_lt_of_le Nat.zero_lt_one (Nat.le_max_left 1 workers)
  have hw : 0 < ws.size := by rw [hws]; exact hn
  have hp : 0 < ps.size := by rw [hps]; exact hn
  have hl : 0 < ls.size := by rw [hls]; exact hn
  have hq : 0 < qb.size := by rw [hqb]; exact hn
  have hb : 0 < bs.size := by rw [hbs]; exact hn
  have hmsPos : 0 < hms.size := by rw [hhms]; exact hn
  have hmcPos : 0 < hmc.size := by rw [hhmc]; exact hn
  have hwk : 0 < wakes.size := by rw [hwakes]; exact hn
  let stoppingMirror ← LeanIn.Runtime.AtomicUInt64.new 0
  let finishedMirror ← LeanIn.Runtime.AtomicUInt64.new 0
  let pollPendingMirror ← LeanIn.Runtime.AtomicUInt64.new 0
  let injectPendingMirror ← LeanIn.Runtime.AtomicUInt64.new 0
  let inject ← InjectCell.new (α := α) n
  let carrierExitState ← Std.Mutex.new (0 : Nat)
  return { workers           := ws
           pinned            := ps
           localReady        := ls
           poolBits          := qb
           sizePos           := ⟨hw, hp⟩
           localReadyPos     := hl
           poolBitsPos       := hq
           boundary          := bs
           boundaryPos       := hb
           inject            := inject
           cv                := ← Std.Condvar.new
           finishedCv        := ← Std.Condvar.new
           carrierExitState  := carrierExitState
           carrierExitCv     := ← Std.Condvar.new
           stoppingMirror    := stoppingMirror
           finishedMirror    := finishedMirror
           pollPendingMirror := pollPendingMirror
           injectPendingMirror := injectPendingMirror
           metered           := false
           lifecycle         := none
           counters          := ← Std.Mutex.new ((List.range n).map (fun _ => ({} : CarrierCounters)))
           carrierWake       := ← IO.mkRef (none : Option (BaseIO Unit))
           homeStates        := hms
           homeWakeCounts    := hmc
           homeStatesPos     := hmsPos
           homeWakeCountsPos := hmcPos
           workerWakes       := wakes
           workerWakesPos    := hwk
           token             := token
           instanceId        := instanceId }

/-- **This executor's stable identity token**, read by the runtime when it builds a step's `Ctx`. The represen-
tation is private, so a holder can only pass it on or compare it with `OwnerToken.same`. -/
def Executor.ownerToken (e : Executor α cap) : Executor.OwnerToken := e.token

/-- How many carriers this executor was built with. -/
def Executor.workerCount (e : Executor α cap) : Nat := e.workers.size

/-- **This executor instance's numeric identity**, the key the runtime's firing-lane binding uses. It is not
the owner token's serial and projects no capability: the token stays the identity an owner check compares, and
this number only lets the runtime's own lane registration say which executor's lane a thread is running. -/
def Executor.ownerInstanceId (e : Executor α cap) : Nat := e.instanceId

/-- **This executor's identity for worker `i`.** The index is normalized the way every lane resolution
normalizes it, so a minted pair always names a lane the executor has: an index past the carrier count is the
lane it aliases, not an identity of its own. -/
def Executor.workerId (e : Executor α cap) (i : Nat) : Executor.WorkerId := ⟨e.token, i % e.workerCount⟩

/-- **Whether `who` names this executor's worker `i`.** Both halves are checked: the token must name this
executor's minted identity and the index must resolve to the worker being acted on. Equal worker indices from
two executors are therefore not ownership, and no OS thread id is consulted anywhere in the comparison. -/
def Executor.identifies (e : Executor α cap) (who : Executor.WorkerId) (i : Nat) : Bool :=
  Executor.OwnerToken.same who.token e.token && who.index == i % e.workerCount

/-- **Whether this executor accumulates per-carrier counters.** A read of the one flag the item path tests. -/
def Executor.isMetered (e : Executor α cap) : Bool := e.metered

/-- **This executor's optional lifecycle counter set**, present only on an executor built metered. -/
def Executor.taskLifecycle? (e : Executor α cap) : Option TaskLifecycle := e.lifecycle

/-- **Read this executor's aggregate task lifecycle counters**, or `none` for an executor built plain. The metered
read takes three independent acquire loads and neither mutates nor notifies anything. -/
def Executor.lifecycleCounters (e : Executor α cap) : IO (Option TaskLifecycleCounters) := do
  match e.lifecycle with
  | none => pure none
  | some lc => pure (some (← TaskLifecycle.read lc))

/-- **Accrue a carrier's busy time**, for the driver's own metered path: one counters section. -/
def Executor.accrueAt (e : Executor α cap) (i : Nat) (busy : Nat) : IO Unit :=
  e.counters.atomically do
    let cs ← get
    set (countersAt i (fun c => { c with fired := c.fired + 1, busyNanos := c.busyNanos + busy }) cs)

/-- **An executor that accumulates per-carrier and aggregate task lifecycle counters.** `Executor.new` leaves
metering off. -/
def Executor.newMetered (α : Type) (cap : Nat) (workers : Nat) : IO (Executor α cap) := do
  let e ← Executor.new α cap workers
  let lifecycle ← TaskLifecycle.new
  return { e with metered := true, lifecycle := some lifecycle }

/-- Worker `i`'s pool cell, taken modulo the carrier count. The executor carries the proof that its worker array
is nonempty, so the modulo index is always in range and there is no fallback cell. -/
def Executor.cell (e : Executor α cap) (i : Nat) : OwnerCell (Pool α cap) :=
  e.workers[i % e.workers.size]'(Nat.mod_lt _ e.sizePos.1)

/-- Worker `i`'s pinned cell, resolved the same way as its pool. -/
private def Executor.pinnedCell (e : Executor α cap) (i : Nat) : LeanIn.Runtime.PinnedCell :=
  e.pinned[i % e.pinned.size]'(Nat.mod_lt _ e.sizePos.2)

/-- Worker `i`'s pinned readiness word, read from the cell at the index its lane resolves at. -/
private def Executor.pinnedReady (e : Executor α cap) (i : Nat) : BaseIO UInt64 :=
  LeanIn.Runtime.PinnedCell.ready (e.pinnedCell i)

/-- Worker `i`'s synchronized home-lane state cell: the started-loop handle and the targeted wake callback,
resolved modulo the home-state array's size like the pinned cell, so an index aliases the same worker lane the
pinned cell does. -/
private def Executor.homeStateCell (e : Executor α cap) (i : Nat) :
    Std.Mutex (Option UInt64 × Option (BaseIO Unit)) :=
  e.homeStates[i % e.homeStates.size]'(Nat.mod_lt _ e.homeStatesPos)

/-- Worker `i`'s home-wake dispatch counter cell, resolved at the same normalized index as its pinned cell. -/
private def Executor.homeWakeCountCell (e : Executor α cap) (i : Nat) : LeanIn.Runtime.AtomicUInt64 :=
  e.homeWakeCounts[i % e.homeWakeCounts.size]'(Nat.mod_lt _ e.homeWakeCountsPos)

/-- Worker `i`'s local-ready word, resolved at the same modulo-normalized index as its pool. -/
private def Executor.localReadyWord (e : Executor α cap) (i : Nat) : LeanIn.Runtime.AtomicUInt64 :=
  e.localReady[i % e.localReady.size]'(Nat.mod_lt _ e.localReadyPos)

/-- Worker `i`'s targeted wake slot, resolved at the same modulo-normalized index its lane uses. -/
private def Executor.workerWakeSlot (e : Executor α cap) (i : Nat) :
    IO.Ref (Option (BaseIO Unit)) :=
  e.workerWakes[i % e.workerWakes.size]'(Nat.mod_lt _ e.workerWakesPos)

/-- **Run worker `i`'s installed targeted wake and the installed carrier wake.** Internal runtime plumbing for
an accepted foreign push, commit or poll offer: the targeted per-worker wake runs when installed, and the
public `Executor.setCarrierWake` wake runs whenever installed as well, so a bare executor whose owner installed
only `setCarrierWake` keeps that callback's counting and wake behavior while a production executor with no
`carrierWake` runs only the target lane's native wake. Each runs at most once. -/
private def Executor.runWorkerWake (e : Executor α cap) (i : Nat) : BaseIO Unit := do
  match ← (e.workerWakeSlot i).get with
  | some wake => wake
  | none      => pure ()
  match ← e.carrierWake.get with
  | some wake => wake
  | none      => pure ()

/-- **Run every installed worker wake once, then the installed carrier wake once.** Internal runtime plumbing for
the stop path and for an accepted off-lane shared push: a stop ends every lane's native park on this executor,
and an off-lane shared delivery reaches whichever of this executor's lanes is parked in one; neither wakes
another executor's loops. The traversal of `workerWakes` is an allocation-free index loop. A bare executor with
no installed worker wakes keeps the `Executor.setCarrierWake` behavior, and a runtime executor that installed
the compatibility callback runs it alongside its per-worker wakes. -/
private partial def Executor.runWorkerWakesFrom (e : Executor α cap) (i : Nat) : BaseIO Unit := do
  if h : i < e.workerWakes.size then
    match ← (e.workerWakes[i]'h).get with
    | some wake => wake
    | none      => pure ()
    e.runWorkerWakesFrom (i + 1)
  else
    pure ()

def Executor.wakeOwnerLanes (e : Executor α cap) : BaseIO Unit := do
  e.runWorkerWakesFrom 0
  match ← e.carrierWake.get with
  | some wake => wake
  | none      => pure ()

/-- Read worker `i`'s local-ready word with acquire semantics, for a park predicate under the inject mutex. -/
private def Executor.localReadySet (e : Executor α cap) (i : Nat) : BaseIO UInt64 :=
  LeanIn.Runtime.AtomicUInt64.loadAcquire (e.localReadyWord i)

/-- The occupancy bits of one pool: bit 0 when its ring is nonempty, bit 1 when its LIFO slot is occupied,
bit 2 when `lifoPolls` is nonzero. -/
private def poolOccupancyBits {α : Type} {cap : Nat} (p : Pool α cap) : UInt64 :=
  let ringBit : UInt64 := if p.ring.size = 0 then 0 else 1
  let slotBit : UInt64 := if p.lifo.isNone then 0 else 2
  let pollBit : UInt64 := if p.lifoPolls = 0 then 0 else 4
  ringBit ||| slotBit ||| pollBit

/-- Worker `i`'s pool-occupancy word, resolved at the same modulo-normalized index as its pool. -/
private def Executor.poolBitsAt (e : Executor α cap) (i : Nat) : LeanIn.Runtime.AtomicUInt64 :=
  e.poolBits[i % e.poolBits.size]'(Nat.mod_lt _ e.poolBitsPos)

/-- Publish a worker's pool occupancy under its `OwnerCell` lock after the pool write. -/
private def Executor.storePoolBits (e : Executor α cap) (i : Nat) (p : Pool α cap) : BaseIO Unit :=
  LeanIn.Runtime.AtomicUInt64.storeRelease (e.poolBitsAt i) (poolOccupancyBits p)

/-- Read a worker's pool occupancy with acquire semantics. -/
private def Executor.loadPoolBits (e : Executor α cap) (i : Nat) : BaseIO UInt64 :=
  LeanIn.Runtime.AtomicUInt64.loadAcquire (e.poolBitsAt i)

/-- Worker `i`'s preallocated boundary counter cells, resolved at the same modulo-normalized index as the
worker's other per-carrier state: the first cell counts recorded waits entered, the second counts recorded
waits exited. -/
private def Executor.boundaryAt (e : Executor α cap) (i : Nat) :
    LeanIn.Runtime.AtomicUInt64 × LeanIn.Runtime.AtomicUInt64 :=
  e.boundary[i % e.boundary.size]'(Nat.mod_lt _ e.boundaryPos)

/-- Record that worker `i` entered one recorded wait: one relaxed atomic add on the park cell. The counters
carry no published data, so a relaxed add suffices, and only the park/wait boundary calls this. -/
private def Executor.noteBoundaryPark (e : Executor α cap) (i : Nat) : BaseIO Unit := do
  let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed (e.boundaryAt i).1 1
  pure ()

/-- Record that worker `i` exited one recorded wait: one relaxed atomic add on the unpark cell. -/
private def Executor.noteBoundaryUnpark (e : Executor α cap) (i : Nat) : BaseIO Unit := do
  let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed (e.boundaryAt i).2 1
  pure ()

/-! ### The shared cell's transactions -/

/-- Append one item to the shared list and unpark one parked carrier, in the same section `pushItems` uses. -/
private def Executor.pushOne (e : Executor α cap) (x : α) : BaseIO Unit :=
  e.inject.atomicallyHot do
    let st ← get
    let items := st.items.push x
    set { st with items := items }
    LeanIn.Runtime.AtomicUInt64.storeRelease e.injectPendingMirror
      (if items.size = 0 then 0 else 1)
    if 0 < st.parked then e.cv.notifyOne

/-- **Append to the shared list and unpark one parked carrier**, in the one section every shared-list wake
passes through. A foreign maker's append to a worker's own pool wakes through the same shared cell in
`signalLocalReady`; it does not append here.

The items are the overflow of a placement or the task a flush cleared out of a slot; either way they are
appended here rather than written into a pool, because the list is shared.

This is the drain's own sink and stays open after `stop`: a flush has already removed the item from its pool
(`Pool.takeReport` clears the slot before returning it to be flushed), so refusing the append here would destroy
work the drain had accepted. Admission is decided at the two doors into the list — the foreign pinned push and
`tryPushInjectRaw` — not at this append. -/
def Executor.pushItems (e : Executor α cap) (xs : List α) : BaseIO Unit :=
  e.inject.atomicallyHot do
    let st ← get
    let items := xs.foldl (fun d x => d.push x) st.items
    set { st with items := items }
    LeanIn.Runtime.AtomicUInt64.storeRelease e.injectPendingMirror
      (if items.size = 0 then 0 else 1)
    if 0 < st.parked then e.cv.notifyOne

/-- **Whether the calling thread is running one of this executor's lanes.** The runtime's lane registration is
the only thread fact this reads, and it names both the executor instance and the worker index, so a same-numbered
lane of another executor is not this one. A thread on such a lane is mid-step: it is executing work this executor
admitted before the close, and its own lane takes whatever it enqueues when that step returns. A thread outside
every lane — a caller, an off-carrier producer, a teardown thread — is not admitted. This is the predicate the
post-close gates answer with: a chain already in flight may keep producing for the drain that is waiting on it,
while a source that never was admitted is refused. -/
private def Executor.callerIsAdmitted (e : Executor α cap) : BaseIO Bool :=
  LeanIn.Sched.LaneProvenance.isInstance e.instanceId

/-- **Whether the calling thread is worker `i`'s registered driver.** The lane registration names both the
executor instance and the worker's normalized index; only that exact pair is the owner of worker `i`'s queue, so
a thread on no lane, on another worker's lane or on another executor's same-numbered lane is a foreign maker for
this queue. -/
private def Executor.isOwnerMaker (e : Executor α cap) (i : Nat) : BaseIO Bool :=
  LeanIn.Sched.LaneProvenance.isLane e.instanceId (i % e.workerCount)

/-- **Publish a foreign maker's append to worker `i`'s own queue.** The release store of worker `i`'s
local-ready word is sequenced before the shared inject section, and the park predicates load that word inside
that section: if the pusher's section runs first the store is visible through the inject mutex, and if the
parker's section runs first its wait is recorded and this section's broadcast reaches it. Broadcast rather than
one-wake, because the waiter that must wake is the one whose word this store set and a single notification can be
taken by another parked waiter whose own word is clear. -/
private def Executor.signalLocalReady (e : Executor α cap) (i : Nat) : BaseIO Unit := do
  let word := e.localReadyWord i
  -- Fast path: a word already set means an earlier publisher has sequenced its store before the shared
  -- section (or a parked owner is about to consume it), so this append needs no store and no second notify.
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire word) != 0 then
    pure ()
  else
    LeanIn.Runtime.AtomicUInt64.storeRelease word 1
    e.inject.atomicallyHot do
      let st ← get
      if 0 < st.parked then e.cv.notifyAll

/-- **Push one item into the shared list across a carrier boundary, reporting whether the executor admitted it.**

The check and the append are the same `e.inject` section that `stop` publishes `stopping` in, so the two orders
are the whole protocol: the push's section first appends and answers `accepted`, and a stop that follows lets the
owners' final drain deliver it; `stop`'s section first, and the push answers `refused` without appending
anything, without setting a readiness word and without waking a waiter. A refused item is therefore never left in
the list for a drain that has already passed, and an accepted one is always visible to the drain that follows the
close.

**A push from an admitted working lane is the exception.** `stop` closes admission to work that has not started,
not to a chain already running: a step firing on one of this executor's lanes is mid-computation, and what it
enqueues belongs to the drain that is waiting on that very chain. Such a push is accepted after the close and
appends to the **shared list**, not to the pusher's lane: any live worker, including the carrier that owns the
step's own lane and the drain, may take it, and the drain this executor is running is what guarantees a consumer
for a chain it admitted. A thread that is on no lane of this executor is not admitted, so its post-close push is
refused exactly as before. -/
def Executor.tryPushInjectRaw (e : Executor α cap) (x : α) : BaseIO Executor.PinnedAdmission :=
  e.inject.atomicallyHot do
    let st ← get
    if st.stopping then
      unless ← e.callerIsAdmitted do
        return .refused
    -- `items.push x` appends this one item to the shared list, inside the section that published `stopping`.
    let items := st.items.push x
    set { st with items := items }
    LeanIn.Runtime.AtomicUInt64.storeRelease e.injectPendingMirror
      (if items.size = 0 then 0 else 1)
    if 0 < st.parked then e.cv.notifyOne
    return .accepted

/-- The message the closed shared refusal carries; one constant so the error and its recognizer cannot drift. -/
private def closedSharedMessage : String := "Executor.pushInjectRaw: the shared list has closed admission"

def Executor.closedSharedError : IO.Error :=
  .userError closedSharedMessage

/-- **Whether `e` is the designated closed shared refusal.** A route that cannot carry the typed result maps
this one error to `refused`; every other `IO.Error` is a genuine failure and travels unchanged. -/
def Executor.isClosedSharedError (e : IO.Error) : Bool :=
  match e with
  | .userError msg => msg == closedSharedMessage
  | _              => false

/-- **The shared push, reporting the admission it got**, for the producers whose captured route carries the
typed decision.

The same gate decides both doors: once `stop` has published `stopping`, this push appends nothing and wakes no
waiter, so no item is left for a drain that has already passed. The answer is the gate's own — `.accepted` means
the item is in the shared list for the drain that follows the close, `.refused` means nothing was written — and
is never synthesised. A captured route with no room for the decision discards it at that adapter, on the
best-effort Unit producers; this verb does not convert a refusal into a success. -/
def Executor.pushInjectRaw (e : Executor α cap) (x : α) : BaseIO Executor.PinnedAdmission :=
  e.tryPushInjectRaw x

/-- Pop one item off the front of the shared list. The front list is read directly, and when it is empty the
back is reversed in the same step `Deque.pop` performs; the state is stored only when an item was removed. -/
def Executor.popInject (e : Executor α cap) : IO (Option α) := do
  if (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.injectPendingMirror) == 0 then
    return none
  else
    e.inject.atomicallyHot do
      let st ← get
      match st.items.front with
      | x :: rest =>
          let items := { st.items with front := rest, size := st.items.size - 1 }
          set { st with items := items, served := st.served + 1 }
          LeanIn.Runtime.AtomicUInt64.storeRelease e.injectPendingMirror
            (if items.size = 0 then 0 else 1)
          return (some x)
      | [] =>
          match st.items.back.reverse with
          | x :: rest =>
              let items := { front := rest, back := [], size := st.items.size - 1 }
              set { st with items := items, served := st.served + 1 }
              LeanIn.Runtime.AtomicUInt64.storeRelease e.injectPendingMirror
                (if items.size = 0 then 0 else 1)
              return (some x)
          | [] =>
              LeanIn.Runtime.AtomicUInt64.storeRelease e.injectPendingMirror 0
              return none

/-! ### The owner poll

**Internal runtime plumbing for `Runtime.Basic` and `Runtime.Net`.** One sink per executor for the work that
must be fired by an owner loop and nowhere else: the stop drain's terminal re-check and a served body's
post-close outcome both offer here. A foreign producer only appends and wakes — it never runs a continuation —
and the owner's own take serves it, so the sink is a poll rather than a second shared list or a registry of
waiters. Because the items are the drain's own continuing use, `stop` does not close this door: its section only
publishes the flag.

The cross-module operations below are the whole interface and they are not a consumer API: `offerOwnerItem` is
called by the two runtime callbacks that have a prompt to deliver and takes the producer's own session key,
`beginOwnerPoll`/`endOwnerPoll` bracket those callbacks' drains under that same key, and `takeOwnerPoll` is
reached from this executor's own take — the runtime drivers poll through `takeFor`. There is no general
post-stop append, no counted admission, and no second sink.
-/

/-- **Offer one prompt or item to one owner poll session.** Runtime-internal: the stop drain's terminal re-check
and a served body's post-close outcome are its only producers. The live-key test and the append are the same
section: a key that has already retired appends nothing, so a stale prompt can never be injected into another
session that happens to be open on the same executor. A live key notifies the shared cell's condition variable in
that section and runs worker `0`'s targeted wake outside it plus the installed carrier wake when present,
because an owner parked in a native loop poll is not reached by the condition variable. -/
def Executor.offerOwnerItem (e : Executor α cap) (key : Nat) (x : α) : BaseIO Unit := do
  let live ← e.inject.atomicallyCold do
    let st ← get
    if st.pollSessions.contains key then
      set { st with pollItems := st.pollItems.push (key, x) }
      LeanIn.Runtime.AtomicUInt64.storeRelease e.pollPendingMirror (st.pollItems.size + 1).toUInt64
      e.cv.notifyAll
      return true
    else
      return false
  if live then e.runWorkerWake 0

/-- **Open one owner poll session before its drain can park**, answering the session key the route retires with.
An offer may now release a loop parked in its native poll, and the sink accepts again after a previous session
closed. Runtime-internal, bracketed with `endOwnerPoll` by the serving route; the key is not a lease and not an
admission count. -/
def Executor.beginOwnerPoll (e : Executor α cap) : BaseIO Nat :=
  e.inject.atomicallyCold do
    let st ← get
    let key := st.pollNext
    set { st with pollNext := key + 1, pollSessions := key :: st.pollSessions, pollClosed := false }
    return key

/-- **Retire one owner poll session by its key, taking only that session's pending items.** The key is the
one-shot claim: a key that is no longer live — a second completion of the same route, or another waiter's path —
finds nothing to retire, takes nothing, and changes no state, so no cross-session decrement can happen. The
winner removes its own key and only the entries offered under it, in the same section, leaving every other live
session's entries in place; only then can the live set become empty. An offer racing this either lands before
the section and is in the returned batch, or after it and is refused by the close. The batch is retained in the
returned list, so the caller processes each item exactly once and a failure while firing one cannot discard the
rest. Runtime-internal, the partner of `beginOwnerPoll`. -/
def Executor.endOwnerPoll (e : Executor α cap) (key : Nat) : BaseIO (List α) :=
  e.inject.atomicallyCold do
    let st ← get
    if st.pollSessions.contains key then
      let (mine, others) := st.pollItems.toList.partition (fun p => p.1 == key)
      let remaining := st.pollSessions.erase key
      set { st with pollSessions := remaining,
                     pollItems := others.foldl (fun d p => d.push p) {},
                     pollClosed := remaining.isEmpty }
      LeanIn.Runtime.AtomicUInt64.storeRelease e.pollPendingMirror others.length.toUInt64
      e.cv.notifyAll
      return mine.map (fun p => p.2)
    else
      return ([] : List α)

/-- **Whether the owner poll is closed to offers.** The stop drain's exit condition: closed and empty is the one
state in which no offer can land behind the take it just made. Private to this module: `Executor.drainAfterStop`
is its only reader. -/
private def Executor.ownerPollClosed (e : Executor α cap) : IO Bool :=
  e.inject.atomicallyCold do return (← get).pollClosed

/-- The first entry whose session is still live, dropping the entries of retired sessions ahead of it: a retired
session's prompt is a hint with nothing left to release, so it retires here instead of being fired or handed to
another live session. -/
private def takeLiveItem {β : Type} (live : Nat → Bool) (xs : List (Nat × β)) :
    Option (β × List (Nat × β)) :=
  match xs with
  | [] => none
  | (key, x) :: rest => if live key then some (x, rest) else takeLiveItem live rest

/-- **Take one owner-poll item.** The owner driver's poll: worker `0` only, and only after its pinned lane, its
pool and the shared list found nothing. An entry is returned only if its session key is still live; entries of
retired sessions are dropped (their prompt is a no-op), so one session's item is never delivered under another
session's name. Another worker never takes from the sink, so a prompt cannot be fired on a carrier that is not
the owner lane the drain names. Runtime-internal: `Executor.takeFor` calls it as its last source, and it is
exported only so a runtime driver that takes items itself reads the same one sink rather than growing a second. -/
def Executor.takeOwnerPoll (e : Executor α cap) (i : Nat) : IO (Option α) := do
  if i = 0 then
    if (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.pollPendingMirror) == 0 then
      return none
    else
      e.inject.atomicallyCold do
        let st ← get
        match takeLiveItem (fun key => st.pollSessions.contains key) st.pollItems.toList with
        | some (x, rest) =>
            set { st with pollItems := rest.foldl (fun d p => d.push p) {} }
            LeanIn.Runtime.AtomicUInt64.storeRelease e.pollPendingMirror rest.length.toUInt64
            return (some x)
        | none =>
            set { st with pollItems := {} }
            LeanIn.Runtime.AtomicUInt64.storeRelease e.pollPendingMirror 0
            return none
  else return none

/-! ### The owner's pinned lane

A pinned entry belongs to one worker and leaves only when that worker takes it. It is not a placement the
ring's rule can move, not a slot a spawn can displace, and not a shared item a thief or another carrier can
take. A foreign enqueue marks and appends under the cell's submission mutex and publishes the cell's readiness
word there, then enters the shared cell only for the broadcast and installed wake; the owner take pops its own
FIFO and owner-only foreign backlog with no mutex, and takes the submission mutex only to detach the inbound
foreign list into that backlog, clearing readiness in the same section; and a park's predicate reads only the
parker's own word, under the shared cell's lock. The backlog is owner-only state and is included in the cell's
depth; a take consults it before the readiness read, so a park is reached only after the owner FIFO and backlog
are empty and the word is clear.
-/

/-- The message `Executor.pushPinnedOwnerRaw` writes to stderr when it refuses a foreign maker on a live
executor; one constant so the verb, the contract detector and the docs name the same text. -/
def Executor.foreignMakerRefusalMessage : String :=
  "Executor.pushPinnedOwnerRaw: owner-made push owes no wake; a foreign maker is not this worker's registered driver"

/-- The process exit status `Executor.pushPinnedOwnerRaw` terminates with when it refuses a foreign maker on a
live executor, beside the message that identifies the refusal. -/
def Executor.foreignMakerRefusalExitCode : UInt8 := 1

/-- Refuse a foreign maker's push on a live executor: append nothing, report the fixed message on stderr and
terminate the process with the fixed status. `BaseIO` has no exception channel, so the refusal is the loud
process-level failure the runtime can perform at the point of cause. -/
private def Executor.refuseForeignMaker : BaseIO Unit := do
  let _ : Except IO.Error Unit ← EIO.toBaseIO (show IO Unit from do
    IO.eprintln Executor.foreignMakerRefusalMessage
    (← IO.getStderr).flush
    IO.Process.exit Executor.foreignMakerRefusalExitCode)
  pure ()

/-- **Enqueue on worker `i`'s pinned lane from its registered driver**: the private append, and nothing else.

The maker invariant: only the calling thread registered as worker `i`'s driver for this executor instance —
`Executor.isOwnerMaker`, the lane registration naming both this executor's instance id and `i`'s normalized
index (the D19/D22 maker-keyed rule) — may use this verb. The owner-made push owes no wake: the owner is the
carrier running the step that makes this push, and it will take the lane itself, so no readiness word is set
and no waiter is notified. That is the whole point of the verb — a pinned step's own re-enqueue marks the
payload multi-threaded and appends it to the cell's owner-only FIFO, acquiring no mutex and entering neither
the readiness nor the broadcast path.

**The refusal guards the live executor.** A call from a foreign maker while the executor is not stopping is
refused at the point of cause: it appends nothing and terminates the process after writing
`Executor.foreignMakerRefusalMessage` to stderr and flushing it, with exit status
`Executor.foreignMakerRefusalExitCode`. While the executor is stopping, an unbound caller keeps the base
behavior and appends — the stop-path teardown reaches (`Io.stop` → `CarrierLoop.abortAll` settling the route's
captured push, and the leaving carrier's exit cleanup) are admitted unchanged. A delivery that may arrive from
another thread while the executor is live takes `tryPushPinnedRaw`, which reports whether the executor admitted
it. A push onto a cell whose owner has already destroyed it is refused by drop at the C tombstone boundary. -/
def Executor.pushPinnedOwnerRaw (e : Executor α cap) (i : Nat) (x : α) : BaseIO Unit := do
  if ← e.isOwnerMaker i then
    LeanIn.Runtime.PinnedCell.pushOwner (e.pinnedCell i) x
  else
    -- The same flag read as `Executor.isStopping`, kept in `BaseIO` so the gate needs no error channel.
    let stopping ← e.inject.atomicallyHot do return (← get).stopping
    if stopping then
      LeanIn.Runtime.PinnedCell.pushOwner (e.pinnedCell i) x
    else
      Executor.refuseForeignMaker

/-- **Enqueue on worker `i`'s pinned lane from any thread**, taking the owner's private append on the registered
owner lane and the submission-mutex path from any other thread.

**The owner-lane fast path.** When the calling thread is worker `i`'s registered driver for this executor
(`Executor.isOwnerMaker`, the lane registration naming this executor instance and `i`'s normalized index) and
the executor is not stopping — the same flag read with an acquire load of `stoppingMirror` that
`Executor.isStopping` reads — the push takes `PinnedCell.pushOwner` and returns `accepted`. The payload is
marked multi-threaded and appended to the cell's owner-only FIFO with no submission mutex, no readiness store,
no `pinnedBroadcasts` count and no installed wake. A thread on no lane, on another worker's lane, on another
executor's lane, or an owner-bound call once `stop` has published `stopping`, takes the foreign path below.

**The stop race on the owner path.** `stop` closes every cell before it publishes `stopping`. An owner-bound
call that reads `stoppingMirror` as clear and races a concurrent `stop` may still take `pushOwner` after the
close; that is safe because the owner lane is the thread that drains its own lane and it has not left its step,
so the accepted item is taken before its drain ends. Once `stop` has published `stopping`, the fast path is not
taken and the call falls through to the foreign path, whose closed cell refuses it: nothing is appended, no
readiness word is set, no broadcast is counted, no wake runs, and the result is `refused`.

**The foreign path** serves every other delivery — a timer on another thread, a cancellation or sibling abort
from another carrier. The admission check, the payload marking, the append and the readiness release-store are
one section under the cell's submission mutex; the shared cell is entered afterwards only to count and issue
the broadcast. The producer's unlock synchronizes with the owner's later acquisition of that same mutex when it
detaches the inbound list into its owner-only backlog, so the marked append is visible to the owner; `ready` is
cleared under that mutex in the same section, so a push either lands before the detach and moves into the
backlog or lands after it and sets `ready` for the next take. Broadcast rather than one-wake, because the woken
carrier must be the one whose readiness word this push set and a single notification can be taken by a carrier
whose own word is still clear.

**Admission is decided inside that submission section.** When the cell is closed, the push appends nothing,
marks nothing, stores no readiness, consumes its owned reference exactly once, and returns without entering the
shared cell. `stop` closes every cell's admission before it publishes `stopping`, so that mutex decides every
race between a foreign append and the owner's final drain:

* **The owner's stop-path drain comes first.** The push's later submission section reads the closed cell and
  refuses; nothing was accepted that a drain would have to account for.
* **The push's submission section comes first.** It holds the cell until its append is complete, so the owner's
  drain cannot pass it and the drain serves what it finds.

An item is therefore either refused before acceptance or accepted and visible to the drain of the owner that
takes that lane, which is the whole claim the stop path rests on. Which of the two happened is the result this
verb returns: `PinnedAdmission.refused` means nothing was appended, and a producer that must not assume delivery
stops producing for the stopped executor on it.

`pinnedBroadcasts` counts the broadcast, and only in the branch that actually issues it.

**Why no wake is lost with the readiness word outside the shared cell.** The pusher stores the word before it
takes the shared cell, and the parker loads the word while holding that cell. Two cell sections cannot overlap,
so one of them runs first:

* **The pusher's section first.** Its release of the cell synchronizes with the parker's later acquisition, so
  the store happens before the parker's load and the parker sees the word set. That edge is the mutex's, not one
  on the atomic itself: an acquire load forms a synchronizes-with edge on the atomic only when it reads the
  value its release store wrote, or a value in that store's release sequence, and this argument never assumes
  it does. A take may have detached the inbound list into the owner-only backlog and cleared the word between
  the store and this load; that take moved the lane's entries into the owner backlog, which every subsequent
  take consults before returning none or parking, so the work the park would have found is already before it
  and finding the word clear is correct.
* **The parker's section first.** The parker records itself in `parked` before it releases the cell to wait,
  and the pusher's later acquisition sees `parked > 0`, so the pusher broadcasts — to a wait already recorded,
  so the notification is not missed.

Either order ends with the target runnable, and the drained lane needs no wake at all: the owner whose take
makes it empty is about to take ordinary work or park, and a park re-reads the word it just cleared.

**A third leg: a carrier parked in its native loop poll.** A carrier parked in `driveOnce`'s wired bound wait
is not counted in `parked` and is not reached by the shared cell's condition variable, so a push that finds
`parked = 0` still owes it a wake. The accepted foreign path therefore runs worker `i`'s installed targeted wake
(`Executor.setWorkerWake`) once, outside the shared cell and after the readiness store and the broadcast inside
it, so a woken carrier re-reads the lane; the public `setCarrierWake` wake also runs whenever installed. That is
the same targeted wake the accepted foreign owner-stop commit (for
its own `who.index`) and a live owner-poll offer (for worker `0`) run, and it is unconditional on the accepted
path: no gate reaches a native-poll-parked carrier. The refused path wakes nobody, and an owner-origin push
(the owner fast path above, or `pushPinnedOwnerRaw`) issues no wake. -/
def Executor.tryPushPinnedRaw (e : Executor α cap) (i : Nat) (x : α) :
    BaseIO Executor.PinnedAdmission := do
  -- Owner-lane fast path: the registered driver for worker `i`, on an executor that is not stopping, appends to
  -- the owner-only FIFO with no mutex, readiness word, broadcast or wake. A race with `stop` that closes the cell
  -- after this check is safe because this thread owns the lane and drains it before leaving its step; once
  -- `stopping` is published the check fails and the foreign path's closed cell refuses the call with no wake.
  if ← e.isOwnerMaker i then
    unless (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.stoppingMirror) != 0 do
      LeanIn.Runtime.PinnedCell.pushOwner (e.pinnedCell i) x
      return .accepted
  -- The cell's submission mutex covers admission, the marking, the append and the readiness publication; a
  -- refusal consumes the owned reference exactly once and touches nothing else.
  let admitted ← LeanIn.Runtime.PinnedCell.tryPushForeign (e.pinnedCell i) x
  if admitted ≠ 0 then
    e.inject.atomicallyBoth fun hotRef coldRef => do
      let hot ← hotRef.get
      if 0 < hot.parked then
        let cold ← coldRef.get
        coldRef.set { cold with pinnedBroadcasts := cold.pinnedBroadcasts + 1 }
        e.cv.notifyAll
    -- A carrier parked in its native loop poll is not counted in `parked` and the shared cell's condition
    -- variable does not reach it; run the target lane's installed wake after the readiness store and broadcast
    -- so a woken carrier re-reads the lane (plus the installed carrier wake when present).
    e.runWorkerWake i
    return .accepted
  else
    return .refused

/-- **The outcome-discarding spelling of a foreign pinned enqueue**, for a caller with no place to report the
result: the placement is the one `Executor.tryPushPinnedRaw` performs, so a refusal leaves the lane, the
readiness word and the parked waiters untouched. A caller whose delivery has to be paired with an observable
outcome — every production pinned producer — takes `Executor.tryPushPinnedRaw` and handles `refused` instead of
calling this. -/
def Executor.pushPinnedRaw (e : Executor α cap) (i : Nat) (x : α) : BaseIO Unit := do
  let _ ← e.tryPushPinnedRaw i x

/-- **Enqueue on worker `i`'s home lane with only that worker's targeted loop wake.**

The lane is worker `i`'s existing pinned cell, resolved at the same modulo-normalized worker index as
`Executor.tryPushPinnedRaw` and `Executor.pinnedCell`, so the payload uses the cell's submission mutex across
admission, marking, append and readiness release-store, shares the owner FIFO/backlog and the stop drain, and
pays no new queue. On acceptance the shared cell is entered once for the broadcast alone, exactly as
`Executor.tryPushPinnedRaw` does: when a waiter is parked, `pinnedBroadcasts` is incremented and the executor's
condition variable is notified. Because that condition variable remains one with `notifyAll`, a parked waiter on
any lane may wake spuriously; only the target lane's readiness word is set, and other woken workers re-check
their own lanes and re-park.

Outside the shared cell the target lane's synchronized home state is read under its mutex. If a callback is
installed, the lane's home-wake dispatch count is incremented and the callback runs (the runtime installs the
registry-guarded wake for the target loop there). `Executor.carrierWake` is never run from this path, so the
process-wide loop wake of `Executor.tryPushPinnedRaw` is not part of a home push; a worker with no installed
callback runs no native loop wake, and the shared-cell broadcast is its only wake. The dispatch counter moves
only for an accepted push that actually invokes an installed callback.

Refusal is the pinned cell's decision: when `stop` has closed admission, or the cell is a teardown tombstone, the
push appends nothing, marks nothing, stores no readiness, enters no shared section, increments no counter and
runs no wake, and the owned reference is consumed exactly once. An accepted push is therefore either taken by
the worker or served by the stop drain; a refused push is never a silent success. -/
def Executor.tryPushHomeRaw (e : Executor α cap) (i : Nat) (x : α) :
    BaseIO Executor.PinnedAdmission := do
  -- The cell's submission mutex covers admission, marking, append and readiness publication; the shared cell
  -- below is entered only for the broadcast, sharing `pinnedBroadcasts` with the existing foreign pinned push.
  let admitted ← LeanIn.Runtime.PinnedCell.tryPushForeign (e.pinnedCell i) x
  if admitted ≠ 0 then
    e.inject.atomicallyBoth fun hotRef coldRef => do
      let hot ← hotRef.get
      if 0 < hot.parked then
        let cold ← coldRef.get
        coldRef.set { cold with pinnedBroadcasts := cold.pinnedBroadcasts + 1 }
        e.cv.notifyAll
    -- Only the target lane's installed loop wake runs; a home push does not run the process-wide carrier wake.
    let wake ← (e.homeStateCell i).atomically do
      let state ← get
      return state.2
    match wake with
    | some wake =>
        let _ ← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed (e.homeWakeCountCell i) 1
        wake
    | none => pure ()
    return .accepted
  else
    return .refused

/-- **The outcome-discarding spelling of a home-lane enqueue**, for a caller with no place to report the
result: the placement is the one `Executor.tryPushHomeRaw` performs, so a refusal leaves the lane, the
readiness word, the wake counts and the parked waiters untouched. -/
def Executor.pushHome (e : Executor α cap) (i : Nat) (x : α) : BaseIO Unit := do
  let _ ← e.tryPushHomeRaw i x

/-- Pop one entry off worker `i`'s pinned lane. The owner FIFO first with no mutex, then the owner-only foreign
backlog with no mutex; the submission mutex is acquired only when the cell's readiness word reports a pending
inbound foreign submission, and in that section the whole inbound list is detached into the backlog in O(1) and
the word is cleared before the unlock, after which one backlog item is popped. One item per call; the detach
changes neither depth nor taken, every returned item decrements depth and increments taken, and the take never
enters the shared cell or releases a reference under the mutex. -/
private def Executor.popPinnedRaw (e : Executor α cap) (i : Nat) : IO (Option α) :=
  LeanIn.Runtime.PinnedCell.take (e.pinnedCell i)

/-- One first pinned-lane attempt: the lane served an item, was preferred and empty, or ordinary work is
preferred and the next take prefers the lane. -/
private inductive PinnedAttempt (α : Type) where
  | served (x : α)
  | empty
  | deferred

/-- **The first pinned attempt of a take.** The lane is consulted only when `prefer` names it; an ordinary
take flips `prefer` back so the two ready lanes are served in turn.

* `.served x` — the lane was preferred and served `x`.
* `.empty` — the lane was preferred and empty (owner FIFO and owner-only backlog drained, readiness clear), so
  ordinary work goes first; the cell's readiness word is already consistent with an empty inbound foreign queue,
  so a park that reads it cannot spin.
* `.deferred` — ordinary work is preferred; `prefer` was flipped to the pinned lane for the next take. -/
private def Executor.attemptPinned (e : Executor α cap) (i : Nat) : IO (PinnedAttempt α) := do
  let cell := e.pinnedCell i
  if (← LeanIn.Runtime.PinnedCell.preferPinned cell) ≠ 0 then
    match ← LeanIn.Runtime.PinnedCell.take cell with
    | none => return .empty
    | some x => return .served x
  else
    LeanIn.Runtime.PinnedCell.setPreferPinned cell 1
    return .deferred

/-- Take one entry from worker `i`'s pinned lane if it has one, for the fall-through after ordinary work
found nothing. -/
def Executor.takePinned (e : Executor α cap) (i : Nat) : IO (Option α) := e.popPinnedRaw i

/-- **Record that the driver's program has produced its value**, and wake every waiter, in the shared cell's
own section. Called by a driver's completion, which may be running on a carrier.

It sets the polling condition `finished` and adds one wake token for the driver's park; both are written in
the one section the park predicate reads them in, so a driver either sees the token before it parks or is
woken after it. -/
def Executor.noteFinished (e : Executor α cap) : IO Unit :=
  e.inject.atomicallyBoth fun hotRef coldRef => do
    let hot ← hotRef.get
    let cold ← coldRef.get
    hotRef.set { hot with wakes := hot.wakes + 1 }
    coldRef.set { cold with finished := true }
    LeanIn.Runtime.AtomicUInt64.storeRelease e.finishedMirror 1
    e.cv.notifyAll
    e.finishedCv.notifyAll

/-- Clear the polling completion condition before a run starts, so a sequential run does not inherit the
previous one's. The wake tokens (`wakes`) are not cleared: another run may still be in flight and waiting for
its own completion, and clearing them here is what let one run's start erase another run's last wake. A token a
finished run left behind is consumed by the next wait without parking, so a stale one costs one re-check at
most. -/
def Executor.clearFinished (e : Executor α cap) : IO Unit :=
  e.inject.atomicallyCold do
    let st ← get
    set { st with finished := false }
    LeanIn.Runtime.AtomicUInt64.storeRelease e.finishedMirror 0

/-- Is the executor stopping? A reading of the one flag every park and every loop exit reads. -/
def Executor.isStopping (e : Executor α cap) : IO Bool := do
  return (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.stoppingMirror) != 0

/-- **Register a settlement item for one owner's pinned lane**, answering the number that removes it, or `none`
when `stopping` is already published.

Registration and the close are the shared cell's own section: a registration that arrives first is taken by
`stop` exactly once; one that arrives later from a thread that is not on this executor's lanes reads `stopping`,
is answered `none`, is never retained, and its caller settles immediately instead.

**A registration from an admitted working lane is accepted after the close.** `stop` does not close admission to
a chain already in flight; a step firing on one of this executor's lanes may still park on an operation whose
completion can arrive while the drain runs, and refusing its registration would settle it closed and lose the
delivery. The registration is therefore retained, and the completion's commit retires it as usual. That remains
one-shot: a pre-close registration was taken by `stop`'s section and is gone from the list, so its later commit
finds nothing and is refused — exactly one settlement reaches the owner either way. The identity is checked
before anything is stored: `who` must name this executor's worker whose lane the item will be placed on, so
another executor's worker cannot seed this list.

`stop` places every registered item on its owner's lane inside that section — the lane push and its readiness
word only, with no second entry into the shared cell — before it publishes `stopping`. The item is therefore
queued before any owner can observe the close, and the take or final drain that follows the close serves it on
that owner's carrier: the owner-keyed path, never the shared list and never a continuation run on the thread
that called `stop`. The registrant must remain idempotent with its waiter's own completion: both claim the one
settlement of the same cell. -/
private def Executor.onStopItem (e : Executor α cap) (who : Executor.WorkerId) (x : α) : BaseIO (Option Nat) := do
  if e.identifies who who.index then
    e.inject.atomicallyBoth fun hotRef coldRef => do
      let hot ← hotRef.get
      -- The lane provenance is consulted only after the close is observed, inside the shared section: an
      -- admitted caller may register after the close, and a caller on no lane of this executor may not.
      if hot.stopping then
        unless ← e.callerIsAdmitted do
          return none
      let cold ← coldRef.get
      let id := cold.stopHookNext
      coldRef.set { cold with stopHookNext := id + 1, stopHooks := cold.stopHooks ++ [(id, who, x)] }
      return some id
  else
    return none

/-- **Strict post-close registration for an entry that must not outlive the stop section.** The stopping read
and the registration append are one shared-cell section, so the answer is linearized with `stop`'s close: a
registration that arrives after the close is answered `none` regardless of the caller's lane admission, because
no stop section remains to drain a retained hook. An older admitted-lane chain that needs delivery retention
keeps `Executor.onStopItem`. -/
private def Executor.onStopItemStrict (e : Executor α cap) (who : Executor.WorkerId)
    (x : α) : BaseIO (Option Nat) := do
  if e.identifies who who.index then
    e.inject.atomicallyBoth fun hotRef coldRef => do
      let hot ← hotRef.get
      if hot.stopping then
        return none
      let cold ← coldRef.get
      let id := cold.stopHookNext
      coldRef.set { cold with stopHookNext := id + 1, stopHooks := cold.stopHooks ++ [(id, who, x)] }
      return some id
  else
    return none

/-- **Find and remove one stop-time registration in a single pass.** A registration matches only when its
number and full owner identity (`WorkerId` token and index) both match. The returned list keeps the surviving
entries in their original append order; an absent or mismatched id answers `none` and returns nothing rebuilt,
so a no-op caller leaves the existing list and state untouched. -/
private def Executor.removeStopHook (hooks : List (Nat × Executor.WorkerId × α))
    (id : Nat) (who : Executor.WorkerId) :
    Option (α × List (Nat × Executor.WorkerId × α)) :=
  match hooks with
  | [] => none
  | (n, reg, x) :: rest =>
      if n == id then
        if Executor.OwnerToken.same reg.token who.token && reg.index == who.index then
          some (x, rest)
        else
          none
      else
        match Executor.removeStopHook rest id who with
        | none => none
        | some (found, rest') => some (found, (n, reg, x) :: rest')

/-- **Retire one stop-time settlement that has not run**, bound to the capability's owner exactly as `commit` is:
only a live registration with this number *and* this very `WorkerId` is removed. A retired number, an unknown
number, or a registration that names another executor's worker (or another worker of this one) is a no-op with no
state mutation, so one worker's capability cannot retire another worker's settlement. -/
private def Executor.cancelStop (e : Executor α cap) (who : Executor.WorkerId) (id : Nat) : IO Unit := do
  unless e.identifies who who.index do
    throw (IO.userError "Executor.cancelStop: the identity does not name this executor's worker")
  e.inject.atomicallyCold do
    let st ← get
    match Executor.removeStopHook st.stopHooks id who with
    | some (_, rest) => set { st with stopHooks := rest }
    | none => pure ()

/-- **Commit one settlement for one owner, retiring its stop registration in the same transition.**

The shared cell's section is the arbitration between a waiter's own completion and the close: the registration
`id` is removed and the item is placed on owner `who`'s pinned lane (`accepted`) only while `stopping` is false,
or after it for an admitted working lane (the same exception `onStopItem` states: a chain already in flight keeps
its delivery, and `stop` has already taken every pre-close registration, so a pre-close id finds nothing and is
`refused` — one settlement either way). Once that section has published the close, a caller that is on no lane
of this executor is answered `refused` and nothing is placed. The caller's own completion and the stop drain
therefore cannot both queue a settlement: whichever section runs first wins, the loser's item never exists, and
exactly one item reaches the owner's carrier. The identity is checked first.

The **origin** says which thread makes the delivery, and it is the caller's to state rather than something this
core reads from an OS thread id; a runtime caller derives it from `Ctx.matchesCurrentOwnerStop`, which the
runtime's registration for the calling thread informs, and the public `OwnerStop.commitOwner` re-checks that
registration before it states the owner origin.

* **Foreign** (`ownerOrigin = false`): the completion may arrive on any thread — another carrier, a timer, a
  teardown. The item is live work for a carrier that may already be parking, so the append takes the cell's
  submission mutex and publishes its readiness word, and, when a waiter is parked, counts one broadcast and
  wakes every parked carrier. The count moves only in the branch that actually issues `notifyAll`.
* **Owner** (`ownerOrigin = true`): the delivery is made by the owner's own carrier loop, so that carrier is
  running and will take the lane itself. The append is the private owner append — no mutex, no readiness word,
  no broadcast, no wake — exactly as `Executor.pushPinnedOwnerRaw` does for a raw owner-made delivery.

Both origins share the one-shot arbitration above, so a registration is settled exactly once either way.

A **foreign** commit also runs the target lane's installed wake once the section has published the item: the
lane it appended to may belong to an owner parked in a native loop poll — a registered carrier loop or the
default context a `blockOnIo` driver owns — which the shared cell's condition variable does not reach, so the
wake is what ends that park. It runs outside the shared cell, after the lane push and the readiness store inside
it, so a woken owner re-reads the lane and takes the item; the public `setCarrierWake` wake also runs whenever
installed.
An **owner** commit issues no such wake: its carrier is the running thread that will take the lane itself.

`refused` means the caller does not append anything and does not need to: the stop section has taken the
registration and will place the closed settlement itself. The commit is one-shot — a registration is live
exactly once — so a repeated or retired id is refused without a queue mutation. -/
private def Executor.commitStopItemCore (e : Executor α cap) (who : Executor.WorkerId) (id : Nat) (x : α)
    (ownerOrigin : Bool) (admitted? : Option Bool) : BaseIO Executor.PinnedAdmission := do
  let ownerOk := e.identifies who who.index
  let accepted ← e.inject.atomicallyBoth fun hotRef coldRef => do
    let hot ← hotRef.get
    let cold ← coldRef.get
    let refused ←
      if !ownerOk then pure true
      else if hot.stopping then
        match admitted? with
        | some admitted => pure (!admitted)
        | none => pure (!(← e.callerIsAdmitted))
      else pure false
    if refused then
      return false
    else
      -- One-shot: the registration must be live and name this very owner. A retired, absent or mismatched id is
      -- refused without touching the queues, so a second commit cannot duplicate the settlement.
      match Executor.removeStopHook cold.stopHooks id who with
      | some (_, rest) =>
          -- Only a delivery that can reach a parked carrier notifies, and only the branch that notifies
          -- counts a broadcast. An owner-made delivery wakes nobody because its carrier is running.
          let notify := !ownerOrigin && 0 < hot.parked
          coldRef.set { cold with
            stopHooks := rest
            pinnedBroadcasts := if notify then cold.pinnedBroadcasts + 1 else cold.pinnedBroadcasts }
          -- The owner's own delivery takes the private append; a delivery that may arrive on another thread
          -- takes the submission-mutex-protected append and its readiness publication. The shared cell is
          -- held here, so the nesting is the existing inject → queue order, never the reverse.
          if ownerOrigin then
            LeanIn.Runtime.PinnedCell.pushOwner (e.pinnedCell who.index) x
          else
            LeanIn.Runtime.PinnedCell.pushAfterClose (e.pinnedCell who.index) x
          if notify then e.cv.notifyAll
          return true
      | none => return false
  if accepted then
    -- A foreign delivery may have landed on a carrier parked in its own native loop poll, which the shared
    -- cell's condition variable does not reach. The target lane's wake runs after the section, and after the
    -- lane push and readiness store inside it, so a woken carrier re-reads the lane; the installed carrier wake
    -- also runs when present. The owner origin makes no such wake.
    unless ownerOrigin do
      e.runWorkerWake who.index
    return .accepted
  else
    return .refused

/-- **Commit a settlement through the owner-commit implementation.** One lane lookup supplies both halves of
the admission decision: `ownerOrigin` only when the registered lane is this executor's and this worker's, and
`admitted` whenever the lane belongs to this executor at all (the admitted-lane-after-close exception). No lane
registration gives `(false, false)`, so an unregistered thread takes the foreign route and is refused after the
close. -/
private def Executor.commitStopItemOwner (e : Executor α cap) (who : Executor.WorkerId) (id : Nat) (x : α) :
    BaseIO Executor.PinnedAdmission := do
  let (ownerOrigin, admitted) ←
    match ← LeanIn.Sched.LaneProvenance.classify e.instanceId (who.index % e.workerCount) with
    | .exact       => pure (true, true)
    | .otherWorker => pure (false, true)
    | .otherExecutor => pure (false, false)
    | .unbound     => pure (false, false)
  e.commitStopItemCore who id x ownerOrigin (some admitted)

/-- The bit that marks a native owner-close wait-slot id, separating it from the small inject stop-hook
numbers. A native id packs the slot generation and index below this tag bit. -/
private def closeSlotTag : Nat := 2 ^ 63

/-- **Register a close settlement through the native wait-slot table when the owner lane can take it.**
The item is borrowed by the native registration: on success C retains its own reference and returns a tagged
slot id; on refusal — closing, destroyed, table full or generation bound — the borrowed item is untouched and
the existing inject registration (`Executor.onStopItem`) retains the same admitted-lane, post-close and identity
semantics. A worker identity that does not name this executor's worker is refused before either table is
touched. -/
def Executor.registerCloseSlot (e : Executor α cap) (who : Executor.WorkerId) (x : α) :
    BaseIO (Option Nat) := do
  if e.identifies who who.index then
    let slotId ← LeanIn.Runtime.PinnedCell.registerWait (e.pinnedCell who.index) x
    if slotId != 0 then
      return some slotId.toNat
    else
      e.onStopItem who x
  else
    return none

/-- **Wake the owner of an accepted foreign-origin close-slot commit.** The close-path append already published
the cell's readiness under the submission mutex; this runs the shared-cell broadcast and the installed lane
wakes, exactly as the foreign inject commit does. It is the residual inject-cell section of the foreign path;
the owner-origin fast commit never reaches it. -/
private def Executor.wakeForeignCloseSlotCommit (e : Executor α cap) (worker : Nat) : BaseIO Unit := do
  e.inject.atomicallyBoth fun hotRef coldRef => do
    let hot ← hotRef.get
    if 0 < hot.parked then
      let cold ← coldRef.get
      coldRef.set { cold with pinnedBroadcasts := cold.pinnedBroadcasts + 1 }
      e.cv.notifyAll
  e.runWorkerWake worker

/-- **Commit a close-slot settlement with the lane-rechecked owner-origin spelling.** A tagged native id is
claimed on the owner's cell once: the owner-lane classification selects the lock-free owner FIFO append (return
code `1`, no inject cell, broadcast or wake) and any other caller takes the close-path foreign append (return
code `2`, readiness published) followed by the shared-cell broadcast and installed wake. A native claim refused
by its slot returns `refused`: the stop seal already owns the closed settlement, so no item is pushed twice. An
untagged id comes from the inject fallback and takes the existing `Executor.commitStopItemOwner` transition
unchanged. -/
def Executor.commitCloseSlotOwner (e : Executor α cap) (who : Executor.WorkerId) (id : Nat) (x : α) :
    BaseIO Executor.PinnedAdmission := do
  if id >= closeSlotTag then
    if !e.identifies who who.index then
      return .refused
    let ownerOrigin ←
      match ← LeanIn.Sched.LaneProvenance.classify e.instanceId (who.index % e.workerCount) with
      | .exact => pure true
      | _ => pure false
    let code ← LeanIn.Runtime.PinnedCell.commitWait (e.pinnedCell who.index) id.toUInt64 x
      (if ownerOrigin then 1 else 0)
    if code == 0 then
      return .refused
    else
      if code == 2 then
        e.wakeForeignCloseSlotCommit who.index
      return .accepted
  else
    e.commitStopItemOwner who id x

/-- **Commit a settlement that may arrive from any thread**, retiring the registration in the same transition:
the foreign-origin spelling of `Executor.commitStopItemCore`. The lane becomes ready and, with a waiter parked,
one broadcast is counted and every parked carrier is woken. The caller's lane admission is read only after the
close is observed, inside the shared section, so an open executor takes no lane-provenance lock. -/
private def Executor.commitStopItem (e : Executor α cap) (who : Executor.WorkerId) (id : Nat) (x : α) :
    BaseIO Executor.PinnedAdmission :=
  e.commitStopItemCore who id x false none

/-- **Install the public compatibility wake this executor runs whenever installed.** Kept as the public wake
seam for a bare executor and as the runtime's process-wide compatibility callback; a runtime-driven lane
registers its own raw native wheel wake through `Executor.setWorkerWake`, and the installed carrier wake still
runs alongside it. -/
def Executor.setCarrierWake (e : Executor α cap) (wake : BaseIO Unit) : IO Unit :=
  e.carrierWake.set (some wake)

/-- **Install worker `worker`'s started carrier-loop handle and targeted home-lane wake.**

This is runtime-internal plumbing for the carrier-start and loop-driving entries: the runtime stores the native
handle of the loop that drives the worker and the callback an accepted home push should run for that worker,
together in the worker's synchronized home-state cell under its mutex. The index is exact and range-checked
against `Executor.workerCount`: an index outside the executor's lanes is rejected with a `userError`, never
normalized onto another worker's lane, and nothing is overwritten. Within the range the per-worker arrays are
built from the same carrier count, so the stored entry is the worker's own. Re-installing replaces both values. -/
def Executor.installHomeWake (e : Executor α cap) (worker : Nat) (loopHandle : UInt64)
    (wake : BaseIO Unit) : IO Unit := do
  if worker >= e.workerCount then
    throw (IO.userError
      s!"Executor.installHomeWake: worker {worker} is outside the executor's {e.workerCount} workers")
  (e.homeStateCell worker).atomically do
    set (some loopHandle, some wake)

/-- **Clear worker `worker`'s home-lane state when it still names `loopHandle`.**

A matching-handle clear for loop-owner teardown: the worker's synchronized home-state cell returns to
`(none, none)` only when its stored started-loop handle equals `loopHandle`, so a newer installation that
replaced the released loop's state is never cleared by the older loop's teardown. An out-of-range worker is
rejected with a `userError`, never normalized onto another worker's lane. -/
def Executor.clearHomeWake (e : Executor α cap) (worker : Nat) (loopHandle : UInt64) : IO Unit := do
  if worker >= e.workerCount then
    throw (IO.userError
      s!"Executor.clearHomeWake: worker {worker} is outside the executor's {e.workerCount} workers")
  (e.homeStateCell worker).atomically do
    let state ← get
    match state with
    | (some handle, _) =>
        if handle == loopHandle then
          set ((none : Option UInt64), (none : Option (BaseIO Unit)))
    | (none, _) => pure ()

/-- **The started carrier-loop native handle stored for worker `worker`.** An exact-index read of the worker's
synchronized home-state cell under its mutex, not a modulo alias: an out-of-range index answers `none`, and an
in-range worker whose loop has not been installed or whose installation has been cleared answers `none`.
Read-only; it changes no wake, handle or lane state. -/
def Executor.startedLoopHandle? (e : Executor α cap) (worker : Nat) : IO (Option UInt64) := do
  if worker >= e.workerCount then
    return none
  else
    (e.homeStateCell worker).atomically do
      let state ← get
      return state.1

/-- **How many accepted home pushes have invoked worker `worker`'s installed home-wake callback.** Reads the
worker lane's scheduler-safe atomic with an acquire load. The lane resolves modulo the executor's carrier count
exactly as `Executor.tryPushHomeRaw` resolves the pinned cell it pushes to, so an out-of-range index aliases the
same lane its push does. Read-only; a worker with no accepted targeted pushes reads `0`. -/
def Executor.homeWakeCount (e : Executor α cap) (worker : Nat) : IO Nat := do
  return (← LeanIn.Runtime.AtomicUInt64.loadAcquire (e.homeWakeCountCell worker)).toNat

/-- **Install or clear worker `i`'s targeted native wake.** Internal runtime plumbing: a carrier or a
caller-driven loop entry installs its loop's raw wheel wake for the worker it drives and restores the previous
slot value in `try/finally` when the driven loop leaves, so a returned or stopped driver leaves no stale
callback. `i` is normalized modulo the worker count. Returns the previous slot value so a nested or sequential
driver restores its outer wake. The callback must be a raw native wheel wake, never a path that re-enters the
executor's pinned push. -/
def Executor.setWorkerWake (e : Executor α cap) (i : Nat) (wake : Option (BaseIO Unit)) :
    IO (Option (BaseIO Unit)) :=
  (e.workerWakeSlot i).modifyGet fun prev => (prev, wake)

/-- **Shutdown: close foreign pinned admission, seal the owner-close wait slots, then set the flag under the
shared lock and wake every parked carrier.**

Admission closes first, in every worker's cell and under that cell's submission mutex. It is not what orders an
append against the flag — an admitted push may append after the close — but it makes the cell's exclusion
decisive: a push reads the cell's admission word inside the same mutex it holds across its append, so the owner's
stop-path drain either follows the append or, when it came first, the push's own admission read observes the
close and refuses.

The native close-slot tables are sealed next, before `stopping` is published: each cell's seal closes its table
so later registrations fall back to the inject section, claims every live registration and pushes its closed
settlement after close, and waits for in-flight commits and pushes to finish, while a registration that falls
back during the seal is ordered with the inject section below. The flag itself is then set under the shared lock,
with every inject stop hook queued in the same section, so a park either sees it or is refused and no owner can
observe the close before its settlement is queued.

Two wakes follow the published close: the shared cell's `notifyAll`, for a carrier parked on this executor, and
every installed per-worker wake (`Executor.setWorkerWake`) and the installed `Executor.setCarrierWake`
compatibility wake when present, which ends the native poll of each lane this executor owns — and no other
executor's loops. Both run after `stopping` and the registered settlements are published, so a woken carrier
re-checks the flag and drains what the close queued, including any item a take already detached into its
owner-only backlog. The wake runs outside the shared cell. -/
def Executor.stop (e : Executor α cap) : IO Unit := do
  -- Every cell closes its own admission under its submission mutex before any settlement is queued and before
  -- `stopping` is published. A foreign push that accepted before its cell closed holds the mutex and appended, so
  -- it is visible to the final drain; one that arrives after reads the closed word and is refused.
  for i in List.range e.workers.size do
    LeanIn.Runtime.PinnedCell.closeAdmission (e.pinnedCell i)
  -- Every native close-slot table seals before `stopping` is published. A seal refuses later native
  -- registrations (they fall back to the inject section below), claims each live registration and pushes its
  -- closed settlement after close, and waits for in-flight commits and pushes to retire, so every fast
  -- settlement is queued before the close is observable and a late fast commit or cancel is refused.
  for i in List.range e.workers.size do
    let _ ← LeanIn.Runtime.PinnedCell.sealWait (e.pinnedCell i)
  -- **The registrations and the close are one section.** Every registered settlement item is placed on its
  -- owner's pinned lane inside this section — the lane push and its readiness word, with no second entry into
  -- the shared cell — before `stopping` is published, so no owner can observe the close before its settlement
  -- is queued. The section's own `notifyAll` releases a parked owner, and the take or final drain serves the
  -- item on that owner's carrier. A registration arriving after this section is retained only when the caller
  -- is a step on one of this executor's lanes (the admitted-lane exception); a registration from a thread on
  -- no lane reads `stopping`, is answered `none`, and settles immediately instead.
  e.inject.atomicallyBoth fun hotRef coldRef => do
    let hot ← hotRef.get
    let cold ← coldRef.get
    for (_, who, x) in cold.stopHooks do
      unless e.identifies who who.index do
        throw (IO.userError "Executor.stop: a registered settlement names another executor's worker")
      LeanIn.Runtime.PinnedCell.pushAfterClose (e.pinnedCell who.index) x
    hotRef.set { hot with stopping := true }
    coldRef.set { cold with stopHooks := [] }
    LeanIn.Runtime.AtomicUInt64.storeRelease e.stoppingMirror 1
    e.cv.notifyAll
  -- **Every lane parked in its own native loop poll is woken here**, outside the shared cell. The condition
  -- variable above releases a carrier parked on the executor, but not one parked in the I/O loop it owns, so
  -- the close runs every installed per-worker wake once and the installed carrier wake when present, and no
  -- other executor's loops. It runs after the flag and the registered settlements
  -- are published, so every woken carrier re-checks `stopping` and takes what the close queued rather than
  -- observing a half-published close.
  (liftM e.wakeOwnerLanes : IO Unit)

/-! ### A worker's own queue -/

/-- **T3, the local submit**: worker `i`'s ring, and the placement rule's overflow appended to the shared
list in the same path. The shared section is taken after this pool's, which is the only lock order here.

The push owes no wake only when the calling thread is worker `i`'s registered driver (a step's own re-enqueue
from the worker firing it); a foreign maker publishes the worker's local-ready word and broadcasts after the
append (`signalLocalReady`). The overflow, if any, unparks through `pushItems` as every shared push does.

`@[inline]`: a per-item hot path, like `takeFor` — the body is one pool transaction for the owner thread. -/
-- the owner section is total BaseIO, so lock/set/unlock needs no unwind path; if any throwing or partial operation is ever added here, the design must change.
@[inline]
def Executor.submitLocalRaw (e : Executor α cap) (i : Nat) (x : α) : BaseIO Unit := do
  let cell := e.cell i
  cell.lockOwner
  let p ← cell.getOwner
  let r := p.submit x
  cell.setOwner r.2
  e.storePoolBits i r.2
  -- Keep the overflow append inside the pool lock to preserve the existing pool → inject accounting window.
  if !r.1.isEmpty then e.pushItems r.1
  cell.unlockOwner
  unless ← e.isOwnerMaker i do
    e.signalLocalReady i

/-- **T2, the local spawn**: worker `i`'s LIFO slot, displacing its occupant through the same placement
rule a submit uses. The owner-made rule and the foreign maker's wake are `submitLocalRaw`'s. -/
@[inline]
def Executor.spawnLocalRaw (e : Executor α cap) (i : Nat) (x : α) : BaseIO Unit := do
  (e.cell i).atomicallyThen
    (fun p => do
      let r := p.spawn x
      pure ((r.1, r.2), r.2))
    (fun (overflow, next) => do
      e.storePoolBits i next
      if !overflow.isEmpty then e.pushItems overflow else pure ())
  unless ← e.isOwnerMaker i do
    e.signalLocalReady i
/-- **T4, the tick**: worker `i`'s allowance refreshes, and only worker `i`'s. -/
def Executor.tickFor (e : Executor α cap) (i : Nat) : IO Unit :=
  (e.cell i).atomicallyThen
    (fun p => do
      let next := Pool.tick p
      pure (next, next))
    (fun next => e.storePoolBits i next)

/-- **T5, the steal**: one element out of one other worker's queue.

The thief takes **one** element — the victim's ring front — and the item *is* the take: it is returned to the
caller and nothing is staged in the thief's own queue. Batch size one is the design, and the reason is the lock
discipline D4 records: under a lock, batching lengthens the critical section and blocks the victim, so the
inversion is not worth the amortisation. The victim's **LIFO slot is never stolen**: `takeFromRing` cannot see
it, so the ring is the thief's only reach — which is also why a chain, whose links live in the slot, does not
cross carriers. -/
def Executor.stealInto (e : Executor α cap) (_i j : Nat) : IO (Option α) := do
  let bits ← e.loadPoolBits j
  if (bits &&& (3 : UInt64)) == 0 then
    return none
  else
    (e.cell j).atomicallyThen
      (fun p =>
        let r := p.takeFromRing
        pure ((r.1, r.2), r.2))
      (fun (item, next) => do
        e.storePoolBits j next
        pure item)

/-- **The ordinary take's record for worker `i`**: its own pool's decision, with what that decision flushed
appended to the shared list inside the same pool section.

The pool's decision carries the allowance's refresh: a take the slot served spends it, and any other decision
— a flush, or a ring take — refreshes it, so the slot's *consecutive* polls are bounded at `lifoCap` while a
chain that yields is never demoted. Folding the refresh into `Pool.takeReport` rather than ticking here is
what makes this spelling and the driver's `takeReport` read one transaction, so the two cannot disagree about
the allowance.

The record stops at the pool because what the caller adds differs: `takeOrdinary` adds one steal attempt and
the shared list, and the driver's `takeReport` adds the shared list alone. -/
-- the owner section is total BaseIO, so lock/set/unlock needs no unwind path; if any throwing or partial operation is ever added here, the design must change.
private def Executor.takeOrdinaryReport (e : Executor α cap) (i : Nat) : IO (TakeReport α cap) := do
  let cell := e.cell i
  cell.lockOwner
  let p ← cell.getOwner
  let rep := p.takeReport
  cell.setOwner rep.pool
  e.storePoolBits i rep.pool
  -- Keep the flush append inside the pool lock to preserve the existing pool → inject accounting window.
  if !rep.flushed.isEmpty then e.pushItems rep.flushed
  cell.unlockOwner
  return rep

/-- **The ordinary take for worker `i` without its report**: the compact pool decision, with any flush
appended to the shared list inside the same pool section. -/
private def Executor.takeOrdinaryStep (e : Executor α cap) (i : Nat) : IO (Option α) := do
  let cell := e.cell i
  cell.lockOwner
  let p ← cell.getOwner
  let step := p.takeStep
  cell.setOwner step.pool
  e.storePoolBits i step.pool
  -- Keep the flush append inside the pool lock to preserve the existing pool → inject accounting window.
  if let some x := step.flushed then e.pushOne x
  cell.unlockOwner
  return step.item

/-- **The ordinary take for worker `i`**: its own queue first — the slot while the allowance lasts, else the
slot cleared for the shared list and then the ring — then one steal attempt against one other worker,
round-robin, then the shared list. The flush runs inside this pool's section and appends to the shared list
there, which is the pool → inject order again. -/
private def Executor.takeOrdinary (e : Executor α cap) (i : Nat) : IO (Option α) := do
  let bits ← e.loadPoolBits i
  let item ←
    if bits == 0 then
      pure (none : Option α)
    else
      e.takeOrdinaryStep i
  match item with
  | some _ => return item
  | none =>
    if 1 < e.workers.size then
      let stolen ← e.stealInto i ((i + 1) % e.workers.size)
      match stolen with
      | some _ => return stolen
      | none   => pure ()
    e.popInject

/-- **T1 and S2: take one item for worker `i`**, alternating the owner-only pinned lane with ordinary work.

The lane's `prefer` says which comes first: after a pinned take ordinary work goes first, and after an ordinary
take the lane does, so neither ready lane starves the other. When the preferred lane is empty the other is
consulted; when there is no pinned work the order is exactly the ordinary one — its queue, one steal, the
shared list.

`@[inline]`: this is the per-item hot path. The ordinary path is one pool transaction, as before; a worker
that has never received pinned work pays one owner-tier append or take (no mutex) plus one readiness read, and
no inject lock. A pinned take pops the owner FIFO and then the owner-only foreign backlog with no mutex and
acquires the submission mutex only to refill that backlog from a published inbound list. A **foreign**
push that lands after an empty preferred attempt sets the readiness word, which keeps `park` from sleeping, so
the fall-through needs no second lane inspection; a foreign maker's append to this worker's own queue sets the
local-ready word, which the park predicates read beside the pinned word. **After ordinary and pinned work are
exhausted, worker `0`'s owner poll is one last source**: the inject section that appends a prompt is the one
this take reads, so a
prompt appended behind a failed lane/pool/list take cannot be missed, and no other worker ever reads the sink. -/
@[inline]
def Executor.takeFor (e : Executor α cap) (i : Nat) : IO (Option α) := do
  match ← e.attemptPinned i with
  | .served x => return some x
  | .empty =>
      -- The preferred lane was inspected and empty. A foreign push that lands after this point sets the
      -- readiness word, which keeps `park` from sleeping; the next take serves it. So the ordinary path is the
      -- whole take here, with no second pinned-cell inspection.
      let ordinary ← e.takeOrdinary i
      match ordinary with
      | some _ => return ordinary
      | none   => e.takeOwnerPoll i
  | .deferred =>
      let ordinary ← e.takeOrdinary i
      match ordinary with
      | some _ => return ordinary
      | none   =>
          let pinned ← e.takePinned i
          match pinned with
          | some _ => return pinned
          | none   => e.takeOwnerPoll i

/-- **S3, park worker `i`**: refused while its own queue, its pinned lane, the shared list, or (for worker `0`)
the owner-poll sink holds anything, recorded and waited for otherwise.

The worker's own pool emptiness is read under its own lock first as a fast refusal; a foreign maker's append can
still land after that read, which is why the park predicate reads worker `i`'s local-ready word as well as the
shared list, the stopping flag and *its own* pinned readiness word **inside** the shared section that records
the park and waits. The pinned word lives in the cell and the local word in its own atomic cell, so both acquire
loads take no lock and wait on no pusher. The pinned word reports published inbound foreign work only; the
owner-only backlog is not in it, and a park is reached only after a pinned take found the owner FIFO and backlog
empty (the same rule the private FIFO already had), so backlog work cannot be stranded behind a park. An
owner-made enqueue needs no word: its caller is the owner running a step, so it cannot be the parked wait this
predicate protects. A foreign maker's push stores the word before it takes the shared cell, so this load sees
the word set when the pusher's section ran first, and otherwise the pusher enters only after the park is
recorded and broadcasts — the case split is stated once at `tryPushPinnedRaw` and at `signalLocalReady`. The
park's exit clears the local-ready word before returning, so the owner's next take loop runs before the next
park and a cleared word cannot strand a later append.

The word is resolved at the same modulo-normalized index `tryPushPinnedRaw` writes and `pinnedCell` resolves, so
an index past the carrier count reads the word of the lane that index aliases rather than missing it entirely.
The park is recorded in the shared cell, which is what makes `parked` readable — and what a push tests before it
notifies. -/
def Executor.park (e : Executor α cap) (i : Nat) : IO Bool := do
  let empty ← (e.cell i).inspect fun p => pure (p.inFlight == 0)
  if !empty then return false
  else
    let recorded ← IO.mkRef false
    e.inject.atomicallyOnceHot e.cv
      (pred := do
        let st ← get
        let ready ← e.pinnedReady i
        let localReady ← e.localReadySet i
        if st.stopping ∨ st.items.size ≠ 0 ∨ ready ≠ 0 ∨ localReady ≠ 0 ∨
            (i = 0 ∧ (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.pollPendingMirror) != 0) then
          return true
        else
          -- Every waiter records itself, once per wait. The predicate is re-evaluated after every wake, and a
          -- spurious one must not carry the count past the threads that are actually parked.
          let already ← recorded.get
          if !already then
            set { st with parked := st.parked + 1 }
            e.noteBoundaryPark i
            recorded.set true
          return false)
      (k := do
        let st ← get
        let was ← recorded.get
        if was then
          set { st with parked := if 0 < st.parked then st.parked - 1 else 0 }
          e.noteBoundaryUnpark i
          recorded.set false
        -- The park's exit clears worker `i`'s local-ready word: the owner takes before it can park again, so
        -- clearing here cannot lose a later append behind this park.
        LeanIn.Runtime.AtomicUInt64.storeRelease (e.localReadyWord i) 0)
    return true

/-- **The driver's wait**: block until the shared list holds something or the program has finished.

It records the wait in the same `parked` field a carrier's park does, because the driver on the calling thread
*is* the waiter in its configuration — worker `0` is the thread that parks — and a producer's wake is decided
by that field. A wait that did not record itself is a wait nothing wakes: the shipped single-carrier driver
always counted itself (`Executor.parkUntilWork` set `sched.parked := 1` while waiting), and a second source of
truth for who waits is exactly what the protocol's one-cell design exists to avoid.

It also loads worker `0`'s pinned readiness word and local-ready word, because the driver stands in for worker
`0`: a foreign pinned enqueue for that lane and a foreign maker's append to worker `0`'s own queue release the
wait exactly as a shared push does. An owner-made enqueue cannot be the wake this wait needs — its caller is the
driver itself, running a step — so it sets no word. The owner-poll sink's pending items release it too, because
the driver is the consumer that has to fire them.

It **does** treat `stopping` as a reason to proceed: a stop is a drain, and the driver is the thread that keeps
draining it, but a drain's completion is level-triggered rather than one notification. A published close releases
the wait so the caller re-reads what the drain still owes — the program's own completion, a carrier's delivery,
an item the sink accepted — instead of parking on a wake that a later event might never repeat; a continuation
registered on a leaf is not in any queue, and the caller's next read (a bounded poll, or `takeFor`) is what
serves it. It does read `wakes`, because the program's last step may run on a carrier while the driver waits
here: a token recorded before this park is still seen, and the one this park consumes is dropped so an
unfinished driver cannot spin on a completion that was not its own. -/
def Executor.waitForWork (e : Executor α cap) : IO Unit := do
  let recorded ← IO.mkRef false
  e.inject.atomicallyOnceHot e.cv
    (pred := do
      let st ← get
      let ready ← e.pinnedReady 0
      let localReady ← e.localReadySet 0
      if st.items.size ≠ 0 ∨ st.wakes ≠ 0 ∨ ready ≠ 0 ∨ localReady ≠ 0 ∨
          (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.pollPendingMirror) != 0 ∨ st.stopping then
        return true
      else
        -- Every waiter records itself, once per wait, the driver included: a wait that did not record itself
        -- is a wait nothing wakes, and a re-evaluated predicate must not count the same wait twice.
        let already ← recorded.get
        if !already then
          set { st with parked := st.parked + 1 }
          e.noteBoundaryPark 0
          recorded.set true
        return false)
    (k := do
      let st ← get
      let was ← recorded.get
      if was then e.noteBoundaryUnpark 0
      let st := if was then
          { st with parked := if 0 < st.parked then st.parked - 1 else 0 }
        else st
      recorded.set false
      -- Consume the completion token this park was released for, if any. Leaving it set would make the next
      -- park of an unfinished driver return at once on a completion that was not its own.
      set (if st.wakes ≠ 0 then { st with wakes := st.wakes - 1 } else st)
      -- The park's exit clears worker `0`'s local-ready word; the driver's take loop follows every exit.
      LeanIn.Runtime.AtomicUInt64.storeRelease (e.localReadyWord 0) 0)

/-- **The stopping driver's wait on the executor condition**: block until the shared list holds work, a wake
token or the program's completion is recorded, worker `0`'s pinned or local-ready word is set, or the owner-poll
sink holds a pending prompt — never on `stopping` alone. Internal runtime plumbing for the driver loops'
stop-drain paths (`Driver.blockOn*` and `Net.blockOnPinnedCarrierLoop`). It records itself in `parked` and
consumes one wake token exactly as `waitForWork` does, so a shared push (`notifyOne`), a foreign pinned or local
push (`notifyAll`), an owner-poll offer (`notifyAll`) and `noteFinished` (`wakes` plus `notifyAll`) all release
it without a new per-push signal. It is not a boundary wait and keeps `park`/`waitForWork`'s counters unchanged. -/
def Executor.waitForDrainWork (e : Executor α cap) : IO Unit := do
  let recorded ← IO.mkRef false
  e.inject.atomicallyOnceHot e.cv
    (pred := do
      let st ← get
      let ready ← e.pinnedReady 0
      let localReady ← e.localReadySet 0
      if st.items.size ≠ 0 ∨ st.wakes ≠ 0 ∨ ready ≠ 0 ∨ localReady ≠ 0 ∨
          (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.pollPendingMirror) != 0 ∨
          (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.finishedMirror) != 0 then
        return true
      else
        let already ← recorded.get
        if !already then
          set { st with parked := st.parked + 1 }
          recorded.set true
        return false)
    (k := do
      let st ← get
      let was ← recorded.get
      let st := if was then
          { st with parked := if 0 < st.parked then st.parked - 1 else 0 }
        else st
      let st := if st.wakes ≠ 0 then { st with wakes := st.wakes - 1 } else st
      recorded.set false
      set st
      -- The wait's exit clears worker `0`'s local-ready word; the driver's take loop follows every exit.
      LeanIn.Runtime.AtomicUInt64.storeRelease (e.localReadyWord 0) 0)

/-- **Worker `0`'s stop-drain wait**: block until the owner-poll sink closes, holds a pending prompt, or a
shared-ready source holds work or a wake token — never on `stopping` alone. Internal runtime plumbing called by
`Executor.drainAfterStop` in place of a timed re-read. The sink's close (`endOwnerPoll`) and offer
(`offerOwnerItem`) notify under the cell's lock, and shared or pinned readiness releases it as `waitForDrainWork`
does. It records itself in `parked`, consumes one wake token and clears worker `0`'s local-ready word on exit;
it is not a boundary wait and keeps `park`/`waitForWork`'s counters unchanged. -/
def Executor.waitForOwnerPollDrain (e : Executor α cap) : IO Unit := do
  let recorded ← IO.mkRef false
  e.inject.atomicallyOnceBoth e.cv
    (pred := fun hotRef coldRef => do
      let hot ← hotRef.get
      let cold ← coldRef.get
      let ready ← e.pinnedReady 0
      let localReady ← e.localReadySet 0
      if cold.pollClosed ∨
          (← LeanIn.Runtime.AtomicUInt64.loadAcquire e.pollPendingMirror) != 0 ∨
          hot.items.size ≠ 0 ∨ hot.wakes ≠ 0 ∨ ready ≠ 0 ∨ localReady ≠ 0 then
        return true
      else
        let already ← recorded.get
        if !already then
          hotRef.set { hot with parked := hot.parked + 1 }
          recorded.set true
        return false)
    (k := fun hotRef _ => do
      let hot ← hotRef.get
      let was ← recorded.get
      let hot := if was then
          { hot with parked := if 0 < hot.parked then hot.parked - 1 else 0 }
        else hot
      let hot := if hot.wakes ≠ 0 then { hot with wakes := hot.wakes - 1 } else hot
      recorded.set false
      hotRef.set hot
      -- The wait's exit clears worker `0`'s local-ready word; the drain's take loop follows every exit.
      LeanIn.Runtime.AtomicUInt64.storeRelease (e.localReadyWord 0) 0)

/-- **The parallel entry's wait**: block the calling thread until the program records its completion.

The caller is not a carrier and does not run a worker loop, so it awaits the completion flag the program's last
step sets (`noteFinished`). It waits on a dedicated `finishedCv` under the shared cell's lock, not on `e.cv`: a
shared push wakes one waiter (`notifyOne`), and a caller parked there would compete with the carrier that wake is
meant for. `noteFinished` sets `finished` and notifies `finishedCv` in that same section, so a completion before
the wait is seen by the predicate and one after it releases the wait; `finishedCv` consumers never take a
carrier's wake token. -/
def Executor.waitFinished (e : Executor α cap) : IO Unit := do
  e.inject.atomicallyOnceCold e.finishedCv
    (pred := do return (← get).finished)
    (k := pure ())

/-- **Record that one carrier thread has reached the end of `launchCarrier`.** Internal runtime plumbing for
`Runtime.waitCarriers`: the exit count and the broadcast share the carrier-exit lock, so a carrier that leaves
around its waiter's check is always observed instead of being missed between a check and a park. -/
def Executor.noteCarrierExit (e : Executor α cap) : IO Unit :=
  e.carrierExitState.atomically do
    set ((← get) + 1)
    e.carrierExitCv.notifyAll

/-- **Wake waiters on the carrier-exit condition without changing the exit count.** Internal runtime plumbing
for `Runtime.waitCarriers`: a completion that makes the ready predicate true calls this after publishing its
result, so a waiter parked on `carrierExitCv` with that predicate is released. The caller must not hold a lock
that a `waitCarrierExitOrReady` predicate takes while calling this. -/
def Executor.notifyCarrierWaiters (e : Executor α cap) : IO Unit :=
  e.carrierExitState.atomically do
    e.carrierExitCv.notifyAll

/-- **Clear the carrier-exit count before a new carrier set starts.** Internal runtime plumbing for
`Runtime.startCarriersOn`, called before any carrier thread is launched so a pre-shift failure still publishes
its exit after the reset. Starting carriers while another wait is active is not supported: the reset clears the
shared count under the carrier-exit lock. -/
def Executor.resetCarrierExit (e : Executor α cap) : IO Unit :=
  e.carrierExitState.atomically do
    set (0 : Nat)

/-- Whether any carrier has signalled its exit through `Executor.noteCarrierExit`. -/
def Executor.carrierExited (e : Executor α cap) : IO Bool :=
  e.carrierExitState.atomically do return (← get) > 0

/-- **Wait until a carrier exit is recorded or `ready` reports true**, evaluating `ready` under the carrier-exit
lock after the exit count is found zero. Internal runtime plumbing for `Runtime.waitCarriers`; `ready` reads its
own completion cell and takes no lock this module holds. -/
def Executor.waitCarrierExitOrReady (e : Executor α cap) (ready : IO Bool) : IO Unit :=
  e.carrierExitState.atomicallyOnce e.carrierExitCv
    (pred := do
      if (← get) > 0 then return true
      else ready)
    (k := pure ())

/-! ### The carrier loop -/

/-- One more item fired on this carrier's books, and the clock it took. -/
def Executor.fireMetered (e : Executor α cap) (i : Nat) (fire : Nat → α → IO Unit) (x : α) : IO Unit := do
  if e.metered then
    let t0 ← IO.monoNanosNow
    fire i x
    let t1 ← IO.monoNanosNow
    e.counters.atomically do
      set (countersAt i (fun c => { c with fired := c.fired + 1, busyNanos := c.busyNanos + (t1 - t0) })
        (← get))
  else fire i x

/-- **Record one carrier's own TID at its normalized worker index.** The internal path for a carrier binding
that has already read its own thread id: one counters section, and no lane lookup or second thread-id read. -/
def Executor.recordCarrierTidAt (e : Executor α cap) (index : Nat) (tid : UInt64) : IO Unit :=
  e.counters.atomically do
    set (countersAt index (fun c => { c with tid := tid }) (← get))

/-- **Record the calling thread's own lane TID in its per-carrier counters.** The only metric write reachable
without the runtime's loops, and it takes no lane or thread id: it reads the private firing-lane binding the
runtime installed for the calling thread and writes that lane's TID at that index — and only when the binding
names this executor. With no binding, or a binding on another executor, it writes nothing, so the metric can
never be made to name a lane the caller does not run. The runtime's carrier loop is the only caller. -/
def Executor.recordCarrierTid (e : Executor α cap) : IO Unit := do
  if ← LeanIn.Sched.LaneProvenance.isInstance e.instanceId then
    match ← LeanIn.Sched.LaneProvenance.currentLane? with
    | some (_, index) =>
        let tid ← IO.getTID
        e.recordCarrierTidAt index tid
    | none => pure ()

/-- **One worker's owner-keyed close-hook capability.** Its representation is private and the only value is the
one `Executor.ownerStop` mints for a worker of this executor, so the capability is reached through its
register/registerStrict/cancel/`same`/commit/commitOwner operations: a delivery that must settle on its owner's
carrier after the close registers an item before it parks, a settlement that arrives another way retires the
registration, and a committed transition retires and queues the item in one step. Ordinary `register` retains an
admitted-lane post-stop registration for a chain already in flight, while `registerStrict` answers `none` once
the close is published regardless of lane admission, so an entry that cannot outlive the stop section settles
closed inline. The commit's origin is checked rather than trusted: `commitOwner` makes the private owner append
only when the calling thread is the runtime's registered owner lane, and any other caller takes the foreign
`commit`, which appends under the cell's submission mutex, makes the lane ready and wakes a parked carrier. `same`
compares two capabilities as full worker identities, so the lane this one acts on is the loop owner's only when
the two were minted for the same executor and worker.

The registration, retirement and commit operations take the worker identity they act on rather than capturing
one, and `atWorker` re-points the capability at another worker of the same executor. A context that travels to a
different firing lane then carries that lane's capability instead of one minted for the worker that created it,
while the operations and the identity `same` compares stay in step: a re-pointed capability cannot name one lane
and act on another. -/
structure Executor.OwnerStop (α : Type) where
  private mk ::
  /-- Register an item for `who`'s pinned lane, answering its retirement number or `none` once the close has
  taken its registrations. -/
  private registerImpl : Executor.WorkerId → α → BaseIO (Option Nat)
  /-- Strict post-close registration: answers `none` once the close is published, even from an admitted lane,
  because no stop section remains to drain a retained hook. -/
  private registerStrictImpl : Executor.WorkerId → α → BaseIO (Option Nat)
  /-- Retire a registration for `who` whose settlement arrived another way. -/
  private cancelImpl   : Executor.WorkerId → Nat → IO Unit
  /-- Retire a registration for `who` and place the item on its lane in one committed transition. -/
  private commitImpl   : Executor.WorkerId → Nat → α → BaseIO Executor.PinnedAdmission
  /-- The same transition for a settlement `who`'s own carrier loop delivered: the private owner append, with no
  mutex, readiness word, broadcast or wake. -/
  private commitOwnerImpl : Executor.WorkerId → Nat → α → BaseIO Executor.PinnedAdmission
  /-- The worker this capability currently names. Kept so two capabilities can be compared as identities, and
  re-pointed only by `atWorker`; it is never exposed as a number. -/
  private who           : Executor.WorkerId
  /-- The carrier count of the executor that minted this capability. `atWorker` normalizes a firing index with
  it exactly as `Executor.workerId` does, so a re-pointed capability always names a lane that executor has. -/
  private workerCount   : Nat
  /-- The numeric identity of the executor instance that minted this capability, used by
  `firesOnRegisteredLane?` to tell this executor's registered lane from another executor's same-numbered lane.
  Never projected: it is not the owner token and compares no capability. -/
  private instanceId    : Nat

namespace Executor
namespace OwnerStop

/-- Register an item with this worker's owner-keyed close hook. -/
def register (c : Executor.OwnerStop α) (x : α) : BaseIO (Option Nat) := c.registerImpl c.who x

/-- Register an item strictly: answers `none` whenever the close is already published, regardless of lane
admission, so a post-stop entry settles closed inline instead of retaining a hook no stop section will drain. -/
def registerStrict (c : Executor.OwnerStop α) (x : α) : BaseIO (Option Nat) := c.registerStrictImpl c.who x

/-- Retire a registration whose settlement arrived another way. -/
def cancel (c : Executor.OwnerStop α) (id : Nat) : IO Unit := c.cancelImpl c.who id

/-- Retire the registration and place the item on the owner's lane in one committed transition. The delivery may
arrive from any thread, so the lane is made ready, every carrier parked on the executor is woken, and the
installed carrier-loop wake ends a driver parked in its own loop poll. -/
def commit (c : Executor.OwnerStop α) (id : Nat) (x : α) : BaseIO Executor.PinnedAdmission :=
  c.commitImpl c.who id x

/-- **Commit a settlement the owner's lane is making.** The no-wake owner transition is taken only when the
calling thread is the runtime's registered owner lane for this capability: the private lane registration must
name this executor instance and this worker's normalized index. Any other caller — an unregistered thread, or
one registered for another lane or another executor — takes the foreign `commit` instead, so the lane is made
ready, a parked carrier is woken, and the installed owner wake runs. A caller-supplied capability therefore
cannot turn a direct call into a no-wake owner delivery; the returned admission and the one-shot arbitration
are unchanged, so a caller that already holds the registration sees `accepted`/`refused` exactly as before.
Awaited, parked and general controlled operations still register and retire their own stop hook through this
transition; a no-controls owner-lane receive may settle buffered bytes or end of stream inline without a stop
registration or owner commit. -/
def commitOwner (c : Executor.OwnerStop α) (id : Nat) (x : α) : BaseIO Executor.PinnedAdmission :=
  c.commitOwnerImpl c.who id x

/-- **This capability at another worker of the same executor**, or `none` when `token` names another executor.
The comparison is `OwnerToken.same`, so a capability can only be re-pointed within the executor that minted it:
it is never derived across executors, and its operations are not re-minted either — they are the same
executor's, keyed by the identity this value names. The index is normalized the way `Executor.workerId`
normalizes it, so an index past the carrier count is the lane it aliases rather than an identity of its own.
Returning the capability itself when the index resolves to the one it already names keeps a rebind on the same
lane allocation-free. -/
@[inline] def atWorker (c : Executor.OwnerStop α) (token : Executor.OwnerToken) (i : Nat) :
    Option (Executor.OwnerStop α) :=
  match Executor.OwnerToken.same token c.who.token with
  | false => none
  | true =>
      let index := i % c.workerCount
      if index == c.who.index then some c
      else some ⟨c.registerImpl, c.registerStrictImpl, c.cancelImpl, c.commitImpl, c.commitOwnerImpl,
                 ⟨c.who.token, index⟩, c.workerCount, c.instanceId⟩

/-- **Whether this capability names the worker identity `who`.** The comparison is the full `WorkerId` — the
executor's minted token and the normalized worker index — and nothing is projected out of the capability: no
identity escapes and no register/commit is reached. A caller holding an opaque firing identity compares it with
a route capability through this. -/
@[inline] def identifies (c : Executor.OwnerStop α) (who : Executor.WorkerId) : Bool :=
  Executor.OwnerToken.same c.who.token who.token && c.who.index == who.index

/-- **Whether the calling thread's registered firing lane is the lane this capability names.** `some true` when
the thread is running a runtime lane and it is this capability's worker of this capability's executor; `some
false` when it is a registered lane of another worker or another executor; `none` when the calling thread
carries no runtime lane registration at all — a caller thread outside every driver, or a synthetic one. The
registration compared is the runtime's own, installed by its concrete driver loops through
`LaneProvenance.withLane`; a context's token and worker index cannot move it, and no thread id is an input, so a
context cannot supply its own provenance. A settlement holding a runtime capability treats `none` as foreign, so
`some false` refuses an owner origin even when the identity comparison matched. An identity-only reading
(`Ctx.currentOwnerLane?`) stays an observation and is never an owner-origin authority. -/
def firesOnRegisteredLane? (c : Executor.OwnerStop α) : BaseIO (Option Bool) := do
  match ← LeanIn.Sched.LaneProvenance.classify c.instanceId c.who.index with
  | .unbound       => pure none
  | .exact         => pure (some true)
  | .otherExecutor => pure (some false)
  | .otherWorker   => pure (some false)

/-- **Whether two capabilities were minted for the same worker of the same executor.** The comparison is
`identifies` against the other capability's worker identity — the executor's minted token and the normalized
worker index — so the same numeric worker index in another executor's capability is not a match. A delivery uses
it to ask whether the lane it commits to is the lane the connection's route installed for the loop that delivers
the completion. -/
@[inline] def same (a b : Executor.OwnerStop α) : Bool := a.identifies b.who

end OwnerStop
end Executor

/-- **The owner-keyed close-hook capability for one worker of this executor.** The identity is checked by the
operations that use it; this value only names the lane they act on. The registration, retirement and commit
operations take the worker identity rather than capturing it, so `OwnerStop.atWorker` can hand the same
executor's capability to another firing worker without minting anything new; `workerCount` is what makes that
derivation normalize an index exactly as `Executor.workerId` does. -/
def Executor.ownerStop (e : Executor α cap) (who : Executor.WorkerId) : Executor.OwnerStop α :=
  ⟨(fun w it => e.onStopItem w it), (fun w it => e.onStopItemStrict w it),
   (fun w id => e.cancelStop w id), (fun w id it => e.commitStopItem w id it),
   (fun w id it => e.commitStopItemOwner w id it), who, e.workerCount, e.instanceId⟩

/-- **The owner's final drain on the stop path.**

Called by the carrier that has just observed `stopping`, it takes and fires until nothing is left. The empty
take that observed the flag can itself precede a foreign push's append, so leaving there would abandon an item
the push had already been accepted for; this pass is what serves it. The foreign doors are closed by `stop`, so
the lane and the shared list cannot gain an item behind this loop — but **the owner-poll sink can**, until the
serving route that owns it ends its session. Worker `0`'s drain therefore leaves only when the sink is closed
*and* its take found nothing: an offer that ran before the close is served, and one that arrives after it appends
nothing. Any other worker's drain leaves at its first empty take, because the sink belongs to worker `0` alone.
A closed-and-empty sink with no session to reopen it is the initial state, so an executor no serving route uses
drains exactly as before.

The identity is checked before the lane is touched. `who` carries the executor's minted token and the worker
index, and it must name both this executor and the worker `i` whose lane this drain will read: a token from
another executor at the same index is refused loudly rather than allowed to drain a lane that is not that
executor's. Neither half is enough alone, and no OS thread id stands in for either.

**The drain ends in the cell's destroy.** Once admission is closed and the pass has taken everything it can
(owner FIFO, owner-only foreign backlog and permitted inbound foreign work through the stop-path push), this
owner explicitly destroys its own cell: under the submission mutex it detaches the owner queue, inbound foreign
queue and owner-only backlog, clears readiness and depth and tombstones the shell, then releases every queued
reference exactly once outside that mutex; the native queue resources are freed and the shell is tombstoned, so
the later shell finalizer releases no further queued references; it still destroys the cell mutex and frees the
shell. That is the
owner-exit lifecycle. A carrier that never reaches this pass — a throwing start hook, an unstarted or stopped
worker, a work item that throws out of the owner loop — leaves its cell to the external finalizer, which runs the
same lock-protected, idempotent destroy. A caller-driven loop that does not reach this pass is likewise
finalizer-reclaimed rather than owner-destroyed. -/
def Executor.drainAfterStop (e : Executor α cap) (who : Executor.WorkerId) (i : Nat)
    (fire : Nat → α → IO Unit) : IO Unit := do
  unless e.identifies who i do
    throw (IO.userError
      s!"Executor.drainAfterStop: the identity does not name worker {i} of this executor, so this lane has \
         a different owner")
  let mut go := true
  while go do
    match ← e.takeFor i with
    | some x => e.fireMetered i fire x
    | none   =>
        if i = 0 then
          if ← e.ownerPollClosed then go := false
          else
            -- **Wait on the sink's close or a ready source, never on `stopping` alone.** The sink's close and an
            -- offer notify the shared condition, so the loop re-takes after every wake; when the sink closes
            -- with no pending prompt, the next take finds nothing and the closed check ends the drain.
            e.waitForOwnerPollDrain
        else go := false
  -- The owner's exit, after its final drain: release what is left once, free the native queue and tombstone the
  -- shell. Idempotent, so a repeated drain cannot release anything twice.
  LeanIn.Runtime.PinnedCell.destroy (e.pinnedCell i)

/-! ### The driver's operations: worker 0 on the calling thread -/

/-- **Submit into worker `0`'s queue**: the driver's spelling. The push owes no wake only when the calling
thread is worker `0`'s registered driver or stand-in; any other thread publishes worker `0`'s local-ready word
and broadcasts, waking a parked driver. -/
@[expose] def Executor.submit (e : Executor α cap) (x : α) : IO Unit := do e.submitLocalRaw 0 x

/-- The `BaseIO` spelling a waker needs: enqueuing is the one thing a continuation registered on a stock
`Task` does, and a waker cannot call `IO`. -/
def Executor.submitBase (e : Executor α cap) (x : α) : BaseIO Unit := e.submitLocalRaw 0 x

/-- Submit into worker `i`'s queue, in `IO`. It owes no wake only when the calling thread is worker `i`'s
registered driver or stand-in; any other thread publishes worker `i`'s local-ready word and broadcasts. -/
def Executor.submitInto (e : Executor α cap) (i : Nat) (x : α) : IO Unit := do e.submitLocalRaw i x

/-- **Spawn on worker `0`**: the item takes the slot. The push owes no wake only when the calling thread is
worker `0`'s registered driver or stand-in; any other thread publishes worker `0`'s local-ready word and
broadcasts, waking a parked driver. -/
def Executor.spawn (e : Executor α cap) (x : α) : IO Unit := do e.spawnLocalRaw 0 x

/-- The `BaseIO` spelling of the local spawn. -/
def Executor.spawnBase (e : Executor α cap) (x : α) : BaseIO Unit := e.spawnLocalRaw 0 x

/-- Spawn on worker `i`, in `IO`. It owes no wake only when the calling thread is worker `i`'s registered
driver or stand-in; any other thread publishes worker `i`'s local-ready word and broadcasts. -/
def Executor.spawnInto (e : Executor α cap) (i : Nat) (x : α) : IO Unit := do e.spawnLocalRaw i x

/-- **The driver's tick**: worker `0`'s allowance refreshes. -/
def Executor.tick (e : Executor α cap) : IO Unit := e.tickFor 0

/-- **A take the pinned lane served, as a record for worker `0`.** The lane already returned the item, so the
pool is read as it stands: the pinned take did not touch it, which is why a read after the pop is still the
pool after the take. `observed` is empty because no slot was consulted, and `served` names the lane. -/
private def Executor.pinnedReport (e : Executor α cap) (x : α) : IO (TakeReport α cap) := do
  let p ← (e.cell 0).inspect pure
  return { observed := none, served := .pinned, item := some x, pool := p, flushed := [] }

/-- **The driver's ordinary take, with the record**: worker `0`'s pool decision (slot, flush, ring) and then
the shared list, so a `queue`-served item is whichever of the two held it. No steal attempt: the driver's take
report covers worker `0`'s own pool and the shared list. -/
private def Executor.ordinaryReport (e : Executor α cap) : IO (TakeReport α cap) := do
  let rep ← e.takeOrdinaryReport 0
  match rep.item with
  | some _ => return rep
  | none   =>
    match ← e.popInject with
    | some x => return { rep with item := some x }
    | none   => return rep

/-- **The driver's take for worker `0`, with the decision its record reads.**

The driver's take covers the same worker-`0` sources the carrier's does, plus the shared list: the pinned lane
first while its `prefer` names it and after ordinary work otherwise, exactly as `takeFor 0` alternates them,
and only worker `0`'s lane — another worker's lane is never reachable from here. The pool's own decision
follows (slot, flush, ring) and then the shared list, so a `queue`-served item is whichever of the two held it;
a take the pinned lane served reports `.pinned` with the pool untouched. The record's `observed` comes from the
pool's decision, which is the only place the allowance is observable, and `served` names the source — that
decision, or the pinned lane. The decision carries the allowance's refresh, so this spelling and the carrier's
`takeFor` read one transaction and one bound. -/
def Executor.takeReport (e : Executor α cap) : IO (TakeReport α cap) := do
  match ← e.attemptPinned 0 with
  | .served x => return (← e.pinnedReport x)
  | .empty =>
      -- The preferred lane was inspected and empty. A foreign push that lands after this point sets the
      -- readiness word, which keeps `park` from sleeping; the next take serves it, so ordinary work is the
      -- whole take.
      return (← e.ordinaryReport)
  | .deferred =>
      let rep ← e.ordinaryReport
      match rep.item with
      | some _ =>
          -- Ordinary work was preferred and served; the lane is next (`attemptPinned` flipped `prefer`).
          return rep
      | none =>
          let pinned ← e.takePinned 0
          match pinned with
          | some _ => return { rep with item := pinned, served := .pinned }
          | none   => return rep

/-- **Take one item of work**: the decision without its report, from worker `0`'s own sources — its pinned
lane included — or the shared list. -/
@[expose] def Executor.take (e : Executor α cap) : IO (Option α) := do
  return (← e.takeReport).item

/-- Wait for work and take one, or report that the executor is stopping with nothing left. -/
private def Executor.waitThenTake (e : Executor α cap) : IO (Option α) := do
  if ← e.isStopping then return none
  else
    e.waitForWork
    e.takeFor 0

/-- **One step of the driver**: take work, or wait until there is some. `idle` is asked once, and only when
the queues are empty while the executor still runs: it returns `true` when it produced work — a driver
advancing a virtual clock, whose fired timer enqueued a resumed step — so the second take finds it.

`none` means the executor is stopping with nothing left to take, which is the condition a serving loop exits
on; a wait that wakes for no item leaves the caller free to wait again. -/
def Executor.workWith (e : Executor α cap) (idle : IO Bool) : IO (Option α) := do
  match ← e.takeFor 0 with
  | some x => return some x
  | none   =>
    if ← idle then
      match ← e.takeFor 0 with
      | some x => return some x
      | none   => e.waitThenTake
    else e.waitThenTake

/-- One step of the driver with nowhere to advance to. -/
def Executor.work (e : Executor α cap) : IO (Option α) := e.workWith (do return false)

/-- **The whole composition, read component by component**, for a client that needs more than the two counts:
each worker's pool under its own lock; each pinned lane's scalar depth and take count atomically from its native
cell without a lane lock; then the shared inject state (its items and the owner-poll sink's pending items). The
sink is one per executor, and the snapshot counts its pending items owed a firing — not its session keys or
live-session set. It is a set of readings, not one globally atomic view and not a proof of a reachable model
state. -/
def Executor.snapshot (e : Executor α cap) : IO (Snapshot α cap) := do
  let mut ps : List (Pool α cap) := []
  let mut pins : List Nat := []
  let mut pinTakes : List Nat := []
  for i in List.range e.workers.size do
    let p ← (e.cell i).inspect pure
    ps := ps ++ [p]
    -- One scalar depth and one take count per lane, read atomically and without a payload reader or owner lock.
    pins := pins ++ [(← LeanIn.Runtime.PinnedCell.depth (e.pinnedCell i)).toNat]
    pinTakes := pinTakes ++ [(← LeanIn.Runtime.PinnedCell.taken (e.pinnedCell i)).toNat]
  let (hot, cold) ← e.inject.atomicallyBoth fun hotRef coldRef => do
    let hot ← hotRef.get
    let cold ← coldRef.get
    pure (hot, cold)
  return { workers := ps, pinned := pins, pinnedTaken := pinTakes,
           inject := hot.items.toList, injectServed := hot.served,
           ownerPoll := cold.pollItems.toList.map (fun p => p.2),
           parked := hot.parked, pinnedBroadcasts := cold.pinnedBroadcasts,
           total := cold.total, stopping := hot.stopping }

/-- **What the executor currently holds and how many carriers are parked**: the composition's own two numbers,
read as a sequence of component snapshots rather than one atomic view — diagnostic readings, not a reachable
model state. "Holds" includes the owner-poll sink's pending items, because an item still owed a firing is work
the executor has not yet served; the scope is that executor's single sink, and its keyed session bookkeeping is
not counted. -/
def Executor.observe (e : Executor α cap) : IO (Nat × Nat) := do
  let s ← e.snapshot
  return (s.held, s.parked)

/-- The per-carrier accumulators, read without mutating or notifying anything. -/
def Executor.metrics (e : Executor α cap) : IO (Option (List CarrierCounters)) := do
  if e.metered then
    let cs ← e.counters.atomically do return (← get)
    return some cs
  else return none

/-- **One carrier's boundary-updated plain-executor snapshot.** All fields are approximations read at
snapshot time, not one globally atomic view: the park and unpark counts are independent relaxed atomics, the
pool depth is read under that pool's lock, and the pinned depth is an atomic scalar. Available for any
executor, plain or metered; on a plain executor it is the only per-carrier view, and on a metered executor it
leaves `Metrics.carriers` untouched. No clock is read, and there is no `fired` or `busyNanos` field. -/
structure CarrierSnapshot where
  /-- Worker index this row describes (normalized modulo the worker count). -/
  workerIndex : Nat
  /-- Recorded waits (parks) this worker entered since executor construction. -/
  parkCount   : Nat
  /-- Recorded waits this worker exited since executor construction. -/
  unparkCount : Nat
  /-- Worker's own pool in-flight items (ring + LIFO slot) at the read, under that pool's lock. -/
  queueDepth  : Nat
  /-- Worker's pinned-lane queued depth at the read (atomic scalar). -/
  pinnedDepth : Nat
deriving Repr, Inhabited

/-- **One carrier's boundary-updated snapshot**, read without mutating or notifying anything. `i` is
normalized modulo the worker count, as `Executor.cell` and `Executor.pinnedCell` normalize it. Each field is
its own read — two relaxed atomic loads, the pool `inFlight` under the existing pool lock, and the pinned
cell's atomic depth — so the record is a sequence of readings rather than one instant. It allocates only the
returned record. -/
def Executor.carrierSnapshot (e : Executor α cap) (i : Nat) : IO CarrierSnapshot := do
  let idx := i % e.workerCount
  let (parkCell, unparkCell) := e.boundaryAt idx
  let parkCount := (← LeanIn.Runtime.AtomicUInt64.loadAcquire parkCell).toNat
  let unparkCount := (← LeanIn.Runtime.AtomicUInt64.loadAcquire unparkCell).toNat
  let queueDepth ← (e.cell idx).inspect fun p => pure p.inFlight
  let pinnedDepth := (← LeanIn.Runtime.PinnedCell.depth (e.pinnedCell idx)).toNat
  return { workerIndex := idx, parkCount, unparkCount, queueDepth, pinnedDepth }

/-- **One snapshot per worker, in worker order.** Reads each worker with `Executor.carrierSnapshot` and
allocates the returned list in proportion to the carrier count; no state is mutated and no background
sampling occurs. -/
def Executor.carrierSnapshots (e : Executor α cap) : IO (List CarrierSnapshot) := do
  (List.range e.workerCount).mapM (fun i => e.carrierSnapshot i)

end LeanIn.Sched

end
