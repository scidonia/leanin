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
  fire: dropping one sets that task's cancellation flag and leaves it running, which stops nothing here, because
  the continuation it holds never checks the flag. The registry is kept for two reasons, and a dropped entry losing
  work is neither of them: `pending` reads it, because registrations still outstanding are the part of "in flight"
  the pool's counters cannot show, and each entry carries the token of the computation that left it, which is what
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

**The invariant relied on.** Every write to the registry happens on the carrier: `Hooks.add` and `Hooks.retire`
are the work of a step, so the list is only ever mutated by carrier threads, one step at a time, and no foreign
thread writes it. The blocking pool adds no carrier step and no writer of the list: its job thread resolves its
own job's promise and nothing else. The only entry that resolution can settle is the one the job's own submission
registered, whose stock `Task` it drives to finished — the same fact the next carrier-side `Hooks.add` would
record — and it never touches another computation's entry. A job thread resolving only its own promise is what
keeps the registry's writers on the carrier. -/
structure Hooks where
  /-- The registrations: the token of the computation that awaits, and the stock `Task` whose completion
  resumes it. -/
  entries : IO.Ref (List (Task.Cancel × _root_.Task Unit))
  /-- Registrations since the last compaction. See `Hooks.add`. -/
  since   : IO.Ref Nat

def Hooks.new : IO Hooks := do
  return { entries := ← IO.mkRef [], since := ← IO.mkRef 0 }

/-- How many registrations pass between compactions. A compaction costs one walk of the registry, so a period
of `n` makes the walk's share of a registration `1/n` of the list's length: large enough that the sweep is
noise beside the registration, small enough that the list tracks the registrations actually in flight. -/
def Hooks.compactEvery : Nat := 256

/-- **Drop the entries that can no longer run.** An entry is dropped when its stock `Task` has finished — it
holds nothing that can still run — or when its token is set, which means the computation that left it was
cancelled and its continuation will be skipped. -/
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
registrations later the sweep runs once and the walk is amortised to `1/compactEvery` of the list. -/
def Hooks.add (hooks : Hooks) (c : Task.Cancel) (t : _root_.Task Unit) : IO Unit := do
  hooks.entries.modify fun ts => (c, t) :: ts
  let n ← hooks.since.modifyGet fun n => (n + 1, n + 1)
  if n % Hooks.compactEvery == 0 then
    Hooks.compact hooks

/-- **Retire every cancelled computation's registrations.** What `Runtime.cancel` calls, so that the count drops
where the cancellation happens rather than at whatever the next await is: an entry whose token is set is work that
will never run, and `pending` must not go on counting it as in flight. -/
def Hooks.retire (hooks : Hooks) : IO Unit := do
  let ts ← hooks.entries.get
  let mut live := []
  for e in ts do
    unless ← e.1.isSet do live := e :: live
  hooks.entries.set live

/-- **How many registrations the registry holds**, in flight or not: the list's own size. -/
def Hooks.size (hooks : Hooks) : IO Nat := do
  return (← hooks.entries.get).length

/-- **How many registrations one computation still holds.** Entries are attributable, so this can be asked about a
particular computation instead of about the runtime: a cancellation is supposed to remove *the cancelled work's*
registrations, and a total that includes the cancelling computation's own last one is neither specific nor stable —
a step resumed from a leaf has itself just left a registration whose finished-marking is another thread's business.

Unlike `pending` it does not skip a set token. An entry whose computation has been cancelled and not yet retired is
exactly the thing this exists to see, so skipping it would make the reading unable to show the difference. -/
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
it after a run returns is the conformance check that the model's invariants cannot state. -/
def pending (hooks : Hooks) : IO Nat := do
  let ts ← hooks.entries.get
  let mut n := 0
  for e in ts do
    if (← IO.getTaskState e.2) != .finished then
      unless ← e.1.isSet do
        n := n + 1
  return n

/-- **The step that does the work**, factored out so `awaitTask` and `awaitAsync` share one path: register a
continuation that enqueues, and return.

`ctx.resumeShared` is the runtime's **shared** scheduling route, so the completion is delivered as fresh work on
the shared list rather than run on whatever thread completed the leaf: the completing thread is not the owning
carrier in general, so a local push there would land in a parked owner's queue with nothing to wake it. The item
is `Item.ofDeferred`: it carries the awaiting computation's token and ambient context, and the worker that takes
it from the shared list supplies the route its continuation re-enqueues on. -/
def awaitTaskStep {α : Type} (hooks : Hooks) (t : _root_.Task (Except IO.Error α))
    (k : α → Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit := do
  let hooked ← BaseIO.bindTask t (fun r => do
    match r with
    | Except.ok v    => ctx.resumeShared (Task.Item.ofDeferred ctx (k v))
    | Except.error e => panic! s!"awaitTask: the awaited task failed: {e}"
    return _root_.Task.pure ())
  hooks.add ctx.cancel hooked

/-- **Wait for a stock `Task`** without blocking. -/
def awaitTask {α : Type} (hooks : Hooks) (t : _root_.Task (Except IO.Error α)) : LeanIn.Task.Async α :=
  ⟨fun k ctx => awaitTaskStep hooks t k ctx⟩

/-- **Wait for a promise's result** — the shape `Std.Async`'s leaves resolve, since `Async.sleep` and its
relatives are `ofPurePromise` over the reactor. -/
def awaitPromise {α : Type} (hooks : Hooks) (p : IO.Promise (Except IO.Error α)) : LeanIn.Task.Async α :=
  awaitTask hooks (Std.Async.AsyncTask.ofPromise p)

/-- **Any `Std.Async` computation as one of ours.** `Async α` is `BaseIO (MaybeTask (Except IO.Error α))`: run
it, and if it hands back a `Task`, register our resume on it. -/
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
the shared route's, as `awaitTaskStep`'s is. -/
def awaitTaskE {α : Type} (hooks : Hooks) (t : _root_.Task (Except IO.Error α)) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let hooked ← BaseIO.bindTask t (fun r => do
      ctx.resumeShared (Task.Item.ofDeferred ctx (k r)); return _root_.Task.pure ())
    hooks.add ctx.cancel hooked⟩

/-- **Wait for a promise's result, carrying its failure.** -/
def awaitPromiseE {α : Type} (hooks : Hooks) (p : IO.Promise (Except IO.Error α)) : Task.EAsync IO.Error α :=
  awaitTaskE hooks (Std.Async.AsyncTask.ofPromise p)

/-- **Any `Std.Async` computation, carrying its failure.** -/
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

The watcher is a `uv_signal_t` on *our* loop (`Io.signalWatch`), whose callback records a shim event the loop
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
loop instead, because the failed handle is closing rather than reusable. -/
def awaitSignal (_hooks : Hooks) (signum : Std.Async.Signal) (repeating : Bool) :
    Task.Async (Except IO.Error Int) :=
  ⟨fun k ctx => do
    let cell ← LeanIn.Task.Join.new
    Io.signalWatch (signalNumber signum) repeating cell ctx.resumeShared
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
token is set has its `act` drained and awaited before the handle cell is resolved only when the cancellation
also wins its settlement reservation: `act` then runs on the thread that performs the cancellation, in its
pre-settlement phase, after the token is set, together with the loop withdrawal and registry retirement that
cancellation performs. That thread may be outside any runtime carrier, since `Task.cancel` may itself be invoked
from a dedicated `IO.asTask` thread. A completion that settled `.completed` before the cancellation took its
reservation is the winner instead, so the cancellation loses the reservation, runs no pre-settlement phase, and
does not invoke the registered `act`; the operation's completion cleanup removes that registration with
`unwatchCancel`. A registration that overlaps a cancellation is not ordered against that settlement: its `act`
runs exactly once, either in the drain or on the registering thread, and may run before or after the handle is
resolved. Returns the registration's identity, or `none` when cancellation was observed during registration, in
which case the caller must stop and not continue its own computation. `unwatchCancel` removes only that one
registration for a computation that finished without being cancelled. -/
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
cancelled. Only the registration `id` for this token is removed, so another observer sharing the token survives. -/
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
`Io.observeOuterResolve` samples the reading at that point. Only the cancellation that won the reservation runs
it. The first failure is returned with the refusal taking precedence over an observer failure, so the caller can
finish the handle and the registry cleanup before surfacing it.

`Runtime.cancel` runs this phase directly, and the runtime installs it as `Task.Cancel.preSettlement` so a task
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

/-- **Cancel a computation**: its steps stop being run, the cancellation reserves the token's settlement, the
runtime's pre-settlement phase runs if it won that reservation, its registrations are retired, and an awaiter of
its handle is woken with `v`.

A cancellation observer registered for the token runs after the token is set and before the handle is settled, so
an observer that withdraws a child computation's queued work is visible in the cancellation's own readings. A
failing observer does not replace the cancellation's state: the handle is still resolved and the registry is
still retired, and the first observer failure is reported after them rather than instead of them.

The phases are here in a fixed order: the token stops further steps, the cancellation reserves the settlement
(`Task.Cancel.reserveCancellation`), the runtime phase (`cancelPreSettlement`, which `Task.cancel` runs through
the same installation) runs only if the reservation was won — running the observers and withdrawing the loop
registrations and native submissions — the settlement is finalized `.cancelled`, the handle is resolved with `v`,
and the registry is retired. The reservation holds every `.completed` settlement off, so a cancellation that
reserved first runs its direct-root cleanup — the staged client's admission cut and native close submission —
before the cell is resolved, and the completion's later `settleCompleted` loses and writes nothing. A completion
that settled `.completed` before the reservation is the winner instead: the reservation fails, this call runs no
phase and emits no root freeze, and it writes no cell value while still retiring its registrations. A second
cancellation that loses the reservation likewise runs no phase and writes nothing, so the phase runs exactly
once. Resolving the handle last is what keeps a step that is still running — one that saw the token clear just
before it was set — from completing the same handle itself: by the time it could, the settlement has decided and
the step has stopped.

An entry belongs to the computation that left it, so a cancelled computation's entries are work that will never
run: retiring them makes `pending` drop at the cancellation rather than at whatever the next await happens to be,
which is what lets a drain read "nothing outstanding" as soon as the work it cancelled is gone.

A registration on the I/O loop is not in this registry: it is parked in the loop's table under the same token,
and `Io.cancelResolves` withdraws it. The withdrawal happens before the handle is resolved and before the
registry is retired, so a cancelled resolution's registration and native submission are gone at the
cancellation rather than at a completion that may never arrive. A genuine refusal from the loop — not the
ordinary "nothing outstanding" answer — is surfaced after both the handle and the registry are settled.

`v` is the caller's: a connection's cancellation is `.error (.userError "…")` at a server's call site.

`push` is the **cancelling step's own route** — `Task.Async.push` — because the cancellation resolves the
cancelled handle's cell, and a resolution delivers the cell's waiters as items on the resolving step's queue. A
caller that is not running a step — a thread that holds no queue — passes the runtime's shared route instead
(`Runtime.sharedPush`), which unparks a waiter under its own lock.

The observer table is a process-wide mutex and a cancellation drains its own token's entries under it, so
concurrent cancellations do not race the registry. `cancelObserverGate` is only a hint: when it reads false the
ordinary path skips the lock, and a registration that races that read rechecks its token itself and runs or
leaves its entry for the cancellation. A registration carries its own identity, so `unwatchCancel` removes only
that observer and never another one sharing the token. -/
def cancel {α : Type} (hooks : Hooks) (t : Task.Task α) (push : Task.Item → BaseIO Unit) (v : α) : IO Unit := do
  -- The order is the cancellation's contract. The token is set first, so a step that is still running cannot
  -- publish a new loop registration or native submission past the withdrawal in the phase below. The
  -- reservation is taken next, and it decides the winning writer before the phase runs: while it is held every
  -- `.completed` settlement loses, so a completion cannot settle `.completed` after the phase has frozen a direct
  -- root's tracing, and the cancellation that reserved finalizes `.cancelled`, runs its root cleanup before the
  -- cell is visible, and resolves the handle. A completion that already settled `.completed` is the winner
  -- instead, and then the reservation below fails, this call runs no phase, and it writes no value. The phase
  -- runs the observers, so a child they withdraw is already gone from the parked table at its reading, and then
  -- withdraws the loop registration, which is what keeps a queued lookup from starting. The registry is retired
  -- last, so the reading drops after the work that will never run is gone. `Task.cancel` runs the same phase
  -- through the installation above, so the two cancellation routes share it rather than maintaining two orders.
  t.token.set
  let failure ←
    if ← Task.Cancel.reserveCancellation t.token then
      -- An unexpected phase exception is captured rather than propagated from here: the settlement and the
      -- handle write below must complete first, or the awaiter would be stranded, and it is rethrown once the
      -- registry is retired.
      let phaseFailure ←
        try
          Task.Cancel.preSettlement t.token
        catch e =>
          pure (some e)
      let (_, cleanupFailure) ← Task.Cancel.settle t.token .cancelled
      let _ ← Task.Join.resolveFirst? t.cell push v
      pure (match phaseFailure with
        | some e => some e
        | none   => cleanupFailure)
    else
      -- A completion settled first, or another cancellation reserved this token: no phase, no cell write.
      pure none
  hooks.retire
  -- A genuine refusal is propagated only after the handle and the registry are settled: the cancellation
  -- itself is complete, and the caller still learns that a native submission could not be withdrawn. A
  -- cancellation observer or root-cleanup failure is reported the same way, after the cancellation it observed
  -- is complete.
  if let some e := failure then throw e

/-- **Race a handle against others**: the first of them to become ready wins, and every non-winner is cancelled
with `v`.

`select` decides which handle won and leaves the rest running; this applies `cancel` to each loser, so a loser
resolves with `v` exactly once and immediately, no step of it runs afterwards, and its registrations are retired.
A loser that finished before the race returned keeps its own value: a cancellation never replaces a value that
exists. Each cancellation delivers its loser's waiters on the racing step's own route, which is this step's. -/
def race {α : Type} (hooks : Hooks) (v : α) (h : Task.Task α) (hs : List (Task.Task α)) :
    Task.Async (Nat × α) := do
  let r ← Task.select h hs
  let push ← Task.Async.push
  let rec go : List (Task.Task α) → Nat → Task.Async Unit
    | [], _ => pure ()
    | t :: ts, i => do
        if i != r.1 then monadLift (cancel hooks t push v)
        go ts (i + 1)
  go (h :: hs) 0
  return r

end LeanIn.Runtime

end
