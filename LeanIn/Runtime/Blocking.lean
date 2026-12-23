module

public import Std
public import LeanIn.Data.Deque
public import LeanIn.Runtime.Leaf
public import LeanIn.Task.Error


public section
/-!
# The blocking pool

`docs/tokio-workplan.md` W4: a bounded pool of carrier threads off the executor's queue, with its own queue
and its own shutdown, for the leaves that genuinely block — the synchronous `IO` APIs, foreign calls and
CPU-bound work. Not DNS (`uv_getaddrinfo` already runs on libuv's own pool) and not file wrappers: the pool
is a *route* blocking work takes, and it stays bounded and separable.

**What exists here.** The pool: `BlockingPool.new` starts a fixed number of workers, each an
`IO.asTask … Task.Priority.dedicated` running `BlockingPool.workerLoop` over the pool's own queue, parked on
the pool's own condvar, with `submit`, `shutdown` and `shutdownAndWait` as the operations over it. The
submission path is on it: `spawnBlocking` derives from `spawnBlockingE`, whose step registers the job's
liveness witness in `Hooks` (so `Runtime.pending` counts a blocking job exactly as it counts a leaf
registration) and submits the job to the pool; when the job finishes on a pool thread it resolves that
witness and delivers the completion through `ctx.resumeShared`. The handle is the ordinary `Task.Task α` the task
layer already produces for a spawned computation, so `await`, `Runtime.Leaf.cancel` and `concurrently` work on a
blocking job with no new handle type and no new instance.

**The completion goes through `ctx.resumeShared`, not `k`.** `k` is the continuation of the *submitting* step; if
the job thread ran it, the computation would continue on the job thread and everything downstream of it would
too. `ctx.resumeShared` is the runtime's shared scheduling function, so the completion is delivered as a fresh item on the
carrier, and it stamps that item with `ctx.cancel` — so if the submitting computation is cancelled, `Item.fire`
skips the completion even though the job itself cannot be stopped: a cancelled computation runs no further
step of it. A failing job catches its own failure, so it cannot kill a pool worker and leave the exited count
short of `shutdownAndWait`'s wait.

**The park/wake protocol is the executor's.** A `LeanIn.Deque (IO Unit)` under the pool's own `Std.Mutex`, a
worker take through `Mutex.atomicallyOnce`, and a submitter that appends and notifies **unconditionally under
the same lock** (`LeanIn/Sched/Executor.lean`): the predicate is re-checked under the lock the notification
is made under, so a wakeup cannot be lost in the gap between deciding to park and parking. The queue is a
`Deque`, so a push is O(1) amortised and a pop is FIFO through `Deque.pop`, amortised O(1) with a
reversal of the write side when the read side runs out paid in one pop under the lock. There is
deliberately no `parked` counter — a notification does not depend on one being recorded.

**The direct-continuation path.** `submitContinuation` accepts a job action and a `BaseIO` delivery route,
with no `IO.Promise`, derived stock `Task`, `Task.Join`, stop handle or `Hooks` witness, and
`spawnBlockingDirect` uses it to deliver a continuation through `ctx.resumeShared` as an
`Item.ofDeferred`: the delivery runs on the pool thread only to enqueue the item on the shared route, and
the continuation runs on a carrier later. Refusal on a stopping pool runs neither action nor delivery;
the queue changes make no claim about the direct API or `Hooks`.

**The pool is not part of the executor, the model, `Item` or `Hooks`.** Its threads hold no executor state
and take no items, and the pool's own counts live on the pool under the pool's own lock rather than in the
executor's state.

**Lifetime is the caller's.** `new` has no default width and there is no global pool: the width is the
caller's argument and the caller shuts the pool down. A width of zero is the one rejected: a pool with no
worker would accept a job no thread can run, and `shutdownAndWait`'s predicate `exited == workers` would be
`0 == 0` at once, so `new` throws and names the width rather than hand back a pool that can serve nothing.
`shutdownAndWait` drains the queue and then waits for every worker to exit; a job that never returns makes
that wait unbounded, which is stated here rather than promised away.
-/

namespace LeanIn.Runtime

/-- The pool's own state, under the pool's own lock: the FIFO job queue (oldest at the head), the shutdown
flag, and how many workers have exited. The queue is a deque: append at the back is O(1) amortised, and
take pops at the front, amortised O(1) over work with the one reversal paid under the lock. -/
structure PoolState where
  queue    : Deque (IO Unit)
  stopping : Bool
  exited   : Nat

/-- **A bounded pool of blocking workers.** One lock over the queue and the shutdown bookkeeping, one
condvar the workers park on, and the width the caller chose. -/
structure BlockingPool where
  state   : Std.Mutex PoolState
  cv      : Std.Condvar
  workers : Nat

namespace BlockingPool

/-- **Take one job, or report the pool drained and stopped.** The predicate is re-checked under the lock the
notification is made under, so a worker that finds nothing parks *inside* this critical section and a
submitter cannot slip between the check and the park. `none` means the queue is empty *and* the pool is
stopping — a stopping pool still serves what it holds, so this is a drain rather than an abrupt exit. The
pop is FIFO through `Deque.pop`, amortised O(1) with a reversal of the write side paid on the pop that
empties the read side.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[expose] def take (p : BlockingPool) : IO (Option (IO Unit)) :=
  p.state.atomicallyOnce p.cv
    (pred := do
      let st ← get
      return st.queue.size != 0 || st.stopping)
    (k := do
      let st ← get
      if st.queue.size == 0 then return none
      else
        let (popped?, queue') := st.queue.pop
        match popped? with
        | some j => set { st with queue := queue' }; return (some j)
        | none   => return none)

/-- **Record that a worker has exited**, and wake whoever is waiting on the count.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def finish (p : BlockingPool) : IO Unit :=
  p.state.atomically do
    let st ← get
    set { st with exited := st.exited + 1 }
    p.cv.notifyAll

/-- **One worker's loop.** Take a job and run it, until the pool is stopping and drained, then record the
exit. A job is expected not to throw: a worker that died under one would leave the exited count short and
hang `shutdownAndWait`, so a job that can fail catches its own failure.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def workerLoop (p : BlockingPool) : IO Unit := do
  let mut go := true
  while go do
    match ← take p with
    | some job => let _ ← job; pure ()
    | none     => go := false
  finish p

/-- **Start a pool of `workers` blocking workers.** A width of zero is rejected before anything is started: a
pool with no worker would accept a job no thread can run and `shutdownAndWait` at once, so a silent pool that
serves nothing is the near-silent failure a loud throw replaces. One `IO.asTask … Task.Priority.dedicated` per
remaining worker — a dedicated OS thread each, `Task.Priority.dedicated` being above `Task.Priority.max`. The
handles are dropped: an `IO.asTask` task runs even with no reference to it, and the loop's own stop flag is what
ends a worker's shift.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def new (workers : Nat) : IO BlockingPool := do
  if workers == 0 then
    throw (IO.userError s!"BlockingPool.new: width {workers} starts no workers, so a submitted job could \
      never run and shutdownAndWait would return at once; the width must be at least one")
  let p : BlockingPool :=
    { state := ← Std.Mutex.new { queue := Deque.empty, stopping := false, exited := 0 },
      cv := ← Std.Condvar.new,
      workers := workers }
  for _ in List.range workers do
    let _ ← IO.asTask (workerLoop p) _root_.Task.Priority.dedicated
    pure ()
  return p

/-- **Submit one job.** Append with `Deque.push` (O(1) amortised) and notify, in one critical section; a
submit to a stopping pool throws, because a job no worker will take would hang whoever awaits it. The
notify is unconditional: there is no parked counter to consult, and a notification with no waiter is lost
but harmless, since a worker that parks afterwards re-checks the predicate under this same lock.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[expose] def submit (p : BlockingPool) (j : IO Unit) : IO Unit :=
  p.state.atomically do
    let st ← get
    if st.stopping then
      throw (IO.userError "BlockingPool.submit: the pool is shutting down")
    else
      set { st with queue := st.queue.push j }
      p.cv.notifyOne

/-- **Submit one job with a direct continuation.** Under the pool lock, refuse without enqueueing or
notifying when the pool is stopping, so neither the action nor the delivery runs; otherwise append the job
closure and notify. On a pool thread the closure runs `act`, catching `IO.Error` into `Except.ok` or
`.error`, and calls `deliver` exactly once with that outcome; a failing action therefore cannot kill a pool
worker. No `IO.Promise`, derived stock `Task`, `Task.Join`, stop handle or `Hooks` witness is allocated or
registered, and the caller owns the job's liveness and routes any work the delivery needs. `deliver` is
`BaseIO` because it runs on the pool thread and must not throw or panic; a caller that wants the
continuation on a carrier routes it explicitly (`Runtime.spawnBlockingDirect` delivers through
`ctx.resumeShared`). Refusal runs neither action nor delivery.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
@[expose] def submitContinuation {α : Type} (p : BlockingPool) (act : IO α)
    (deliver : Except IO.Error α → BaseIO Unit) : IO Unit :=
  p.state.atomically do
    let st ← get
    if st.stopping then
      throw (IO.userError "BlockingPool.submitContinuation: the pool is shutting down")
    else
      set { st with queue := st.queue.push (do
        let r : Except IO.Error α ← try Except.ok <$> act catch e => pure (.error e)
        deliver r) }
      p.cv.notifyOne

/-- **Shut the pool down.** Set the stop flag and wake every worker; the workers drain what is queued before
they see the flag, so a job submitted before the shutdown still runs.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def shutdown (p : BlockingPool) : IO Unit :=
  p.state.atomically do
    let st ← get
    set { st with stopping := true }
    p.cv.notifyAll

/-- **Shut down and wait for every worker to exit.** A worker exits only when the pool is stopping and the
queue is empty, so this waits for the queue to drain as well. A job that never returns makes the wait
unbounded.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def shutdownAndWait (p : BlockingPool) : IO Unit := do
  shutdown p
  p.state.atomicallyOnce p.cv
    (pred := do return (← get).exited == p.workers)
    (k := pure ())

end BlockingPool

/-- **Run a blocking action whose failure is a value** — the sibling of `spawnBlocking`, in the shape the
leaf seam's panicking/`…E` pair has, for a caller that treats a failed job as an ordinary event.

The step registers the job's liveness witness in `Hooks` — one promise, and the derived task `Runtime.pending`
reads, neither of which costs a thread — and then submits the job to the pool. When the job finishes on a pool
thread it resolves that witness and delivers the completion through `ctx.resumeShared`, so the awaiting computation
continues on the carrier and not on the job's thread; the failure rides in the value, as `EAsync` does
everywhere else. The job catches its own failure here, so a failing job cannot kill a pool worker.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def spawnBlockingE (p : BlockingPool) (hooks : Hooks) (act : IO α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
     -- The liveness witness `pending` reads. One promise and one derived task per job; both are the
     -- stock machinery the leaf seam already reaches, and neither costs a thread.
     let done ← IO.Promise.new (α := Unit)
     hooks.add ctx.cancel ((done.result?).map (fun _ => ()) (sync := true))
     -- `submit` throws only when the pool is stopping, so the job below never runs and nothing else
     -- would ever resolve `done`. Resolve it here, before the throw propagates, rather than reorder the
     -- registration after the submission: `pending` counts the witness until its stock `Task` finishes,
     -- so a failed submission that skipped this would leave a counted entry for a job that can never
     -- finish. Resolving on the failure path keeps the registration before the submission, as the step's
     -- description above states, and settles precisely the one entry this submission registered.
     try
       p.submit (do
          let r : Except IO.Error α ← try Except.ok <$> act catch e => pure (.error e)
          done.resolve ()
          -- The completion is delivered through the **shared** route, because this runs on the pool's own
          -- thread and not on a carrier; `Item.ofDeferred` carries the awaiting computation's token and the
          -- worker that takes the item supplies the route the continuation re-enqueues on.
          ctx.resumeShared (Task.Item.ofDeferred ctx (k r)))
     catch e => done.resolve (); throw e⟩

/-- **Run a blocking action**, carrying no failure channel: the failure is a defect, so a failing job is a
panic rather than a value. It derives from `spawnBlockingE` — the job is submitted to the pool and its
completion resumes the awaiting computation on the carrier. The handle is the ordinary `Task.Task α` the task
layer gives a spawned computation, so `await`, `Runtime.Leaf.cancel` and `concurrently` work on it unchanged and no
new handle type is introduced.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def spawnBlocking (p : BlockingPool) (hooks : Hooks) (act : IO α) : Task.Async α :=
  ⟨fun k ctx => (spawnBlockingE p hooks act).step
     (fun r ctx' => match r with
       | .ok v    => k v ctx'
       | .error e => panic! s!"spawnBlocking: the blocking job failed: {e}") ctx⟩

/-- **Run a blocking action and deliver its outcome directly to a continuation.** Submits through
`BlockingPool.submitContinuation` with a delivery that enqueues a deferred item on the awaiting context's
captured shared route: `Item.ofDeferred` stamps the item with `ctx.cancel` and re-binds the context at the
worker that fires it, so the continuation `k` runs on a carrier, not on the pool thread, and `Item.fireWith`
skips it if `ctx.cancel` was set. A throw from `act` arrives as `.error` to `k` exactly once; a delivery is
made exactly once for an accepted job, and a pool that is stopping refuses the submission with the typed
error from `submitContinuation` before either action or delivery runs. The delivery callback runs on the
pool thread only to enqueue through the shared route.

There is no `Task.Join`, fresh `Task.Cancel` token, `Task.Task`, stop handle, `IO.Promise` or `Hooks`
witness here, and no `Runtime.pending` entry: the caller owns the job's liveness and routing. This is a
last-resort route for a caller that already holds a continuation and context; `spawnBlockingE` and
`spawnBlocking` remain the paths with the `Hooks` pending witness, leaf primitive registration and
cancellation integration.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def spawnBlockingDirect {α : Type} (p : BlockingPool) (ctx : Task.Ctx) (act : IO α)
    (k : Except IO.Error α → Task.Ctx → IO Unit) : IO Unit :=
  p.submitContinuation act (fun r => ctx.resumeShared (LeanIn.Task.Item.ofDeferred ctx (k r)))

/-- One registered interruption wait as a private linked node: its id, its one-shot action, and the next
older wait in one allocation. `nil` ends a newest-first list. -/
private inductive InterruptWaitNode where
  | nil
  | cons (id : Nat) (act : IO Unit) (next : InterruptWaitNode)

private instance : Inhabited InterruptWaitNode := ⟨InterruptWaitNode.nil⟩

/-- The token's private lifecycle state, under its single lock: whether an interrupt was accepted, whether the
job settlement was claimed, the next watch identity, and the pending one-shot watches newest first. -/
private structure BlockingTokenState where
  /-- An accepted interrupt is monotone: once set it stays set and the acquire-visible flag stays `1`. -/
  interrupted : Bool := false
  /-- The job's outcome or claim is fixed: a later interrupt changes nothing and no new watch registers. -/
  settled : Bool := false
  nextId : Nat := 0
  /-- Registered interruption waits, newest first; a drain reverses them to registration order. -/
  waiters : InterruptWaitNode := InterruptWaitNode.nil
  deriving Inhabited

/-- The private representation behind a token: one atomic word for lock-free interruption queries and one
mutex over the lifecycle state and watch table. -/
private structure BlockingTokenImpl where
  flag : LeanIn.Runtime.AtomicUInt64
  state : Std.Mutex BlockingTokenState

/-- The operations behind a blocking token, kept in a private spec so the public type has no public
eliminator: no `cases` can reach the flag or the state lock behind a token. -/
private structure BlockingTokenSpec where
  ty : Type
  ofImpl : BlockingTokenImpl → ty
  toImpl : ty → BlockingTokenImpl

private def blockingTokenSpecImpl : BlockingTokenSpec where
  ty := BlockingTokenImpl
  ofImpl := id
  toImpl := id

private opaque blockingTokenSpec : BlockingTokenSpec := blockingTokenSpecImpl

/-- **A cooperative interruption token for one blocking job.** A token carries two pieces of state: a
monotone `LeanIn.Runtime.AtomicUInt64` flag (`0`/`1`) that `isInterrupted` reads with an acquire load, and one
`Std.Mutex` over whether an interrupt was accepted, whether the job's settlement was claimed, the next watch
identity and the pending one-shot watches. The lock is the linearization point for an interrupt racing the
job's completion, and a watch registration racing an interrupt or settlement.

**Settlement is first-wins.** An interrupt accepted while the token is unsettled decides the job outcome as
`BlockingError.interrupted`, even when the action later returns a value or throws; the action is never
preempted, so it observes the request only at a checkpoint or when the wrapper claims settlement. A claim
made before any interrupt settles the job without interruption, and every later `requestInterrupt` reports
`InterruptResult.settled`. An accepted interrupt is persisted: `isInterrupted` stays `true` after settlement,
and a token whose job settled without interruption answers `false`.

**Ownership and lifetime are the caller's.** A token is an ordinary Lean value whose state is reclaimed by
the garbage collector after the last reference; there is no explicit close or destroy. The caller maps its
own job identity to the token (for a FUSE request, its pending table) and the spawned job holds a reference
while it runs. A token may outlive its job and answers `isInterrupted` and `requestInterrupt` according to
its persisted state. Registered wake actions are held only until they run or settlement clears them; no
watcher survives settlement.

**Limits.** Interruption is advisory and cooperative: no syscall, foreign call, CPU loop or pool worker is
preempted, and a running action that never checks the token makes its job and any `shutdownAndWait` wait for
it unbounded. A queued job is not removed from the pool queue; it drains when a worker takes it and skips its
action. Task cancellation of a token-spawned job only forwards a request (see `spawnBlockingEWithToken`);
settling the task handle does not prove the worker exited. -/
def BlockingToken : Type := blockingTokenSpec.ty

private def BlockingToken.ofImpl (t : BlockingTokenImpl) : BlockingToken :=
  blockingTokenSpec.ofImpl t

private def BlockingToken.toImpl (t : BlockingToken) : BlockingTokenImpl :=
  blockingTokenSpec.toImpl t

/-- **Why `BlockingToken.requestInterrupt` accepted or refused a request.** `accepted` records the interrupt
on an unsettled token, so the job will settle with `BlockingError.interrupted`; `alreadyRequested` means an
interrupt was already accepted and the job has not settled yet; `settled` means the job's outcome or claim
was fixed before the request, so nothing changed. -/
inductive InterruptResult where
  | accepted
  | alreadyRequested
  | settled
  deriving Inhabited, BEq, Repr

/-- **Why a token-aware blocking job produced no value.** `interrupted` is the job's outcome when an accepted
interrupt decided settlement — before the action started (a queued skip) or after it returned or threw, in
which case its value or `IO.Error` is discarded; `io` carries the action's own `IO.Error` when the job
settled without interruption. -/
inductive BlockingError where
  /-- An accepted interrupt decided this job's outcome. -/
  | interrupted
  /-- The action itself failed and settlement was not interrupted. -/
  | io (error : IO.Error)

/-- Remove the wait registration for `id` from a newest-first list, returning the remaining list, or `none`
when no entry carries that id. Dropping the head releases its tail without rebuilding it, and an absent id
allocates nothing and reports no change. -/
private def removeInterruptWaitNode (id : Nat) : InterruptWaitNode → Option InterruptWaitNode
  | .nil => none
  | .cons headId act next =>
      if headId == id then
        some next
      else
        match removeInterruptWaitNode id next with
        | none => none
        | some next' => some (.cons headId act next')

private def interruptWaitActionsOldestFirstAcc : InterruptWaitNode → List (IO Unit) → List (IO Unit)
  | .nil, acc => acc
  | .cons _ act next, acc => interruptWaitActionsOldestFirstAcc next (act :: acc)

/-- The actions of a newest-first wait list in registration order (oldest first). -/
private def interruptWaitActionsOldestFirst (node : InterruptWaitNode) : List (IO Unit) :=
  interruptWaitActionsOldestFirstAcc node []

/-- What one `watchInterrupt` lookup or recheck decides: keep the registration pending under `id`, run the
action inline now, or do nothing because a drain or a non-interrupted settlement already removed it. -/
private inductive WatchOutcome where
  | pending (id : Nat)
  | runInline
  | taken

namespace BlockingToken

/-- **Create a fresh interruption token.** Allocates one atomic flag word and one state mutex; the token
starts pending, with no accepted interrupt, no claimed settlement and no watches. A failed allocation is
reported as the exception it is.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new : IO BlockingToken := do
  let flag ← LeanIn.Runtime.AtomicUInt64.new 0
  let state ← Std.Mutex.new ({} : BlockingTokenState)
  return BlockingToken.ofImpl ⟨flag, state⟩

/-- **Whether an interrupt was accepted on this token**, read as an acquire load of the monotone flag: a
`true` observation also sees every write published before the interrupt's release store, while `false` sees
nothing of one. It never flips back: `true` stays `true` after settlement when an accepted interrupt won,
and a token whose job settled without interruption answers `false`. This is the lock-free checkpoint a
running action calls from any thread; it does not observe an action or preempt one.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def isInterrupted (t : BlockingToken) : BaseIO Bool := do
  return (← LeanIn.Runtime.AtomicUInt64.loadAcquire (BlockingToken.toImpl t).flag) == 1

/-- **Request interruption of the job holding this token**, first-wins against settlement. `accepted` records
the interrupt on an unsettled token and means the job will settle with `BlockingError.interrupted`;
`alreadyRequested` is the idempotent repeat while that interrupt is still unsettled; `settled` means the job
outcome or claim was already fixed, in which case nothing changes and no wake action runs.

On `accepted`, the state is marked interrupted under the token lock, pending watches are snapshotted and
cleared from the table, the lock is released, the atomic flag is published with a release store, and the
snapshotted wake actions run on this thread outside the lock in registration order. The flag is published
before any action runs, so an action or a worker released by a wake observes `isInterrupted = true`. Every
action runs even if one throws; the first failure is rethrown after the remaining actions have run, and the
accepted state stays persisted. Each action must be non-blocking and must not re-enter this token's lock or
the lock of a table that calls `requestInterrupt`; a throwing action is an error of the requesting call, not
a rollback of the interrupt.

An accepted interrupt never preempts a running action: the job observes it only at its own `isInterrupted`
checkpoints or when the wrapper claims settlement, and a request arriving after settlement returns `settled`.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def requestInterrupt (t : BlockingToken) : IO InterruptResult := do
  let ti := BlockingToken.toImpl t
  let (result, waiters) ← ti.state.atomically do
    let st ← get
    if st.settled then
      return (InterruptResult.settled, InterruptWaitNode.nil)
    else if st.interrupted then
      return (InterruptResult.alreadyRequested, InterruptWaitNode.nil)
    else
      set { st with interrupted := true, waiters := InterruptWaitNode.nil }
      return (InterruptResult.accepted, st.waiters)
  match result with
  | .accepted =>
      LeanIn.Runtime.AtomicUInt64.storeRelease ti.flag 1
      let mut failure : Option IO.Error := none
      for act in interruptWaitActionsOldestFirst waiters do
        try
          act
        catch e =>
          if failure.isNone then failure := some e
      match failure with
      | some e => throw e
      | none   => return InterruptResult.accepted
  | .alreadyRequested => return InterruptResult.alreadyRequested
  | .settled => return InterruptResult.settled

/-- **Register a one-shot action for an accepted or arriving interrupt.** Returns `some id` when the action
was registered while the token was pending and no interrupt or settlement claimed it before the post-release
recheck; returns `none` otherwise. The action runs at most once, on the thread that accepts the interrupt (in
the drain) or on this thread inline, never under the token lock.

* A settled token — interrupted or not — returns `none` and runs nothing: no new watcher starts after the
  outcome is fixed.
* An already interrupted token runs `act` inline once on this thread outside the lock and returns `none`.
* A pending token registers `id`, releases the lock and rechecks: if an interrupt arrived and the drain did
  not take the registration, it removes its own entry, runs `act` inline once and returns `none`; if the
  drain took it, the drain runs it once and this returns `none`; otherwise it returns `some id`.
* Settlement without interruption clears pending registrations without running them, so a registration
  overlapped by such a settlement returns `none` without running `act`.

`act` must be non-blocking and must not re-enter this token's lock or the lock of a table that calls
`requestInterrupt`; it may call `isInterrupted` and observe `true` because the flag is released before the
drain runs. A failed action is not undone by settlement.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def watchInterrupt (t : BlockingToken) (act : IO Unit) : IO (Option Nat) := do
  let ti := BlockingToken.toImpl t
  let outcome ← ti.state.atomically do
    let st ← get
    if st.settled then
      return WatchOutcome.taken
    else if st.interrupted then
      return WatchOutcome.runInline
    else
      let id := st.nextId
      set { st with nextId := id + 1, waiters := InterruptWaitNode.cons id act st.waiters }
      return WatchOutcome.pending id
  match outcome with
  | .taken => return none
  | .runInline =>
      act
      return none
  | .pending id =>
      let recheck ← ti.state.atomically do
        let st ← get
        if !st.settled && !st.interrupted then
          return WatchOutcome.pending id
        else
          match removeInterruptWaitNode id st.waiters with
          | some waiters' =>
              set { st with waiters := waiters' }
              return WatchOutcome.runInline
          | none => return WatchOutcome.taken
      match recheck with
      | .pending id => return (some id)
      | .runInline =>
          act
          return none
      | .taken => return none

/-- **Remove one registered interruption watch.** Only that `id` on this token is removed; other watchers
survive. The call is idempotent: an id that already ran, was cleared by a non-interrupted settlement, or was
never registered is a no-op.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def unwatchInterrupt (t : BlockingToken) (id : Nat) : IO Unit :=
  (BlockingToken.toImpl t).state.atomically do
    let st ← get
    match removeInterruptWaitNode id st.waiters with
    | none => pure ()
    | some waiters' => set { st with waiters := waiters' }

end BlockingToken

/-- Forward a task cancellation to the token as an advisory interrupt request, discarding the result. Used as
the `Leaf.watchCancel` observer action of `spawnBlockingEWithToken`. -/
private def requestInterruptFromCancel (t : BlockingToken) : IO Unit := do
  let _ ← t.requestInterrupt
  pure ()

/-- Claim this token's job settlement first-wins under its lock and return whether an accepted interrupt
decides the outcome. An accepted interrupt is not undone: the claim fixes `settled`, keeps `interrupted` and
clears the pending watches without running them; a claim before any interrupt sets `settled` and clears the
watches without running them, so a later `requestInterrupt` reports `settled`. The atomic flag is left as it
was, `true` after an accepted interrupt and `false` for a completion that won. -/
private def settleBlockingToken (t : BlockingToken) : IO Bool := do
  let ti := BlockingToken.toImpl t
  ti.state.atomically do
    let st ← get
    let interrupted := st.interrupted
    set { st with settled := true, waiters := InterruptWaitNode.nil }
    return interrupted

/-- **Run a blocking action with a cooperative interruption token** — the token-aware sibling of
`spawnBlockingE`. The action receives the token and checks `BlockingToken.isInterrupted` at its own
checkpoints; the job outcome is `Except BlockingError α`: `.error (.io e)` when the action threw and the job
settled without interruption, `.error .interrupted` when an accepted interrupt decided settlement, otherwise
`.ok v`.

The step registers the job's liveness witness in `Hooks` exactly as `spawnBlockingE` does, so
`Runtime.pending` counts the job while live, and removes it on every completion or submission failure. It
also registers an advisory `Leaf.watchCancel` observer on `ctx.cancel` whose action requests
`token.requestInterrupt` and discards the result; the observer is removed with `Leaf.unwatchCancel` on every
normal, error, interrupted and refusal path. Cancelling the spawned task therefore only *requests* the
interrupt: the task handle may settle while the action is still running, and the caller must await the job's
outcome before releasing resources the action uses.

A job already accepted into the pool queue checks `isInterrupted` before running the action; when an
interrupt was accepted by then, the action runs zero times and the job settles `.error .interrupted`. A
running action is never preempted. When a terminal job event arrives, the wrapper claims the token's
settlement first-wins: an accepted interrupt decides `.error .interrupted` and discards the action's value or
`IO.Error`; a claim won before any interrupt fixes `.ok v` or `.error (.io e)` and makes later requests
report `InterruptResult.settled`. The action's `IO.Error` is caught into the outcome, so a failing or
interrupted job cannot kill a pool worker.

A stopping pool refuses the submission with the existing `BlockingPool.submit` error after resolving the
witness and removing the observer, without running the action. The outcome is delivered once to the awaiting
computation through `ctx.resumeShared` as an `Item.ofDeferred`, after the witness resolves, so the
continuation runs on a carrier and is skipped when `ctx.cancel` is set.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def spawnBlockingEWithToken {α : Type} (p : BlockingPool) (hooks : Hooks) (token : BlockingToken)
    (act : BlockingToken → IO α) : Task.EAsync BlockingError α :=
  ⟨fun k ctx => do
     -- The liveness witness `pending` reads, identical in shape to `spawnBlockingE`'s.
     let done ← IO.Promise.new (α := Unit)
     hooks.add ctx.cancel ((done.result?).map (fun _ => ()) (sync := true))
     -- Advisory task-cancel forwarding: a cancellation of the spawned computation requests the token's
     -- interrupt; the action still settles the job and the task handle does not prove the worker exited.
     let observer? ← try
         Leaf.watchCancel ctx.cancel (requestInterruptFromCancel token)
       catch e =>
         done.resolve ()
         throw e
     try
       p.submit (do
          let outcome : Except BlockingError α ←
            if ← token.isInterrupted then do
              -- Queued-before-start: an accepted interrupt skips the action entirely.
              let _ ← settleBlockingToken token
              pure (.error BlockingError.interrupted)
            else do
              let r : Except IO.Error α ← try Except.ok <$> act token catch e => pure (.error e)
              let interrupted ← settleBlockingToken token
              if interrupted then
                pure (.error BlockingError.interrupted)
              else
                match r with
                | .ok v => pure (.ok v)
                | .error e => pure (.error (BlockingError.io e))
          -- Retire the advisory observer on every completion, error or interruption path.
          match observer? with
          | some id => Leaf.unwatchCancel ctx.cancel id
          | none => pure ()
          done.resolve ()
          ctx.resumeShared (Task.Item.ofDeferred ctx (k outcome)))
     catch e =>
       -- A stopping pool refused the job: no action ran, so retire the observer and witness before rethrowing
       -- the existing `BlockingPool.submit` error.
       match observer? with
       | some id => Leaf.unwatchCancel ctx.cancel id
       | none => pure ()
       done.resolve ()
       throw e⟩

/-- **Run a blocking action with a cooperative interruption token**, carrying no failure channel: the failure
or interruption is a defect, so it panics rather than returning a value. It derives from
`spawnBlockingEWithToken`; an `IO.Error` panics naming the blocking job failure, and an accepted interrupt
panics naming interruption. The handle is the ordinary `Task.Task α` the task layer gives a spawned
computation, so `await`, `Runtime.Leaf.cancel` and `concurrently` work on it unchanged. Cancelling the task
handle only requests the token's interrupt (advisory, as for `spawnBlockingEWithToken`) and does not prove
the worker exited.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def spawnBlockingWithToken {α : Type} (p : BlockingPool) (hooks : Hooks) (token : BlockingToken)
    (act : BlockingToken → IO α) : Task.Async α :=
  ⟨fun k ctx => (spawnBlockingEWithToken p hooks token act).step
     (fun r ctx' => match r with
       | .ok v => k v ctx'
       | .error err =>
           match err with
           | .interrupted => panic! "spawnBlockingWithToken: the blocking job was interrupted"
           | .io e => panic! s!"spawnBlockingWithToken: the blocking job failed: {e}") ctx⟩

end LeanIn.Runtime

end
