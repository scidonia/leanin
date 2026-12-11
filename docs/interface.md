# The interface

Fixed before either implementation (D5). Two realisations of the same spec: a **pure model** that is
provable by ordinary sequential reasoning, and a **concurrent implementation** over the primitives in
[`primitive-theory.md`](primitive-theory.md). The obligation between them is refinement.

The interface exists to be *small*. Everything provable should be provable about the model.

______________________________________________________________________

## 1. Shape

```
Queue α     push / pop / steal            -- work
Scheduler   spawn / wake / inject / park / shutdown / blockOn
Task α      await                         -- plus MonadAsync / MonadAwait instances
```

`spawn` and `await` are the user surface; `push`/`pop`/`steal`/`park`/`wake` are mechanism. Five
mechanism operations plus the protocol, and nothing else — anything that cannot be expressed here is
out of scope, not a missing feature.

______________________________________________________________________

## 2. Queue

### The abstract model

```lean
abbrev Queue (α) := List α        -- oldest at the head
```

Pure, obviously correct, and the thing all properties are stated against:

| Operation | Model | Order |
|---|---|---|
| `push q x` | `q ++ [x]` | appends at the back |
| `pop q` | `(q.head?, q.tail)` | owner takes from the **front** |
| `steal self victim` | moves `victim.head?` to the back of `self` | thief takes from the **front** |

### The order is FIFO, and that is deliberate

This is worth stating explicitly because the folklore is wrong. Tokio's local run queue is **not** a
LIFO work-stealing deque: the owner `push_back`s and `pop`s from the front — FIFO — and a thief takes
a batch from the *same* end (`queue.rs:188`, `:361`, `:472`). The locality that a LIFO deque would
give is recovered instead by a **separate one-slot LIFO buffer**, drained between run-queue pops,
capped at `MAX_LIFO_POLLS_PER_TICK = 3` (`worker.rs:265`, `:713`) so that a two-task ping-pong
("A notifies B, B notifies A") cannot starve the queue.

So the implementation-side structure is:

```
WorkerQueue α  =  { ring : BoundedRing α   -- FIFO, capacity 256, overflow to inject
                  , lifo : Option α        -- owner-local, unsynchronised, checked first
                  , lifoPolls : Nat        -- reset by any decision that was not a slot serve,
                                           --   capped at the slot's consecutive polls
                  }
```

`lifo` is owner-local in Tokio and stays owner-local here: it is inside the worker's own critical
section, never stolen, and is moved back into the ring before a worker gives up its core
(`worker.rs:479–481`).

FIFO here is the run queue's *queue order* — the position an item holds in the ring — and not a promise
about dispatch, execution, or a `Channel`'s buffered delivery; §5's no-guarantee bullet governs those. The
public `Channel` API in particular promises no FIFO or arrival order ([`channels.md`](channels.md)).

### Bounded, with overflow

Capacity 256; when full the owner moves **half** the ring to the inject queue, and when a steal is in
flight it pushes only the new item there (`queue.rs:188–260`). Boundedness is the point: a fixed
array has no reclamation problem, which is the entire reason Tokio abandoned Chase–Lev
(`queue.rs:63`, and the blog's account).

### Invariants the model must state

**Realised** as `LeanIn.Model.Pool` (`LeanIn/Model/Pool.lean`): the worker shape sketched above, as
Lean. Invariants 1 and 5 are proved there — `Pool.Consistent` for no-lost-work, `submit_bounded` for
capacity, and `take_returns_if_present` for the LIFO allowance not stranding work. Invariants 2–4
(well-defined reads, uniqueness, existence) are stated over the pool as a whole and still to do.

⚠️ **`ring` here is the specification, not the container** (D12). It is the ghost view; a `Ring`
container — a fixed-size **`Array`** of slots plus a head index and a live count — refines it, with
`Ring.toList` as the view and `Ring.WF` (including density: the live range has no holes) as the
invariant. `Array`, not `List`, because `Array.set` updates in place while `List.set` copies; the
`List` lives only in the ghost view. Lean's own `Std.DHashMap` does exactly this: Array
implementation, `List` model, laws in a separate file.

Taken from the deque literature (Lê et al.'s four properties) and from Tokio's own assertion that a
queue is empty when dropped (`queue.rs:571`):

1. **No lost work.** Dropping a non-empty queue is an error, not a silent discard.
1. **Well-defined reads.** Only pushed elements are returned.
1. **Uniqueness.** An element is returned at most once, across `pop` and every `steal`.
1. **Existence.** With finitely many pushes, if takers keep attempting, every element is returned
   exactly once.
1. **Bounded capacity.** The ring never exceeds 256 and overflow routes to inject, never to `none`.

**Batch size is one here, and this is the one place we invert Tokio deliberately.** Batching amortises
a CAS and never blocks the victim; under a lock it lengthens the critical section *and* blocks the
victim (D4). Take one element.

______________________________________________________________________

## 3. Scheduler

```lean
structure Multi (α : Type) (cap : Nat) where
  workers  : List (Pool α cap)   -- one per carrier; the inject is not a pool field
  inject   : Inject α            -- the shared list: external wakes and every worker's overflow
  parked   : List Bool           -- one per carrier, the parked set a wake is about
  stopping : Bool
```

A worker's queue is its own (`ring`, LIFO slot, allowance, counters) and the inject is shared, so `Pool` has
no `inject` field: the placement rule *returns* what overflows and the layer that owns the shared lock
appends it. The shared list, the parked set and the stopping flag are one cell in the implementation, which
is what makes a push that must unpark and a park that must re-check the inject the same critical section.

Protocol, stated as the obligations it must meet rather than the calls it makes:

| Operation | Obligation |
|---|---|
| `pushLocal i x` | worker `i` is not parked; the item joins `i`'s own queue (slot, ring, or overflow to the inject) |
| `pushShared x` | the inject gains one **and** one parked worker is unparked, in one step; every off-owner push with no recorded-owner route takes this route, and a delivery with one — the `Channel` waiter route, `Pinned.awaitShared`, an admitted `Pinned.await`'s deferred continuation, and a `Pinned.sleep` timer fire, stated below and in §4 — takes that route instead |
| `Channel.close` | a step-less `IO` wake: a parked sender or receiver that a runtime step registered is woken on its recorded owner's foreign-safe wake route, and one that recorded no owner through that waiter's captured **shared** route (`pushShared`); the wake transfers nothing |
| `flushLocal i` | worker `i` is not parked; the spent allowance's slot item moves into the inject — a re-queue, so `held`, `pushed` and `taken` do not move |
| `stealInto i j` | `i ≠ j` and `j`'s ring holds something; the thief takes **one** element, so `held` −1 and `taken` +1 |
| `takeLocal i` | slot while the allowance lasts, else the ring; the inject fallback belongs to the inject-owning layer |
| `takeShared` | the inject holds something; it holds one fewer |
| `park i` | only from `i`'s own empty queue, an empty pinned lane *and* an empty inject, with `stopping` false and `i` not already parked |
| `stop` | set `stopping`, notify all, drain |

**The chain rule, and who may take the local route.** `pushLocal`'s premise is met by the implementation
because a route is never captured at a computation's creation site: it is read when a worker fires the step
that re-enqueues. A step's own re-enqueue takes **the route of the worker that fires it**, so *a chain stays on
the core its parent ran on* — the parent *ran* there, which is what makes the rule true at P carriers: a step
re-scheduled by a worker follows that worker, not the site that created the computation. Every resume that is
not a step's own — a leaf completion, a blocking completion, a clock's fire, or a resolution made by a thread
that owns no queue — takes `pushShared` instead, which is why those sites need no repair on the local route and
why no thread other than a worker's own step writes that worker's queue. Four deliveries are the owner-route
exceptions to that second half, each stated with its operation: a `Channel` waiter registered by a runtime step
wakes on its recorded owner's foreign-safe lane route; `Pinned.awaitShared` hands its continuation to the
connection owner's pinned lane; an admitted `Pinned.await` hands a pending child's deferred continuation to that
captured owner route, after its admission guard has matched the child's executor token and the connection and
child owner worker; and a `Pinned.sleep` timer fire is delivered on that owner's lane too: the fire
runs on whichever thread drives the clock's timer rather than on the owner's carrier, so a winning settlement
goes through the foreign-safe pinned push — which sets that worker's readiness bit and, with a carrier parked,
broadcasts — and the fire then ends every carrier loop's native park (`Io.wakeCarrierLoops`) so a carrier
waiting in its loop's poll re-checks the lane. A resume whose source records no owner takes `pushShared`, which
remains the global route for every such delivery.

Three obligations, each traceable to an axiom, and each re-discharged over this shape:

- **No lost wakeup** — forced by A5 (notifications are not queued): a worker must not be able to
  observe "no work" and park between another thread's push and its notify. In the implementation the
  parked count, the inject's contents and the stopping flag are one cell under one lock, and every push
  that can wake anyone tests the count and notifies *inside* that section while a park re-checks the
  inject there too. The model states it as `Live` riding on **two** invariants — `ZeroParked` (a parked
  worker holds nothing of its own) and `InjectWatched` (a non-empty inject implies some worker is not
  parked), the second because a flush and a local overflow write the inject without unparking anyone.
- **No lost work at shutdown** — forced by invariant 1 above. `stop` drains the inject and every ring
  before returning; `stealInto` moves an item without losing it from the count.
- **Bounded work per tick** — the coop budget, so one task cannot monopolise a worker. Not a
  correctness property; it is a *policy* with a stated bound, and the LIFO cap is the same kind of
  thing. The allowance is per worker and bounds *consecutive* slot polls: after `lifoCap` slot serves
  the next decision clears the slot for the shared inject and takes from the ring, and any decision
  that was not a slot serve refreshes the allowance — so a chain that keeps the slot occupied cannot
  keep the ring from being served, and a chain that yields is not demoted.

Two details that are policy, not mechanism, and are separately testable: the LIFO cap of 3, and the
inject check interval.

______________________________________________________________________

## 4. Task layer

Ours (D3), because `Std.Async` cannot be reused — it is `BaseIO (MaybeTask α)` and every operation
delegates to `Task` (`Basic.lean:327,389,432,456,463,474`).

```lean
structure Task (α : Type) where       -- a handle: its join cell and its cancellation token
structure Async (α : Type) where ...  -- a scheduleable computation, given its own token and its scheduling function
```

**The route rule, and the surface it is stated on.** A computation's re-enqueue route is never captured at its
creation site: it is read when a worker fires the step that re-enqueues. `Ctx` therefore carries the firing
worker's own route *and* the runtime's route **table**, and a continuation another worker resolves is delivered
as an item whose action re-binds the waiting computation's context at the index it is fired with. The published
signatures that state this are the task layer's and the runtime's:

```lean
structure Ctx where                   -- a step's token, the firing worker's local route (`resume`), the runtime's
  ...                                  -- route table (`routeAt`), the shared route (`resumeShared`), the
                                       -- owner-wake table (`ownerWake`), the executor's identity (`executorToken`),
                                       -- its `local`
structure Async (α : Type) where
  step : (α → Ctx → IO Unit) → Ctx → IO Unit   -- the continuation takes the context it will run under

def Ctx.at (cancel : Cancel) (table : Nat → Item → BaseIO Unit) (shared : Item → BaseIO Unit) (ownerWake : Nat → Item → BaseIO Unit)
    (executorToken : OwnerToken) (l : Local) (i : Nat) : Ctx   -- the context for a step fired by worker `i`
def Ctx.rebind (c : Ctx) (i : Nat) : Ctx               -- the same context, route read for worker `i`
def Item.ofDeferred (c : Ctx) (act : Ctx → IO Unit) : Item   -- a continuation delivered to whichever worker fires it
def Async.push : Async (Item → BaseIO Unit)            -- the local route of the step being run

def Join.onReady (j : Join α) (ctx : Ctx) (k : α → Ctx → IO Unit) : IO Unit
def Join.resolve (j : Join α) (push : Item → BaseIO Unit) (v : α) : IO Unit
def Join.resolveFirst (j : Join α) (push : Item → BaseIO Unit) (v : α) : IO Unit
def Join.resolved (v : α) : IO (Join α)                -- a cell that already holds its value: no delivery, no route
def Task.cancel (t : Task α) (push : Item → BaseIO Unit) (v : α) : IO Unit
def Runtime.cancel (hooks : Hooks) (t : Task.Task α) (push : Task.Item → BaseIO Unit) (v : α) : IO Unit
def Runtime.sharedPush (e : Executor cap) : Task.Item → BaseIO Unit   -- the shared route as a push
```

**The executor's identity is stated as a value.** `Ctx` carries `executorToken : Option Executor.OwnerToken`:
the opaque identity of the executor that fires the step, minted once by `Executor.new`, kept unchanged by
`Ctx.rebind` while the worker index moves, and explicitly `none` on `Ctx.unbound` and other contexts built
outside the runtime. The field is required — no default — so every construction site states whether it has an identity.
The `PinnedClient` owner check compares the token *and* the worker index (through
`Executor.OwnerToken.same`), because worker `0` of one executor is not worker `0` of another — the pair PC3X
drives from two live executors; the token has no public constructor or numeric projection, and a caller cannot
derive one from a worker index.

Each operation that *delivers* a waiter takes the route it delivers on — `Async.push`, read in the step that
makes the call — and each registration carries the context of the computation that registers. That is the rule
in two halves: a step's own re-enqueue takes the route of the worker firing it (§3), and every resume that is
not a step's own takes the shared route. That rule has four recorded-owner exceptions, each stated with its
operation: a `Channel` waiter registered by a runtime step is woken on its recorded owner's foreign-safe lane;
`Pinned.awaitShared` delivers its continuation on the connection owner's pinned lane; a direct `Pinned.await`
admits only a step that is on the child's executor and is both the connection and child owner worker — a
same-number caller from another executor is refused through the pinned error channel — and, once admitted,
delivers a pending child's deferred continuation on that captured owner route; and a winning `Pinned.sleep`
timer fire is delivered on that lane as well, followed by the carrier-loop wake §3 describes; none of them
narrows `pushShared` for a resume that records no owner. `Join.onReady`'s "already resolved" case still runs the continuation
inline, under its own context, because that is the same worker's step.

with instances so that generic code works over either implementation:

```lean
instance : MonadAsync Task Async
instance : MonadAwait Task Async
```

**Cancellation is part of the layer.** A handle carries a token, and cancelling it sets that token and claims
settlement first-wins. The winning claim runs the pre-settlement withdrawal phase and the counted cleanup batch.
`Pinned.finally` finalizers start exactly once on their recorded owner route under a fresh cleanup token. The
public `Async.finally (body : Async α) (fin : Async Unit) : Async α` registers against the current task's
cancellation in its first step, before `body` begins; a cancellation before that step is outside its guarantee.
On ordinary completion it awaits `fin` before returning the body value. Cleanup uses the captured shared route
and may run off the registering carrier. No later body step runs — the gate is `Item.fire`, enforced where a step
is run rather than polled by the computation, because a leaf cannot be cancelled (the runtime runs a
`bindTask`-created task even when its last reference is dropped) and a computation that never checks must stop
anyway — but cleanup is not a body step and the cancelled body's token does not skip it. The handle's awaiter
observes the typed cancellation exactly once, after every counted cleanup slot is accounted and the terminal
publication's settlement observers have run; the cell is settled by that publication's one first-wins write. A
completion that wins first keeps its value; a later cancellation opens no batch and replaces nothing. A cleanup
failure is published on the separate `Task.awaitCleanup`/`PinnedTask.awaitCleanup` channel and never replaces
the cancellation error. Resumed failures from `Async.finally` are reported for normal `Task.Async.await` and
sync-channel wakes that preserve the cleanup token; a finalizer that resumes through `Task.awaitCleanup` and then
throws is outside that guarantee. Registration entries carry the token of the computation that left them, so a
cancellation retires its own work's entries rather than only stopping new steps from being scheduled.

**A cancellation does not reach a child.** Each spawned computation has its own token, and an item a child schedules
carries the child's token, so cancelling a parent leaves it running — `abort` rather than structured cancellation. A
computation that wants its children to stop with it has to cancel them.

`concurrently` and `background` are then written **once, generically**, against
`MonadAsync`/`MonadAwait` — which is the point of the classes existing, and they are the two combinators this
pair of classes can in fact express. `Async` here is **continuation-based** (`await` registers a continuation
and yields; it never blocks a thread), which is what makes a single-carrier executor possible at all.

**`select` is the operation, and it is the first-ready one.** `LeanIn/Task/Basic.lean` gives the layer
`select (h : Task α) (hs : List (Task α)) : Async (Nat × α)` — homogeneous, and non-empty: `h` is the head, so
index `0` names it and index `i+1` names `hs[i]`, and a zero-handle `select` is unrepresentable rather than a
meaningless `none`. It returns the winner's index *into the list as given* and its value, and it **detects
readiness, not order**: one shared `Join (Nat × α)` is registered on every handle through `Join.onReady`, each
continuation carrying its index, and the winner is the first `Join.resolveFirst` — so a handle that became ready
earlier but was reached later in the list still wins. Among handles already resolved when `select` is reached the
earliest in list order wins; among handles resolved while it waits, the first resolution wins. It **cancels
nothing**: a `Task` is a value whose cell is the value's home, so a handle passed to `select` is still awaitable
elsewhere, and a caller that wants the rest can keep them. `join (hs : List (Task α)) : Async (List α)` is the
all-of companion (`hs.mapM Async.await`, `join [] = pure []`); the pair case stays `concurrently`.

**`race` cancels its losers, and it is a runtime combinator.** `Runtime.race (hooks : Hooks) (v : α) (h : Task α)
(hs : List (Task α)) : Task.Async (Nat × α)` is `select` followed by `cancel hooks t v` for every non-winner. It
lives in the runtime because cancelling needs `Hooks` to retire a loser's leaf registrations and the task layer
has none. Of a cancelled loser a caller observes exactly W5's laws: its cell settles with `v` exactly once after
its counted cleanup completes, no step of its body runs afterwards, and its registrations are retired; `race`
itself returns the winner without waiting for the loser's cleanup (CF5). A loser that finished *before*
the race returned keeps its own value, because a cancellation never replaces a value that exists. There is no
second abandonment mechanism — `race` is `select` composed with the existing `Runtime.cancel`.

**A priority argument on the runtime's outside spawn, and it promises nothing.** `Runtime.spawn (e : Executor cap)
(prio : Priority) (a : Task.Async α) : IO (Task.Task α)` takes `Priority.high`/`Priority.normal`, which select a
*placement lane*: `.high` places the task's first step in the owner-local one-slot LIFO buffer
(`Executor.spawnBase` → `Pool.spawn`), `.normal` appends it to the FIFO ring (`Executor.submitBase` →
`Pool.submit`). The slot is served before the ring while the tick's allowance lasts, so a `.high` spawn issued
after a `.normal` one is served first — but the argument is a placement request and nothing more; §5's
no-fairness-or-priority bullet governs it, and "high" promises only that the task is placed where the queue
serves sooner, never that it runs sooner. The register is unchanged: `select`/`join` use `Join`'s existing
operations and `ctx.resume`, `race` reuses `Runtime.cancel`, and `spawn`'s two destinations already exist — no
new primitive, no new extern, no new direct promise call (D17).

**The leaf operations the runtime depends on are ours.** `LeanIn.Runtime.Io` is a libuv loop of our own: it
parks each operation on one of our `Join` cells and resolves it through the runtime's inject, so no promise
bridge stands between a completion and the carrier. TCP sockets and DNS use it directly, and the current client
is `LeanIn.Net.Tcp`; `Clock.live` schedules timers with `Io.liveSchedule`, and `Runtime.awaitSignal` watches
signals with `Io.signalWatch` and resolves with `Except IO.Error Int`: `.ok signum` when the watcher fires, an
accepted `uv_signal_init`/`uv_signal_start` failure as `.error` carrying the failing operation and its signed
libuv status, and `.ok 0` when teardown settles a waiter still armed at stop. Our task bodies are never `Task`s.

**An outgoing connection can be pinned to the carrier that opened it.** `LeanIn.Net.Tcp.PinnedClient` is an
opaque handle over one runtime connection, and `PinnedClient.connect` — an additive entry beside `Tcp.connect`,
`Tcp.connectAddr` and `Tcp.connectHost` — is its only producer: the connect registers its waiter on the calling
step's owner route, names that worker's native loop in the submission, and publishes the connection's delivery
route before it returns; a step that records no owner is refused rather than falling back to shared delivery.
Every later operation — `recv`, `send`, `sendAll`, `close`, and the `Transport` dictionary over them — must come
from that owner: a foreign step, the same worker index of another executor, and an unbound step are refused as
`LeanIn.Net.Error.io` before any socket work. The handle admits one read and one write together, refuses a
second operation in an occupied direction as `.busy`, and elects one close whose concurrent callers share its
result and whose in-flight window refuses a new receive or send as `.busy`; a new receive or send on a released
handle is refused as `.closed`, and a repeated close on it is a no-op; a failed close leaves the handle
unreleased, so a later call leads a fresh attempt. Its `Transport` read races only the slot's non-consuming
readiness wait against the caller's stop or deadline — a stop reports outer `none`, and a deadline
`.error .deadline`; neither consumes or cancels the native read, and its completed outcome stays buffered for the
next receive only while the slot stays open until that publication — a close that arrives first refuses the
publication, and the next receive then reports `.closed`. TLS is not built into `PinnedClient`: a downstream
TLS layer composes over the `Transport` dictionary the handle returns, and certificate policy belongs with that
layer. A shared client and per-write cancellation are not part of this surface. *It is built in
[`LeanIn/Net/Tcp.lean`](../LeanIn/Net/Tcp.lean), and
[`tests/pinned-client-contract.md`](../tests/pinned-client-contract.md) drives the scenarios at the public
boundary.*

**The `Std.Async` bridge remains for stock computations and promises.** `Runtime/Leaf.lean` is the whole of it:
`awaitAsync`/`awaitAsyncE` run a `Std.Async` computation and attach a continuation that pushes into `inject` and
notifies — Tokio's `wake()` → `inject.push` + `unpark` (`scheduler/current_thread/mod.rs:734`) —
`awaitPromise`/`awaitPromiseE` do the same for an `IO.Promise`, and `awaitTask`/`awaitTaskE` for a stock `Task`.
Its current `Std.Async`-leaf user is the throwaway `runtimeSleep` diagnostic
(`lake exe controls --runtime-sleep`, in `LeanIn/Test/Control.lean`), not a public scenario; the scenario
controls reach the bridge only to await the stock promises and tasks that stage their own work.

**Compiled machines also have a runtime-neutral `Std.Async` backend.** `LeanIn.Async.MachineEntry` and
`LeanIn.Async.Machine.awaitOp` use `Op.Interface`, `Completion` and `Awaitable` without LeanIn runtime types.
`LeanIn.Async.StdAsync` defines the `Std.Async` `Ops` interface and `drive`; its
`Awaitable Unit (Std.Async.Async α) (Except IO.Error α)` instance delivers the error-or-value result to the
machine continuation. A downstream consumer can import only `LeanIn.Async.StdAsync` to name `MachineEntry`
and `drive`; this driver path imports no `LeanIn.Runtime`, `LeanIn.Task` or scheduler. The existing
`LeanIn.Async` declaration/compiler module retains its LeanIn runtime imports, and `LeanIn.Async.awaitOp`
remains the `Task.Async` adapter — this adds a driver for the neutral representation, not a compiler split.
STD1 drives one generated `async def` through `Machine.awaitOp` and `Op.read` with this backend. *The public
path is implemented in `LeanIn/Async/Machine.lean` and `LeanIn/Async/StdAsync.lean`, and exercised by
`tests/std-async-contract.md`.*

**Blocking work gets off the carrier through a pool.** `Runtime.spawnBlocking (p : BlockingPool) (hooks : Hooks) (act : IO α) : Task.Async α`
submits `act` to a `BlockingPool` — a bounded set of worker threads off the executor's queue, with its own
queue and its own shutdown — and returns the ordinary `Task.Task α` this layer gives a spawned computation, so
`await`, `Runtime.cancel` and `concurrently` work on a blocking job with no new handle type. Its step registers
the job's liveness witness in `Hooks`, so `Runtime.pending` counts a blocking job exactly as it counts a leaf
registration; the completion is delivered as an item on the carrier through `ctx.resume`, and `Item.fire` skips
it when the submitting computation was cancelled. `spawnBlockingE` is the failure-carrying sibling
(`Task.EAsync IO.Error`), in `Runtime/Leaf.lean`'s `awaitTask`/`awaitTaskE` shape. The pool's threads come from
`Task.Priority.dedicated` (D13), so the layer gains a route rather than a primitive. *This is D13's design, and
it is built: `Runtime/Blocking.lean`, and SC12 drives it at the public executable.*

**Synchronisation is ours, and it guards no value.** `LeanIn/Task/Sync.lean` gives the task layer an async
mutex, an async semaphore and a bounded channel. `Mutex.lock`/`unlock` and `Semaphore.acquire`/`release` park
the *computation*, not the carrier, and `Channel.send`/`recv` are the same: an awaiting operation is a
`Task.Async`, and one that cannot park (`Mutex.tryLock`, `Semaphore.tryAcquire`, `Channel.trySend`,
`Channel.tryRecv`) is an `IO` — the same split as `Join.resolve` against `Async.await`. The operations that
*deliver* a waiter take the delivering step's route: `Semaphore.release (s) (push)`, `Mutex.unlock (m) (push)`,
and the `push` argument of `Channel.trySend (c) (v) (push)` and `Channel.tryRecv (c) (push)`, where `push` is
`Async.push` read **in the step that makes the call** — a release hands its wake to the waiters it took, and the
item it enqueues belongs on the delivering worker's own queue, so for those waiters the route is the call's
rather than the waiter's and a route fetched across an await would be the wrong worker's. A `Channel` waiter is
the exception: it records its owner when it registers, so `send`, `recv`, `trySend`, `tryRecv` and `close` wake
such a waiter on its recorded owner's foreign-safe lane, and `push` is only the fallback for a waiter that
registered under a context recording no owner. None of them guards a
value or promises an order. The mutex is one permit and no guard (Lean has no drop hook that could release, so
`unlock` is explicit), it is not reentrant and carries no owner check, and the order in which waiters are
admitted is unspecified — §5's "no fairness or priority guarantee" governs here too. The buffered delivery
order is likewise unpromised: `Channel` makes no FIFO or arrival-order claim, so a downstream protocol that
needs order must establish it itself (D14, [`scidonia/leanin#116`](https://github.com/scidonia/leanin/issues/116);
§5). `Channel.new` refuses a capacity of zero rather than handing back a channel that can serve no sender.

`Channel α` is a public opaque type behind a private opaque spec: callers cannot name `ChanState`, read
`state`/`cap`, construct a channel, or pattern-match one. The seven operations and their result constructors are
the public surface. The former single-carrier warning is gone, and the critical section reads the cancellation
flag under that flag's own lock (M0a, OC1).

The mechanism is the task layer's own, on `Join` and `ctx.resume` — **not** an adapter over `Std.Sync`, and the
reason is the cancellation law stated above. An adapter hands a waiter what it asked for *irrevocably*:
`Std.Sync.Semaphore.release` resolves the waiter's promise (`Std/Sync/Semaphore.lean:76-87`) and
`Std.Sync.Channel.recv` dequeues the message into the task it returns (`Std/Sync/Channel.lean:542-546`). Our gate
is `Item.fire`, which skips a cancelled computation's step — but nothing can un-resolve a promise or re-enqueue a
dequeued message, so a waiter the runtime skips has already consumed the permit or the message. The law forbids
exactly that: a cancelled waiter is granted nothing and consumes nothing. Our mechanism satisfies it because a
wake is only a hint — the waiter acquires in its own step, and a skipped wake transfers nothing. *This is D14's
design, and it is built: `LeanIn/Task/Sync.lean`, and SC13 drives it at the public executable.*

**The service shell has an affine route and a legacy shared route.** The dispatcher starts one handler machine
per accepted request with `Async.spawn`, which enqueues its first step through the receiving step's local route:
the entry first takes that carrier's LIFO slot. A later spawn may displace a slot occupant into the ring, where a
thief may steal it. If a slot remains occupied when its LIFO allowance expires, the executor flushes it to shared
inject, where another carrier's ordinary take may consume it. Initial placement is best effort—not a worker chosen
per request—and `Async.Service` promises no round-robin, no fairness, no N-on-N distribution (one entry per carrier)
or per-subscription order. `Handler.machine`/`Service.new` are the legacy shared-resume path: a continuation
resumes on whichever carrier completes the pending computation. `Handler.machineLocal`/`Service.newLocal` are the
affine path: the shell mints an opaque `LeanIn.Async.Service.Local` capability from the entry's first firing step,
and the handler resumes through `Local.onOwner`, so its continuations return to that carrier — the one that
actually fired the entry, not a selected worker. A `LocalHandler` is not a `Handler`, and `LocalService` is a
separate opaque type sharing the ordinary lifecycle; only the local route is affine. SA1 checks it with the
ordinary service and a deliberate foreign delivery as same-run controls. `Handler.io` runs its action inside the
entry's first step, so it blocks the carrier that fires it until it returns; on the dispatcher's carrier the
dispatch loop takes no further handoff until then, so admission backs up behind the dispatch capacity. It is not
interrupted by cancellation: a successful `Entry.cancel` settles the entry's unit immediately, so drain may return
while the synchronous action continues. `Entry.cancel` is the service shell's stop-handle settlement — it
settles the entry and cancels its stop handle — and not the counted-cleanup contract §4 states for a
computation (D29).

**A task-local context is carried, not threaded.** `LeanIn/Task/Basic.lean` gives the layer a
`LeanIn.Task.Local` record — a `requestId`, a `deadline` and a tracing `trace` — carried as a field of `Ctx`
(`Ctx.local`), with two operations: `Async.local`, a field read of the immutable `Ctx` a step already holds, and
`Async.withLocal`, which runs a computation under a value. An `Async.spawn` inside a `withLocal` builds the
child's `Ctx` from the parent's, so the child inherits the innermost enclosing value at its spawn site, and no
signature between a reader and its caller gains a parameter. The record is typed rather than a name-keyed
store: a reader and a writer agree by type rather than by convention, and the child takes one immutable copy at
its spawn site rather than a map behind a second lock. Nothing in the runtime reads these fields — the runtime
schedules, and a caller's log line or deadline check reads them. *This is D16's design, and it is built:
`LeanIn/Task/Basic.lean`, and SC15-O1 drives it at the public executable.* SC15-O1 is the one-carrier control:
a spawned child inherits the innermost enclosing value at its spawn site, and an unrelated computation does not.
The cross-carrier half is the stated P-carrier law (D16/D19): the runtime supports P carriers, so the
inheritance relation is stated at that generality rather than deferred to W8.

**A `JoinSet`-shaped set of handles is the task layer's own, and drains by awaiting.** `LeanIn/Task/Registry.lean`
is one `Std.Mutex` over a membership `List`, with `new`, `add`, `spawn`, `size`, `joinAll` and `drain`. Every
operation is a critical section over pure list code; the awaits happen *outside* the lock, on a snapshot the lock
has released, because running a continuation inside would enqueue — which takes the executor's lock — while
holding this one. The registry is **unbounded**: it holds handles, it does not meter admissions. The connection
limit stays the proved semaphore in `Runtime.serveBounded` (D15), so a second bound inside the registry would be
a second place the limit lives and would make `add` a parking operation, wrong for a drain path. `drain` takes
the whole membership in one critical section, clears the registry, and awaits each taken handle outside it; that
await is what makes its return mean the handlers finished. The registry holds handles, not **ownership**: dropping
it aborts nothing — Lean has no drop hook that could (W5) — and a handle it took is still awaitable by anyone else
holding it. `drain` awaits rather than cancels: cancelling what outlives a deadline is `Runtime.cancel`, issued by
whoever holds the clock. *This is D16's design, and it is built: `LeanIn/Task/Registry.lean`, its `joinAll`/`drain`
`drain` in `Net.lean`'s serving loops, and SC15 drives it at the public executable.*

**A handle is the off-carrier entry point, and its executor is not sealed.** `Runtime.handle (e : Sched.Executor α cap) : Handle α cap`
builds a handle and gives a thread that is not a carrier the runtime helpers it is meant to use:
`Handle.spawn (h) (prio) (a) : IO (Task.Task α)`, which builds the child's item — `Join.new`, `Cancel.new`,
`Task.Item.ofIndexed` over the fired action — and puts it on the shared list through `Runtime.sharedPush`: its
inner `Executor.pushInject` → `pushInjectRaw` → `pushItems` appends to the shared list and notifies one parked
carrier inside the shared cell's own section, and the route then ends the I/O loop's park (`npUvWheelWake`) and
every carrier loop's poll (`Io.wakeCarrierLoops`); whichever carrier fires it supplies the routes, and `prio` is
**ignored** on this route — the body binds it and never reads it, so a handle's spawn is placed like any other
shared push; `Handle.submit (h : Handle Task.Item cap) (stop : Task.Task Unit)
(a : Task.EAsync IO.Error α) : IO (Except IO.Error α)`, which routes a result-bearing computation the same
way and blocks the calling thread until the child cell settles; `Handle.stop (h) : IO Unit`, which is
`Executor.stop`; `Handle.metrics (h) : IO Metrics`; and
`Handle.workerCount (h) : Nat`. That list is the intended surface, not a type-enforced capability boundary:
`e` is a **public field**, the structure command generates a public `casesOn`, and `Runtime.handle` is a
public constructor route, so a caller can project the executor out and call any executor operation through it.
The private constructor withholds only an anonymous `⟨e⟩` outside the module. The off-carrier soundness
argument is therefore scoped to the audited helpers: every shared cell they reach is read and written inside
that cell's own lock — the executor's `state`, its `cv` only inside a `state` section, `Cancel`'s counter,
`Join`'s own lock, and the counters — so their critical sections are serializable against a carrier's. The
only invariants with a proved transfer are the pure `Sched.Scheduler`'s `WF`/`Live`, carried to `Model.Sched`
by `toModel_WF`/`toModel_Live` (`LeanIn/Sched/Scheduler.lean:111-118`); that they hold of the executor's state
across a foreign-thread spawn is part of the argued composition, not a theorem — no theorem states that the
executor's pools, inject and park flags compose into a reachable `Model.Multi` state, and `Snapshot.toModel` is
a diagnostic reading (`LeanIn/Sched/Executor.lean:258-272`). That composition is D30's explicit assumption,
not a proved refinement.
`Executor.pushItems`' `cv.notifyOne` is issued inside the shared cell's own section that appends the work,
which is the same lock the parking predicate is re-checked under, so a spawn from a parked-against thread
cannot be lost (P6 for this producer); the shared route's `npUvWheelWake` and `Io.wakeCarrierLoops` then end
the native-loop park the notification does not reach, so the item is not left behind a parked driver or carrier
loop. This is an argument, not a theorem — it needs the
serializability lemma [`primitive-theory.md`](primitive-theory.md) §4 states as unproved — and it says nothing
about executor operations a caller reaches directly through the public field. It is **not** a `Send` marker: it
fixes one object by audit and checks nothing a caller shares with a thread. The audit's one finding is a real
defect: `Cancel.new`'s id allocator read and wrote an `IO.Ref` under no lock, and a handle's spawn allocates a
token off the carrier, so the allocator now does its read-modify-write in one `Std.Mutex` critical section — a
correction of D8's rule, not a new primitive.

`submit` takes one `Task.Task Unit` per submission as its stop input. The caller settles that task through the
task protocol — `Task.Task.cancel stop (Runtime.sharedPush h.e) ()`, or `Runtime.cancel` where the runtime's
cancellation phase belongs; a bare `Task.Cancel.set` only marks the token and wakes nothing. The call returns
only after the child cell actually settles, even when the cancellation call returns or throws before it: a clean
call reports the settled value, and a throwing call reports that failure after settlement in place of the value.
A cancellation protocol that never reaches terminal settlement leaves `submit` waiting. *This is D18's design,
and it is built: `LeanIn/Runtime/Basic.lean`; SC17-O1 drives the handle at the public executable, and OS1 drives
`submit`.*

**The counters report executor snapshot readings; model alignment is not proved.**
`Metrics` is `ready : Nat`, `parked : Nat` and `carriers : Option (List CarrierCounters)`, where
`CarrierCounters` is `fired` and `busyNanos` per carrier. `ready` is `Snapshot.held`, summing each worker's
pool and pinned lane plus the shared inject (`LeanIn/Sched/Executor.lean:246-248`); these are the same work
categories counted by `Model.Multi.held` (`LeanIn/Model/Multi.lean:288-290`). `parked` is the snapshot's
parked-waiter count (`LeanIn/Sched/Executor.lean:235-237`). `Executor.snapshot` reads each worker pool and lane
and then the shared inject under their respective locks (`LeanIn/Sched/Executor.lean:1019-1033`);
`Executor.observe` returns `(s.held, s.parked)` from that snapshot without mutating it
(`LeanIn/Sched/Executor.lean:1035-1039`). These component reads are not a globally atomic snapshot. Equality
with a reachable `Model.Multi` state is unproved under D30's #114 pool→executor assumption, not a LeanIn
guarantee; `Snapshot.toModel` is diagnostic, not a claimed reachable state
(`LeanIn/Sched/Executor.lean:255-272`). `carriers`
is `some` only for an executor built metered (`Executor.newMetered`), and metering is opt-in so the default item
path pays one `Bool` test and neither a lock nor a clock read. Busy time is a duration in nanoseconds of
whichever clock the driver was given, so
under a harness clock it is zero by construction (virtual time does not advance while work runs); it is
printed and never asserted, the `runUs` precedent. *This is D18's design, and it is built:
`LeanIn/Sched/Executor.lean`, `LeanIn/Runtime/Basic.lean`, and SC17-O1 reads `readyBefore`/`parkedBefore`/
`readyAfter`/`parkedAfter` across a thread boundary.*

**Time enters as a parameter, and the harness drives it rather than replacing the timer.** `Clock` is
`{ now : IO Nat, sleep : Std.Time.Millisecond.Offset → Task.Async Unit }`; `Runtime.sleep` and
`Runtime.withTimeout` take one, and `Clock.live hooks` is today's exact composition — `IO.monoNanosNow` for
the reading and the libuv timer behind W1's seam for the wait — so the production path is the same code it
was, reached through a record instead of directly. `HarnessClock` is the second implementation: a virtual
`now` in nanoseconds and a sorted list of timers under its own mutex, with `advance : IO Bool` moving `now` to
the earliest deadline and firing that timer; its `sleep d` converts the millisecond offset to nanoseconds
(`d.toInt.toNat * 1000000`) before adding it to `Clock.now`, and registers nothing with libuv, so no live clock
is read on a harness run. `Runtime.runVirtual (hc) (e) (a)` is `Runtime.runWith (e) (now := hc.now)
(idle := fun _ => hc.advance)` — the general driver with the harness's reading for the metered path and one
advance per idle round — so it parks exactly as `blockOn` does when nothing can be advanced to, which keeps
it composable with a live leaf or another thread's delivery. No production primitive is added: `Clock.live`
composes two things already on the register, and `HarnessClock` calls no clock at all. The harness clock is
exercised by SC17-O3, at a stated instant rather than by waiting; the public connect and serve entries take a
clock as well: the production entries still build `Clock.live hooks`, and the additive `WithClock` entries —
`Tcp.connectWithClock`, `Tcp.connectAddrWithClock`, `Tcp.connectHostWithClock`, `Tcp.connectHostRootWithClock`,
`Runtime.serveUntilStoppedWithClock` and `Runtime.serveUntilStoppedWithDeadlineWithClock` — take the caller's
`Runtime.Clock` for the runtime-managed deadlines, so a harness-driven drain is offered through
`serveUntilStoppedWithClock`/`serveUntilStoppedWithDeadlineWithClock`, while the live-clock entries keep their
signatures and their `Clock.live` selection (CS1, `tests/clock-seam-contract.md`). *This is D18's design, and
it is built: `LeanIn/Runtime/Clock.lean`, `LeanIn/Runtime/Time.lean`, and SC17-O3 drives it at the public
executable.*

**The fresh-loop route is explicit, and plain `run` keeps the listener-bound driver.** `Runtime.runFresh
(e : Executor cap) (a : Task.Async α) : IO α` names `run`'s fresh branch explicitly: a listener bound on the
default context can stay there while the program runs on the loop this call creates and releases. The supported
caller-owned shape reserves worker `0` to the calling thread: `runFresh` fires the root directly on that thread,
and the caller drains its own lane. Live carriers may start on worker `1` or above, but a carrier must not consume
worker `0`'s lane. A `Tcp.Client` created in the caller-rooted step, and that stored client's
completion/submission chain, remain bound to this caller loop; client-completion delivery wakes worker `0`'s
lane. With a listener pre-bound, its loop is neither taken over nor driven by the entry, and the program has no
listener unless it binds one on this loop itself.

The pinned public observables are the root TID, two correlated exchanges on that same client while a worker-`1`
carrier is live, and a post-return send refusal while the carrier remains active. A client created later by a
continuation that resumes on a carrier binds to that continuation's current loop. This route promises neither
continuation OS-thread placement nor that every client is caller-bound; its caller-loop guarantee is for the
caller-rooted client and its stored chain. It does not promise the peer connection survives the call.

Plain `Runtime.run` keeps the listener-bound selection: with a listener bound it drives the default context
(`blockOnIo`), the server path is unchanged, and a client created inside such a run is reused across later calls;
with no listener bound `run` takes the fresh route itself. A program that serves a listener bound before it
belongs on `run`; one that needs its own loop while a listener stays on the default context names `runFresh`.
Overlapping entries on one executor are not a supported shape for this route. *It is built in
`LeanIn/Runtime/Basic.lean`, and RF1 plus RFC1 drive the two routes through the public API from compiled callers.*

**The caller-owned serve route serves one listener on a loop the caller already owns.** `Runtime.serveShared
(lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks) (addr : Std.Net.SocketAddress) (count? : Option Nat)
(announce : Std.Net.SocketAddress → ListenerRoute → IO Unit) (body : Conn → Shared (Except IO.Error Unit)) :
IO (Except IO.Error Unit)` binds `addr` on the carrier loop `lp` the caller created and registered through
`Runtime.withCarrierLoop`, announces the bound address and its route, and accepts on that loop while
`Runtime.runOn lp e` drives the calling thread. The loop's lifetime, its registration and its driver are the
caller's: the route creates, registers, stops and frees no loop and starts no carrier, so the loop outlives the
call and an operation the caller issues after it returns still submits on a live loop. A call from a thread that
owns no carrier loop is refused rather than bound on the default context. Each admitted body keeps the `Shared`
effect but is launched on worker `0`'s pinned lane — the lane the calling driver drains — rather than the shared
list, with a root route that wakes that driver; on the supported shape below, its first step runs on the calling
thread. That first step is where `Conn.serveBody` publishes the connection's delivery route, so the accepted
connection's completions enqueue on the same caller lane. A handler's `IO` — an `sc-http-lean` pool client
included — still enters through the existing `monadLift` pattern, so a `TransportLeanin.Pool` constructed with
this same `lp` and `e` composes with the route; a nested `Runtime.runOn lp e` client operation keeps its existing
placement, because its root is submitted to the shared list that any active carrier may take, so that operation
and the continuations it resumes carry no caller thread-affinity promise. The supported shape is one standalone
caller on the calling thread with a caller-owned `lp`, and any active carrier at an executor index of `1` or
above, leaving worker `0`'s lane to the calling driver; no carrier consumes the caller lane.

`count? = some n` admits up to `n` connections and stops once it has admitted `n` or a failure stopped
accepting; `count? = none` keeps accepting until a handler failure or an accept failure stops it. Both forms
drain every admitted body and select the first failure in this order: a refused accept stop, then the first
handler or accept failure, then a drained body's own error. That selection is the returned inner `Except`;
startup — the bind, the address and route queries, and `announce` — and any failure after the bind, an exception
`runOn`'s driver throws included, are outer `IO` errors the call raises instead of returning.

The serving program attempts the listener's close once, after the drain, and a close failure never replaces a
serving failure the call already observed: with both, the serving failure is the error and the close failure is
appended as context, while with no serving failure the close failure is the inner result. A post-bind startup or
driver failure rolls the bound listener back instead: the call attempts that same single close — in the serving
program or in the rollback, at most once either way — and drives the caller's loop twice so the queued close work
is applied, then raises the original exception unchanged or, when the rollback itself fails, an exception
carrying the original failure first and the cleanup failure after it. *It is built in `LeanIn/Runtime/Net.lean`,
and CL1 drives the composition and the startup-failure boundary through the public API from a compiled caller.*

______________________________________________________________________

## 5. Deliberately absent

Each of these is a decision, not an oversight:

- **No heterogeneous `select`, and no guarantee about which ready handle wins.** `select`, `join` and `race`
  are now in §4 — the first-ready operation the layer needed, its all-of companion, and the runtime combinator
  that cancels the losers. What remains absent is generality and any ordering promise. `select` is over a
  homogeneous list, not the `Sum`-nested branches a `select!` macro expands to, so an arity-indexed or
  heterogeneous shape is not offered. And when several handles are ready it promises no fairness: it returns the
  first handle to *become* ready as it observed it, with list order breaking ties only among handles already
  resolved at the call — a rule about a race already run, not a claim about one to come. The timer's own
  handle — the deadline arm a request races against — is now *expressible*: the clock of §4 plus `Runtime.spawn`
  and `select` let a request race a timer's handle, and SC17-O3 decides one at a stated instant. What is still
  absent is the *policy* arm — a `Registry` that cancels what outlives a deadline, and the drain-liveness
  argument D16 deferred — which is D18's recorded open item.
- **No bare `wait`.** Only `awaitUntil`-shaped operations, because A4 permits spurious wakeups. A
  `Condvar.wait` without a predicate should be unrepresentable in `leanin`'s API.
- **No fairness or priority guarantee.** A1 gives none and A6 gives none. Nothing in the interface may
  read as promising that a task *will* run, only that it is queued. This governs §4's sync primitives too:
  a mutex's or semaphore's waiter order is unspecified, and the public `Channel` API promises neither a
  FIFO/arrival-order for buffered delivery nor an order for waiters — which of several parked senders a
  receive admits, and the order in which concurrent offers are delivered, are unspecified. A downstream
  protocol that needs order must establish it itself ([`channels.md`](channels.md),
  [`scidonia/leanin#116`](https://github.com/scidonia/leanin/issues/116)). `Runtime.spawn`'s priority
  argument is not an exception: it selects a *placement lane* — the owner-local LIFO slot or the FIFO run
  queue — and promises nothing about when the task runs.
  It is honoured by the implementation and promised by no document; "high" is not a total order, and two
  `.high` spawns displace each other through the slot's ordinary overflow rule.
- **No atomics.** Not exposed (D4, D7).
- **`Send`/`Sync`, narrowed to what the marker enforces.** There is no `Send`/`Sync` in Lean, so the
  boundary is a marker, and its enforcement splits in two. **Compiler-enforced**: `Task.Sendable`'s
  constructor is private to `LeanIn.Task`, so only this library mints one; the library's own marker-requiring
  routes take one (`Executor.pushInject`/`spawnLocal`/`submitLocal`); and `Sched.Executor`'s constructor and
  fields are private, verified cross-module by `LeanIn/Test/ExecutorNarrowing.lean` — a narrowing of the
  executor itself, which the `Handle` of §4 does not extend because its `e` is public. **Audit-enforced, and
  stated rather than implied**: the raw transactions (`pushInjectRaw`/`submitLocalRaw`/`spawnLocalRaw`) are
  public, because `Sendable` sits above `Sched.Executor` in the import DAG (`Executor` ← `Task.Basic` ←
  `Task.Send`) and no module the executor can see can both mint a `Sendable` and consume it; "the runtime never
  calls a raw push" is therefore a fact about this library's call sites, not a compiler one. What the
  mechanism **cannot** reach, and what the interface therefore states as a **convention** rather than a
  promise, is a caller's captured environment: a private constructor narrows a *type*, and a closure's
  environment is not a type this library names. `Runtime.spawn`'s docstring states the obligation (share
  only what is guarded by a `Std.Mutex`, or a value the runtime copied), and the end state that closes
  it — a *proved* non-interference property for a restricted subset — needs the serializability lemma
  [`primitive-theory.md`](primitive-theory.md) §4 states as unproved. D19 records the enforced/convention
  line; D9's trigger is met by it, and the interface freeze this bullet was blocking is no longer
  blocked *on this item*: it is blocked on the convention half being a documented convention rather than
  a claim. The control for the marker is an elaboration check, run as the `#check`/`#check_failure` pair
  (`LeanIn/Test/Send.lean`, compiled into the gate by `LeanIn/Exe/Controls.lean`) rather than the `#guard_msgs` form
  first considered — the toolchain's expected-message format did not have to be pinned, and the pair fails the
  build when the marker stops blocking. The `Handle` of §4 is not an exception, and the cross-carrier half of the task-local context's
  inheritance law is now stated for P carriers (D16).
- **No consistent counter snapshot, and no pacing guarantee for an external signal.** A `Metrics` read
  takes two short critical sections — `Executor.observe` for `ready`/`parked`, the counters lock for the
  per-carrier list — and copies scalars, so it is not a single-instant image of the whole executor, only
  what each critical section saw. And a registered signal is delivered by the OS: nothing here promises
  *when* a `kill` reaches the handler, only the order of what the handler then did (SC10, SC17).
- **No `shutdown` and no abort-all on the registry.** `LeanIn/Task/Registry.lean`'s `drain` awaits what it
  holds; it does not cancel. Cancelling what outlives a deadline is `Runtime.cancel`, already public and
  issued by whoever holds the clock, and the registry's contribution is only that it then drains. An
  operation that cancels the membership itself — a `Registry.shutdown`/`abortAll` — is deliberately absent:
  its cancellation half is that same `Runtime.cancel`, and testing "outlives the deadline" needs a clock it
  can advance, which the harness clock of §4 now provides (W13); the cancel arm itself is still absent, so
  this is D18's open item rather than a missing instrument.
- **No `LocalSet`, `block_in_place`, `block_on`-variants, or runtime-flavour enum** in v1. One flavour
  (D2), shaped on `LocalRuntime`; the P-carrier entry is `runCarriers` (D19), not a second flavour.

______________________________________________________________________

## 6. What refinement means here

For each operation, the concurrent implementation must be observationally indistinguishable from the
model under some interleaving:

```
Impl.push  ⊑ Model.push        Impl.pop  ⊑ Model.pop       Impl.steal ⊑ Model.steal
Impl.spawn ⊑ Model.spawn       Impl.await ⊑ Model.await
```

The scheduler's three obligations (no lost wakeup, no lost work, bounded work per tick) are theorems about
the model; their discharge by the composed executor is not proved. It remains the explicit pool→executor
assumption in [`decisions.md`](decisions.md) D30, tracked by #114, and depends on the unproved serializability
lemma in [`primitive-theory.md`](primitive-theory.md) §4; LeanIn states no guarantee over the composition.

At P carriers the composition is `Model.Multi` and the same three obligations are re-discharged there, with
the single-carrier statement a corollary through the projection `Multi.toSched`. The queue's refinement is
stated **at the pair** — a pool and the shared list together — because one pool no longer owns the inject:

| Model | Executor | What is argued |
|---|---|---|
| `Model.Pool.toRing inj x` | `Sched.Pool.toRing x`, its overflow appended to the inject by the caller | `toModel_toRing`: the placement, projected and threaded through the shared list, is the specification's placement — `keepFirst_toList` (the eviction is the model's `take`) and `push_toList` (the append) carry it, with `toList_length` making the two `if`s split on the same condition |
| `Model.Pool.submit inj x` | `Sched.Pool.submit x` | `toModel_submit` — the pair theorem above plus `pushed` |
| `Model.Pool.spawn inj x` | `Sched.Pool.spawn x` | `toModel_spawn` — a free slot holds the new task and leaves the inject alone; an occupied slot displaces through `toRing` on both sides |
| `Multi.pushLocal` / `pushShared` / `flushLocal` | `Executor.spawnLocalRaw` / `pushItems` / the take's flush arm | argued per operation; `pushLocal` is owner-only by construction (a worker writes only its own pool and parks only after finding it empty — `ZeroParked`); every off-owner push takes `pushShared`, whose unpark is inside the push's own section |
| `Multi.stealInto i j` | `Executor.stealInto i j` | one element, ring only, `held` −1 and `taken` +1 — the thief's own queue is untouched, which is why the take holds one pool lock |
| `Multi.takeLocal` / `Multi.tick` | `Sched.Pool.takeReport` (the decision, with the allowance's refresh folded in) | the take is the decision and the allowance's refresh in one pool section — `takeLocal` then `tick` unless the slot served, a schedule `Multi`'s transition set already admits (`Model/Multi.lean:780`); `takeReport_lifoPolls` and `takeReport_bounded` state the composed step's allowance, and the carrier fixes which schedule runs |
| `Multi.reachable_live` / `reachable_consistent` / `reachable_bound` | the park/unpark protocol's one cell, the drain, the per-worker allowance | the model theorems' `#print axioms` lines record exactly `[propext, Quot.sound]` and no other axiom (`reachable_toSched_live` likewise; `tick_other_untouched` `[propext]` alone), with no bridge axiom (`LeanIn/Model/Multi.lean:1815-1824`); `reachable_live` rides on `ZeroParked` and `InjectWatched`, and its breaking control is the shared push without its unpark |

`SC18` is the executable correspondence test for the composition (the carriers, the thief, a wake from a
thread that is not a carrier); `SC5` is the behavioural guard for the pool/inject split's ordering. The
per-operation refinement is argued, not proved, in the same standing position as above — gated on the
missing serializability lemma. The composition as a whole is D30's explicit assumption: argued from the model
laws and the pair lemmas in the table, not proved, and not a LeanIn guarantee. The tracked follow-up is
[`scidonia/leanin#114`](https://github.com/scidonia/leanin/issues/114), and no proof is funded in 0.13. D30
scopes that assumption to the pool, inject and parked composition, and it says nothing about the service below.

The model is **executable**, so the first tests are against it — small queues, small schedules,
enumerated interleavings — before any thread exists. That is the fastest available feedback, and it is
why the model is not a formality.

For the **service** — the socket accept loop plus one connection body, both in
[`LeanIn/Runtime/Net.lean`](../LeanIn/Runtime/Net.lean) — the model is
[`LeanIn/Model/Service.lean`](../LeanIn/Model/Service.lean), and each obligation is paired with the
declaration it refines and the executor evidence it has:

| Obligation | Model declaration | Executor counterpart |
|---|---|---|
| every accepted connection is either completed or closed, never silently dropped | `Service.NoDrop` — `live ++ completed ++ closed` is `Nodup` and has length `admitted` | the connection record's `completed ∪ closed = accepted` as an id multiset, read by SC14-O1 |
| the number of live connections never exceeds its bound | `Service.Bounded` — `live.length ≤ bound` | `Runtime.serveBounded`'s permit, and the record's `liveHighWater ≤ bound` with the affirmative control `liveHighWater = bound`, read by SC14-O2 |
| every request gets a response or an error within its deadline — *the answer happens* | `Service.RequestsResolved` — `responded + errored + pending.length = requests` — and `Service.PendingWithinLive` — `∀ i ∈ pending, i ∈ live` | the record's `responded ∪ errored = requests` disjointly, read by SC14-O3 |
| … *the answer is observed to happen* | — | SC14-O3's clock-free event order: `deadlineFired = yes` alongside the population of both `responded` and `errored` |

The obligations are proved over the model's reachable states: `Service.Reachable` with
`reachable_invariants` and its per-obligation projections `reachable_noDrop`, `reachable_bounded`,
`reachable_requests` and `reachable_pendingWithinLive`, the whole guarded by `Service.WF`, and a
breaking-control per invariant (`abandon_breaks_noDrop`, `acceptBeyondBound_breaks_bounded`,
`closeDropping_breaks_requests`). `Service.NoDrop` is the partition "every admitted connection appears
exactly once, in exactly one of `live`/`completed`/`closed`"; `Service.Bounded` is the admission bound
the loop's permit enforces; and obligation 3's *safety* half is what is proved, while its *liveness*
half — that a pending request *eventually* reaches its deadline — is not provable from A1–A7 and is not
claimed ([`primitive-theory.md`](primitive-theory.md) §6).

The operation correspondence is argued per operation, the shape of `Impl.push ⊑ Model.push` above:

| Model | Executor | What is argued |
|---|---|---|
| `Service.accept` | the loop's `tryAcquire`-then-`Listener.accept` (`Runtime.serveBounded`) | the loop admits only while a permit is held, so `live.length ≤ bound − permits`, with equality only when no accept is in flight and no body is in its release gap — a permit is held *during* the accept, before a connection exists for it, and a body holds its permit past its end event — and `Service.Bounded` follows; the loop assigns no id, so an admission ordinal is never a connection identity |
| `Service.request` | the body's `recv` of the staged id | each admission begins at most one request at a time, because the body is serial |
| `Service.respond` | the body's echo | a returned echo is exactly one `responded` |
| `Service.deadline` | `withTimeout` returning `none` (`LeanIn/Runtime/Time.lean`) | the deadline transition's executor witness; that the timer *fires* is `Io.liveSchedule`'s wheel, not proved here |
| `Service.complete` | the body's EOF return `.ok` | a connection that returns normally is `completed` |
| `Service.close` | the body's `.error` (socket failure, a staged failure, EOF before a request) | a connection that terminates without completing is `closed`, and any request it owed is `errored` — `Service.close`'s `pending → errored` |

A streaming connection's transport failure reaches this row by the driver's request scope: a failed body read, a
stall, a peer close mid-body or a failed response send is a VM abort, the driver's `requestScope` turns it into
an `aborted` outcome, and the connection closes as `.error` with no further response attempted — bytes already
sent stand and are not retracted (D23). The model needs no new
transition — the connection is `closed` and its request, if any, `errored` — and no correspondence claim is added
for it beyond this row: the scope's effect on the compiled machine is tested (HC1) rather than refined.

This correspondence is **argued, not proved**, and it is D15's W14 relation — a service-level statement from
`Model.Service` to `Runtime.serveBounded`, distinct from D30's pool→executor composition. Neither the D30
assumption nor [`scidonia/leanin#114`](https://github.com/scidonia/leanin/issues/114) proves or discharges it,
and it is not a LeanIn guarantee: the service-level refinement is P8's open gap
([`proof-strategy.md`](proof-strategy.md) §3), and the link between the two columns is the serializability
argument of
[`primitive-theory.md`](primitive-theory.md) §4, which is itself an argument rather than a theorem.
SC14 is the executable correspondence test; its clause SC14-O2 is read from the executor's own
`begin`/`end` annotations, and it is deliberately an order-independent set/inequality detector rather
than the pairwise-oracle idiom of SC3, because the live server's interleaving is not deterministic. The
decision, its argued correspondence and the two limits it carries are recorded in
[`decisions.md`](decisions.md) D15. Both limits are stated plainly there: SC14 exercises only the
success-path permit release, so the wrapper's error branch is total **by construction** rather than
observed; and a cancelled body's release step is skipped by `Item.fire`, so a permit can leak — that
loses admission **liveness** (a service that cancels many bodies can slowly stop admitting), and it does
not breach `Service.Bounded`, since a leaked permit can only reduce admissions.
