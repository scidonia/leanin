module

public import Std
public import LeanIn.Runtime.AtomicUInt64
public import LeanIn.Sched.Executor
public import LeanIn.TraceContext


public import Std.Sync.Mutex
public section
/-!
# The task layer

`docs/interface.md` §4: our own `Task`/`Async`, because `Std.Async` cannot be reused — it is
`BaseIO (MaybeTask α)` and every operation delegates to `Task`, so it cannot be driven on one carrier.

Three pieces:

* `Item` is what the executor holds: one step of some computation, ready to run.
* `Async α` is a **scheduleable computation**, in continuation-passing style: `step k ctx` runs it until it
  either finishes — calling `k` — or reaches something it must wait for, in which case it registers a
  continuation and returns. It never blocks the thread, which is what makes a single carrier enough.
* `Task α` is the **handle**: the cell its value lands in, and where an awaiter leaves its continuation.

`resume` is *how to schedule*, and it is one function for two jobs: continuing a computation that yielded, and
starting a child. That is why this layer needs no executor of its own — the runtime supplies the function and
decides whether scheduling means the local slot or the shared queue.

**Awaiting is the O3 seam turned inward.** An external event is "attach a continuation that pushes into the
queue and notifies"; here the event is our own task finishing, and the continuation an awaiter leaves is pushed
back onto the executor the same way. So there is one path, whether the completer is this task, another task, or
a stock `Task` on a pool worker — and that path never runs anything on the completing thread.

**The name collides with core's `Task`, but only inside this library.** `LeanIn.Task` shadows `_root_.Task` for
files under `LeanIn/`, so code in this tree that wants the stock one — `IO.asTask`'s `Task.Priority.dedicated`
in the test clients — spells it `_root_.Task`. The interface names these two types, so the collision comes with
the interface rather than from the layout.

**Where a route comes from, and the six sites the rule had to reach.** A route is never captured at a creation
site: `Ctx` carries the runtime's route *table* (`routeAt`), a step's own re-enqueue is read for the worker that
fires it, and a continuation another worker resolves is delivered as an item — `Item.ofDeferred` — whose action
re-binds the waiting computation's context (`Ctx.rebind`) at the index it is fired with, so the route it
re-enqueues on is that worker's and its token and ambient context stay the waiting computation's. The
registrations a *different* worker's step resolves are the sites a captured route made off-owner, and each was
re-read one by one:

| site | before | after |
|---|---|---|
| `Async.await` (`Task/Basic.lean`) | the awaiter's route, called on the resolver's thread | an item on the resolver's own queue |
| `select`'s final continuation (`Task/Basic.lean`) | the awaiter's route, called on the resolver's thread | an item on the resolver's own queue |
| `Semaphore.acquireStep` (`Task/Sync.lean`) | the waiter's route, from the releasing step | the resolvers' own queue |
| `Channel.sendStep` (`Task/Sync.lean`) | the sender's route, from the receiving step | the recorded owner's lane, else the delivering step's queue |
| `Channel.recvStep` (`Task/Sync.lean`) | the receiver's route, from the sending step | the recorded owner's lane, else the delivering step's queue |
| `HarnessClock.clock`'s scheduled fire (`Runtime/Clock.lean`) | the sleeper's route, from the advancing thread | the **shared** route: an expiry is an event, not a step's own re-enqueue |

The rule those sites are the reason for has **two halves**. A *step's own re-enqueue* takes the route of the
worker that fires it — `Ctx.resume`, the worker's own queue — which is the model's `pushLocal` premise
(`docs/interface.md`'s obligation table). A resume that is **not** a step's own — a leaf completion, a blocking
completion, a harness-clock fire, a resolution made by a thread that owns no queue — takes the **shared** route
(`Ctx.resumeShared`, the inject), whose push unparks a parked waiter under the shared cell's own lock. The
shared-by-design set is the two seam completions (`Runtime/Leaf.lean`'s leaf continuations and
`Runtime/Blocking.lean`'s blocking completion), the harness clock's fire (`Runtime/Clock.lean`),
`Runtime.Handle.spawn`, the root pushes of `Runtime.run`/`runWith`/`runCarriers`, and the start of a finalizer
registered through `Async.«finally»`, which a cancellation dispatches from whichever thread runs the cancel.
`Runtime.Spawn.spawn` and the child a step starts (`Async.spawn`) push on the *spawning* worker's own route; the
push owes no wake only when the calling thread is that worker's registered driver (`LaneProvenance`'s lane
registration), and a foreign maker's push publishes that worker's local-ready word and broadcasts
(`Executor.signalLocalReady`), so a parked owner is woken.

**The pinned-timer exception.** A `Pinned.sleep` timer fire does not use `env.cleanupPush`: it registers a
one-shot `OwnerStop` before arming, and its timer result commits through that registration against the stop's
closed item. The winner places one settlement on the owner's pinned lane; a winning timer commit wakes the
carrier loops so an owner in its native poll can recheck and drain. The harness clock's own fire above keeps
the shared route: it records no connection owner.

**The recorded-owner target.** A sync waiter is the one delivery that needs a *target* rather than a route read
at fire time, and `Ctx.ownerWake` supplies it: the executor's foreign-safe pinned-lane push for each worker,
indexed by the worker the registering step runs on. A `Channel` waiter records that entry, so a serving
`send`/`recv`, a `trySend`/`tryRecv`, or an `IO` `close` on another carrier delivers the retry to the owner's
lane, where the owner's take runs it and its step dequeues. It is a target, not a placement: the push is the
foreign verb, so the waking thread need not own the carrier, and neither the shared route nor `routeAt` changes.
A context built outside the runtime records no owner, so its waiters keep the caller/shared fallback.

**The group-connection exception.** A connection accepted through `Runtime.serveGroupCarriers` takes neither of
those routes. Before the body's first step its wrapper installs the accepting worker and the connection's two
pinned verbs on the connection (`Conn.setDelivery`); the accept loop and the body's first step are then enqueued
on that worker's owner-only pinned lane. A raw completion made by the owner loop uses the owner-only push; one
from another thread uses typed foreign admission and reports refusal. Awaited completions register their
settlement against the connection's `OwnerStop`; the owner-only commit is selected only when the caller's full
capability identity matches the route's stop capability and the context is pinned. Otherwise the foreign commit
sets readiness and notifies a parked owner. An owner-origin completion appends without a wake because the
carrier is already running it; the stop hook and foreign result paths are drained on that owner's lane. The
body's completion still takes the ordinary local route, so the registry's join can collect it.
-/

namespace LeanIn.Task

/-- **How a task handle was settled**: the first writer that decided it. A completion and a cancellation race,
and exactly one of them is recorded, so a terminal observer runs for one outcome rather than for whichever
write happened to arrive. -/
inductive Settlement where
  | completed
  | cancelled

/-- The ownership of one recorded ordinary-finalizer outcome. Recording makes it unowned; the ordinary
completion claims an unowned receipt, and a cancellation claim adopts one that is still unowned. -/
private inductive ReceiptState where
  | absent
  | unowned (outcome : Except IO.Error Unit)
  | ownedOrdinary (outcome : Except IO.Error Unit)
  | ownedCancellation (outcome : Except IO.Error Unit)

/-- Which path owns a registered finalizer's counted slot. -/
private inductive SlotOwner where
  | unclaimed
  | ordinary
  | cancellation

/-- One registered finalizer. Its execution is a thunk that receives the completion to call with the
finalizer's outcome; the thunk owns the fresh cleanup token and the captured owner routes, so the token state
holds no computation type. -/
private structure CleanupEntry where
  id : Nat
  start : (Except IO.Error Unit → IO Unit) → IO Unit := fun _ => pure ()
  slot : SlotOwner := .unclaimed

/-- One parked cleanup-result waiter: the delivery closure, built when the accessor registered. -/
private structure CleanupWaiter where
  id : Nat
  run : Except IO.Error Unit → IO Unit

/-- The cleanup protocol's state: one counted slot per accepted finalizer, the receipt ledger, the
cancellation batch, and the terminal publication. -/
private structure CleanupState where
  nextId : Nat := 0
  nextWaiterId : Nat := 0
  entries : List CleanupEntry := []
  /-- Accepted slots without a terminal accounting event. -/
  slots : List Nat := []
  accounted : List Nat := []
  receipts : List (Nat × ReceiptState) := []
  batchOpen : Bool := false
  batchReceipt : List (Nat × Except IO.Error Unit) := []
  batchResults : List (Nat × Except IO.Error Unit) := []
  takeCount : Nat := 0
  preTakeRecorded : List (Nat × Except IO.Error Unit) := []
  adoptObservedAbsent : List Nat := []
  phaseDone : Bool := false
  /-- The stable terminal cleanup result. It is stored after terminal observers and task-cell settlement run: the
  first failure from either overrides the provisional cleanup aggregate. Waiter-delivery failures occur afterward
  and do not alter this stored result; an accessor that arrives before the store parks until publication. -/
  published : Option (Except IO.Error Unit) := none
  /-- The task-cell settlement, built by the winning cancellation. -/
  settle : Option (IO Unit) := none
  /-- The cancellation's terminal action (a runtime's hook retirement). A commit point that suppresses the
  cancellation's publication takes this and runs it exactly once, so cancelling an irreversible operation still
  retires what the cancellation owned. -/
  after : Option (IO Unit) := none
  waiters : List CleanupWaiter := []

private instance : Inhabited CleanupState := ⟨{
  nextId := 0, nextWaiterId := 0, entries := [], slots := [], accounted := [],
  receipts := [], batchOpen := false, batchReceipt := [],
  batchResults := [], takeCount := 0, preTakeRecorded := [], adoptObservedAbsent := [],
  phaseDone := false, published := none, settle := none, after := none,
  waiters := [] }⟩

/-- What a terminal publication still has to do outside the token lock. `provisional` is the cleanup aggregate
computed before the terminal observers run; the stable accessor result is the first observer or task-cell
settlement failure, when one occurs, and this aggregate otherwise. -/
private structure CleanupPublish where
  observers : List (Nat × (Settlement → IO Unit)) := []
  settle : Option (IO Unit) := none
  waiters : List CleanupWaiter := []
  provisional : Except IO.Error Unit := .ok ()

/-- The settlement state of a token: the outcome once a writer has finalized it, a writer's reservation of the
outcome it is about to finalize, the root observers still waiting for it, and the cleanup protocol's state.

The reservation is what a cancellation takes before its pre-settlement phase. It is a claim on `.cancelled`,
and `settle` refuses a `.completed` settlement while one is held, so a completion cannot decide the outcome
inside the window that phase opens. A completion that settles first leaves the reservation to fail instead, and
the cancellation then runs no phase and writes nothing. -/
private structure CancelSettlement where
  /-- The outcome once its writer has finalized it. -/
  settled : Option Settlement := none
  /-- The outcome a writer has reserved and will finalize; set by `claimCancellation`. -/
  claim : Option Settlement := none
  /-- `true` while a commit point has reserved `.completed`: `claimCancellation` refuses while it is held, so a
  cancellation cannot decide the outcome, and `reserveCompleted` takes over an in-flight `.cancelled` claim. It is
  cleared by `clearCompletedReservation` only once the completion's cell publisher has run `Join.resolveFirst?` —
  immediately when no counted cleanup slot remains, or from the deferred publisher the last slot's accounting
  drains — so the token returns to its ordinary cancellation and cleanup semantics only after publication. -/
  completedReserved : Bool := false
  /-- The completed task's cell publisher, queued while a reserved `.completed` still has counted cleanup slots
  outstanding: completion owns the outcome, but it must not write the cell until the last slot is accounted. The
  publisher runs outside the token lock. -/
  deferredCompletedDelivery? : Option (IO Unit) := none
  /-- `true` while the queued publisher is being drained or is about to run. Together with
  `deferredCompletedDelivery?` it makes a second completion lose while the queued publication still owns the
  settlement, so only that publisher writes the cell (and clears the reservation). -/
  completedDeliveryRunning : Bool := false
  nextId : Nat := 0
  observers : List (Nat × (Settlement → IO Unit)) := []
  cleanup : CleanupState := {}
  deriving Inhabited, Nonempty

/-- One registered cancellation wait as a private linked node: its id, its one-shot action, and the next older
wait in one allocation. `nil` ends a newest-first list. -/
private inductive WaitNode where
  | nil
  | cons (id : Nat) (act : IO Unit) (next : WaitNode)

private instance : Inhabited WaitNode := ⟨WaitNode.nil⟩

/-- The per-token cancellation wait table: one-shot actions run when the token is cancelled. `draining` is the
latched cancellation of this table, so a watch registration observes cancellation either by its recheck running
the action itself or by the drain taking its entry, never both. -/
private structure WaitState where
  nextId : Nat := 0
  draining : Bool := false
  /-- Registered waits, newest first; `drainWaitActions` reverses them to registration order. -/
  waiters : WaitNode := WaitNode.nil
  deriving Inhabited

/-- The representation behind a `Cancel`: one monotone atomic cancellation flag, the token's id, whether it is a
direct root's, the settlement cell, the step-failure handler a guarded token carries, and the per-token
cancellation wait registration. Private: the public `Cancel` below is the only type a caller sees. -/
private structure CancelImpl where
  /-- The cancellation flag: `0` until cancellation, `1` after. `set` is a release store and `isSet` an acquire
  load, so a step that observes `1` also observes the writes sequenced before cancellation, while a reader of
  `0` observes nothing cancellation published. -/
  flag : LeanIn.Runtime.AtomicUInt64
  id : Nat
  /-- Whether this token belongs to a direct root started by `Task.Async.spawnRoot`. -/
  root : Bool
  /-- The settlement state: the outcome once decided, a cancellation's reservation of it, and the root observers
  waiting for it. -/
  settlement : Std.Mutex CancelSettlement
  /-- The step-failure handler a guarded token carries, or `none` for every ordinary token. Determined when the
  token is minted — a finalizer's cleanup token (`Async.«finally»`, `Async.finallyWith`, `Task.onCancel`,
  `Pinned.finally`) and an awaited operation's context token (`LeanIn.Async`'s guarded `Awaitable` instance)
  carry the handler already in place and read it at `Item.fireWith`: a step that throws — on its first firing
  or on a later firing that resumes it after a suspension — reports that failure to its handler (the
  finalizer's counted slot or the machine's failure channel) instead of escaping to whichever carrier ran it.
  An ordinary token supplies `none`, so it allocates no handler state and a step's failure keeps travelling to
  its carrier as before. -/
  stepFailure : Option (IO.Error → IO Unit)
  /-- One-shot cancellation waits registered on this token, drained once when cancellation is requested. -/
  waits : Std.Mutex WaitState
  /-- The metered executor's lifecycle counter set this token settles into, or `none` for an unmetered token. -/
  lifecycle : Option Sched.TaskLifecycle := none

/-- The operations behind a cancellation token, kept in a private spec so the public type has no public
eliminator: no `cases` can reach the flag, id, root marker, settlement cell or step-failure handler behind a
token. -/
private structure CancelSpec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : CancelImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → CancelImpl

private def cancelSpecImpl : CancelSpec where
  ty := CancelImpl
  ofImpl := id
  toImpl := id

private opaque cancelSpec : CancelSpec := cancelSpecImpl

/-- **A computation's cancellation token.** One flag, with the two operations a cancellation needs: `set`, which
is what requesting one does, and `isSet`, which is what a step asks before running.

The id is here so that a question can be asked *about one computation* — how many registrations it still holds —
rather than about the runtime, whose total includes every other computation's and is not stable at the moment of a
read. `BaseIO` and not `IO` for the flag, because the read happens on a step's path and scheduling is `BaseIO`;
idempotent, because a cancellation is a request rather than a state transition, so a second one is not a defect.

The flag is a `LeanIn.Runtime.AtomicUInt64` holding `0`/`1`. A step may read it on one carrier while a
cancellation sets it from another — a request's cancellation reaches a parked handler's token from whichever
thread runs the cancel — so the release store in `set` and the acquire load in `isSet` form the publication
pair: a reader that observes `1` observes every write sequenced before `set`, and cancellation is monotone and
idempotent.

`root` marks the token of a handle started by `Task.Async.spawnRoot`. Only that token's settlement is observed:
`Tcp.connectHostRoot` running as the direct root registers its staged-client cleanup and terminal callbacks there,
while a plain `Tcp.connectHost` and an ordinary or nested computation keep their existing ownership and register
none. The marker is on the token, not on `Ctx`: a bind continuation of the root keeps the token, and a nested
`Async.spawn` mints a fresh non-root token. A token rather than a record: its representation is the private spec
above, so a caller can hold one and hand it to the operations here but cannot construct one, read its fields, or
pattern-match it. -/
def Cancel : Type := cancelSpec.ty

private def Cancel.ofImpl (c : CancelImpl) : Cancel := cancelSpec.ofImpl c
private def Cancel.toImpl (c : Cancel) : CancelImpl := cancelSpec.toImpl c

namespace Cancel

/-- `2^64 - 1` (`UINT64_MAX`): the value the C increment reports once its word can no longer advance. -/
private def idExhausted : UInt64 := (2^64 - 1 : UInt64)

/-- The token allocator, module-level because a token is made wherever a computation is spawned, by code that owns
no runtime. It is one 64-bit atomic word, and every mint is the same checked read-modify-write: the prior value is
the id and the word becomes prior + 1, so two spawns running concurrently — one on a carrier, one off it, as a
`Runtime.Handle` lets a plain thread do — cannot both read the same `n` and hand out the same id. That matters
because an id is how a question is asked *about one computation* (`Hooks.pendingFor` attributes a registration by
it, and a retire reads it): two live tokens sharing an id would make that answer wrong. An id only has to
distinguish the tokens alive at one moment.

The increment is `np_atomic_u64_increment_checked`, bound privately below rather than added to
`Runtime.AtomicUInt64`: it returns the word's prior value, or `idExhausted` (`2^64 - 1`) as an exhaustion sentinel
when the word already holds that value, leaving the word unchanged in that case. A success therefore returns a
value in `[0, 2^64 - 2]` and stores prior + 1, so the sentinel is never a prior value a successful mint may
return. `mint` tests for the sentinel before constructing a token and refuses loudly instead of wrapping; a wrapped
id would repeat the identity of a token that is still alive, which is exactly what this allocator must not do.

The operation is a relaxed compare-exchange loop: it is an atomic prior-value counter only, orders nothing of its
own, and creates no synchronizes-with or publication edge (N1570 7.17.3p2, 5.1.2.4p5). It carries no data between
spawns, so no visibility protocol is needed on this word; successful results are unique because each exchange moves
the word from exactly the value it returned to that value plus one, on one atomic object.

The word is the Lean-owned cell created once during module initialization. It sits behind an `IO.Ref (Option _)`
because an `initialize` target needs an `Inhabited` or `Nonempty` instance, which the opaque cell type cannot
supply; the initializer fills it with `some` before any token can be minted, and the reference never changes
afterwards. -/
private initialize counter : IO.Ref (Option LeanIn.Runtime.AtomicUInt64) ← do
  let cell ← LeanIn.Runtime.AtomicUInt64.new 0
  IO.mkRef (some cell)

/-- The checked increment, private to this module: `c/netuv.c` owns the compare-exchange loop, and no caller
outside this file names the word. -/
@[extern "np_atomic_u64_increment_checked"]
private opaque incrementChecked (cell : @& LeanIn.Runtime.AtomicUInt64) : BaseIO UInt64

private def mint (root : Bool) (stepFailure : Option (IO.Error → IO Unit))
    (lifecycle : Option Sched.TaskLifecycle) : IO Cancel := do
  let some cell ← counter.get
    | throw (IO.userError "LeanIn.Task.Cancel: the id allocator was initialized without a cell")
  let prior ← incrementChecked cell
  if prior == idExhausted then
    throw (IO.userError
      "LeanIn.Task.Cancel: the 64-bit task/token id space is exhausted; no further token can be minted \
       without repeating the id of a token that may still be alive")
  let n : Nat := prior.toNat
  let flag ← LeanIn.Runtime.AtomicUInt64.new 0
  return Cancel.ofImpl ⟨flag, n, root, ← Std.Mutex.new ({} : CancelSettlement),
    stepFailure, ← Std.Mutex.new ({} : WaitState), lifecycle⟩

/-- A token for an ordinary computation or a nested spawn: its cell is settled by whoever wins, but it is not a
direct root, registers no outer-cell observer, and carries no step-failure handler.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new : IO Cancel := mint false none none

/-- A token for a direct root: its settlement observers are the root's cleanup and terminal callbacks.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def newRoot : IO Cancel := mint true none none

/-- **The step-failure-aware mint used for guarded tokens.** It carries the handler that a failing step reports
to: the finally combinators and `Task.onCancel` mint a finalizer's cleanup token to report to its counted slot,
and the guarded `Awaitable` instance in `LeanIn.Async` mints an awaited operation's context token to report a
raw throw to the machine's failure channel. The handler is fixed at that point, so a token that carries none
allocates no handler state and its steps rethrow to their carrier as before.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def freshCleanup (handler : IO.Error → IO Unit) : IO Cancel :=
  mint false (some handler) none

/-- Whether this token is a direct root's. -/
def isRoot (c : Cancel) : Bool := (Cancel.toImpl c).root

/-- Attach the metered lifecycle counter set to a token: returns the token unchanged for `none`, and otherwise a
view sharing the same token state with the field set. -/
def withLifecycle (c : Cancel) (lifecycle : Option Sched.TaskLifecycle) : Cancel :=
  match lifecycle with
  | none => c
  | some _ => Cancel.ofImpl { Cancel.toImpl c with lifecycle := lifecycle }

/-- The metered executor's lifecycle counter set carried by this token, or `none` for an unmetered token. -/
def lifecycle? (c : Cancel) : Option Sched.TaskLifecycle := (Cancel.toImpl c).lifecycle

/-- **The token's identity**: what a question about one computation asks, and what attributes a registration to
the token it was made for. An id only has to distinguish the tokens alive at one moment. -/
def id (c : Cancel) : Nat := (Cancel.toImpl c).id

/-- The runtime-installed phase a direct `Task.cancel` runs after the token is set and after the cancellation has
reserved the token's settlement, before that settlement is finalized. The task layer owns no cancellation
registry and no I/O loop, so the phase is installed by the runtime that does; without an installed phase the task
layer's cancellation keeps its own steps and no runtime work runs. -/
private initialize preSettlementHook : IO.Ref (Option (Cancel → IO (Option IO.Error))) ← IO.mkRef none

/-- **Install the runtime's pre-settlement cancellation phase.** `Runtime.Leaf.cancel` runs the same phase directly;
this is what makes a task owner's `Task.cancel` reach the same observer drain, loop withdrawal and reading. Only
the cancellation that reserved the token's settlement runs it, and the phase reports the first IO failure it
observed. The cancellation reports that failure after starting counted cleanup; a parked finalizer can leave the
handle unsettled when the failure returns.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def installPreSettlement (phase : Cancel → IO (Option IO.Error)) : IO Unit :=
  preSettlementHook.set (some phase)

/-- **Run the installed pre-settlement phase**, if the runtime has installed one.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def preSettlement (c : Cancel) : IO (Option IO.Error) := do
  match ← preSettlementHook.get with
  | some phase => phase c
  | none       => pure none

/-- **Register a direct root's settlement observer.** Returns `some id` for a root token and `none` for an
ordinary or nested one, whose settlement has no outer-cell observer; a caller that needs to keep its existing
behavior checks the result. A registration made after the settlement runs the callback immediately with the
recorded outcome, so a callback cannot be left waiting on a cell that was already decided.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def onSettled (c : Cancel) (act : Settlement → IO Unit) : IO (Option Nat) := do
  let ci := Cancel.toImpl c
  if !ci.root then return none
  let (id, now?) ← ci.settlement.atomically do
    let s ← get
    let id := s.nextId
    match s.settled with
    | some o => return (id, some o)
    | none =>
        set { s with nextId := id + 1, observers := (id, act) :: s.observers }
        return (id, none)
  match now? with
  | some o => act o
  | none   => pure ()
  return some id

/-- The receipt recorded for a finalizer, `.absent` when it has none. -/
private def receiptOf (s : CleanupState) (id : Nat) : ReceiptState :=
  match s.receipts.find? (fun p => p.1 == id) with
  | some p => p.2
  | none   => .absent

/-- Record a receipt, replacing any earlier one for the same id. -/
private def withReceipt (s : CleanupState) (id : Nat) (r : ReceiptState) : CleanupState :=
  { s with receipts := (id, r) :: s.receipts.filter (fun p => p.1 != id) }

/-- Look one outcome up by finalizer identity. -/
private def outcomeOf (l : List (Nat × Except IO.Error Unit)) (id : Nat) :
    Option (Except IO.Error Unit) :=
  (l.find? (fun p => p.1 == id)).map (fun p => p.2)

/-- Whether `id` already has a batch contribution of some kind. -/
private def hasContribution (s : CleanupState) (id : Nat) : Bool :=
  (match receiptOf s id with
   | .ownedCancellation _ => true
   | _                    => false)
  || (outcomeOf s.batchReceipt id).isSome
  || (outcomeOf s.batchResults id).isSome

/-- The batch's contributions in registration order: an adopted cancellation receipt first, then a receipt
captured at the take, then the counted runner's own result. -/
private def contributions (s : CleanupState) : List (Except IO.Error Unit) :=
  s.entries.filterMap fun e =>
    match receiptOf s e.id with
    | .ownedCancellation r => some r
    | _ =>
        match outcomeOf s.batchReceipt e.id with
        | some r => some r
        | none   => outcomeOf s.batchResults e.id

/-- The first failure in registration order, or `.ok ()` for no contribution. -/
private def firstFailure : List (Except IO.Error Unit) → Except IO.Error Unit
  | []             => .ok ()
  | .ok _ :: rest  => firstFailure rest
  | .error e :: _  => .error e

private def aggregate (s : CleanupState) : Except IO.Error Unit :=
  firstFailure (contributions s)

/-- Whether a cancellation claim has won. -/
private def claimedCancellation (s : CancelSettlement) : Bool :=
  match s.claim with
  | some .cancelled => true
  | _               => false

/-- Take a terminal publication out of the state, if the cancellation's cleanup has reached terminal: the
claim won, the batch is closed and taken, the pre-settlement phase finished, every accepted slot is accounted,
and nothing was published yet. The observers, cell-settlement thunk and parked waiters leave shared state with it.
`runPublication` stores the stable result after observers and cell settlement run; waiter delivery follows that
store and cannot change the result an accessor reads. -/
private def publishLocked (s : CancelSettlement) : Option (CleanupPublish × CancelSettlement) :=
  if s.settled.isNone && claimedCancellation s && !s.cleanup.batchOpen
      && s.cleanup.takeCount > 0 && s.cleanup.phaseDone
      && s.cleanup.slots.isEmpty && s.cleanup.published.isNone then
    some (⟨s.observers, s.cleanup.settle, s.cleanup.waiters, aggregate s.cleanup⟩,
      { s with
        settled := some .cancelled
        observers := []
        cleanup := { s.cleanup with
          settle := none
          waiters := [] } })
  else
    none

/-- Run terminal publication outside the lock: terminal settlement observers, then the task cell's settlement,
then store the stable cleanup result, then deliver parked cleanup-result waiters. The first observer or settlement
failure overrides the provisional aggregate in the stored result. Waiter-delivery failures happen after that
store and do not change it, but the first observer, settlement, or waiter-delivery failure is returned to the
cancellation caller. A failure neither undoes publication nor skips the remaining work. -/
private def runPublication (c : Cancel) (p : CleanupPublish) : IO (Option IO.Error) := do
  match Cancel.lifecycle? c with
  | some lc => lc.noteSettle
  | none => pure ()
  let mut failure : Option IO.Error := none
  for (_, f) in p.observers do
    try
      f .cancelled
    catch e =>
      if failure.isNone then failure := some e
  match p.settle with
  | some act =>
      try
        act
      catch e =>
        if failure.isNone then failure := some e
  | none => pure ()
  let result : Except IO.Error Unit :=
    match failure with
    | some e => .error e
    | none   => p.provisional
  -- Store the stable result and take the waiters that arrived while the observers ran, in one critical
  -- section: a waiter is either taken here for delivery below or observes the stored result.
  let late ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    let ws := s.cleanup.waiters
    set { s with cleanup := { s.cleanup with published := some result, waiters := [] } }
    return ws
  for w in p.waiters ++ late do
    try
      w.run result
    catch e =>
      if failure.isNone then failure := some e
  pure failure

/-- Run the terminal observers recorded with a settlement, in registration order, and return the first failure.
A failing observer neither undoes the settlement nor skips the remaining observers. -/
private def runSettlementObservers (observers : List (Nat × (Settlement → IO Unit)))
    (o : Settlement) : IO (Option IO.Error) := do
  let mut failure : Option IO.Error := none
  for (_, f) in observers do
    try
      f o
    catch e =>
      if failure.isNone then failure := some e
  pure failure

/-- Clear a commit point's `.completed` reservation exactly once, after its cell publisher has run. -/
private def clearCompletedReservation (c : Cancel) : IO Unit :=
  (Cancel.toImpl c).settlement.atomically do
    let s ← get
    if s.completedReserved then
      set { s with completedReserved := false }

/-- **Whether an admitted `.completed` settlement still owns this token's outcome.** `true` from the commit
point's `reserveCompleted` until `settleCompleted` has run `Join.resolveFirst?` and cleared the reservation —
immediately when no counted cleanup slot remains, or from the deferred publisher the last slot drains. An
outstanding deferred publisher (`deferredCompletedDelivery?`) or one being drained (`completedDeliveryRunning`)
is the deferred form of the same reservation; listing them keeps the answer stable across the take and the
clear, so no item is skipped in the window where the reservation has been handed to its publisher. -/
private def completedCommitment (c : Cancel) : IO Bool :=
  (Cancel.toImpl c).settlement.atomically do
    let s ← get
    return s.completedReserved || s.deferredCompletedDelivery?.isSome || s.completedDeliveryRunning

/-- The lock-time decision of one completion attempt: the observers it took, or a loss/deferral. -/
private inductive CompletedDecision where
  | lost
  | observers (clearReservation : Bool) (observers : List (Nat × (Settlement → IO Unit)))
  | deferred

/-- What a completion's settlement attempt decided. -/
private inductive CompletedDelivery where
  /-- The outcome was already settled (or another completion owns it): this completion writes nothing. -/
  | lost
  /-- The completion owns the outcome and its observers have run; the caller writes the cell. `clearReservation`
  is `true` only when this completion released a `.completed` reservation, whose record must be cleared after the
  cell publisher; an ordinary first-wins completion has installed no reservation to clear. -/
  | publish (failure : Option IO.Error) (clearReservation : Bool)
  /-- The completion owns the outcome but a counted cleanup slot remains: the cell publisher is queued until the
  last slot is accounted. -/
  | deferred

/-- **Settle `.completed`, deferring the cell behind a reserved completion's cleanup barrier.** A reserved
completion is the only writer, but it may still have counted cleanup slots outstanding. With no slot left it
behaves exactly like a winning `settle`: the settlement is recorded first-wins, its observers run, and the caller
writes the cell. With slots outstanding it stores the cell publisher and returns `deferred`; the slot accounting
(`completeSlot`) drains it. A token without a reservation keeps the immediate first-wins behaviour. -/
private def settleCompletedOrDefer (c : Cancel) (publish : IO Unit) : IO CompletedDelivery := do
  let decision ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    if s.settled.isSome then return CompletedDecision.lost
    if s.deferredCompletedDelivery?.isSome || s.completedDeliveryRunning then
      -- Another completion already owns this outcome; first-wins, and its queued publisher writes the cell.
      return CompletedDecision.lost
    let take (s : CancelSettlement) : CancelSettlement :=
      let receipts := s.cleanup.receipts.map fun p =>
        (p.1,
          match p.2 with
          | .unowned r => .ownedOrdinary r
          | r          => r)
      { s with
        settled := some .completed
        observers := []
        cleanup := { s.cleanup with receipts := receipts } }
    if s.completedReserved then
      if !s.cleanup.slots.isEmpty then
        set { s with deferredCompletedDelivery? := some publish }
        return CompletedDecision.deferred
      else
        set (take s)
        return CompletedDecision.observers true s.observers
    else
      let owned :=
        match s.claim with
        | some .cancelled => false
        | _               => s.cleanup.slots.isEmpty
      if !owned then return CompletedDecision.lost
      set (take s)
      return CompletedDecision.observers false s.observers
  match decision with
  | .lost => return .lost
  | .observers clearReservation observers => do
      match Cancel.lifecycle? c with
      | some lc => lc.noteSettle
      | none => pure ()
      return .publish (← runSettlementObservers observers .completed) clearReservation
  | .deferred => return .deferred

/-- **Deliver the reserved completion whose publisher was taken atomically.** The publisher and its running
marker were taken in the settlement lock that removed the last counted slot (`completeLocked`), so there is no
claim here to race another writer with: this call only takes the settlement and observers under a short lock,
then runs them and the publisher outside it. A counted slot registered before that take requeues the delivery
for that slot's accounting; the running marker clears only after the publisher has run. -/
private def drainDeferredCompleted (c : Cancel) (publish : IO Unit) : IO (Option IO.Error) := do
  let taken? ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    if s.settled.isSome then
      -- The outcome was already written by a first winner; this delivery writes nothing.
      set { s with deferredCompletedDelivery? := none, completedDeliveryRunning := false }
      return (none : Option (List (Nat × (Settlement → IO Unit))))
    if !s.cleanup.slots.isEmpty then
      -- A counted slot arrived before the publish: requeue it for that slot's own accounting.
      set { s with deferredCompletedDelivery? := some publish, completedDeliveryRunning := false }
      return none
    let receipts := s.cleanup.receipts.map fun p =>
      (p.1,
        match p.2 with
        | .unowned r => .ownedOrdinary r
        | r          => r)
    set { s with
      settled := some .completed
      observers := []
      cleanup := { s.cleanup with receipts := receipts } }
    return (some s.observers)
  match taken? with
  | none => pure none
  | some observers => do
      match Cancel.lifecycle? c with
      | some lc => lc.noteSettle
      | none => pure ()
      let observerFailure ← runSettlementObservers observers .completed
      let publishFailure ←
        try
          publish
          pure (none : Option IO.Error)
        catch e => pure (some e)
      (Cancel.toImpl c).settlement.atomically do
        modify fun s =>
          { s with deferredCompletedDelivery? := none, completedDeliveryRunning := false }
      match observerFailure, publishFailure with
      | some e, _ => pure (some e)
      | none, f   => pure f

/-- Account one accepted slot exactly once. An ordinary slot records its outcome as unowned before accounting;
a cancellation-owned slot contributes its runner result without a receipt. A late ordinary record captured by
the take is added to the batch receipt at the take, not here. Returns the new state, any publication the
accounting terminalized, and — in the same critical section in which the last counted slot drains — a queued
reserved completion's cell publisher, taken with its running marker so no other writer can interpose between the
last accounting and the publish. -/
private def completeLocked (s : CancelSettlement) (id : Nat) (r : Except IO.Error Unit)
    (ordinary : Bool) : CancelSettlement × Option CleanupPublish × Option (IO Unit) :=
  if !s.cleanup.slots.contains id then (s, none, none) else
    let c0 := s.cleanup
    let c1 := { c0 with slots := c0.slots.erase id, accounted := c0.accounted ++ [id] }
    let c2 :=
      if ordinary then
        let c :=
          match receiptOf c1 id with
          | .absent => withReceipt c1 id (.unowned r)
          | _       => c1
        if claimedCancellation s && c.takeCount == 0 && c.adoptObservedAbsent.contains id then
          { c with preTakeRecorded := c.preTakeRecorded ++ [(id, r)] }
        else
          c
      else
        c1
    let c3 :=
      if claimedCancellation s && !(hasContribution c2 id) then
        { c2 with batchResults := c2.batchResults ++ [(id, r)] }
      else
        c2
    let s3 := { s with cleanup := c3 }
    let (s4, publication?) :=
      match publishLocked s3 with
      | some (p, s5) => (s5, some p)
      | none         => (s3, none)
    -- The take is part of this same settlement lock: the last slot's accounting and the hand-off of the
    -- queued cell publisher cannot be separated by another writer. A slot registered after this section sees
    -- the running marker and refuses the deferred delivery's reservation claim path (and `settle` below
    -- refuses too), while a slot registered before it is already in `slots` here and keeps the delivery queued.
    let (s5, deferred?) :=
      if s4.settled.isNone && !s4.completedDeliveryRunning && s4.cleanup.slots.isEmpty then
        match s4.deferredCompletedDelivery? with
        | some publish =>
            ({ s4 with deferredCompletedDelivery? := none, completedDeliveryRunning := true }, some publish)
        | none => (s4, none)
      else
        (s4, none)
    (s5, publication?, deferred?)

/-- **The accounted cleanup runner's completion.** Accounting is one critical section; the publication it
terminalizes runs outside it. -/
private def completeSlot (c : Cancel) (id : Nat) (r : Except IO.Error Unit)
    (ordinary : Bool) : IO (Option IO.Error) := do
  let (p?, deferred?) ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    let (s', p?, deferred?) := completeLocked s id r ordinary
    set s'
    return (p?, deferred?)
  let publication ←
    match p? with
    | some p => runPublication c p
    | none   => pure none
  -- The publisher taken under the settlement lock is invoked here, outside it; a slot that arrived in the
  -- meantime requeues rather than publishing. The first failure keeps its identity.
  let deferred ←
    match deferred? with
    | some publish => drainDeferredCompleted c publish
    | none         => pure none
  match publication, deferred with
  | some e, _ => pure (some e)
  | none, d   => pure d

/-- **Dispatch one accepted finalizer exactly once.** The completion is guarded, so a callback that runs and a
synchronous throw both account the slot once and never twice; a throw before delivery becomes the slot's
outcome. -/
private def dispatchSlot (c : Cancel) (entry : CleanupEntry)
    (onDone : Except IO.Error Unit → IO Unit) : IO Unit := do
  let guard ← IO.mkRef false
  let complete (r : Except IO.Error Unit) : IO Unit := do
    let first ← guard.modifyGet fun b => (true, !b)
    if first then
      let failure ←
        completeSlot c entry.id r
          (match entry.slot with
           | .ordinary => true
           | _         => false)
      try
        onDone r
      catch _ => pure ()
      match failure with
      | some e => throw e
      | none   => pure ()
  try
    entry.start complete
  catch e =>
    try complete (.error e) catch _ => pure ()

/-- The batch take: snapshot every still-open, unaccepted entry, count and close atomically, and capture the
late unowned receipts recorded since the claim. -/
private def takeLocked (s : CancelSettlement) : Option (List CleanupEntry × CancelSettlement) :=
  if claimedCancellation s && s.cleanup.batchOpen then
    let eligible := s.cleanup.entries.filter fun e =>
      match e.slot with
      | .unclaimed => !(s.cleanup.slots.contains e.id) && !(s.cleanup.accounted.contains e.id)
      | _          => false
    let ids := eligible.map (fun e => e.id)
    let captures := s.cleanup.preTakeRecorded.filter fun p =>
      (match receiptOf s.cleanup p.1 with
       | .unowned _ => true
       | _          => false)
      && !(s.cleanup.batchReceipt.any (fun q => q.1 == p.1))
    some (eligible,
      { s with cleanup := { s.cleanup with
          entries := s.cleanup.entries.map fun e =>
            if ids.contains e.id then { e with slot := .cancellation } else e
          slots := s.cleanup.slots ++ ids
          batchReceipt := s.cleanup.batchReceipt ++ captures
          batchOpen := false
          takeCount := s.cleanup.takeCount + 1 } })
  else
    none

/-- **Claim the cancellation outcome and adopt the unowned receipts already recorded**, atomically with taking
the reservation. Returns whether this call won; a completion or another cancellation that got there first makes
it a loser that runs no phase and writes nothing. The cell settlement is a thunk because its pushed value is
the caller's and its type is not the token's. -/
private def claimCancellation (c : Cancel) (settle after : IO Unit) : IO Bool :=
  (Cancel.toImpl c).settlement.atomically do
    let s ← get
    if s.settled.isSome || s.claim.isSome || s.completedReserved then return false
    let receipts := s.cleanup.receipts.map fun p =>
      (p.1,
        match p.2 with
        | .unowned r => .ownedCancellation r
        | r          => r)
    let observedAbsent := (s.cleanup.entries.filter fun e =>
      match receiptOf s.cleanup e.id with
      | .absent => true
      | _       => false).map (fun e => e.id)
    set { s with
      claim := some .cancelled
      cleanup := { s.cleanup with
        batchOpen := true
        settle := some settle
        after := some after
        receipts := receipts
        adoptObservedAbsent := observedAbsent } }
    return true

/-- **Reserve `.completed` at a commit point and retire the caller's own cleanup slot.** A native commit that
cannot be undone (an adopted connection whose old handle is already being closed) must not be turned into the
caller's cancellation value: from the commit on, completion is the only writer. The reservation refuses every later
`Task.cancel` (`claimCancellation` consults `completedReserved`) and takes over an in-flight `.cancelled` claim —
clearing its cell-write thunk and taking its terminal action, so that action runs exactly once instead of being lost
with the suppressed publication. When `slot` names a counted cleanup slot, the slot is retired here as succeeded in
the same critical section, so the reservation does not bypass the counted-slot barrier: every other outstanding
slot still blocks a completed settlement.

Returns `(won, afterFailure, deferredFailure)`. `won` is `false` when the token was already settled. The taken-over
cancellation `after` action and the deferred completed-cell publisher (when the retired slot was the last one the
queued completion waited for) are run here, each caught independently: one throwing does not skip the other, and
neither replaces a failure the other records. The caller reports them without replacing a primary continuation
error.

This is an internal cross-module implementation helper — the settlement bridge `Io.rehome` calls at its native
commit point — not supported consumer-facing API; its shape carries no downstream stability guarantee.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def reserveCompleted (c : Cancel) (slot : Option Nat) : IO (Bool × Option IO.Error × Option IO.Error) := do
  let (won, after?, deferred?) ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    if s.settled.isSome then return (false, none, none)
    if s.completedReserved then return (true, none, none)
    -- Take the cancellation's terminal action before clearing its claim, so it runs once outside this lock.
    let after? := s.cleanup.after
    let s0 : CancelSettlement := { s with
      completedReserved := true
      claim := none
      cleanup := { s.cleanup with settle := none, after := none } }
    let (s1, deferred?) :=
      match slot with
      | some id =>
          if s0.cleanup.slots.contains id then
            let ordinary :=
              match s0.cleanup.entries.find? (fun (e : CleanupEntry) => e.id == id) with
              | some e => match e.slot with
                          | .ordinary => true
                          | _         => false
              | none => false
            -- Retiring this slot is the last accounting: if a queued publisher was already waiting on it, it
            -- is taken in the same section and delivered below.
            let (s1, _, deferred?) := completeLocked s0 id (.ok ()) ordinary
            (s1, deferred?)
          else (s0, none)
      | none => (s0, none)
    set s1
    return (true, after?, deferred?)
  -- Both terminal actions a commit point takes over are run here, each caught independently: the reservation
  -- itself has already been recorded, so a throwing `after` must not skip the deferred publisher (or vice
  -- versa), and the caller receives both failures instead of losing one to the other.
  let afterFailure ←
    try
      match after? with
      | some act => act
      | none     => pure ()
      pure (none : Option IO.Error)
    catch e => pure (some e)
  let deferredFailure ←
    try
      match deferred? with
      | some publish => drainDeferredCompleted c publish
      | none         => pure none
    catch e => pure (some e)
  return (won, afterFailure, deferredFailure)

/-- **Settle a token first-wins** — the finalizer for an outcome its writer owns. `.completed` wins only while no
outcome reservation or prior settlement exists and no counted cleanup slot remains outstanding, so completion
cannot overtake a reserved cancellation or pending cleanup. A winning completion takes every unowned receipt
into ordinary ownership. The first call to win records the outcome and runs every observer
registered for it; a later call, or one whose outcome another writer reserved, is a loser and runs nothing, and the
cell `Join.resolveFirst?` writes is therefore written by exactly one writer. Returns whether this call won,
together with the first observer failure — a failing observer neither undoes the settlement nor skips the
remaining observers, so the caller can rethrow it once the settlement it observed is complete.

The cancellation outcome is finalized by the cleanup publication (`publishIfTerminal`), not here: it is
withheld until the pre-settlement phase is done and every counted slot is accounted.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def settle (c : Cancel) (o : Settlement) : IO (Bool × Option IO.Error) := do
  let observers? ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    match s.settled with
    | some _ => return none
    | none =>
        let owned :=
          match o with
          | .cancelled => false
          | .completed =>
              -- A committed computation retires its own slot under the reservation, so only a competing
              -- cancellation (which can never hold `completedReserved`) and other outstanding slots block it.
              -- A reserved completion whose cell publisher is queued or being delivered already owns the
              -- outcome: taking it here would write a second cell and make the deferred publisher discard
              -- itself. This check runs under the same lock the deferred take uses.
              match s.claim with
              | some .cancelled => false
              | _               =>
                  s.cleanup.slots.isEmpty && s.deferredCompletedDelivery?.isNone
                    && !s.completedDeliveryRunning
        if !owned then return none
        let receipts := s.cleanup.receipts.map fun p =>
          (p.1,
            match p.2 with
            | .unowned r => .ownedOrdinary r
            | r          => r)
        set { s with
          settled := some o
          observers := []
          cleanup := { s.cleanup with receipts := receipts } }
        return some s.observers
  match observers? with
  | none => return (false, none)
  | some observers => do
      match Cancel.lifecycle? c with
      | some lc => lc.noteSettle
      | none => pure ()
      return (true, ← runSettlementObservers observers o)

/-- **Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def set (c : Cancel) : BaseIO Unit :=
  LeanIn.Runtime.AtomicUInt64.storeRelease (Cancel.toImpl c).flag 1

/-- **Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def isSet (c : Cancel) : BaseIO Bool := do
  return (← LeanIn.Runtime.AtomicUInt64.loadAcquire (Cancel.toImpl c).flag) == 1

/-- Remove the wait registration for `id` from a newest-first list, returning the remaining list, or `none`
when no entry carries that id. Dropping the head releases its tail without rebuilding it, and an absent id
allocates nothing and reports no change. -/
private def removeWaitNode (id : Nat) : WaitNode → Option WaitNode
  | .nil => none
  | .cons headId act next =>
      if headId == id then
        some next
      else
        match removeWaitNode id next with
        | none => none
        | some next' => some (.cons headId act next')

private def waitActionsOldestFirstAcc : WaitNode → List (IO Unit) → List (IO Unit)
  | .nil, acc => acc
  | .cons _ act next, acc => waitActionsOldestFirstAcc next (act :: acc)

/-- The actions of a newest-first wait list in registration order (oldest first). -/
private def waitActionsOldestFirst (node : WaitNode) : List (IO Unit) :=
  waitActionsOldestFirstAcc node []

/-- **Register a cancellation wait on a token.** Returns `some id` when the wait was registered before
cancellation; `none` when the token was already set or a cancellation drain observed it during registration, in
which case `act` ran once on this thread. `act` runs at most once: either from the cancellation drain or from an
overlapping registration's recheck, never both.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def watch (c : Cancel) (act : IO Unit) : IO (Option Nat) := do
  if ← c.isSet then
    act
    return none
  let ci := Cancel.toImpl c
  let registered ← ci.waits.atomically do
    let st ← get
    if st.draining then return (none : Option Nat)
    let id := st.nextId
    -- Prepend: one node without copying the table; the drain reverses back to registration order.
    StateRefT'.set { st with nextId := id + 1, waiters := WaitNode.cons id act st.waiters }
    return some id
  match registered with
  | none =>
      act
      return none
  | some id =>
      if !(← c.isSet) then return (some id)
      -- Recheck after publishing: a cancellation may have set the token and drained, or missed, this entry.
      let tookMine ← ci.waits.atomically do
        let st ← get
        match removeWaitNode id st.waiters with
        | none => return false
        | some waiters' =>
            StateRefT'.set { st with waiters := waiters' }
            return true
      if tookMine then act
      return none

/-- **Remove one registered cancellation wait.** Only that id for that token is removed; a token's ids are
private to its own table, so another token's registration is untouched. The common case — the matching entry at
the head — releases the tail without walking or copying the list.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def unwatch (c : Cancel) (id : Nat) : IO Unit :=
  (Cancel.toImpl c).waits.atomically do
    let st ← get
    match removeWaitNode id st.waiters with
    | none => pure ()
    | some waiters' =>
        StateRefT'.set { st with waiters := waiters' }

/-- Take and run every registered wait exactly once, returning the first failure without stopping the rest. A
second call is a no-op because `draining` latches the first drain. -/
private def drainWaitActions (c : Cancel) : IO (Option IO.Error) := do
  let ws ← (Cancel.toImpl c).waits.atomically do
    let st ← get
    if st.draining then return WaitNode.nil
    StateRefT'.set { st with draining := true, waiters := WaitNode.nil }
    return st.waiters
  let mut failure : Option IO.Error := none
  for act in waitActionsOldestFirst ws do
    try
      act
    catch e =>
      if failure.isNone then failure := some e
  return failure

/-- **Set the token and drain its registered waits exactly once (idempotent).** Used for child or per-effect
tokens driven by cancellation, where the token's waits are the whole cancellation registration.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def cancel (c : Cancel) : IO Unit := do
  c.set
  match ← drainWaitActions c with
  | some e => throw e
  | none   => pure ()

/-- **The step-failure handler this token carries**, or `none` for every ordinary token. Fixed at minting, so
this is a plain read with no lock and no allocation. -/
private def stepFailure? (c : Cancel) : Option (IO.Error → IO Unit) := (Cancel.toImpl c).stepFailure

/-- internal: **Register a finalizer on a task token.** `start` receives the completion to call with the finalizer's
outcome; it owns the fresh cleanup token and the captured owner routes, so no route type crosses into this
layer. Returns the entry's identity, or `none` when the task already settled and the registration is refused. A
registration that arrives after the cancellation batch closed but before settlement becomes cancellation-owned
and is counted and dispatched immediately, so it cannot fall into a gap between the close and its own dispatch.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def registerCleanup (c : Cancel) (start : (Except IO.Error Unit → IO Unit) → IO Unit) :
    IO (Option Nat) := do
  let decision ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    if s.settled.isSome then return none
    let id := s.cleanup.nextId
    let owned := claimedCancellation s && !s.cleanup.batchOpen
    let entry : CleanupEntry :=
      { id := id, start := start, slot := if owned then .cancellation else .unclaimed }
    modify fun _ => { s with cleanup := { s.cleanup with
      nextId := id + 1
      entries := s.cleanup.entries ++ [entry]
      slots := if owned then s.cleanup.slots ++ [id] else s.cleanup.slots } }
    return some (id, owned)
  match decision with
  | none => return none
  | some (id, owned) =>
      if owned then
        dispatchSlot c { id := id, start := start, slot := .cancellation } (fun _ => pure ())
      return some id

/-- **The pre-settlement phase finished.** Terminal observer release and publication wait on it, but a finalizer
that finishes during the phase already records its outcome and accounts its slot. -/
private def markPhaseDone (c : Cancel) : IO Unit :=
  (Cancel.toImpl c).settlement.atomically do
    let s ← get
    modify fun _ => { s with cleanup := { s.cleanup with phaseDone := true } }

/-- **Publish the cancellation's terminal cleanup result if the protocol reached terminal**, running the
observer release, the task cell's settlement and the parked accessor deliveries outside the token lock. -/
private def publishIfTerminal (c : Cancel) : IO (Option IO.Error) := do
  let p? ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    match publishLocked s with
    | some (p, s') => modify fun _ => s'; return some p
    | none         => return none
  match p? with
  | some p => runPublication c p
  | none   => pure none

/-- **Take the cancellation batch**: one critical section snapshots the eligible open entries, counts them and
closes the gate; the initial cleanup items are then dispatched on their captured owner lanes. Returns the
publication's failure when the batch was already terminal (an empty batch, or every slot already accounted). -/
private def takeCleanups (c : Cancel) : IO (Option IO.Error) := do
  let entries ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    match takeLocked s with
    | some (es, s') => modify fun _ => s'; return es
    | none          => return []
  for e in entries do
    dispatchSlot c e (fun _ => pure ())
  publishIfTerminal c

end Cancel

/-- **One unit of scheduled work**: a step of some computation, ready to run. Named rather than a bare
`IO Unit` so that the executor's item type has an `Inhabited` instance, which the pool's ghost view needs.

A step's re-enqueue route is **not** carried: the worker that fires a step supplies its own route, through the
`Ctx` the runtime builds at fire time, so a computation's children follow the worker that ran the parent. The
route travels as an **index** rather than as a function: `act : (Item → BaseIO Unit) → IO Unit` is a
non-positive occurrence of `Item`, which Lean's kernel refuses, and no wrapper helps because the checker
unfolds definitions — but `Nat → IO Unit` is positive, so the action takes the firing worker's index and reads
the route from it. A *root* builds `Item.ofIndexed`, whose action supplies the firing worker's own route, and a
continuation another worker delivers is `Item.ofDeferred`, whose action re-binds the waiting computation's
context at the index it is fired with. Only `Item.ofAction`, whose action ignores the index, keeps a step
whose fire never re-routes it. -/
structure Item where
  /-- The token of the computation this step belongs to, or `none` for a step no cancellation reaches — the
  driver's, or one submitted straight to an executor. -/
  cancel : Option Cancel
  /-- One firing of this step, with the index of the worker that fires it. -/
  act : Nat → IO Unit

instance : Inhabited Item := ⟨⟨none, fun _ => pure ()⟩⟩

/-- **This step, stamped with a token if it does not have one.**

A step built inside a computation is bare, so the first stamping function it meets is its own computation's, and
the ones it meets afterwards leave it alone. That ordering is what gives the identities: an item a computation
enqueues belongs to that computation, and an item it hands to its parent's function keeps the inner token. -/
def Item.stamp (it : Item) (c : Cancel) : Item :=
  match it.cancel with
  | some _ => it
  | none   => { it with cancel := some c }

/-- **A step whose action ignores the firing worker's index**, for a step that needs no route: a caller's own
cost measurement, or a step that carries everything it uses. A continuation another worker delivers cannot use
this shape — it uses `Item.ofDeferred`, whose action reads the route at the index it is fired with. -/
def Item.ofAction (act : IO Unit) : Item := ⟨none, fun _ => act⟩

/-- **A step whose action receives the firing worker's index** — the shape a root builds, so the computation
it starts reads the firing worker's route and its children follow the worker that ran the parent. -/
def Item.ofIndexed (cancel : Option Cancel) (f : Nat → IO Unit) : Item := ⟨cancel, f⟩

/-- **Whether this step is cancelled.**
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Item.cancelled (it : Item) : IO Bool :=
  match it.cancel with
  | some c => c.isSet
  | none   => return false

/-- **Run a step on a carrier with index `i`.** The check is here, at the one place every carrier runs a
step through, so a cancelled computation's steps are skipped whether they were enqueued before the
cancellation or after it — the difference between this and a flag the computation itself has to poll.
Skipping is not running a no-op: nothing of the computation executes.

The one exception is a step of a token whose admitted completion still owns the outcome: a commit point
reserved `.completed`, so cancellation can no longer decide what the cell says, and the item may be the only
path that reaches `Task.settleCompleted` and its `Join.resolveFirst?`. Such a step runs despite the flag,
while a token with no such reservation keeps the ordinary skip. The index is the firing worker's, and it is
what an `ofIndexed` root reads its route from.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Item.fireWith (it : Item) (i : Nat) : IO Unit := do
  match it.cancel with
  | none => pure ()
  | some c =>
      if ← c.isSet then
        unless ← Cancel.completedCommitment c do
          return
  -- The handler is a fixed field of the item's token, read only once a step has actually thrown and with no
  -- lock: an ordinary token carries none, so its failure rethrows unchanged to the carrier that fired the
  -- step. A guarded token — a finalizer's cleanup token or an awaited operation's context token — carries one,
  -- and then the token's cancellation flag is set first — marking it cancelled so the token's steps still
  -- queued behind the failing one are skipped instead of running further work after the failure — and the
  -- handler runs after that release store.
  try it.act i
  catch e =>
    match it.cancel with
    | none => throw e
    | some c =>
        match Cancel.stepFailure? c with
        | none          => throw e
        | some handler  => Cancel.set c; handler e

/-- **Run a step on the driver's worker.** The index is worker `0`'s, the calling thread the driver runs on.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Item.fire (it : Item) : IO Unit := it.fireWith 0

/-- **What a computation carries ambiently, and its children inherit.** A request id, a deadline and a tracing
context — the values a log line or a deadline check reads without every signature between them gaining a
parameter. Nothing in the task layer or the runtime reads these fields: the runtime schedules, and a caller's log
line or a caller's deadline check reads them. `traceContext` is the typed W3C trace context; `trace` is the
legacy string field kept for compatibility.

A typed record rather than a heterogeneous store keyed by name: a reader and a writer of a key agree by type
rather than by convention, and the value is one immutable copy a child takes at its spawn site rather than a map
behind a second lock. -/
structure Local where
  /-- The request this computation belongs to, or zero for none. -/
  requestId : Nat := 0
  /-- An absolute monotonic-nanosecond instant, or none. Nothing here reads it; W13's clock decides it. -/
  deadline : Option Nat := none
  /-- Legacy tracing context: the one string a log line quotes. Deprecated in favor of `traceContext`; readers
  prefer `traceContext` when it is non-absent and fall back to this legacy `trace` string only when
  `traceContext` is absent. LeanIn itself reads neither field. -/
  trace : String := ""
  /-- The typed W3C trace context; absent when both its trace id halves and its span id are zero, even if its
  flags or `traceState` are non-zero. Readers prefer this over the legacy `trace` string when it is
  non-absent. LeanIn itself does not read it. -/
  traceContext : TraceContext := {}

/-- **The identity state a context fires under**, keyed by firing index. Opaque: the type name is public only
because the context's public field and default name it, while its constructor and both fields are private — so a
context stores the current worker identity and the lookup without exposing either, and no settlement operation is
reachable through it. The only readers on a context are `Ctx.matchesCurrentOwnerStop` and
`Ctx.currentOwnerLane?`. `Ctx.at` builds it from the runtime's worker-identity lookup. -/
structure Ctx.OwnerState where
  private mk ::
  /-- The worker-identity lookup for each firing index; never projected out of this structure. -/
  private lookup : Nat → Option Sched.Executor.WorkerId
  /-- The worker identity of the lane currently firing; never projected out of this structure. -/
  private current : Option Sched.Executor.WorkerId

/-- **What a step is given**: its own cancellation token, and how to schedule an item — never a route that was
resolved before the step ran.

`resume` is the **local** route of the worker firing this step: that worker's own queue, which only that worker
may push into — the model's `pushLocal` premise (`docs/interface.md`'s obligation table). `routeAt` is the
runtime's route *table* — `routeAt n` is worker `n`'s own queue — and it is why a context is not a route: a
continuation another worker resolves is delivered as an item whose action reads the table at the index it is
*fired* with (`Item.ofDeferred`, `Ctx.rebind`), so a step's re-enqueue takes the route of the worker that fires
it and no continuation holds a route that was resolved before it ran.

`ownerWake` is the **recorded-owner route**: the runtime's foreign-safe push into a worker's pinned lane, held
as a table indexed by the target so a delivery may wake the recorded owner from a thread that does not own it.
`Ctx.rebind` keeps the table and moves the identity, and the firing index selects the lane, exactly as it
selects `routeAt`'s route; a Channel waiter captures `Ctx.ownerWake?` when it registers and a wake then
delivers its retry to that owner. It is not `routeAt` (placement, and no wake is owed), not `resumeShared` (the
global inject), and never the owner-only pinned verb: a foreign push must be able to land on a parked carrier.
A context built outside the runtime records no owner, so it holds `none` and a waiter registered under it keeps
the caller/shared fallback.

`resumeShared` is the **shared** route — the inject, whose push unparks a waiter — for a delivery made from a
thread that is not the owning carrier: the two seam completions (`Runtime/Leaf.lean`'s leaf continuations and
`Runtime/Blocking.lean`'s blocking completion), each of which runs on whichever thread completed the leaf or
job. `«local»` is the ambient context, inherited by a spawned child from its parent.

Both travel together and mean the same thing — the computation is what a cancellation stops and what a
registration belongs to — so they are one parameter rather than two. The token being a *field* here is what lets a
leaf await attribute its registration to the computation that is waiting, which is the difference between a
registry that can be retired and one that can only grow.

No route field has a default, so every construction site states all of them and the route rule is a reviewed
line rather than a silent omission. The worker fields and the identity-state field have defaults —
`worker := 0`, `workerKnown := false`, `ownerState := none` — because synthetic contexts exist outside the
runtime; a default index is explicitly *not* an identity, so such a context reads as unknown and every delivery
from it takes the foreign path. The executor token has no default: `Ctx.at` requires the minted token and stores
`some`, `Ctx.rebind` keeps it while the firing lane moves, and `Ctx.unbound` plus synthetic contexts explicitly
store `none`, so an owner check that needs a stable identity refuses rather than falling back to an index.
Runtime code populates and rebinds an identity through `Ctx.at` and `Ctx.rebind`, but `worker` and `workerKnown`
are public writable fields: what they hold is scheduling metadata a caller can forge, not proof of the caller's
identity. `executorToken` is the opaque executor identity beside them and `ownerState` is the opaque identity
state built from it through `Ctx.at`'s identity-only lookup at the firing index; the state holds the current
lane's identity and the lookup a rebind reads. Its type has a private constructor and no projections, and the
identity is kept *separate* from the optional settlement `ownerStop` and carries no register/commit, so it is
never an alternate settlement route. A caller can put a token it holds into a context, but cannot derive one
from a worker index, so an owner-only operation compares the identity state through
`Ctx.matchesCurrentOwnerStop` rather than treating the index as a capability. -/
structure Ctx where
  /-- The token of the computation this step belongs to. -/
  cancel : Cancel
  /-- The local route of the worker firing this step: that worker's own queue. **Owner-only.** -/
  resume : Item → BaseIO Unit
  /-- The runtime's route table: `routeAt n` is worker `n`'s own queue. A continuation deferred to another
  worker reads its route here, at the index it is fired with. -/
  routeAt : Nat → Item → BaseIO Unit
  /-- The **shared** route: the inject, whose push unparks a waiter. The named non-step completions — the two
  seam completions above, the harness clock's fire, `Runtime.Handle.spawn`, and the runtime's root pushes —
  take this route, as does a resolution made by a thread that owns no queue. A connection accepted through
  `Runtime.serveGroupCarriers` is the runtime exception: its installed route records the accepting worker and
  the connection's pinned owner and foreign verbs, so its deliveries take that worker's pinned lane instead. -/
  resumeShared : Item → BaseIO Unit
  /-- **The shared route in its reporting form**, when the runtime context was built with one: the same
  destination as `resumeShared`, answering the executor's admission decision. A late delivery reads it so a
  refused enqueue is never reported as delivered; `none` for a context that carries no such route, and for a
  route whose producers only hold the outcome-discarding `resumeShared`. -/
  resumeSharedAdmission : Option (Item → BaseIO Sched.Executor.PinnedAdmission) := none
  /-- **The owner-keyed close hook for a delivery that must settle on its owner's carrier after the close**,
  when the runtime built this context. This is the *settlement* capability and it stays optional, separate from
  the identity state `ownerState`: a capability-less runtime context still names the lane it fires on but cannot
  install a stop settlement. The capability is the whole arbitration and it reports typed
  outcomes: `register` answers the settlement's retirement number while the close is open and `none` once the
  stop has taken its registrations; `commit` answers `accepted` when it retired that registration and queued the
  item on the owner's lane in the same transition, and `refused` once the stop owns the settlement; `cancel`
  retires a live registration that settled another way. Each caller decides its own public settlement from those
  answers - the capability neither raises an error nor appends after the close. `Ctx.at` stores the capability it
  was given; `Ctx.rebind` re-derives it for the worker that fires the step only when it was supplied, from
  `executorToken` and the carried capability, so a step delivered to another worker of the same executor carries
  that worker's capability and a registration on the worker it came from then compares as foreign. `none` for a
  context built outside the runtime, and for one whose recorded token names another executor than the
  capability's. -/
  ownerStop : Option (Sched.Executor.OwnerStop Item) := none
  /-- **The opaque firing identity state**: the identity of the lane currently firing plus the lookup `Ctx.rebind`
  reads at the next firing index, built by `Ctx.at` from the runtime's worker-identity lookup. Its constructor and
  both fields are private, so nothing here exposes an identity value or a settlement operation; read it only
  through `Ctx.currentOwnerLane?` and `Ctx.matchesCurrentOwnerStop`. Public with a default so record literals and
  updates may omit or preserve it; `none` for a context built outside the runtime. -/
  ownerState : Option Ctx.OwnerState := none
  /-- The **recorded-owner route table**: `ownerWake i` is worker `i`'s foreign-safe pinned-lane push, the
  route a delivery takes when it must wake the recorded owner from a thread that may not own it. Indexed by
  the target so `Ctx.rebind` keeps the table and the firing index selects the lane. `none` for a context built
  outside the runtime, which records no owner; **foreign-safe**, never the owner-only verb. The push reports
  the executor's admission decision (`Executor.PinnedAdmission`), so a delivery path reads `refused` and stops
  producing for that owner instead of assuming the wake it asked for ran. -/
  ownerWake : Option (Nat → Item → BaseIO Sched.Executor.PinnedAdmission)
  /-- **The stable identity of the executor this context runs on.** `Ctx.at` requires the minted token and
  stores `some`; `Ctx.rebind` keeps it while the firing worker changes; `Ctx.unbound` and synthetic contexts
  store `none`. Required, with no default: `ownerState` is built from this token through the runtime's `Ctx.at`
  lookup at the firing index, because worker `0` of one executor is not worker `0` of another. The token's
  representation is opaque, so a caller can pass one on but cannot derive one from the worker index. -/
  executorToken : Option LeanIn.Sched.Executor.OwnerToken
  /-- **The metered executor's lifecycle counter set this context carries**, or `none` for a plain executor,
  `Ctx.unbound`, and synthetic contexts. `Ctx.at` sets it from its lifecycle parameter; `Ctx.rebind` and record
  updates preserve it. -/
  lifecycle : Option Sched.TaskLifecycle := none
  /-- The worker index this context claims, read as a carrier index only when `workerKnown` is true. `Ctx.at`
  sets it at the firing index and `Ctx.rebind` moves it to the worker that fires the step, so a computation's
  scheduling identity follows the worker that ran it rather than the worker that created it. It is scheduling
  metadata, not proof of the caller: an owner-only operation compares the identity state through
  `Ctx.matchesCurrentOwnerStop`, for this same firing worker and the token's runtime lookup. -/
  worker : Nat := 0
  /-- Whether this context claims a carrier identity. `Ctx.at` sets it and `Ctx.rebind` keeps it; a synthetic
  context built outside the runtime leaves it `false`, which a delivery path reads as "unknown caller" and
  treats as foreign. That is the difference between a step that may take the owner's pinned verb and one that
  must take the foreign verb, and it is stated separately from `worker` because a default index is not
  evidence of an identity. Both fields are writable, so a caller can set either to any value: the pair is
  scheduling metadata, not a capability. -/
  workerKnown : Bool := false
  /-- The ambient context, inherited by a spawned child from its parent. -/
  «local» : Local

/-- **The worker this context claims, when `workerKnown` is true.** `none` for a context that claims no
identity, which no delivery may treat as an owner; a `some` answer is the field's scheduling hint, not proof
of the caller. -/
def Ctx.worker? (c : Ctx) : Option Nat := if c.workerKnown then some c.worker else none

/-- **The foreign-safe wake route for the owner this context records**, or `none` when it records none: an
unknown identity and a context built outside the runtime both answer `none`, and a waiter registered under
such a context keeps its operation's caller/shared fallback. The target is the recorded worker, so a rebound
context asks for the lane of the worker that will run the retry. The route reports the executor's admission
decision: `refused` means the recorded owner's executor has stopped accepting pinned work, so the delivery has
no carrier left to run it. -/
def Ctx.ownerWake? (c : Ctx) : Option (Item → BaseIO Sched.Executor.PinnedAdmission) :=
  match c.worker? with
  | some i => c.ownerWake.map (fun route => route i)
  | none   => none

/-- **The settlement capability for the worker a context fires on**, re-derived from the capability the context
carries and the executor token it records. `none` when no capability was supplied, or when the token does not
name the executor the capability was minted by: a context is never handed a settlement capability for an
executor it does not run on, and a context carrying none stays without one. The firing index is normalized by
the capability (`OwnerStop.atWorker`), so it names the same lane `Executor.workerId` names. `Ctx.rebind` is the
only user, so a delivered step settles through the lane that actually fires it. -/
private def settlementOwnerStopAt (token : Option Sched.Executor.OwnerToken)
    (cap : Option (Sched.Executor.OwnerStop Item)) (i : Nat) :
    Option (Sched.Executor.OwnerStop Item) :=
  match token, cap with
  | some t, some c => Sched.Executor.OwnerStop.atWorker c t i
  | _, _ => none

/-- **The context a step runs under when worker `i` fires it**: that worker's own route as the local route, the
runtime's route table beside it, the runtime's foreign-safe owner-wake table, the stable identity of the executor
firing it, and the computation's token and ambient context. The one place the invariant `resume = routeAt i` is
stated for a runtime-built context; it also names worker `i` and the executor token as this step's identity,
builds the opaque `ownerState` from the identity-only lookup it was given (`Runtime.ownerIdentities` in the
runtime), checking that each identity names this context's executor *and* that its normalized worker index is the
key it was looked up under — a forged entry naming another lane is refused, and the check is independent of the
optional settlement capability, so a capability-less context still names the lane it fires on — and records the
current lane's identity beside the lookup a rebind reads. A later `Ctx.rebind` recomputes the current identity
from that lookup for the worker that actually fires the step. It names worker `i` as the owner a waiter asks for
its lane when it registers. The token has no default: a caller that builds a runtime context states which executor
fires it. The settlement capability and the identity lookup are optional; a context built outside the runtime
uses `Ctx.unbound` instead. -/
def Ctx.at (cancel : Cancel) (table : Nat → Item → BaseIO Unit) (shared : Item → BaseIO Unit)
    (ownerWake : Nat → Item → BaseIO Sched.Executor.PinnedAdmission)
    (executorToken : Sched.Executor.OwnerToken) (l : Local) (i : Nat)
    (resumeSharedAdmission : Option (Item → BaseIO Sched.Executor.PinnedAdmission) := none)
    (ownerStop : Option (Sched.Executor.OwnerStop Item) := none)
    (ownerIdentities : Nat → Option Sched.Executor.WorkerId := fun _ => none)
    (lifecycle : Option Sched.TaskLifecycle := none) : Ctx :=
  -- The input is worker identities, not capabilities, so no settlement method is reachable through it. An entry
  -- is accepted only when it names this context's executor *and* its normalized worker index is the firing key it
  -- was looked up under; a forged entry naming another lane leaves that key without an identity. No capability is
  -- minted or re-keyed here, and the state is opaque to consumers.
  let ids : Nat → Option Sched.Executor.WorkerId := fun j =>
    match ownerIdentities j with
    | some w =>
        if Sched.Executor.OwnerToken.same w.token executorToken && w.index == j then some w else none
    | none => none
  let state : Ctx.OwnerState := { lookup := ids, current := ids i }
  { cancel := cancel, resume := table i, routeAt := table, resumeShared := shared,
    resumeSharedAdmission := resumeSharedAdmission, ownerStop := ownerStop,
    ownerState := some state,
    ownerWake := some ownerWake, executorToken := some executorToken, lifecycle := lifecycle,
    «local» := l, worker := i, workerKnown := true }

/-- **The same context, with the local route read for the worker that fires the step about to run.** This is
what makes a route fire-time: the context travels — its token, its ambient context, the route table, the
owner-wake table and the executor's identity — and the route is read here, at the index the item is fired with.
The owner-wake table travels unresolved for the same reason: its index is the firing worker, so a step delivered
to another carrier wakes the owner there. The identity travels the same way: the firing worker becomes the
context's `worker`, a context a runtime built stays known, and the executor token is kept unchanged. The firing
identity is not carried stale: its current identity is recomputed from the stored identity state's lookup at the
actual firing index (`i`), not from `worker`, so the step names the lane it runs on even when the settlement
`ownerStop` is `none`. That settlement capability is re-derived for the firing worker only when it was supplied,
from `executorToken` and the carried capability via `OwnerStop.atWorker`, so a step rebound to another worker of
the same executor carries that worker's capability and an `OwnerStop.same` comparison with a registration on the
original worker reports foreign. A context with no identity state derives no identity. -/
def Ctx.rebind (c : Ctx) (i : Nat) : Ctx :=
  let current : Option Sched.Executor.WorkerId :=
    match c.executorToken with
    | some _ =>
        match c.ownerState with
        | some st => st.lookup i
        | none    => none
    | none => none
  let state : Option Ctx.OwnerState :=
    match c.ownerState with
    | none => none
    | some st =>
        let unchanged :=
          match st.current, current with
          | none, none => true
          | some old, some fresh =>
              Sched.Executor.OwnerToken.same old.token fresh.token && old.index == fresh.index
          | _, _ => false
        -- Reuse the existing identity state and its option when the firing identity is unchanged.
        if unchanged then c.ownerState else some ⟨st.lookup, current⟩
  let ownerStop : Option (Sched.Executor.OwnerStop Item) :=
    match c.ownerStop, c.executorToken with
    | none, _ => none
    | some _, none => none
    | some cap, some token =>
        match current with
        | some id =>
            -- Reuse the carried capability when it already names the firing identity of this executor.
            if Sched.Executor.OwnerToken.same id.token token
                && Sched.Executor.OwnerStop.identifies cap id then
              c.ownerStop
            else
              settlementOwnerStopAt c.executorToken c.ownerStop i
        | none => settlementOwnerStopAt c.executorToken c.ownerStop i
  { c with
    resume := c.routeAt i
    worker := i
    ownerState := state
    ownerStop := ownerStop }

/-- **Whether this context is currently firing on the lane `routeCap` names.** `some true` only when the opaque
current identity belongs to the context's recorded executor, the capability names that same executor and worker,
and the calling thread is registered by the runtime as exactly that lane: an owner origin is a fact about where
the step fires, not about what the context says. `some false` when a current identity exists and any of those
fails — a different or absent executor token, a capability naming another lane, or a calling thread the runtime
did not register as the capability's lane, including a thread outside every driver. `none` when the context
carries no current identity at all; every settlement caller treats `none` as foreign too. The stable token check
prevents a stale identity from overriding a changed or removed executor token. The identity comparison is
`OwnerStop.identifies` against the identity's `WorkerId`, so no settlement capability is projected; the
firing-lane check is `OwnerStop.firesOnRegisteredLane?`, which reads the registration the runtime made for the
calling thread when it entered a lane. A caller-supplied `Ctx.at` identity map therefore cannot forge an owner
origin: it cannot name the thread, and an unregistered thread answers `some false` even when identity and
capability agree. This is the only identity comparison the task boundary exposes: the identity carries no
register/commit, and the settlement route stays `ctx.ownerStop`. A caller may read the optional settlement
`ownerStop` only on `none`, so a known foreign current identity is never overridden by a stale settlement
capability.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Ctx.matchesCurrentOwnerStop (c : Ctx) (routeCap : Sched.Executor.OwnerStop Item) :
    BaseIO (Option Bool) := do
  match c.ownerState with
  | some st =>
      match st.current with
      | some id =>
          match c.executorToken with
          | some token =>
              if Sched.Executor.OwnerToken.same id.token token then
                if Sched.Executor.OwnerStop.identifies routeCap id then
                  -- The identity names the capability's lane, so the runtime's registration for the calling
                  -- thread decides whether this firing really is that lane. A runtime capability used from a
                  -- thread the runtime did not register is foreign: the identity map in the context cannot
                  -- establish the firing thread, so it is never an owner origin.
                  match ← Sched.Executor.OwnerStop.firesOnRegisteredLane? routeCap with
                  | some laneOwned => pure (some laneOwned)
                  | none           => pure (some false)
                else pure (some false)
              else pure (some false)
          | none => pure (some false)
      | none => pure (none)
  | none => pure (none)

/-- **The lane this context is currently firing on**, as the current identity's executor token and normalized
worker index, when the context records an identity whose token is its own recorded executor. `none` when there is
no current identity (a synthetic context, or one built without the lookup) or when the identity names another
executor; a caller may use its own trusted fallback only on `none`, so a writable `worker` index never selects a
native loop while an identity exists. This is the identity alone; an owner-origin settlement asks
`Ctx.matchesCurrentOwnerStop`, which also checks the runtime's registration for the calling thread. The result is
read-only data: it exposes no settlement capability, and it cannot be used to construct an identity. -/
def Ctx.currentOwnerLane? (c : Ctx) : Option (Sched.Executor.OwnerToken × Nat) :=
  match c.ownerState, c.executorToken with
  | some st, some token =>
      match st.current with
      | some w =>
          if Sched.Executor.OwnerToken.same w.token token then some (w.token, w.index) else none
      | none => none
  | _, _ => none

/-- **A context for a thread that owns no worker**: the same push for every route, no owner-wake route, no
executor token, no firing identity state, and no worker identity. A callback that registers
a continuation on behalf of no carrier step uses this, so a delivery path that reads `Ctx.worker?` gets `none`
and takes the foreign verb, an owner check that needs a stable identity refuses, and a waiter that reads
`Ctx.ownerWake?` gets `none` and keeps its caller/shared fallback, rather than trusting a worker index no thread
supplied. -/
def Ctx.unbound (cancel : Cancel) (push : Item → BaseIO Unit) : Ctx :=
  { cancel := cancel, resume := push, routeAt := fun _ => push, resumeShared := push, ownerWake := none,
    executorToken := none, «local» := {}, workerKnown := false }

/-- **A continuation delivered to whichever worker fires it**: the waiting computation's token, and an action
whose context is re-bound at the firing index. The token is the *waiter's* and only the route is the *firer's*
— the distinction `Sync`'s retries turn on, so a retry keeps its own stamp. -/
def Item.ofDeferred (c : Ctx) (act : Ctx → IO Unit) : Item :=
  ⟨some c.cancel, fun i => act (c.rebind i)⟩

namespace Join

/-- **A waiter**: the waiting computation's context — its token and its ambient context, which the delivery
keeps — and what to run when the value arrives, under the context of the worker that runs it. -/
structure Waiter (α : Type) where
  /-- The context of the computation that registered. -/
  ctx : Ctx
  /-- The continuation, run under the context of the worker that fires it. -/
  run : α → Ctx → IO Unit

/-- **The registered waiters of a join cell**, newest first, as a private linked list: one node per
registration carrying the waiting computation's context, its continuation and the cancellation watch that
removes it when the computation is cancelled. The watch registration is encoded in `watchId` rather than an
`Option`: `0` is no watch and `id + 1` is watch `id`, so registration allocates the node and no watch wrapper. -/
private inductive Waiters (α : Type) where
  | nil
  | cons (ctx : Ctx) (run : α → Ctx → IO Unit) (watchId : Nat) (next : Waiters α)

end Join

/-- **The published payload of a join cell.** A native one-shot slot: empty until the resolution that fills it,
and the value never changes afterwards. `joinValueCellNew` allocates it, `joinValuePublish` fills it with a
release compare-exchange, and `joinValueAcquire` reads it with an acquire load.

The cell keeps its own reference to the published value, dropped once by the finalizer when the last Lean value
naming the cell is gone, and a traversal reports the value so marking the cell's graph multi-threaded reaches
it too. It is marked multi-threaded at creation because a handle is handed to other carriers. The waiter list
stays in Lean, behind the mutex beside it: only the already-published value lives in this cell. **Permanence.** A published slot is never replaced: `joinValuePublish` is a release compare-exchange against an empty slot (`c/netuv.c:683-691`), so a losing writer drops its reference and reports `false`; `Join.resolveFirst?`'s rule that a loser never replaces the value rests on that exchange. The model layer proves the analogous permanence for the one-shot descriptor slot of the delivery/route cell (`Model.Cell.publication_permanent`, `LeanIn/Model/Cell.lean:309-311`), not for `Task.Join`. -/
private opaque JoinValueCell (α : Type) : Type

/-- **An empty value cell**, marked multi-threaded at creation. -/
@[extern "np_join_value_cell_new"] private opaque joinValueCellNew : IO (JoinValueCell α)

/-- **Publish `v` into an empty cell**, taking ownership of the reference, and report whether this call
published it. The value and everything it names are marked shared before the release store, so a reader that
observes it on another thread may increment and release it atomically. A cell that already holds a value drops
the reference it was handed and reports `false`; the caller decides whether the losing writer is a defect
(`resolve`) or the first-wins rule (`resolveFirst?`). -/
@[extern "np_join_value_publish"] private opaque joinValuePublish (cell : @& JoinValueCell α) (v : α) :
  IO Bool

/-- **The published value**, with the caller's own reference, or `none` while the cell is empty. An acquire
load: a reader that observes a published value also observes every ordinary write the publisher made before
that release store (N1570 7.17.3p2-p4, 5.1.2.4p10-p11), and no lock is taken. The caller holds the cell for the
duration of the call, so the cell's own reference cannot be dropped between the load and the increment. -/
@[extern "np_join_value_acquire"] private opaque joinValueAcquire (cell : @& JoinValueCell α) :
  IO (Option α)

/-- The representation behind a `Join`: the waiters registered before the value arrived, newest first, and the
one-shot value cell. The mutex orders registration against the drain that delivers the registered waiters; the
value is not in it. Private — a handle exposes neither. -/
private structure JoinImpl (α : Type) where
  /-- The waiters registered before the value arrived. -/
  waiters : Std.Mutex (Join.Waiters α)
  /-- The one published value, empty until the resolution that fills it. -/
  value : JoinValueCell α

/-- The operations behind a join cell, kept in a private spec so the public type has no public eliminator: no
`cases` can reach the waiter mutex or the value cell behind a handle, and no caller can read the value without
the acquire load the operations run. -/
private structure JoinSpec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : JoinImpl α → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → JoinImpl α

private def joinSpecImpl (α : Type) : JoinSpec α where
  ty := JoinImpl α
  ofImpl := id
  toImpl := id

private opaque joinSpec (α : Type) : JoinSpec α := joinSpecImpl α

/-- **The join cell**: what a handle is. The value once there is one, and the continuations left by whoever
awaited it before then.

A value of this type, not a record: the representation is the private spec above, so a holder can hand it to
the operations here but cannot construct one, read its fields, or pattern-match it.

Reading a resolved handle is an acquire load of the published value and takes no lock. The mutex is the
coordination point for *waiters* — registration against the drain that delivers them — because the resolver and
the awaiter can be different threads, and here they usually are: the resolver is whoever finished the task, the
awaiter is a carrier that yielded. -/
def Join (α : Type) : Type := (joinSpec α).ty

private def Join.ofImpl {α : Type} (j : JoinImpl α) : Join α := (joinSpec α).ofImpl j
private def Join.toImpl {α : Type} (j : Join α) : JoinImpl α := (joinSpec α).toImpl j

/-- The waiter list and its lock, for this file's own operations only. -/
private def Join.waiters {α : Type} (j : Join α) : Std.Mutex (Join.Waiters α) :=
  (Join.toImpl j).waiters

/-- The one-shot value cell, for this file's own operations only. -/
private def Join.valueCell {α : Type} (j : Join α) : JoinValueCell α := (Join.toImpl j).value

/-- **An empty cell**: a mutex with no waiters, and a value cell with nothing published.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Join.new : IO (Join α) := do
  let waiters ← Std.Mutex.new (Join.Waiters.nil : Join.Waiters α)
  let value : JoinValueCell α ← joinValueCellNew
  return Join.ofImpl (⟨waiters, value⟩ : JoinImpl α)

/-- **A cell that already holds its value.** Nothing can have registered on it — a waiter exists only after the
cell is handed out — so there is no delivery and no route to state: the value is put in at the construction
rather than by a resolution.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Join.resolved (v : α) : IO (Join α) := do
  let value : JoinValueCell α ← joinValueCellNew
  unless ← joinValuePublish value v do
    throw (IO.userError "Join.resolved: a fresh value cell already held a value")
  let waiters ← Std.Mutex.new (Join.Waiters.nil : Join.Waiters α)
  return Join.ofImpl (⟨waiters, value⟩ : JoinImpl α)

/-- **Deliver one waiter as an item on `push`.**

`push` is the *resolving* step's own route — its own queue when the resolver is a carrier, the shared list when
it is a thread that owns no queue — so the push is owner-made. What is enqueued is the waiter's continuation,
with its context re-bound at the firing index: the route comes from the firer and the token from the waiter. -/
private def Join.deliver {α : Type} (push : Item → BaseIO Unit) (ctx : Ctx)
    (run : α → Ctx → IO Unit) (v : α) : BaseIO Unit :=
  push { cancel := some ctx.cancel, act := fun i => run v (ctx.rebind i) }

/-- Take the registered waiters, leaving the cell's list empty. The drain runs once, after the value is
published, and no later registration can add to it: a waiter that arrives afterwards finds the value. -/
private def Join.takeWaiters {α : Type} (j : Join α) : IO (Join.Waiters α) :=
  j.waiters.atomically do
    let ws ← get
    set (Join.Waiters.nil : Join.Waiters α)
    return ws

/-- Keep the waiters whose token is not `tokenId`, preserving their order. -/
private def Join.removeToken {α : Type} (tokenId : Nat) : Join.Waiters α → Join.Waiters α
  | .nil => .nil
  | .cons ctx run watchId next =>
      if Cancel.id ctx.cancel == tokenId then
        Join.removeToken tokenId next
      else
        .cons ctx run watchId (Join.removeToken tokenId next)

/-- Count the registered waiters, one per node. -/
private def Join.countWaiters {α : Type} : Join.Waiters α → Nat → Nat
  | .nil, acc => acc
  | .cons _ _ _ next, acc => Join.countWaiters next (acc + 1)

/-- Unwatch every taken waiter's cancellation registration before delivering it, so a delivered waiter no
longer holds a cancellation wait. Newest registration first, the order the taken list holds. -/
private def Join.retireEntries {α : Type} : Join.Waiters α → IO Unit
  | .nil => pure ()
  | .cons ctx _ watchId next => do
      if watchId != 0 then
        Cancel.unwatch ctx.cancel (watchId - 1)
      Join.retireEntries next

/-- Deliver the taken waiters in the order the list holds: newest registration first. -/
private def Join.deliverWaiters {α : Type} (push : Item → BaseIO Unit) (v : α) :
    Join.Waiters α → BaseIO Unit
  | .nil => pure ()
  | .cons ctx run _ next => do
      Join.deliver push ctx run v
      Join.deliverWaiters push v next

/-- **Resolve**, publishing the value and delivering whoever was waiting as an item on `push`.

The value is published first, through the cell's release compare-exchange: from that point a reader of `value?`
sees it without taking this cell's lock, and a waiter that arrives afterwards is run by `onReady` instead of
registering. Only then does the waiter list come out, under the one lock registration shares; every taken
waiter's cancellation watch is retired first, and the waiters are delivered outside the lock in the order the
list holds. A delivery inside would mean enqueuing — which takes the executor's lock, or borrows
a worker's own queue — while holding this one, and two locks in one path is how a runtime acquires a lock order
nobody chose.

Resolving twice is a defect rather than a race to be tolerated, so it is loud: a handle is resolved by the one
computation that owns it, exactly once, and a second resolution means two writers.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Join.resolve (j : Join α) (push : Item → BaseIO Unit) (v : α) : IO Unit := do
  let cell := j.valueCell
  unless ← joinValuePublish cell v do
    throw (IO.userError "Join.resolve: a task was resolved twice")
  let ws ← j.takeWaiters
  Join.retireEntries ws
  Join.deliverWaiters push v ws

/-- **Resolve unless it is already resolved**, reporting whether this call won: the first writer wins and a later
one is *ignored* rather than a defect.

Separate from `resolve` on purpose, and the difference is a law rather than a convenience. `resolve` states
that a handle has one writer, and is loud when that is broken; this states that several writers may race and
the result is the first of them, which is what a timeout or a `select`-shaped operation needs. The `Bool` is what
a task completion checks against its token's settlement: only the winner writes, and a loser never replaces the
value.

The winner is the one whose release compare-exchange finds the cell empty. It publishes the value and then takes
the registered waiters and delivers them; a loser's reference is dropped by the publication rather than leaked,
and it touches neither the cell nor the waiter list. **Permanence.** A published value is never replaced: the release compare-exchange publishes only into an empty slot (`c/netuv.c:683-691`), so a loser never replaces the value, and the losing reference is dropped without touching the cell or its waiters. `Model.Cell.publication_permanent` (`LeanIn/Model/Cell.lean:309-311`) proves the analogous permanence for the one-shot descriptor slot of the delivery/route cell, not for `Task.Join`.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Join.resolveFirst? (j : Join α) (push : Item → BaseIO Unit) (v : α) : IO Bool := do
  let cell := j.valueCell
  if ← joinValuePublish cell v then
    let ws ← j.takeWaiters
    Join.retireEntries ws
    Join.deliverWaiters push v ws
    return true
  else
    return false

/-- The former `IO Unit` shape of `resolveFirst?`, kept for the many callers that only need the cell settled and
do not ask who won.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Join.resolveFirst (j : Join α) (push : Item → BaseIO Unit) (v : α) : IO Unit := do
  let _ ← Join.resolveFirst? j push v
  pure ()

/-- **Register, or run now.** An awaiter that arrives after the value did must not be left waiting: it runs
immediately under its own context — the same worker's step, so nothing is deferred and no route is needed. The
check and the registration are one critical section, so a value that lands between the caller's own `value?`
read and this call is seen here rather than missed: a waiter is either in the list the resolver drains or it
finds the value itself.

**Registration prepends, and that is deliberate.** Every waiter of a cell is delivered the same value, and the
order their continuations are pushed in is read by no clause — a `JoinSet` promises no order, which is the same
property that lets `Registry.add` cons. Prepending allocates one waiter node and copies no spine, where appending
allocated that node *and* a fresh one-element list and walked the list already there.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Join.onReady (j : Join α) (ctx : Ctx) (k : α → Ctx → IO Unit) : IO Unit := do
  let cell := j.valueCell
  -- Fast path: a value already published needs no watch and no waiter node.
  match ← joinValueAcquire cell with
  | some v => k v ctx
  | none   =>
      -- Register the cancellation wait before inserting the waiter, so a cancellation that lands after insertion
      -- drains this waiter; a cancellation observed during registration runs the removal itself and no waiter is
      -- inserted. Cancellation is per token, so the action removes every waiter on this Join whose context carries
      -- the token identity — the watch id is not available to the action when it runs during registration.
      let token := ctx.cancel
      let tokenId := Cancel.id token
      let remove : IO Unit := do
        j.waiters.atomically do
          let ws ← get
          set (Join.removeToken tokenId ws)
      match ← Cancel.watch token remove with
      | none => pure ()
      | some id =>
          let outcome : Option (Option α) ← j.waiters.atomically do
            match ← liftM (joinValueAcquire cell) with
            | some v => return (some (some v))
            | none   =>
                if ← liftM (token.isSet : BaseIO Bool) then
                  return (some none)
                else
                  let ws ← get
                  set (Join.Waiters.cons ctx k (id + 1) ws)
                  return none
          match outcome with
          | some (some v) =>
              Cancel.unwatch token id
              k v ctx
          | some none =>
              Cancel.unwatch token id
              pure ()
          | none => pure ()

/-- **A scheduleable computation.**

`step k ctx` runs the computation until it finishes — calling `k` with the value and with the context the
continuation runs under, which is the context of the worker that fired the step that finished — or until it must
wait, in which case it registers a continuation and returns. `bind` composes the continuations, so a resumed
computation continues from where it yielded rather than from its beginning — the difference between this and a
bare `Job`, which is a value that must be re-run.

The continuation takes the context because the step that calls it may be a *different worker's*: a continuation
another worker delivers is an item whose context is re-bound at the firing index (`Item.ofDeferred`), and the
rest of the computation must re-enqueue on that worker's route rather than on the one the waiting step held.

The scheduling half of `ctx` is `BaseIO` rather than `IO`, and that is the O3 seam showing through: the one place a
schedule call has to happen is *inside a waker* — a continuation registered on a stock `Task`, running on a pool
worker — and a waker cannot call `IO`. Enqueuing takes a lock and notifies a condvar, so `BaseIO` is all it needs,
and the runtime's `Ctx.resume`/`Ctx.resumeShared` are those two functions — the local route for an owner-made
push, the shared route for a push from a thread that is not the owning carrier. -/
structure Async (α : Type) where
  step : (α → Ctx → IO Unit) → Ctx → IO Unit

instance : Inhabited (Async α) := ⟨⟨fun _ _ => pure ()⟩⟩

instance : Monad Async where
  pure v   := ⟨fun k ctx => k v ctx⟩
  bind a f := ⟨fun k ctx => a.step (fun v ctx' => (f v).step k ctx') ctx⟩

/-- Run an `IO` action as a step of a computation. This is the inside of `interface.md` §4's one bridge: a leaf
operation — a timer, a socket, a stock `Task` — arrives as an action, and what keeps it non-blocking is that
whoever completes it schedules the continuation instead of running it here.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.ofIO (act : IO α) : Async α := ⟨fun k ctx => do k (← act) ctx⟩

instance : MonadLift IO Async where monadLift act := Async.ofIO act

/-- **Read the ambient context.** A field read of the immutable `Ctx` the step was already given — no lock, no
lookup, and no signature between the reader and its caller gains a parameter.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.«local» : Async Local := ⟨fun k ctx => k ctx.«local» ctx⟩

/-- **Read the current owner lane.** A step-local read of `Ctx.currentOwnerLane?` on the `Ctx` passed to the
running step, never at computation construction time: it returns the opaque executor token and the normalized
worker index exactly when the step's context carries an owner state naming the executor that minted the token,
and otherwise `none`. This is an observation, not a capability or a proof: the returned token is read-only
identity data for owner-lane decisions, not authority, and reading it grants no right to act on the lane.
It answers `none` for `Ctx.unbound`, for a synthetic context with no recorded identity, and for an identity
naming another executor.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.currentOwnerLane? : Async (Option (Sched.Executor.OwnerToken × Nat)) :=
  ⟨fun k ctx => k (Ctx.currentOwnerLane? ctx) ctx⟩

/-- **Read the firing worker's scheduling metadata.** A step-local read of `Ctx.worker?` on the `Ctx` passed to
the running step, never at computation construction time: it returns the worker index when the context records
one, and `none` for `Ctx.unbound` or a synthetic context with no recorded worker metadata. This is an
observation, not a capability or a proof: `worker?` is writable scheduling metadata and must never be used for
ownership, authorization or owner-lane decisions; `currentOwnerLane?` is the read-only identity reading.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.worker? : Async (Option Nat) := ⟨fun k ctx => k (Ctx.worker? ctx) ctx⟩

/-- **The local route of the step being run**, for a step that has to deliver: a resolution (`Join.resolve`,
`Task.cancel`) and a sync release or probe that hands a wake to a parked waiter all take the *delivering* step's
own route, and this is where a step running inside a computation gets it. The route is read here, at the step
that is running, never captured earlier.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
@[expose] def Async.push : Async (Item → BaseIO Unit) := ⟨fun k ctx => k ctx.resume ctx⟩

/-- **The shared route**, for a resolution made by a thread that owns no queue — the loop thread firing a timer
being the standing case. `Async.push` is the firing worker's *local* route, which only a step re-enqueuing
itself may take; an event's delivery takes the inject, whose push unparks a parked waiter.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.resumeShared : Async (Item → BaseIO Unit) := ⟨fun k ctx => k ctx.resumeShared ctx⟩

/-- **Run a computation under a local context.** The value is installed on the `Ctx` this computation's steps run
with, and restored for the continuation: a `spawn` inside it therefore builds the child's `Ctx` from a parent
that already carries it, which is how the child inherits the innermost enclosing value at its spawn site, while
the enclosing value is what the rest of this computation reads again.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.withLocal (l : Local) (a : Async α) : Async α :=
  ⟨fun k ctx => a.step (fun v ctx' => k v { ctx' with «local» := ctx.«local» }) { ctx with «local» := l }⟩

/-- **A handle** on a spawned computation: the cell its value lands in, and its cancellation token. -/
structure Task (α : Type) where
  cell : Join α
  /-- Set by `Task.cancel`. Every step of this computation reads it before running, and every registration the
  computation leaves behind is attributed to it. -/
  token : Cancel

/-- internal: **The one cancellation path both `Task.cancel` and `Runtime.Leaf.cancel` run.** The token is set, the settlement
is claimed and unowned receipts are adopted; the winning claim runs the pre-settlement phase, marks it done, takes
the counted cleanup batch and starts it. The cell settles with `v` only when the protocol reaches terminal, so a
parked finalizer delays it; when this call's claim wins, `after` runs exactly once, once the cell is settled. A
losing claim runs no phase and does not wait for the winner's publication: it can lose while another
cancellation holds the claim with its cleanup still pending, or while a completion has yet to write the cell, so
`after` runs immediately there and the cell is not necessarily settled yet.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Task.cancelCore (t : Task α) (push : Item → BaseIO Unit) (v : α) (after : IO Unit) : IO Unit := do
  t.token.set
  let settle : IO Unit := do
    let _ ← Join.resolveFirst? t.cell push v
    after
  if ← Cancel.claimCancellation t.token settle after then
    let waitFailure ← Cancel.drainWaitActions t.token
    let phaseFailure ←
      try
        Cancel.preSettlement t.token
      catch e =>
        pure (some e)
    let phaseFailure :=
      match waitFailure with
      | some e => some e
      | none   => phaseFailure
    Cancel.markPhaseDone t.token
    let cleanupFailure ← Cancel.takeCleanups t.token
    if let some e := phaseFailure then throw e
    if let some e := cleanupFailure then throw e
  else
    after

/-- **Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def Task.cancel (t : Task α) (push : Item → BaseIO Unit) (v : α) : IO Unit :=
  Task.cancelCore t push v (pure ())

/-- **Complete a task handle first-wins.** A completion wins the token's settlement only while no outcome has
reserved or settled it and no counted cleanup slot remains outstanding. A winning completion runs the root's
registered observers — a `Tcp.connectHost`'s `.connectWon`, for the one direct-root route — *before* the cell is
written, and then sets the cell through `Join.resolveFirst?`. An unsettled `.completed` reservation is the one
writer, so with other counted cleanup slots still outstanding this completion does not lose: it queues the cell
publisher and returns, and the last slot's accounting publishes it. An existing settlement, or a queued or
running deferred delivery, makes a later completion lose; it neither replaces the winner's value nor delays it.
The error of a failing observer is rethrown after the cell is settled, because the settlement it observed is
complete either way. The commit reservation is cleared only after `Join.resolveFirst?` finishes, exactly once.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def settleCompleted (t : Task α) (push : Item → BaseIO Unit) (v : α) : IO Unit := do
  let publishCell : IO Unit := do
    let _ ← Join.resolveFirst? t.cell push v
    Cancel.clearCompletedReservation t.token
  match ← Cancel.settleCompletedOrDefer t.token publishCell with
  | .lost => pure ()
  | .publish failure clearReservation => do
      let _ ← Join.resolveFirst? t.cell push v
      if clearReservation then
        Cancel.clearCompletedReservation t.token
      if let some e := failure then throw e
  | .deferred => pure ()

/-- **Start a computation on the current worker.** The child's first step is enqueued through the *parent's* local
route, which the parent is running on, so that push is owner-made; and the child's own context is built **at fire
time**, by the item's action: what travels is the parent's route *table*, so the worker that fires the child's
first step supplies the routes the child's steps re-enqueue on. A chain of spawns therefore follows the worker
that ran each parent rather than the worker that created it.

Only the token is fresh and the ambient context inherited: `cancel` is the child's own, and `«local»` is the
parent's, the innermost enclosing value at this spawn site. Cancelling the parent therefore does not stop the
child, whether it has started or not: every spawned computation is cancellable on its own, which is `abort`
rather than structured cancellation. A computation that wants its children to stop with it has to cancel them.

The completion is `settleCompleted`: the child's own finish and a `Runtime.Leaf.cancel` are the two writers a
handle may have, and the token's settlement decides the one that writes.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.spawn (a : Async α) : Async (Task α) := ⟨fun k ctx => do
  let cell ← Join.new
  let cancel ← Cancel.new
  let cancel := Cancel.withLifecycle cancel ctx.lifecycle
  match ctx.lifecycle with
  | some lc => lc.noteSpawn
  | none => pure ()
  ctx.resume (Item.ofIndexed (some cancel) (fun i => do
    match ctx.lifecycle with
    | some lc => lc.noteFirstFire
    | none => pure ()
    a.step (fun v ctx' => settleCompleted ⟨cell, cancel⟩ ctx'.resume v)
           { ctx.rebind i with cancel := cancel, lifecycle := ctx.lifecycle }))
  k ⟨cell, cancel⟩ ctx⟩

/-- **Start a computation as a direct root, and settle its cell only after the result is ready.** This is the
one route whose token is a root token: a production operation run as `a` — `Tcp.connectHostRoot`, with or without
a trace sink — registers its staged-client cleanup and terminal callbacks with `Cancel.onSettled` on the
computation token it is given, and the callbacks observe the handle's first-wins settlement. A plain
`Tcp.connectHost` run here stages nothing and keeps the ordinary ownership handoff.

`resultReady` runs after `a` produced its value and before the root cell is written, and it may park. A
cancellation that reserves the token while it is parked finalizes it `.cancelled`, runs the registered cleanup
before the cancellation value is visible, and the completion's later `settleCompleted` loses and writes nothing.
A completion that settles `.completed` before that reservation wins instead: it runs the registered success
callback before the value is delivered — handing the staged client over, and for a traced connect reporting
`.connectWon` — and then writes the cell, while a later cancellation's reservation fails and runs no phase.
Ordinary and nested spawns mint a non-root token, so their cells and ownership are unchanged.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.spawnRoot (a : Async α) (resultReady : α → Async Unit) : Async (Task α) :=
  ⟨fun k ctx => do
    let cell ← Join.new
    let cancel ← Cancel.newRoot
    let cancel := Cancel.withLifecycle cancel ctx.lifecycle
    match ctx.lifecycle with
    | some lc => lc.noteSpawn
    | none => pure ()
    ctx.resume (Item.ofIndexed (some cancel) (fun i => do
      match ctx.lifecycle with
      | some lc => lc.noteFirstFire
      | none => pure ()
      a.step (fun v ctx' =>
        (resultReady v).step (fun _ ctx'' =>
          settleCompleted ⟨cell, cancel⟩ ctx''.resume v) ctx')
        { ctx.rebind i with cancel := cancel, lifecycle := ctx.lifecycle }))
    k ⟨cell, cancel⟩ ctx⟩

/-- **The value, if it is already there.** A resolved handle's value is read with an acquire load of the
published cell — no lock, no scheduling round — and a pending handle reports `none`. The value is safe to use
on the reading thread: the cell hands over a reference of its own, and the value was marked shared before it
was published.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Join.value? (j : Join α) : IO (Option α) := do
  let cell := j.valueCell
  joinValueAcquire cell

/-- Read-only count of waiter entries currently registered on a Join cell. It reads the cell's waiter list
length under its existing mutex and changes no resolution, delivery or cancellation behavior.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Join.waiterCount {α : Type} (j : Join α) : IO Nat :=
  j.waiters.atomically do return (Join.countWaiters (← get) 0)

/-- **Await.** If the value is already there, `k` is called now and the step does not yield: awaiting a
finished handle is an acquire load of the published value, with no lock and no scheduling round, which is what
a `JoinHandle` polled as ready does. Otherwise the continuation left behind is **delivered as an item** when
the value arrives — on the queue of the worker that resolves the cell (`Join.onReady`, `Join.resolve`) —
carrying this computation's token and ambient context and reading *that* worker's route, and `step` returns
without calling `k`.

That is the site the per-worker wake flag used to stand in for: the continuation used to close over the
*awaiting* step's route and be run on the *resolver's* thread, which is a push into a queue whose owner may be
parked. Delivering an item on the resolver's own queue makes the push owner-made and the wake unnecessary.

`Join.onReady` carries the single read-and-register rule: its acquire load runs `k` inline when the value is
already published, and a value that arrives after that read is seen by the lock-section recheck during
registration, which runs `k` there and inserts no waiter.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.await (t : Task α) : Async α := ⟨fun k ctx => Join.onReady t.cell ctx k⟩

namespace Cancel

/-- internal: **Claim the ordinary path for one registered finalizer.** Returns the handle whose cell the finalizer's
completion resolves, so the ordinary path awaits it cooperatively; `none` means this call did not acquire the slot
and the finalizer must not be run here. The entry may be absent, already owned or accounted, or the task may already
be claimed or settled.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def beginOrdinaryCleanup (c : Cancel) (id : Nat) (push : Item → BaseIO Unit) :
    IO (Option (Task (Except IO.Error Unit))) := do
  let cell ← (Join.new : IO (Join (Except IO.Error Unit)))
  let cancel ← Cancel.new
  let entry? ← (Cancel.toImpl c).settlement.atomically do
    let s ← get
    if s.settled.isSome || s.claim.isSome then return none
    match s.cleanup.entries.find? (fun e => e.id == id) with
    | none => return none
    | some entry =>
        match entry.slot with
        | .unclaimed =>
            if s.cleanup.slots.contains id || s.cleanup.accounted.contains id then return none
            modify fun _ => { s with cleanup := { s.cleanup with
              entries := s.cleanup.entries.map fun e =>
                if e.id == id then { e with slot := .ordinary } else e
              slots := s.cleanup.slots ++ [id] } }
            return some entry
        | _ => return none
  match entry? with
  | none => return none
  | some entry =>
      dispatchSlot c entry (fun r => Join.resolveFirst cell push r)
      return some ⟨cell, cancel⟩

/-- **The cleanup accessor's poll.** Without a cancellation claim it reports `.ok ()` immediately — the cleanup
channel belongs to cancellation, not to a live ordinary finalizer. After a claim it reports the published result,
or parks the waiter until the terminal publication delivers it. -/
private def pollCleanup (c : Cancel) (ctx : Ctx) (k : Except IO.Error Unit → Ctx → IO Unit) :
    IO (Option (Except IO.Error Unit)) := do
  let run : Except IO.Error Unit → IO Unit := fun r =>
    ctx.resumeShared (Item.ofIndexed none (fun i => k r (ctx.rebind i)))
  (Cancel.toImpl c).settlement.atomically do
    let s ← get
    let cancelled := claimedCancellation s
        || (match s.settled with
            | some .cancelled => true
            | _               => false)
    if !cancelled then return some (.ok ())
    match s.cleanup.published with
    | some r => return some r
    | none =>
        let id := s.cleanup.nextWaiterId
        modify fun _ => { s with cleanup := { s.cleanup with
          nextWaiterId := id + 1
          waiters := s.cleanup.waiters ++ [{ id := id, run := run }] } }
        return none

end Cancel

/-- **Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Task.awaitCleanup (t : Task α) : Async (Except IO.Error Unit) :=
  ⟨fun k ctx => do
    match ← Cancel.pollCleanup t.token ctx k with
    | some r => k r ctx
    | none   => pure ()⟩

/-- **Register a cancellation cleanup on an already-running task from the current step.** Accepted (`true`)
while the token is unsettled; refused (`false`, opening no slot) after settlement. The cleanup runs once if
cancellation wins, under a fresh cleanup token with step-failure reporting, on the registering step's recorded
owner route when present (else its shared route), before the cancelled handle settles; its failure is reported
on `Task.awaitCleanup` and never replaces the cancellation result. A registration that arrives after the
cancellation batch was taken is counted and dispatched immediately on the registering thread. It does not run
when ordinary completion wins. `Async.finally` remains the pre-body wrapper; `Task.onCancel` is the trailing
registration seam.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Task.onCancel {α : Type} (t : Task α) (cleanup : Async Unit) : Async Bool :=
  ⟨fun k ctx => do
    -- Captured while the registering step runs: the cleanup's first item runs on the recorded owner route when
    -- this step has one (foreign-safe, falling back to the shared route on refusal or absence).
    let push : Item → BaseIO Unit :=
      match ctx.ownerWake? with
      | some route =>
          fun it => do
            match ← route it with
            | .accepted => pure ()
            | .refused  => ctx.resumeShared it
      | none => ctx.resumeShared
    let start : (Except IO.Error Unit → IO Unit) → IO Unit := fun complete => do
      let terminal ← Std.Mutex.new (none : Option Bool)
      let decided : IO (Option Bool) := terminal.atomically do return (← get)
      let decide : Bool → IO Bool := fun outcome =>
        terminal.atomically do
          match ← get with
          | none => set (some outcome); return true
          | some _ => return false
      let fresh ← Cancel.freshCleanup (fun e => do
        if ← decide false then complete (.error e)
        else if (← decided) == some true then throw e)
      let item := Item.ofDeferred { ctx with cancel := fresh } (fun c' =>
        cleanup.step (fun _ _ => do
          if ← decide true then complete (.ok ())) c')
      push item
    match ← Cancel.registerCleanup t.token start with
    | none   => k false ctx
    | some _ => k true ctx⟩

/-- Run `body` under a registered cleanup `start`, awaiting the counted slot on ordinary completion. On that
path a cleanup `.error e` is delivered through `onOrdinaryFailure` as `f r e` when supplied and rethrown when
`none`; the cancellation path settles through the token's counted protocol and does not reach this delivery. -/
private def finallyCore {α : Type} (body : Async α)
    (start : (Except IO.Error Unit → IO Unit) → IO Unit)
    (onOrdinaryFailure : Option (α → IO.Error → α) := none) : Async α :=
  ⟨fun k ctx => do
    -- Captured while the registering step runs: the finalizer may be started by a cancellation from a thread
    -- that owns no queue, so its first item must not take this step's owner-only route.
    let push := ctx.resumeShared
    match ← Cancel.registerCleanup ctx.cancel start with
    | none =>
        start (fun _ => pure ())
        body.step k ctx
    | some id =>
        body.step (fun r ctx' => do
          match ← Cancel.beginOrdinaryCleanup ctx'.cancel id push with
          | some h =>
              (Async.await h).step
                (fun cleanup ctx'' =>
                  match cleanup with
                  | .ok ()   => k r ctx''
                  | .error e =>
                      match onOrdinaryFailure with
                      | some f => k (f r e) ctx''
                      | none   => throw e) ctx'
          | none => k r ctx') ctx⟩

/-- **Run a body under a counted-cleanup finalizer described as an explicit dispatch thunk.**

`fin` receives the terminal `handoff` for the finalizer's outcome, the deferred context of the finalizer's own
steps (carrying a fresh cleanup token with the step-failure handler) and that fresh token. It is called in the
finalizer's first item, dispatched on the captured shared route, exactly as `Async.«finally»` dispatches its
finalizer. `handoff` is called at most once effectively: the first call records the finalizer's outcome and
publishes it; a later call is ignored, while a throw after the handoff is the terminal publication's failure and
rethrows. A throw before the handoff is recorded by the cleanup token's step-failure handler as the finalizer's
failure.

Registration happens before the body's first step, so cancellation before registration runs no finalizer; from
then on the token's counted-cleanup protocol owns it and runs it exactly once. Ordinary completion claims the
slot with `Cancel.beginOrdinaryCleanup` and awaits its cell; on a finalizer failure that path calls
`onOrdinaryFailure` with the body's value and the failure (`f r e`) when a sink is supplied, and rethrows the
failure when it is `none` rather than hiding it by the body's value. The sink applies only to ordinary-completion
cleanup: cancellation keeps its counted-cleanup settlement, with a finalizer failure published on the
cleanup-result channel while the cancellation value is preserved. A refused registration starts the finalizer
with no settlement to report to and runs the body directly, matching the `none` branch of `Async.«finally»`.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.finallyWith {α : Type} (body : Async α)
    (fin : (handoff : Except IO.Error Unit → IO Unit) → Ctx → Cancel → IO Unit)
    (onOrdinaryFailure : Option (α → IO.Error → α) := none) : Async α :=
  ⟨fun k ctx => do
    let push := ctx.resumeShared
    let start : (Except IO.Error Unit → IO Unit) → IO Unit := fun complete => do
      -- The finalizer's steps share one terminal state: `none` is open, `some false` records a pre-handoff
      -- failure, and `some true` records that the finalizer handed its outcome over. One critical section makes
      -- the first state transition win, so a losing failure cannot account the slot twice; a throw after handoff
      -- — the publication's, not the finalizer's — is rethrown unchanged. These closures are built first because
      -- the token's step-failure handler captures them.
      let terminal ← Std.Mutex.new (none : Option Bool)
      let decided : IO (Option Bool) := terminal.atomically do return (← get)
      -- `true` when this call moved the state, `false` when the handoff or an earlier failure already had.
      let decide : Bool → IO Bool := fun outcome =>
        terminal.atomically do
          match ← get with
          | none => set (some outcome); return true
          | some _ => return false
      -- A failure that loses to an earlier failure leaves the slot to that first one; a throw that loses to the
      -- handoff is past it and rethrows.
      let fresh ← Cancel.freshCleanup (fun e => do
        if ← decide false then complete (.error e)
        else if (← decided) == some true then throw e)
      let handoff : Except IO.Error Unit → IO Unit := fun r => do
        if ← decide true then complete r
      let ctx' := { ctx with cancel := fresh }
      let item := Item.ofDeferred ctx' (fun c' => fin handoff c' fresh)
      push item
    (finallyCore body start onOrdinaryFailure).step k ctx⟩

/-- **Run a finalizer when the body finishes, on either settlement route, and hand the body's outcome on.**

The registration is made in the wrapper's first step, on the wrapper's own token (`ctx.cancel`), before the
body's first step runs. A cancellation that reaches the token before that step therefore runs no finalizer: the
step is never fired (`Item.fire`) and nothing was registered. From that step on the token's counted-cleanup
protocol owns the finalizer, and it runs exactly once.

Both routes go through that protocol, so neither can skip the finalizer or settle past it:

* **Cancellation** takes the registration into its counted batch and starts `fin` under a fresh cleanup token,
  and the handle's cell settles with the typed cancellation only after the slot is accounted. A losing
  participant of `Runtime.Leaf.race` still returns the winner while its own cleanup runs on.
* **Ordinary completion** claims the slot with `Cancel.beginOrdinaryCleanup` and awaits the finalizer's cell
  cooperatively, so the wrapper's continuation — and with it a spawned task's settlement — runs only after the
  slot is accounted. A finalizer that failed on that path is either mapped by `onOrdinaryFailure` — supplied with
  the body's value and the failure as `f r e` — or, when no sink is supplied, rethrown from that continuation
  after the await rather than replaced by the body's value, so a success that hides a failed finalizer is not
  observable without an explicit sink. The sink does not alter cancellation: a finalizer failure during
  cancellation is published on the cleanup-result channel while the cancellation value is preserved.

The dispatch is **not** owner-local. The finalizer's first item goes out on the shared route captured here
(`ctx.resumeShared`), because a cancellation starts it from whichever thread runs the cancel, which need not be
the carrier that registered it. The finalizer runs under a context that is the registering one with a fresh
token, so its own steps read the captured route table at the worker that fires them (`Item.ofDeferred`) and
keep the chain rule, and it inherits the ambient `Local` and the executor identity. That fresh token is minted
with a private step-failure handler before the first item is scheduled: a finalizer step that throws — on
its first firing, or on the firing that resumes it after a suspension, which is a later item with the same
token — reports the failure to the counted slot through `Item.fireWith` instead of escaping the carrier and
leaving the slot open. The slot's outcome is arbitrated once between that failure and the finalizer's handoff,
so a throw after the handoff is the terminal publication's and rethrows rather than reclassifying the outcome.
`Pinned.finally` is the owner-lane counterpart for a connection, whose finalizer must run on the connection's
pinned lane instead.

A registration refused because the token already settled starts the finalizer with no settlement to report to,
and then runs the body — the `none` case of `Pinned.finally` as well.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Async.«finally» {α : Type} (body : Async α) (fin : Async Unit) : Async α :=
  Async.finallyWith body fun handoff ctx _ =>
    fin.step (fun r _ => handoff (.ok r)) ctx

/-- **The first of several handles to become ready.**

Homogeneous and non-empty: `h` is the head, so index `0` names it and index `i+1` names `hs[i]`; a zero-handle
`select` is unrepresentable rather than a meaningless `none`. It returns the winner's index into the list as
given and its value, and it does not cancel its losers — a handle passed to `select` is still awaitable
elsewhere.

Among handles already resolved when `select` is reached, the earliest in list order wins; among handles resolved
while `select` waits, the first resolution wins.

Each per-handle registration resolves this `select`'s own cell with the *resolver's* route (`ctx'.resume`), so a
winner's continuation is delivered on the worker that resolved it, and this step's own parking follows
`Async.await`'s rule.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def select (h : Task α) (hs : List (Task α)) : Async (Nat × α) := ⟨fun k ctx => do
  let j ← (Join.new : IO (Join (Nat × α)))
  -- One registration per handle, each carrying its index. `Join.onReady` runs a continuation immediately when
  -- the handle is already resolved, so an already-satisfiable `select` resolves `j` during this loop, in list
  -- order — the tie rule for handles resolved before the call.
  let rec go : List (Task α) → Nat → IO Unit
    | [], _ => pure ()
    | t :: ts, i => do
        Join.onReady t.cell ctx (fun v ctx' => Join.resolveFirst j ctx'.resume (i, v))
        go ts (i + 1)
  go (h :: hs) 0
  -- Mirror `Async.await`: a value already in the shared cell (a handle resolved during the loop) is returned
  -- in-step with no scheduling round; otherwise the step parks on the shared cell.
  match ← Join.value? j with
  | some w => k w ctx
  | none   => Join.onReady j ctx k⟩

/-- **Wait for every handle, in list order.** `join [] = pure []`, and the pair case stays `concurrently`.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def join (hs : List (Task α)) : Async (List α) := hs.mapM Async.await

/-- **What generic code is written against**: joining and starting, with the handle type alongside. -/
class MonadAwait (m : Type → Type) where
  /-- The handle type: what starting a computation in `m` gives you. -/
  Handle : Type → Type
  /-- Wait for a handle's value. -/
  await : Handle α → m α

/-- Anything that can also start computations. -/
class MonadAsync (m : Type → Type) extends MonadAwait m where
  /-- Start a computation on the current worker. -/
  spawn : m α → m (Handle α)

instance : MonadAwait Async where
  Handle := Task
  await  := Async.await

instance : MonadAsync Async where
  spawn := Async.spawn

/-- Run both and return both values. Concurrent in the sense that matters: both are scheduled before either is
awaited. Written once, against the class, so any implementation of it gets this for free. -/
def concurrently [Monad m] [MonadAsync m] (a b : m α) : m (α × α) := do
  let ha ← MonadAsync.spawn a
  let hb ← MonadAsync.spawn b
  let va ← MonadAwait.await ha
  let vb ← MonadAwait.await hb
  return (va, vb)

/-- Run it and drop the handle: still scheduled, nothing waits for it. -/
def background [Monad m] [MonadAsync m] (a : m α) : m Unit := do
  let _ ← MonadAsync.spawn a
  return ()

end LeanIn.Task

end
