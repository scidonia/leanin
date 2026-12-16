module

public import Std
public import Std.Async.Signal
public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Io
public import LeanIn.Task.Error


public section
/-!
# The leaf seam

`interface.md` §4: the runtime owns the leaf operations. Timers, sockets, DNS and signals are driven by
`Runtime.Io` and `Runtime.Clock`, and their completions arrive across one seam — "an external event attaches a
continuation that pushes into `inject` and notifies". This file is that seam, in both directions.

**Inward** (what this file does): a leaf produced by `Std.Async` becomes something our tasks can await without
blocking. The continuation is registered on the leaf's `Task`, and all it does when it fires is *enqueue* our
resume — so nothing of ours runs on the thread that completed the work.

**`Std.Async` leaves are awaited through this seam.** The runtime's own I/O path is `Runtime.Io`; some modules and
tests also construct `Std.Async` leaves directly — the clock seam and the server peer fixtures — and those are
awaited here rather than becoming the runtime's I/O owner. Everything else stays on the C++ primitives.

## What the conversions carry, and what they do not

* **The panicking ones carry no failure.** `awaitTask`, `awaitPromise` and `awaitAsync` panic when the leaf
  fails, rather than delivering the error to the awaiter and leaving it parked forever. That is right for a
  client that has decided a failure is a defect; the `…E` variants below are the same seam with the failure in
  the *value* — `EAsync ε α` is `Async (Except ε α)` — which is what a server uses, because a peer going away
  mid-request is an ordinary event.
* **A continuation runs whether or not we keep it.** `IO.bindTask`'s own documentation is explicit: "Unlike pure
  tasks created by `Task.spawn`, tasks created by this function will run even if the last reference to the task is
  dropped" (`Init/System/IO.lean:266-269`). So a registration does not have to be retained for its continuation to
  fire: dropping one sets that task's cancellation flag and leaves it running, and a stock continuation does not
  check that flag, so the callback itself may still run. The computation's own cancellation is a different token:
  the callback resumes the awaiting computation as an `Item.ofDeferred` carrying that token, and
  `Task.Item.fireWith` checks the token before running a step, so a cancellation skips the computation step even
  though the callback that enqueued it ran. The registry is kept for two reasons, and a dropped entry losing work
  is neither of them: `pending` reads it, because registrations still outstanding are the part of "in flight" the
  pool's counters cannot show, and each entry carries the token of the computation that left it, which is what
  lets a cancellation retire its own work's entries rather than only stop new steps from being scheduled. The
  conversions take it from the caller, which is also why there is no `MonadLift` instance: it is runtime-scoped
  state, not something an instance can carry.
-/

namespace LeanIn.Runtime

/-- Where a conversion's registrations are kept alive: the token of the computation that awaits, and the stock
`Task` whose completion resumes it.

The token is what makes an entry *attributable* — to the computation that left it, and to the cancellation that
should retire it. Without it a registry can only grow, because nothing can tell an entry that will never run again
from one that is simply still waiting.

**The write paths.** `Hooks.add` runs from the awaiting computation's carrier step. `Hooks.retire` is
`Runtime.Leaf.cancel`'s after action and may run on the cancellation caller's thread, which need not be a carrier; registry
writes are therefore not all carrier-only. A blocking-pool job resolves its own promise; its bind callback enqueues
the awaiting computation's token-gated item for a carrier rather than touching the registry. -/
structure Hooks where
  /-- The registrations: the token of the computation that awaits, and the stock `Task` whose completion
  resumes it. -/
  entries : IO.Ref (List (Task.Cancel × _root_.Task Unit))
  /-- Registrations since the last compaction. See `Hooks.add`. -/
  since   : IO.Ref Nat

/-- **Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Hooks.new : IO Hooks := do
  return { entries := ← IO.mkRef [], since := ← IO.mkRef 0 }

/-- How many registrations pass between compactions. A compaction costs one walk of the registry, so a period
of `n` makes the walk's share of a registration `1/n` of the list's length: large enough that the sweep is
noise beside the registration, small enough that the list tracks the registrations actually in flight. -/
def Hooks.compactEvery : Nat := 256

/-- **Drop the entries that can no longer run.** An entry is dropped when its stock `Task` has finished — it
holds nothing that can still run — or when its token is set, which means the computation that left it was
cancelled and its continuation will be skipped.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Hooks.compact (hooks : Hooks) : IO Unit := do
  let ts ← hooks.entries.get
  let mut live := []
  for e in ts do
    if (← IO.getTaskState e.2) != .finished then
      unless ← e.1.isSet do live := e :: live
  hooks.entries.set live

/-- **Register a conversion's continuation.** A registration appends and returns: the continuation is kept
alive by the `bindTask` that produced it, so what the registry is *for* is the reading (`pending`, and a
cancellation retiring its own work) rather than delivery, and a registration needs no sweep to be correct.

It used to sweep on every registration — walking the whole list, calling `IO.getTaskState` on each entry — which
is linear in the registrations in flight and therefore in the timers a service leaves parked. `compactEvery`
registrations later the sweep runs once and the walk is amortised to `1/compactEvery` of the list.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Hooks.add (hooks : Hooks) (c : Task.Cancel) (t : _root_.Task Unit) : IO Unit := do
  hooks.entries.modify fun ts => (c, t) :: ts
  let n ← hooks.since.modifyGet fun n => (n + 1, n + 1)
  if n % Hooks.compactEvery == 0 then
    Hooks.compact hooks

/-- **Retire registrations belonging to cancelled computations.** `Runtime.Leaf.cancel` calls this as its `after`
action and on its error path. `pending` already stops counting an entry when its token is set; retirement removes
retained entries from `pendingFor` and `size` as well. A parked finalizer can delay the winning cancellation's
`after` action until the handle is settled.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Hooks.retire (hooks : Hooks) : IO Unit := do
  let ts ← hooks.entries.get
  let mut live := []
  for e in ts do
    unless ← e.1.isSet do live := e :: live
  hooks.entries.set live

/-- **How many registrations the registry holds**, in flight or not: the list's own size.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def Hooks.size (hooks : Hooks) : IO Nat := do
  return (← hooks.entries.get).length

/-- **How many registrations one computation still holds.** Entries are attributable, so this can be asked about a
particular computation instead of about the runtime: a cancellation is supposed to remove *the cancelled work's*
registrations, and a total that includes the cancelling computation's own last one is neither specific nor stable —
a step resumed from a leaf has itself just left a registration whose finished-marking is another thread's business.

Unlike `pending` it does not skip a set token. An entry whose computation has been cancelled and not yet retired is
exactly the thing this exists to see, so skipping it would make the reading unable to show the difference.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def pendingFor (hooks : Hooks) (c : Task.Cancel) : IO Nat := do
  let ts ← hooks.entries.get
  let mut n := 0
  for e in ts do
    if e.1.id == c.id then
      if (← IO.getTaskState e.2) != .finished then
        n := n + 1
  return n

/-- **How many registrations are still outstanding.** A hook stops being pending when its leaf completes — that
is when the continuation it holds runs — so this is the part of "in flight" that a model of pool items cannot
see: a task parked on a leaf holds no pool item at all, and a driver that stopped there would abandon it. Reading
it after a run returns is the conformance check that the model's invariants cannot state.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def pending (hooks : Hooks) : IO Nat := do
  let ts ← hooks.entries.get
  let mut n := 0
  for e in ts do
    if (← IO.getTaskState e.2) != .finished then
      unless ← e.1.isSet do
        n := n + 1
  return n

namespace Leaf

/-- **The step that does the work**, factored out so `awaitTask` and `awaitAsync` share one path: register a
continuation that enqueues, and return.

`ctx.resumeShared` is the runtime's **shared** scheduling route, so the completion is delivered as fresh work on
the shared list rather than run on whatever thread completed the leaf: the completing thread is not the owning
carrier in general, so a local push there would land in a parked owner's queue with nothing to wake it. The item
is `Item.ofDeferred`: it carries the awaiting computation's token and ambient context, and the worker that takes
it from the shared list supplies the route its continuation re-enqueues on.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def awaitTaskStep {α : Type} (hooks : Hooks) (t : _root_.Task (Except IO.Error α))
    (k : α → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  let hooked ← BaseIO.bindTask t (fun r => do
    match r with
    | Except.ok v    => ctx.resumeShared (Task.Item.ofDeferred ctx (k v))
    | Except.error e => panic! s!"awaitTask: the awaited task failed: {e}"
    return _root_.Task.pure ())
  hooks.add ctx.cancel hooked

/-- **Wait for a stock `Task`** without blocking.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitTask {α : Type} (hooks : Hooks) (t : _root_.Task (Except IO.Error α)) : LeanIn.Task.Async α :=
  ⟨fun k ctx => awaitTaskStep hooks t k ctx⟩

/-- **Wait for a promise's result** — the shape `Std.Async`'s leaves resolve, since `Async.sleep` and its
relatives are `ofPurePromise` over the reactor.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitPromise {α : Type} (hooks : Hooks) (p : IO.Promise (Except IO.Error α)) : LeanIn.Task.Async α :=
  awaitTask hooks (Std.Async.AsyncTask.ofPromise p)

/-- **Any `Std.Async` computation as one of ours.** `Async α` is `BaseIO (MaybeTask (Except IO.Error α))`: run
it, and if it hands back a `Task`, register our resume on it.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitAsync {α : Type} (hooks : Hooks) (a : Std.Async.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
    let mt ← Std.Async.BaseAsync.toRawBaseIO a
    match mt with
    | .pure (.ok v)    => k v ctx
    | .pure (.error e) => panic! s!"awaitAsync: the computation failed: {e}"
    | .ofTask t        => awaitTaskStep hooks t k ctx⟩

/-- **Wait for a stock `Task`, carrying its failure.** The sibling of `awaitTask`, and the difference is the whole
point of `EAsync`: where that one says a failure has nowhere to go and panics, this returns it — which is what a
socket needs, because a client that goes away mid-request is an ordinary event rather than a defect.

The registry and the one-continuation shape are the same; only the reading of the result differs. The delivery is
the shared route's, as `awaitTaskStep`'s is.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitTaskE {α : Type} (hooks : Hooks) (t : _root_.Task (Except IO.Error α)) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let hooked ← BaseIO.bindTask t (fun r => do
      ctx.resumeShared (Task.Item.ofDeferred ctx (k r)); return _root_.Task.pure ())
    hooks.add ctx.cancel hooked⟩

/-- **Wait for a promise's result, carrying its failure.**
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitPromiseE {α : Type} (hooks : Hooks) (p : IO.Promise (Except IO.Error α)) : Task.EAsync IO.Error α :=
  awaitTaskE hooks (Std.Async.AsyncTask.ofPromise p)

/-- **Any `Std.Async` computation, carrying its failure.**
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitAsyncE {α : Type} (hooks : Hooks) (a : Std.Async.Async α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let mt ← Std.Async.BaseAsync.toRawBaseIO a
    match mt with
    | .pure r   => k r ctx
    | .ofTask t => (awaitTaskE hooks t).step k ctx⟩

/-- The POSIX number of a `Std.Async.Signal`, for the shim's `uv_signal_start`. `Std.Async.Signal`'s own
mapping is private, so the standard Linux assignments are spelled out here. -/
private def signalNumber : Std.Async.Signal → Nat
  | .sighup => 1
  | .sigint => 2
  | .sigquit => 3
  | .sigtrap => 5
  | .sigabrt => 6
  | .sigusr1 => 10
  | .sigusr2 => 12
  | .sigalrm => 14
  | .sigterm => 15
  | .sigurg => 16
  | .sigchld => 17
  | .sigcont => 18
  | .sigtstp => 20
  | .sigttin => 21
  | .sigttou => 22
  | .sigxcpu => 24
  | .sigxfsz => 25
  | .sigvtalrm => 26
  | .sigprof => 27
  | .sigwinch => 28
  | .sigio => 29
  | .sigsys => 31

/-- **Wait for a process signal**, registered for `signum` and awaited through the seam.

The watcher is a `uv_signal_t` on *our* loop (`Io.signalWatchWith`), whose callback records a shim event the loop
thread dispatches — not a promise on a second libuv instance's loop, which is where a signal waited through the
standard library's own reactor comes from. The awaited cell is resolved with the typed result by the loop's
dispatch, exactly as a socket completion resolves its parked operation, so the delivery travels the same path
as every other completion on the loop.

A fired watcher resolves `.ok signum`; an accepted setup failure resolves `.error` carrying the exact failing
operation and signed status (`uv_signal_init` or `uv_signal_start`). `repeating` is the native watcher's
one-shot-or-continue choice: false stops the watcher after the first delivery, true leaves it armed, but each
call registers one waiter for one delivery, so a caller that wants another wait submits it after the previous
one has resolved. One watcher per loop is supported and the caller serializes them; overlapping submissions are
not supported and carry no concurrency or reclamation claim. A failed `uv_signal_init` leaves no initialized
watcher and closes nothing, while a failed `uv_signal_start` closes the initialized handle once and balances its
reference; after a start failure the same loop must not be asked to watch again, and is torn down for a fresh
loop instead, because the failed handle is closing rather than reusable.

A waiter still armed when the executor closes is settled with `.ok 0` through the settlement route this step's
context carries: when it has an owner-keyed close capability the registration is made before the watch can park,
so the stop section places the closed item on that owner's lane and the parked continuation resumes there. Only
a route with no such capability falls back to the step's shared push.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitSignal (_hooks : Hooks) (signum : Std.Async.Signal) (repeating : Bool) :
    Task.Async (Except IO.Error Int) :=
  ⟨fun k ctx => do
    let cell ← LeanIn.Task.Join.new
    Io.signalWatchWith ctx (signalNumber signum) repeating cell
    (LeanIn.Task.Async.await
      (show LeanIn.Task.Task (Except IO.Error Int) from ⟨cell, ← LeanIn.Task.Cancel.new⟩)).step k ctx⟩

/-- One cancellation registration. The identity is what lets `unwatchCancel` remove only its own registration
when several observers share a token. -/
private structure CancelObserver where
  id : Nat
  token : Nat
  act : IO Unit

/-- The process-wide observer table: the next identity to hand out and the live registrations. -/
private structure CancelObserverState where
  nextId : Nat := 0
  entries : List CancelObserver := []
  deriving Inhabited, Nonempty

/-- **Observers of one computation's cancellation**, keyed by the token's process-wide id and kept outside any
one `Hooks` because a cancellation is performed through whichever `Hooks` the cancelling computation holds. A
registration is removed when it runs or when `unwatchCancel` removes it, so an observer cannot outlive the
computation it names. -/
private initialize cancelObservers : Std.Mutex CancelObserverState ← Std.Mutex.new ({} : CancelObserverState)

/-- A cheap hint that no registration is live, so the ordinary cancellation path need not take the observer
lock. It is only a hint: a registration publishes it inside its observer-table critical section before reading
the token, so a cancellation that reads it false does so before that section begins, and the registration's token
read then follows the cancellation's `token.set` and adds no entry. A registration that overlaps a cancellation
is still not ordered against the cancellation's settlement. -/
private initialize cancelObserverGate : IO.Ref Bool ← IO.mkRef false

/-- Write the gate from inside an observer-table critical section. The explicit `AtomicT` result keeps the
`IO` lift concrete, so an `if`/statement inside `atomically` does not leave the monad ambiguous. -/
private def setObserverGate (enabled : Bool) : Std.AtomicT CancelObserverState IO Unit :=
  StateRefT'.lift (cancelObserverGate.set enabled)

/-- **Observe a computation's cancellation.** A registration that returns its identity — `some id` — before the
token is set has its `act` drained and awaited before the handle cell is resolved only when cancellation wins its
settlement reservation. The `act` then runs on the thread performing cancellation, after the token is set and
before `Io.cancelResolves` withdraws the loop registrations. Generic `Hooks.retire` is separate from this phase;
an observer that owns a `Hooks` can retire its own registrations here. That thread may be outside any runtime
carrier because `Task.cancel` may itself be invoked from a dedicated `IO.asTask` thread. A completion that settled
before the cancellation took its reservation wins instead, so cancellation runs no pre-settlement phase and does
not invoke the registered `act`; the operation's completion cleanup removes that registration with
`unwatchCancel`. A registration that overlaps cancellation is not ordered against that settlement: its `act` runs
exactly once, either in the drain or on the registering thread, and may run before or after the handle is resolved.
Returns the registration's identity, or `none` when cancellation was observed during registration, in which case
the caller must stop and not continue its own computation. `unwatchCancel` removes only that one registration for a
computation that finished without being cancelled.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def watchCancel (c : Task.Cancel) (act : IO Unit) : IO (Option Nat) := do
  let registered ← cancelObservers.atomically do
    -- Publish the gate before the token read: a drain that reads it false does so before this critical section
    -- begins, so this token read then follows `token.set` and adds no entry.
    setObserverGate true
    let s ← get
    if ← c.isSet then
      setObserverGate (!s.entries.isEmpty)
      return none
    let id := s.nextId
    set { s with
      nextId := id + 1
      entries := { id := id, token := c.id, act := act } :: s.entries }
    return some id
  match registered with
  | none =>
      act
      return none
  | some id =>
      -- Recheck after publishing: a cancellation may have set the token and drained, or missed, this entry.
      let (cancelled, tookMine) ← cancelObservers.atomically do
        if !(← c.isSet) then return (false, false)
        let s ← get
        let (mine, rest) := s.entries.partition (fun e => e.id == id)
        set { s with entries := rest }
        setObserverGate (!rest.isEmpty)
        return (true, !mine.isEmpty)
      if !cancelled then
        return (some id)
      else if tookMine then
        act
        return none
      else
        -- The cancellation drained this entry and runs `act` itself, exactly once.
        return none

/-- **Remove one cancellation observer** that has not run, because its computation finished without being
cancelled. Only the registration `id` for this token is removed, so another observer sharing the token survives.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def unwatchCancel (c : Task.Cancel) (id : Nat) : IO Unit :=
  cancelObservers.atomically do
    let s ← get
    let rest := s.entries.filter (fun e => !(e.id == id && e.token == c.id))
    set { s with entries := rest }
    setObserverGate (!rest.isEmpty)

/-- **Drain the cancellation observers registered for one token.** Their entries leave the table under its lock
and run outside it, so an observer that cancels a child computation cannot deadlock against the table; the first
failure is returned and the remaining observers still run. -/
private def drainCancelObservers (c : Task.Cancel) : IO (Option IO.Error) := do
  let observers ←
    if ← cancelObserverGate.get then
      cancelObservers.atomically do
        let s ← get
        let (mine, rest) := s.entries.partition (fun e => e.token == c.id)
        set { s with entries := rest }
        setObserverGate (!rest.isEmpty)
        return mine
    else
      pure []
  let mut failure : Option IO.Error := none
  for observer in observers do
    try
      observer.act
    catch e =>
      if failure.isNone then failure := some e
  return failure

/-- **The cancellation's runtime phase**, run after the token is set and the cancellation has reserved its
settlement, before that settlement is finalized: the registered cancellation observers withdraw their work,
`Io.cancelResolves` removes the computation's loop registrations and native submissions, and
`Io.observeOuterResolve` samples the reading at that point. Only the cancellation that won the reservation runs it.
The first failure is returned with refusal taking precedence over observer failure. `Task.cancelCore` then marks
the phase done and dispatches counted cleanup before surfacing the failure; a parked finalizer can leave the handle
unsettled when the failure reaches the caller.

`Runtime.Leaf.cancel` runs this phase directly, and the runtime installs it as `Task.Cancel.preSettlement` so a task
owner's `Task.cancel` performs the same work. An observer that captures a `Hooks` the task layer never sees — a
traced `connectHost`'s withdrawal and terminal reporting — retires it during its own finalization. -/
private def cancelPreSettlement (c : Task.Cancel) : IO (Option IO.Error) := do
  let observerFailure ← drainCancelObservers c
  let refusal ← Io.cancelResolves c
  -- The cancellation's own reading, taken once the reservation is held: after the loop withdrawal, before the
  -- settlement is finalized and the cell resolved. A cancelled resolution must already be gone from the parked
  -- table here.
  Io.observeOuterResolve
  return match refusal with
    | some e => some e
    | none   => observerFailure

initialize Task.Cancel.installPreSettlement cancelPreSettlement

/-- **Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def cancel {α : Type} (hooks : Hooks) (t : Task.Task α) (push : Task.Item → BaseIO Unit) (v : α) : IO Unit := do
  try
    Task.Task.cancelCore t push v hooks.retire
  catch e =>
    hooks.retire
    throw e

/-- **Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def race {α : Type} (hooks : Hooks) (v : α) (h : Task.Task α) (hs : List (Task.Task α)) :
    Task.Async (Nat × α) := do
  let r ← Task.select h hs
  let push ← Task.Async.resumeShared
  let rec go : List (Task.Task α) → Nat → Task.Async Unit
    | [], _ => pure ()
    | t :: ts, i => do
        if i != r.1 then monadLift (cancel hooks t push v)
        go ts (i + 1)
  go (h :: hs) 0
  return r

end Leaf

end LeanIn.Runtime

end
